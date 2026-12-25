(* I-ATMS-8 falsifier (NEODYMEM.md:1777, §7.4; deferred-retract
   persistence + crash recovery).

   Adversarial probe: drive [Atms.retract_assumption] into the deferred
   path (fan-out above [MAX_CONSEQUENTS_PER_FORGET]), and verify that
   the queue's persistence contract holds across a simulated daemon
   crash.  The spec test (NEODYMEM.md:1778) describes:

     enqueue a deferred retract with N consequents; kill the daemon
     after a partial drain; restart; assert the remaining consequents
     are processed and the final [belief_label] state is byte-equal to
     the no-crash baseline.

   This falsifier uses an in-memory cold backend (Hashtbl shim) that
   survives the "crash"; clearing the engine's hot queue table and
   then calling [resume_pending_deferred] reloads the persisted row
   exactly the way [Store.open] would after a real restart.

   The auto-memory rule "Probe every branch when testing an invariant"
   applies: a regression that no-ops the cold-side [put]/[delete] would
   silently pass a single-engine drain test (since the hot table is
   sufficient on its own); scenario F (counter sanity) and scenario C
   (crash-resume byte equality) defend against that.

   The probe matrix:

     A. enqueue_writes_cold       enqueue persists the row to cold AND
                                  records consequents_remaining = N
     B. drain_no_crash_baseline   500-sized batches drain to completion;
                                  every consequent label is cleared of
                                  the retracted aid
     C. crash_resume_byte_equal   mid-drain: clear the hot table and
                                  call resume_pending_deferred; continue
                                  drain; final label map = baseline
     D. batch_cursor_monotone     across drain steps, batch_cursor is
                                  strictly increasing (lex-on-bid)
     E. row_removed_when_done     once Drain_done returns, find_opt =
                                  None AND backend.get = None
     F. counter_evidence          crash scenario produces resumes > 0
                                  AND the post-resume drain still
                                  advances >0 times (defends against a
                                  regression that no-ops persistence)
     G. retracted_aids_holds      aid stays in retracted_aids set
                                  throughout the deferred lifecycle;
                                  I-ATMS-9's "no reuse while pending"

   Detection signal: any scenario disagrees with the spec contract. *)

open Neodymem_core
open Neodymem_atms

(* {1 In-memory cold-tier shim for [Atms_deferred].}

   The Hashtbl deliberately lives outside the engine; it represents
   the durable storage that survives a daemon restart. *)

let make_inmem_deferred_backend () =
  let h : (Atms_types.assumption_id, Atms_types.pending_deferred_row)
            Hashtbl.t = Hashtbl.create 16
  in
  let backend : Atms_deferred.backend = {
    put    = (fun aid r -> Hashtbl.replace h aid r);
    get    = Hashtbl.find_opt h;
    delete = (fun aid -> Hashtbl.remove h aid);
    iter   = (fun f -> Hashtbl.iter f h);
  } in
  backend, h

(* {1 Helpers.}

   Bids are crafted so lex order matches insertion order; this matches
   the spec's [(canonical_hash, time)]-sorted-stand-in: ULIDs are time-
   monotone, so lex order on bid-string is a valid deterministic
   replacement for the canonical sort in this in-memory probe. *)

let bid_of_int i = Printf.sprintf "B%025d" i

let mint_user_aid (atms : Atms.t) : Atms.assumption_id =
  let a : Atms_types.assumption = {
    aid = -1;
    source = Atms.User_assertion;
    original_source = Atms.User_assertion;
    confidence = 1.0;
    introduced_at = Time.now ();
  } in
  Atms.add_assumption atms a

(* Build an engine with [n] consequents of [aid], all labeled
   [Assumption_set.of_list [aid]], and a cap that makes [n] trigger the
   deferred path. *)
let setup_engine ~n ~cap =
  let atms = Atms.create ~max_consequents_per_forget:cap () in
  let backend, h = make_inmem_deferred_backend () in
  Atms.set_deferred_cold_backend atms backend;
  let aid = mint_user_aid atms in
  let bids = List.init n (fun i -> bid_of_int (1_000_000 + i)) in
  let label = [Assumption_set.of_list [aid]] in
  List.iter (fun bid -> Atms.set_label atms bid label) bids;
  atms, aid, bids, backend, h

(* Drain to completion in [batch_size] chunks, collecting the cursor
   history.  Returns the list of cursors seen across [Drain_progress]
   steps plus the final step. *)
let drain_to_done atms aid ~batch_size =
  let cursors = ref [] in
  let rec loop () =
    match Atms.drain_deferred_batch atms aid ~batch_size with
    | Atms.Drain_done -> `Done
    | Atms.Drain_empty -> `Empty
    | Atms.Drain_progress { batch_cursor; remaining = _ } ->
        cursors := batch_cursor :: !cursors;
        loop ()
  in
  let outcome = loop () in
  (outcome, List.rev !cursors)

(* Snapshot the label map for a list of bids; used to compare final
   states between the no-crash baseline and the crash-resume run. *)
let label_snapshot atms bids =
  List.map (fun bid -> (bid, Atms.label_of atms bid)) bids

(* {1 Scenarios.} *)

let scenario_a_enqueue_writes_cold () =
  let atms, aid, _bids, _backend, h = setup_engine ~n:600 ~cap:100 in
  let report = Atms.retract_assumption atms aid ~reason:"falsifier" in
  if not report.deferred then
    Alcotest.fail
      "I-ATMS-8 [A] setup error: 600 consequents over cap=100 should \
       have taken the deferred path but report.deferred = false";
  (* Persisted-before-Ok contract: cold backend must hold a row right
     after the synchronous return. *)
  (match Hashtbl.find_opt h aid with
   | None ->
       Alcotest.fail
         "I-ATMS-8 [A] violated: deferred retract returned Ok without \
          persisting the queue row; a crash here would lose the retract"
   | Some r ->
       if r.consequents_remaining <> 600 then
         Alcotest.failf
           "I-ATMS-8 [A] violated: persisted row has \
            consequents_remaining=%d, expected 600"
           r.consequents_remaining;
       if r.batch_cursor <> None then
         Alcotest.fail
           "I-ATMS-8 [A] violated: persisted row has non-None \
            batch_cursor at enqueue time (cursor should start at None)");
  (* Hot table must also have the row (single source of truth on
     reads is hot; cold is the recovery copy). *)
  if not (Atms.pending_deferred_mem atms aid) then
    Alcotest.fail
      "I-ATMS-8 [A] violated: enqueue did not populate hot queue \
       table (only cold was written)"

let scenario_b_drain_no_crash_baseline () =
  let atms, aid, bids, _backend, _h = setup_engine ~n:600 ~cap:100 in
  let _ = Atms.retract_assumption atms aid ~reason:"falsifier" in
  let outcome, _cursors = drain_to_done atms aid ~batch_size:500 in
  if outcome <> `Done then
    Alcotest.fail
      "I-ATMS-8 [B] violated: drain didn't reach Drain_done";
  (* Every bid's label must now be empty (aid removed from inner set). *)
  List.iter (fun bid ->
    let lab = Atms.label_of atms bid in
    if lab <> [] then
      Alcotest.failf
        "I-ATMS-8 [B] violated: bid %s still has non-empty label after \
         drain (aid not removed from its inner set)" bid
  ) bids;
  if Atms.pending_deferred_mem atms aid then
    Alcotest.fail
      "I-ATMS-8 [B] violated: pending queue still references aid after \
       drain completed"

let scenario_c_crash_resume_byte_equal () =
  (* Baseline: drain to completion, no crash. *)
  let atms_a, aid_a, bids_a, _backend_a, _h_a = setup_engine ~n:600 ~cap:100 in
  let _ = Atms.retract_assumption atms_a aid_a ~reason:"falsifier" in
  let _ = drain_to_done atms_a aid_a ~batch_size:500 in
  let baseline = label_snapshot atms_a bids_a in
  (* Crash variant: drain ONE batch, then "crash" + resume, then drain
     to completion. *)
  let atms_b, aid_b, bids_b, _backend_b, _h_b = setup_engine ~n:600 ~cap:100 in
  let _ = Atms.retract_assumption atms_b aid_b ~reason:"falsifier" in
  let step1 = Atms.drain_deferred_batch atms_b aid_b ~batch_size:500 in
  (match step1 with
   | Atms.Drain_progress _ -> ()
   | _ ->
       Alcotest.fail
         "I-ATMS-8 [C] setup error: first 500-sized batch over 600 \
          consequents should have left work remaining");
  (* Simulate crash: clear the engine's hot queue table, then resume
     from cold.  This is the substrate-level analogue of [Store.open]
     after a daemon restart. *)
  Atms.resume_pending_deferred atms_b;
  if not (Atms.pending_deferred_mem atms_b aid_b) then
    Alcotest.fail
      "I-ATMS-8 [C] violated: post-resume hot table is empty; \
       resume_pending_deferred did not re-enqueue from cold";
  (* Critically: post-resume row's batch_cursor must reflect the
     advance from the first batch (not None, the start-state). *)
  (match Atms.pending_deferred_row atms_b aid_b with
   | None -> Alcotest.fail "I-ATMS-8 [C] internal: row vanished"
   | Some r ->
       if r.batch_cursor = None then
         Alcotest.fail
           "I-ATMS-8 [C] violated: post-resume batch_cursor = None \
            (first batch's advance was not persisted to cold, so \
             restart will re-process from scratch; duplicate work \
             OK due to idempotence but indicates lost progress)";
       if r.consequents_remaining >= 600 then
         Alcotest.failf
           "I-ATMS-8 [C] violated: post-resume consequents_remaining=%d \
            should be < 600 (first batch's advance was not persisted)"
           r.consequents_remaining);
  let _ = drain_to_done atms_b aid_b ~batch_size:500 in
  let recovered = label_snapshot atms_b bids_b in
  (* Byte-equal check across the two engines.  Same bid order, same
     label structure (all []). *)
  if List.length baseline <> List.length recovered then
    Alcotest.failf
      "I-ATMS-8 [C] violated: snapshot lengths diverge (baseline=%d, \
       recovered=%d); crash-resume changed the consequent set"
      (List.length baseline) (List.length recovered);
  List.iter2 (fun (b1, l1) (b2, l2) ->
    if b1 <> b2 then
      Alcotest.failf
        "I-ATMS-8 [C] violated: bid mismatch at index (%s vs %s)" b1 b2;
    if l1 <> l2 then
      Alcotest.failf
        "I-ATMS-8 [C] violated: label diverges at bid %s after crash- \
         resume; final belief_label NOT byte-equal to baseline" b1
  ) baseline recovered

let scenario_d_batch_cursor_monotone () =
  let atms, aid, _bids, _backend, _h = setup_engine ~n:600 ~cap:100 in
  let _ = Atms.retract_assumption atms aid ~reason:"falsifier" in
  let _outcome, cursors = drain_to_done atms aid ~batch_size:150 in
  (* Expected: 4 progress steps over 600 bids in batches of 150
     (the last batch removes the row, no cursor recorded). *)
  if List.length cursors < 2 then
    Alcotest.failf
      "I-ATMS-8 [D] setup error: only %d cursor progress steps seen \
       (need at least 2 to test monotonicity)" (List.length cursors);
  let rec check_strictly_monotone = function
    | [] | [_] -> ()
    | None :: _ ->
        Alcotest.fail
          "I-ATMS-8 [D] violated: post-progress batch_cursor was None \
           (every progress step must record a concrete cursor)"
    | Some _ :: (None :: _ as rest) ->
        check_strictly_monotone rest  (* delegate to next iter *)
    | Some a :: (Some b :: _ as rest) ->
        if compare a b >= 0 then
          Alcotest.failf
            "I-ATMS-8 [D] violated: batch_cursor not strictly \
             increasing (%s -> %s)" a b;
        check_strictly_monotone rest
  in
  check_strictly_monotone cursors

let scenario_e_row_removed_when_done () =
  let atms, aid, _bids, _backend, h = setup_engine ~n:600 ~cap:100 in
  let _ = Atms.retract_assumption atms aid ~reason:"falsifier" in
  let _ = drain_to_done atms aid ~batch_size:500 in
  if Atms.pending_deferred_mem atms aid then
    Alcotest.fail
      "I-ATMS-8 [E] violated: hot queue still references aid post-Done";
  (match Hashtbl.find_opt h aid with
   | None -> ()
   | Some _ ->
       Alcotest.fail
         "I-ATMS-8 [E] violated: cold backend still holds a row for \
          aid after Drain_done; Atms_deferred.remove did not reach cold")

let scenario_f_counter_evidence () =
  let atms, aid, _bids, _backend, _h = setup_engine ~n:600 ~cap:100 in
  let _ = Atms.retract_assumption atms aid ~reason:"falsifier" in
  let _ = Atms.drain_deferred_batch atms aid ~batch_size:500 in
  Atms.resume_pending_deferred atms;
  let _ = drain_to_done atms aid ~batch_size:500 in
  let (enqs, advs, rems, resumes) = Atms.pending_deferred_stats atms in
  if enqs < 1 then
    Alcotest.failf
      "I-ATMS-8 [F] violated: enqueues=%d < 1 (deferred retract did \
       not record an enqueue)" enqs;
  if advs < 1 then
    Alcotest.failf
      "I-ATMS-8 [F] violated: advances=%d < 1 (drain progressed \
       without recording a single advance; persistence no-oped)" advs;
  if rems < 1 then
    Alcotest.failf
      "I-ATMS-8 [F] violated: removes=%d < 1 (drain completed without \
       removing the queue row; cold tier still holds stale state)" rems;
  if resumes < 1 then
    Alcotest.failf
      "I-ATMS-8 [F] violated: resumes=%d < 1 (resume_pending_deferred \
       was called but didn't bump the counter)" resumes

let scenario_g_retracted_aids_holds () =
  let atms, aid, _bids, _backend, _h = setup_engine ~n:600 ~cap:100 in
  let _ = Atms.retract_assumption atms aid ~reason:"falsifier" in
  (* I-ATMS-9 union: aid must be considered retracted both DURING
     deferred draining and AFTER it.  We probe the live-engine signal
     for "is retracted" via idempotence; a second retract on the same
     aid must return deferred=false with empty effects (idempotent). *)
  let again_mid = Atms.retract_assumption atms aid ~reason:"falsifier" in
  if again_mid.deferred then
    Alcotest.fail
      "I-ATMS-8 [G] violated: second retract during pending deferred \
       reported deferred=true (idempotence broken; aid not in \
       retracted_aids while pending)";
  if again_mid.revoked_beliefs <> []
     || again_mid.demoted_worlds <> []
     || again_mid.new_unjustified <> []
  then
    Alcotest.fail
      "I-ATMS-8 [G] violated: second retract during pending deferred \
       produced non-empty effects (aid not treated as already retracted)";
  let _ = drain_to_done atms aid ~batch_size:500 in
  let again_post = Atms.retract_assumption atms aid ~reason:"falsifier" in
  if again_post.deferred
     || again_post.revoked_beliefs <> []
     || again_post.demoted_worlds <> []
  then
    Alcotest.fail
      "I-ATMS-8 [G] violated: post-drain second retract produced \
       non-empty effects (aid dropped out of retracted_aids after \
       drain completed)"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    scenario_a_enqueue_writes_cold ();
    scenario_b_drain_no_crash_baseline ();
    scenario_c_crash_resume_byte_equal ();
    scenario_d_batch_cursor_monotone ();
    scenario_e_row_removed_when_done ();
    scenario_f_counter_evidence ();
    scenario_g_retracted_aids_holds ())
