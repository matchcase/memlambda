(* I-ENT-2 falsifier (NEODYMEM.md:2243, §11.6).

   Adversarial probe: under fixed-embedding-model, LLM-disabled
   conditions, [Entity.resolve] is deterministic.  We probe two
   surfaces three times each, interleaved, and assert every
   resolution returns the same variant + payload.

   Detection signal: any pair of resolve calls on the same
   (surface, hint) returns differing results. *)

open Neodymem_atms
open Neodymem_entity

let resolution_eq (a : Entity.resolution) (b : Entity.resolution) : bool =
  match a, b with
  | `Existing x, `Existing y -> x = y
  | `New x, `New y -> x = y
  | `Ambiguous xs, `Ambiguous ys -> xs = ys
  | _ -> false

let resolution_str (r : Entity.resolution) : string =
  match r with
  | `Existing eid -> Printf.sprintf "Existing(%s)" eid
  | `New eid -> Printf.sprintf "New(%s)" eid
  | `Ambiguous es ->
      Printf.sprintf "Ambiguous(%s)" (String.concat "," es)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let atms = Atms.create () in
    let entity = Entity.create atms in
    (* Pre-populate two distinct entities with the same surface "alice"
       so the second resolve returns Ambiguous. *)
    let _ : _ =
      Entity.insert_new entity ~brand:"UserId"
        ~surface:"bob" ~description:"first bob"
    in
    let _ : _ =
      Entity.insert_new entity ~brand:"UserId"
        ~surface:"alice" ~description:"first alice"
    in
    let _ : _ =
      Entity.insert_new entity ~brand:"UserId"
        ~surface:"alice" ~description:"second alice"
    in
    (* "bob" → unique → Existing; deterministic on repeated call. *)
    let r_bob_1 = Entity.resolve entity ~surface:"bob" ~hint:None in
    let r_bob_2 = Entity.resolve entity ~surface:"bob" ~hint:None in
    if not (resolution_eq r_bob_1 r_bob_2) then
      Alcotest.failf
        "I-ENT-2 violated: resolve(\"bob\") differed: %s vs %s"
        (resolution_str r_bob_1) (resolution_str r_bob_2);

    (* "alice" → 2 candidates → Ambiguous.  Third call should agree. *)
    let r_a_1 = Entity.resolve entity ~surface:"alice" ~hint:None in
    let r_a_2 = Entity.resolve entity ~surface:"alice" ~hint:None in
    let r_a_3 = Entity.resolve entity ~surface:"alice" ~hint:None in
    if not (resolution_eq r_a_1 r_a_2) then
      Alcotest.failf
        "I-ENT-2 violated: resolve(\"alice\") differed (call 1 vs 2): \
         %s vs %s"
        (resolution_str r_a_1) (resolution_str r_a_2);
    if not (resolution_eq r_a_2 r_a_3) then
      Alcotest.failf
        "I-ENT-2 violated: resolve(\"alice\") differed (call 2 vs 3): \
         %s vs %s"
        (resolution_str r_a_2) (resolution_str r_a_3))
