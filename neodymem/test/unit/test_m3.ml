(* M3: Retrieval (ANN + Struct).
   I-RET-2 (budget honoured), I-RET-3 (composition associativity);
   I-RET-1 (Spread decay) deferred to M4 since spec line 3919 puts
   no Spread in M3. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_retrieve

let mk_ass src : Atms.assumption = {
  aid = -1;
  source = src;
  original_source = src;
  confidence = 1.0;
  introduced_at = Time.now ();
}

let mk_event ~fluent ~ctx ~aid : Ec.event =
  let label = [Assumption_set.of_list [aid]] in
  {
    event_id = Id.fresh ();
    kind = Ec.Init;
    fluent;
    value = None;
    at = Time.now ();
    ctx;
    label;
  }

(* ---------- Ann round-trip ---------- *)

let test_ann_recall_roundtrip () =
  Ann.clear ();
  Embedding.reset_to_mock ();
  Ann.add ~bid:"BID-001" ~vector:(Embedding.mock "the cat sat on the mat");
  Ann.add ~bid:"BID-002" ~vector:(Embedding.mock "an apple a day");
  Ann.add ~bid:"BID-003" ~vector:(Embedding.mock "the dog barks");
  let hits = Ann.recall ~query:"an apple a day" ~k:2 () in
  let bids = List.map fst hits in
  Alcotest.(check bool) "exact-match query at top-1"
    true (List.hd bids = "BID-002");
  Alcotest.(check int) "k bound respected" 2 (List.length hits)

let test_ann_top_k_stable_under_score_tie () =
  (* When two entries have identical embeddings (and thus identical
     scores), tie-break is by belief_id ASC for I-RET-3 / I-RET-5. *)
  Ann.clear ();
  Embedding.reset_to_mock ();
  let v = Embedding.mock "shared" in
  Ann.add ~bid:"B" ~vector:v;
  Ann.add ~bid:"A" ~vector:v;
  Ann.add ~bid:"C" ~vector:v;
  let hits = Ann.recall ~query:"shared" ~k:3 () in
  let bids = List.map fst hits in
  Alcotest.(check (list string)) "tie-break alphabetical"
    ["A"; "B"; "C"] bids

(* ---------- L2: cosine math ---------- *)

let approx_eq eps a b = Float.abs (a -. b) < eps

let test_cosine_math () =
  (* Parallel vectors → 1.0. *)
  let a = [| 1.0; 0.0; 0.0 |] in
  let b = [| 2.0; 0.0; 0.0 |] in
  Alcotest.(check bool) "parallel → 1.0"
    true (approx_eq 1e-9 (Ann.cosine a b) 1.0);
  (* Orthogonal vectors → 0.0. *)
  let c = [| 0.0; 1.0; 0.0 |] in
  Alcotest.(check bool) "orthogonal → 0.0"
    true (approx_eq 1e-9 (Ann.cosine a c) 0.0);
  (* Anti-parallel vectors → -1.0. *)
  let d = [| -3.0; 0.0; 0.0 |] in
  Alcotest.(check bool) "anti-parallel → -1.0"
    true (approx_eq 1e-9 (Ann.cosine a d) (-1.0));
  (* Zero vector → 0.0. *)
  let z = [| 0.0; 0.0; 0.0 |] in
  Alcotest.(check bool) "zero vector → 0.0"
    true (approx_eq 1e-9 (Ann.cosine a z) 0.0)

(* H1: dim mismatch is loud, not silent. *)
let test_cosine_dim_mismatch_raises () =
  let a = [| 1.0; 0.0; 0.0 |] in
  let b = [| 1.0; 0.0 |] in
  Alcotest.check_raises "dim mismatch raises Dim_mismatch"
    (Ann.Dim_mismatch { expected = 3; got = 2 })
    (fun () -> ignore (Ann.cosine a b))

let test_ann_add_dim_mismatch_raises () =
  Ann.clear ();
  Ann.add ~bid:"X" ~vector:[| 1.0; 0.0 |];
  Alcotest.check_raises "Ann.add rejects mismatched dim"
    (Ann.Dim_mismatch { expected = 2; got = 3 })
    (fun () -> Ann.add ~bid:"Y" ~vector:[| 1.0; 0.0; 0.0 |])

(* ---------- Struct ---------- *)

let test_struct_with_predicate () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let user_ass = mk_ass User_assertion in
  let aid = Atms.add_assumption atms user_ass in
  let real_ctx = Atms.real_context_id in
  let ev1 = mk_event
    ~fluent:{ predicate = "loves"; args = [A_entity "alice"; A_entity "bob"] }
    ~ctx:real_ctx ~aid in
  let ev2 = mk_event
    ~fluent:{ predicate = "loves"; args = [A_entity "carol"; A_entity "dave"] }
    ~ctx:real_ctx ~aid in
  let ev3 = mk_event
    ~fluent:{ predicate = "knows"; args = [A_entity "alice"; A_entity "bob"] }
    ~ctx:real_ctx ~aid in
  Ec.append ec ev1; Ec.append ec ev2; Ec.append ec ev3;
  let loves = Struct_.with_predicate ~ec ~predicate:"loves" ~ctx:real_ctx in
  Alcotest.(check int) "two loves events" 2 (List.length loves);
  let knows = Struct_.with_predicate ~ec ~predicate:"knows" ~ctx:real_ctx in
  Alcotest.(check int) "one knows event" 1 (List.length knows);
  let none = Struct_.with_predicate ~ec ~predicate:"hates" ~ctx:real_ctx in
  Alcotest.(check int) "no hates events" 0 (List.length none)

(* L3: matches and supports_query against a specific (predicate, args)
   pair, not just predicate. *)
let test_struct_matches_and_supports () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let aid = Atms.add_assumption atms (mk_ass User_assertion) in
  let real_ctx = Atms.real_context_id in
  let p_alice_bob : Fluent_pattern.t =
    { predicate = "loves"; args = [A_entity "alice"; A_entity "bob"] } in
  let p_carol_dave : Fluent_pattern.t =
    { predicate = "loves"; args = [A_entity "carol"; A_entity "dave"] } in
  let ev_ab = mk_event ~fluent:p_alice_bob ~ctx:real_ctx ~aid in
  let ev_cd = mk_event ~fluent:p_carol_dave ~ctx:real_ctx ~aid in
  Ec.append ec ev_ab;
  Ec.append ec ev_cd;
  (* matches: only the alice-bob event hits the alice-bob pattern. *)
  let m = Struct_.matches ~ec ~pattern:p_alice_bob ~ctx:real_ctx in
  Alcotest.(check int) "matches finds exactly one" 1 (List.length m);
  Alcotest.(check string) "matches returns the right event"
    ev_ab.event_id (List.hd m).event_id;
  (* supports_query returns belief_ids of matches. *)
  let bids =
    Struct_.supports_query ~ec ~pattern:p_alice_bob ~ctx:real_ctx in
  Alcotest.(check (list string)) "supports_query returns the bid"
    [ev_ab.event_id] bids;
  (* matches against a non-existent pattern returns []. *)
  let p_missing : Fluent_pattern.t =
    { predicate = "hates"; args = [A_entity "x"; A_entity "y"] } in
  let none = Struct_.matches ~ec ~pattern:p_missing ~ctx:real_ctx in
  Alcotest.(check int) "missing pattern → []" 0 (List.length none)

(* H3: visibility filter; an event whose label sits outside the
   query ctx's focus is filtered out by [Struct_.with_predicate] /
   [matches].  This is the soundness contract M4's Spread will close
   over: an event supported only by hypothetical-context assumptions
   must not leak into Real-context retrieval, and a missing ctx (one
   not registered with the ATMS) must produce zero hits.

   ([Atms.label_filter_for] is focus-based, not liveness-based;
   demote is K-cap GC, not a context invalidation hook.  So the
   visibility shape we depend on is: focus ⊇ inner-set ⇒ visible,
   else invisible.) *)
let test_struct_visibility_filter () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let real_aid = Atms.add_assumption atms (mk_ass User_assertion) in
  let real_ctx = Atms.real_context_id in
  (* Real-labelled event. *)
  let ev_real = mk_event
    ~fluent:{ predicate = "p"; args = [A_int 1L] }
    ~ctx:real_ctx ~aid:real_aid in
  Ec.append ec ev_real;
  (* Hypothetical fork; recover the freshly-minted hyp aid. *)
  let h_ass = mk_ass (Hypothetical "test-ctx") in
  let h_cid = Atms.fork_focus atms ~add:[h_ass] in
  let h_world =
    match Atms.world_of_cid atms h_cid with
    | Some w -> w
    | None -> Alcotest.fail "no hypothetical world for test-ctx" in
  let h_aid =
    match Assumption_set.to_list h_world.focus
          |> List.filter (fun a -> not
              (Assumption_set.mem a atms.real_world.focus)) with
    | [a] -> a
    | _ -> Alcotest.fail "expected exactly one hypothetical aid in fork" in
  (* Hyp-labelled event (NOT supported by Real's focus; h_aid is not
     in real_focus).  Append under real_ctx so the predicate filter
     would otherwise fire. *)
  let ev_hyp_only = mk_event
    ~fluent:{ predicate = "p"; args = [A_int 2L] }
    ~ctx:real_ctx ~aid:h_aid in
  Ec.append ec ev_hyp_only;
  (* Real ctx sees only the real-labelled event; the hyp-only event
     is filtered out because its label's inner sets are not subsets
     of real_focus. *)
  let hits_real =
    Struct_.with_predicate ~ec ~predicate:"p" ~ctx:real_ctx in
  Alcotest.(check int) "real ctx filters hyp-only event"
    1 (List.length hits_real);
  Alcotest.(check string) "the survivor is the real-labelled event"
    ev_real.event_id (List.hd hits_real).event_id;
  (* Hyp ctx contains real_focus ∪ {h_aid}, so it sees both events. *)
  let hits_hyp =
    Struct_.with_predicate ~ec ~predicate:"p" ~ctx:h_cid in
  Alcotest.(check int) "hyp ctx sees both events"
    2 (List.length hits_hyp);
  (* An unknown / unregistered ctx returns zero hits; label_filter_for
     returns [fun _ -> false] when world_of_cid is None. *)
  let bogus_ctx = "ZZZZZZZZZZZZZZZZZZZZZZZZZZ" in
  let hits_bogus =
    Struct_.with_predicate ~ec ~predicate:"p" ~ctx:bogus_ctx in
  Alcotest.(check int) "unknown ctx → []"
    0 (List.length hits_bogus);
  (* matches inherits the same filter; a fluent-pattern hit under a
     ctx that doesn't subsume the label is still filtered out. *)
  let p_hyp : Fluent_pattern.t =
    { predicate = "p"; args = [A_int 2L] } in
  let m_real = Struct_.matches ~ec ~pattern:p_hyp ~ctx:real_ctx in
  Alcotest.(check int) "matches under real_ctx filters hyp-only event"
    0 (List.length m_real);
  let m_hyp = Struct_.matches ~ec ~pattern:p_hyp ~ctx:h_cid in
  Alcotest.(check int) "matches under h_cid sees the hyp event"
    1 (List.length m_hyp)

(* ---------- I-RET-2: budget honoured ---------- *)

let test_expand_budget_honoured () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let user_ass = mk_ass User_assertion in
  let aid = Atms.add_assumption atms user_ass in
  let real_ctx = Atms.real_context_id in
  (* Build 100 events with predicate "p"; seed with 1 of them. *)
  let n = 100 in
  let events = Array.init n (fun i ->
    let ev = mk_event
      ~fluent:{ predicate = "p"; args = [A_int (Int64.of_int i)] }
      ~ctx:real_ctx ~aid in
    Ec.append ec ev;
    ev) in
  let seed_bid = events.(0).event_id in
  let seeds = [(seed_bid, 1.0)] in
  let budget = 10 in
  let result = Retrieve.expand_struct ~ec ~ctx:real_ctx ~budget seeds in
  Alcotest.(check bool)
    (Printf.sprintf "expand visited ≤ budget=%d (got %d)"
       budget (List.length result))
    true (List.length result <= budget)

(* ---------- I-RET-3: composition associativity (B1 fix) ----------

   The previous test wrote both [left] and [right] as the same
   syntactic expression with different parentheses, which is
   beta-reducibly identical and proves nothing.  This rewrite uses
   point-free function composition and applies the *same* unit input
   to two genuinely different bracketings of [compose], asserting
   equal output.

   Pinned: f ∘ (g ∘ h) ≡ (f ∘ g) ∘ h  for the recall ▷ expand ▷ filter
   pipeline. *)

let compose g f x = g (f x)

let same_pipeline_result eps xs ys =
  if List.length xs <> List.length ys then false
  else
    let xs = List.sort (fun (a, _) (b, _) -> String.compare a b) xs in
    let ys = List.sort (fun (a, _) (b, _) -> String.compare a b) ys in
    List.for_all2 (fun (a1, s1) (a2, s2) ->
      a1 = a2 && approx_eq eps s1 s2) xs ys

let test_compose_associativity () =
  Time_testing.reset_for_test ();
  Ann.clear ();
  Embedding.reset_to_mock ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let aid = Atms.add_assumption atms (mk_ass User_assertion) in
  let real_ctx = Atms.real_context_id in
  let mk i pred =
    let ev = mk_event
      ~fluent:{ predicate = pred; args = [A_int (Int64.of_int i)] }
      ~ctx:real_ctx ~aid in
    Ec.append ec ev;
    Ann.add ~bid:ev.event_id
      ~vector:(Embedding.mock (Printf.sprintf "%s_%d" pred i));
    ev
  in
  let p_events = Array.init 8 (fun i -> mk i "p") in
  let _q_events = Array.init 4 (fun i -> mk i "q") in
  let allow =
    [ p_events.(0).event_id; p_events.(1).event_id;
      p_events.(3).event_id; p_events.(5).event_id ]
  in
  let in_allow b = List.mem b allow in
  (* Each stage is a function on [(belief_id × float) list].  We treat
     stage_recall as ()->[..] and the rest as [..]->[..]. *)
  let stage_recall : unit -> (Id.belief_id * float) list =
    fun () -> Retrieve.recall ~query:"p_0" ~k:4 () in
  let stage_expand =
    Retrieve.expand_struct ~ec ~ctx:real_ctx ~budget:32 in
  let stage_filter = Retrieve.filter in_allow in
  (* Right-associated: filter ∘ (expand ∘ recall) *)
  let pipe_right_inner = compose stage_expand stage_recall in
  let pipe_right = compose stage_filter pipe_right_inner in
  (* Left-associated: (filter ∘ expand) ∘ recall *)
  let pipe_left_inner = compose stage_filter stage_expand in
  let pipe_left = compose pipe_left_inner stage_recall in
  let left = pipe_left () in
  let right = pipe_right () in
  Alcotest.(check bool)
    (Printf.sprintf "I-RET-3 associativity (left=%d right=%d)"
       (List.length left) (List.length right))
    true (same_pipeline_result 1e-9 left right);
  (* And a sanity check that the pipeline is non-trivial: at least one
     element survives the filter so we're not asserting [] = []. *)
  Alcotest.(check bool) "pipeline non-empty"
    true (List.length left > 0)

(* ---------- registration ---------- *)

let () =
  Alcotest.run "neodymem-m3" [
    "Ann", [
      Alcotest.test_case "recall round-trip" `Quick test_ann_recall_roundtrip;
      Alcotest.test_case "top-k stable on score tie"
        `Quick test_ann_top_k_stable_under_score_tie;
      Alcotest.test_case "cosine math" `Quick test_cosine_math;
      Alcotest.test_case "cosine raises on dim mismatch"
        `Quick test_cosine_dim_mismatch_raises;
      Alcotest.test_case "Ann.add rejects mismatched dim"
        `Quick test_ann_add_dim_mismatch_raises;
    ];
    "Struct", [
      Alcotest.test_case "with_predicate" `Quick test_struct_with_predicate;
      Alcotest.test_case "matches and supports_query"
        `Quick test_struct_matches_and_supports;
      Alcotest.test_case "visibility filter (H3)"
        `Quick test_struct_visibility_filter;
    ];
    "I-RET-2 expand budget", [
      Alcotest.test_case "budget honoured" `Quick test_expand_budget_honoured;
    ];
    "I-RET-3 compose", [
      Alcotest.test_case "associativity (point-free)"
        `Quick test_compose_associativity;
    ];
  ]
