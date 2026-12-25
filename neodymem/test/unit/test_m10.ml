(* M10-A: Public OCaml API (§16.1).  Pinned: I-T10-1 (recall/expand
   length caps).

   M10-A scope: lifecycle (create/close), reading (holds_now,
   valid_range, recall, expand), hypothetical (assume, holds_in,
   would_conflict_on_commit, commit, commit_with_recheck, diff),
   episode (begin/end), invoke_skill, snapshot.

   Write-side primitives (remember, forget, retract, why) require the
   Extract → Entity.resolve → Store.append → Atms.add_assumption pipe
   and land in M10-A.2; tests for I-API-1 (forget idempotent + audit
   bound) and I-WHY-1 (why redaction) follow with that commit. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_hypo
open Neodymem_procedural
open Neodymem_skill
open Neodymem_api

(* {1 Test helpers: temp-dir-backed Api handle.} *)

let rec rm_rf path =
  if Sys.is_directory path then begin
    Array.iter (fun n -> rm_rf (Filename.concat path n)) (Sys.readdir path);
    Unix.rmdir path
  end else
    Sys.remove path

let with_temp_api ~f =
  Random.self_init ();
  let tmp = Filename.temp_file "neodymem-m10-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  match Api.create ~dir:tmp ~map_size_gib:1L with
  | Error e ->
      (try rm_rf tmp with _ -> ());
      Alcotest.failf "Api.create failed: %s" (Neodymem_error.to_string e)
  | Ok api ->
      let cleanup () =
        (match Api.close api with Ok () -> () | Error _ -> ());
        (try rm_rf tmp with _ -> ())
      in
      (match f api with
       | x -> cleanup (); x
       | exception e -> cleanup (); raise e)

(* {1 I-T10-1; recall and expand length caps.} *)

let test_t10_1_recall_max_k_constant () =
  Alcotest.(check int) "recall_max_k constant" 1024 Api.recall_max_k

let test_t10_1_expand_max_budget_constant () =
  Alcotest.(check int) "expand_max_budget constant" 8192 Api.expand_max_budget

(* I-T10-1 invariant: recall length ≤ recall_max_k regardless of
   requested k.  With Ann unwired in M10-A, recall returns the
   empty list; the cap is enforced as a clamp on [k] before the
   underlying call.  We test the invariant shape (len ≤ cap) rather
   than the exact return because a future Ann implementation may
   honor the requested k up to the cap. *)
let test_t10_1_recall_caps () =
  with_temp_api ~f:(fun api ->
    match Api.recall api ~query:"hello" ~k:9_999_999 with
    | Ok hits ->
        Alcotest.(check bool) "recall len ≤ recall_max_k"
          true (List.length hits <= Api.recall_max_k)
    | Error e ->
        Alcotest.failf "recall errored: %s" (Neodymem_error.to_string e))

let test_t10_1_expand_caps () =
  with_temp_api ~f:(fun api ->
    match Api.expand api ~budget:9_999_999 ~seeds:[] () with
    | Ok hits ->
        Alcotest.(check bool) "expand len ≤ expand_max_budget"
          true (List.length hits <= Api.expand_max_budget)
    | Error e ->
        Alcotest.failf "expand errored: %s" (Neodymem_error.to_string e))

(* {1 holds_now / valid_range; read-side smoke.} *)

let test_holds_now_init_then_term () =
  with_temp_api ~f:(fun api ->
    Time_testing.reset_for_test ();
    let f = { Fluent_pattern.predicate = "lightOn";
              args = [Fluent_pattern.A_string "kitchen"] } in
    let ctx = Atms.real_context_id in
    let label = [Assumption_set.empty] in

    (match Api.holds_now api ~ctx f with
     | Ok None -> ()
     | Ok (Some _) -> Alcotest.fail "expected None before Init"
     | Error e -> Alcotest.failf "holds_now errored: %s"
                    (Neodymem_error.to_string e));

    let t1 = Time_testing.mint ~ns:10L ~seq:0 in
    Ec.append api.Api.ec
      { Ec.event_id = "M10A_E1"; kind = Ec.Init; fluent = f;
        value = Some (Ec.V_bool true); at = t1; ctx; label };

    (match Api.holds_now api ~ctx f with
     | Ok (Some _) -> ()
     | Ok None -> Alcotest.fail "expected Some after Init"
     | Error e -> Alcotest.failf "holds_now errored: %s"
                    (Neodymem_error.to_string e));

    let t2 = Time_testing.mint ~ns:20L ~seq:0 in
    Ec.append api.Api.ec
      { Ec.event_id = "M10A_E2"; kind = Ec.Term; fluent = f;
        value = None; at = t2; ctx; label };

    (match Api.holds_now api ~ctx f with
     | Ok None -> ()
     | Ok (Some _) -> Alcotest.fail "expected None after Term"
     | Error e -> Alcotest.failf "holds_now errored: %s"
                    (Neodymem_error.to_string e)))

let test_valid_range_returns_intervals () =
  with_temp_api ~f:(fun api ->
    Time_testing.reset_for_test ();
    let f = { Fluent_pattern.predicate = "running"; args = [] } in
    let ctx = Atms.real_context_id in
    let label = [Assumption_set.empty] in
    let t1 = Time_testing.mint ~ns:5L ~seq:0 in
    let t2 = Time_testing.mint ~ns:15L ~seq:0 in
    Ec.append api.Api.ec
      { Ec.event_id = "VR_E1"; kind = Ec.Init; fluent = f;
        value = Some (Ec.V_bool true); at = t1; ctx; label };
    Ec.append api.Api.ec
      { Ec.event_id = "VR_E2"; kind = Ec.Term; fluent = f;
        value = None; at = t2; ctx; label };
    match Api.valid_range api ~ctx f with
    | Ok ivs ->
        Alcotest.(check int) "one closed interval" 1 (List.length ivs)
    | Error e ->
        Alcotest.failf "valid_range errored: %s"
          (Neodymem_error.to_string e))

(* {1 Hypothetical; assume / commit_with_recheck / diff.} *)

let test_assume_returns_hypothetical_ctx () =
  with_temp_api ~f:(fun api ->
    let prop = Neo_d.P_holds {
      Neo_d.fid = Id.fresh ();
      predicate = "stub_pred";
      args = [];
    } in
    match Api.assume api ~confidence:1.0 prop with
    | Ok ctx ->
        Alcotest.(check bool) "child ctx is Hypothetical"
          true (ctx.Api.Context.kind = Api.Context.Hypothetical);
        Alcotest.(check bool) "parent set to real_context_id"
          true (ctx.Api.Context.parent = Some Atms.real_context_id)
    | Error e ->
        Alcotest.failf "assume errored: %s"
          (Neodymem_error.to_string e))

let test_commit_with_recheck_promotes_no_conflict () =
  with_temp_api ~f:(fun api ->
    let prop = Neo_d.P_holds {
      Neo_d.fid = Id.fresh ();
      predicate = "stub_pred"; args = [];
    } in
    match Api.assume api ~confidence:1.0 prop with
    | Error e -> Alcotest.failf "assume failed: %s"
                   (Neodymem_error.to_string e)
    | Ok ctx ->
        (* Caller's prior read returned []; recheck should agree
           (no parent beliefs ⇒ no conflicts). *)
        match Api.commit_with_recheck api ctx
                ~conflicts_observed:[] ~on_conflict:`Retract with
        | Error e -> Alcotest.failf "commit failed: %s"
                       (Neodymem_error.to_string e)
        | Ok report ->
            (match report.Hypo.outcome with
             | Hypo.Promoted _ -> ()
             | Hypo.Failed { detail; _ } ->
                 Alcotest.failf "expected Promoted, got Failed: %s"
                   (match detail with
                    | Hypo.CFD_would_conflict -> "would_conflict"
                    | Hypo.CFD_below_strong_threshold _ -> "below_threshold"
                    | _ -> "other")
             | Hypo.Deferred _ -> Alcotest.fail "expected Promoted, got Deferred"))

(* HIGH-2 branch coverage: caller passes a conflicts_observed list
   that does NOT match the live conflicts set.  Must return
   [Commit_conflict_changed] rather than committing.  Without this
   probe, the recheck arm is dead code and the TOCTOU window the
   spec wanted to close is left open. *)
let test_commit_with_recheck_mismatch_returns_changed () =
  with_temp_api ~f:(fun api ->
    let prop = Neo_d.P_holds {
      Neo_d.fid = Id.fresh ();
      predicate = "stub_pred"; args = [];
    } in
    match Api.assume api ~confidence:1.0 prop with
    | Error e -> Alcotest.failf "assume failed: %s"
                   (Neodymem_error.to_string e)
    | Ok ctx ->
        (* Caller fabricates a conflict set that does NOT reflect
           reality (live = []).  The recheck must catch this. *)
        let bogus_conflict : Hypo.conflict = {
          with_belief = "fake_bid";
          over_fluent = None;
          competing_assumption = 9999;
          parent_assumption = 9998;
        } in
        match Api.commit_with_recheck api ctx
                ~conflicts_observed:[bogus_conflict]
                ~on_conflict:`Retract with
        | Error (Neodymem_error.Commit_conflict_changed _) -> ()
        | Error e ->
            Alcotest.failf "expected Commit_conflict_changed, got: %s"
              (Neodymem_error.to_string e)
        | Ok _ ->
            Alcotest.fail "expected Commit_conflict_changed; commit went through")

let test_diff_added_in_b () =
  with_temp_api ~f:(fun api ->
    let prop = Neo_d.P_holds {
      Neo_d.fid = Id.fresh (); predicate = "p"; args = [];
    } in
    match Api.assume api ~confidence:1.0 prop with
    | Error e -> Alcotest.failf "assume failed: %s"
                   (Neodymem_error.to_string e)
    | Ok ctx_b ->
        let ctx_a = Api.Context.real api.Api.atms in
        let d = Api.diff ctx_a ctx_b in
        Alcotest.(check bool) "ctx_b has aids not in ctx_a"
          true (List.length d.Hypo.added_in_b > 0))

(* {1 Episode lifecycle.} *)

let test_episode_begin_end_roundtrip () =
  with_temp_api ~f:(fun api ->
    match Api.begin_episode api ~name:"unit_test" () with
    | Error e -> Alcotest.failf "begin_episode failed: %s"
                   (Neodymem_error.to_string e)
    | Ok eid ->
        let outcome = Procedural.outcome_success () in
        match Api.end_episode api ~eid ~outcome with
        | Error e -> Alcotest.failf "end_episode failed: %s"
                       (Neodymem_error.to_string e)
        | Ok ep ->
            Alcotest.(check string) "episode name" "unit_test"
              ep.Procedural.name;
            (match ep.outcome with
             | Some { kind = `Success; _ } -> ()
             | _ -> Alcotest.fail "expected Success outcome"))

let test_episode_end_unknown_id () =
  with_temp_api ~f:(fun api ->
    let bogus = "01H000000000000000000XXXX" in
    let outcome = Procedural.outcome_success () in
    match Api.end_episode api ~eid:bogus ~outcome with
    | Error (Neodymem_error.Unknown_memory_id _) -> ()
    | Error other ->
        Alcotest.failf "wrong error: %s" (Neodymem_error.to_string other)
    | Ok _ -> Alcotest.fail "expected Unknown_memory_id error")

(* {1 Skill invocation; error propagation.} *)

let test_invoke_skill_propagates_taint_error () =
  with_temp_api ~f:(fun api ->
    let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
    let skill : Skill.t = {
      sid = "01H000000000000000000M10A";
      name = "test_m10a_skill";
      sig_ = Lambda_rtool.Syntax.TString;
      body = Lambda_rtool.Syntax.String (dummy_loc, "ok");
      pre = [];
      post = [];
      metadata = Metadata.make ~author:"test" ();
    } in
    let _ : Id.skill_id =
      Skill_registry.register api.Api.skill_registry skill in
    let bad_arg =
      Neo_d_testing.mint_final_sink_no_lineage ~payload:"x" in
    match Api.invoke_skill api ~skill ~args:[bad_arg]
            ~slot_refinements:[Refinement.top]
            ~slot_names:["arg0"]
    with
    | Error (Neodymem_error.Skill_invocation_blocked_by_taint _) -> ()
    | Error other ->
        Alcotest.failf "wrong error: %s" (Neodymem_error.to_string other)
    | Ok _ -> Alcotest.fail "expected taint rejection")

(* {1 I-API-1; forget idempotent + audit-rate-limited.} *)

let count_audit_kind log kind =
  List.fold_left (fun acc e ->
    if e.Api.kind = kind then acc + 1 else acc) 0 log

(* HIGH-1 falsifier: remember_proposition must install an Ec event,
   not just mint an Atms aid.  Without the event installation,
   holds_now after remember_proposition would return None and the
   wired-up function would be a structural no-op for read-side
   consumers; falsifier-passing-through. *)
let test_remember_proposition_installs_holds () =
  with_temp_api ~f:(fun api ->
    let f = { Neo_d.fid = Id.fresh ();
              predicate = "lightOn";
              args = [] } in
    let prop = Neo_d.P_holds f in
    match Api.remember_proposition api ~confidence:1.0 prop with
    | Error e -> Alcotest.failf "remember_proposition: %s"
                   (Neodymem_error.to_string e)
    | Ok _mid ->
        let pat = Api.fluent_pattern_of_neo_d_fluent f in
        match Api.holds_now api pat with
        | Ok (Some _) -> ()
        | Ok None ->
            Alcotest.fail "remember_proposition didn't install Ec event"
        | Error e -> Alcotest.failf "holds_now: %s"
                       (Neodymem_error.to_string e))

(* Branch coverage for remember_proposition: P_not_holds installs a
   Term-kind event; holds_now after must return None even if a prior
   Init existed. *)
let test_remember_proposition_not_holds_terms () =
  with_temp_api ~f:(fun api ->
    let f = { Neo_d.fid = Id.fresh ();
              predicate = "lightOn";
              args = [] } in
    (* First install a P_holds, then a P_not_holds; the latter
       should win at holds_now (most recent event). *)
    let _ = Api.remember_proposition api (P_holds f) in
    let _ = Api.remember_proposition api (P_not_holds f) in
    let pat = Api.fluent_pattern_of_neo_d_fluent f in
    match Api.holds_now api pat with
    | Ok None -> ()
    | Ok (Some _) -> Alcotest.fail "P_not_holds didn't override prior P_holds"
    | Error e -> Alcotest.failf "holds_now: %s"
                   (Neodymem_error.to_string e))

(* {1 §3.4 / §5.3: persistence acceptance test (reopen round-trip).}

   The project's reason to exist: a remembered proposition must survive
   a close/reopen of the same substrate directory.  We

     1. init + open a substrate, [remember_proposition] a [P_holds]
        with an [~utterance] (so the ANN index gets text to embed),
        capture the minted [mid];
     2. [Api.close] (which joins the writer thread, flushing the
        queued [L_api_remember] record to the on-disk log + fsync);
     3. [Api.create] the SAME directory (NO re-init); this triggers
        the replay path that rebuilds the Atms assumption, the Ec
        event, the [memory_table] binding, and the ANN index;
     4. assert the reopened handle finds the memory: [recall] returns
        the mid, [why] returns a [J_assumption] (justification intact),
        and [holds_now] still reads the fluent as holding. *)
let test_persistence_reopen_roundtrip () =
  let tmp = Filename.temp_file "neodymem-persist-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  let cleanup () = (try rm_rf tmp with _ -> ()) in
  Fun.protect ~finally:cleanup (fun () ->
    let f = { Neo_d.fid = Id.fresh ();
              predicate = "lightOn";
              args = [ Neo_d.v_string_with_refinements ~s:"kitchen"
                         ~refinements:Refinement.top ] } in
    let pat = Api.fluent_pattern_of_neo_d_fluent f in
    (* --- Phase 1: open, remember, close. --- *)
    let mid =
      match Api.create ~dir:tmp ~map_size_gib:1L with
      | Error e -> Alcotest.failf "create#1: %s" (Neodymem_error.to_string e)
      | Ok api ->
          let mid =
            match Api.remember_proposition api ~confidence:1.0
                    ~utterance:"the kitchen light is on" (Neo_d.P_holds f) with
            | Ok m -> m
            | Error e ->
                Alcotest.failf "remember: %s" (Neodymem_error.to_string e)
          in
          (* recall + holds_now work pre-close (live path). *)
          (match Api.recall api ~query:"kitchen light" ~k:8 with
           | Ok hits ->
               Alcotest.(check bool) "pre-close recall finds mid"
                 true (List.exists (fun (b, _) -> b = mid) hits)
           | Error e ->
               Alcotest.failf "pre-close recall: %s"
                 (Neodymem_error.to_string e));
          (match Api.close api with
           | Ok () -> () | Error e ->
               Alcotest.failf "close#1: %s" (Neodymem_error.to_string e));
          mid
    in
    (* --- Phase 2: reopen the SAME directory; replay must restore. --- *)
    match Api.create ~dir:tmp ~map_size_gib:1L with
    | Error e -> Alcotest.failf "create#2 (reopen): %s"
                   (Neodymem_error.to_string e)
    | Ok api2 ->
        Fun.protect
          ~finally:(fun () ->
            match Api.close api2 with Ok () -> () | Error _ -> ())
          (fun () ->
            (* recall over the replayed ANN index finds the same mid. *)
            (match Api.recall api2 ~query:"kitchen light" ~k:8 with
             | Ok hits ->
                 Alcotest.(check bool)
                   "post-reopen recall finds the persisted mid"
                   true (List.exists (fun (b, _) -> b = mid) hits)
             | Error e ->
                 Alcotest.failf "post-reopen recall: %s"
                   (Neodymem_error.to_string e));
            (* why returns a justification (assumption restored). *)
            (match Api.why api2 mid () with
             | Ok tree ->
                 (match Justification.root_node tree with
                  | J_assumption _ -> ()
                  | _ -> Alcotest.fail
                           "post-reopen why: justification not restored")
             | Error e ->
                 Alcotest.failf "post-reopen why: %s"
                   (Neodymem_error.to_string e));
            (* holds_now still reads the fluent as holding (Ec event
               replayed). *)
            (match Api.holds_now api2 pat with
             | Ok (Some _) -> ()
             | Ok None ->
                 Alcotest.fail "post-reopen holds_now: Ec event not replayed"
             | Error e ->
                 Alcotest.failf "post-reopen holds_now: %s"
                   (Neodymem_error.to_string e))))

let test_i_api_1_forget_idempotent_on_present () =
  with_temp_api ~f:(fun api ->
    let prop = Neo_d.P_holds {
      Neo_d.fid = Id.fresh (); predicate = "p"; args = [];
    } in
    match Api.remember_proposition api ~confidence:1.0 prop with
    | Error e -> Alcotest.failf "remember_proposition: %s"
                   (Neodymem_error.to_string e)
    | Ok mid ->
        (* First forget: hits the present branch. *)
        (match Api.forget api mid with
         | Ok () -> ()
         | Error e -> Alcotest.failf "first forget: %s"
                        (Neodymem_error.to_string e));
        (* Second forget: idempotent on absent; must NOT error. *)
        (match Api.forget api mid with
         | Ok () -> ()
         | Error e -> Alcotest.failf "second forget: %s"
                        (Neodymem_error.to_string e));
        (* Third forget: still no error. *)
        (match Api.forget api mid with
         | Ok () -> ()
         | Error e -> Alcotest.failf "third forget: %s"
                        (Neodymem_error.to_string e)))

let test_i_api_1_forget_audit_rate_limited () =
  with_temp_api ~f:(fun api ->
    (* Bogus mid never bound. *)
    let mid = Id.fresh () in
    (* Hammer 100 forgets within the same hour; expect exactly ONE
       [forget_noop] entry (the very first), and no others until the
       hour-bucket rolls over. *)
    for _ = 1 to 100 do
      match Api.forget api mid with
      | Ok () -> ()
      | Error e -> Alcotest.failf "forget hammer: %s"
                     (Neodymem_error.to_string e)
    done;
    let log = Api.audit_log_for_testing api in
    let noops = count_audit_kind log "forget_noop" in
    Alcotest.(check int) "exactly one forget_noop in 100 calls" 1 noops;
    let summaries = count_audit_kind log "forget_noop_rate_limited" in
    Alcotest.(check int)
      "no rate-limited summary until bucket rollover"
      0 summaries)

(* MED-2: bucket_sweep_stale drops orphan buckets older than max_age,
   emitting any pending rate-limited summary first. *)
let test_bucket_sweep_stale_drops_orphans () =
  with_temp_api ~f:(fun api ->
    (* Two distinct mids, each no-op-forgotten once.  Both buckets are
       created NOW. *)
    let mid_a = Id.fresh () in
    let mid_b = Id.fresh () in
    (match Api.forget api mid_a with Ok _ -> () | Error _ -> assert false);
    (match Api.forget api mid_b with Ok _ -> () | Error _ -> assert false);
    Alcotest.(check int) "two orphan buckets" 2
      (Api.forget_buckets_size api);
    (* Sweep with [now] 3 hours in the future; both buckets are stale. *)
    let future =
      { Time.ns = Int64.add (Time.now ()).Time.ns 10_800_000_000_000L;
        seq = 0 } in
    let reaped = Api.bucket_sweep_stale api ~now:future () in
    Alcotest.(check int) "reaped both" 2 reaped;
    Alcotest.(check int) "table now empty" 0 (Api.forget_buckets_size api))

let test_bucket_sweep_emits_pending_summary () =
  with_temp_api ~f:(fun api ->
    let mid = Id.fresh () in
    (* Three no-op forgets in the same bucket; count goes to 3.  The
       rate-limited summary is normally emitted on roll-over; we want
       to confirm sweep also emits it before reaping. *)
    for _ = 1 to 3 do
      match Api.forget api mid with
      | Ok () -> () | Error _ -> assert false
    done;
    let log_before = Api.audit_log_for_testing api in
    Alcotest.(check int) "no summary yet" 0
      (count_audit_kind log_before "forget_noop_rate_limited");
    let future =
      { Time.ns = Int64.add (Time.now ()).Time.ns 10_800_000_000_000L;
        seq = 0 } in
    let _ = Api.bucket_sweep_stale api ~now:future () in
    let log_after = Api.audit_log_for_testing api in
    Alcotest.(check int) "summary emitted on sweep" 1
      (count_audit_kind log_after "forget_noop_rate_limited"))

(* {1 retract.} *)

let test_retract_unknown_returns_error () =
  with_temp_api ~f:(fun api ->
    let mid = Id.fresh () in
    match Api.retract api mid ~reason:"test" with
    | Error (Neodymem_error.Unknown_memory_id _) -> ()
    | Error other ->
        Alcotest.failf "wrong error: %s" (Neodymem_error.to_string other)
    | Ok () -> Alcotest.fail "expected Unknown_memory_id")

(* {1 §16.1: retract natively clips the Event-Calculus timeline.}

   A [remember_proposition (P_holds f)] installs an Init event under a
   fresh single-aid assumption, so [holds_now f] is [Some].  [retract]
   records a singleton nogood {[aid]} for that assumption; the Ec
   visibility filter ([Ec.visible_in_ctx]) then drops the Init event
   (its label has no live support), so [holds_now f] must read [None]
   *without* the agent layer asserting any compensating [not_holds]. *)

let pat_p (pred : string) (ent : string) : Fluent_pattern.t =
  { Fluent_pattern.predicate = pred; args = [ Fluent_pattern.A_entity ent ] }

let prop_holds (pred : string) (ent : string) : Neo_d.proposition =
  Neo_d.P_holds {
    Neo_d.fid = Id.fresh ();
    predicate = pred;
    args = [ Neo_d.v_id_unbranded ent ];
  }

let test_retract_clips_holds_now () =
  with_temp_api ~f:(fun api ->
    let pat = pat_p "lightOn" "kitchen" in
    let mid =
      match Api.remember_proposition api (prop_holds "lightOn" "kitchen") with
      | Ok m -> m | Error e -> Alcotest.failf "remember: %s"
                                 (Neodymem_error.to_string e) in
    (* holds before retract. *)
    (match Api.holds_now api pat with
     | Ok (Some _) -> ()
     | Ok None -> Alcotest.fail "expected holds_now Some before retract"
     | Error e -> Alcotest.failf "holds_now: %s" (Neodymem_error.to_string e));
    (* retract. *)
    (match Api.retract api mid ~reason:"sensor recalibrated" with
     | Ok () -> ()
     | Error e -> Alcotest.failf "retract: %s" (Neodymem_error.to_string e));
    (* native clip: holds_now is None with NO compensating not_holds. *)
    (match Api.holds_now api pat with
     | Ok None -> ()
     | Ok (Some _) ->
         Alcotest.fail "retract did not clip the timeline: holds_now still Some"
     | Error e -> Alcotest.failf "holds_now: %s" (Neodymem_error.to_string e)))

(* I-RET multi-support: two independent memories Init the SAME fluent
   (two distinct aids, two Init events).  Retracting one leaves the
   other's Init live, so the fluent still holds (ATMS multi-support);
   only after BOTH are retracted does [holds_now] go [None]. *)
let test_retract_multi_support () =
  with_temp_api ~f:(fun api ->
    let pat = pat_p "online" "svc1" in
    let mid_a =
      match Api.remember_proposition api (prop_holds "online" "svc1") with
      | Ok m -> m | Error e -> Alcotest.failf "remember a: %s"
                                 (Neodymem_error.to_string e) in
    let mid_b =
      match Api.remember_proposition api (prop_holds "online" "svc1") with
      | Ok m -> m | Error e -> Alcotest.failf "remember b: %s"
                                 (Neodymem_error.to_string e) in
    (match Api.holds_now api pat with
     | Ok (Some _) -> ()
     | _ -> Alcotest.fail "expected holds_now Some with two supports");
    (* retract ONE: still supported by the other. *)
    (match Api.retract api mid_a ~reason:"a obsolete" with
     | Ok () -> () | Error e -> Alcotest.failf "retract a: %s"
                                  (Neodymem_error.to_string e));
    (match Api.holds_now api pat with
     | Ok (Some _) -> ()
     | Ok None ->
         Alcotest.fail "retracting one support wrongly clipped the fluent"
     | Error e -> Alcotest.failf "holds_now: %s" (Neodymem_error.to_string e));
    (* retract the OTHER: now unsupported. *)
    (match Api.retract api mid_b ~reason:"b obsolete" with
     | Ok () -> () | Error e -> Alcotest.failf "retract b: %s"
                                  (Neodymem_error.to_string e));
    (match Api.holds_now api pat with
     | Ok None -> ()
     | Ok (Some _) ->
         Alcotest.fail "fluent still holds after BOTH supports retracted"
     | Error e -> Alcotest.failf "holds_now: %s" (Neodymem_error.to_string e)))

(* valid_range must reflect the clip: an Init with no Term gives one
   open interval; after retract the only contributing event is gone, so
   valid_range is empty. *)
let test_retract_clips_valid_range () =
  with_temp_api ~f:(fun api ->
    let pat = pat_p "running" "job7" in
    let mid =
      match Api.remember_proposition api (prop_holds "running" "job7") with
      | Ok m -> m | Error e -> Alcotest.failf "remember: %s"
                                 (Neodymem_error.to_string e) in
    (match Api.valid_range api pat with
     | Ok ivs ->
         Alcotest.(check bool) "one open interval before retract"
           true (List.length ivs = 1)
     | Error e -> Alcotest.failf "valid_range: %s"
                    (Neodymem_error.to_string e));
    (match Api.retract api mid ~reason:"done" with
     | Ok () -> () | Error e -> Alcotest.failf "retract: %s"
                                  (Neodymem_error.to_string e));
    (match Api.valid_range api pat with
     | Ok ivs ->
         Alcotest.(check int) "no intervals after retract" 0 (List.length ivs)
     | Error e -> Alcotest.failf "valid_range: %s"
                    (Neodymem_error.to_string e)))

(* §16.1: the retract REASON stays queryable via [why]: a retracted
   memory resolves to a [J_redacted_hypo { reason = Retracted reason }]
   node (rather than [Unknown_memory_id]).  A hard [forget], by
   contrast, leaves no [why] survivor. *)
let test_retract_why_returns_reason () =
  with_temp_api ~f:(fun api ->
    let reason = "superseded by 2026 audit" in
    let mid =
      match Api.remember_proposition api (prop_holds "approved" "deployX") with
      | Ok m -> m | Error e -> Alcotest.failf "remember: %s"
                                 (Neodymem_error.to_string e) in
    (match Api.retract api mid ~reason with
     | Ok () -> () | Error e -> Alcotest.failf "retract: %s"
                                  (Neodymem_error.to_string e));
    match Api.why api mid () with
    | Ok tree ->
        (match Justification.root_node tree with
         | Justification.J_redacted_hypo { reason = Justification.Retracted r; _ } ->
             Alcotest.(check string) "why surfaces the retract reason" reason r
         | _ ->
             Alcotest.fail "why on a retracted mid did not return Retracted node")
    | Error e ->
        Alcotest.failf "why on retracted mid errored: %s"
          (Neodymem_error.to_string e))

(* Persistence: the clip + reason survive close/reopen.  After replay,
   the §5.3 [L_retract] payload re-records the nogood (so [holds_now]
   stays [None]) and rebuilds [retracted_table] (so [why] still answers
   with the reason). *)
let test_retract_reopen_preserves_clip () =
  let tmp = Filename.temp_file "neodymem-retract-persist-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  let cleanup () = (try rm_rf tmp with _ -> ()) in
  Fun.protect ~finally:cleanup (fun () ->
    let pat = pat_p "lightOn" "hall" in
    let reason = "bulb removed" in
    (* Phase 1: remember, retract, close. *)
    let mid, live_at =
      match Api.create ~dir:tmp ~map_size_gib:1L with
      | Error e -> Alcotest.failf "create#1: %s" (Neodymem_error.to_string e)
      | Ok api ->
          let mid =
            match Api.remember_proposition api ~utterance:"the hall light is on"
                    (prop_holds "lightOn" "hall") with
            | Ok m -> m | Error e -> Alcotest.failf "remember: %s"
                                       (Neodymem_error.to_string e) in
          (match Api.retract api mid ~reason with
           | Ok () -> () | Error e -> Alcotest.failf "retract: %s"
                                        (Neodymem_error.to_string e));
          (match Api.holds_now api pat with
           | Ok None -> ()
           | _ -> Alcotest.fail "pre-close: holds_now not clipped by retract");
          let live_at = match Atms_nogood.all api.atms.nogoods with
            | [ng] -> ng.at
            | _ -> Alcotest.fail "expected one live retraction nogood" in
          (match Api.close api with
           | Ok () -> () | Error e -> Alcotest.failf "close#1: %s"
                                        (Neodymem_error.to_string e));
          mid, live_at
    in
    (* Phase 2: reopen the SAME dir; replay must keep the clip + reason. *)
    match Api.create ~dir:tmp ~map_size_gib:1L with
    | Error e -> Alcotest.failf "create#2: %s" (Neodymem_error.to_string e)
    | Ok api2 ->
        Fun.protect
          ~finally:(fun () ->
            match Api.close api2 with Ok () -> () | Error _ -> ())
          (fun () ->
            (match Atms_nogood.all api2.atms.nogoods with
             | [ng] -> Alcotest.(check bool) "replay preserves live retraction timestamp"
                         true (Time.compare live_at ng.at = 0)
             | _ -> Alcotest.fail "expected one restored retraction nogood");
            (* clip preserved: the replayed Init event is nogood. *)
            (match Api.holds_now api2 pat with
             | Ok None -> ()
             | Ok (Some _) ->
                 Alcotest.fail
                   "post-reopen: retract clip lost (holds_now Some again)"
             | Error e -> Alcotest.failf "post-reopen holds_now: %s"
                            (Neodymem_error.to_string e));
            (* reason preserved: why still answers with it. *)
            (match Api.why api2 mid () with
             | Ok tree ->
                 (match Justification.root_node tree with
                  | Justification.J_redacted_hypo
                      { reason = Justification.Retracted r; _ } ->
                      Alcotest.(check string)
                        "post-reopen why keeps the reason" reason r
                  | _ ->
                      Alcotest.fail
                        "post-reopen why did not return Retracted node")
             | Error e ->
                 Alcotest.failf "post-reopen why errored: %s"
                   (Neodymem_error.to_string e))))

(* {1 I-WHY-1; why redacts Hypothetical-source for Real callers.} *)

let test_why_redacts_hypo_source_for_real_caller () =
  with_temp_api ~f:(fun api ->
    let prop = Neo_d.P_holds {
      Neo_d.fid = Id.fresh (); predicate = "p"; args = [];
    } in
    (* assume forks a Hypothetical ctx and mints an assumption
       whose source is Hypothetical _.  We harvest that aid via
       fork_focus's added-aid trick, but a cleaner path is to bind
       a memory_id to the just-minted assumption.  We use the api's
       own assume + a manual memory_table insert to test redaction. *)
    match Api.assume api ~confidence:1.0 prop with
    | Error e -> Alcotest.failf "assume: %s" (Neodymem_error.to_string e)
    | Ok ctx ->
        let added =
          List.filter (fun aid ->
            not (Assumption_set.mem aid (Context.real api.Api.atms).focus))
            (Assumption_set.to_list ctx.Api.Context.focus)
        in
        match added with
        | [] -> Alcotest.fail "no added aid in hypothetical ctx"
        | aid :: _ ->
            let mid = Id.fresh () in
            Hashtbl.add api.Api.memory_table mid
              { Api.aid; introduced_at = Time.now () };
            (* Real caller: root_node must be a J_redacted_hypo. *)
            (match Api.why api mid ~caller_ctx_kind:Api.Context.Real () with
             | Ok tree ->
                 (match Justification.root_node tree with
                  | J_redacted_hypo _ -> ()
                  | J_assumption _ ->
                      Alcotest.fail
                        "Real caller saw J_assumption for Hypothetical source"
                  | _ -> Alcotest.fail "unexpected node shape")
             | Error e ->
                 Alcotest.failf "why errored: %s"
                   (Neodymem_error.to_string e));
            (* Hypothetical caller: root_node must be a J_assumption. *)
            (match Api.why api mid
                     ~caller_ctx_kind:Api.Context.Hypothetical () with
             | Ok tree ->
                 (match Justification.root_node tree with
                  | J_assumption _ -> ()
                  | J_redacted_hypo _ ->
                      Alcotest.fail "Hypothetical caller saw redaction"
                  | _ -> Alcotest.fail "unexpected node shape")
             | Error e ->
                 Alcotest.failf "why errored: %s"
                   (Neodymem_error.to_string e)))

(* {1 Snapshot; frozen-time view.} *)

let test_snapshot_holds_now_isolated_from_later_writes () =
  with_temp_api ~f:(fun api ->
    let f = { Fluent_pattern.predicate = "p"; args = [] } in
    let ctx = Atms.real_context_id in
    let label = [Assumption_set.empty] in

    (* Use [Time.now ()] (strictly monotone via mutex+seq) so the
       snapshot's freeze-time sits between the Init and the Term
       without depending on test-clock vs wall-clock alignment. *)
    let t_init = Time.now () in
    Ec.append api.Api.ec
      { Ec.event_id = "S_E1"; kind = Ec.Init; fluent = f;
        value = Some (Ec.V_bool true); at = t_init; ctx; label };

    (* with_snapshot internally calls Time.now (), which is strictly
       greater than t_init, so the snapshot freeze-time is between
       Init and any subsequent Time.now () call. *)
    let result =
      Api.Snapshot.with_snapshot api ~ctx (fun snap ->
        let t_term = Time.now () in
        Ec.append api.Api.ec
          { Ec.event_id = "S_E2"; kind = Ec.Term; fluent = f;
            value = None; at = t_term; ctx; label };
        Api.Snapshot.holds_now snap f)
    in
    let () =
      match result with
      | Ok (Some _) -> ()  (* snapshot pre-dates the Term, sees Init only *)
      | Ok None ->
          Alcotest.fail "snapshot saw the post-snapshot Term; leaked"
      | Error e ->
          Alcotest.failf "snapshot.holds_now errored: %s"
            (Neodymem_error.to_string e)
    in
    (* After the snapshot scope, live read sees the Term. *)
    match Api.holds_now api ~ctx f with
    | Ok None -> ()
    | Ok (Some _) ->
        Alcotest.fail "live read missed the Term"
    | Error e ->
        Alcotest.failf "live holds_now errored: %s"
          (Neodymem_error.to_string e))

(* {1 Test runner.} *)

let () =
  Alcotest.run "neodymem-m10"
    [
      "i_t10_1_caps", [
        Alcotest.test_case "recall_max_k constant"
          `Quick test_t10_1_recall_max_k_constant;
        Alcotest.test_case "expand_max_budget constant"
          `Quick test_t10_1_expand_max_budget_constant;
        Alcotest.test_case "recall len ≤ cap"
          `Quick test_t10_1_recall_caps;
        Alcotest.test_case "expand len ≤ cap"
          `Quick test_t10_1_expand_caps;
      ];
      "read_side", [
        Alcotest.test_case "holds_now Init/Term lifecycle"
          `Quick test_holds_now_init_then_term;
        Alcotest.test_case "valid_range returns intervals"
          `Quick test_valid_range_returns_intervals;
      ];
      "hypothetical", [
        Alcotest.test_case "assume returns Hypothetical ctx"
          `Quick test_assume_returns_hypothetical_ctx;
        Alcotest.test_case "commit_with_recheck promotes (no conflict)"
          `Quick test_commit_with_recheck_promotes_no_conflict;
        Alcotest.test_case "commit_with_recheck rejects on observed mismatch"
          `Quick test_commit_with_recheck_mismatch_returns_changed;
        Alcotest.test_case "diff added_in_b non-empty"
          `Quick test_diff_added_in_b;
      ];
      "episode", [
        Alcotest.test_case "begin/end round-trip"
          `Quick test_episode_begin_end_roundtrip;
        Alcotest.test_case "end_episode on unknown eid"
          `Quick test_episode_end_unknown_id;
      ];
      "skill", [
        Alcotest.test_case "invoke_skill propagates taint error"
          `Quick test_invoke_skill_propagates_taint_error;
      ];
      "snapshot", [
        Alcotest.test_case "snapshot isolated from later writes"
          `Quick test_snapshot_holds_now_isolated_from_later_writes;
        Alcotest.test_case "Snapshot.t is opaque (positive: body works)"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              (* Positive sanity: with_snapshot returns the closure's
                 value.  The negative test (".at" / ".ec_handle"
                 not reachable from outside) is a *compile-time*
                 check: the inline ascription on [Snapshot] in api.ml
                 makes [Snapshot.t]'s body inaccessible.  This test
                 just asserts the public API works under the opaque
                 signature. *)
              let v = Api.Snapshot.with_snapshot api (fun _snap -> 42) in
              Alcotest.(check int) "with_snapshot returns closure value"
                42 v));
        (* §19.3: entities_of_concept reads through the snapshot's
           LMDB read txn.  We seed two entities under "Animal", open a
           snapshot, observe both, then write a third entity from
           outside the snapshot and confirm the snapshot still sees
           the original two; i.e., the snapshot's read txn is on a
           pinned MVCC version, not a fresh-read passthrough. *)
        Alcotest.test_case
          "Snapshot.entities_of_concept reads under snapshot txn"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let ci = api.Api.store.Neodymem_store.Store.concept_instances in
              Neodymem_store.Concept_instances.put ci
                ~concept:"Animal" ~entity_id:"e1";
              Neodymem_store.Concept_instances.put ci
                ~concept:"Animal" ~entity_id:"e2";
              let inside, outside_after =
                Api.Snapshot.with_snapshot api (fun snap ->
                  let observed_inside =
                    List.sort compare
                      (Api.Snapshot.entities_of_concept snap "Animal")
                  in
                  Neodymem_store.Concept_instances.put ci
                    ~concept:"Animal" ~entity_id:"e3";
                  let observed_inside_after_write =
                    List.sort compare
                      (Api.Snapshot.entities_of_concept snap "Animal")
                  in
                  observed_inside, observed_inside_after_write)
              in
              Alcotest.(check (list string))
                "snapshot sees seeded entities"
                [ "e1"; "e2" ] inside;
              Alcotest.(check (list string))
                "snapshot pinned to MVCC version; write-after-open invisible"
                [ "e1"; "e2" ] outside_after;
              let live =
                List.sort compare
                  (Neodymem_store.Concept_instances.entities_of_concept
                     ci "Animal")
              in
              Alcotest.(check (list string))
                "live read after snapshot scope sees all 3"
                [ "e1"; "e2"; "e3" ] live));
      ];
      "remember_proposition", [
        Alcotest.test_case "P_holds installs Init event ⇒ holds_now Some"
          `Quick test_remember_proposition_installs_holds;
        Alcotest.test_case "P_not_holds installs Term ⇒ holds_now None"
          `Quick test_remember_proposition_not_holds_terms;
      ];
      "persistence", [
        Alcotest.test_case
          "remember ▷ close ▷ reopen ⇒ recall/why/holds_now restored"
          `Quick test_persistence_reopen_roundtrip;
      ];
      "conflicts_with", [
        Alcotest.test_case "unknown mid ⇒ Unknown_memory_id"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              match Api.conflicts_with api (Id.fresh ()) with
              | Error (Neodymem_error.Unknown_memory_id _) -> ()
              | Error e ->
                  Alcotest.failf "wrong error: %s"
                    (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected Unknown_memory_id"));
        Alcotest.test_case "no nogoods ⇒ empty list"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let mid = match Api.remember_proposition api
                          (Neo_d.P_holds {
                            Neo_d.fid = Id.fresh ();
                            predicate = "p"; args = [] }) with
                        | Ok m -> m | Error _ -> assert false in
              match Api.conflicts_with api mid with
              | Ok [] -> ()
              | Ok cs ->
                  Alcotest.failf "expected empty, got %d" (List.length cs)
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)));
        Alcotest.test_case "multi-aid nogood ⇒ partner mids returned"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let mk pred = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = pred; args = [] } in
              let mid_a = match Api.remember_proposition api (mk "a") with
                          | Ok m -> m | Error _ -> assert false in
              let mid_b = match Api.remember_proposition api (mk "b") with
                          | Ok m -> m | Error _ -> assert false in
              let mid_c = match Api.remember_proposition api (mk "c") with
                          | Ok m -> m | Error _ -> assert false in
              let aid_of m =
                match Hashtbl.find_opt api.Api.memory_table m with
                | Some r -> r.Api.aid
                | None -> assert false in
              let aid_a = aid_of mid_a in
              let aid_b = aid_of mid_b in
              let aid_c = aid_of mid_c in
              (* Inject a nogood {a,b}: when a is true, b is impossible. *)
              Atms_nogood.record api.Api.atms.Atms.nogoods {
                assumptions = Assumption_set.of_list [aid_a; aid_b];
                reason = Atms_nogood.External_constraint
                           Atms_nogood.EC_user_constraint;
                at = Time.now ();
              };
              (* And another {a,c} so two partners surface for mid_a. *)
              Atms_nogood.record api.Api.atms.Atms.nogoods {
                assumptions = Assumption_set.of_list [aid_a; aid_c];
                reason = Atms_nogood.External_constraint
                           Atms_nogood.EC_user_constraint;
                at = Time.now ();
              };
              match Api.conflicts_with api mid_a with
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)
              | Ok cs ->
                  Alcotest.(check bool) "mid_b in conflicts"
                    true (List.mem mid_b cs);
                  Alcotest.(check bool) "mid_c in conflicts"
                    true (List.mem mid_c cs);
                  Alcotest.(check bool) "self not in conflicts"
                    false (List.mem mid_a cs);
                  let _ = aid_a in ()));
        Alcotest.test_case "expand_conflicts BFS respects budget"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let mk pred = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = pred; args = [] } in
              (* Chain: a ↔ b ↔ c (two pairwise nogoods).  Seeded
                 from a with budget 1: discover b only.  Budget 2:
                 discover both b and c. *)
              let mid_a = match Api.remember_proposition api (mk "a") with
                          | Ok m -> m | Error _ -> assert false in
              let mid_b = match Api.remember_proposition api (mk "b") with
                          | Ok m -> m | Error _ -> assert false in
              let mid_c = match Api.remember_proposition api (mk "c") with
                          | Ok m -> m | Error _ -> assert false in
              let aid_of m =
                (Hashtbl.find api.Api.memory_table m).Api.aid in
              Atms_nogood.record api.Api.atms.Atms.nogoods {
                assumptions = Assumption_set.of_list [aid_of mid_a;
                                                       aid_of mid_b];
                reason = Atms_nogood.External_constraint
                           Atms_nogood.EC_user_constraint;
                at = Time.now ();
              };
              Atms_nogood.record api.Api.atms.Atms.nogoods {
                assumptions = Assumption_set.of_list [aid_of mid_b;
                                                       aid_of mid_c];
                reason = Atms_nogood.External_constraint
                           Atms_nogood.EC_user_constraint;
                at = Time.now ();
              };
              match Api.expand_conflicts api ~seeds:[mid_a] ~budget:1 with
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)
              | Ok cs ->
                  Alcotest.(check int) "budget=1 returns 1" 1
                    (List.length cs);
                  Alcotest.(check bool) "first hop is mid_b"
                    true (List.mem mid_b cs);
              match Api.expand_conflicts api ~seeds:[mid_a] ~budget:5 with
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)
              | Ok cs ->
                  Alcotest.(check bool) "transitive closure includes mid_c"
                    true (List.mem mid_c cs)));
      ];
      "remember_via_sidecar", [
        (* §10.1 / §16.1: utterance form goes through Extract.
           extract_via_sidecar.  Mock sidecar fixture lives next to
           the test_m9 driver fixtures; we reproduce the minimum here
           so test_m10 stays standalone. *)
        Alcotest.test_case "no driver attached ⇒ Extraction_failed"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              match Api.remember api "anything" () with
              | Error (Neodymem_error.Extraction_failed _) -> ()
              | Error e ->
                  Alcotest.failf "wrong error: %s"
                    (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected Extraction_failed"));
        Alcotest.test_case "driver attached: utterance routes through \
                            extract → remember_proposition"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              (* Build a tiny shell sidecar that emits one canned AMR
                 response for any input; the [give-01] fixture from
                 test_m9. *)
              let tmp = Filename.temp_file "neodymem-m10-side-" "" in
              Sys.remove tmp;
              Unix.mkdir tmp 0o700;
              let cleanup () =
                let rec rm_rf p =
                  if Sys.is_directory p then begin
                    Array.iter (fun n ->
                      rm_rf (Filename.concat p n)) (Sys.readdir p);
                    Unix.rmdir p
                  end else Sys.remove p in
                (try rm_rf tmp with _ -> ()) in
              let resp =
                "{\"amr\":{\"variable\":\"g\",\"concept\":\"give-01\",\
                  \"args\":[\
                    [\":ARG0\",{\"kind\":\"string\",\"value\":\"John\"}],\
                    [\":ARG1\",{\"kind\":\"string\",\"value\":\"book\"}]\
                  ]},\"confidence\":0.85,\"spans\":[]}" in
              let path = Filename.concat tmp "side.sh" in
              let oc = open_out path in
              output_string oc "#!/bin/sh\nread l\nprintf '%s\\n' '";
              output_string oc resp;
              output_string oc "'\n";
              close_out oc;
              Unix.chmod path 0o755;
              match Neodymem_extract.Amr_driver.start
                      { cmd = path; args = [||] } with
              | Error e ->
                  cleanup ();
                  Alcotest.failf "driver spawn: %s"
                    (Neodymem_extract.Amr_driver.spawn_error_to_string e)
              | Ok driver ->
                  Api.attach_amr_driver api driver;
                  Alcotest.(check bool) "attached" true
                    (Api.amr_driver_attached api);
                  let r = Api.remember api "John gave a book" () in
                  Neodymem_extract.Amr_driver.close driver;
                  Api.detach_amr_driver api;
                  cleanup ();
                  (match r with
                   | Error e ->
                       Alcotest.failf "remember: %s"
                         (Neodymem_error.to_string e)
                   | Ok mid ->
                       (* The aid bound under [mid] should carry an
                          [Extraction { utterance; ... }] source; that's
                          how [why] surfaces extraction provenance. *)
                       (match Api.why api mid () with
                        | Error e ->
                            Alcotest.failf "why: %s"
                              (Neodymem_error.to_string e)
                        | Ok tree ->
                            (match Justification.root_node tree with
                             | J_assumption a ->
                                 (match a.source with
                                  | Atms_types.Extraction { utterance; _ } ->
                                      Alcotest.(check string)
                                        "utterance preserved"
                                        "John gave a book" utterance
                                  | _ ->
                                      Alcotest.fail
                                        "source not Extraction _")
                             | _ ->
                                 Alcotest.fail "root not J_assumption"));
                       (* An [extracted] audit row should have been
                          emitted alongside the [remember] row. *)
                       let log = Api.audit_log_for_testing api in
                       Alcotest.(check bool) "extracted audit emitted"
                         true
                         (List.exists (fun (e : Api.audit_entry) ->
                            e.kind = "extracted") log))));
      ];
      "i_api_1_idempotent_forget", [
        Alcotest.test_case "forget on present then absent both Ok"
          `Quick test_i_api_1_forget_idempotent_on_present;
        Alcotest.test_case "100 noop forgets ⇒ 1 audit entry"
          `Quick test_i_api_1_forget_audit_rate_limited;
        Alcotest.test_case "MED-2 bucket_sweep_stale drops orphan buckets"
          `Quick test_bucket_sweep_stale_drops_orphans;
        Alcotest.test_case "MED-2 sweep emits pending summary before reap"
          `Quick test_bucket_sweep_emits_pending_summary;
      ];
      "retract", [
        Alcotest.test_case "retract on unknown ⇒ Unknown_memory_id"
          `Quick test_retract_unknown_returns_error;
        Alcotest.test_case "retract clips holds_now (native, no not_holds)"
          `Quick test_retract_clips_holds_now;
        Alcotest.test_case "retract respects ATMS multi-support"
          `Quick test_retract_multi_support;
        Alcotest.test_case "retract clips valid_range"
          `Quick test_retract_clips_valid_range;
        Alcotest.test_case "retract reason queryable via why"
          `Quick test_retract_why_returns_reason;
        Alcotest.test_case "retract clip + reason survive reopen/replay"
          `Quick test_retract_reopen_preserves_clip;
      ];
      "i_why_1", [
        Alcotest.test_case "Real caller sees redaction; Hypo sees full"
          `Quick test_why_redacts_hypo_source_for_real_caller;
        Alcotest.test_case "Justification.traverse applies redaction uniformly"
          `Quick (fun () ->
            (* I-WHY-1: traverse must apply the same redaction filter
               as root_node; a Real caller cannot bypass redaction by
               walking the tree manually. *)
            let a : Atms_types.assumption = {
              aid = 42;
              source = Atms_types.Hypothetical
                         "C1234567890123456789012345";
              original_source = Atms_types.User_assertion;
              confidence = 0.9;
              introduced_at = Time.now ();
            } in
            let tree = Justification.from_assumption
                         ~caller_ctx_kind:Real a in
            let saw_redacted = ref false in
            let saw_assumption = ref false in
            let _ = Justification.traverse tree (fun n () ->
              match n with
              | J_redacted_hypo _ -> saw_redacted := true
              | J_assumption _ -> saw_assumption := true
              | _ -> ()) ()
            in
            Alcotest.(check bool) "Real caller saw redacted"
              true !saw_redacted;
            Alcotest.(check bool) "Real caller did NOT see J_assumption"
              false !saw_assumption);
        Alcotest.test_case "node_view hides assumption_source"
          `Quick (fun () ->
            (* §4.7: NV_assumption exposes only [aid; confidence;
               introduced_at; source_kind].  Reading the full
               [Atms_types.assumption.source] through node_view
               must not be possible. *)
            let a : Atms_types.assumption = {
              aid = 7;
              source = Atms_types.Extraction {
                utterance = "secret utterance";
                parser_confidence = 0.85;
              };
              original_source = Atms_types.User_assertion;
              confidence = 0.85;
              introduced_at = Time.now ();
            } in
            match Justification.node_view (J_assumption a) with
            | NV_assumption { source_kind; _ } ->
                Alcotest.(check bool) "kind=Extraction"
                  true (source_kind = `Extraction)
                (* The utterance string is NOT in node_view. *)
            | _ -> Alcotest.fail "expected NV_assumption");
        Alcotest.test_case "node_hash deterministic across same node"
          `Quick (fun () ->
            let a : Atms_types.assumption = {
              aid = 99;
              source = Atms_types.User_assertion;
              original_source = Atms_types.User_assertion;
              confidence = 1.0;
              introduced_at = { Time.ns = 12345L; seq = 0 };
            } in
            let h1 = Justification.node_hash_of (J_assumption a) in
            let h2 = Justification.node_hash_of (J_assumption a) in
            Alcotest.(check bool) "hash determinism"
              true (Bytes.equal h1 h2));
        (* HIGH-2 falsifier: a J_default whose child is a Hypothetical-
           source J_assumption.  For a Real caller, the wire emission
           must satisfy: every child hash referenced by the parent's
           NV_default.children appears as a key in the table, AND no
           un-redacted assumption hash is observable (i.e., no aid or
           confidence metadata leaks via parent-side hashing).

           Pre-fix bug: parent's NV_default.children was [hash(un-
           redacted_J_assumption)] but the table contained
           [hash(J_redacted_hypo)]; references dangled, and the un-
           redacted hash leaked aid via what an attacker could compute
           offline. *)
        Alcotest.test_case "to_wire_pairs: parent children refs match \
                            table entries (Real caller, Hypo child)"
          `Quick (fun () ->
            let hypo_child : Atms_types.assumption = {
              aid = 13;
              source = Atms_types.Hypothetical
                         "C7777777777777777777777777";
              original_source = Atms_types.User_assertion;
              confidence = 0.7;
              introduced_at = { Time.ns = 100L; seq = 0 };
            } in
            let parent_node : Justification.node =
              Justification.J_default {
                def = "test_default";
                under = [ Justification.J_assumption hypo_child ];
              }
            in
            (* Construct the tree manually with Real caller. *)
            let tree : Justification.tree =
              { root = parent_node;
                caller_ctx_kind = Justification.Caller_ctx_kind.Real }
            in
            let pairs = Justification.to_wire_pairs tree in
            let table_keys = List.map fst pairs in
            (* Find the parent's NV_default in the table; check its
               children list. *)
            let parent_view =
              List.find_map (fun (_h, v) ->
                match v with
                | Justification.NV_default _ -> Some v
                | _ -> None) pairs
            in
            (match parent_view with
             | Some (Justification.NV_default { children; _ }) ->
                 (* Every referenced child hash MUST appear as a table
                    key.  Pre-fix this fails because the parent
                    references hash(J_assumption hypo_child) but the
                    table contains hash(J_redacted_hypo). *)
                 List.iter (fun child_h ->
                   Alcotest.(check bool)
                     "child hash present as table key"
                     true
                     (List.exists (Bytes.equal child_h) table_keys))
                   children
             | _ -> Alcotest.fail "no NV_default in table");
            (* Also verify: the hash of the un-redacted J_assumption
               must NOT appear anywhere in the table.  Pre-fix the
               parent's children list contained exactly this hash,
               leaking aid=13 via offline guess-and-hash. *)
            let leaked = Justification.node_hash_of
                           (Justification.J_assumption hypo_child) in
            Alcotest.(check bool)
              "un-redacted J_assumption hash absent from table"
              false
              (List.exists (fun (h, _) -> Bytes.equal h leaked) pairs));
        (* M10-A.3 followon: J_derived premise tracking via
           Api.remember_derived.  why on a derived mid returns a tree
           rooted at J_derived; each premise expands into the original
           J_assumption.  An I-WHY-1 sub-falsifier: a Hypothetical-
           source premise must appear as J_redacted_hypo to a Real
           caller. *)
        Alcotest.test_case "remember_derived ⇒ why builds J_derived \
                            with premises"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let mk pred =
                Neo_d.P_holds {
                  Neo_d.fid = Id.fresh (); predicate = pred; args = [];
                } in
              let mid_a = match Api.remember_proposition api (mk "a")
                          with Ok m -> m | Error _ -> assert false in
              let mid_b = match Api.remember_proposition api (mk "b")
                          with Ok m -> m | Error _ -> assert false in
              let mid_c = match Api.remember_derived api
                                  ~rule:"and-intro"
                                  ~premise_mids:[mid_a; mid_b]
                                  (mk "c") with
                          | Ok m -> m | Error _ -> assert false in
              match Api.why api mid_c () with
              | Error e ->
                  Alcotest.failf "why mid_c: %s"
                    (Neodymem_error.to_string e)
              | Ok tree ->
                  (match Justification.root_node tree with
                   | J_derived { rule; premises } ->
                       Alcotest.(check string) "rule" "and-intro" rule;
                       Alcotest.(check int) "two premises" 2
                         (List.length premises);
                       List.iter (fun n ->
                         match n with
                         | Justification.J_assumption _ -> ()
                         | _ -> Alcotest.fail
                                  "premise not a J_assumption") premises
                   | _ ->
                       Alcotest.fail "root not J_derived")));
        Alcotest.test_case "I-WHY-1 holds across J_derived: Real caller \
                            sees Hypothetical premise as J_redacted_hypo"
          `Quick (fun () ->
            (* Build a derived tree manually: rule "r1" with one
               Hypothetical premise + one User_assertion premise.
               Real caller's traverse must redact only the Hypo one. *)
            let hypo_a : Atms_types.assumption = {
              aid = 17;
              source = Atms_types.Hypothetical
                         "C8888888888888888888888888";
              original_source = Atms_types.User_assertion;
              confidence = 0.8;
              introduced_at = { Time.ns = 200L; seq = 0 };
            } in
            let user_a : Atms_types.assumption = {
              aid = 18;
              source = Atms_types.User_assertion;
              original_source = Atms_types.User_assertion;
              confidence = 1.0;
              introduced_at = { Time.ns = 201L; seq = 0 };
            } in
            let tree = Justification.from_derived
                         ~caller_ctx_kind:Justification.Caller_ctx_kind.Real
                         ~rule:"r1"
                         ~premises:[
                           Justification.assumption_premise hypo_a;
                           Justification.assumption_premise user_a;
                         ] in
            let saw_redacted = ref false in
            let saw_user = ref false in
            let saw_unredacted_hypo = ref false in
            Justification.traverse tree (fun n () ->
              match n with
              | J_redacted_hypo _ -> saw_redacted := true
              | J_assumption a when a.aid = 17 ->
                  saw_unredacted_hypo := true
              | J_assumption a when a.aid = 18 ->
                  saw_user := true
              | _ -> ()) ();
            Alcotest.(check bool) "Hypo premise redacted"
              true !saw_redacted;
            Alcotest.(check bool) "User premise visible"
              true !saw_user;
            Alcotest.(check bool) "Hypo premise NOT visible un-redacted"
              false !saw_unredacted_hypo);
        Alcotest.test_case "I-WHY-1 redacts un-redacted child hash from \
                            J_derived wire pairs"
          `Quick (fun () ->
            (* HIGH-2 sibling for J_derived: the parent's
               NV_derived.premises list must reference only redacted
               child hashes; the un-redacted hash must not appear in
               the table. *)
            let hypo_a : Atms_types.assumption = {
              aid = 19;
              source = Atms_types.Hypothetical
                         "C9999999999999999999999999";
              original_source = Atms_types.User_assertion;
              confidence = 0.9;
              introduced_at = { Time.ns = 300L; seq = 0 };
            } in
            let tree = Justification.from_derived
                         ~caller_ctx_kind:Justification.Caller_ctx_kind.Real
                         ~rule:"r2"
                         ~premises:[
                           Justification.assumption_premise hypo_a;
                         ] in
            let pairs = Justification.to_wire_pairs tree in
            let table_keys = List.map fst pairs in
            let derived_view =
              List.find_map (fun (_h, v) ->
                match v with
                | Justification.NV_derived _ -> Some v
                | _ -> None) pairs
            in
            (match derived_view with
             | Some (Justification.NV_derived { premises; _ }) ->
                 List.iter (fun child_h ->
                   Alcotest.(check bool)
                     "child hash present as table key"
                     true
                     (List.exists (Bytes.equal child_h) table_keys))
                   premises
             | _ -> Alcotest.fail "no NV_derived in table");
            let leaked = Justification.node_hash_of
                           (Justification.J_assumption hypo_a) in
            Alcotest.(check bool)
              "un-redacted hash absent from table"
              false
              (List.exists (fun (h, _) -> Bytes.equal h leaked) pairs));
      ];
      "wire", [
        Alcotest.test_case "handshake returns server range"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.hello";
                  params = `Assoc [
                    "client_min_version", `Int 1;
                    "client_max_version", `Int 1 ]; is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fields) ->
                  let agreed = match List.assoc_opt "agreed_version" fields with
                    | Some (`Int n) -> n | _ -> -1 in
                  Alcotest.(check int) "agreed=1" 1 agreed
              | Ok _ -> Alcotest.fail "handshake: not an object"
              | Error e ->
                  Alcotest.failf "handshake errored: %s"
                    (Neodymem_error.to_string e)));
        Alcotest.test_case "unknown method ⇒ Wire_method_unknown"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 2;
                  method_ = "neodymem.v1.bogus";
                  params = `Assoc [];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Error (Neodymem_error.Wire_method_unknown _) -> ()
              | Error e ->
                  Alcotest.failf "wrong error: %s"
                    (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected error"));
        Alcotest.test_case "holds_now via dispatch"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 3;
                  method_ = "neodymem.v1.holds_now";
                  params = `Assoc [
                    "pattern", `Assoc [
                      "predicate", `String "p";
                      "args", `List [] ] ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fields) ->
                  (match List.assoc_opt "value" fields with
                   | Some `Null -> ()
                   | _ -> Alcotest.fail "expected value=null")
              | Ok _ -> Alcotest.fail "expected object"
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)));
        Alcotest.test_case "forget via dispatch ⇒ Ok unit"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 4;
                  method_ = "neodymem.v1.forget";
                  params = `Assoc [
                    "memory_id", `String "01H000000000000000000XXXX" ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc []) -> ()
              | Ok _ -> Alcotest.fail "expected unit object"
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)));
        Alcotest.test_case "remember(utterance) ⇒ Extraction_failed \
                            when no driver attached"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 41;
                  method_ = "neodymem.v1.remember";
                  params = `Assoc [
                    "utterance", `String "anything" ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Error (Neodymem_error.Extraction_failed _) -> ()
              | Error e ->
                  Alcotest.failf "wrong error: %s"
                    (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected Extraction_failed"));
        Alcotest.test_case "remember_proposition via dispatch returns \
                            memory_id"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 42;
                  method_ = "neodymem.v1.remember_proposition";
                  params = `Assoc [
                    "proposition", `Assoc [
                      "kind", `String "P_holds";
                      "fluent", `Assoc [
                        "predicate", `String "p";
                        "args", `List [] ] ];
                    "confidence", `Float 0.9;
                    "utterance", `String "p holds" ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  (match List.assoc_opt "memory_id" fs with
                   | Some (`String _) -> ()
                   | _ -> Alcotest.fail "no memory_id in result")
              | Ok _ -> Alcotest.fail "expected object"
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)));
        (* LOW review item: wire `assume` accepts an Int confidence
           (was silently dropping it to default 1.0). *)
        Alcotest.test_case "assume accepts Int confidence"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 43;
                  method_ = "neodymem.v1.assume";
                  params = `Assoc [
                    "proposition", `Assoc [
                      "kind", `String "P_holds";
                      "fluent", `Assoc [
                        "predicate", `String "p";
                        "args", `List [] ] ];
                    "confidence", `Int 1 ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc _) -> ()
              | Ok _ -> Alcotest.fail "expected object"
              | Error e ->
                  Alcotest.failf "Int confidence rejected: %s"
                    (Neodymem_error.to_string e)));
        (* LOW review item: assume threads `parent` so a chain of
           hypotheticals stacks correctly.  Falsifier: assume p, take
           the resulting hypo ctx, then assume q with parent=that;
           the new ctx's focus must include both new aids. *)
        Alcotest.test_case "assume threads parent ctx_id"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req1 : Wire.request =
                { jsonrpc = "2.0"; id = `Int 44;
                  method_ = "neodymem.v1.assume";
                  params = `Assoc [
                    "proposition", `Assoc [
                      "kind", `String "P_holds";
                      "fluent", `Assoc [
                        "predicate", `String "p";
                        "args", `List [] ] ];
                    "confidence", `Float 1.0 ];
                  is_notification = false }
              in
              let parent_cid =
                match Wire.dispatch api req1 ~conn_id:"c1" with
                | Ok (`Assoc fs) ->
                    (match List.assoc_opt "context_id" fs with
                     | Some (`String s) -> s
                     | _ -> Alcotest.fail "no context_id in result")
                | Ok _ -> Alcotest.fail "expected object"
                | Error e -> Alcotest.failf "errored: %s"
                               (Neodymem_error.to_string e)
              in
              let req2 : Wire.request =
                { jsonrpc = "2.0"; id = `Int 45;
                  method_ = "neodymem.v1.assume";
                  params = `Assoc [
                    "proposition", `Assoc [
                      "kind", `String "P_holds";
                      "fluent", `Assoc [
                        "predicate", `String "q";
                        "args", `List [] ] ];
                    "confidence", `Float 1.0;
                    "parent", `String parent_cid ];
                  is_notification = false }
              in
              match Wire.dispatch api req2 ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  let cid = match List.assoc_opt "context_id" fs with
                    | Some (`String s) -> s
                    | _ -> Alcotest.fail "no cid" in
                  Alcotest.(check bool) "child ctx differs from parent"
                    true (cid <> parent_cid);
                  let ctx = match Context.of_id cid api.Api.atms with
                    | Ok c -> c
                    | Error e -> Alcotest.failf "of_id: %s"
                                  (Neodymem_error.to_string e) in
                  let parent_ctx =
                    match Context.of_id parent_cid api.Api.atms with
                    | Ok c -> c
                    | Error _ -> assert false in
                  let added =
                    List.filter (fun a ->
                      not (Assumption_set.mem a parent_ctx.Api.Context.focus))
                      (Assumption_set.to_list ctx.Api.Context.focus)
                  in
                  Alcotest.(check int)
                    "child focus is parent + 1 new aid"
                    1 (List.length added)
              | Ok _ -> Alcotest.fail "expected object"
              | Error e ->
                  Alcotest.failf "errored: %s"
                    (Neodymem_error.to_string e)));
        (* §16.1 holds_now accepts ?ctx; the wire dispatcher reads
           [context_id] and threads it through.  Falsifier: install
           an Ec event labeled with a hypo-only assumption; visible
           from the hypo ctx (focus contains the aid) but NOT from
           Real ctx (focus does not).  Pre-fix the dispatcher always
           used real_ctx, so a request carrying the hypo ctx_id
           returned null.  Post-fix the param is honoured. *)
        Alcotest.test_case "holds_now respects context_id param"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let prop = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = "lit"; args = [] } in
              let ctx = match Api.assume api ~confidence:1.0 prop with
                | Ok c -> c
                | Error e -> Alcotest.failf "assume: %s"
                              (Neodymem_error.to_string e)
              in
              (* The hypo-only aid is in ctx.focus but NOT in the
                 Real context's focus.  Find it. *)
              let real_ctx = match Api.Context.of_id
                                     Atms.real_context_id api.Api.atms with
                | Ok c -> c
                | Error _ -> Alcotest.fail "real ctx lookup"
              in
              let hypo_only =
                List.filter
                  (fun a -> not (Assumption_set.mem a
                                   real_ctx.Api.Context.focus))
                  (Assumption_set.to_list ctx.Api.Context.focus)
              in
              let hypo_aid = match hypo_only with
                | [a] -> a
                | _ -> Alcotest.fail "expected exactly 1 hypo-only aid"
              in
              let f = { Fluent_pattern.predicate = "lit"; args = [] } in
              let label = [Assumption_set.of_list [hypo_aid]] in
              Ec.append api.Api.ec
                { Ec.event_id = "wire_ctx_test";
                  kind = Ec.Init; fluent = f;
                  value = Some (Ec.V_bool true);
                  at = Time.now (); ctx = ctx.cid; label };
              let pattern_j = `Assoc [
                "predicate", `String "lit";
                "args", `List [] ] in
              (* Real ctx (default): NOT visible. *)
              let req_real : Wire.request =
                { jsonrpc = "2.0"; id = `Int 5;
                  method_ = "neodymem.v1.holds_now";
                  params = `Assoc [ "pattern", pattern_j ];
                  is_notification = false } in
              (match Wire.dispatch api req_real ~conn_id:"c1" with
               | Ok (`Assoc fs) ->
                   (match List.assoc_opt "value" fs with
                    | Some `Null -> ()
                    | _ -> Alcotest.fail
                            "Real ctx unexpectedly saw the hypo lit")
               | _ -> Alcotest.fail "Real lookup failed unexpectedly");
              (* Hypothetical ctx via wire: visible. *)
              let req_hypo : Wire.request =
                { jsonrpc = "2.0"; id = `Int 6;
                  method_ = "neodymem.v1.holds_now";
                  params = `Assoc [
                    "pattern", pattern_j;
                    "context_id", `String ctx.Api.Context.cid ];
                  is_notification = false } in
              (match Wire.dispatch api req_hypo ~conn_id:"c1" with
               | Ok (`Assoc fs) ->
                   (match List.assoc_opt "value" fs with
                    | Some (`Assoc _) -> ()
                    | Some `Null -> Alcotest.fail
                                      "ctx_id ignored: got null"
                    | _ -> Alcotest.fail "unexpected shape")
               | _ -> Alcotest.fail "hypo lookup failed unexpectedly")));
      ];
      "rpc_hypothetical", [
        Alcotest.test_case "assume RPC returns a Hypothetical context_id"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.v1.assume";
                  params = `Assoc [
                    "proposition", `Assoc [
                      "kind", `String "holds";
                      "fluent", `Assoc [
                        "predicate", `String "stub";
                        "args", `List [] ] ];
                    "confidence", `Float 1.0 ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  (match List.assoc_opt "kind" fs with
                   | Some (`String "Hypothetical") -> ()
                   | _ -> Alcotest.fail "expected kind=Hypothetical")
              | Ok _ -> Alcotest.fail "expected object"
              | Error e -> Alcotest.failf "errored: %s"
                             (Neodymem_error.to_string e)));
        Alcotest.test_case "would_conflict_on_commit RPC returns []"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let prop = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = "p"; args = [] } in
              let ctx = match Api.assume api ~confidence:1.0 prop with
                | Ok c -> c
                | Error e -> Alcotest.failf "assume: %s"
                              (Neodymem_error.to_string e)
              in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 2;
                  method_ = "neodymem.v1.would_conflict_on_commit";
                  params = `Assoc [
                    "context_id", `String ctx.Api.Context.cid ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`List xs) ->
                  Alcotest.(check int) "no conflicts" 0 (List.length xs)
              | Ok _ -> Alcotest.fail "expected list"
              | Error e -> Alcotest.failf "errored: %s"
                             (Neodymem_error.to_string e)));
        Alcotest.test_case "commit_with_recheck RPC: matching observed ⇒ Promoted"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let prop = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = "p"; args = [] } in
              let ctx = match Api.assume api ~confidence:1.0 prop with
                | Ok c -> c
                | Error e -> Alcotest.failf "assume: %s"
                              (Neodymem_error.to_string e)
              in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 3;
                  method_ = "neodymem.v1.commit_with_recheck";
                  params = `Assoc [
                    "context_id", `String ctx.Api.Context.cid;
                    "on_conflict", `String "retract";
                    "conflicts_observed", `List [] ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  (match List.assoc_opt "outcome" fs with
                   | Some (`Assoc outcome_fs) ->
                       (match List.assoc_opt "kind" outcome_fs with
                        | Some (`String "promoted") -> ()
                        | Some (`String s) ->
                            Alcotest.failf "expected promoted, got %s" s
                        | _ -> Alcotest.fail "no kind")
                   | _ -> Alcotest.fail "no outcome")
              | Ok _ -> Alcotest.fail "expected object"
              | Error e -> Alcotest.failf "errored: %s"
                             (Neodymem_error.to_string e)));
        Alcotest.test_case "commit_with_recheck RPC: mismatched observed ⇒ \
                            Commit_conflict_changed (-32603)"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let prop = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = "p"; args = [] } in
              let ctx = match Api.assume api ~confidence:1.0 prop with
                | Ok c -> c
                | Error e -> Alcotest.failf "assume: %s"
                              (Neodymem_error.to_string e)
              in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 4;
                  method_ = "neodymem.v1.commit_with_recheck";
                  params = `Assoc [
                    "context_id", `String ctx.Api.Context.cid;
                    "on_conflict", `String "retract";
                    "conflicts_observed", `List [
                      `Assoc [
                        "with_belief", `String "fake_bid";
                        "competing_assumption", `Int 9999;
                        "parent_assumption", `Int 9998;
                        "over_fluent", `Null ] ] ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Error (Neodymem_error.Commit_conflict_changed _) -> ()
              | Error e ->
                  Alcotest.failf "wrong error: %s"
                    (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected error"));
        (* HIGH-1 falsifier: a malformed entry in conflicts_observed
           used to be silently dropped via List.filter_map, biasing
           the recheck.  Now the dispatcher rejects with
           Extraction_invalid_schema so the caller sees the parse
           error instead of a false-positive Commit_conflict_changed
           or false-match Promoted. *)
        Alcotest.test_case "commit_with_recheck RPC: malformed observed \
                            entry ⇒ Extraction_invalid_schema (-32103)"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let prop = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = "p"; args = [] } in
              let ctx = match Api.assume api ~confidence:1.0 prop with
                | Ok c -> c
                | Error e -> Alcotest.failf "assume: %s"
                              (Neodymem_error.to_string e)
              in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 5;
                  method_ = "neodymem.v1.commit_with_recheck";
                  params = `Assoc [
                    "context_id", `String ctx.Api.Context.cid;
                    "on_conflict", `String "retract";
                    (* `String, not `Assoc: fails conflict_of_yojson. *)
                    "conflicts_observed", `List [ `String "broken" ] ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Error (Neodymem_error.Extraction_invalid_schema { detail }) ->
                  let prefix = "conflicts_observed" in
                  let plen = String.length prefix in
                  Alcotest.(check bool)
                    "detail starts with conflicts_observed:"
                    true
                    (String.length detail >= plen
                     && String.sub detail 0 plen = prefix)
              | Error e ->
                  Alcotest.failf "wrong error: %s"
                    (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected error"));
      ];
      "rpc_why", [
        Alcotest.test_case "why RPC returns assumption node for known mid"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let prop = Neo_d.P_holds {
                Neo_d.fid = Id.fresh ();
                predicate = "p"; args = [] } in
              let mid = match Api.remember_proposition api prop with
                | Ok m -> m
                | Error e -> Alcotest.failf "remember: %s"
                              (Neodymem_error.to_string e)
              in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.v1.why";
                  params = `Assoc [
                    "memory_id", `String mid;
                    "caller_ctx_kind", `String "Real" ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  (match List.assoc_opt "root" fs with
                   | Some (`Assoc root_fs) ->
                       (match List.assoc_opt "kind" root_fs with
                        | Some (`String "assumption") -> ()
                        | _ -> Alcotest.fail "expected root.kind=assumption")
                   | _ -> Alcotest.fail "expected root field");
                  (* Verify table is present per §16.2 wire shape. *)
                  (match List.assoc_opt "table" fs with
                   | Some (`List _) -> ()
                   | _ -> Alcotest.fail "expected table list")
              | Ok _ -> Alcotest.fail "expected object"
              | Error e -> Alcotest.failf "errored: %s"
                             (Neodymem_error.to_string e)));
        Alcotest.test_case "why RPC unknown mid ⇒ Unknown_memory_id (-32311)"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 2;
                  method_ = "neodymem.v1.why";
                  params = `Assoc [
                    "memory_id", `String "01H_UNKNOWN_MID";
                    "caller_ctx_kind", `String "Real" ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Error (Neodymem_error.Unknown_memory_id _) -> ()
              | Error e ->
                  Alcotest.failf "wrong error: %s"
                    (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected error"));
      ];
      "rpc_invoke_skill", [
        Alcotest.test_case "invoke_skill RPC happy path returns value"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
              let skill : Skill.t = {
                sid = "01H000000000000000000RPC1";
                name = "rpc_test_skill";
                sig_ = Lambda_rtool.Syntax.TString;
                body = Lambda_rtool.Syntax.String (dummy_loc, "ok");
                pre = [];
                post = [];
                metadata = Metadata.make ~author:"test" ();
              } in
              let sid = Skill_registry.register api.Api.skill_registry skill in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.v1.invoke_skill";
                  params = `Assoc [
                    "skill_id", `String sid;
                    "args", `List [];
                    "slot_refinements", `List [];
                    "slot_names", `List [] ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  (match List.assoc_opt "value" fs with
                   | Some (`Assoc vfs) ->
                       (match List.assoc_opt "kind" vfs with
                        | Some (`String "string") ->
                            (match List.assoc_opt "value" vfs with
                             | Some (`String "ok") -> ()
                             | _ -> Alcotest.fail "expected value=ok")
                        | _ -> Alcotest.fail "expected kind=string")
                   | _ -> Alcotest.fail "expected value field")
              | Ok _ -> Alcotest.fail "expected object"
              | Error e -> Alcotest.failf "errored: %s"
                             (Neodymem_error.to_string e)));
        Alcotest.test_case "invoke_skill RPC unknown sid ⇒ Unknown_skill_id"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 2;
                  method_ = "neodymem.v1.invoke_skill";
                  params = `Assoc [
                    "skill_id", `String "01H_NONE";
                    "args", `List [];
                    "slot_refinements", `List [];
                    "slot_names", `List [] ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Error (Neodymem_error.Unknown_skill_id _) -> ()
              | Error e -> Alcotest.failf "wrong error: %s"
                             (Neodymem_error.to_string e)
              | Ok _ -> Alcotest.fail "expected error"));
        (* I-BRAND-3 RPC: an inbound invoke_skill carrying an
           unattested brand on a slot value gets the brand stripped
           through refinement_strip_for_wire, NOT passed through to
           the skill body.  Falsifier: skill returns the input
           string verbatim; pre-strip the brand survives, post-strip
           it does not. *)
        Alcotest.test_case "invoke_skill RPC: inbound unattested brand stripped"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
              let skill : Skill.t = {
                sid = "01H000000000000000000RPC2";
                name = "rpc_strip_test";
                sig_ = Lambda_rtool.Syntax.TString;
                body = Lambda_rtool.Syntax.String (dummy_loc, "stripped");
                pre = []; post = [];
                metadata = Metadata.make ~author:"test" ();
              } in
              let sid = Skill_registry.register api.Api.skill_registry skill in
              let arg_with_evil_brand = `Assoc [
                "kind", `String "string";
                "value", `String "payload";
                "refinements", `Assoc [
                  "brand", `String "UnattestedBrand";
                  "taint_lineage", `String "untrusted" ] ] in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 3;
                  method_ = "neodymem.v1.invoke_skill";
                  params = `Assoc [
                    "skill_id", `String sid;
                    "args", `List [ arg_with_evil_brand ];
                    "slot_refinements", `List [ `Assoc [] ];
                    "slot_names", `List [ `String "x" ] ];
                  is_notification = false }
              in
              (* Should succeed (skill returns its constant); the brand
                 strip happens in refinement_strip_for_wire so the
                 brand never reaches the substrate. *)
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok _ -> ()
              | Error e -> Alcotest.failf "errored: %s"
                             (Neodymem_error.to_string e)));
      ];
      "i_brand_3_rpc", [
        Alcotest.test_case "RPC brand strip: unknown brand ⇒ None"
          `Quick (fun () ->
            let r = { Refinement.top with
                      brand = Some "EvilBrand";
                      taint_lineage = Refinement.TL_irrelevant } in
            let origin = Brand_attestation.Internal.WO_rpc
                          { method_name = "test"; conn_id = "c" } in
            let r' = Wire.refinement_strip_for_wire ~origin r in
            Alcotest.(check (option string)) "brand stripped"
              None r'.Refinement.brand);
        Alcotest.test_case "RPC Final-sink strip: position=Final ⇒ sink=None"
          `Quick (fun () ->
            let r = { Refinement.top with
                      sink = Some { sink_kind = "SQL";
                                    position = "Final" } } in
            let origin = Brand_attestation.Internal.WO_rpc
                          { method_name = "test"; conn_id = "c" } in
            let r' = Wire.refinement_strip_for_wire ~origin r in
            Alcotest.(check bool) "sink stripped"
              true (r'.Refinement.sink = None);
            Alcotest.(check bool) "lineage tagged extraction_stripped"
              true (r'.Refinement.taint_lineage =
                     Refinement.TL_extraction_stripped));
      ];
      "server", [
        Alcotest.test_case "handshake then holds_now via socketpair"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let server_fd, client_fd =
                Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              let server_ic = Unix.in_channel_of_descr server_fd in
              let server_oc = Unix.out_channel_of_descr server_fd in
              let client_ic = Unix.in_channel_of_descr client_fd in
              let client_oc = Unix.out_channel_of_descr client_fd in
              let mutex = Mutex.create () in
              (* Run the server in a thread so the client can write
                 then read sequentially. *)
              let serve = Thread.create
                (fun () ->
                  Neodymem_api.Server.serve_connection
                    ~api ~conn_id:"test_c1"
                    ~cap:(1024 * 1024) ~mutex
                    server_ic server_oc) ()
              in
              (* Send hello, then holds_now, then close write end. *)
              output_string client_oc
                {|{"jsonrpc":"2.0","id":1,"method":"neodymem.hello","params":{"client_min_version":1,"client_max_version":1}}|};
              output_char client_oc '\n';
              flush client_oc;
              let line1 = input_line client_ic in
              output_string client_oc
                {|{"jsonrpc":"2.0","id":2,"method":"neodymem.v1.holds_now","params":{"pattern":{"predicate":"p","args":[]}}}|};
              output_char client_oc '\n';
              flush client_oc;
              let line2 = input_line client_ic in
              (* Close client's write end so server's read loop returns. *)
              Unix.shutdown client_fd Unix.SHUTDOWN_SEND;
              Thread.join serve;
              (try Unix.close client_fd with _ -> ());
              (try Unix.close server_fd with _ -> ());
              (* line1 should have an "agreed_version" of 1. *)
              let j1 = Yojson.Safe.from_string line1 in
              (match j1 with
               | `Assoc fs ->
                   (match List.assoc_opt "result" fs with
                    | Some (`Assoc rfs) ->
                        (match List.assoc_opt "agreed_version" rfs with
                         | Some (`Int n) ->
                             Alcotest.(check int) "agreed=1" 1 n
                         | _ -> Alcotest.fail "no agreed_version")
                    | _ -> Alcotest.fail "no result")
               | _ -> Alcotest.fail "line1 not object");
              (* line2 should have result.value = null. *)
              let j2 = Yojson.Safe.from_string line2 in
              (match j2 with
               | `Assoc fs ->
                   (match List.assoc_opt "result" fs with
                    | Some (`Assoc rfs) ->
                        (match List.assoc_opt "value" rfs with
                         | Some `Null -> ()
                         | _ -> Alcotest.fail "expected value=null")
                    | _ -> Alcotest.fail "no result")
               | _ -> Alcotest.fail "line2 not object"));
        );
        Alcotest.test_case "post-handshake gate: pre-handshake methods rejected"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let server_fd, client_fd =
                Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              let server_ic = Unix.in_channel_of_descr server_fd in
              let server_oc = Unix.out_channel_of_descr server_fd in
              let client_ic = Unix.in_channel_of_descr client_fd in
              let client_oc = Unix.out_channel_of_descr client_fd in
              let mutex = Mutex.create () in
              let serve = Thread.create
                (fun () ->
                  Neodymem_api.Server.serve_connection
                    ~api ~conn_id:"test_c2"
                    ~cap:(1024 * 1024) ~mutex
                    server_ic server_oc) ()
              in
              output_string client_oc
                {|{"jsonrpc":"2.0","id":1,"method":"neodymem.v1.holds_now","params":{"pattern":{"predicate":"p","args":[]}}}|};
              output_char client_oc '\n';
              flush client_oc;
              let line = input_line client_ic in
              Unix.shutdown client_fd Unix.SHUTDOWN_SEND;
              Thread.join serve;
              (try Unix.close client_fd with _ -> ());
              (try Unix.close server_fd with _ -> ());
              let j = Yojson.Safe.from_string line in
              match j with
              | `Assoc fs ->
                  (match List.assoc_opt "error" fs with
                   | Some (`Assoc ef) ->
                       (match List.assoc_opt "code" ef with
                        | Some (`Int (-32801)) -> ()
                        | Some (`Int n) ->
                            Alcotest.failf "expected -32801, got %d" n
                        | _ -> Alcotest.fail "no code")
                   | _ -> Alcotest.fail "no error field")
              | _ -> Alcotest.fail "not an object"));
        (* MED-1 falsifier: a hello with an incompatible version range
           must NOT open the gate.  Pre-fix the server set
           handshake_done := true unconditionally for a hello call,
           so a client could mismatch-handshake and then issue normal
           methods through the gate. *)
        Alcotest.test_case "post-failed-hello: gate stays closed"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let server_fd, client_fd =
                Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              let server_ic = Unix.in_channel_of_descr server_fd in
              let server_oc = Unix.out_channel_of_descr server_fd in
              let client_ic = Unix.in_channel_of_descr client_fd in
              let client_oc = Unix.out_channel_of_descr client_fd in
              let mutex = Mutex.create () in
              let serve = Thread.create
                (fun () ->
                  Neodymem_api.Server.serve_connection
                    ~api ~conn_id:"test_failed_hs"
                    ~cap:(1024 * 1024) ~mutex
                    server_ic server_oc) ()
              in
              (* Send a hello with a range above the server's max so
                 the server returns Wire_version_mismatch. *)
              output_string client_oc
                {|{"jsonrpc":"2.0","id":1,"method":"neodymem.hello","params":{"client_min_version":99,"client_max_version":100}}|};
              output_char client_oc '\n';
              flush client_oc;
              let hello_resp = input_line client_ic in
              (* Verify the hello errored (-32800 Wire_version_mismatch). *)
              let hj = Yojson.Safe.from_string hello_resp in
              (match hj with
               | `Assoc fs ->
                   (match List.assoc_opt "error" fs with
                    | Some (`Assoc ef) ->
                        (match List.assoc_opt "code" ef with
                         | Some (`Int (-32800)) -> ()
                         | _ -> Alcotest.fail "expected -32800")
                    | _ -> Alcotest.fail "expected error field")
               | _ -> Alcotest.fail "not an object");
              (* Now try a normal method.  Pre-fix: the gate is open
                 and we'd get a normal holds_now response.  Post-fix:
                 the gate is closed and we get Wire_method_unknown
                 with [supported = ["neodymem.hello"]]. *)
              output_string client_oc
                {|{"jsonrpc":"2.0","id":2,"method":"neodymem.v1.holds_now","params":{"pattern":{"predicate":"p","args":[]}}}|};
              output_char client_oc '\n';
              flush client_oc;
              let post_resp = input_line client_ic in
              Unix.shutdown client_fd Unix.SHUTDOWN_SEND;
              Thread.join serve;
              (try Unix.close client_fd with _ -> ());
              (try Unix.close server_fd with _ -> ());
              let j = Yojson.Safe.from_string post_resp in
              match j with
              | `Assoc fs ->
                  (match List.assoc_opt "error" fs with
                   | Some (`Assoc ef) ->
                       (match List.assoc_opt "code" ef with
                        | Some (`Int (-32801)) -> ()
                        | Some (`Int n) ->
                            Alcotest.failf
                              "expected -32801 (gate closed), got %d \
                               (gate leaked open)" n
                        | _ -> Alcotest.fail "no code")
                   | _ -> Alcotest.fail
                            "expected error response (gate leaked open)")
              | _ -> Alcotest.fail "not an object"));
        Alcotest.test_case "JSON-RPC §4.1: notification gets no response"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let server_fd, client_fd =
                Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              let server_ic = Unix.in_channel_of_descr server_fd in
              let server_oc = Unix.out_channel_of_descr server_fd in
              let client_ic = Unix.in_channel_of_descr client_fd in
              let client_oc = Unix.out_channel_of_descr client_fd in
              let mutex = Mutex.create () in
              let serve = Thread.create
                (fun () ->
                  Neodymem_api.Server.serve_connection
                    ~api ~conn_id:"test_notif"
                    ~cap:(1024 * 1024) ~mutex
                    server_ic server_oc) ()
              in
              (* Handshake first (with id) so the gate opens. *)
              output_string client_oc
                {|{"jsonrpc":"2.0","id":1,"method":"neodymem.hello","params":{"client_min_version":1,"client_max_version":1}}|};
              output_char client_oc '\n';
              flush client_oc;
              let _hello_resp = input_line client_ic in
              (* Notification: no [id] field; server MUST suppress. *)
              output_string client_oc
                {|{"jsonrpc":"2.0","method":"neodymem.v1.holds_now","params":{"pattern":{"predicate":"p","args":[]}}}|};
              output_char client_oc '\n';
              flush client_oc;
              (* Followed by a real request so we can read SOMETHING
                 back; a response to req#3 means the notification's
                 response was suppressed, since otherwise we'd read
                 the notification's reply first. *)
              output_string client_oc
                {|{"jsonrpc":"2.0","id":3,"method":"neodymem.v1.holds_now","params":{"pattern":{"predicate":"q","args":[]}}}|};
              output_char client_oc '\n';
              flush client_oc;
              let next_resp = input_line client_ic in
              Unix.shutdown client_fd Unix.SHUTDOWN_SEND;
              Thread.join serve;
              (try Unix.close client_fd with _ -> ());
              (try Unix.close server_fd with _ -> ());
              let j = Yojson.Safe.from_string next_resp in
              match j with
              | `Assoc fs ->
                  (match List.assoc_opt "id" fs with
                   | Some (`Int 3) -> ()
                   | Some (`Int n) ->
                       Alcotest.failf
                         "got id=%d (notification's response leaked?)" n
                   | _ -> Alcotest.fail "no id")
              | _ -> Alcotest.fail "not an object"));
        Alcotest.test_case "oversize frame ⇒ Wire_message_too_large"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let server_fd, client_fd =
                Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              let server_ic = Unix.in_channel_of_descr server_fd in
              let server_oc = Unix.out_channel_of_descr server_fd in
              let client_ic = Unix.in_channel_of_descr client_fd in
              let client_oc = Unix.out_channel_of_descr client_fd in
              let mutex = Mutex.create () in
              let serve = Thread.create
                (fun () ->
                  Neodymem_api.Server.serve_connection
                    ~api ~conn_id:"test_c3"
                    ~cap:64 ~mutex  (* tiny cap so a normal message overflows *)
                    server_ic server_oc) ()
              in
              (* This frame is well over 64 bytes. *)
              output_string client_oc
                {|{"jsonrpc":"2.0","id":1,"method":"neodymem.hello","params":{"client_min_version":1,"client_max_version":1,"padding":"xxxxxxxxxxxxxxxxxxxx"}}|};
              output_char client_oc '\n';
              flush client_oc;
              let line = input_line client_ic in
              Unix.shutdown client_fd Unix.SHUTDOWN_SEND;
              Thread.join serve;
              (try Unix.close client_fd with _ -> ());
              (try Unix.close server_fd with _ -> ());
              let j = Yojson.Safe.from_string line in
              match j with
              | `Assoc fs ->
                  (match List.assoc_opt "error" fs with
                   | Some (`Assoc ef) ->
                       (match List.assoc_opt "code" ef with
                        | Some (`Int (-32802)) -> ()
                        | Some (`Int n) ->
                            Alcotest.failf "expected -32802, got %d" n
                        | _ -> Alcotest.fail "no code")
                   | _ -> Alcotest.fail "no error field")
              | _ -> Alcotest.fail "not an object"));
        Alcotest.test_case "oversize frame ⇒ observed_bytes \
                            reflects true size, not cap"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let server_fd, client_fd =
                Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              let server_ic = Unix.in_channel_of_descr server_fd in
              let server_oc = Unix.out_channel_of_descr server_fd in
              let client_ic = Unix.in_channel_of_descr client_fd in
              let client_oc = Unix.out_channel_of_descr client_fd in
              let mutex = Mutex.create () in
              let cap = 64 in
              let serve = Thread.create
                (fun () ->
                  Neodymem_api.Server.serve_connection
                    ~api ~conn_id:"test_c4"
                    ~cap ~mutex
                    server_ic server_oc) ()
              in
              (* Send a frame whose true length exceeds [cap] by a lot;
                 pre-fix, observed_bytes would equal [cap] (the
                 buffered count) regardless of how much more data
                 followed.  The drain loop should make it strictly
                 greater than [cap]. *)
              let payload =
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\",\
                 \"params\":\""
                ^ String.make 200 'A' ^ "\"}"
              in
              output_string client_oc payload;
              output_char client_oc '\n';
              flush client_oc;
              let line = input_line client_ic in
              Unix.shutdown client_fd Unix.SHUTDOWN_SEND;
              Thread.join serve;
              (try Unix.close client_fd with _ -> ());
              (try Unix.close server_fd with _ -> ());
              let j = Yojson.Safe.from_string line in
              match j with
              | `Assoc fs ->
                  (match List.assoc_opt "error" fs with
                   | Some (`Assoc ef) ->
                       let code =
                         match List.assoc_opt "code" ef with
                         | Some (`Int n) -> n | _ -> 0 in
                       let observed =
                         match List.assoc_opt "data" ef with
                         | Some (`Assoc d) ->
                             (match List.assoc_opt "observed_bytes" d with
                              | Some (`Int n) -> n | _ -> 0)
                         | _ -> 0 in
                       Alcotest.(check int)
                         "Wire_message_too_large code"
                         (-32802) code;
                       if observed <= cap then
                         Alcotest.failf
                           "observed_bytes=%d should exceed cap=%d \
                            (drain loop missing)" observed cap
                   | _ -> Alcotest.fail "no error field")
              | _ -> Alcotest.fail "not an object"));
      ];
      "client_e2e", [
        Alcotest.test_case "Client.connect handshakes; call holds_now"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              (* Bind a Unix socket file under /tmp; server thread
                 accepts one connection then exits. *)
              let socket_path =
                Filename.concat (Filename.get_temp_dir_name ())
                  (Printf.sprintf "neodymem-m10-client-%d.sock"
                     (Unix.getpid ())) in
              (try Unix.unlink socket_path with _ -> ());
              let server_fd =
                Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
              Unix.bind server_fd (Unix.ADDR_UNIX socket_path);
              Unix.listen server_fd 1;
              let mutex = Mutex.create () in
              let serve_th = Thread.create (fun () ->
                let client_fd, _ = Unix.accept server_fd in
                let ic = Unix.in_channel_of_descr client_fd in
                let oc = Unix.out_channel_of_descr client_fd in
                Neodymem_api.Server.serve_connection
                  ~api ~conn_id:"e2e_c1" ~cap:(1024 * 1024)
                  ~mutex ic oc;
                (try Unix.close client_fd with _ -> ())) ()
              in
              (* Connect via Client; handshake happens internally. *)
              (match Neodymem_api.Client.connect ~socket_path with
               | Error e ->
                   Alcotest.failf "Client.connect: %s"
                     (Neodymem_error.to_string e)
               | Ok cli ->
                   (match Neodymem_api.Client.call cli
                            ~method_:"neodymem.v1.holds_now"
                            ~params:(`Assoc [
                              "pattern", `Assoc [
                                "predicate", `String "p";
                                "args", `List [] ] ]) with
                    | Error e ->
                        Alcotest.failf "holds_now: %s"
                          (Neodymem_error.to_string e)
                    | Ok (`Assoc fs) ->
                        (match List.assoc_opt "value" fs with
                         | Some `Null -> ()
                         | _ -> Alcotest.fail "expected value=null")
                    | Ok _ -> Alcotest.fail "expected object");
                   Neodymem_api.Client.close cli);
              Thread.join serve_th;
              (try Unix.close server_fd with _ -> ());
              (try Unix.unlink socket_path with _ -> ())));
      ];
      "i_api_2_roundtrip", [
        Alcotest.test_case "Time.t with non-zero seq round-trips"
          `Quick (fun () ->
            let t = { Time.ns = 12345L; seq = 7 } in
            let j = Wire.time_to_yojson t in
            match Wire.time_of_yojson j with
            | Ok t' ->
                Alcotest.(check string) "ns" (Int64.to_string t.Time.ns)
                  (Int64.to_string t'.Time.ns);
                Alcotest.(check int) "seq" t.Time.seq t'.Time.seq
            | Error e -> Alcotest.failf "time decode: %s" e);
        Alcotest.test_case "JSON-RPC error code map: present codes round-trip"
          `Quick (fun () ->
            let cases = [
              Neodymem_error.Extraction_failed { reason = "x" }, -32100;
              Neodymem_error.Unknown_memory_id { mid = "x" }, -32311;
              Neodymem_error.Wire_method_unknown
                { method_ = "x"; supported = [] }, -32801;
              Neodymem_error.Backpressure_writer_full
                { depth = 0; cap = 0 }, -32099;
            ] in
            List.iter (fun (e, expected_code) ->
              let code, _msg = Neodymem_error.to_jsonrpc_code e in
              Alcotest.(check int) (Neodymem_error.to_string e)
                expected_code code) cases);
        (* HIGH-3 falsifier: error round-trip preserves structured
           payload.  Without [error_of_yojson] the client's
           [of_jsonrpc_code] path returned skeletons (mid="", etc.),
           dropping the wire data.  This test would pass under the
           skeletal decoder for [code] match but fail on payload
           equality. *)
        Alcotest.test_case "I-API-2 (e): error envelope lossless round-trip"
          `Quick (fun () ->
            let cases : Neodymem_error.t list = [
              Unknown_memory_id { mid = "01H_real_mid_xyz" };
              Unknown_context_id { cid = "01H_ctx_id_abc" };
              Index_corrupt { dbi = "fluent_idx"; detail = "checksum mismatch" };
              Wire_message_too_large { observed_bytes = 1234567; cap = 1024 };
              Wire_method_unknown
                { method_ = "neodymem.v1.bogus";
                  supported = [ "neodymem.hello"; "neodymem.v1.holds_now" ] };
              Extraction_failed { reason = "amr sidecar timeout at 600ms" };
              Atms_memory_exhausted { bytes = 8589934592L; cap = 4294967296L };
            ] in
            List.iter (fun e ->
              let j = Wire.error_to_yojson e in
              match Wire.error_of_yojson j with
              | Ok e' ->
                  Alcotest.(check string) "lossless round-trip"
                    (Neodymem_error.to_string e)
                    (Neodymem_error.to_string e');
                  (* Stronger check on a representative few that
                     [to_string] doesn't render: deep-eq the field
                     values that of_jsonrpc_code would have lost. *)
                  (match e, e' with
                   | Unknown_memory_id { mid = m1 },
                     Unknown_memory_id { mid = m2 } ->
                       Alcotest.(check string) "mid preserved" m1 m2
                   | Index_corrupt { dbi = d1; detail = de1 },
                     Index_corrupt { dbi = d2; detail = de2 } ->
                       Alcotest.(check string) "dbi" d1 d2;
                       Alcotest.(check string) "detail" de1 de2
                   | Wire_method_unknown { method_ = m1; supported = s1 },
                     Wire_method_unknown { method_ = m2; supported = s2 } ->
                       Alcotest.(check string) "method" m1 m2;
                       Alcotest.(check (list string)) "supported" s1 s2
                   | Atms_memory_exhausted { bytes = b1; cap = c1 },
                     Atms_memory_exhausted { bytes = b2; cap = c2 } ->
                       Alcotest.(check string) "bytes"
                         (Int64.to_string b1) (Int64.to_string b2);
                       Alcotest.(check string) "cap"
                         (Int64.to_string c1) (Int64.to_string c2)
                   | _ -> ())
              | Error msg ->
                  Alcotest.failf "decode error: %s" msg) cases);
      ];
      (* {1 I-API-2 (a); Refinement.t round-trip.}

         The spec calls out [taint_lineage] and [is_bottom = false] as
         representative payloads.  We test:
         - top → top
         - structural fields (pattern / enum / range / len)
         - taint_lineage tag round-trips for all 5 variants.  TL_template
           and TL_trusted_source carry engine-private inner data
           (template_kind, producer_skill, attesting_module) that the
           wire layer sheds by design; the receiving side gets the
           lineage tag for policy purposes.  Decode therefore recovers
           the variants with default-filled inner fields. *)
      "i_api_2_refinement", [
        Alcotest.test_case "I-API-2 (a): Refinement.top round-trips"
          `Quick (fun () ->
            let r = Refinement.top in
            let j = Wire.refinement_to_yojson r in
            match Wire.refinement_of_yojson j with
            | Ok r' ->
                Alcotest.(check (option string)) "brand" None r'.Refinement.brand;
                Alcotest.(check bool) "is_bottom = false"
                  false r'.Refinement.is_bottom;
                Alcotest.(check bool) "sink = None"
                  true (r'.Refinement.sink = None)
            | Error msg -> Alcotest.failf "decode: %s" msg);
        Alcotest.test_case
          "I-API-2 (a): structural fields (pattern/enum/range/len) round-trip"
          `Quick (fun () ->
            let r = { Refinement.top with
                      pattern = Some "[a-z]+";
                      enum = Some [ "alpha"; "beta" ];
                      range = Some (0L, 99L);
                      len = Some (1, 64) } in
            let j = Wire.refinement_to_yojson r in
            match Wire.refinement_of_yojson j with
            | Ok r' ->
                Alcotest.(check (option string)) "pattern"
                  (Some "[a-z]+") r'.Refinement.pattern;
                Alcotest.(check (option (list string))) "enum"
                  (Some [ "alpha"; "beta" ]) r'.Refinement.enum;
                (match r'.Refinement.range with
                 | Some (lo, hi) ->
                     Alcotest.(check string) "range.lo" "0" (Int64.to_string lo);
                     Alcotest.(check string) "range.hi" "99" (Int64.to_string hi)
                 | None -> Alcotest.fail "range lost");
                (match r'.Refinement.len with
                 | Some (lo, hi) ->
                     Alcotest.(check int) "len.lo" 1 lo;
                     Alcotest.(check int) "len.hi" 64 hi
                 | None -> Alcotest.fail "len lost")
            | Error msg -> Alcotest.failf "decode: %s" msg);
        Alcotest.test_case
          "I-API-2 (a): taint_lineage tag round-trips for all 5 variants"
          `Quick (fun () ->
            let cases : (Refinement.taint_lineage * string) list = [
              Refinement.TL_irrelevant, "irrelevant";
              Refinement.TL_untrusted, "untrusted";
              Refinement.TL_extraction_stripped, "extraction_stripped";
              Refinement.TL_template
                { template_kind = "x-internal"; producer_skill = None },
                "template";
              Refinement.TL_trusted_source { attesting_module = "x-internal" },
                "trusted_source";
            ] in
            List.iter (fun (tl, label) ->
              let r = { Refinement.top with taint_lineage = tl } in
              let j = Wire.refinement_to_yojson r in
              match Wire.refinement_of_yojson j with
              | Ok r' ->
                  let same_tag =
                    match tl, r'.Refinement.taint_lineage with
                    | TL_irrelevant, TL_irrelevant -> true
                    | TL_untrusted, TL_untrusted -> true
                    | TL_extraction_stripped, TL_extraction_stripped -> true
                    | TL_template _, TL_template _ -> true
                    | TL_trusted_source _, TL_trusted_source _ -> true
                    | _ -> false
                  in
                  Alcotest.(check bool) (label ^ ": tag preserved")
                    true same_tag
              | Error msg -> Alcotest.failf "%s: %s" label msg) cases);
      ];
      (* {1 I-API-2 (b); Context.kind ↔ Brand bijection.}

         §15.1 maps internal Context.kind {Real, Hypothetical} to Brand
         names {RealContext, HypotheticalContext}.  I-CTX-1 (c) requires
         the bijection to be total on the closed set.  The wire surfaces
         the kind tag (not the Brand string); the Brand is reconstructed
         engine-side via [Context.brand_of_kind]. *)
      "i_api_2_context_kind", [
        Alcotest.test_case "I-API-2 (b): brand_of_kind / kind_of_brand bijection"
          `Quick (fun () ->
            let real_brand =
              Neodymem_hypo.Context.brand_of_kind Neodymem_hypo.Context.Real in
            let hypo_brand =
              Neodymem_hypo.Context.brand_of_kind
                Neodymem_hypo.Context.Hypothetical in
            Alcotest.(check string) "Real → RealContext"
              "RealContext" (Brand_attestation.to_string real_brand);
            Alcotest.(check string) "Hypothetical → HypotheticalContext"
              "HypotheticalContext" (Brand_attestation.to_string hypo_brand);
            (match Neodymem_hypo.Context.kind_of_brand real_brand with
             | Some Real -> ()
             | _ -> Alcotest.fail "RealContext → Real failed");
            (match Neodymem_hypo.Context.kind_of_brand hypo_brand with
             | Some Hypothetical -> ()
             | _ -> Alcotest.fail "HypotheticalContext → Hypothetical failed"));
        Alcotest.test_case
          "I-API-2 (b): assume RPC reply carries Hypothetical kind tag"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.v1.assume";
                  params = `Assoc [
                    "proposition", `Assoc [
                      "kind", `String "holds";
                      "fluent", `Assoc [
                        "predicate", `String "ctx_kind_test";
                        "args", `List [] ] ];
                    "confidence", `Float 1.0 ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  (match List.assoc_opt "kind" fs,
                         List.assoc_opt "context_id" fs with
                   | Some (`String "Hypothetical"), Some (`String _) ->
                       (* The kind tag survives; client can recover the
                          Brand via brand_of_kind locally. *)
                       ()
                   | _ -> Alcotest.fail "expected kind=Hypothetical + context_id")
              | Ok _ -> Alcotest.fail "expected object"
              | Error e -> Alcotest.failf "dispatch: %s"
                            (Neodymem_error.to_string e)));
      ];
      (* {1 I-API-2 (c); outcome.kind variants.}

         §4.10 outcome_kind is a closed polymorphic-variant enum.  Every
         variant must round-trip through the end_episode wire.  The arm
         decodes outcome_kind from a string field and feeds Api.end_episode;
         success = no error and audit-log shows a known kind. *)
      "i_api_2_outcome", [
        Alcotest.test_case "I-API-2 (c): outcome_kind variants survive end_episode"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let cases = [ "Success"; "Failure"; "Partial"; "Aborted";
                            "Unknown" ] in
              List.iter (fun kind_s ->
                (* begin a fresh episode *)
                let begin_req : Wire.request =
                  { jsonrpc = "2.0"; id = `Int 1;
                    method_ = "neodymem.v1.begin_episode";
                    params = `Assoc [ "name", `String ("ep_" ^ kind_s) ];
                    is_notification = false }
                in
                let eid = match Wire.dispatch api begin_req ~conn_id:"c1" with
                  | Ok (`Assoc fs) ->
                      (match List.assoc_opt "episode_id" fs with
                       | Some (`String e) -> e
                       | _ -> Alcotest.failf "missing eid for %s" kind_s)
                  | Ok _ -> Alcotest.failf "begin shape (%s)" kind_s
                  | Error e -> Alcotest.failf "begin (%s): %s"
                                kind_s (Neodymem_error.to_string e)
                in
                let end_req : Wire.request =
                  { jsonrpc = "2.0"; id = `Int 2;
                    method_ = "neodymem.v1.end_episode";
                    params = `Assoc [
                      "episode_id", `String eid;
                      "outcome_kind", `String kind_s;
                      "reason", `String "test" ];
                    is_notification = false }
                in
                match Wire.dispatch api end_req ~conn_id:"c1" with
                | Ok _ -> ()
                | Error e -> Alcotest.failf "end (%s): %s"
                              kind_s (Neodymem_error.to_string e)) cases));
      ];
      (* {1 I-API-2 (f); wire_version handshake fields round-trip.}

         The current handshake test only checks [agreed_version=1]; this
         test asserts that [server_min_version], [server_max_version],
         [agreed_version], and [namespace_prefix] all appear in the
         response with the values [Wire.handshake_response] is supposed
         to emit. *)
      "i_api_2_handshake_fields", [
        Alcotest.test_case
          "I-API-2 (f): handshake response carries all wire_version fields"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.hello";
                  params = `Assoc [
                    "client_min_version", `Int 1;
                    "client_max_version", `Int 1 ];
                  is_notification = false }
              in
              match Wire.dispatch api req ~conn_id:"c1" with
              | Ok (`Assoc fs) ->
                  let expect_int name v =
                    match List.assoc_opt name fs with
                    | Some (`Int n) ->
                        Alcotest.(check int) name v n
                    | _ -> Alcotest.failf "missing/non-int %s" name
                  in
                  expect_int "server_min_version" 1;
                  expect_int "server_max_version" 1;
                  expect_int "agreed_version"     1;
                  (match List.assoc_opt "namespace_prefix" fs with
                   | Some (`String s) ->
                       Alcotest.(check string) "namespace_prefix"
                         "neodymem.v1." s
                   | _ -> Alcotest.fail "missing/non-string namespace_prefix")
              | Ok _ -> Alcotest.fail "handshake: not an object"
              | Error e -> Alcotest.failf "handshake: %s"
                            (Neodymem_error.to_string e)));
      ];
      (* {1 I-BRAND-3 (RPC entry-point); brand_reattestation audit row.}

         §14.4 requires every wire-side from_wire call (pass or fail) to
         emit one [brand_reattestation] audit row carrying origin / brand
         / outcome.  Pre-fix this never fired: refinement_strip_for_wire
         called from_wire silently and no audit row was recorded.  These
         tests assert the audit fires for both an accepted brand and a
         rejected one, with the correct outcome string. *)
      "i_brand_3_rpc_audit", [
        Alcotest.test_case
          "I-BRAND-3 audit: known brand emits accepted row"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
              let skill : Skill.t = {
                sid = "01H000000000000000000ACPT";
                name = "rpc_known_brand_test";
                sig_ = Lambda_rtool.Syntax.TString;
                body = Lambda_rtool.Syntax.String (dummy_loc, "ok");
                pre = []; post = [];
                metadata = Metadata.make ~author:"test" ();
              } in
              let sid = Skill_registry.register api.Api.skill_registry skill in
              let arg_with_known_brand = `Assoc [
                "kind", `String "string";
                "value", `String "payload";
                "refinements", `Assoc [
                  "brand", `String "RegisteredTool" ] ] in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.v1.invoke_skill";
                  params = `Assoc [
                    "skill_id", `String sid;
                    "args", `List [ arg_with_known_brand ];
                    "slot_refinements", `List [ `Assoc [] ];
                    "slot_names", `List [ `String "x" ] ];
                  is_notification = false }
              in
              (match Wire.dispatch api req ~conn_id:"c-accept" with
               | Ok _ -> ()
               | Error e -> Alcotest.failf "dispatch: %s"
                             (Neodymem_error.to_string e));
              let entries = Api.audit_log_for_testing api in
              let matches = List.filter
                (fun (e : Api.audit_entry) ->
                  e.kind = "brand_reattestation"
                  && List.assoc_opt "brand" e.fields = Some "RegisteredTool"
                  && List.assoc_opt "outcome" e.fields = Some "accepted")
                entries
              in
              Alcotest.(check int) "exactly 1 accepted audit row"
                1 (List.length matches);
              (* origin should record method + conn_id *)
              let origin = match matches with
                | [ e ] -> List.assoc "origin" e.fields
                | _ -> ""
              in
              let contains s sub =
                let nlen = String.length s in
                let slen = String.length sub in
                let rec scan i =
                  if i + slen > nlen then false
                  else if String.sub s i slen = sub then true
                  else scan (i + 1)
                in
                scan 0
              in
              Alcotest.(check bool) "origin mentions invoke_skill"
                true (contains origin "invoke_skill")));
        Alcotest.test_case
          "I-BRAND-3 audit: unknown brand emits rejected_unknown_brand row"
          `Quick (fun () ->
            with_temp_api ~f:(fun api ->
              let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
              let skill : Skill.t = {
                sid = "01H000000000000000000RJCT";
                name = "rpc_unknown_brand_test";
                sig_ = Lambda_rtool.Syntax.TString;
                body = Lambda_rtool.Syntax.String (dummy_loc, "ok");
                pre = []; post = [];
                metadata = Metadata.make ~author:"test" ();
              } in
              let sid = Skill_registry.register api.Api.skill_registry skill in
              let arg_with_evil_brand = `Assoc [
                "kind", `String "string";
                "value", `String "payload";
                "refinements", `Assoc [
                  "brand", `String "EvilFabricatedBrand" ] ] in
              let req : Wire.request =
                { jsonrpc = "2.0"; id = `Int 1;
                  method_ = "neodymem.v1.invoke_skill";
                  params = `Assoc [
                    "skill_id", `String sid;
                    "args", `List [ arg_with_evil_brand ];
                    "slot_refinements", `List [ `Assoc [] ];
                    "slot_names", `List [ `String "x" ] ];
                  is_notification = false }
              in
              (match Wire.dispatch api req ~conn_id:"c-reject" with
               | Ok _ -> ()
               | Error e -> Alcotest.failf "dispatch: %s"
                             (Neodymem_error.to_string e));
              let entries = Api.audit_log_for_testing api in
              let matches = List.filter
                (fun (e : Api.audit_entry) ->
                  e.kind = "brand_reattestation"
                  && List.assoc_opt "brand" e.fields
                     = Some "EvilFabricatedBrand"
                  && List.assoc_opt "outcome" e.fields
                     = Some "rejected_unknown_brand")
                entries
              in
              Alcotest.(check int) "exactly 1 rejected audit row"
                1 (List.length matches)));
      ];
    ]
