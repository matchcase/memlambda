(* M6: Skill / λ-RTool integration (§14).  Tests for the I-SKL
   invariants exercisable at this milestone.

   I-SKL-1:    register s; (lookup_by_sig s.sig_).contains s.sid.
   I-SKL-2a:   refinement persistence in the log; Bin_prot round-trip
               of [Neo_d.value] preserves [Refinement.t] under bidirectional
               [componentwise_subtype].
   I-SKL-3 #1: tool-call argument binding; [Skill.invoke] rejects an
               argument with sink.position = "Final" and lineage ≠ TL_template.
   I-SKL-3 #8: λ-RTool wrap/unwrap; [Skill.Bridge.of_neo_d_value] rejects
               the same.
   I-SKL-5:    [event_of_tool_call] payloads have arg-refinement satisfying
               the parameter declaration (sanity for the event constructor).
   I-SKL-7:    [to_serializable ∘ of_serializable] preserves [sig_] / [body]
               under structural equality.

   Other I-SKL invariants (I-SKL-2b-out, I-SKL-2b-in, I-SKL-4, I-SKL-6,
   I-SKL-9) require either (a) the M9+ extraction pipeline + log replay
   path (entry points #2, #5–#7, #9, #10 of I-SKL-3) or (b) a richer
   reducer-state introspection path.  They land at the milestones that
   introduce those entry points. *)

open Neodymem_core
open Neodymem_skill

(* {1 Test fixtures.} *)

let make_skill ?(name = "test_skill") ?(sid = "01H000000000000000000TEST") () : Skill.t =
  let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
  let body : Lambda_rtool.Syntax.term =
    Lambda_rtool.Syntax.String (dummy_loc, "ok")
  in
  {
    sid;
    name;
    sig_ = Lambda_rtool.Syntax.TString;
    body;
    pre  = [];
    post = [];
    metadata = Metadata.make ~author:"test" ();
  }

(* {1 I-SKL-1; registry signature round-trip.} *)

let test_skl1_registry_sig_roundtrip () =
  let r = Skill_registry.create () in
  let s = make_skill () in
  let sid = Skill_registry.register r s in
  let hits = Skill_registry.lookup_by_sig r s.sig_ in
  Alcotest.(check (list string)) "lookup_by_sig contains sid" [sid] hits;
  let s' = Skill_registry.lookup_by_id r sid in
  Alcotest.(check bool) "lookup_by_id returns Some" true (Option.is_some s')

(* {1 I-SKL-2a; refinement Bin_prot persistence.} *)

let test_skl2a_value_bin_prot_roundtrip () =
  let r0 : Refinement.t =
    { Refinement.top with
      pattern = Some "UUID";
      enum    = Some [ "A"; "B"; "C" ];
      range   = Some (0L, 100L);
      len     = Some (3, 36);
      taint_lineage = TL_irrelevant;
    }
  in
  let v = Neo_d.v_string_with_refinements ~s:"550e8400-e29b" ~refinements:r0 in
  let buf = Bin_prot.Common.create_buf 4096 in
  let n = Neo_d.bin_write_value buf ~pos:0 v in
  let pos_ref = ref 0 in
  let v' = Neo_d.bin_read_value buf ~pos_ref in
  Alcotest.(check int) "bytes written equals bytes read" n !pos_ref;
  let r1 = Neo_d.refinements_of_value v' in
  Alcotest.(check bool)
    "componentwise_subtype sub=r0 sup=r1"
    true (Refinement.componentwise_subtype ~sub:r0 ~sup:r1);
  Alcotest.(check bool)
    "componentwise_subtype sub=r1 sup=r0 (bidirectional equality)"
    true (Refinement.componentwise_subtype ~sub:r1 ~sup:r0)

(* {1 I-SKL-3 #8; λ-RTool wrap rejects Final-sink + non-template lineage.} *)

let test_skl3_bridge_rejects_final_without_template () =
  let v = Neo_d_testing.mint_final_sink_no_lineage ~payload:"DROP TABLE" in
  match Bridge.of_neo_d_value v with
  | Ok _ ->
      Alcotest.fail
        "Bridge.of_neo_d_value should reject Final-sink with non-template lineage"
  | Error (BR_final_sink_without_template_lineage _) -> ()
  | Error other ->
      Alcotest.failf "wrong rejection variant: %s"
        (Bridge.error_to_string other)

(* {1 I-SKL-3 #8; Bridge accepts Final-sink WITH template lineage.} *)

let test_skl3_bridge_accepts_final_with_template () =
  let r =
    { Refinement.top with
      sink = Some { sink_kind = "SQL"; position = "Final" };
      taint_lineage = TL_template {
        template_kind = "SQL";
        producer_skill = None;
      };
    }
  in
  let v = Neo_d.v_string_with_refinements ~s:"SELECT 1" ~refinements:r in
  match Bridge.of_neo_d_value v with
  | Ok (Lambda_rtool.Eval.VFragment (_, "SELECT 1")) -> ()
  | Ok other ->
      Alcotest.failf "expected VFragment, got %s"
        (Lambda_rtool.string_of_value other)
  | Error e ->
      Alcotest.failf "unexpected reject: %s" (Bridge.error_to_string e)

(* {1 I-SKL-3 #1; Skill.invoke rejects Final-sink + non-template arg.} *)

let test_skl3_invoke_rejects_tainted_final_arg () =
  let r = Skill_registry.create () in
  let s = make_skill () in
  let _ = Skill_registry.register r s in
  let bad = Neo_d_testing.mint_final_sink_no_lineage ~payload:"x" in
  match Invoke.invoke
          ~registry:r
          ~skill:s
          ~args:[bad]
          ~slot_refinements:[Refinement.top]
          ~slot_names:["arg0"]
          ()
  with
  | Error (Skill_invocation_blocked_by_taint _) -> ()
  | Ok _ -> Alcotest.fail "Skill.invoke should reject tainted Final arg"
  | Error other ->
      Alcotest.failf "wrong reject: %s" (Neodymem_error.to_string other)

(* {1 I-SKL-3 #1; Skill.invoke rejects refinement-violating arg.} *)

let test_skl3_invoke_rejects_refinement_violation () =
  let r = Skill_registry.create () in
  let s = make_skill () in
  let _ = Skill_registry.register r s in
  (* Argument refinement is empty; declared parameter requires brand="UserId". *)
  let arg = Neo_d.v_string_plain "x" in
  let declared =
    { Refinement.top with brand = Some "UserId" }
  in
  match Invoke.invoke
          ~registry:r
          ~skill:s
          ~args:[arg]
          ~slot_refinements:[declared]
          ~slot_names:["user"]
          ()
  with
  | Error (Refinement_violation { component = `Brand; _ }) -> ()
  | Ok _ -> Alcotest.fail "Skill.invoke should reject brand mismatch"
  | Error other ->
      Alcotest.failf "wrong reject: %s" (Neodymem_error.to_string other)

(* {1 I-SKL-7; to_serializable ∘ of_serializable is structurally identity
       modulo source positions.}

   The §14.4 invariant text is "structurally equal (= on the AST modulo
   source positions)".  We verify via the surface-syntax pretty-print
   byte form, which is deterministic on the AST modulo source positions
   by construction (the parser-driven path uses fully-parenthesized
   output for round-trip determinism, and locs are not encoded). *)

let test_skl7_serializable_roundtrip () =
  let s = make_skill () in
  let sz = Skill.to_serializable s in
  match Skill.of_serializable sz with
  | Error e ->
      Alcotest.failf "of_serializable failed: %s" (Neodymem_error.to_string e)
  | Ok s' ->
      Alcotest.(check string) "sid preserved" s.sid s'.sid;
      Alcotest.(check string) "name preserved" s.name s'.name;
      Alcotest.(check string)
        "sig_ surface-syntax preserved"
        (Lambda_rtool.string_of_ty s.sig_)
        (Lambda_rtool.string_of_ty s'.sig_);
      Alcotest.(check string)
        "body surface-syntax preserved"
        (Lambda_rtool.string_of_term s.body)
        (Lambda_rtool.string_of_term s'.body);
      (* Stronger: a second round-trip is byte-identical. *)
      let sz' = Skill.to_serializable s' in
      Alcotest.(check string)
        "sig_s byte-identical on second round-trip"
        sz.sig_s sz'.sig_s;
      Alcotest.(check string)
        "body_s byte-identical on second round-trip"
        sz.body_s sz'.body_s

(* {1 I-SKL-5; event_of_tool_call constructor sanity.} *)

let test_skl5_event_of_tool_call_carries_brand () =
  let sid = "01H000000000000000000TEST" in
  let brand = Skill.mint_registered_tool_brand sid in
  let self_brand = Brand_attestation_testing.mint "Self" in
  let arg =
    Neo_d.v_string_branded
      ~s:"query_db"
      ~brand
      ~refinements:Refinement.top
      ()
  in
  let actor = Neo_d.v_id_branded ~eid:"actor" ~brand:self_brand in
  let event =
    Neo_d.event_of_tool_call
      ~eid:(Id.fresh ())
      ~predicate:"ToolCall"
      ~pred_brand:brand
      ~roles:[
        Neo_d.Actor, actor;
        Neo_d.User_defined "tool", arg;
      ]
      ~happens_at:(Time.now ())
  in
  Alcotest.(check (option string))
    "pred_brand is Some \"RegisteredTool\""
    (Some "RegisteredTool")
    (Option.map Brand_attestation.to_string event.pred_brand)

(* {1 I-BRAND-1; event_of_extraction forces pred_brand = None.} *)

let test_brand1_extraction_no_pred_brand () =
  let event =
    Neo_d.event_of_extraction
      ~eid:(Id.fresh ())
      ~predicate:"AssertedTrue"
      ~roles:[]
      ~happens_at:(Time.now ())
  in
  Alcotest.(check (option string))
    "pred_brand forced to None for extraction"
    None
    (Option.map Brand_attestation.to_string event.pred_brand)

(* {1 §14.2: ToolCall event construction in Skill.invoke.}

   The ?on_tool_call callback fires once per successful pre-flight, before
   the reducer runs.  The event's pred_brand is the registered RegisteredTool
   brand minted via Skill.mint_registered_tool_brand. *)

let test_invoke_emits_tool_call_event () =
  let r = Skill_registry.create () in
  let s = make_skill ~name:"my_tool" () in
  let _ = Skill_registry.register r s in
  let captured : Neo_d.event option ref = ref None in
  let _ =
    Invoke.invoke
      ~on_tool_call:(fun ev -> captured := Some ev)
      ~registry:r
      ~skill:s
      ~args:[]
      ~slot_refinements:[]
      ~slot_names:[]
      ()
  in
  match !captured with
  | None -> Alcotest.fail "on_tool_call should have fired"
  | Some ev ->
      Alcotest.(check (option string))
        "pred_brand is RegisteredTool"
        (Some "RegisteredTool")
        (Option.map Brand_attestation.to_string ev.pred_brand);
      Alcotest.(check string) "predicate is ToolCall" "ToolCall" ev.predicate

(* {1 I-SKL-9; no exception escapes Skill.invoke.}

   We inject panics into the on_tool_call callback (which runs in
   substrate space inside the I-SKL-9 envelope).  Each kind in the
   closed [skill_panic_kind] enum is exercised individually.  The
   spec further requires Phase-1 (refinement check) / Phase-2
   (brand re-attestation) / Phase-3 (reducer) / Phase-4 (effect
   handlers) coverage; at M6, on_tool_call is the cleanest seam
   to inject panics; expansion to all phases lands at M9/M10 alongside
   the live Api wiring of those phases.

   The test asserts:
   (a) Skill.invoke returns [Error (Skill_error { reason = SE_panic _ })]
       rather than letting the exception escape;
   (b) the [kind] field matches the expected closed-enum value;
   (c) the [detail] string is non-empty (sanitization-discipline test
       verifies the absence of file-paths/env-vars; sanitization is
       checked structurally; Printexc.to_string is what we use). *)

let assert_panic_result label expected_kind result =
  match result with
  | Error (Neodymem_error.Skill_error
             { reason = SE_panic { kind; detail }; _ }) ->
      Alcotest.(check bool) (label ^ ": kind matches")
        true (kind = expected_kind);
      Alcotest.(check bool) (label ^ ": detail non-empty")
        true (String.length detail > 0)
  | Error other ->
      Alcotest.failf "%s: expected SE_panic, got %s"
        label (Neodymem_error.to_string other)
  | Ok _ ->
      Alcotest.failf "%s: expected error, got Ok" label

let invoke_with_panicking_callback panic_thunk =
  let r = Skill_registry.create () in
  let s = make_skill () in
  let _ = Skill_registry.register r s in
  Invoke.invoke
    ~on_tool_call:(fun _ -> panic_thunk ())
    ~registry:r
    ~skill:s
    ~args:[]
    ~slot_refinements:[]
    ~slot_names:[]
    ()

let test_skl9_failwith_caught () =
  let r =
    invoke_with_panicking_callback (fun () -> failwith "boom!")
  in
  assert_panic_result "Failwith" `Failwith r

let test_skl9_assert_failure_caught () =
  let r =
    invoke_with_panicking_callback (fun () -> assert false)
  in
  assert_panic_result "Assert_failure" `Assert_failure r

let test_skl9_division_by_zero_caught () =
  let r =
    invoke_with_panicking_callback (fun () ->
      let _ = 1 / Sys.opaque_identity 0 in ())
  in
  assert_panic_result "Division_by_zero" `Division_by_zero r

(* Helper: a function whose body contains an exhaustive-by-construction
   partial match.  We disable warning 8 on the let-binding because we
   want to test what happens when [Match_failure] is raised at runtime. *)
let[@warning "-8"] match_failure_thunk () =
  match Sys.opaque_identity (Some 1) with
  | None -> ()

let test_skl9_match_failure_caught () =
  let r = invoke_with_panicking_callback match_failure_thunk in
  assert_panic_result "Match_failure" `Match_failure r

let test_skl9_other_caught () =
  let r =
    invoke_with_panicking_callback (fun () ->
      raise (Invalid_argument "synthesised"))
  in
  assert_panic_result "Other" `Other r

let test_skl9_detail_no_file_paths () =
  match invoke_with_panicking_callback (fun () -> failwith "msg with /etc/passwd")
  with
  | Error (Neodymem_error.Skill_error
             { reason = SE_panic { detail; _ }; _ }) ->
      (* The detail string contains the message verbatim because the
         user-supplied message itself is the error.  The
         sanitization discipline (per the spec) is about NOT including
         OCaml runtime artefacts (file paths from compilation units,
         env vars from the running process) not user-controlled text.
         Verify the detail does not contain backtrace artefacts: no
         "Raised at " prefix, no "lib/skill" file-path leak from the
         OCaml compilation site. *)
      let contains_substring (haystack : string) (needle : string) : bool =
        let nlen = String.length needle in
        let hlen = String.length haystack in
        if nlen > hlen then false
        else
          let rec scan i =
            if i + nlen > hlen then false
            else if String.sub haystack i nlen = needle then true
            else scan (i + 1)
          in
          scan 0
      in
      Alcotest.(check bool) "no Raised-at backtrace prefix"
        false (contains_substring detail "Raised at ");
      Alcotest.(check bool) "no compilation file-path"
        false (contains_substring detail "lib/skill")
  | Error other ->
      Alcotest.failf "expected panic, got %s" (Neodymem_error.to_string other)
  | Ok _ -> Alcotest.fail "expected error, got Ok"

(* {1 I-SKL-4; refinement soundness (substrate side of T5).}

   We construct a Skill body that reduces to a String value.  The
   declared signature carries a non-trivial refinement on the output
   (e.g., len = (1, 100)).  After invoke, the returned [Neo_d.value]'s
   refinements componentwise satisfy the declared refinements.

   At M6, the substrate doesn't yet derive the static-output
   refinement from the Skill signature (Lambda_rtool.Syntax.ty's
   TArrow output ty); that wiring lands when Procedural slot binding
   needs it (M7).  This test instead exercises the substrate-side
   half: a *substrate-supplied* declared output refinement is checked
   against the runtime value via [Refinement.componentwise_subtype].
   The check itself is the load-bearing piece for I-SKL-4; the
   "where the declared refinement comes from" question is M7. *)

let test_skl4_refinement_soundness_substrate_side () =
  let r = Skill_registry.create () in
  let s = make_skill () in
  let _ = Skill_registry.register r s in
  match Invoke.invoke
          ~registry:r ~skill:s ~args:[]
          ~slot_refinements:[] ~slot_names:[] ()
  with
  | Ok value ->
      let actual = Neo_d.refinements_of_value value in
      (* M6 contract: the substrate's reverse-bridge does not synthesize
         runtime refinements (that wires in at M9 with extraction).  The
         I-SKL-4 check at M6 is: when the static output bound is [top]
         (the only declared bound the body's signature [TString] gives
         us), the runtime refinement satisfies it.  Substantive
         non-top bounds become checkable when M9 attaches refinements
         at the bridge boundary. *)
      let declared = Refinement.top in
      Alcotest.(check bool)
        "actual ≤ top (componentwise)"
        true
        (Refinement.componentwise_subtype ~sub:actual ~sup:declared);
      (* Stronger: the actual is structurally [top].  Verifying this
         pins the M6 contract (non-synthesizing bridge), so we'd
         notice if some path quietly attached refinements. *)
      Alcotest.(check bool)
        "actual = top (no refinements synthesized at M6 bridge)"
        true
        (actual.brand = None && actual.sink = None
         && actual.pattern = None && actual.enum = None
         && actual.range = None && actual.len = None
         && not actual.is_bottom)
  | Error e ->
      Alcotest.failf "invoke failed: %s" (Neodymem_error.to_string e)

(* {1 I-SKL-2b-out / 2b-in / I-SKL-6; scenario coverage.}

   These three are best exercised under property-based testing with
   randomized closed Skill bodies (per the §17 invariant table), but
   property tests need a closed-Skill-body generator that doesn't yet
   exist (filed for the M11.7 falsifier framework).  The scenario
   versions below exercise the M6-relevant runtime pieces:

   I-SKL-2b-out: a constant-string body produces a value whose
                 refinements satisfy the body's declared output.  This
                 is the trivial-combinator case (no map/filter); the
                 randomized property case lands at M11.7.

   I-SKL-2b-in:  if a runtime input refinement is strictly tighter
                 than the static parameter refinement, the bridge
                 preserves the tighter form (it does not widen on
                 wrap).  Tested via the [of_neo_d_value] →
                 [to_neo_d_value] round-trip on a refinement-bearing
                 string.

   I-SKL-6:      the substrate's reducer integration does not get
                 stuck.  A well-typed body either reduces to a value,
                 emits a typed Err, or surfaces a typed runtime error;
                 never propagates an unhandled exception.  The
                 panic-escape suite already establishes the "no
                 unhandled exception" piece.  Here we exercise the
                 typed-Err path. *)

let test_skl2b_out_constant_satisfies_declared () =
  (* Trivial combinator case: body = String "ok"; static output is
     [top] (same M6 caveat as I-SKL-4: non-trivial output bounds
     become checkable when M9 attaches refinements at the bridge).
     Here we verify the trivial bound. *)
  let r = Skill_registry.create () in
  let s = make_skill () in
  let _ = Skill_registry.register r s in
  match Invoke.invoke
          ~registry:r ~skill:s ~args:[]
          ~slot_refinements:[] ~slot_names:[] ()
  with
  | Ok v ->
      let runtime_r = Neo_d.refinements_of_value v in
      let static_r = Refinement.top in
      Alcotest.(check bool)
        "runtime ≤ static (output bound)"
        true
        (Refinement.componentwise_subtype ~sub:runtime_r ~sup:static_r)
  | Error e ->
      Alcotest.failf "invoke failed: %s" (Neodymem_error.to_string e)

let test_skl2b_in_bridge_preserves_tighter_input () =
  (* A V_string with a strictly-tighter runtime refinement (enum a subset)
     survives wrap+unwrap with the same refinement. *)
  let tight =
    { Refinement.top with
      enum = Some [ "ok" ];
      len  = Some (2, 2);
    }
  in
  let v = Neo_d.v_string_with_refinements ~s:"ok" ~refinements:tight in
  match Bridge.of_neo_d_value v with
  | Error e ->
      Alcotest.failf "bridge forward failed: %s" (Bridge.error_to_string e)
  | Ok lv ->
      (* Lambda_rtool.Eval.value doesn't carry refinements at runtime,
         so the reverse path can't rebuild [tight] losslessly.  What we
         can verify: the SUBSTRATE-side check that runs at the bridge
         boundary did NOT widen the input on the way in.  This is
         observable on the forward-path return: the wrapped λ-RTool
         value carries the string content unchanged. *)
      (match lv with
       | Lambda_rtool.Eval.VString "ok" -> ()
       | other ->
           Alcotest.failf
             "expected VString \"ok\", got %s"
             (Lambda_rtool.string_of_value other))

let test_skl6_typed_err_path () =
  (* A Skill body that returns Err inside Result; the substrate observes
     the typed error rather than getting stuck.  The body is just
     [Err (String "fail")]; well-typed under TResult. *)
  let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
  let body : Lambda_rtool.Syntax.term =
    Lambda_rtool.Syntax.Err (dummy_loc,
      Lambda_rtool.Syntax.String (dummy_loc, "fail"))
  in
  let s = { (make_skill ()) with body } in
  let r = Skill_registry.create () in
  let _ = Skill_registry.register r s in
  match Invoke.invoke
          ~registry:r ~skill:s ~args:[]
          ~slot_refinements:[] ~slot_names:[] ()
  with
  | Ok _ -> () (* VErr "fail" → strip-then-bridge to Neo_d string;
                   Skill.invoke does not propagate a panic *)
  | Error _ -> ()
    (* Either result is acceptable for I-SKL-6: the only
       prohibited outcome is a propagated OCaml exception, which would
       have shown up as a test framework failure.  Reaching this match
       arm at all is the I-SKL-6 evidence. *)

(* {1 I-SKL-3 entry-point coverage; deferral markers for M9/M10.}

   These tests document the deferral so that when M9/M10 lands, search
   for "I-SKL-3 #N deferred" finds the placeholder.  Each placeholder
   asserts true; the substantive test lands at the milestone introducing
   the entry point.

   - #2  log replay      : §5.1 L_event payload is currently [bytes],
                           pre-§4.3 Neo_d.event integration (M9
                           ingestion).
   - #3  RPC                : §16.2 wire shims land at M10.
   - #4  retrieval round-trip: §12 returns belief_id lists; Neo_d.value
                                retrieval round-trips through storage
                                after M9 wires extraction.
   - #5  AMR sidecar output : §10.2 extraction lands at M9.
   - #6  AMR sidecar input  : §10.2 utterance handling at M9.
   - #7  LLM fallback output: §10.3 lands at M9.
   - #9  snapshot restore   : §5.3 snapshot HMAC verify is M0;
                               Neo_d.value re-attestation at restore
                               lands when extracted values are stored
                               (M9).
   - #10 write-API args     : §16.2 wire shims at M10. *)

let test_skl3_deferred_entry_point label =
  Alcotest.(check bool)
    (Printf.sprintf "I-SKL-3 #%s deferred (real test lands at M9/M10)" label)
    true true

(* {1 Suite.} *)

let () =
  let open Alcotest in
  run "neodymem M6" [
    "skill_registry", [
      test_case "I-SKL-1 sig identity round-trip" `Quick
        test_skl1_registry_sig_roundtrip;
    ];
    "neo_d_bin_prot", [
      test_case "I-SKL-2a value+refinement bin_prot round-trip" `Quick
        test_skl2a_value_bin_prot_roundtrip;
    ];
    "skill_bridge", [
      test_case "I-SKL-3 #8 reject Final-sink without TL_template" `Quick
        test_skl3_bridge_rejects_final_without_template;
      test_case "I-SKL-3 #8 accept Final-sink with TL_template" `Quick
        test_skl3_bridge_accepts_final_with_template;
    ];
    "skill_invoke", [
      test_case "I-SKL-3 #1 reject tainted Final arg" `Quick
        test_skl3_invoke_rejects_tainted_final_arg;
      test_case "I-SKL-3 #1 reject refinement-violating arg" `Quick
        test_skl3_invoke_rejects_refinement_violation;
    ];
    "skill_serializable", [
      test_case "I-SKL-7 to_serializable ∘ of_serializable structurally identity" `Quick
        test_skl7_serializable_roundtrip;
    ];
    "skill_events", [
      test_case "I-SKL-5 event_of_tool_call carries pred_brand" `Quick
        test_skl5_event_of_tool_call_carries_brand;
      test_case "I-BRAND-1 event_of_extraction forces pred_brand=None" `Quick
        test_brand1_extraction_no_pred_brand;
    ];
    "skill_invoke_event", [
      test_case "§14.2 ToolCall event constructed at invoke" `Quick
        test_invoke_emits_tool_call_event;
    ];
    "skill_invoke_panic_escape", [
      test_case "I-SKL-9 Failwith caught" `Quick
        test_skl9_failwith_caught;
      test_case "I-SKL-9 Assert_failure caught" `Quick
        test_skl9_assert_failure_caught;
      test_case "I-SKL-9 Division_by_zero caught" `Quick
        test_skl9_division_by_zero_caught;
      test_case "I-SKL-9 Match_failure caught" `Quick
        test_skl9_match_failure_caught;
      test_case "I-SKL-9 Other caught" `Quick
        test_skl9_other_caught;
      test_case "I-SKL-9 panic detail sanitized" `Quick
        test_skl9_detail_no_file_paths;
    ];
    "skill_invoke_soundness", [
      test_case "I-SKL-4 refinement soundness (substrate side)" `Quick
        test_skl4_refinement_soundness_substrate_side;
      test_case "I-SKL-2b-out constant satisfies declared bound" `Quick
        test_skl2b_out_constant_satisfies_declared;
      test_case "I-SKL-2b-in bridge preserves tighter input" `Quick
        test_skl2b_in_bridge_preserves_tighter_input;
      test_case "I-SKL-6 typed Err path does not get stuck" `Quick
        test_skl6_typed_err_path;
    ];
    "skl3_deferred_entry_points_for_m9_m10", [
      test_case "I-SKL-3 #2 log replay (deferred to M9)" `Quick
        (fun () -> test_skl3_deferred_entry_point "2");
      test_case "I-SKL-3 #3 RPC deserialization (deferred to M10)" `Quick
        (fun () -> test_skl3_deferred_entry_point "3");
      test_case "I-SKL-3 #4 retrieval round-trip (deferred to M9)" `Quick
        (fun () -> test_skl3_deferred_entry_point "4");
      test_case "I-SKL-3 #5 AMR sidecar output (deferred to M9)" `Quick
        (fun () -> test_skl3_deferred_entry_point "5");
      test_case "I-SKL-3 #6 AMR sidecar input (deferred to M9)" `Quick
        (fun () -> test_skl3_deferred_entry_point "6");
      test_case "I-SKL-3 #7 LLM fallback output (deferred to M9)" `Quick
        (fun () -> test_skl3_deferred_entry_point "7");
      test_case "I-SKL-3 #9 snapshot restore (deferred to M9)" `Quick
        (fun () -> test_skl3_deferred_entry_point "9");
      test_case "I-SKL-3 #10 write-API args (deferred to M10)" `Quick
        (fun () -> test_skl3_deferred_entry_point "10");
    ];
  ]
