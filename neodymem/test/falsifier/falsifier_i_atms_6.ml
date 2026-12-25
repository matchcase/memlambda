(* I-ATMS-6 falsifier (NEODYMEM.md:1771).

   Adversarial input: install [aid] on a belief's label, retract once,
   then retract a SECOND time on the same [aid].  The substrate must
   treat the second call as a no-op; empty [retraction_report] fields,
   no fresh nogood entry, no fresh world demotion.

   Detection signal: second call returns a non-empty
   [retraction_report] (revoked_beliefs / demoted_worlds /
   new_unjustified / nogoods_recorded all must be []; [deferred = false]).
   A broken implementation that re-walks the (now empty) consequents
   could legitimately return [revoked = []] but might still re-record a
   nogood; both are forbidden. *)

open Neodymem_atms

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let t = Atms.create () in
    let a : Atms.assumption = {
      aid             = -1;
      source          = User_assertion;
      original_source = User_assertion;
      confidence      = 0.9;
      introduced_at   = Neodymem_core.Time.now ();
    } in
    let aid = Atms.add_assumption t a in
    let bid = "test_bid_i_atms_6" in
    Atms.set_label t bid [ Assumption_set.of_list [ aid ] ];
    let _first = Atms.retract_assumption t aid ~reason:"falsifier-1" in
    let second = Atms.retract_assumption t aid ~reason:"falsifier-2" in
    let bad =
      second.revoked_beliefs <> []
      || second.demoted_worlds <> []
      || second.new_unjustified <> []
      || second.nogoods_recorded <> []
      || second.deferred
    in
    if bad then
      Alcotest.fail
        "I-ATMS-6 violated: second retract returned non-empty report")
