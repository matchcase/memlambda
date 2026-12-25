(* I-MOP-1 falsifier (NEODYMEM.md:2490, §17.4).

   Adversarial probe: build a [mop] with one required slot and one
   optional slot; call [Procedural.instantiate] with a binding list
   that omits the required slot.  Assert the result is [Error
   (Type_error _)] with [detail = `Free_variable] surfacing the
   required slot's name.

   This exercises the spec's case (a) "binding's value's runtime
   refinements satisfy slot's static refinements but whose closure
   capture introduces a free variable"; the simpler instance of
   missing-required-binding triggers the same error path.

   Detection signal: instantiate returns Ok, OR returns an error
   variant other than Type_error, OR returns Type_error without
   surfacing the slot name. *)

open Neodymem_core
open Neodymem_procedural

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let dl = Lambda_rtool.Syntax.dummy_loc in
    let mop : Procedural.mop = {
      mop_id   = "mop_falsifier_i_mop_1";
      name     = "i_mop_1";
      slots    = [
        { name = "required_x"; type_expr = Lambda_rtool.Syntax.TString;
          optional = false };
        { name = "optional_y"; type_expr = Lambda_rtool.Syntax.TInt;
          optional = true };
      ];
      body     = Lambda_rtool.Syntax.String (dl, "body");
      pre      = []; post = [];
      metadata = Metadata.make ~author:"falsifier_i_mop_1" ();
    } in
    (* Empty bindings: required slot absent. *)
    match Procedural.instantiate mop ~bindings:[] with
    | Ok _ ->
        Alcotest.fail
          "I-MOP-1 violated: instantiate succeeded with required slot unbound"
    | Error (Neodymem_error.Type_error { slot; detail; _ }) ->
        if slot <> "required_x" then
          Alcotest.failf
            "I-MOP-1 violated: type_error slot=%s; expected required_x" slot;
        (match detail with
         | `Free_variable -> ()  (* healthy *)
         | _ ->
             Alcotest.fail
               "I-MOP-1 violated: type_error detail not `Free_variable for missing slot")
    | Error other ->
        Alcotest.failf
          "I-MOP-1 violated: expected Type_error; got %s"
          (Neodymem_error.to_string other))
