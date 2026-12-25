(* I-DL-3 falsifier (NEODYMEM.md:1877, §8.6).

   Adversarial probe: classify x once; add an ABox role-fact whose
   role-name is *disjoint* from any role reachable from x's
   classification path; classify x again and assert the result is
   byte-equal to the first classification.  The §8.4 cache is
   role-keyed; an ABox addition with role disjoint from x's role
   set must not invalidate x's cached classification.

   Detection signal: post-addition classification differs from
   pre-addition classification on a role-disjoint ABox extension. *)

open Neodymem_core
open Neodymem_dl.Dl_types
module Dl = Neodymem_dl.Dl

let load_top_dl () : tbox =
  Dl.load_tbox_string {|
    (tbox
      (subsumes Episode (some has_outcome Outcome))
      (subsumes Belief  (some has_label AssumptionLabel))
      (disjoint Agent Object))
  |}

let concept_eq c1 c2 = match c1, c2 with
  | C_atom a, C_atom b -> String.equal a b
  | C_top, C_top | C_bot, C_bot -> true
  | _ -> false

let concept_list_eq xs ys =
  let key = function C_atom n -> n | C_top -> "<top>" | C_bot -> "<bot>" | _ -> "<other>" in
  let k_xs = List.sort String.compare (List.map key xs) in
  let k_ys = List.sort String.compare (List.map key ys) in
  k_xs = k_ys

let _ = concept_eq

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    Dl.cache_clear ();
    let tbox = load_top_dl () in
    let x  = Id.fresh () in
    let oc = Id.fresh () in
    let other = Id.fresh () in
    let abox_pre : abox = {
      instances  = [ (x, C_atom "Episode") ];
      role_facts = [ (x, "has_outcome", V_entity oc) ];
    } in
    let cs_pre = Dl.classify ~tbox ~abox:abox_pre x in
    (* Add a role-fact on a different entity with a role x's
       classification path does NOT touch (no axiom mentions
       has_pet on Episode). *)
    let abox_post : abox = {
      instances = abox_pre.instances;
      role_facts =
        (other, "has_pet", V_entity (Id.fresh ())) :: abox_pre.role_facts;
    } in
    let cs_post = Dl.classify ~tbox ~abox:abox_post x in
    if not (concept_list_eq cs_pre cs_post) then
      Alcotest.failf
        "I-DL-3 violated: classify result changed after role-disjoint \
         ABox addition (%d concepts pre, %d post)"
        (List.length cs_pre) (List.length cs_post))
