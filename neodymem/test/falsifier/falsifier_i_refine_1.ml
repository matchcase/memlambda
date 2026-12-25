(* I-REFINE-1 falsifier (NEODYMEM.md:2669, §17.4).

   Adversarial probe: exercise the seven lattice-algebra clauses
   pinned by the invariant against [Refinement.{meet, join,
   componentwise_subtype, is_bottom, identifying_violation_component,
   top, bottom}].  Each clause is a separate failure mode:

     (a) [meet bottom r = bottom]
     (b) [join bottom r = r]
     (c) [componentwise_subtype ~sub:bottom ~sup:r = true]
     (d) [componentwise_subtype ~sub:r ~sup:bottom = false] when
         [is_bottom r = false]
     (e) [is_bottom (meet r1 r2)] iff at least one component
         contradicts (probed via two enums with empty intersection)
     (f) [is_bottom (join r1 r2) = false] always
     (g) [identifying_violation_component] returns [None] when
         either input is bottom

   Detection signal: any clause fails. *)

open Neodymem_core

let r_with_enum (xs : string list) : Refinement.t =
  { Refinement.top with enum = Some xs }

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let bot = Refinement.bottom in
    let top = Refinement.top in
    let r_a = r_with_enum [ "x"; "y" ] in
    let r_b = r_with_enum [ "u"; "v" ] in
    (* (a) *)
    if not (Refinement.is_bottom (Refinement.meet bot r_a)) then
      Alcotest.fail "I-REFINE-1 (a) violated: meet bottom r ≠ bottom";
    if not (Refinement.is_bottom (Refinement.meet r_a bot)) then
      Alcotest.fail "I-REFINE-1 (a) violated: meet r bottom ≠ bottom";
    (* (b); for join, [bottom] is the identity. *)
    let jb = Refinement.join bot r_a in
    if Refinement.is_bottom jb then
      Alcotest.fail "I-REFINE-1 (b) violated: join bottom r is bottom";
    (* (c) *)
    if not (Refinement.componentwise_subtype ~sub:bot ~sup:r_a) then
      Alcotest.fail "I-REFINE-1 (c) violated: bottom not subtype of r";
    (* (d) *)
    if Refinement.componentwise_subtype ~sub:r_a ~sup:bot then
      Alcotest.fail "I-REFINE-1 (d) violated: non-bottom r is subtype of bottom";
    (* (e); disjoint enums must produce bottom under meet. *)
    if not (Refinement.is_bottom (Refinement.meet r_a r_b)) then
      Alcotest.fail "I-REFINE-1 (e) violated: meet of disjoint-enum refinements ≠ bottom";
    (* (f); join always non-bottom. *)
    if Refinement.is_bottom (Refinement.join r_a r_b) then
      Alcotest.fail "I-REFINE-1 (f) violated: join produced bottom";
    (* (g); identifying_violation_component returns None when either
       input is already bottom. *)
    (match Refinement.identifying_violation_component bot r_a with
     | None -> ()
     | Some _ ->
         Alcotest.fail
           "I-REFINE-1 (g) violated: identifying_violation_component returned Some on bottom-sub");
    (match Refinement.identifying_violation_component r_a bot with
     | None -> ()
     | Some _ ->
         Alcotest.fail
           "I-REFINE-1 (g) violated: identifying_violation_component returned Some on bottom-sup");
    (* (g); when both inputs are non-bottom AND meet is bottom, returns Some. *)
    (match Refinement.identifying_violation_component r_a r_b with
     | Some _ -> ()
     | None ->
         Alcotest.fail
           "I-REFINE-1 (g) violated: contradictory non-bottom pair returned None");
    (* Sanity: top is reflexive subtype. *)
    if not (Refinement.componentwise_subtype ~sub:top ~sup:top) then
      Alcotest.fail "I-REFINE-1 violated: top not subtype of top")
