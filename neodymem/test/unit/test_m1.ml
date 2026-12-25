(* M1 milestone tests.

   Covers the invariants pinned by §20.3 for the M1 deliverable:

     I-EC-1     frame correctness
     I-EC-2     canonical replay byte-equality
     I-ATMS-1   retraction soundness on live worlds
     I-ATMS-2   label minimality post-cap
     I-ATMS-2-CAND  candidate-cap fail-loud
     I-ATMS-3   focused-cap honoured
     I-ATMS-3-REAL  Real exempt from K-cap demotion
     I-ATMS-5   nogood soundness
     I-ATMS-5-COLL  nogood canonical-form (no hash aliasing)
     I-ATMS-6   retract idempotence
     I-ATMS-9   aid no-reuse during deferred / under live use *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

(* Use the live monotone clock so each call gets a fresh Time.t;
   For_testing.mint would collide on repeat calls with the same (ns,
   seq) and that's not what these tests are exercising. *)
let mk_ass src = {
  Atms_types.aid = -1;        (* placeholder; add_assumption rewrites *)
  source = src;
  original_source = src;
  confidence = 1.0;
  introduced_at = Time.now ();
}

(* Convenience: build a derived belief whose label is exactly
   the union of single-aid singletons of the given premise aids.

   We do this by directly setting the label via Atms's
   public derive on premises that we've stamped with explicit labels. *)
let stamp_label atms bid label =
  Atms.set_label atms bid label

(* I-EC-1: hand-encoded scenarios match frame-default semantics. *)
let test_ec_frame_lights () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in

  let f_on = { Fluent_pattern.predicate = "lightOn";
               args = [Fluent_pattern.A_string "kitchen"] } in

  let label = [Assumption_set.empty] in
  let ctx = Atms.real_context_id in

  (* No events → not holding. *)
  Alcotest.(check bool) "no events: not holding"
    true (Ec.holds_now ec f_on ~ctx = None);

  (* Init at t=10. *)
  let t1 = Time_testing.mint ~ns:10L ~seq:0 in
  Ec.append ec {
    Ec.event_id = "E0001"; kind = Ec.Init; fluent = f_on;
    value = Some (Ec.V_bool true); at = t1; ctx; label;
  };

  Alcotest.(check bool) "after Init: holds"
    true (Ec.holds_now ec f_on ~ctx <> None);

  (* Term at t=20. *)
  let t2 = Time_testing.mint ~ns:20L ~seq:0 in
  Ec.append ec {
    Ec.event_id = "E0002"; kind = Ec.Term; fluent = f_on;
    value = None; at = t2; ctx; label;
  };

  Alcotest.(check bool) "after Term: not holding"
    true (Ec.holds_now ec f_on ~ctx = None);

  (* holds_at intermediate t=15: still holding. *)
  let t_mid = Time_testing.mint ~ns:15L ~seq:0 in
  Alcotest.(check bool) "holds_at t=15: holding"
    true (Ec.holds_at ec f_on ~at:t_mid ~ctx <> None)

(* I-EC-1: tie-break by seq when Init/Term land at the same ns. *)
let test_ec_frame_tie_break () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let f = { Fluent_pattern.predicate = "p"; args = [] } in
  let label = [Assumption_set.empty] in
  let ctx = Atms.real_context_id in

  let t_init = Time_testing.mint ~ns:100L ~seq:0 in
  let t_term = Time_testing.mint ~ns:100L ~seq:1 in

  Ec.append ec {
    Ec.event_id = "E1"; kind = Ec.Init; fluent = f;
    value = Some (Ec.V_bool true); at = t_init; ctx; label;
  };
  Ec.append ec {
    Ec.event_id = "E2"; kind = Ec.Term; fluent = f;
    value = None; at = t_term; ctx; label;
  };
  Alcotest.(check bool) "Term seq>Init seq at same ns: not holding"
    true (Ec.holds_now ec f ~ctx = None)

(* I-EC-2: canonical_dump is deterministic across insertion order. *)
let test_ec_canonical_dump_order_invariant () =
  Time_testing.reset_for_test ();
  let atms_a = Atms.create () in
  let atms_b = Atms.create () in
  let ec_a = Ec.create atms_a in
  let ec_b = Ec.create atms_b in

  let f1 = { Fluent_pattern.predicate = "p"; args = [Fluent_pattern.A_int 1L] } in
  let f2 = { Fluent_pattern.predicate = "q"; args = [Fluent_pattern.A_int 2L] } in
  let label = [Assumption_set.empty] in
  let ctx = Atms.real_context_id in

  let t1 = Time_testing.mint ~ns:1L ~seq:0 in
  let t2 = Time_testing.mint ~ns:2L ~seq:0 in

  let e1 = { Ec.event_id = "X"; kind = Ec.Init; fluent = f1;
             value = Some (Ec.V_int 7L); at = t1; ctx; label } in
  let e2 = { Ec.event_id = "Y"; kind = Ec.Term; fluent = f2;
             value = None; at = t2; ctx; label } in

  (* Insert in different orders into A and B. *)
  Ec.append ec_a e1;
  Ec.append ec_a e2;
  Ec.append ec_b e2;
  Ec.append ec_b e1;

  let dump_a = Ec.canonical_dump ec_a in
  let dump_b = Ec.canonical_dump ec_b in
  Alcotest.(check bool) "canonical_dump invariant under insert order"
    true (Bytes.equal dump_a dump_b)

(* I-ATMS-1: after retract, no live label contains the aid. *)
let test_atms_retraction_no_orphans () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let a1 = Atms.add_assumption atms (mk_ass User_assertion) in
  let a2 = Atms.add_assumption atms (mk_ass User_assertion) in
  (* B is justified by either {a1} or {a2}. *)
  stamp_label atms "B-001"
    [Assumption_set.of_list [a1]; Assumption_set.of_list [a2]];

  let _ = Atms.retract_assumption atms a1 ~reason:"test" in
  let lab = Atms.label_of atms "B-001" in
  Alcotest.(check bool) "B's label has no inner set containing a1"
    true (List.for_all (fun s -> not (Assumption_set.mem a1 s)) lab);
  Alcotest.(check bool) "B still has a justification"
    true (lab <> [])

(* N1: alternative supports are independent of insertion order, and each
   retract removes only the inner sets that depend on its aid. *)
let test_atms_alternative_supports_both_orders () =
  Time_testing.reset_for_test ();
  let run ~reverse =
    let atms = Atms.create () in
    let a = Atms.add_assumption atms (mk_ass User_assertion) in
    let b = Atms.add_assumption atms (mk_ass User_assertion) in
    let singleton aid = Assumption_set.of_list [aid] in
    let first, second = if reverse then b, a else a, b in
    stamp_label atms "P-first" [singleton first];
    stamp_label atms "P-second" [singleton second];
    ignore (Atms.derive atms "B" ~from:["P-first"] ~rule:"first");
    let merged = Atms.derive atms "B" ~from:["P-second"] ~rule:"second" in
    Alcotest.(check int) "derive returns both alternatives" 2 (List.length merged);
    Alcotest.(check bool) "both reverse indices contain consequent" true
      (List.mem "B" (Atms.consequents atms a)
       && List.mem "B" (Atms.consequents atms b));
    let unchanged = Atms.derive atms "B" ~from:["missing"] ~rule:"empty" in
    Alcotest.(check int) "empty premise preserves independent supports" 2
      (List.length unchanged);
    let retract aid =
      let report = Atms.retract_assumption atms aid ~reason:"test" in
      Alcotest.(check bool) "alternative retract is synchronous"
        false report.deferred;
      Atms.label_of atms "B"
    in
    let after_one = retract a in
    Alcotest.(check int) "one alternative remains" 1
      (Atms_label.cardinal_inner_sets after_one);
    Alcotest.(check bool) "remaining support is b"
      true (List.exists (Assumption_set.equal (Assumption_set.of_list [b]))
              after_one);
    let after_both = retract b in
    Alcotest.(check int) "both alternatives are gone" 0
      (Atms_label.cardinal_inner_sets after_both)
  in
  run ~reverse:false;
  run ~reverse:true

(* N3: an acknowledged deferred retract is semantically effective before
   the worker strips labels.  The revoked alternative is invisible and
   cannot be used by a new derivation, while the independent alternative
   remains visible. *)
let test_atms_deferred_retract_is_immediately_visible () =
  Time_testing.reset_for_test ();
  let atms = Atms.create ~max_consequents_per_forget:0 () in
  let ec = Ec.create atms in
  let a = Atms.add_assumption atms (mk_ass User_assertion) in
  let b = Atms.add_assumption atms (mk_ass User_assertion) in
  let singleton aid = Assumption_set.of_list [aid] in
  Atms.set_label atms "B-a" [singleton a];
  Atms.set_label atms "B-b" [singleton b];
  let fluent = { Fluent_pattern.predicate = "deferred"; args = [] } in
  let t_a = Time_testing.mint ~ns:1L ~seq:0 in
  let t_b = Time_testing.mint ~ns:2L ~seq:0 in
  Ec.append ec { Ec.event_id = "E-a"; kind = Ec.Init; fluent;
                 value = Some (Ec.V_bool true); at = t_a;
                 ctx = Atms.real_context_id; label = [singleton a] };
  Ec.append ec { Ec.event_id = "E-b"; kind = Ec.Init; fluent;
                 value = Some (Ec.V_bool true); at = t_b;
                 ctx = Atms.real_context_id; label = [singleton b] };
  let report = Atms.retract_assumption atms a ~reason:"deferred-test" in
  Alcotest.(check bool) "retract is deferred" true report.deferred;
  Alcotest.(check int) "deferred retract records immediate nogood" 1
    (List.length report.nogoods_recorded);
  let e_a = { Ec.event_id = "E-a"; kind = Ec.Init; fluent;
              value = Some (Ec.V_bool true); at = t_a;
              ctx = Atms.real_context_id; label = [singleton a] } in
  let e_b = { Ec.event_id = "E-b"; kind = Ec.Init; fluent;
              value = Some (Ec.V_bool true); at = t_b;
              ctx = Atms.real_context_id; label = [singleton b] } in
  Alcotest.(check bool) "revoked event immediately invisible" false
    (Ec.visible_in_ctx atms Atms.real_context_id e_a);
  Alcotest.(check bool) "independent event remains visible" true
    (Ec.visible_in_ctx atms Atms.real_context_id e_b);
  let e_both = { Ec.event_id = "E-both"; kind = Ec.Init; fluent;
                 value = Some (Ec.V_bool true); at = t_b;
                 ctx = Atms.real_context_id;
                 label = [singleton a; singleton b] } in
  Alcotest.(check bool) "alternative label keeps live environment" true
    (Ec.visible_in_ctx atms Atms.real_context_id e_both);
  let h = Atms.add_assumption atms (mk_ass (Hypothetical "elsewhere")) in
  let mixed = { e_both with label = [singleton a; singleton h] } in
  Alcotest.(check bool) "focus and consistency require the same environment"
    false (Ec.visible_in_ctx atms Atms.real_context_id mixed);
  Alcotest.(check bool) "query retains independent support before drain" true
    (Ec.holds_now ec fluent ~ctx:Atms.real_context_id <> None);
  ignore (Atms.retract_assumption atms b ~reason:"second-deferred");
  Alcotest.(check bool) "query loses final support before either drain" true
    (Ec.holds_now ec fluent ~ctx:Atms.real_context_id = None);
  (* A pending aid must also be rejected by derive, before queue drain. *)
  Atms.set_label atms "P-a" [singleton a];
  let derived = Atms.derive atms "B-new" ~from:["P-a"] ~rule:"reuse" in
  Alcotest.(check int) "revoked aid cannot rejustify derivation" 0
    (Atms_label.cardinal_inner_sets derived);
  Atms.set_label atms "B-stale" [singleton a];
  let stale = Atms.derive atms "B-stale" ~from:["missing"] ~rule:"empty" in
  Alcotest.(check int) "empty derivation removes revoked old support" 0
    (List.length stale);
  (match Atms.drain_deferred_batch atms a ~batch_size:10 with
   | Atms.Drain_done -> ()
   | _ -> Alcotest.fail "deferred retract did not drain")

(* A fresh engine must restore semantic revocation before draining cold rows. *)
let test_deferred_resume_restores_revocation () =
  Time_testing.reset_for_test ();
  let rows = Hashtbl.create 4 in
  let backend : Atms_deferred.backend = {
    put = (fun aid row -> Hashtbl.replace rows aid row);
    get = (fun aid -> Hashtbl.find_opt rows aid);
    delete = (fun aid -> Hashtbl.remove rows aid);
    iter = (fun f -> Hashtbl.iter f rows);
  } in
  let setup () =
    let t = Atms.create ~max_consequents_per_forget:0 () in
    let aid = Atms.add_assumption t (mk_ass User_assertion) in
    Atms.set_label t "persisted" [Assumption_set.of_list [aid]];
    Atms.set_deferred_cold_backend t backend;
    t, aid
  in
  let original, aid = setup () in
  let at = Time_testing.mint ~ns:123L ~seq:0 in
  ignore (Atms.retract_assumption_at original aid ~reason:"test" ~at);
  let restored, restored_aid = setup () in
  Alcotest.(check int) "same reconstructed aid" aid restored_aid;
  Atms.resume_pending_deferred restored;
  let label = Atms.label_of restored "persisted" in
  Alcotest.(check bool) "stored label still awaits cleanup" true (label <> []);
  Alcotest.(check bool) "restored revocation immediately hides label" false
    (Atms.label_filter_for restored Atms.real_context_id label);
  Alcotest.(check bool) "restored timestamp" true
    (match Atms_nogood.all restored.nogoods with
     | [ng] -> Time.compare ng.at at = 0 | _ -> false);
  Atms.resume_pending_deferred restored;
  Alcotest.(check int) "resume does not duplicate nogoods" 1
    (List.length (Atms_nogood.all restored.nogoods));
  ignore (Atms.retract_assumption restored aid ~reason:"again");
  let enqueues, _, _, _ = Atms.pending_deferred_stats restored in
  Alcotest.(check int) "repeat retract does not enqueue again" 0 enqueues;
  Alcotest.(check int) "revoked support cannot derive after resume" 0
    (List.length (Atms.derive restored "new" ~from:["persisted"] ~rule:"test"))

let test_deferred_enqueue_failure_preserves_support () =
  Time_testing.reset_for_test ();
  let t = Atms.create ~max_consequents_per_forget:0 () in
  let aid = Atms.add_assumption t (mk_ass User_assertion) in
  let label = [Assumption_set.of_list [aid]] in
  Atms.set_label t "B" label;
  let failed = ref false in
  let backend : Atms_deferred.backend = {
    put = (fun _ _ -> raise Exit);
    get = (fun _ -> None);
    delete = (fun _ -> ());
    iter = (fun _ -> ());
  } in
  Atms.set_deferred_cold_backend t backend;
  (try ignore (Atms.retract_assumption t aid ~reason:"fail")
   with Exit -> failed := true);
  Alcotest.(check bool) "backend failure propagated" true !failed;
  Alcotest.(check int) "failed enqueue leaves no pending hot row" 0
    (Atms.pending_deferred_count t);
  Alcotest.(check bool) "failed enqueue leaves support visible" true
    (Atms.label_filter_for t Atms.real_context_id label);
  Atms.set_deferred_cold_backend t { backend with put = (fun _ _ -> ()) };
  let report = Atms.retract_assumption t aid ~reason:"retry" in
  Alcotest.(check bool) "retry is not suppressed as already retracted" true
    report.deferred;
  Alcotest.(check bool) "successful retry revokes support" false
    (Atms.label_filter_for t Atms.real_context_id label)

(* I-ATMS-2: every kept inner set is minimal within the kept set. *)
let test_atms_label_minimality () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let a1 = Atms.add_assumption atms (mk_ass User_assertion) in
  let a2 = Atms.add_assumption atms (mk_ass User_assertion) in
  let a3 = Atms.add_assumption atms (mk_ass User_assertion) in

  (* B labeled with {a1}, {a1, a2}, {a3}. *)
  let raw = [
    Assumption_set.of_list [a1];
    Assumption_set.of_list [a1; a2];
    Assumption_set.of_list [a3];
  ] in
  stamp_label atms "B-002" (Atms_label.normalize raw);
  let lab = Atms.label_of atms "B-002" in
  (* {a1, a2} should be dropped as a strict superset of {a1}. *)
  Alcotest.(check bool) "{a1,a2} dropped (strict superset of {a1})"
    false (List.exists
             (fun s -> Assumption_set.equal s
                         (Assumption_set.of_list [a1; a2])) lab);
  Alcotest.(check int) "label has 2 inner sets after minimization"
    2 (List.length lab)

(* I-ATMS-2-CAND: candidate-cap fail-loud. *)
let test_atms_candidate_cap_fail_loud () =
  Time_testing.reset_for_test ();
  (* Use a deliberately tiny candidate cap so we can construct the
     failure with a small fixture. *)
  let atms = Atms.create ~candidate_cap:8 ~inner_set_cap:16 () in
  let a = Array.init 6 (fun _ -> Atms.add_assumption atms (mk_ass User_assertion)) in
  (* Each premise has 4 inner sets; 4*4*4 = 64 > 8. *)
  let four_singletons offset =
    [Assumption_set.of_list [a.(offset)];
     Assumption_set.of_list [a.(offset + 1)];
     Assumption_set.of_list [a.(offset + 2)];
     Assumption_set.of_list [a.(offset + 3)]]
  in
  stamp_label atms "P1" (four_singletons 0);
  stamp_label atms "P2" (four_singletons 1);
  stamp_label atms "P3" (four_singletons 2);
  let old_support = Assumption_set.of_list [a.(0)] in
  stamp_label atms "B-CAND" [old_support];
  let old_consequents = Atms.consequents atms a.(0) in

  let raised = ref false in
  (try
     let _ = Atms.derive atms "B-CAND" ~from:["P1"; "P2"; "P3"] ~rule:"R" in
     ()
   with Atms_types.Atms_error (Some _, "candidate-cap-exceeded") ->
     raised := true);
  Alcotest.(check bool) "candidate-cap raises Atms_error"
    true !raised;
  Alcotest.(check bool) "audit kind atms_candidate_cap emitted"
    true (List.mem "atms_candidate_cap"
            (Atms_testing.emitted_audit_kinds atms));
  Alcotest.(check bool) "rejected derivation preserves old support"
    true (Atms.label_of atms "B-CAND" = [old_support]);
  Alcotest.(check (list string)) "rejected derivation leaves reverse index"
    old_consequents (Atms.consequents atms a.(0));
  Alcotest.(check int) "fresh rejected target stays empty" 0
    (Atms_label.cardinal_inner_sets (Atms.label_of atms "fresh-target"));
  (try
     let _ = Atms.derive atms "fresh-target" ~from:["P1"; "P2"; "P3"] ~rule:"R" in
     ()
   with Atms_types.Atms_error _ -> ());
  Alcotest.(check int) "fresh rejected target remains empty" 0
    (Atms_label.cardinal_inner_sets (Atms.label_of atms "fresh-target"))

(* I-ATMS-3: active_worlds <= focus_cap. *)
let test_atms_focused_cap_honoured () =
  Time_testing.reset_for_test ();
  let atms = Atms.create ~focus_cap:4 () in
  for _ = 1 to 20 do
    let _ = Atms.fork_focus atms ~add:[mk_ass User_assertion] in ()
  done;
  Alcotest.(check bool) "active_worlds <= focus_cap"
    true (Atms.active_worlds atms <= 4)

(* I-ATMS-3-REAL: Real never demoted.  Stronger form: after burst-fork
   above the cap, the Real world entry must remain queryable via its
   fixed cid AND a Real-only-justified belief must still be `Live (and
   not via the unjustified-fallback path: we check the label is non-
   empty before trusting `Live). *)
let test_atms_real_exempt () =
  Time_testing.reset_for_test ();
  let atms = Atms.create ~focus_cap:4 () in
  for _ = 1 to 50 do
    let _ = Atms.fork_focus atms ~add:[mk_ass User_assertion] in ()
  done;
  Alcotest.(check bool) "Real ctx still resolvable after burst-fork"
    true (Atms.world_of_cid atms Atms.real_context_id <> None);
  let aid = Atms.add_assumption atms (mk_ass User_assertion) in
  stamp_label atms "B-REAL" [Assumption_set.of_list [aid]];
  let lab = Atms.label_of atms "B-REAL" in
  Alcotest.(check bool) "B-REAL label is non-empty"
    true (lab <> []);
  Alcotest.(check bool) "Real-only belief stays `Live"
    true (match Atms.world_status atms "B-REAL" with `Live -> true | _ -> false)

(* I-ATMS-4: Hypothetical-tagged aids do NOT enter Real's focus.  The
   prior implementation of [add_assumption] / [fork_focus] minted aids
   straight into Real.focus regardless of [a.source], silently
   violating I-ATMS-4.  Pin the fix: after a hypothetical fork, the
   minted aid must be in the new world's focus and absent from Real. *)
let test_atms_hypothetical_isolation () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  (* Snapshot Real's focus before the fork. *)
  let real = match Atms.world_of_cid atms Atms.real_context_id with
    | Some w -> w | None -> Alcotest.fail "no Real world" in
  let real_focus_before = real.focus in
  let h_assumption = mk_ass (Hypothetical "C-test") in
  let _new_cid = Atms.fork_focus atms ~add:[h_assumption] in
  (* Real's focus must be byte-equal to before. *)
  let real_after = match Atms.world_of_cid atms Atms.real_context_id with
    | Some w -> w | None -> Alcotest.fail "no Real world" in
  Alcotest.(check bool) "Real.focus unchanged by Hypothetical fork"
    true (Assumption_set.equal real_focus_before real_after.focus);
  (* And the directly-minted Hypothetical-source path also keeps the
     aid out of Real (in case a caller bypasses fork_focus). *)
  let _h_aid = Atms.add_assumption atms (mk_ass (Hypothetical "C-test2")) in
  let real_after2 = match Atms.world_of_cid atms Atms.real_context_id with
    | Some w -> w | None -> Alcotest.fail "no Real world" in
  Alcotest.(check bool) "Real.focus unchanged by direct Hypothetical add"
    true (Assumption_set.equal real_focus_before real_after2.focus)

(* I-ATMS-5: is_inconsistent finds supersets of a recorded nogood. *)
let test_atms_nogood_soundness () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let a1 = Atms.add_assumption atms (mk_ass User_assertion) in
  let a2 = Atms.add_assumption atms (mk_ass User_assertion) in
  let a3 = Atms.add_assumption atms (mk_ass User_assertion) in
  let _ = Atms.retract_assumption atms a1 ~reason:"test" in
  Alcotest.(check bool) "{a1} is inconsistent"
    true (Atms_nogood.is_inconsistent atms.nogoods
            (Assumption_set.of_list [a1]));
  Alcotest.(check bool) "{a1,a2,a3} (superset) is inconsistent"
    true (Atms_nogood.is_inconsistent atms.nogoods
            (Assumption_set.of_list [a1; a2; a3]));
  Alcotest.(check bool) "{a2,a3} (no a1) is consistent"
    false (Atms_nogood.is_inconsistent atms.nogoods
             (Assumption_set.of_list [a2; a3]))

(* I-ATMS-5-COLL: hash collision must not alias.  We forge a fake
   collision by directly inserting two records with the same hash
   bucket but different canonical lists is tricky in BLAKE2b; instead
   we test the structural property that is_inconsistent compares
   canonical sets, not hashes; by recording {a1} and asking about
   {a2} which is unrelated. *)
let test_atms_nogood_no_aliasing () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let a1 = Atms_testing.mint_assumption_id 1 in
  let a2 = Atms_testing.mint_assumption_id 2 in
  Atms_nogood.record atms.nogoods {
    Atms_nogood.assumptions = Assumption_set.of_list [a1];
    reason = External_constraint EC_user_constraint;
    at = Time_testing.mint ~ns:1L ~seq:0;
  };
  Alcotest.(check bool) "different aid not flagged inconsistent"
    false (Atms_nogood.is_inconsistent atms.nogoods
             (Assumption_set.of_list [a2]))

(* I-ATMS-6: retract is idempotent. *)
let test_atms_retract_idempotent () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let a = Atms.add_assumption atms (mk_ass User_assertion) in
  stamp_label atms "B" [Assumption_set.of_list [a]];
  let r1 = Atms.retract_assumption atms a ~reason:"first" in
  let r2 = Atms.retract_assumption atms a ~reason:"second" in
  Alcotest.(check bool) "first call: not deferred" false r1.deferred;
  Alcotest.(check (list string)) "second call: empty revoked"
    [] r2.revoked_beliefs;
  Alcotest.(check int) "second call: empty new_unjustified"
    0 (List.length r2.new_unjustified);
  Alcotest.(check int) "second call: empty nogoods_recorded"
    0 (List.length r2.nogoods_recorded)

(* I-ATMS-9: aid is never re-minted, even within a tight loop. *)
let test_atms_aid_no_reuse () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let aids = Array.init 100 (fun _ ->
    Atms.add_assumption atms (mk_ass User_assertion)) in
  (* All distinct? *)
  let unique = Array.to_list aids |> List.sort_uniq compare in
  Alcotest.(check int) "100 aids all distinct" 100 (List.length unique);
  (* Retract several, then mint more; none of the new ones should
     reuse the retracted aids. *)
  let retracted = [aids.(0); aids.(10); aids.(50)] in
  List.iter (fun a ->
    let _ = Atms.retract_assumption atms a ~reason:"test" in ()) retracted;
  let more = Array.init 20 (fun _ ->
    Atms.add_assumption atms (mk_ass User_assertion)) in
  Array.iter (fun a ->
    Alcotest.(check bool) (Printf.sprintf "aid %d not in retracted set" a)
      false (List.mem a retracted)) more

(* I-ATMS-2 cross-check: derive really uses cross-product, not concat. *)
let test_atms_derive_cross_product () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let a1 = Atms.add_assumption atms (mk_ass User_assertion) in
  let a2 = Atms.add_assumption atms (mk_ass User_assertion) in
  let a3 = Atms.add_assumption atms (mk_ass User_assertion) in
  stamp_label atms "P1" [Assumption_set.of_list [a1];
                         Assumption_set.of_list [a2]];
  stamp_label atms "P2" [Assumption_set.of_list [a3]];
  let lab = Atms.derive atms "B" ~from:["P1"; "P2"] ~rule:"R" in
  (* Expect {a1,a3} and {a2,a3} as the two inner sets. *)
  Alcotest.(check int) "derive yields 2 inner sets" 2 (List.length lab);
  Alcotest.(check bool) "{a1,a3} present"
    true (List.exists
            (fun s -> Assumption_set.equal s
                        (Assumption_set.of_list [a1; a3])) lab);
  Alcotest.(check bool) "{a2,a3} present"
    true (List.exists
            (fun s -> Assumption_set.equal s
                        (Assumption_set.of_list [a2; a3])) lab)

let query_fluent = { Fluent_pattern.predicate = "query_p"; args = [] }

let query_event ~id ~kind ~ctx ~label ?value at =
  { Ec.event_id = id; kind; fluent = query_fluent; value; at; ctx; label }

let test_ec_query_unknown () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  Alcotest.(check bool) "empty Real query is Unknown" true
    (Ec.query_now ec query_fluent ~ctx:Atms.real_context_id = Ec.Unknown);
  Alcotest.(check bool) "missing context is explicit" true
    (Ec.query_now ec query_fluent ~ctx:"missing-context" = Ec.Unknown_context)

let test_ec_query_terminated () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let label = [Assumption_set.empty] in
  Ec.append ec (query_event ~id:"QI" ~kind:Ec.Init
    ~ctx:Atms.real_context_id ~label ~value:(Ec.V_bool true)
    (Time_testing.mint ~ns:1L ~seq:0));
  Ec.append ec (query_event ~id:"QT" ~kind:Ec.Term
    ~ctx:Atms.real_context_id ~label
    (Time_testing.mint ~ns:2L ~seq:0));
  Alcotest.(check bool) "latest Term is Terminated" true
    (Ec.query_now ec query_fluent ~ctx:Atms.real_context_id = Ec.Terminated)

let test_ec_query_real_ignores_hypotheticals () =
  Time_testing.reset_for_test ();
  let atms = Atms.create ~focus_cap:512 () in
  let ec = Ec.create atms in
  let label = [Assumption_set.empty] in
  Ec.append ec (query_event ~id:"QR" ~kind:Ec.Init
      ~ctx:Atms.real_context_id ~label ~value:(Ec.V_bool true)
    (Time_testing.mint ~ns:1L ~seq:0));
  for i = 0 to 300 do
    Ec.append ec (query_event ~id:(Printf.sprintf "H%03d" i) ~kind:Ec.Term
      ~ctx:(Printf.sprintf "H%025d" i) ~label
      (Time_testing.mint ~ns:(Int64.of_int (10 + i)) ~seq:0))
  done;
  match Ec.query_now ~scan_budget:1 ec query_fluent ~ctx:Atms.real_context_id with
  | Ec.Supported (Ec.V_bool true) -> ()
  | _ -> Alcotest.fail "unrelated hypothetical events must not affect Real"

let test_ec_query_budget_after_filter () =
  Time_testing.reset_for_test ();
  let atms = Atms.create ~focus_cap:4 () in
  let ec = Ec.create atms in
  let label = [Assumption_set.empty] in
  for i = 0 to 2 do
    Ec.append ec (query_event ~id:(Printf.sprintf "Q%02d" i) ~kind:Ec.Init
      ~ctx:Atms.real_context_id ~label ~value:(Ec.V_int (Int64.of_int i))
      (Time_testing.mint ~ns:(Int64.of_int (i + 1)) ~seq:0))
  done;
  Alcotest.(check bool) "visible matching candidates exceed budget" true
    (Ec.query_now ~scan_budget:1 ec query_fluent ~ctx:Atms.real_context_id
     = Ec.Incomplete);
  Alcotest.(check bool) "zero visible candidates remain Unknown" true
    (Ec.query_now ~scan_budget:1 ec
       { Fluent_pattern.predicate = "other"; args = [] }
       ~ctx:Atms.real_context_id = Ec.Unknown)

let test_ec_query_revoked () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let aid = Atms.add_assumption atms (mk_ass Atms_types.User_assertion) in
  let label = [[aid]] in
  Ec.append ec (query_event ~id:"revoked-support" ~kind:Ec.Init
    ~ctx:Atms.real_context_id ~label ~value:(Ec.V_bool true)
    (Time_testing.mint ~ns:1L ~seq:0));
  ignore (Atms.retract_assumption atms aid
            ~reason:(Atms_nogood.User_retract "revoked-support"));
  Alcotest.(check bool) "revoked Real support is excluded" true
    (Ec.query_now ec query_fluent ~ctx:Atms.real_context_id = Ec.Unknown)

let test_ec_query_demoted () =
  Time_testing.reset_for_test ();
  let atms = Atms.create ~focus_cap:2 () in
  let ec = Ec.create atms in
  let a = mk_ass Atms_types.User_assertion in
  let c1 = Atms.fork_focus atms ~add:[a] in
  ignore (Atms.fork_focus atms ~add:[mk_ass Atms_types.User_assertion]);
  Alcotest.(check bool) "demoted context is explicit" true
    (Ec.query_now ec query_fluent ~ctx:c1 = Ec.Demoted_context)

let () =
  Alcotest.run "neodymem M1" [
    "ec", [
      Alcotest.test_case "frame: lights example" `Quick test_ec_frame_lights;
      Alcotest.test_case "frame: tie-break by seq" `Quick test_ec_frame_tie_break;
      Alcotest.test_case "canonical_dump: order-invariant" `Quick
        test_ec_canonical_dump_order_invariant;
      Alcotest.test_case "query result: unknown" `Quick
        test_ec_query_unknown;
      Alcotest.test_case "query result: terminated" `Quick
        test_ec_query_terminated;
      Alcotest.test_case "query result: Real ignores >256 hypothetical events" `Quick
        test_ec_query_real_ignores_hypotheticals;
      Alcotest.test_case "query result: budget after context filter" `Quick
        test_ec_query_budget_after_filter;
      Alcotest.test_case "query result: revoked support" `Quick
        test_ec_query_revoked;
      Alcotest.test_case "query result: demoted context" `Quick
        test_ec_query_demoted;
    ];
    "atms", [
      Alcotest.test_case "I-ATMS-1 retraction soundness" `Quick
        test_atms_retraction_no_orphans;
      Alcotest.test_case "N1 alternative supports, both orders" `Quick
        test_atms_alternative_supports_both_orders;
      Alcotest.test_case "N3 deferred retract immediate visibility" `Quick
        test_atms_deferred_retract_is_immediately_visible;
      Alcotest.test_case "N3 fresh-engine recovery revokes before drain" `Quick
        test_deferred_resume_restores_revocation;
      Alcotest.test_case "N3 failed enqueue preserves support and retry" `Quick
        test_deferred_enqueue_failure_preserves_support;
      Alcotest.test_case "I-ATMS-2 label minimality" `Quick
        test_atms_label_minimality;
      Alcotest.test_case "I-ATMS-2-CAND candidate-cap fail-loud" `Quick
        test_atms_candidate_cap_fail_loud;
      Alcotest.test_case "I-ATMS-3 focused-cap" `Quick
        test_atms_focused_cap_honoured;
      Alcotest.test_case "I-ATMS-3-REAL Real exempt" `Quick
        test_atms_real_exempt;
      Alcotest.test_case "I-ATMS-4 Hypothetical isolation" `Quick
        test_atms_hypothetical_isolation;
      Alcotest.test_case "I-ATMS-5 nogood soundness" `Quick
        test_atms_nogood_soundness;
      Alcotest.test_case "I-ATMS-5-COLL no aliasing" `Quick
        test_atms_nogood_no_aliasing;
      Alcotest.test_case "I-ATMS-6 retract idempotence" `Quick
        test_atms_retract_idempotent;
      Alcotest.test_case "I-ATMS-9 aid no reuse" `Quick
        test_atms_aid_no_reuse;
      Alcotest.test_case "derive cross-product" `Quick
        test_atms_derive_cross_product;
    ];
  ]
