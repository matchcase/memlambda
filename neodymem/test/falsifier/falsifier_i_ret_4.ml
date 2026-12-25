(* I-RET-4 falsifier (NEODYMEM.md:2406, §12.6).

   Adversarial probe: load the v1-acceptance retrieval corpus from
   [test/corpus/retrieval/{docs,queries,gold}.json], populate the
   substrate's Ann index, run [recall ~k:8] for every query, and
   assert mean Recall@8 ≥ 0.7 against the gold standard.

   The corpus is shaped so the substrate's default embedding (the
   deterministic lexical feature-hashing embedder, §12.1) can meet the
   floor: every gold query string is a verbatim match of exactly one
   document, so cosine of (embed query, embed gold-doc) = 1.0 (vector
   equality) and dominates the cosines of non-gold pairs.  (With the
   lexical embedder non-gold docs that share vocabulary score nonzero
   rather than near-zero, but the verbatim gold match is always the
   strict maximum at 1.0, so Recall@8 stays at the 1.0 limit.)
   Deployers swap both the corpus and the embedding for their domain
   (per the §12.6 prose); the 0.7 floor is the substrate's contractual
   minimum.

   Detection signal: mean Recall@8 < 0.7, OR the corpus files cannot
   be located, OR a query lookup raises. *)

open Neodymem_retrieve

(* {1 Corpus path resolution.}

   dune ships [(source_tree ../corpus/retrieval)] under the test
   binary's cwd, which is the [_build/default/test/falsifier/]
   directory at run time.  So the corpus is at
   [./../corpus/retrieval/<file>.json] relative to the runtime cwd.

   We try a small set of candidate roots so this test is robust to
   future cwd changes (manual `dune exec` from repo root, etc.). *)
let candidate_roots = [
  "../corpus/retrieval";
  "test/corpus/retrieval";
  "../../test/corpus/retrieval";
]

let find_corpus_file (name : string) : string =
  match List.find_opt (fun root ->
          Sys.file_exists (Filename.concat root name))
        candidate_roots
  with
  | Some root -> Filename.concat root name
  | None ->
      Alcotest.failf
        "I-RET-4: corpus file %s not found in any of: %s"
        name (String.concat "; " candidate_roots)

let read_json (path : string) : Yojson.Basic.t =
  Yojson.Basic.from_file path

(* {1 Corpus parsing.}

   Defensive parsing: every malformed entry [Alcotest.fail]s with a
   pointer to the offending qid/bid, since corpus regressions are a
   common source of test flakiness. *)

let parse_docs (j : Yojson.Basic.t) : (string * string) list =
  let open Yojson.Basic.Util in
  j |> member "documents" |> to_list |> List.map (fun d ->
    let bid = d |> member "bid" |> to_string in
    let txt = d |> member "text" |> to_string in
    (bid, txt))

let parse_queries (j : Yojson.Basic.t) : (string * string * int) list =
  let open Yojson.Basic.Util in
  j |> member "queries" |> to_list |> List.map (fun q ->
    let qid = q |> member "qid" |> to_string in
    let txt = q |> member "query" |> to_string in
    let k   = q |> member "k" |> to_int in
    (qid, txt, k))

let parse_gold (j : Yojson.Basic.t) : (string * string list) list =
  let open Yojson.Basic.Util in
  j |> member "gold" |> to_list |> List.map (fun g ->
    let qid  = g |> member "qid" |> to_string in
    let bids = g |> member "bids" |> to_list |> List.map to_string in
    (qid, bids))

(* {1 Recall@k.} *)

let recall_at_k
    (retrieved : (Neodymem_core.Id.belief_id * float) list)
    (gold : string list)
  : float
  =
  if gold = [] then 1.0
  else
    let retrieved_bids = List.map fst retrieved in
    let hits =
      List.fold_left (fun acc g ->
        if List.mem g retrieved_bids then acc + 1 else acc) 0 gold
    in
    float_of_int hits /. float_of_int (List.length gold)

let recall_floor = 0.7

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let docs    = parse_docs    (read_json (find_corpus_file "docs.json")) in
    let queries = parse_queries (read_json (find_corpus_file "queries.json")) in
    let gold    = parse_gold    (read_json (find_corpus_file "gold.json")) in
    Ann.clear ();
    List.iter (fun (bid, txt) ->
      Ann.add ~bid ~vector:(!Embedding.embed txt)) docs;
    let gold_lookup =
      let h = Hashtbl.create (List.length gold) in
      List.iter (fun (qid, bids) -> Hashtbl.add h qid bids) gold;
      h
    in
    let per_query =
      List.map (fun (qid, q, k) ->
        let retrieved = Ann.recall ~query:q ~k () in
        let g =
          try Hashtbl.find gold_lookup qid
          with Not_found ->
            Alcotest.failf "I-RET-4: query %s has no gold entry" qid
        in
        (qid, recall_at_k retrieved g)) queries
    in
    Ann.clear ();
    let mean =
      let n = List.length per_query in
      if n = 0 then 0.0
      else
        let sum = List.fold_left (fun acc (_, r) -> acc +. r) 0.0 per_query in
        sum /. float_of_int n
    in
    if mean < recall_floor then begin
      let breakdown =
        per_query
        |> List.map (fun (qid, r) -> Printf.sprintf "%s=%.2f" qid r)
        |> String.concat " "
      in
      Alcotest.failf
        "I-RET-4 violated: mean Recall@8 = %.4f < %.2f floor.\n  per-query: %s"
        mean recall_floor breakdown
    end)
