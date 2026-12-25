(* I-ENT-1 falsifier (NEODYMEM.md:2240, §11.6).

   Adversarial probe: insert an entity, then call [Entity.brand_of]
   N=10 times in a row interspersed with read-only operations on the
   same entity store; assert the brand is byte-equal across every
   call.  The "lifetime of e" probe is structurally trivial at the
   OCaml level (the [brand] field is non-mutable on [entity_record]),
   so the falsifier mostly closes the regression-detection gap if a
   future change introduces a brand-rewriting code path (e.g., re-
   resolution).

   Detection signal: any call returns a different brand string. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_entity

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let atms = Atms.create () in
    let entity = Entity.create atms in
    let eid =
      Entity.insert_new entity
        ~brand:"UserId"
        ~surface:"Alice"
        ~description:"falsifier probe entity"
    in
    let baseline = Entity.brand_of entity eid in
    if baseline = "" then
      Alcotest.fail "I-ENT-1: brand_of returned empty on freshly-inserted entity";
    for i = 1 to 10 do
      let cur = Entity.brand_of entity eid in
      if cur <> baseline then
        Alcotest.failf
          "I-ENT-1 violated: brand changed across calls (iter %d): %S vs %S"
          i baseline cur;
      (* Interleave read-only ops to perturb internal state. *)
      let _ = Entity.lookup entity eid in
      let _ = Entity.candidates_for entity ~surface:"Alice" in
      let _ = Entity.is_known_brand entity baseline in
      ()
    done;
    let final = Entity.brand_of entity eid in
    if final <> baseline then
      Alcotest.failf
        "I-ENT-1 violated: brand changed after read-only sweep: %S vs %S"
        baseline final)
