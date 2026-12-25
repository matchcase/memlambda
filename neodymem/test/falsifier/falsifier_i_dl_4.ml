(* I-DL-4 falsifier (NEODYMEM.md:1874, §4.8 / §17.4 row 3526).

   Adversarial input: three sub-probes:
   1. [Top_ontology.add "MyExtConcept"] returns [Ok _].
   2. [Top_ontology.of_string "MyExtConcept"] returns [Some _]
      (the runtime extension table is consulted alongside the
      v1 closed top concepts).
   3. [Top_ontology.add "Event"] (a v1 closed name) returns
      [Error \`Reserved_name]: extensions never overwrite axioms.

   Detection signal: any of the three round-trip checks fails.
   A broken implementation that (a) silently accepted reserved
   names, or (b) failed to consult the extension table on
   [of_string], would trigger this. *)

open Neodymem_core

let extension_name = "_FalsifierIDL4Concept"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    (match Top_ontology.add extension_name with
     | Ok _ -> ()
     | Error `Already_registered -> ()  (* prior run; idempotent re-probe *)
     | Error `Reserved_name ->
         Alcotest.failf "I-DL-4: extension %s rejected as reserved"
           extension_name);
    (match Top_ontology.of_string extension_name with
     | Some _ -> ()
     | None ->
         Alcotest.failf
           "I-DL-4 violated: of_string %s returned None after add"
           extension_name);
    let any_reserved_accepted =
      List.exists (fun axiom_name ->
        match Top_ontology.add axiom_name with
        | Error `Reserved_name -> false
        | Ok _ | Error `Already_registered -> true)
        Top_ontology.all
    in
    if any_reserved_accepted then
      Alcotest.fail
        "I-DL-4 violated: Top_ontology.add accepted a v1 closed name")
