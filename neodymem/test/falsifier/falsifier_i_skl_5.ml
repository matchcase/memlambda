(* I-SKL-5 falsifier (NEODYMEM.md:2644, §14.4).

   Adversarial probe: register a Skill, call [Skill.Invoke.invoke]
   with non-trivial [slot_refinements] (param refinements that
   declare per-slot enum / range constraints), capture the
   constructed [ToolCall] event via the [on_tool_call] hook, and
   for each captured arg-role assert that its value's runtime
   refinement [R_arg] is [componentwise_subtype] of the corresponding
   declared [R_param].

   I-SKL-5 is the load-bearing claim that the §14.2 ToolCall-event
   construction preserves refinements: when a Skill argument has
   passed phase-1 (refinement subtype check), the event built from
   that arg must continue to satisfy the same subtype relation.  A
   regression in [build_tool_call_event] that swapped arg order,
   stripped refinements, or coerced via [Refinement.top] would be
   caught here.

   Detection signal: the captured event has fewer roles than args,
   role order is wrong, or any [R_arg] fails [componentwise_subtype]
   against [R_param]. *)

open Neodymem_core
open Neodymem_skill

(* Build a slot refinement with an enum constraint; narrow but
   non-trivial; subtype-checking against a less-narrow value passes. *)
let enum_refinement (xs : string list) : Refinement.t =
  { Refinement.top with enum = Some xs }

let range_refinement (lo, hi) : Refinement.t =
  { Refinement.top with range = Some (Int64.of_int lo, Int64.of_int hi) }

let make_skill () : Skill.t =
  let dl = Lambda_rtool.Syntax.dummy_loc in
  {
    sid      = "01H000000000000000000SKL5A";
    name     = "falsifier_i_skl_5_skill";
    sig_     = Lambda_rtool.Syntax.TString;
    body     = Lambda_rtool.Syntax.String (dl, "ok");
    pre      = []; post = [];
    metadata = Metadata.make ~author:"falsifier_i_skl_5" ();
  }

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let registry = Skill_registry.create () in
    let skill = make_skill () in
    let _sid : Id.skill_id = Skill_registry.register registry skill in

    (* Three slots, each with a distinct refinement shape; enum,
       range, and a {top} for completeness so the falsifier exercises
       the path where R_param = top (everything ⊆ top). *)
    let slot_refinements = [
      enum_refinement ["alpha"; "beta"; "gamma"];
      range_refinement (0, 100);
      Refinement.top;
    ] in
    let slot_names = ["choice"; "count"; "free"] in

    (* Args: each one's refinement is a strict subset of its slot's
       declared refinement, so phase-1 check passes. *)
    let arg0 =
      Neo_d.v_string_with_refinements ~s:"alpha"
        ~refinements:(enum_refinement ["alpha"]) in
    let arg1 =
      Neo_d.v_int_with_refinements ~i:42L
        ~refinements:(range_refinement (40, 50)) in
    let arg2 = Neo_d.v_string_plain "free-form" in
    let args = [arg0; arg1; arg2] in

    (* Capture the constructed ToolCall event. *)
    let captured : Neo_d.event option ref = ref None in
    let on_tool_call (ev : Neo_d.event) = captured := Some ev in

    (match Invoke.invoke ~on_tool_call ~registry ~skill ~args
             ~slot_refinements ~slot_names ()
     with
     | Ok _ -> ()
     | Error e ->
         Alcotest.failf
           "I-SKL-5 violated: invoke returned Error %s; \
            phase-1 refinement check should have passed"
           (Neodymem_error.to_string e));

    let event =
      match !captured with
      | Some e -> e
      | None ->
          Alcotest.fail
            "I-SKL-5 violated: on_tool_call hook never fired; \
             ToolCall event was not constructed"
    in

    (* event.roles is [(tool_role; arg_role_0; arg_role_1; arg_role_2)];
       the first role is the tool-name role minted in build_tool_call_event;
       the remaining roles correspond to the arg list. *)
    let arg_roles =
      match event.roles with
      | _tool_role :: arg_rest -> arg_rest
      | [] ->
          Alcotest.fail
            "I-SKL-5 violated: event.roles is empty; expected \
             tool role + per-arg roles"
    in

    if List.length arg_roles <> List.length args then
      Alcotest.failf
        "I-SKL-5 violated: event has %d arg roles; expected %d"
        (List.length arg_roles) (List.length args);

    (* For each (R_arg, R_param) pair, assert componentwise_subtype.
       This is the load-bearing claim of I-SKL-5. *)
    List.iteri (fun i (_role_kind, arg_value) ->
      let r_arg   = Neo_d.refinements_of_value arg_value in
      let r_param = List.nth slot_refinements i in
      if not (Refinement.componentwise_subtype ~sub:r_arg ~sup:r_param) then
        Alcotest.failf
          "I-SKL-5 violated: arg %d (slot=%s) has R_arg ⊄ R_param"
          i (List.nth slot_names i)) arg_roles)
