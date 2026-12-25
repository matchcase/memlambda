(* I-ATMS-9 falsifier (NEODYMEM.md:1780, §7.4).

   Adversarial probe: an [assumption_id] minted and retracted in
   sequence must NOT be re-allocated by the next [add_assumption]
   call, even though the slot in [t.assumptions] still references
   the now-retracted aid.  We mint, retract, mint again, and assert
   the second aid is strictly greater than the first.

   The spec carve-out (clause b: "or present as a key in
   [pending_deferred_retracts]") is checked by the deferred-retract
   path which lands in M9 follow-on; the "live in any focused
   world's assumption_set" clause (a) is what this falsifier
   exercises directly.

   Detection signal: aid_2 ≤ aid_1 (i.e., the slot was reused). *)

open Neodymem_core
open Neodymem_atms

let mk_assumption ~kind () : Atms_types.assumption = {
  aid = -1;
  source = (match kind with
    | `User -> Atms_types.User_assertion
    | `Tool -> Atms_types.Tool_result (Id.fresh ()));
  original_source = (match kind with
    | `User -> Atms_types.User_assertion
    | `Tool -> Atms_types.Tool_result (Id.fresh ()));
  confidence = 1.0;
  introduced_at = Time.now ();
}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let t = Atms.create () in
    let aid_1 = Atms.add_assumption t (mk_assumption ~kind:`User ()) in
    let _ = Atms.retract_assumption t aid_1
              ~reason:Atms_nogood.EC_user_constraint in
    let aid_2 = Atms.add_assumption t (mk_assumption ~kind:`Tool ()) in
    if aid_2 <= aid_1 then
      Alcotest.failf
        "I-ATMS-9 violated: retracted aid %d was reused as %d \
         on next add_assumption" aid_1 aid_2;
    (* Defence-in-depth: a third call must continue strictly increasing. *)
    let aid_3 = Atms.add_assumption t (mk_assumption ~kind:`User ()) in
    if aid_3 <= aid_2 then
      Alcotest.failf
        "I-ATMS-9 violated: aid sequence not monotone (%d -> %d)" aid_2 aid_3)
