(* M8: Hypothetical reasoning (§15).  Pinned: I-ATMS-4, I-CTX-1,
   I-HYP-1, I-HYP-2.

   I-ATMS-4 (Hypothetical isolation).  No assumption tagged
   [Hypothetical c] appears in any inner set of any belief whose
   context is Real.  Backstop for the M1 invariant: re-asserted at
   the §15 boundary because [Hypo.assume] is the production minting
   site for Hypothetical-tagged aids.

   I-CTX-1 (context structure).  (a) parent chain acyclic; (b) kind
   immutable through Bin_prot round-trip; (c) brand_of_kind /
   kind_of_brand bijection on the closed set; (d) label_filter
   regenerated on of_serializable.

   I-HYP-1 (no leakage).  For any hypothetical c and any belief b in
   the parent context's view, parent's holds_now(b) is unchanged by
   any sequence of assume/holds_in/would_conflict_on_commit ops on c.

   I-HYP-2 (commit retract clean).  After commit ~Retract, no belief
   depends on a now-retracted parent assumption. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_hypo

let mk_ass ?(confidence = 1.0) src = {
  Atms_types.aid = -1;
  source = src;
  original_source = src;
  confidence;
  introduced_at = Time.now ();
}

let p_holds_dummy : Neo_d.proposition =
  let f : Neo_d.fluent = {
    fid       = "F_test";
    predicate = "Test";
    args      = [];
  } in
  Neo_d.P_holds f

(* {1 I-CTX-1; context structure invariants.} *)

let test_ctx1_brand_bijection () =
  Alcotest.(check string) "Real -> RealContext"
    "RealContext" (Context.brand_of_kind Context.Real);
  Alcotest.(check string) "Hypothetical -> HypotheticalContext"
    "HypotheticalContext" (Context.brand_of_kind Context.Hypothetical);
  (match Context.kind_of_brand "RealContext" with
   | Some Context.Real -> ()
   | _ -> Alcotest.fail "RealContext should map to Real");
  (match Context.kind_of_brand "HypotheticalContext" with
   | Some Context.Hypothetical -> ()
   | _ -> Alcotest.fail "HypotheticalContext should map to Hypothetical");
  (match Context.kind_of_brand "Bogus" with
   | None -> ()
   | Some _ -> Alcotest.fail "unknown brand should be None")

let test_ctx1_kind_immutable_through_binprot () =
  let atms = Atms.create () in
  let parent = Context.real atms in
  let c = Context.fork_hypothetical ~parent ~atms ~add:[] in
  let s = Context.to_serializable c in
  let buf = Bin_prot.Common.create_buf 1024 in
  let len = Context.bin_write_serializable buf ~pos:0 s in
  let pos_ref = ref 0 in
  let s' = Context.bin_read_serializable buf ~pos_ref in
  let _ = len in
  Alcotest.(check string) "cid preserved" s.cid s'.cid;
  Alcotest.(check bool) "kind preserved through Bin_prot"
    true (s.kind = s'.kind);
  (* Round-trip the runtime [t]: kind survives the of_serializable
     reconstruction and brand_of_kind matches. *)
  let c' = Context.of_serializable s' atms in
  Alcotest.(check string) "brand of kind matches"
    (Context.brand_of_kind c.kind) (Context.brand_of_kind c'.kind)

let test_ctx1_parent_chain_acyclic () =
  (* Production fork_hypothetical produces an acyclic chain by
     construction: [parent.parent = None] for [Context.real], and
     each fork sets [parent = Some parent.cid] one level above.
     The For_testing helper [mint_circular_parent] is the
     adversarial constructor; we verify the production path is
     acyclic. *)
  let atms = Atms.create () in
  let real = Context.real atms in
  let c1 = Context.fork_hypothetical ~parent:real ~atms ~add:[] in
  let c2 = Context.fork_hypothetical ~parent:c1 ~atms ~add:[] in
  let chain_terminates_at_real (start : Context.t) : bool =
    let visited = Hashtbl.create 8 in
    let rec walk (cid : Id.context_id) =
      if Hashtbl.mem visited cid then false
      else begin
        Hashtbl.add visited cid ();
        if cid = Atms.real_context_id then true
        else
          match Context.of_id cid atms with
          | Error _ -> false
          | Ok c ->
              (match c.parent with
               | None -> cid = Atms.real_context_id
               | Some p -> walk p)
      end
    in
    walk start.cid
  in
  Alcotest.(check bool) "real->Real terminator" true
    (chain_terminates_at_real real);
  Alcotest.(check bool) "c1 chain terminates at Real" true
    (chain_terminates_at_real c1);
  Alcotest.(check bool) "c2 chain terminates at Real" true
    (chain_terminates_at_real c2)

let test_ctx1_label_filter_rebuilt () =
  let atms = Atms.create () in
  let parent = Context.real atms in
  let c = Context.fork_hypothetical ~parent ~atms ~add:[] in
  let s = Context.to_serializable c in
  let c' = Context.of_serializable s atms in
  (* The reconstructed label_filter must produce the same accept/reject
     decision on the engine's live label_filter for the same cid. *)
  let live_filter = Atms.label_filter_for atms c.cid in
  let probe : Atms_label.t = [Assumption_set.empty] in
  Alcotest.(check bool) "label_filter matches live"
    (live_filter probe) (c'.label_filter probe)

(* {1 I-ATMS-4; Hypothetical isolation.} *)

let test_atms4_no_hyp_aid_in_real_label () =
  let atms = Atms.create () in
  let _real = Context.real atms in
  (* Add a regular User_assertion assumption - lands in Real focus. *)
  let user_aid = Atms.add_assumption atms (mk_ass Atms_types.User_assertion) in
  (* Set a Real-context belief whose label uses [user_aid]. *)
  let bid_real : Id.belief_id = "B_real" in
  Atms.set_label atms bid_real
    [Assumption_set.of_list [user_aid]];
  (* Now fork a hypothetical context via Hypo.assume.  This mints a
     Hypothetical-tagged aid into the new world's focus. *)
  let parent = Context.real atms in
  let hyp_ctx =
    Hypo.assume ~atms ~parent ~confidence:1.0 p_holds_dummy ()
  in
  (* Locate the just-minted Hypothetical aid. *)
  let hyp_aids =
    List.filter
      (fun aid ->
         match Atms.find_assumption atms aid with
         | Some a ->
             (match a.source with
              | Atms_types.Hypothetical _ -> true
              | _ -> false)
         | None -> false)
      (Assumption_set.to_list hyp_ctx.focus)
  in
  Alcotest.(check bool) "at least one Hypothetical aid created"
    true (List.length hyp_aids >= 1);
  (* I-ATMS-4: no Hypothetical aid appears in any Real-context belief
     label.  Walk all beliefs whose label is visible from Real and
     verify. *)
  let real_filter = Atms.label_filter_for atms Atms.real_context_id in
  Hashtbl.iter (fun bid lab ->
    if real_filter lab then
      List.iter (fun s ->
        List.iter (fun hyp_aid ->
          if Assumption_set.mem hyp_aid s then
            Alcotest.failf
              "I-ATMS-4: Hypothetical aid %d found in Real belief %s label"
              hyp_aid bid
        ) hyp_aids
      ) lab
  ) atms.belief_label

(* {1 I-HYP-1; no leakage.} *)

let test_hyp1_no_leakage () =
  let atms = Atms.create () in
  let ec = Ec.create atms in
  (* Set up a parent-context belief: [bid_parent] under
     [{user_aid}].  Snapshot its label before any hypothetical ops. *)
  let user_aid = Atms.add_assumption atms (mk_ass Atms_types.User_assertion) in
  let bid_parent : Id.belief_id = "B_parent" in
  let label_pre = [Assumption_set.of_list [user_aid]] in
  Atms.set_label atms bid_parent label_pre;
  let parent_real_focus_pre = atms.real_world.focus in
  (* Append a parent-context Init event so holds_now returns Some. *)
  let f : Fluent_pattern.t = {
    predicate = "lightOn";
    args      = [Fluent_pattern.A_string "kitchen"];
  } in
  Ec.append ec {
    Ec.event_id = "E_pre";
    kind        = Ec.Init;
    fluent      = f;
    value       = Some (Ec.V_bool true);
    at          = Time.now ();
    ctx         = Atms.real_context_id;
    label       = label_pre;
  };
  let parent_real_holds_pre = Ec.holds_now ec f ~ctx:Atms.real_context_id in
  Alcotest.(check bool) "parent holds_now is Some pre"
    true (Option.is_some parent_real_holds_pre);
  (* Sequence of hypothetical ops on c.  None should mutate parent
     state. *)
  let parent = Context.real atms in
  let c1 = Hypo.assume ~atms ~parent p_holds_dummy () in
  let _ = Hypo.holds_in ~ec c1 f in
  let _ = Hypo.would_conflict_on_commit ~atms c1 in
  let c2 = Hypo.assume ~atms ~parent:c1 p_holds_dummy () in
  let _ = Hypo.holds_in ~ec c2 f in
  let _ = Hypo.diff c1 c2 in
  let _ = Hypo.would_conflict_on_commit ~atms c2 in
  (* Parent state should be unchanged. *)
  let parent_real_focus_post = atms.real_world.focus in
  Alcotest.(check bool) "Real focus unchanged"
    true (Assumption_set.equal parent_real_focus_pre parent_real_focus_post);
  let label_post = Atms.label_of atms bid_parent in
  Alcotest.(check bool) "parent belief label unchanged"
    true (label_pre = label_post);
  let parent_real_holds_post = Ec.holds_now ec f ~ctx:Atms.real_context_id in
  Alcotest.(check bool) "parent holds_now unchanged"
    true (parent_real_holds_pre = parent_real_holds_post)

(* {1 I-HYP-2; commit retract clean.} *)

let test_hyp2_commit_retract_clean () =
  let atms = Atms.create () in
  (* Construct a parent-context belief whose label depends on a parent
     aid [a_parent].  Then arrange a child context whose Hypothetical
     aid [a_child] triggers a nogood with [a_parent].  After
     commit ~Retract, [a_parent] should be retracted (consequents=[])
     and the belief's label should be empty. *)
  let a_parent_aid =
    Atms.add_assumption atms (mk_ass Atms_types.User_assertion) in
  let bid : Id.belief_id = "B_for_retract" in
  Atms.set_label atms bid [Assumption_set.of_list [a_parent_aid]];
  Alcotest.(check int) "consequents pre-retract = 1"
    1 (List.length (Atms.consequents atms a_parent_aid));
  let parent = Context.real atms in
  let c = Hypo.assume ~atms ~parent p_holds_dummy () in
  (* Find the child aid and register {a_parent_aid, a_child_aid} as a
     nogood so [would_conflict_on_commit] surfaces it. *)
  let child_aids =
    List.filter
      (fun aid -> not (Assumption_set.mem aid atms.real_world.focus))
      (Assumption_set.to_list c.focus)
  in
  Alcotest.(check int) "exactly one child-side aid" 1 (List.length child_aids);
  let a_child_aid = List.hd child_aids in
  let ng : Atms_nogood.t = {
    assumptions = Assumption_set.of_list [a_parent_aid; a_child_aid];
    reason      = External_constraint EC_user_constraint;
    at          = Time.now ();
  } in
  Atms_nogood.record atms.nogoods ng;
  (* Confirm the conflict surfaces. *)
  let cflcts = Hypo.would_conflict_on_commit ~atms c in
  Alcotest.(check int) "exactly one conflict" 1 (List.length cflcts);
  let cflct = List.hd cflcts in
  Alcotest.(check int) "conflict.parent_assumption = a_parent"
    a_parent_aid cflct.parent_assumption;
  Alcotest.(check int) "conflict.competing_assumption = a_child"
    a_child_aid cflct.competing_assumption;
  (* commit ~Retract -> Promoted. *)
  let report = Hypo.commit ~atms c ~on_conflict:`Retract in
  (match report.outcome with
   | Promoted { promoted_assumptions; retracted_parent } ->
       Alcotest.(check int) "promoted = [a_child]"
         1 (List.length promoted_assumptions);
       Alcotest.(check int) "retracted = [a_parent]"
         1 (List.length retracted_parent)
   | Failed { detail = _; _ } -> Alcotest.fail "expected Promoted, got Failed"
   | Deferred _ -> Alcotest.fail "expected Promoted, got Deferred");
  (* I-HYP-2: no belief depends on a now-retracted parent assumption. *)
  Alcotest.(check int) "consequents post-retract = 0"
    0 (List.length (Atms.consequents atms a_parent_aid));
  let lab_post = Atms.label_of atms bid in
  Alcotest.(check int) "belief label drained of [a_parent] inner-set"
    0 (Atms_label.cardinal_inner_sets lab_post)

(* {1 commit ~Fail surfaces conflicts without state change.} *)

let test_commit_fail_no_state_change () =
  let atms = Atms.create () in
  let a_parent_aid =
    Atms.add_assumption atms (mk_ass Atms_types.User_assertion) in
  let bid : Id.belief_id = "B_fail" in
  Atms.set_label atms bid [Assumption_set.of_list [a_parent_aid]];
  let parent = Context.real atms in
  let c = Hypo.assume ~atms ~parent p_holds_dummy () in
  let child_aids =
    List.filter
      (fun aid -> not (Assumption_set.mem aid atms.real_world.focus))
      (Assumption_set.to_list c.focus)
  in
  let a_child_aid = List.hd child_aids in
  Atms_nogood.record atms.nogoods {
    assumptions = Assumption_set.of_list [a_parent_aid; a_child_aid];
    reason      = External_constraint EC_user_constraint;
    at          = Time.now ();
  };
  let label_pre = Atms.label_of atms bid in
  let real_focus_pre = atms.real_world.focus in
  let report = Hypo.commit ~atms c ~on_conflict:`Fail in
  (match report.outcome with
   | Failed { detail = CFD_would_conflict; conflicts } ->
       Alcotest.(check int) "exactly one conflict" 1 (List.length conflicts)
   | _ -> Alcotest.fail "expected Failed CFD_would_conflict");
  Alcotest.(check bool) "label unchanged"
    true (label_pre = Atms.label_of atms bid);
  Alcotest.(check bool) "Real focus unchanged"
    true (Assumption_set.equal real_focus_pre atms.real_world.focus);
  Alcotest.(check int) "a_parent still has consequents"
    1 (List.length (Atms.consequents atms a_parent_aid))

(* {1 commit fails on confidence below STRONG_THRESHOLD.} *)

let test_commit_below_threshold () =
  let atms = Atms.create () in
  let parent = Context.real atms in
  let c = Hypo.assume ~atms ~parent ~confidence:0.5 p_holds_dummy () in
  let report = Hypo.commit ~atms c ~on_conflict:`Retract in
  (match report.outcome with
   | Failed { detail = CFD_below_strong_threshold { observed; _ }; _ } ->
       Alcotest.(check (float 1e-6)) "observed confidence" 0.5 observed
   | _ -> Alcotest.fail "expected Failed CFD_below_strong_threshold")

(* {1 Nested fork: assume on a hypothetical child.} *)

(* Post-review fix verification: assume ~parent:c1 actually nests, i.e.
   c2.focus ⊇ c1.focus + new aid.  Pre-fix, c2 was forking from Real and
   silently dropping c1's added aid. *)
let test_nested_fork_inherits_parent_focus () =
  let atms = Atms.create () in
  let parent = Context.real atms in
  let c1 = Hypo.assume ~atms ~parent p_holds_dummy () in
  let c1_added =
    List.filter
      (fun aid -> not (Assumption_set.mem aid atms.real_world.focus))
      (Assumption_set.to_list c1.focus)
  in
  Alcotest.(check int) "c1 added 1 aid" 1 (List.length c1_added);
  let c2 = Hypo.assume ~atms ~parent:c1 p_holds_dummy () in
  (* c2.focus must contain every aid c1 added, plus c2's own new aid. *)
  List.iter (fun aid ->
    Alcotest.(check bool)
      (Printf.sprintf "c2.focus contains c1's aid %d" aid)
      true (Assumption_set.mem aid c2.focus)
  ) c1_added;
  let c2_added =
    List.filter
      (fun aid -> not (Assumption_set.mem aid c1.focus))
      (Assumption_set.to_list c2.focus)
  in
  Alcotest.(check int) "c2 added exactly 1 aid beyond c1"
    1 (List.length c2_added)

(* {1 I-CTX-1 cycle detection; adversarial via For_testing.} *)

let test_ctx1_cycle_detected () =
  (* Construct a circular parent chain via For_testing.  A naive
     parent-chain walker would loop forever; the visited-set walker
     used by [test_ctx1_parent_chain_acyclic] returns [false] when
     the cycle is detected.  This is the M8 backstop ahead of the
     M11.7 falsifier. *)
  let cid_a : Id.context_id = "C_a" in
  let cid_b : Id.context_id = "C_b" in
  let c_a = Context_testing.mint_circular_parent ~cid:cid_a ~parent:cid_b in
  let c_b = Context_testing.mint_circular_parent ~cid:cid_b ~parent:cid_a in
  let walker (start : Context.t) : bool =
    let visited = Hashtbl.create 4 in
    let rec walk cid (c : Context.t) =
      if Hashtbl.mem visited cid then false   (* cycle *)
      else begin
        Hashtbl.add visited cid ();
        match c.parent with
        | None -> true
        | Some p when p = cid_a -> walk p c_a
        | Some p when p = cid_b -> walk p c_b
        | Some _ -> false
      end
    in
    walk start.cid start
  in
  Alcotest.(check bool) "cycle on c_a detected"
    false (walker c_a);
  Alcotest.(check bool) "cycle on c_b detected"
    false (walker c_b)

(* {1 diff: symmetric set difference.} *)

let test_diff () =
  let atms = Atms.create () in
  let parent = Context.real atms in
  let c1 = Hypo.assume ~atms ~parent p_holds_dummy () in
  let c2 = Hypo.assume ~atms ~parent p_holds_dummy () in
  let d = Hypo.diff c1 c2 in
  Alcotest.(check string) "ctx_a" c1.cid d.ctx_a;
  Alcotest.(check string) "ctx_b" c2.cid d.ctx_b;
  Alcotest.(check bool) "added_in_b non-empty"
    true (List.length d.added_in_b >= 1);
  Alcotest.(check bool) "removed_in_b non-empty"
    true (List.length d.removed_in_b >= 1)

(* {1 Suite.} *)

let () =
  let open Alcotest in
  run "neodymem M8" [
    "i_ctx_1", [
      test_case "I-CTX-1 brand bijection" `Quick
        test_ctx1_brand_bijection;
      test_case "I-CTX-1 kind immutable through Bin_prot" `Quick
        test_ctx1_kind_immutable_through_binprot;
      test_case "I-CTX-1 parent chain acyclic" `Quick
        test_ctx1_parent_chain_acyclic;
      test_case "I-CTX-1 label_filter rebuilt on of_serializable" `Quick
        test_ctx1_label_filter_rebuilt;
    ];
    "i_atms_4", [
      test_case "I-ATMS-4 no Hypothetical aid in any Real label" `Quick
        test_atms4_no_hyp_aid_in_real_label;
    ];
    "i_hyp_1", [
      test_case "I-HYP-1 no leakage across assume/holds_in/diff/conflict ops"
        `Quick test_hyp1_no_leakage;
    ];
    "i_hyp_2", [
      test_case "I-HYP-2 commit ~Retract drains parent consequents" `Quick
        test_hyp2_commit_retract_clean;
    ];
    "commit_modes", [
      test_case "commit ~Fail surfaces conflicts without state change" `Quick
        test_commit_fail_no_state_change;
      test_case "commit fails on confidence < STRONG_THRESHOLD" `Quick
        test_commit_below_threshold;
    ];
    "diff", [
      test_case "Hypo.diff returns symmetric set difference" `Quick
        test_diff;
    ];
    "review_fixes", [
      test_case "nested fork inherits parent focus (HIGH-1 fix)" `Quick
        test_nested_fork_inherits_parent_focus;
      test_case "I-CTX-1 cycle detected by visited-set walker (LOW-3)"
        `Quick test_ctx1_cycle_detected;
    ];
  ]
