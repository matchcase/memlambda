(* I-DL-1 falsifier (NEODYMEM.md:1868, §8.6).

   Adversarial probe: build a small TBox + ABox where [x : Episode]
   is the only ABox instance fact, with the spec's Episode ⊑
   ∃has_outcome.Outcome axiom and a [has_outcome] role-fact.  Call
   [Dl.classify ~tbox ~abox x]; for every concept C in the result,
   assert [Dl.subsumes ~tbox ~sub:(C_atom "Episode") ~sup:C] holds.

   The substantive failure mode this catches: a regression where
   classify returns a concept that is NOT a supertype of x's most
   specific class (e.g., classifies x as Object when x : Agent and
   Agent ⊓ Object = ⊥).  Defence-in-depth: assert classify never
   returns a concept disjoint with [Episode]'s declared supertypes. *)

open Neodymem_core
open Neodymem_dl.Dl_types
module Dl = Neodymem_dl.Dl

let load_tbox () : tbox =
  Dl.load_tbox_string {|
    (tbox
      (subsumes Episode (some has_outcome Outcome))
      (subsumes Belief  (some has_label AssumptionLabel))
      (disjoint Agent Object))
  |}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    Dl.cache_clear ();
    let tbox = load_tbox () in
    let x  = Id.fresh () in
    let oc = Id.fresh () in
    let abox : abox = {
      instances = [ (x, C_atom "Episode") ];
      role_facts = [ (x, "has_outcome", V_entity oc) ];
    } in
    let cs = Dl.classify ~tbox ~abox x in
    if cs = [] then
      Alcotest.fail "I-DL-1 violated: classify returned no concepts on x:Episode";
    (* Every returned concept must be a supertype of Episode under tbox. *)
    List.iter (fun c ->
      if not (Dl.subsumes ~tbox ~sub:(C_atom "Episode") ~sup:c) then
        Alcotest.failf
          "I-DL-1 violated: classify returned %s but tbox does NOT prove \
           Episode ⊑ %s"
          (match c with C_atom n -> n | _ -> "<non-atom>")
          (match c with C_atom n -> n | _ -> "<non-atom>")) cs;
    (* Defence-in-depth: classify must NOT return Agent or Object;
       neither is a supertype of Episode under this tbox. *)
    List.iter (fun c ->
      match c with
      | C_atom "Agent" | C_atom "Object" ->
          Alcotest.failf
            "I-DL-1 violated: classify returned %s on x:Episode (no axiom links them)"
            (match c with C_atom n -> n | _ -> "?")
      | _ -> ()) cs)
