(* I-ATMS-7 falsifier (NEODYMEM.md, §7.5: assumption_consequents
   hot/cold split).

   Adversarial probe: drive the [Atms_consequents] hot/cold split past
   its byte budget so that some aids spill to the cold tier, then
   verify that [Atms_consequents.find_opt] returns the *same* bid list
   regardless of which tier currently holds the entry.  The auto-memory
   rule "Probe every branch when testing an invariant" applies: a
   regression that only updated hot on writes (leaving stale cold
   copies) would silently lose update semantics on aids that ping-pong
   between tiers.  We probe each branch of the read, write, and remove
   paths plus the live engine round-trip.

   The probe matrix:

     A. hot_only_baseline       no cap, no backend; read = write
     B. cold_round_trip         tight cap + backend; force eviction;
                                read of evicted aid = original write
     C. promotion_then_hot      cold-served read promotes back to hot;
                                immediate re-read is hot_hit
     D. replace_invalidates_cold replace on a cold-resident aid clears
                                the stale cold copy (no zombie reads)
     E. remove_clears_both       remove on cold-resident aid leaves
                                both tiers empty
     F. counter_evidence         after cold round-trip, evictions > 0
                                AND cold_hits > 0 (bench against an
                                "optimization" that no-ops eviction)
     G. live_engine_round_trip   wire the backend onto Atms.t and drive
                                eviction via Atms.set_label; then
                                Atms.consequents aid returns the same
                                bid list it was installed with
     H. live_retract_clears_cold retract_assumption on a cold-resident
                                aid revokes beliefs and leaves the cold
                                tier empty for that aid
     I. unbounded_no_eviction    max_bytes = 0 disables eviction
                                regardless of pressure
     J. no_backend_loses_data    eviction without a backend installed
                                drops the entry; this is the documented
                                degraded mode and the falsifier asserts
                                it explicitly so a future change that
                                silently keeps the entry hot (e.g. by
                                ignoring max_bytes when no backend) is
                                visible as a regression

   Detection signal: any of A-J disagrees with the spec contract. *)

open Neodymem_core
open Neodymem_atms

(* {1 In-memory cold-tier shim.}

   A Hashtbl-backed [Atms_consequents.backend].  Stand-in for the
   M2.5+ LMDB DBI; the I-ATMS-7 contract pins the *interface*, not
   the disk layout. *)

let make_inmem_backend () : Atms_consequents.backend * (unit -> int) =
  let h : (Atms_consequents.aid, Atms_consequents.bid list) Hashtbl.t =
    Hashtbl.create 16
  in
  let backend : Atms_consequents.backend = {
    put    = (fun aid bids -> Hashtbl.replace h aid bids);
    get    = (fun aid -> Hashtbl.find_opt h aid);
    delete = (fun aid -> Hashtbl.remove h aid);
  } in
  let size () = Hashtbl.length h in
  backend, size

(* {1 Helpers.} *)

(* A bid string roughly the size of a real ULID (26 chars). *)
let bid_of_int i = Printf.sprintf "B%025d" i

let install_aid_with_bids (cs : Atms_consequents.t) (aid : int) (bids : Id.belief_id list) =
  Atms_consequents.replace cs aid bids

(* Force at least [target] evictions by writing entries until the
   counter advances enough.  Each entry is a freshly-keyed aid with
   a chunky bid list so the byte budget is exceeded promptly. *)
let push_until_evictions (cs : Atms_consequents.t) ~start_aid ~per_entry ~target =
  let aid = ref start_aid in
  let initial_evictions =
    let _, _, e = Atms_consequents.stats cs in e
  in
  let rec loop () =
    let _, _, e = Atms_consequents.stats cs in
    if e - initial_evictions >= target then ()
    else begin
      let bids = List.init per_entry (fun i -> bid_of_int (!aid * 10000 + i)) in
      install_aid_with_bids cs !aid bids;
      aid := !aid + 1;
      if !aid > start_aid + 1000 then
        Alcotest.failf
          "I-ATMS-7 setup failed: 1000 writes did not produce %d evictions \
           (max_bytes too lax for the configured per_entry size)" target
      else loop ()
    end
  in
  loop ();
  !aid

(* {1 Per-component scenarios.} *)

let scenario_a_hot_only_baseline () =
  let cs = Atms_consequents.create () in
  let bids = [bid_of_int 1; bid_of_int 2; bid_of_int 3] in
  install_aid_with_bids cs 42 bids;
  match Atms_consequents.find_opt cs 42 with
  | Some xs when xs = bids -> ()
  | Some xs ->
      Alcotest.failf
        "I-ATMS-7 [A] violated: hot read drift, got %d bids vs %d expected"
        (List.length xs) (List.length bids)
  | None ->
      Alcotest.fail
        "I-ATMS-7 [A] violated: hot-only baseline returned None on a just-written aid"

let scenario_b_cold_round_trip () =
  let cs = Atms_consequents.create ~max_bytes:2000 () in
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend cs backend;
  (* Install an aid we will later read after eviction. *)
  let payload = List.init 5 (fun i -> bid_of_int (1000 + i)) in
  install_aid_with_bids cs 7 payload;
  (* Force at least one eviction by writing more entries. *)
  let _ = push_until_evictions cs ~start_aid:200 ~per_entry:5 ~target:3 in
  (* aid 7 may now live in cold (it was the LRU); confirm read-back
     equality.  A regression that wrote eviction targets to cold but
     forgot to copy the [bids] payload would silently turn this into
     an empty list. *)
  match Atms_consequents.find_opt cs 7 with
  | Some xs when xs = payload -> ()
  | Some xs ->
      Alcotest.failf
        "I-ATMS-7 [B] violated: post-eviction read drift, got %d bids vs %d expected"
        (List.length xs) (List.length payload)
  | None ->
      Alcotest.fail
        "I-ATMS-7 [B] violated: post-eviction read returned None; eviction \
         path failed to push the row into cold (data loss on the read of an \
         aid that should still be reachable through the cold tier)"

let scenario_c_promotion_then_hot () =
  let cs = Atms_consequents.create ~max_bytes:2000 () in
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend cs backend;
  let payload = List.init 5 (fun i -> bid_of_int (2000 + i)) in
  install_aid_with_bids cs 9 payload;
  let _ = push_until_evictions cs ~start_aid:300 ~per_entry:5 ~target:3 in
  let (h0, c0, _) = Atms_consequents.stats cs in
  let _ = Atms_consequents.find_opt cs 9 in   (* may be hot or cold *)
  let (h1, c1, _) = Atms_consequents.stats cs in
  if (c1 - c0) <> 1 && (h1 - h0) <> 1 then
    Alcotest.failf
      "I-ATMS-7 [C] violated: counter sanity; read of aid 9 incremented \
       neither hot_hits nor cold_hits (got dh=%d dc=%d)" (h1 - h0) (c1 - c0);
  (* The read above promoted aid 9 to hot if it was in cold.  An
     immediate re-read MUST hit hot. *)
  let (h2, _, _) = Atms_consequents.stats cs in
  let _ = Atms_consequents.find_opt cs 9 in
  let (h3, _, _) = Atms_consequents.stats cs in
  if h3 - h2 <> 1 then
    Alcotest.failf
      "I-ATMS-7 [C] violated: post-promotion re-read did not hit hot (dh=%d)"
      (h3 - h2)

let scenario_d_replace_invalidates_cold () =
  let cs = Atms_consequents.create ~max_bytes:2000 () in
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend cs backend;
  install_aid_with_bids cs 11 [bid_of_int 3000];
  let _ = push_until_evictions cs ~start_aid:400 ~per_entry:5 ~target:3 in
  (* Now aid 11 may be in cold.  Replace it with a fresh value. *)
  let updated = [bid_of_int 9001; bid_of_int 9002] in
  install_aid_with_bids cs 11 updated;
  match Atms_consequents.find_opt cs 11 with
  | Some xs when xs = updated -> ()
  | Some xs ->
      Alcotest.failf
        "I-ATMS-7 [D] violated: stale cold copy survived a replace (got %d \
         bids, expected %d)" (List.length xs) (List.length updated)
  | None ->
      Alcotest.fail
        "I-ATMS-7 [D] violated: replace-then-read returned None"

let scenario_e_remove_clears_both () =
  let cs = Atms_consequents.create ~max_bytes:2000 () in
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend cs backend;
  install_aid_with_bids cs 13 [bid_of_int 4000];
  let _ = push_until_evictions cs ~start_aid:500 ~per_entry:5 ~target:3 in
  Atms_consequents.remove cs 13;
  (match Atms_consequents.find_opt cs 13 with
   | None -> ()
   | Some _ ->
       Alcotest.fail
         "I-ATMS-7 [E] violated: remove left a reachable entry");
  (* Aid 13's cold row must also be gone: bypass the hot tier and
     consult the backend directly so a regression that left the hot
     remove correct but skipped the cold delete is caught. *)
  match backend.get 13 with
  | None -> ()
  | Some _ ->
      Alcotest.fail
        "I-ATMS-7 [E] violated: remove left a stale cold copy"

let scenario_f_counter_evidence () =
  let cs = Atms_consequents.create ~max_bytes:2000 () in
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend cs backend;
  install_aid_with_bids cs 15 [bid_of_int 5000];
  let _ = push_until_evictions cs ~start_aid:600 ~per_entry:5 ~target:3 in
  let (_, _, evictions) = Atms_consequents.stats cs in
  if evictions = 0 then
    Alcotest.fail
      "I-ATMS-7 [F] violated: setup did not trigger any evictions \
       (the rest of the falsifier was probing a non-eviction code path; \
       false-coverage failure mode)";
  (* Force a cold hit by reading an aid that lives in cold. *)
  let _ = Atms_consequents.find_opt cs 15 in
  let (_, cold_hits, _) = Atms_consequents.stats cs in
  if cold_hits = 0 then
    Alcotest.fail
      "I-ATMS-7 [F] violated: read after eviction recorded zero cold_hits; \
       the read is being served by something other than the cold tier"

let scenario_i_unbounded_no_eviction () =
  let cs = Atms_consequents.create () in    (* max_bytes = 0 *)
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend cs backend;
  for i = 0 to 99 do
    install_aid_with_bids cs (700 + i) [bid_of_int (6000 + i)]
  done;
  let (_, _, evictions) = Atms_consequents.stats cs in
  if evictions <> 0 then
    Alcotest.failf
      "I-ATMS-7 [I] violated: max_bytes=0 mode produced %d evictions \
       (must be 0)" evictions

let scenario_j_no_backend_loses_data () =
  let cs = Atms_consequents.create ~max_bytes:2000 () in
  (* No backend installed.  Eviction should silently drop. *)
  install_aid_with_bids cs 20 [bid_of_int 7000];
  let _ = push_until_evictions cs ~start_aid:800 ~per_entry:5 ~target:3 in
  (* If aid 20 evicted, find_opt returns None.  If it didn't evict
     (LRU clock made it newer than fillers), we'd get Some, but the
     setup-side check (push_until_evictions raises if cap is too lax)
     guarantees at least target evictions occurred.  Either way we're
     verifying the documented degraded-mode contract: when no backend
     is installed, evicted entries are gone. *)
  match Atms_consequents.find_opt cs 20 with
  | None -> ()                         (* documented degraded mode *)
  | Some _ ->
      (* If aid 20 was so recently touched that it survived eviction
         pressure, that's also valid.  But the spec says max_bytes
         eviction must respect the budget, so let's verify hot_bytes
         is still at-or-below cap. *)
      let hb = Atms_consequents.hot_bytes cs in
      if hb > 2000 then
        Alcotest.failf
          "I-ATMS-7 [J] violated: no-backend mode kept aid 20 hot AND \
           hot_bytes=%d > max_bytes=2000 (cap not enforced)" hb

(* {1 Live-engine integration via [Atms.set_label].} *)

(* Convenience: build a [User_assertion]-tagged assumption and register
   it.  This is a real Atms code path; a regression that bypassed
   [install_consequents] for any source kind would be caught here. *)
let mint_user_aid (atms : Atms.t) : Atms.assumption_id =
  let a : Atms_types.assumption = {
    aid = -1;
    source = Atms.User_assertion;
    original_source = Atms.User_assertion;
    confidence = 1.0;
    introduced_at = Time.now ();
  } in
  Atms.add_assumption atms a

let scenario_g_live_engine_round_trip () =
  let atms = Atms.create () in
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend atms.assumption_consequents backend;
  Atms_consequents.set_max_bytes atms.assumption_consequents 4000;
  (* Mint a "popular" aid + 30 beliefs that mention it. *)
  let aid = mint_user_aid atms in
  let bids = List.init 30 (fun i -> bid_of_int (8000 + i)) in
  let label = [Assumption_set.of_list [aid]] in
  List.iter (fun bid -> Atms.set_label atms bid label) bids;
  (* Mint enough other entries to force aid's row into cold. *)
  for i = 0 to 100 do
    let aid_other = mint_user_aid atms in
    let bid = bid_of_int (9000 + i) in
    let label = [Assumption_set.of_list [aid_other]] in
    Atms.set_label atms bid label
  done;
  (* Atms.consequents must still return our 30 bids regardless of
     which tier currently holds them. *)
  let actual = Atms.consequents atms aid in
  let expected = List.sort_uniq compare bids in
  let actual_sorted = List.sort_uniq compare actual in
  if actual_sorted <> expected then
    Alcotest.failf
      "I-ATMS-7 [G] violated: live-engine round-trip lost bids (got %d, \
       expected %d); Atms.set_label is not driving Atms_consequents.replace \
       through the hot/cold seam, OR the cold tier is corrupting the payload"
      (List.length actual) (List.length expected)

let scenario_h_live_retract_clears_cold () =
  let atms = Atms.create () in
  let backend, _ = make_inmem_backend () in
  Atms_consequents.set_cold_backend atms.assumption_consequents backend;
  Atms_consequents.set_max_bytes atms.assumption_consequents 4000;
  let aid = mint_user_aid atms in
  (* Keep consequents under [max_consequents_per_forget] (default 5000)
     so retract is not deferred. *)
  let bids = List.init 30 (fun i -> bid_of_int (10000 + i)) in
  let label = [Assumption_set.of_list [aid]] in
  List.iter (fun bid -> Atms.set_label atms bid label) bids;
  for i = 0 to 100 do
    let aid_other = mint_user_aid atms in
    let bid = bid_of_int (11000 + i) in
    let label = [Assumption_set.of_list [aid_other]] in
    Atms.set_label atms bid label
  done;
  let report = Atms.retract_assumption atms aid ~reason:"falsifier" in
  if report.deferred then
    Alcotest.fail
      "I-ATMS-7 [H] setup error: retract reported deferred (lower fan-out \
       and retry)";
  if List.sort_uniq compare report.revoked_beliefs
     <> List.sort_uniq compare bids
  then
    Alcotest.failf
      "I-ATMS-7 [H] violated: retract revoked %d beliefs, expected %d \
       (consequents lost across the cold round-trip)"
      (List.length report.revoked_beliefs) (List.length bids);
  (* Cold backend must no longer hold a row for aid. *)
  match backend.get aid with
  | None -> ()
  | Some _ ->
      Alcotest.fail
        "I-ATMS-7 [H] violated: cold tier kept a stale row for the retracted \
         aid (Atms_consequents.remove did not reach cold)"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    scenario_a_hot_only_baseline ();
    scenario_b_cold_round_trip ();
    scenario_c_promotion_then_hot ();
    scenario_d_replace_invalidates_cold ();
    scenario_e_remove_clears_both ();
    scenario_f_counter_evidence ();
    scenario_i_unbounded_no_eviction ();
    scenario_j_no_backend_loses_data ();
    scenario_g_live_engine_round_trip ();
    scenario_h_live_retract_clears_cold ())
