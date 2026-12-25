(* P2: bounded justification propagation tests.

   These exercise the fixed-point transaction that recomputes belief labels
   from (a) directly-installed seed labels and (b) registered monotone rule
   applications.  The contract under test:

     - later seed/premise addition propagates automatically;
     - derived labels are never promoted to independent seeds;
     - revoked seeds never resurrect on a refresh;
     - ungrounded cycles manufacture no support, grounded cycles do;
     - a candidate-cap or work-limit failure leaves the previous registry,
       labels, and reverse index untouched;
     - removing a rule can increase the number of minimal environments of a
       downstream label, so removal is transactional too;
     - export/import is deterministic and transactional;
     - a cold reverse-index tier is reconciled by diff, not by a lossy
       wholesale clear, so unrelated persisted entries survive.

   Export/import is an in-memory snapshot exchange only.  It is not durable
   log persistence and does not install a persistent justification registry. *)

open Neodymem_core
open Neodymem_atms

let seed t bid aid = Atms.set_label t bid [[aid]]
let label t bid = Atms.label_of t bid

let register t key ~premises ~conclusion ~rule =
  Atms.register_justification t ~key ~premises ~conclusion ~rule

let retract t aid = ignore (Atms.retract_assumption t aid ~reason:"test")

let check_label name expected got =
  Alcotest.(check (list (list int))) name expected got

let check_strings name expected got =
  Alcotest.(check (list string)) name expected got

(* Assert that [f ()] raises the recovery-required fence rather than
   silently serving or mutating a half-published engine. *)
let expect_recovery name f =
  match f () with
  | _ -> Alcotest.failf "%s: expected atms-recovery-required" name
  | exception Atms_types.Atms_error (None, msg)
      when msg = "atms-recovery-required" -> ()
  | exception exn ->
      Alcotest.failf "%s: unexpected exception %s" name (Printexc.to_string exn)

(* A cold-tier backend whose [put]/[delete] can be made to fault. *)
let faulting_backend ?(on_put = fun () -> ()) ?(on_delete = fun () -> ()) () =
  let backend : Atms_consequents.backend = {
    put = (fun aid bids -> ignore aid; ignore bids; on_put ());
    get = (fun _ -> None);
    delete = (fun aid -> ignore aid; on_delete ());
  } in
  backend

(* ------------------------------------------------------------------ *)
(* Fixed point                                                         *)
(* ------------------------------------------------------------------ *)

let test_chain_fixed_point () =
  let t = Atms.create () in
  seed t "a" 1;
  register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
  register t "b-c" ~premises:["b"] ~conclusion:"c" ~rule:"copy";
  check_label "chain support" [[1]] (label t "c")

let test_diamond_keeps_alternatives () =
  let t = Atms.create () in
  seed t "a" 1;
  seed t "b" 2;
  register t "a-c" ~premises:["a"] ~conclusion:"c" ~rule:"left";
  register t "b-c" ~premises:["b"] ~conclusion:"c" ~rule:"right";
  check_label "diamond alternatives" [[1]; [2]] (label t "c")

let test_cycles_need_ground_support () =
  let t = Atms.create () in
  register t "x-y" ~premises:["x"] ~conclusion:"y" ~rule:"cycle";
  register t "y-x" ~premises:["y"] ~conclusion:"x" ~rule:"cycle";
  check_label "ungrounded cycle empty" [] (label t "x");
  seed t "x" 7;
  check_label "grounded cycle propagates" [[7]] (label t "y");
  retract t 7;
  check_label "grounded cycle revoked" [] (label t "x");
  check_label "grounded cycle consequent revoked" [] (label t "y")

let test_later_premise_addition () =
  let t = Atms.create () in
  register t "b-c" ~premises:["b"] ~conclusion:"c" ~rule:"r";
  register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"r";
  check_label "no support before the premise exists" [] (label t "c");
  seed t "a" 1;
  check_label "later seed propagates without an explicit refresh"
    [[1]] (label t "c");
  (* A later rule likewise picks up existing support automatically. *)
  register t "c-d" ~premises:["c"] ~conclusion:"d" ~rule:"r";
  check_label "later rule propagates" [[1]] (label t "d")

let test_alternative_withdrawal_both_orders () =
  let run ~reverse =
    let t = Atms.create () in
    seed t "p1" 1;
    seed t "p2" 2;
    register t "j1" ~premises:["p1"] ~conclusion:"c" ~rule:"r";
    register t "j2" ~premises:["p2"] ~conclusion:"c" ~rule:"r";
    check_label "both alternatives" [[1]; [2]] (label t "c");
    let first, second = if reverse then (2, 1) else (1, 2) in
    retract t first;
    check_label "one alternative remains" [[second]] (label t "c");
    retract t second;
    check_label "last alternative withdrawn" [] (label t "c")
  in
  run ~reverse:false;
  run ~reverse:true

let test_replace_and_remove () =
  let t = Atms.create () in
  seed t "a" 1;
  register t "rule" ~premises:["a"] ~conclusion:"b" ~rule:"first";
  check_label "initial derivation" [[1]] (label t "b");
  register t "rule" ~premises:["missing"] ~conclusion:"b" ~rule:"replacement";
  check_label "replacement retracts old derivation" [] (label t "b");
  register t "rule" ~premises:["a"] ~conclusion:"b" ~rule:"restored";
  check_label "replacement restores support" [[1]] (label t "b");
  Alcotest.(check bool) "remove reports existing" true
    (Atms.remove_justification t "rule");
  check_label "removal clears derivation" [] (label t "b");
  Alcotest.(check bool) "remove reports absent" false
    (Atms.remove_justification t "rule")

let test_retraction_recomputes_downstream () =
  let t = Atms.create () in
  seed t "a" 1;
  register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
  retract t 1;
  check_label "retraction removes seed" [] (label t "a");
  check_label "retraction removes downstream" [] (label t "b")

(* ------------------------------------------------------------------ *)
(* Seeds vs. derived labels                                            *)
(* ------------------------------------------------------------------ *)

let test_derived_label_never_becomes_seed () =
  let t = Atms.create () in
  seed t "a" 1;
  seed t "c" 2;
  register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"left";
  register t "c-b" ~premises:["c"] ~conclusion:"b" ~rule:"right";
  check_label "b has both supports" [[1]; [2]] (label t "b");
  retract t 1;
  check_label "b keeps the surviving support" [[2]] (label t "b");
  (* [2] reached b only through c-b.  If retraction had promoted b's
     intermediate label to a seed, removing the rule would leave it. *)
  ignore (Atms.remove_justification t "c-b");
  check_label "b does not retain a derived label as a seed"
    [] (label t "b")

let test_revoked_seed_stays_revoked_on_refresh () =
  let t = Atms.create () in
  seed t "a" 1;
  register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
  retract t 1;
  check_label "revoked seed empty" [] (label t "a");
  check_label "revoked consequent empty" [] (label t "b");
  Atms.refresh_justifications t;
  check_label "refresh does not resurrect seed" [] (label t "a");
  check_label "refresh does not resurrect consequent" [] (label t "b");
  ignore (Atms.remove_justification t "a-b");
  Atms.refresh_justifications t;
  check_label "refresh after rule removal keeps revocation" [] (label t "b")

(* Removing a subsuming minimal environment can *increase* the number of
   minimal environments of a label: here m is [[1]] while rule [r-small]
   holds, and [[1;2]] / [[1;3]] become minimal once it is removed. *)
let test_removal_can_expose_minimal_environments () =
  let t = Atms.create () in
  Atms.set_label t "s" [[1]];
  Atms.set_label t "p" [[1; 2]];
  Atms.set_label t "q" [[1; 3]];
  register t "r-small" ~premises:["s"] ~conclusion:"m" ~rule:"r";
  register t "r-12" ~premises:["p"] ~conclusion:"m" ~rule:"r";
  register t "r-13" ~premises:["q"] ~conclusion:"m" ~rule:"r";
  check_label "subsuming environment collapses m" [[1]] (label t "m");
  Alcotest.(check bool) "remove subsuming rule" true
    (Atms.remove_justification t "r-small");
  check_label "removal exposes both minimal environments"
    [[1; 2]; [1; 3]] (label t "m")

(* ------------------------------------------------------------------ *)
(* Limits and atomicity                                                *)
(* ------------------------------------------------------------------ *)

let test_candidate_cap_is_atomic () =
  let t = Atms.create ~candidate_cap:1 () in
  Atms.set_label t "a" [[1]; [2]];
  let before_index = Atms.consequents t 1 in
  (try
     register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
     Alcotest.fail "expected candidate cap rejection"
   with Atms_types.Atms_error _ -> ());
  Alcotest.(check bool) "rejected rule absent" true
    (Atms.export_justifications t = []);
  check_label "seed remains accepted" [[1]; [2]] (label t "a");
  check_label "conclusion remains unchanged" [] (label t "b");
  check_strings "reverse index preserved" before_index (Atms.consequents t 1);
  Alcotest.(check bool) "cap failure is not fenced" false
    (Atms.recovery_required t)

let test_work_limit_failure_is_atomic () =
  let t = Atms.create ~max_propagation_rounds:1 () in
  seed t "a" 1;
  let before_index = Atms.consequents t 1 in
  (try
     register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
     Alcotest.fail "expected work-limit rejection"
   with Atms_types.Atms_error (None, "propagation-work-limit") -> ());
  Alcotest.(check bool) "rejected rule absent" true
    (Atms.export_justifications t = []);
  check_label "seed preserved" [[1]] (label t "a");
  check_label "conclusion empty" [] (label t "b");
  check_strings "reverse index preserved" before_index (Atms.consequents t 1);
  Alcotest.(check bool) "round failure is not fenced" false
    (Atms.recovery_required t)

let test_total_work_limit_failure_is_atomic () =
  let t = Atms.create ~max_propagation_work:1 () in
  seed t "a" 1;
  let before_index = Atms.consequents t 1 in
  (try
     register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
     Alcotest.fail "expected total-work rejection"
   with Atms_types.Atms_error (None, "propagation-total-work-limit") -> ());
  Alcotest.(check bool) "rejected rule absent" true
    (Atms.export_justifications t = []);
  check_label "seed preserved" [[1]] (label t "a");
  check_label "conclusion empty" [] (label t "b");
  check_strings "reverse index preserved" before_index (Atms.consequents t 1);
  Alcotest.(check bool) "total-work failure is not fenced" false
    (Atms.recovery_required t)

let test_import_failure_is_atomic () =
  let t = Atms.create ~candidate_cap:1 () in
  Atms.set_label t "a" [[1]; [2]];
  let before = Atms.export_justifications t in
  let snapshot : Atms.justification_snapshot = [{
    key = "a-b"; premises = ["a"]; conclusion = "b"; rule = "copy";
  }] in
  (try
     Atms.import_justifications t snapshot;
     Alcotest.fail "expected candidate cap rejection"
   with Atms_types.Atms_error _ -> ());
  Alcotest.(check bool) "registry preserved" true
    (Atms.export_justifications t = before);
  check_label "seed preserved" [[1]; [2]] (label t "a");
  check_label "conclusion empty" [] (label t "b");
  Alcotest.(check bool) "import cap failure is not fenced" false
    (Atms.recovery_required t)

(* Removing the small subsuming rule would expose two incomparable
   minimal environments downstream; with candidate_cap=1 that recompute
   is rejected, and the removal must roll back without disturbing the
   registry, labels, or reverse index. *)
let test_remove_justification_cap_is_atomic () =
  let t = Atms.create ~candidate_cap:1 () in
  seed t "s" 1;
  seed t "p" 2;
  seed t "q" 3;
  Atms.set_label t "p2" [[1; 2]];
  Atms.set_label t "q2" [[1; 3]];
  (* Keys chosen so the subsuming rule ("a-small") sorts before the
     downstream rule ("z-big") in the deterministic schedule. *)
  register t "a-small" ~premises:["s"] ~conclusion:"m" ~rule:"r";
  register t "r-12" ~premises:["p2"] ~conclusion:"m" ~rule:"r";
  register t "r-13" ~premises:["q2"] ~conclusion:"m" ~rule:"r";
  register t "z-big" ~premises:["m"] ~conclusion:"z" ~rule:"r";
  check_label "m collapsed by subsumption" [[1]] (label t "m");
  let before_export = Atms.export_justifications t in
  let before_index = Atms.consequents t 1 in
  (try
     ignore (Atms.remove_justification t "a-small");
     Alcotest.fail "expected candidate cap rejection on removal"
   with Atms_types.Atms_error (Some _, "candidate-cap-exceeded") -> ());
  Alcotest.(check bool) "registry preserved" true
    (Atms.export_justifications t = before_export);
  check_label "label preserved" [[1]] (label t "m");
  check_strings "reverse index preserved" before_index (Atms.consequents t 1);
  Alcotest.(check bool) "removal cap failure is not fenced" false
    (Atms.recovery_required t)

(* ------------------------------------------------------------------ *)
(* Snapshot determinism                                                *)
(* ------------------------------------------------------------------ *)

let snapshot_of t =
  seed t "a" 3;
  register t "z-rule" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
  register t "a-rule" ~premises:["b"] ~conclusion:"c" ~rule:"copy";
  Atms.export_justifications t

let test_snapshot_round_trip () =
  let t = Atms.create () in
  let snapshot = snapshot_of t in
  Alcotest.(check bool) "export is key-sorted" true
    (List.map (fun (j : Atms.justification) -> j.key) snapshot
     = ["a-rule"; "z-rule"]);
  let t2 = Atms.create () in
  seed t2 "a" 3;
  Atms.import_justifications t2 snapshot;
  Alcotest.(check bool) "stable snapshot" true
    (Atms.export_justifications t2 = snapshot);
  check_label "round-trip support" [[3]] (label t2 "c");
  (* Import order does not affect the registry or the resulting labels. *)
  let t3 = Atms.create () in
  seed t3 "a" 3;
  Atms.import_justifications t3 (List.rev snapshot);
  Alcotest.(check bool) "import order independent" true
    (Atms.export_justifications t3 = snapshot);
  check_label "import order independent support" [[3]] (label t3 "c")

(* ------------------------------------------------------------------ *)
(* Cold reverse-index reconciliation                                   *)
(* ------------------------------------------------------------------ *)

let make_inmem_consequents_backend () =
  let store : (Atms_types.assumption_id, Id.belief_id list) Hashtbl.t =
    Hashtbl.create 64
  in
  let backend : Atms_consequents.backend = {
    put    = (fun aid bids -> Hashtbl.replace store aid bids);
    get    = (fun aid -> Hashtbl.find_opt store aid);
    delete = (fun aid -> Hashtbl.remove store aid);
  } in
  backend, store

let test_cold_index_rebuild_preserves_entries () =
  let t = Atms.create () in
  let backend, store = make_inmem_consequents_backend () in
  Atms.set_consequents_cold_backend t backend;
  (* A tiny budget forces most entries out of the hot tier. *)
  Atms.set_consequents_max_bytes t 200;
  seed t "P" 1;
  seed t "Q" 2;
  seed t "R" 3;
  register t "p-a" ~premises:["P"] ~conclusion:"A" ~rule:"r";
  register t "q-b" ~premises:["Q"] ~conclusion:"B" ~rule:"r";
  register t "r-c" ~premises:["R"] ~conclusion:"C" ~rule:"r";
  for i = 0 to 20 do
    Atms.set_label t (Printf.sprintf "X%02d" i) [[100 + i]]
  done;
  (* A persisted entry that this engine did not derive from its labels
     (for example another engine sharing the backend) must not be wiped
     by a rebuild. *)
  Hashtbl.replace store 999 ["Z"];
  let csq aid = List.sort_uniq compare (Atms.consequents t aid) in
  check_strings "aid 1 hot/cold read" ["A"; "P"] (csq 1);
  check_strings "aid 2 hot/cold read" ["B"; "Q"] (csq 2);
  check_strings "aid 3 hot/cold read" ["C"; "R"] (csq 3);
  check_strings "bulk aid read" ["X00"] (csq 100);
  (* Retraction triggers a full fixed-point recompute and reverse-index
     reconciliation.  Independent entries must survive; only aid 2's
     entry may disappear. *)
  retract t 2;
  check_strings "aid 1 survives rebuild" ["A"; "P"] (csq 1);
  check_strings "aid 3 survives rebuild" ["C"; "R"] (csq 3);
  check_strings "bulk aid survives rebuild" ["X00"] (csq 100);
  check_strings "retracted aid entry removed" [] (csq 2);
  Alcotest.(check (option (list string))) "unrelated persisted entry kept"
    (Some ["Z"]) (Hashtbl.find_opt store 999)

(* ------------------------------------------------------------------ *)
(* Cold publication faults: explicit recovery fencing                  *)
(* ------------------------------------------------------------------ *)

(* A delete fault lands after the closure is published and the reverse
   index reconciliation begins.  The arbitrary backend cannot roll back,
   so every subsequent read and mutation must be fenced. *)
let test_cold_delete_fault_fences () =
  let t = Atms.create () in
  seed t "a" 1;
  register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
  Atms.set_consequents_cold_backend t
    (faulting_backend ~on_delete:(fun () -> failwith "boom-delete") ());
  (try
     register t "a-c" ~premises:["a"] ~conclusion:"c" ~rule:"copy";
     Alcotest.fail "expected cold delete fault"
   with Failure _ -> ());
  Alcotest.(check bool) "engine fenced" true (Atms.recovery_required t);
  expect_recovery "read label fenced" (fun () -> ignore (Atms.label_of t "a"));
  expect_recovery "read consequents fenced" (fun () ->
    ignore (Atms.consequents t 1));
  expect_recovery "register fenced" (fun () ->
    register t "a-d" ~premises:["a"] ~conclusion:"d" ~rule:"copy");
  expect_recovery "seed fenced" (fun () -> seed t "z" 9);
  expect_recovery "remove fenced" (fun () ->
    ignore (Atms.remove_justification t "a-b"));
  expect_recovery "export fenced" (fun () ->
    ignore (Atms.export_justifications t));
  expect_recovery "retract fenced" (fun () ->
    ignore (Atms.retract_assumption t 1 ~reason:"x"))

(* A put fault lands during eviction inside the reverse-index rebuild. *)
let test_cold_put_fault_fences () =
  let t = Atms.create () in
  seed t "a" 1;
  Atms.set_consequents_cold_backend t
    (faulting_backend ~on_put:(fun () -> failwith "boom-put") ());
  (* Tiny budget forces the publish path to evict (and thus put) at once. *)
  Atms.set_consequents_max_bytes t 1;
  (try
     register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
     Alcotest.fail "expected cold put fault"
   with Failure _ -> ());
  Alcotest.(check bool) "engine fenced" true (Atms.recovery_required t);
  expect_recovery "read label fenced" (fun () -> ignore (Atms.label_of t "a"));
  expect_recovery "read consequents fenced" (fun () ->
    ignore (Atms.consequents t 1))

(* Import republishes the whole index; a cold fault there must also fence
   rather than leave the registry rolled back but the index partial. *)
let test_import_cold_fault_fences () =
  let t = Atms.create () in
  seed t "a" 1;
  register t "a-b" ~premises:["a"] ~conclusion:"b" ~rule:"copy";
  Atms.set_consequents_cold_backend t
    (faulting_backend ~on_delete:(fun () -> failwith "boom-delete") ());
  let snapshot : Atms.justification_snapshot = [{
    key = "a-c"; premises = ["a"]; conclusion = "c"; rule = "copy";
  }] in
  (try
     Atms.import_justifications t snapshot;
     Alcotest.fail "expected cold delete fault on import"
   with Failure _ -> ());
  Alcotest.(check bool) "engine fenced" true (Atms.recovery_required t);
  expect_recovery "read label fenced" (fun () -> ignore (Atms.label_of t "a"))

(* ------------------------------------------------------------------ *)
(* Deterministic scheduling and key encoding                           *)
(* ------------------------------------------------------------------ *)

(* The old "\x1f"-joined key made these two distinct applications
   collide; the second silently replaced the first. *)
let test_derive_key_has_no_delimiter_collision () =
  let t = Atms.create () in
  seed t "a" 1;
  seed t "b" 2;
  seed t "a\x1fb" 3;
  ignore (Atms.derive t "x" ~from:["a"; "b"] ~rule:"y");
  ignore (Atms.derive t "x" ~from:["a\x1fb"] ~rule:"y");
  Alcotest.(check int) "two distinct rules registered" 2
    (List.length (Atms.export_justifications t));
  check_label "both supports retained" [[1; 2]; [3]] (label t "x")

let insertion_order_rules = [
  ("r1", ["a"], "d", "copy");
  ("r2", ["b"], "d", "copy");
  ("r3", ["d"], "e", "copy");
  ("r4", ["c"], "e", "copy");
  ("r5", ["e"], "f", "copy");
]

let run_rule_permutation order =
  let t = Atms.create () in
  seed t "a" 1;
  seed t "b" 2;
  seed t "c" 3;
  List.iter (fun (k, p, c, r) ->
    register t k ~premises:p ~conclusion:c ~rule:r) order;
  (label t "d", label t "e", label t "f",
   Atms.propagation_rounds t, Atms.propagation_work t,
   Atms.export_justifications t)

let test_rule_insertion_order_is_deterministic () =
  let rotated =
    match insertion_order_rules with
    | x :: rest -> rest @ [x]
    | [] -> []
  in
  let forward = run_rule_permutation insertion_order_rules in
  let reverse = run_rule_permutation (List.rev insertion_order_rules) in
  let rotated = run_rule_permutation rotated in
  Alcotest.(check bool) "reverse insertion matches" true (forward = reverse);
  Alcotest.(check bool) "rotated insertion matches" true (forward = rotated)

let test_seed_insertion_order_is_deterministic () =
  let run order =
    let t = Atms.create () in
    List.iter (fun (bid, aid) -> seed t bid aid) order;
    register t "r1" ~premises:["a"] ~conclusion:"d" ~rule:"copy";
    register t "r2" ~premises:["b"] ~conclusion:"d" ~rule:"copy";
    (label t "d", Atms.propagation_rounds t, Atms.propagation_work t)
  in
  let forward = run [("a", 1); ("b", 2)] in
  let reverse = run [("b", 2); ("a", 1)] in
  Alcotest.(check bool) "seed order independent" true (forward = reverse)

let test_deferred_retraction_demotes_hypothetical_worlds () =
  let t = Atms.create ~max_consequents_per_forget:2 () in
  let mk src = {
    Atms_types.aid = -1;
    source = src;
    original_source = src;
    confidence = 1.0;
    introduced_at = Time.now ();
  } in
  let a = Atms.add_assumption t (mk Atms_types.User_assertion) in
  (* Fork a hypothetical world inheriting Real's focus (which contains [a]). *)
  let hypo_cid = Atms.fork_focus t ~add:[mk Atms_types.User_assertion] in
  let hypo_wid = (Option.get (Atms.world_of_cid t hypo_cid)).wid in
  (* Create 3 consequents (> cap 2) so retract takes the deferred path. *)
  Atms.set_label t "c1" [[a]];
  Atms.set_label t "c2" [[a]];
  Atms.set_label t "c3" [[a]];
  let rep = Atms.retract_assumption t a ~reason:"deferred-hypo" in
  Alcotest.(check bool) "retraction took deferred path" true rep.deferred;
  Alcotest.(check bool) "hypothetical world demoted immediately" true
    (List.mem hypo_wid rep.demoted_worlds);
  Alcotest.(check bool) "hypothetical world is no longer live" false
    (Atms.world_is_live t hypo_cid);
  Alcotest.(check bool) "Real world remains live" true
    (Atms.world_is_live t Atms.real_context_id)

(* ------------------------------------------------------------------ *)
(* Registration                                                        *)
(* ------------------------------------------------------------------ *)

let () =
  Alcotest.run "ATMS propagation" [
    "fixed-point", [
      "chain", `Quick, test_chain_fixed_point;
      "diamond", `Quick, test_diamond_keeps_alternatives;
      "cycles", `Quick, test_cycles_need_ground_support;
      "later-premise-addition", `Quick, test_later_premise_addition;
      "alternative-withdrawal", `Quick, test_alternative_withdrawal_both_orders;
      "replace-remove", `Quick, test_replace_and_remove;
      "retraction", `Quick, test_retraction_recomputes_downstream;
      "deferred retraction demotes hypothetical worlds", `Quick,
        test_deferred_retraction_demotes_hypothetical_worlds;
    ];
    "seeds-vs-derived", [
      "derived-not-seed", `Quick, test_derived_label_never_becomes_seed;
      "revoked-refresh", `Quick, test_revoked_seed_stays_revoked_on_refresh;
      "removal-exposes-environments", `Quick,
        test_removal_can_expose_minimal_environments;
    ];
    "limits-and-atomicity", [
      "cap atomicity", `Quick, test_candidate_cap_is_atomic;
      "work-limit atomicity", `Quick, test_work_limit_failure_is_atomic;
      "total-work atomicity", `Quick, test_total_work_limit_failure_is_atomic;
      "import atomicity", `Quick, test_import_failure_is_atomic;
      "remove cap atomicity", `Quick, test_remove_justification_cap_is_atomic;
    ];
    "cold-faults", [
      "delete fault fences", `Quick, test_cold_delete_fault_fences;
      "put fault fences", `Quick, test_cold_put_fault_fences;
      "import fault fences", `Quick, test_import_cold_fault_fences;
    ];
    "deterministic", [
      "derive key collision", `Quick, test_derive_key_has_no_delimiter_collision;
      "rule insertion order", `Quick, test_rule_insertion_order_is_deterministic;
      "seed insertion order", `Quick, test_seed_insertion_order_is_deterministic;
    ];
    "caps-and-snapshot", [
      "snapshot round-trip", `Quick, test_snapshot_round_trip;
      "cold index rebuild", `Quick, test_cold_index_rebuild_preserves_entries;
    ];
  ]
