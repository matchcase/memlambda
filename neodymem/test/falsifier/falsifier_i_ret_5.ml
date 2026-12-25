(* I-RET-5 falsifier (NEODYMEM.md:2409, §12.6).

   Adversarial probe: populate the Ann index in two different
   "physical" orders that mimic LMDB B-tree perturbation:

   - Run A: insert N entries in lexicographic bid order.
   - Run B: clear; insert in reverse-lex order; then delete every
     other bid and re-insert it (the spec's "deliberate fragmentation
     via interleaved inserts/deletes" pattern, NEODYMEM.md:3485).

   Both runs produce identical *logical* content (same bids → same
   vectors).  Run [Ann.recall ~k] on each and assert byte-equal
   results.

   The substrate's I-RET-5 mechanism is the canonical-key sort in
   [Ann.top_k] (lib/retrieve/ann.ml:88–99): tie-break by bid asc so
   Hashtbl.fold ordering (which can flip after rehash, deletion, or
   compaction) never leaks into the public output.

   Detection signal: the two recall result lists differ.  A
   regression that dropped the [String.compare b1 b2] tie-breaker
   (or replaced [List.sort] with the Hashtbl.fold order directly)
   would be caught here. *)

open Neodymem_retrieve

let n_entries = 64
let k         = 32

(* Use the substrate's default mock embedding so query and entries
   live in the same vector space.  Each bid's "text" is a stable
   short string; distinct bids → distinct vectors, but with enough
   coincidence on individual cosine scores to exercise the tie-break
   path that I-RET-5 pins. *)
let vector_for_bid (i : int) : float array =
  !Neodymem_retrieve.Embedding.embed
    (Printf.sprintf "ret5_payload_%d" (i mod 8))

let bid_of (i : int) : string =
  Printf.sprintf "bid_ret5_%04d" i

let populate_in_order (order : int list) =
  Ann.clear ();
  List.iter (fun i ->
    Ann.add ~bid:(bid_of i) ~vector:(vector_for_bid i)) order

let fragment_via_interleave (order : int list) =
  Ann.clear ();
  List.iter (fun i ->
    Ann.add ~bid:(bid_of i) ~vector:(vector_for_bid i)) order;
  (* Delete every other entry and re-insert in different order. *)
  let evens = List.filter (fun i -> i mod 2 = 0) order in
  List.iter (fun i -> Ann.remove (bid_of i)) evens;
  let evens_perturbed = List.rev evens in
  List.iter (fun i ->
    Ann.add ~bid:(bid_of i) ~vector:(vector_for_bid i)) evens_perturbed

let capture_recall () =
  Ann.recall ~query:"i-ret-5 falsifier query" ~k ()

let result_eq (a : (string * float) list) (b : (string * float) list) =
  if List.length a <> List.length b then false
  else
    List.for_all2 (fun (b1, s1) (b2, s2) ->
      String.equal b1 b2 && s1 = s2) a b

let result_to_string r =
  String.concat ";"
    (List.map (fun (b, s) -> Printf.sprintf "%s=%.6f" b s) r)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let lex_order = List.init n_entries (fun i -> i) in
    let rev_order = List.rev lex_order in
    populate_in_order lex_order;
    let r_a = capture_recall () in
    fragment_via_interleave rev_order;
    let r_b = capture_recall () in
    Ann.clear ();
    if not (result_eq r_a r_b) then
      Alcotest.failf
        "I-RET-5 violated: recall results differ across insertion \
         perturbation.\n  run_A: %s\n  run_B: %s"
        (result_to_string r_a) (result_to_string r_b))
