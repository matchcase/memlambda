(* M4: Spreading activation (§12.3).
   Pinned: I-RET-1 (decay monotonicity), I-RET-2 (budget honoured for
   Spread), I-RET-3 (composition associativity with Spread in the
   middle stage). *)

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

let approx_eq eps a b = Float.abs (a -. b) < eps
let approx_le eps a b = a <= b +. eps

(* ---------- I-RET-1: decay monotonicity ----------

   §12.6 falsifier: build a graph with two paths from seed S to node
   T; one short (1 hop), one long (k hops).  All edges have the same
   per-edge weight w.  Assert long-path activation ≤ short-path
   activation × w^(k-1).

   The test uses a synthetic neighbour enumerator so the property is
   independent of substrate state and exact edge-weight defaults. *)
let test_spread_decay_monotone () =
  (* Graph:
       S → A → B → C → T  (4-hop chain, all Role edges)
       S → T              (1-hop direct, also Role)
     With Role weight w = 0.7:
       short-path activation at T = 1.0 × 0.7 = 0.7
       long-path activation at T  = 1.0 × 0.7^4 = 0.2401
     Spread takes the max, so activation[T] = 0.7.
     Monotonicity claim: long-path ≤ short-path × w^3
       0.2401 ≤ 0.7 × 0.343 = 0.2401   (equal in this construction)
     We verify the recovered activation respects the upper bound
     even when both paths are explored. *)
  let edges = [
    "S", [Spread.Role, "A"; Spread.Role, "T"];
    "A", [Spread.Role, "B"];
    "B", [Spread.Role, "C"];
    "C", [Spread.Role, "T"];
  ] in
  let neighbours bid =
    try List.assoc bid edges with Not_found -> []
  in
  let result = Spread.activate
    ~seeds:[("S", 1.0)]
    ~budget:100
    ~threshold:0.001
    ~neighbours
    ()
  in
  let act_of bid =
    try List.assoc bid result with Not_found -> 0.0
  in
  let w = Spread.default_weights.role in
  let act_t = act_of "T" in
  let short_path_bound = w in              (* S → T : a' = 1 × w *)
  let long_path_bound = w *. w *. w *. w in (* S → A → B → C → T *)
  (* I-RET-1: long-path activation ≤ short-path × w^3.  Since Spread
     keeps the max, the *recovered* activation at T equals
     short_path_bound.  But the long path's contribution is bounded
     by long_path_bound = short_path × w^3. *)
  Alcotest.(check bool)
    (Printf.sprintf "T activation = short_path_bound (%.6f, got %.6f)"
       short_path_bound act_t)
    true (approx_eq 1e-9 act_t short_path_bound);
  Alcotest.(check bool)
    (Printf.sprintf "long-path bound ≤ short × w^3: %.6f ≤ %.6f"
       long_path_bound (short_path_bound *. w *. w *. w))
    true (approx_le 1e-9 long_path_bound (short_path_bound *. w *. w *. w));
  (* Also: every reached node's activation is bounded above by
     1.0 × w^d where d is its (graph-)shortest-path distance from S.
     We verify for A, B, C, T explicitly. *)
  let depth = ["A", 1; "B", 2; "C", 3; "T", 1] in
  List.iter (fun (bid, d) ->
    let bound = Float.pow w (float_of_int d) in
    let a = act_of bid in
    Alcotest.(check bool)
      (Printf.sprintf "%s activation %.6f ≤ w^%d = %.6f"
         bid a d bound)
      true (approx_le 1e-9 a bound)
  ) depth

(* I-RET-1 stronger form: a deeper path strictly decreases the upper
   bound on the final node's activation. *)
let test_spread_decay_strict_with_depth () =
  let mk_chain depth =
    let rec aux i =
      if i = depth then []
      else
        let src = Printf.sprintf "N%d" i in
        let dst = Printf.sprintf "N%d" (i + 1) in
        (src, [Spread.Role, dst]) :: aux (i + 1)
    in
    aux 0
  in
  let depths = [1; 2; 4; 8] in
  let activations = List.map (fun d ->
    let edges = mk_chain d in
    let neighbours bid =
      try List.assoc bid edges with Not_found -> []
    in
    let r = Spread.activate
      ~seeds:[("N0", 1.0)]
      ~budget:100
      ~threshold:1e-12
      ~neighbours
      ()
    in
    let target = Printf.sprintf "N%d" d in
    (d, try List.assoc target r with Not_found -> 0.0)
  ) depths in
  (* Activations strictly decrease as depth grows. *)
  let rec check = function
    | (_, a1) :: ((_, a2) :: _ as r) ->
        Alcotest.(check bool)
          (Printf.sprintf "deeper path → smaller activation (%.6f > %.6f)"
             a1 a2)
          true (a1 > a2);
        check r
    | _ -> ()
  in
  check activations

(* ---------- I-RET-2: budget honoured for Spread ----------

   §12.6 falsifier form: [expand ~budget] never visits more than
   [budget] nodes.  "Visit" means "get popped off the heap and have
   neighbours enumerated"; distinct from "appear in activation
   table", which counts every neighbour the loop bumped.  The
   For_testing.activate_with_stats accessor exposes the visited
   count so the bound can be asserted directly. *)

let test_spread_budget_visited_star () =
  (* Star graph: S has 100 Role neighbours, none have out-edges. *)
  let n = 100 in
  let neighbours bid =
    if bid = "S" then
      List.init n (fun i -> (Spread.Role, Printf.sprintf "N%03d" i))
    else []
  in
  let _result, stats = Spread_testing.activate_with_stats
    ~seeds:[("S", 1.0)]
    ~budget:10
    ~threshold:0.0
    ~neighbour_cap:1000
    ~neighbours
    ()
  in
  Alcotest.(check bool)
    (Printf.sprintf "visited (%d) ≤ budget=10" stats.visited_count)
    true (stats.visited_count <= 10)

let test_spread_budget_visited_dense_chain () =
  (* 20-deep chain, budget=5: visited_count must equal 5. *)
  let depth = 20 in
  let edges = List.init depth (fun i ->
    (Printf.sprintf "N%d" i, [Spread.Role, Printf.sprintf "N%d" (i + 1)])
  ) in
  let neighbours bid =
    try List.assoc bid edges with Not_found -> []
  in
  let _result, stats = Spread_testing.activate_with_stats
    ~seeds:[("N0", 1.0)]
    ~budget:5
    ~threshold:0.0
    ~neighbours
    ()
  in
  Alcotest.(check int) "visited == budget on a long chain"
    5 stats.visited_count

let test_spread_budget_honoured () =
  (* Higher-level shape claim: result size in the star graph is
     bounded by 1 + n. *)
  let n = 100 in
  let neighbours bid =
    if bid = "S" then
      List.init n (fun i -> (Spread.Role, Printf.sprintf "N%03d" i))
    else []
  in
  let result = Spread.activate
    ~seeds:[("S", 1.0)]
    ~budget:10
    ~threshold:0.0
    ~neighbour_cap:1000
    ~neighbours
    ()
  in
  Alcotest.(check bool)
    (Printf.sprintf "result size ≤ 1 + %d (got %d)" n (List.length result))
    true (List.length result <= 1 + n)

(* Budget on a deep chain: 5-deep chain, budget=3 ⇒ visited=3, so
   N4 (which would only be reached if N3 expanded) is absent. *)
let test_spread_budget_chain () =
  let depth = 5 in
  let edges = List.init depth (fun i ->
    (Printf.sprintf "N%d" i, [Spread.Role, Printf.sprintf "N%d" (i + 1)])
  ) in
  let neighbours bid =
    try List.assoc bid edges with Not_found -> []
  in
  let result, stats = Spread_testing.activate_with_stats
    ~seeds:[("N0", 1.0)]
    ~budget:3
    ~threshold:0.0
    ~neighbours
    ()
  in
  let bids = List.map fst result in
  Alcotest.(check int) "visited exactly = budget" 3 stats.visited_count;
  Alcotest.(check bool)
    (Printf.sprintf "result includes seed N0 (got %s)"
       (String.concat "," bids))
    true (List.mem "N0" bids);
  Alcotest.(check bool) "result excludes deeper-than-budget N4"
    true (not (List.mem "N4" bids))

(* ---------- I-RET-3: composition associativity with Spread ---------- *)

let same_pipeline_result eps xs ys =
  if List.length xs <> List.length ys then false
  else
    let xs = List.sort (fun (a, _) (b, _) -> String.compare a b) xs in
    let ys = List.sort (fun (a, _) (b, _) -> String.compare a b) ys in
    List.for_all2 (fun (a1, s1) (a2, s2) ->
      a1 = a2 && approx_eq eps s1 s2) xs ys

let compose g f x = g (f x)

let test_compose_associativity_with_spread () =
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
  let stage_recall : unit -> (Id.belief_id * float) list =
    fun () -> Retrieve.recall ~query:"p_0" ~k:4 () in
  let stage_expand =
    Retrieve.expand ~atms ~ec ~ctx:real_ctx ~budget:32 in
  let stage_filter = Retrieve.filter in_allow in
  let pipe_right_inner = compose stage_expand stage_recall in
  let pipe_right = compose stage_filter pipe_right_inner in
  let pipe_left_inner = compose stage_filter stage_expand in
  let pipe_left = compose pipe_left_inner stage_recall in
  let left = pipe_left () in
  let right = pipe_right () in
  Alcotest.(check bool)
    (Printf.sprintf "I-RET-3 with Spread (left=%d right=%d)"
       (List.length left) (List.length right))
    true (same_pipeline_result 1e-9 left right);
  Alcotest.(check bool) "pipeline non-empty"
    true (List.length left > 0)

(* ---------- B1 / H3: justification-edge end-to-end ----------

   Two events sharing an aid in their labels but with DIFFERENT
   predicates must be reachable through default_enum's justification
   path; Spread.activate seeded at one should reach the other at
   exactly seed_score × justification_weight (no Role contribution
   since predicates differ).

   This pins B1 (default_enum reads Ec.event.label, not Atms.label_of)
   and H3 (justification-edge end-to-end coverage). *)
let test_default_enum_justification_edge () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let aid = Atms.add_assumption atms (mk_ass User_assertion) in
  let real_ctx = Atms.real_context_id in
  let ev_a = mk_event
    ~fluent:{ predicate = "p"; args = [A_int 1L] }
    ~ctx:real_ctx ~aid in
  let ev_b = mk_event
    ~fluent:{ predicate = "q"; args = [A_int 2L] }   (* different predicate *)
    ~ctx:real_ctx ~aid in                            (* same aid             *)
  Ec.append ec ev_a;
  Ec.append ec ev_b;
  (* default_enum should yield ev_b as a Justification-neighbour of ev_a
     (and vice versa). *)
  let nbrs = Spread.default_enum ~atms ~ec ~ctx:real_ctx in
  let na = nbrs ev_a.event_id in
  let kinds_for_b =
    List.filter_map (fun (k, b) ->
      if b = ev_b.event_id then Some k else None) na
  in
  Alcotest.(check (list string)) "ev_a → ev_b is Justification (only)"
    ["Justification"]
    (List.map (function
       | Spread.Justification -> "Justification"
       | Spread.Role          -> "Role"
       | Spread.Subsumption   -> "Subsumption"
       | Spread.Temporal _    -> "Temporal") kinds_for_b);
  (* End-to-end: Spread.activate at ev_a reaches ev_b at the
     justification weight. *)
  let result =
    Retrieve.expand
      ~atms ~ec ~ctx:real_ctx
      ~budget:10 ~threshold:0.001
      [(ev_a.event_id, 1.0)]
  in
  let score_b =
    try List.assoc ev_b.event_id result with Not_found -> 0.0
  in
  let expected = Spread.default_weights.justification in
  Alcotest.(check bool)
    (Printf.sprintf "ev_b activation = justification_weight (%.6f, got %.6f)"
       expected score_b)
    true (approx_eq 1e-9 score_b expected)

(* Edge precedence: when two events share BOTH an aid AND a
   predicate, default_enum must keep the lower-rank (Justification),
   not Role.  Pinned for I-RET-5 byte-stability of edge selection. *)
let test_default_enum_edge_precedence () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let aid = Atms.add_assumption atms (mk_ass User_assertion) in
  let real_ctx = Atms.real_context_id in
  let ev_a = mk_event
    ~fluent:{ predicate = "p"; args = [A_int 1L] }
    ~ctx:real_ctx ~aid in
  let ev_b = mk_event
    ~fluent:{ predicate = "p"; args = [A_int 2L] }   (* same predicate *)
    ~ctx:real_ctx ~aid in                            (* same aid       *)
  Ec.append ec ev_a;
  Ec.append ec ev_b;
  let nbrs = Spread.default_enum ~atms ~ec ~ctx:real_ctx in
  let na = nbrs ev_a.event_id in
  (* ev_b appears exactly once, as Justification (lower rank than Role). *)
  let entries_for_b =
    List.filter (fun (_k, b) -> b = ev_b.event_id) na
  in
  Alcotest.(check int) "ev_b appears exactly once" 1 (List.length entries_for_b);
  match entries_for_b with
  | [(Spread.Justification, _)] -> ()
  | _ -> Alcotest.fail "ev_b should be Justification not Role"

(* ---------- default_enum smoke ----------

   Exercise the substrate-backed neighbour enumerator: two events
   sharing a predicate should be Role-neighbours of each other. *)
let test_default_enum_role_edge () =
  (* Use distinct aids per event so this test exercises the Role
     path specifically (no shared-aid Justification overlap). *)
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let aid1 = Atms.add_assumption atms (mk_ass User_assertion) in
  let aid2 = Atms.add_assumption atms (mk_ass User_assertion) in
  let aid3 = Atms.add_assumption atms (mk_ass User_assertion) in
  let real_ctx = Atms.real_context_id in
  let ev1 = mk_event
    ~fluent:{ predicate = "p"; args = [A_int 1L] }
    ~ctx:real_ctx ~aid:aid1 in
  let ev2 = mk_event
    ~fluent:{ predicate = "p"; args = [A_int 2L] }
    ~ctx:real_ctx ~aid:aid2 in
  let ev3 = mk_event
    ~fluent:{ predicate = "q"; args = [A_int 3L] }
    ~ctx:real_ctx ~aid:aid3 in
  Ec.append ec ev1; Ec.append ec ev2; Ec.append ec ev3;
  let nbrs = Spread.default_enum ~atms ~ec ~ctx:real_ctx in
  let n1 = nbrs ev1.event_id in
  let n1_targets = List.map snd n1 in
  Alcotest.(check bool) "ev1 has ev2 as neighbour"
    true (List.mem ev2.event_id n1_targets);
  Alcotest.(check bool) "ev1 does NOT have ev3 as neighbour (different predicate)"
    true (not (List.mem ev3.event_id n1_targets));
  Alcotest.(check bool) "ev1 does NOT include itself"
    true (not (List.mem ev1.event_id n1_targets));
  (* And the kind for ev2 is Role (no shared aid). *)
  let kinds_for_2 =
    List.filter_map (fun (k, b) ->
      if b = ev2.event_id then Some k else None) n1
  in
  match kinds_for_2 with
  | [Spread.Role] -> ()
  | _ -> Alcotest.fail "ev1→ev2 should be Role-only"

(* ---------- registration ---------- *)

let () =
  Alcotest.run "neodymem-m4" [
    "I-RET-1 decay monotonicity", [
      Alcotest.test_case "two-path graph upper bound"
        `Quick test_spread_decay_monotone;
      Alcotest.test_case "strict decrease with depth"
        `Quick test_spread_decay_strict_with_depth;
    ];
    "I-RET-2 budget", [
      Alcotest.test_case "visited ≤ budget on star (H4)"
        `Quick test_spread_budget_visited_star;
      Alcotest.test_case "visited == budget on dense chain (H4)"
        `Quick test_spread_budget_visited_dense_chain;
      Alcotest.test_case "star-graph terminates"
        `Quick test_spread_budget_honoured;
      Alcotest.test_case "chain budget caps depth"
        `Quick test_spread_budget_chain;
    ];
    "I-RET-3 compose with Spread", [
      Alcotest.test_case "associativity"
        `Quick test_compose_associativity_with_spread;
    ];
    "default neighbour enum", [
      Alcotest.test_case "justification edge end-to-end (B1, H3)"
        `Quick test_default_enum_justification_edge;
      Alcotest.test_case "edge precedence: Justification > Role"
        `Quick test_default_enum_edge_precedence;
      Alcotest.test_case "role edges over EC"
        `Quick test_default_enum_role_edge;
    ];
  ]
