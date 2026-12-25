(* I-BRAND-2 falsifier (NEODYMEM.md:2657, §14.4).

   Adversarial probe: craft a log payload sequence where an
   [L_label_update] references a [Hypothetical _]-tagged aid in what
   would be a Real-context belief's label.  The live engine cannot
   produce such a sequence (I-ATMS-4 prevents Hypothetical aids from
   entering any Real-context label on the live path), so a well-formed
   log never contains it.  A corrupted log or a maliciously-
   constructed snapshot can.  Replay MUST abort with
   [Replay_aborted { kind = "replay_brand_violation"; ... }].

   The probe matrix:

     A. brand_aborts_at_replay      replay raises Replay_aborted with
                                    kind = "replay_brand_violation"
                                    when the crafted payload is applied
                                    (Bc_real bid with Hypothetical aid)
     B. user_assertion_not_flagged  a non-adversarial payload (Bc_real
                                    bid; label references a
                                    User_assertion aid) replays cleanly:
                                    defends against a regression that
                                    over-rejects any aid
     C. abort_carries_payload       the raised exception carries the
                                    offending [aid] and [bid] so audit
                                    emission downstream can identify
                                    the violator
     D. hypothetical_ctx_exempt     a Bc_hypothetical c bid whose label
                                    contains a Hypothetical-source aid
                                    from the SAME context c MUST replay
                                    cleanly.  Spec NEODYMEM.md:1336
                                    gates the check on Real-context
                                    only; cross-context Hypothetical
                                    bleed is I-BRAND-1's surface, not
                                    I-BRAND-2's.  Without this branch
                                    the suite missed a real spec
                                    deviation: the check was firing on
                                    every L_label_update regardless of
                                    bid context, an over-rejection.
                                    Per [[feedback_review_branch_coverage]]
                                    the easy branch (Bc_real abort) was
                                    covered while the hard branch
                                    (Bc_hypothetical pass-through) was
                                    not.

   Detection signal: any scenario disagrees with §5.3's replay-abort
   contract. *)

open Neodymem_core
open Neodymem_atms

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->

    (* Scenario A: forge an L_assumption with Hypothetical source, then
       an L_label_update referencing it.  Replay must abort. *)
    let atms = Atms.create () in
    let hyp_aid = 7 in
    let hyp_assumption : Atms_types.assumption = {
      aid = hyp_aid;
      source = Hypothetical "01H_FORGED_CTX_FOR_BRAND2_PROBE";
      original_source = Hypothetical "01H_FORGED_CTX_FOR_BRAND2_PROBE";
      confidence = 1.0;
      introduced_at = Time.now ();
    } in
    Neodymem_store.Store.apply_payload atms
      (Neodymem_store.Log.L_assumption hyp_assumption);
    let bid = "B_FORGED_REAL_BID_FOR_BRAND2" in
    let lab = [[hyp_aid]] in
    let crafted_payload =
      Neodymem_store.Log.L_label_update {
        bid;
        lab;
        ctx = Neodymem_store.Log.Bc_real;
      }
    in
    let aborted =
      try
        Neodymem_store.Store.apply_payload atms crafted_payload;
        false
      with
      | Neodymem_store.Store.Replay_aborted { kind; aid; bid = b; offset = _ } ->
          if kind <> "replay_brand_violation" then
            Alcotest.failf
              "I-BRAND-2 A: expected kind=replay_brand_violation, got %s" kind;
          if aid <> hyp_aid then
            Alcotest.failf
              "I-BRAND-2 C: expected aid=%d in exn, got aid=%d" hyp_aid aid;
          if b <> bid then
            Alcotest.failf
              "I-BRAND-2 C: expected bid=%s in exn, got bid=%s" bid b;
          true
    in
    if not aborted then
      Alcotest.fail
        "I-BRAND-2 A: replay did NOT abort on Hypothetical-aid label update";

    (* Scenario B: non-adversarial payload replays cleanly.  This
       defends against a regression that aborts on ALL L_label_update
       payloads (e.g. by short-circuiting on the lab having any aids
       at all). *)
    let atms2 = Atms.create () in
    let user_aid = 3 in
    let user_assumption : Atms_types.assumption = {
      aid = user_aid;
      source = User_assertion;
      original_source = User_assertion;
      confidence = 1.0;
      introduced_at = Time.now ();
    } in
    Neodymem_store.Store.apply_payload atms2
      (Neodymem_store.Log.L_assumption user_assumption);
    (try
       Neodymem_store.Store.apply_payload atms2
         (Neodymem_store.Log.L_label_update {
            bid = "B_CLEAN_USER";
            lab = [[user_aid]];
            ctx = Neodymem_store.Log.Bc_real;
          })
     with
     | Neodymem_store.Store.Replay_aborted _ ->
         Alcotest.fail
           "I-BRAND-2 B: over-rejected User_assertion aid in L_label_update");

    (* Scenario D: Hypothetical-context bid with a same-context
       Hypothetical-source aid in its label.  Per spec §14.4
       (NEODYMEM.md:1336), the check fires only on Real-context bids;
       Hypothetical-context labels are exempt.  Replay MUST NOT abort.
       Without this branch the suite missed a real over-rejection: the
       check was firing on every L_label_update regardless of bid
       context. *)
    let atms3 = Atms.create () in
    let ctx_id = "01H_HYP_CTX_FOR_BRAND2_D" in
    let hyp_d_aid = 11 in
    let hyp_d : Atms_types.assumption = {
      aid = hyp_d_aid;
      source = Hypothetical ctx_id;
      original_source = Hypothetical ctx_id;
      confidence = 1.0;
      introduced_at = Time.now ();
    } in
    Neodymem_store.Store.apply_payload atms3
      (Neodymem_store.Log.L_assumption hyp_d);
    (try
       Neodymem_store.Store.apply_payload atms3
         (Neodymem_store.Log.L_label_update {
            bid = "B_HYP_CTX_BID_FOR_BRAND2_D";
            lab = [[hyp_d_aid]];
            ctx = Neodymem_store.Log.Bc_hypothetical ctx_id;
          })
     with
     | Neodymem_store.Store.Replay_aborted _ ->
         Alcotest.fail
           "I-BRAND-2 D: over-rejected Hypothetical-context label \
            update (spec §14.4 exempts Bc_hypothetical bids)"))
