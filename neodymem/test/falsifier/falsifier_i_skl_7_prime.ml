(* I-SKL-7' falsifier (NEODYMEM.md:2050, §14.4 + §9.4; replay-time
   clock + ID determinism).

   Adversarial probe: build a sequence of operations on a live engine,
   capturing the log payloads that the substrate's writer would have
   emitted; replay those payloads into a fresh engine via
   [Store.apply_payload]; assert the post-replay engine state is
   byte-identical to the live state.

   The spec contract (NEODYMEM.md:2050):

     > Replay of a log produces byte-identical post-replay state,
     > including identical [aid], [assumption.introduced_at],
     > [belief_id], [event.eid], and [event.happens_at] values.  On
     > replay, [Defaults.fire], [Atms.add_assumption], and [Atms.derive]
     > read these values from the log entry rather than calling the
     > live generators (Id.fresh, Time.now); the live generators are
     > not called inside [Store.apply_payload].

   This M2 falsifier covers the [Atms.add_assumption] half of the
   contract: [L_assumption] payloads carry the original [aid] and
   [introduced_at], and [Atms.install_assumption] (used by
   [Store.apply_payload] in place of [add_assumption]) must honour
   those values exactly.

   The probe matrix:

     A. aids_byte_equal              live and replay produce identical
                                     assumption tables (same aids, same
                                     introduced_at)
     B. labels_byte_equal            belief_label entries after
                                     replaying L_label_update are
                                     byte-equal
     C. retract_byte_equal           replaying L_retract reaches the
                                     same belief_label state as live
     D. next_aid_advanced            post-replay [t.next_aid] >= max
                                     replayed aid + 1, so a subsequent
                                     live add_assumption does not
                                     collide with a replayed aid
     E. counter_evidence             at least one assumption was
                                     replayed via install_assumption,
                                     not synthesized via mint_aid;
                                     defends against a regression
                                     where apply_payload silently
                                     re-mints aids and the test
                                     happens to land on the same
                                     monotone allocation by accident
     F. nogood_at_byte_equal         the recorded nogood's [at] field
                                     must be byte-equal across live and
                                     replay.  Without this branch the
                                     suite missed a real I-SKL-7'
                                     violation: replay reached the same
                                     belief_label state (C) but the
                                     nogood DBI key (canonical-hash
                                     plus [at]) diverged because
                                     [retract_assumption] called
                                     [Time.now] internally.  Per
                                     [[feedback_review_branch_coverage]]
                                     the easy branch (label state) was
                                     covered while the hard branch
                                     (nogood timestamp) was not.

   Detection signal: any scenario disagrees with the byte-equal
   contract. *)

open Neodymem_core
open Neodymem_atms

let bid_of_int i = Printf.sprintf "B%025d" i

(* Build a payload trace from a live trace.  We don't actually open a
   Log file here: the slice 12 surface is [Store.apply_payload : Atms.t
   -> Log.payload -> unit], which lets us pass a list directly.  The
   trace is the *operations* the live engine performed, captured at the
   point of execution. *)
let live_run () =
  let atms = Atms.create () in
  let payloads = ref [] in
  let push p = payloads := p :: !payloads in
  (* 1. Mint three assumptions; capture the L_assumption payloads with
     the actual aids and introduced_at values produced. *)
  let mint src =
    let a : Atms_types.assumption = {
      aid = -1;
      source = src;
      original_source = src;
      confidence = 1.0;
      introduced_at = Time.now ();
    } in
    let aid = Atms.add_assumption atms a in
    let a_final = Hashtbl.find atms.assumptions aid in
    push (Neodymem_store.Log.L_assumption a_final);
    aid
  in
  let aid_a = mint Atms.User_assertion in
  let aid_b = mint Atms.User_assertion in
  let aid_c = mint (Atms.Default "def_xyz") in
  (* 2. Install labels for three beliefs, each depending on a subset of
     the minted aids; capture L_label_update payloads. *)
  let set_lab bid lab =
    Atms.set_label atms bid lab;
    push (Neodymem_store.Log.L_label_update {
            bid; lab;
            ctx = Neodymem_store.Log.Bc_real;
          })
  in
  let bid_1 = bid_of_int 1 in
  let bid_2 = bid_of_int 2 in
  let bid_3 = bid_of_int 3 in
  set_lab bid_1 [Assumption_set.of_list [aid_a]];
  set_lab bid_2 [Assumption_set.of_list [aid_a; aid_b]];
  set_lab bid_3 [Assumption_set.of_list [aid_c]];
  (* 3. Retract one aid; capture L_retract carrying the nogood's
     [at] field so replay can produce a byte-equal nogood record.
     Use a low cap so the synchronous (non-deferred) path runs. *)
  let report = Atms.retract_assumption atms aid_b ~reason:"skl-7'-probe" in
  let at =
    match report.nogoods_recorded with
    | ng :: _ -> ng.Atms_nogood.at
    | [] -> Time.now ()  (* idempotent re-retract; unused on replay *)
  in
  push (Neodymem_store.Log.L_retract
          { aid = aid_b; reason = "skl-7'-probe"; at });
  (atms, List.rev !payloads, [aid_a; aid_b; aid_c], [bid_1; bid_2; bid_3])

let replay_run payloads =
  let atms = Atms.create () in
  List.iter (Neodymem_store.Store.apply_payload atms) payloads;
  atms

(* Compare engine state.  Byte-equality across two [Atms.t] is more
   than the spec demands (we tolerate non-essential ordering
   differences), but the explicit value comparisons below force every
   load-bearing field to match. *)
let assumptions_equal live replay : bool =
  if Hashtbl.length live.Atms.assumptions
     <> Hashtbl.length replay.Atms.assumptions then false
  else
    let mismatch = ref false in
    Hashtbl.iter (fun aid a_live ->
      match Hashtbl.find_opt replay.Atms.assumptions aid with
      | None -> mismatch := true
      | Some a_rep ->
          if a_live.Atms_types.aid <> a_rep.Atms_types.aid
             || Time.compare a_live.introduced_at a_rep.introduced_at <> 0
             || a_live.confidence <> a_rep.confidence
             || a_live.source <> a_rep.source
             || a_live.original_source <> a_rep.original_source
          then mismatch := true
    ) live.assumptions;
    not !mismatch

let labels_equal live replay bids : bool =
  List.for_all (fun bid ->
    Atms.label_of live bid = Atms.label_of replay bid
  ) bids

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let live, payloads, aids, bids = live_run () in
    let replay = replay_run payloads in
    (* A. aids_byte_equal *)
    if not (assumptions_equal live replay) then
      Alcotest.fail
        "I-SKL-7' A: replay assumption table diverged from live";
    (* B. labels_byte_equal: checked against the bids touched by
       [L_label_update] payloads.  C is also covered: bid_2's live
       label is empty after retract; bid_2 in replay must also be
       empty. *)
    if not (labels_equal live replay bids) then
      Alcotest.fail
        "I-SKL-7' B/C: replay belief_label diverged from live";
    (* F. nogood_at_byte_equal: the recorded nogoods on live and
       replay must match in count and in [at] field.  This branch
       defends I-SKL-7' against [retract_assumption] calling
       [Time.now] inside the replay path; without it, B/C pass
       (label state matches) but the persisted nogood DBI keys
       diverge. *)
    let live_ngs = Atms_nogood.all live.nogoods in
    let replay_ngs = Atms_nogood.all replay.nogoods in
    if List.length live_ngs <> List.length replay_ngs then
      Alcotest.failf
        "I-SKL-7' F: nogood count diverged; live=%d replay=%d"
        (List.length live_ngs) (List.length replay_ngs);
    List.iter2 (fun (l : Atms_nogood.t) (r : Atms_nogood.t) ->
      if Time.compare l.at r.at <> 0 then
        Alcotest.fail
          "I-SKL-7' F: replay nogood.at diverged from live nogood.at \
           (Time.now leak inside Store.apply_payload)";
      if not (Assumption_set.equal l.assumptions r.assumptions) then
        Alcotest.fail
          "I-SKL-7' F: replay nogood.assumptions diverged from live"
    ) live_ngs replay_ngs;
    (* D. next_aid_advanced: a fresh live mint after replay must not
       collide with any replayed aid. *)
    let max_aid = List.fold_left max 0 aids in
    if replay.next_aid <= max_aid then
      Alcotest.failf
        "I-SKL-7' D: post-replay next_aid=%d does not advance past max replayed aid=%d"
        replay.next_aid max_aid;
    (* E. counter_evidence: defend against a regression where
       apply_payload re-mints aids and the test happens to land on the
       same monotone allocation by accident.  We probe this by
       installing a 4th live assumption AFTER seeding live with an
       initial gap, and verifying replay reproduces the gap rather
       than allocating densely from 1.  Concretely: skip aid=4 on the
       live side by forging an L_assumption with aid=10 directly, and
       check replay places it at aid=10 (not aid=4). *)
    let gap_payload =
      let a : Atms_types.assumption = {
        aid = 10;
        source = Atms.User_assertion;
        original_source = Atms.User_assertion;
        confidence = 0.5;
        introduced_at = Time.now ();
      } in
      Neodymem_store.Log.L_assumption a
    in
    let gap_replay = Atms.create () in
    Neodymem_store.Store.apply_payload gap_replay gap_payload;
    if not (Hashtbl.mem gap_replay.assumptions 10) then
      Alcotest.fail
        "I-SKL-7' E: replayed L_assumption with aid=10 did not land at aid=10";
    if gap_replay.next_aid <> 11 then
      Alcotest.failf
        "I-SKL-7' E: post-replay next_aid=%d, expected 11 after installing aid=10"
        gap_replay.next_aid)
