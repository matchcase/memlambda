(* §12.1: Lexical feature-hashing embedder.

   Pins the contract of the default [Embedding.embed] (the deterministic
   lexical embedder that replaced the Hashtbl.hash-of-the-whole-string
   mock):

   (a) determinism      - same text ⇒ byte-identical vector.
   (b) ranking          - a memory sharing the query's vocabulary
                          outranks vocabulary-disjoint distractors.
   (c) normalization    - every non-empty text ⇒ unit-norm vector;
                          empty / feature-less text ⇒ zero vector.
   (d) reopen / replay  - re-indexing the same corpus through the same
                          [!Embedding.embed] (as the daemon does on
                          restart) serves byte-identical nearest
                          neighbours.

   Honesty note: this is *lexical* overlap, not semantics.  We do NOT
   assert synonym understanding (e.g. "db" vs "database").  We assert
   only that shared surface vocabulary pulls texts together and that
   disjoint vocabulary keeps them apart. *)

open Neodymem_retrieve

let approx_eq eps a b = Float.abs (a -. b) < eps

let l2_norm v =
  sqrt (Array.fold_left (fun acc x -> acc +. (x *. x)) 0.0 v)

(* Each test resets to the lexical default first, so order-independence
   from any preceding [reset_to_mock] in a shared process is guaranteed. *)
let with_lexical f =
  Embedding.reset_to_default ();
  f ();
  Embedding.reset_to_default ()

(* ---------- (a) determinism ---------- *)

let test_determinism () =
  with_lexical (fun () ->
    let text = "the staging database is read only and must not be written" in
    let v1 = !Embedding.embed text in
    let v2 = !Embedding.embed text in
    Alcotest.(check int) "same dim" (Array.length v1) (Array.length v2);
    Alcotest.(check bool) "byte-identical vector for identical text"
      true (v1 = v2);
    (* A different process / call must still agree: re-embed a third
       time interleaved with an unrelated embed to rule out hidden
       mutable state. *)
    let _ = !Embedding.embed "an unrelated string entirely disjoint" in
    let v3 = !Embedding.embed text in
    Alcotest.(check bool) "stable across interleaved embeds"
      true (v1 = v3))

let test_dim_is_256 () =
  with_lexical (fun () ->
    Alcotest.(check int) "lexical dim is 256" 256 Embedding.dim;
    let v = !Embedding.embed "hello world" in
    Alcotest.(check int) "vector length matches dim"
      256 (Array.length v))

(* ---------- (b) ranking ---------- *)

(* The acceptance scenario from the task: the query about the staging
   database must retrieve the vocabulary-overlapping memory above
   "the cat sat on the mat" and above other vocabulary-disjoint
   distractors. *)
let test_ranking_via_recall () =
  with_lexical (fun () ->
    Ann.clear ();
    let query = "the staging database is read only" in
    (* The good memory shares "staging database ... read only". *)
    Ann.add ~bid:"good"
      ~vector:(!Embedding.embed
                 "staging database cannot be written, it is read only");
    (* Distractors with disjoint vocabulary. *)
    Ann.add ~bid:"cat"
      ~vector:(!Embedding.embed "the cat sat on the mat");
    Ann.add ~bid:"weather"
      ~vector:(!Embedding.embed
                 "tomorrow will be sunny with a gentle breeze");
    Ann.add ~bid:"physics"
      ~vector:(!Embedding.embed
                 "quantum entanglement links two photons");
    Ann.add ~bid:"recipe"
      ~vector:(!Embedding.embed
                 "whisk eggs sugar and flour for a sponge cake");
    let hits = Ann.recall ~query ~k:5 () in
    let bids = List.map fst hits in
    Alcotest.(check bool)
      (Printf.sprintf "vocab-overlap memory ranks #1 (got: %s)"
         (String.concat "," bids))
      true (List.hd bids = "good");
    Ann.clear ())

(* Direct cosine assertions: shared vocabulary scores strictly higher
   than the lightly-overlapping distractor, which in turn scores no
   less than the fully-disjoint one. *)
let test_ranking_cosine_ordering () =
  with_lexical (fun () ->
    let q    = !Embedding.embed "the staging database is read only" in
    let good = !Embedding.embed
                 "staging database cannot be written, it is read only" in
    let cat  = !Embedding.embed "the cat sat on the mat" in
    let disj = !Embedding.embed
                 "quantum entanglement links two distant photons" in
    let s_good = Ann.cosine q good in
    let s_cat  = Ann.cosine q cat in
    let s_disj = Ann.cosine q disj in
    Alcotest.(check bool)
      (Printf.sprintf "good > cat (good=%.4f cat=%.4f)" s_good s_cat)
      true (s_good > s_cat);
    Alcotest.(check bool)
      (Printf.sprintf "good > disjoint (good=%.4f disj=%.4f)" s_good s_disj)
      true (s_good > s_disj);
    Alcotest.(check bool)
      (Printf.sprintf "cat >= disjoint (cat=%.4f disj=%.4f)" s_cat s_disj)
      true (s_cat >= s_disj))

let test_disjoint_vocab_is_low () =
  with_lexical (fun () ->
    (* Vocabulary-disjoint texts must land *far* apart.  We do NOT
       assert exact orthogonality: with no shared unigram or bigram the
       only residual similarity is feature-hashing / character-trigram
       collision noise, which is small but generally nonzero, and the
       task explicitly says char-trigrams may partially overlap, so an
       exact-zero assertion would be dishonest.  We assert it is small
       in absolute terms AND strictly below a genuine vocab-overlap
       pair, which is the property that actually matters for ranking. *)
    let a = !Embedding.embed "alpha bravo charlie delta" in
    let b = !Embedding.embed "xylophone zephyr quokka jubilant" in
    let s_disjoint = Ann.cosine a b in
    Alcotest.(check bool)
      (Printf.sprintf "disjoint vocab ⇒ small cosine (got %.6f)" s_disjoint)
      true (s_disjoint < 0.2);
    (* Contrast: a pair that shares most words is far closer. *)
    let q    = !Embedding.embed "the staging database is read only" in
    let good = !Embedding.embed
                 "staging database cannot be written, it is read only" in
    let s_overlap = Ann.cosine q good in
    Alcotest.(check bool)
      (Printf.sprintf "overlap (%.4f) ≫ disjoint (%.4f)" s_overlap s_disjoint)
      true (s_overlap > s_disjoint +. 0.3))

(* ---------- (c) normalization ---------- *)

let test_unit_norm () =
  with_lexical (fun () ->
    List.iter (fun text ->
      let v = !Embedding.embed text in
      let n = l2_norm v in
      Alcotest.(check bool)
        (Printf.sprintf "unit norm for %S (got %.8f)" text n)
        true (approx_eq 1e-6 n 1.0))
      [ "hello";
        "the staging database is read only";
        "a";
        "repeated repeated repeated words words words";
        "MixedCase WITH Punctuation!!! and 123 numbers" ])

let test_empty_text_is_zero_vector () =
  with_lexical (fun () ->
    let v = !Embedding.embed "" in
    Alcotest.(check int) "still has full dim" 256 (Array.length v);
    Alcotest.(check bool) "empty text ⇒ zero vector"
      true (approx_eq 1e-12 (l2_norm v) 0.0);
    (* punctuation-only also yields no features *)
    let p = !Embedding.embed "!!! ... ???" in
    Alcotest.(check bool) "punctuation-only ⇒ zero vector"
      true (approx_eq 1e-12 (l2_norm p) 0.0))

let test_exact_match_is_cosine_one () =
  (* Property relied on by I-RET-4: a query that is verbatim-equal to a
     document embeds to the identical vector, so cosine = 1.0 and the
     gold doc dominates. *)
  with_lexical (fun () ->
    let text = "the capital of france is paris a global city" in
    let s = Ann.cosine (!Embedding.embed text) (!Embedding.embed text) in
    Alcotest.(check bool)
      (Printf.sprintf "exact match ⇒ cosine 1.0 (got %.6f)" s)
      true (approx_eq 1e-9 s 1.0))

(* ---------- (d) reopen / replay re-index ---------- *)

(* Mirrors the daemon restart path (bin/neodymem.ml): on reopen the
   in-memory Ann index is cleared and rebuilt by re-embedding every
   seed through [!Embedding.embed], then queries re-embed through the
   same ref.  We assert the nearest-neighbour result is identical
   before and after a clear+re-index, and that it is the correct doc. *)
let corpus = [
  "doc_staging",  "the staging database is read only and write protected";
  "doc_cat",      "the cat sat on the mat in the warm sun";
  "doc_payments", "the payments service retries failed charges nightly";
  "doc_cache",    "the redis cache evicts least recently used keys";
  "doc_weather",  "a cold front brings rain across the northern coast";
]

let index_corpus () =
  Ann.clear ();
  List.iter (fun (bid, text) ->
    Ann.add ~bid ~vector:(!Embedding.embed text)) corpus

let test_reindex_serves_correct_nn () =
  with_lexical (fun () ->
    let query = "is the staging database write protected" in
    (* First indexing pass. *)
    index_corpus ();
    let before = Ann.recall ~query ~k:5 () in
    let top_before = match before with (b, _) :: _ -> b | [] -> "<none>" in
    Alcotest.(check string)
      "nearest neighbour is the staging doc (initial index)"
      "doc_staging" top_before;
    (* Simulate reopen/replay: drop the index and rebuild it by
       re-embedding the same corpus through the same embedder. *)
    let reembedded_query_1 = !Embedding.embed query in
    index_corpus ();
    let reembedded_query_2 = !Embedding.embed query in
    Alcotest.(check bool)
      "query re-embeds identically across re-index"
      true (reembedded_query_1 = reembedded_query_2);
    let after = Ann.recall ~query ~k:5 () in
    (* Byte-identical (bid, score) list across the re-index. *)
    let same =
      List.length before = List.length after
      && List.for_all2 (fun (b1, s1) (b2, s2) ->
           String.equal b1 b2 && s1 = s2) before after
    in
    Alcotest.(check bool)
      "recall byte-identical after clear + re-index" true same;
    let top_after = match after with (b, _) :: _ -> b | [] -> "<none>" in
    Alcotest.(check string)
      "nearest neighbour still correct after re-index"
      "doc_staging" top_after;
    Ann.clear ())

(* ---------- registration ---------- *)

let () =
  Alcotest.run "neodymem-embedding-lexical" [
    "(a) determinism", [
      Alcotest.test_case "same text ⇒ same vector" `Quick test_determinism;
      Alcotest.test_case "dim is 256" `Quick test_dim_is_256;
    ];
    "(b) ranking", [
      Alcotest.test_case "vocab-overlap memory ranks #1 via recall"
        `Quick test_ranking_via_recall;
      Alcotest.test_case "cosine ordering good > cat >= disjoint"
        `Quick test_ranking_cosine_ordering;
      Alcotest.test_case "disjoint vocab ⇒ low cosine, far below overlap"
        `Quick test_disjoint_vocab_is_low;
    ];
    "(c) normalization", [
      Alcotest.test_case "unit norm" `Quick test_unit_norm;
      Alcotest.test_case "empty / punctuation ⇒ zero vector"
        `Quick test_empty_text_is_zero_vector;
      Alcotest.test_case "exact match ⇒ cosine 1.0"
        `Quick test_exact_match_is_cosine_one;
    ];
    "(d) reopen / replay re-index", [
      Alcotest.test_case "re-index serves correct, stable NN"
        `Quick test_reindex_serves_correct_nn;
    ];
  ]
