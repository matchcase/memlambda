(* M5: Defaults engine (§9).  Pinned: I-DEF-1, I-DEF-2, I-DEF-3.

   I-DEF-1: assumption tagging:  every belief introduced by default d
            firing in ctx carries exactly one assumption whose source
            matches ctx.kind.
   I-DEF-2; override clean retract:  after retract_assumption(aid_d),
            no live label of d's consequent contains aid_d.
   I-DEF-3; defaults inherit ctx tag:  the minted assumption's source
            constructor matches ctx.kind directly (read on the
            assumption record, not via I-ATMS-4).  *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_defaults

let mk_def def_id name fluent kind : Defaults.def =
  let trivial_pat : Fluent_pattern.t = { predicate = "_"; args = [] } in
  {
    def_id;
    name;
    prereq        = Defaults.Q_holds trivial_pat;
    justification = Defaults.Q_holds trivial_pat;
    consequent = {
      fluent;
      kind;
      value  = None;
    };
    scope      = Defaults.S_global;
    parameters = [];
  }

let single_aid_in_label (l : Atms.label) : Atms.assumption_id option =
  match l with
  | [s] ->
      (match Assumption_set.to_list s with
       | [aid] -> Some aid
       | _ -> None)
  | _ -> None

(* ---------- I-DEF-1 + I-DEF-3 in Real context ---------- *)

let test_fire_real_ctx_assumption_tagged () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "Persists"; args = [A_int 1L] } in
  let d = mk_def "real_default_x" "RealDefaultX" pat Defaults.K_init in
  Defaults.register r d;
  let real_ctx = Atms.real_context_id in
  let result =
    Defaults.fire r d
      ~atms ~ec ~ctx_kind:`Real ~ctx_id:real_ctx
  in
  match result with
  | Error _ -> Alcotest.fail "fire returned Error in Real ctx"
  | Ok (bid, aid) ->
      (* I-DEF-1: belief's label = exactly one inner set with exactly one aid. *)
      let lab = Atms.label_of atms bid in
      (match single_aid_in_label lab with
       | None ->
           Alcotest.failf
             "I-DEF-1: expected a single-aid singleton label; got %d inner sets"
             (List.length lab)
       | Some aid_in_label ->
           Alcotest.(check int) "I-DEF-1: aid in label = returned aid"
             aid aid_in_label);
      (* I-DEF-3: source constructor = Default d.def_id. *)
      (match Atms.find_assumption atms aid with
       | None -> Alcotest.fail "I-DEF-3: assumption not found"
       | Some a ->
           (match a.source with
            | Default did ->
                Alcotest.(check string)
                  "I-DEF-3: source is Default with d.def_id"
                  d.def_id did
            | _ ->
                Alcotest.fail "I-DEF-3: source is not Default in Real ctx"));
      (* original_source is always Default d.def_id (lineage preserved). *)
      (match Atms.find_assumption atms aid with
       | Some a ->
           (match a.original_source with
            | Default did ->
                Alcotest.(check string)
                  "original_source pinned to Default d.def_id"
                  d.def_id did
            | _ ->
                Alcotest.fail "original_source is not Default")
       | None -> ())

(* ---------- I-DEF-1 + I-DEF-3 in Hypothetical context ---------- *)

let test_fire_hypothetical_ctx_assumption_tagged () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "Persists"; args = [A_int 2L] } in
  let d = mk_def "hyp_default_y" "HypDefaultY" pat Defaults.K_init in
  Defaults.register r d;
  (* Mint a hypothetical world by forking. *)
  let hyp_ass : Atms.assumption = {
    aid             = -1;
    source          = Hypothetical "placeholder";
    original_source = Hypothetical "placeholder";
    confidence      = 1.0;
    introduced_at   = Time.now ();
  } in
  let hyp_ctx = Atms.fork_focus atms ~add:[hyp_ass] in
  let result =
    Defaults.fire r d
      ~atms ~ec ~ctx_kind:`Hypothetical ~ctx_id:hyp_ctx
  in
  match result with
  | Error _ -> Alcotest.fail "fire returned Error in Hypothetical ctx"
  | Ok (bid, aid) ->
      (* I-DEF-1 + I-DEF-3 (hypothetical): source = Hypothetical hyp_ctx. *)
      let lab = Atms.label_of atms bid in
      (match single_aid_in_label lab with
       | None ->
           Alcotest.failf
             "I-DEF-1 (hyp): expected single-aid label; got %d inner sets"
             (List.length lab)
       | Some aid_in_label ->
           Alcotest.(check int) "I-DEF-1 (hyp): aid in label = returned aid"
             aid aid_in_label);
      (match Atms.find_assumption atms aid with
       | None -> Alcotest.fail "I-DEF-3 (hyp): assumption not found"
       | Some a ->
           (match a.source with
            | Hypothetical cid ->
                Alcotest.(check string)
                  "I-DEF-3 (hyp): source.cid = ctx_id"
                  hyp_ctx cid
            | _ ->
                Alcotest.fail
                  "I-DEF-3 (hyp): source is not Hypothetical in Hypothetical ctx");
           (* original_source preserved as Default d.def_id (load-bearing
              for I-HYP-3 commit-promotion lineage). *)
           (match a.original_source with
            | Default did ->
                Alcotest.(check string)
                  "I-DEF-3 (hyp): original_source = Default d.def_id"
                  d.def_id did
            | _ ->
                Alcotest.fail
                  "original_source must be Default d.def_id even when source is Hypothetical"));
      (* Belief is queryable from the hypothetical world via the focus
         splice (Atms.add_to_world_focus). *)
      let filter = Atms.label_filter_for atms hyp_ctx in
      Alcotest.(check bool)
        "consequent is visible from hypothetical ctx"
        true (filter lab)

(* ---------- I-ATMS-4 cross-check: hypothetical-tagged aid does not
              leak into Real focus.  This is the hidden invariant
              I-DEF-3 backstops. ---------- *)

let test_hyp_default_no_leak_to_real () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "P"; args = [A_int 3L] } in
  let d = mk_def "hyp_leak_check" "HypLeakCheck" pat Defaults.K_init in
  Defaults.register r d;
  let hyp_ass : Atms.assumption = {
    aid             = -1;
    source          = Hypothetical "placeholder";
    original_source = Hypothetical "placeholder";
    confidence      = 1.0;
    introduced_at   = Time.now ();
  } in
  let hyp_ctx = Atms.fork_focus atms ~add:[hyp_ass] in
  match Defaults.fire r d
          ~atms ~ec ~ctx_kind:`Hypothetical ~ctx_id:hyp_ctx with
  | Error _ -> Alcotest.fail "fire returned Error in hypothetical"
  | Ok (bid, _aid) ->
      (* Consequent visible from hyp ctx, NOT from Real ctx. *)
      let lab = Atms.label_of atms bid in
      let real_filter = Atms.label_filter_for atms Atms.real_context_id in
      Alcotest.(check bool)
        "I-ATMS-4: hypothetical default consequent not visible from Real"
        false (real_filter lab)

(* ---------- I-DEF-2: override clean retract ---------- *)

let test_override_clean_retract () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "Q"; args = [A_int 7L] } in
  let d = mk_def "override_d" "OverrideD" pat Defaults.K_init in
  Defaults.register r d;
  let real_ctx = Atms.real_context_id in
  match Defaults.fire r d
          ~atms ~ec ~ctx_kind:`Real ~ctx_id:real_ctx with
  | Error _ -> Alcotest.fail "fire returned Error before retract"
  | Ok (bid, aid) ->
      (* Pre-retract: belief is justified. *)
      let pre = Atms.label_of atms bid in
      Alcotest.(check bool) "pre-retract: label has at least one inner set"
        true (List.length pre > 0);
      (* Standard ATMS retract path; the "override clean retract" claim
         is that no live label contains [aid] afterwards. *)
      let report =
        Atms.retract_assumption atms aid ~reason:"user_override"
      in
      Alcotest.(check (list string)) "revoked beliefs include the consequent"
        [bid] report.revoked_beliefs;
      Alcotest.(check (list string)) "consequent now unjustified"
        [bid] report.new_unjustified;
      (* I-DEF-2: belief's live label is empty. *)
      let post = Atms.label_of atms bid in
      Alcotest.(check int) "I-DEF-2: post-retract inner-set count = 0"
        0 (List.length post);
      (* Atms internal cross-check (not I-DEF-2 itself): the
         assumption_consequents reverse index drops the retracted aid,
         so future label re-installs don't re-attach this consequent. *)
      let all_csqs = Atms.consequents atms aid in
      Alcotest.(check (list string)) "Atms reverse index cleared on retract"
        [] all_csqs

(* ---------- active_for: lex-sort by def_id (I-DEF-4 building block) ---------- *)

let test_active_for_sorts_lex () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let _ec = Ec.create atms in
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "X"; args = [] } in
  (* Register in non-lex order. *)
  Defaults.register r (mk_def "z_third" "Z" pat Defaults.K_init);
  Defaults.register r (mk_def "a_first" "A" pat Defaults.K_init);
  Defaults.register r (mk_def "m_second" "M" pat Defaults.K_init);
  let xs =
    Defaults.active_for r
      ~ctx_kind:`Real
      ~ctx_id:Atms.real_context_id
      ~at:(Time.now ())
  in
  let ids = List.map (fun (d : Defaults.def) -> d.def_id) xs in
  Alcotest.(check (list string))
    "active_for sorts by def_id lex (I-DEF-4 substrate)"
    ["a_first"; "m_second"; "z_third"]
    ids

(* ---------- duplicate def_id rejected at register-time ---------- *)

let test_register_rejects_duplicate () =
  Time_testing.reset_for_test ();
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "X"; args = [] } in
  Defaults.register r (mk_def "dup_id" "First" pat Defaults.K_init);
  let raised =
    try
      Defaults.register r (mk_def "dup_id" "Second" pat Defaults.K_init);
      false
    with Defaults.Defaults_duplicate_id _ -> true
  in
  Alcotest.(check bool)
    "duplicate def_id raises Defaults_duplicate_id"
    true raised

(* ---------- H1 (review): F_ctx_demoted preflight ---------- *)

let test_fire_demoted_ctx_returns_F_ctx_demoted () =
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "P"; args = [A_int 9L] } in
  let d = mk_def "demoted_test" "DemotedTest" pat Defaults.K_init in
  Defaults.register r d;
  (* Mint a hypothetical world via For_testing.mint_world, then demote
     it through For_testing.force_demote. *)
  let wid = Atms_testing.mint_world atms Assumption_set.empty in
  let demoted_cid = Printf.sprintf "C%025d" wid in
  Atms_testing.force_demote atms wid;
  Alcotest.(check bool) "world is demoted before fire"
    false (Atms.world_is_live atms demoted_cid);
  match Defaults.fire r d
          ~atms ~ec ~ctx_kind:`Hypothetical ~ctx_id:demoted_cid with
  | Ok _ ->
      Alcotest.fail "fire on demoted world should return Error F_ctx_demoted"
  | Error F_ctx_demoted -> ()
  | Error _ ->
      Alcotest.fail "fire on demoted world returned wrong fire_failure variant"

let test_fire_unknown_ctx_returns_F_ctx_demoted () =
  (* Caller-supplied ctx_id with no matching world is treated identically
     to a demoted world (no live world to splice into; same outcome). *)
  Time_testing.reset_for_test ();
  let atms = Atms.create () in
  let ec = Ec.create atms in
  let r = Defaults.create () in
  let pat : Fluent_pattern.t = { predicate = "P"; args = [A_int 99L] } in
  let d = mk_def "unknown_ctx" "UnknownCtx" pat Defaults.K_init in
  Defaults.register r d;
  let bogus_ctx = "not_a_real_ctx_id_00000000" in
  match Defaults.fire r d
          ~atms ~ec ~ctx_kind:`Hypothetical ~ctx_id:bogus_ctx with
  | Ok _ ->
      Alcotest.fail "fire with unknown ctx_id should return Error F_ctx_demoted"
  | Error F_ctx_demoted -> ()
  | Error _ ->
      Alcotest.fail "fire with unknown ctx_id returned wrong variant"

(* ---------- H2 (review): For_testing.mint_def_with_origin discriminates ---------- *)

let test_for_testing_origin_discriminates () =
  Time_testing.reset_for_test ();
  let r = Defaults.create () in
  (* Genuine: register accepts a single mint. *)
  let g =
    Defaults_testing.mint_def_with_origin
      ~def_id:"alpha" ~name:"Alpha" ~origin:`Genuine
  in
  Alcotest.(check string) "Genuine: keeps caller-supplied def_id"
    "alpha" g.def_id;
  Defaults.register r g;
  (* Adversarial_dup_id: collides at the second register. *)
  let dup1 =
    Defaults_testing.mint_def_with_origin
      ~def_id:"foo" ~name:"Foo" ~origin:`Adversarial_dup_id
  in
  let dup2 =
    Defaults_testing.mint_def_with_origin
      ~def_id:"bar" ~name:"Bar" ~origin:`Adversarial_dup_id
  in
  Alcotest.(check bool)
    "Adversarial_dup_id pins def_id regardless of caller arg"
    true (dup1.def_id = dup2.def_id);
  Defaults.register r dup1;
  let raised =
    try Defaults.register r dup2; false
    with Defaults.Defaults_duplicate_id _ -> true
  in
  Alcotest.(check bool)
    "Adversarial_dup_id mints collide on register"
    true raised;
  (* Adversarial_no_prereq: caller-supplied def_id preserved (so register
     succeeds), but prereq is structurally malformed; Q_neg over an
     empty-predicate Q_holds, which any future query evaluator fails fast
     on.  M5 active_for is permissive so the def is enumerated. *)
  let bad =
    Defaults_testing.mint_def_with_origin
      ~def_id:"beta" ~name:"Beta" ~origin:`Adversarial_no_prereq
  in
  Alcotest.(check string) "Adversarial_no_prereq: keeps caller def_id"
    "beta" bad.def_id;
  (match bad.prereq with
   | Defaults.Q_neg (Defaults.Q_holds { predicate = ""; args = [] }) -> ()
   | _ ->
       Alcotest.fail
         "Adversarial_no_prereq: prereq should be Q_neg(Q_holds{empty})")

(* §7.4 / Slice 11: real Thread.create drain worker.
   Drives [Atms.retract_assumption] into the deferred path (fan-out
   above cap), starts the worker, and waits for the queue to drain
   asynchronously.  Asserts the worker's drain_count > 0 so a
   regression that no-ops the loop body cannot pass by coincidence;
   without the counter the test could pass even if the queue drained
   via some other code path. *)
let test_drain_worker_clears_queue () =
  let atms = Atms.create ~max_consequents_per_forget:50 () in
  let user_aid =
    let a : Atms_types.assumption = {
      aid = -1;
      source = Atms.User_assertion;
      original_source = Atms.User_assertion;
      confidence = 1.0;
      introduced_at = Time.now ();
    } in
    Atms.add_assumption atms a
  in
  let n = 200 in
  let bid_of_int i = Printf.sprintf "B%025d" i in
  let bids = List.init n (fun i -> bid_of_int (1_000_000 + i)) in
  let label = [Assumption_set.of_list [user_aid]] in
  List.iter (fun bid -> Atms.set_label atms bid label) bids;
  let mu = Mutex.create () in
  (* Foreground writer holds the mutex before mutating the engine.  In
     production this is the same lock the §5.4 Writer queue takes. *)
  Mutex.lock mu;
  let result = Atms.retract_assumption atms user_aid ~reason:"slice 11" in
  Mutex.unlock mu;
  if not result.deferred then
    Alcotest.fail
      "expected deferred=true at cap=50/n=200; got synchronous retract";
  let worker =
    Atms_drain_worker.start atms mu ~batch_size:30 ~poll_interval_ms:5
  in
  (* Spin up to 2 seconds for the worker to clear the queue.  At
     batch_size=30 / 200 consequents = ~7 batches, with 5 ms polls =
     ~50 ms wall time even on a slow CI box.  Generous timeout. *)
  let deadline = Unix.gettimeofday () +. 2.0 in
  let rec wait () =
    Mutex.lock mu;
    let n = Atms.pending_deferred_count atms in
    Mutex.unlock mu;
    if n = 0 then ()
    else if Unix.gettimeofday () > deadline then
      Alcotest.failf
        "drain worker did not clear queue within 2s; %d aids remain" n
    else begin
      Thread.delay 0.01;
      wait ()
    end
  in
  wait ();
  Atms_drain_worker.stop worker;
  if Atms_drain_worker.drain_count worker = 0 then
    Alcotest.fail
      "worker.drain_count = 0: queue emptied but not via the worker thread";
  (* Every consequent label must now be stripped of [user_aid]. *)
  List.iter (fun bid ->
    let lab = Atms.label_of atms bid in
    if List.exists (Assumption_set.mem user_aid) lab then
      Alcotest.failf
        "post-drain: bid %s still contains retracted aid %d" bid user_aid
  ) bids

(* ---------- registration ---------- *)

let () =
  Alcotest.run "neodymem-m5" [
    "I-DEF-1 + I-DEF-3 assumption tagging", [
      Alcotest.test_case "Real ctx → source = Default d.def_id"
        `Quick test_fire_real_ctx_assumption_tagged;
      Alcotest.test_case "Hypothetical ctx → source = Hypothetical ctx_id"
        `Quick test_fire_hypothetical_ctx_assumption_tagged;
      Alcotest.test_case "I-ATMS-4 cross-check: hyp aid does not leak to Real"
        `Quick test_hyp_default_no_leak_to_real;
    ];
    "I-DEF-2 override clean retract", [
      Alcotest.test_case "retract_assumption clears consequent label"
        `Quick test_override_clean_retract;
    ];
    "active_for + register", [
      Alcotest.test_case "active_for sorts by def_id lex"
        `Quick test_active_for_sorts_lex;
      Alcotest.test_case "register rejects duplicate def_id"
        `Quick test_register_rejects_duplicate;
    ];
    "review fix H1: F_ctx_demoted preflight", [
      Alcotest.test_case "demoted ctx → Error F_ctx_demoted"
        `Quick test_fire_demoted_ctx_returns_F_ctx_demoted;
      Alcotest.test_case "unknown ctx → Error F_ctx_demoted"
        `Quick test_fire_unknown_ctx_returns_F_ctx_demoted;
    ];
    "review fix H2: For_testing origin discrimination", [
      Alcotest.test_case "Genuine / Adversarial_dup_id / Adversarial_no_prereq"
        `Quick test_for_testing_origin_discriminates;
    ];
    "Slice 11: deferred-retract drain worker", [
      Alcotest.test_case "worker thread clears queue asynchronously"
        `Quick test_drain_worker_clears_queue;
    ];
  ]
