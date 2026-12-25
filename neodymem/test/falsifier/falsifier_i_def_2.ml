(* I-DEF-2 falsifier (NEODYMEM.md:2038, §9.6).

   Adversarial probe: register and fire a default in Real, capture
   the minted aid; retract that aid via [Atms.retract_assumption]
   (simulating a user-assertion contradicting the default's
   consequent); assert that no live label in [atms.belief_label]
   contains the retracted aid in any inner set.

   The spec phrases this as "after user-assertion contradicting d's
   consequent in context ctx, no live label in any descendant of
   ctx contains d's assumption"; at this layer we exercise the
   consequence directly via retract_assumption since the user-
   assertion ▷ contradiction-detection ▷ retract pipeline is the
   M9+ Defaults driver.  M5 retract_assumption alone is the load-
   bearing operation I-DEF-2 verifies.

   Detection signal: the retracted default-introduced aid still
   appears in a live belief_label inner-set after retract. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_defaults

let pat (p : string) : Fluent_pattern.t = {
  Fluent_pattern.predicate = p; args = [];
}

let mk_def () : Defaults.def = {
  def_id        = "did_falsifier_def2";
  name          = "falsifier-def2";
  prereq        = Defaults.Q_holds (pat "p_prereq");
  justification = Defaults.Q_holds (pat "p_just");
  consequent    = {
    fluent = pat "p_csq";
    kind   = Defaults.K_init;
    value  = Some (Ec.V_bool true);
  };
  scope         = Defaults.S_global;
  parameters    = [];
}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let atms = Atms.create () in
    let ec = Ec.create atms in
    let reg = Defaults.create () in
    let d = mk_def () in
    Defaults.register reg d;
    let _bid, aid =
      match Defaults.fire reg d
              ~atms ~ec ~ctx_kind:`Real
              ~ctx_id:Atms.real_context_id
      with
      | Ok x -> x
      | Error _ -> Alcotest.fail "I-DEF-2: fire failed in Real ctx"
    in
    let _ = Atms.retract_assumption atms aid
              ~reason:Atms_nogood.EC_user_constraint in
    Hashtbl.iter (fun bid lab ->
      List.iter (fun (s : Assumption_set.t) ->
        if Assumption_set.mem aid s then
          Alcotest.failf
            "I-DEF-2 violated: retracted default aid=%d still appears in \
             live label inner-set of bid=%s" aid bid) lab)
      atms.belief_label)
