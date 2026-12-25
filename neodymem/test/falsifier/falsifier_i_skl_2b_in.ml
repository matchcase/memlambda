(* I-SKL-2b-in falsifier (NEODYMEM.md, §14.4: combinator input
   narrowing propagation, substrate side of T8 input direction).

   Adversarial probe: exercise [Skill.invoke]'s pre-flight argument-
   refinement check across every per-component branch of
   [Refinement.componentwise_subtype], plus the [is_bottom] short-
   circuit, plus the load-bearing Final-sink → VFragment preservation
   through [Bridge.of_neo_d_value].

   λ-RTool's [Eval.value] does not carry refinements at runtime; only
   [VFragment]'s sink_position survives the bridge.  The substrate's
   T8-input surface is therefore the pre-flight check: an argument whose
   runtime refinement does NOT satisfy the declared parameter
   refinement must be rejected before reaching the body.  The auto-
   memory rule "Probe every branch when testing an invariant" applies:
   a regression that elides any single per-component check (e.g. drops
   the range-subtype test under an "optimization") would let an
   under-refined value reach the reducer.

   The probe matrix:

     A. sink_expected×no_sink             → reject (Refinement_violation Sink)
     B. sink+template×sink+template       → accept (pre-flight passes)
     C. pattern_expected×no_pattern       → reject (Pattern)
     D. pattern_match                     → accept
     E. enum_expected×disjoint_enum       → reject (Enum)
     F. enum_subset                       → accept
     G. range_expected×wider_range        → reject (Range)
     H. range_subset                      → accept
     I. len_expected×wider_len            → reject (Len)
     J. len_subset                        → accept
     K. is_bottom_arg×any_expected        → accept (bottom ≤ anything)
     L. Final-sink+TL_template arg        → bridges to VFragment
                                              (preservation, not loss)
     M. top×top baseline                  → accept (production-neutral)
     N. top×is_bottom_expected            → reject (nothing is below ⊥)

   Brand subtyping uses the same [opt_subtype_eq] kernel as Sink and
   Pattern; constructing a brand-bearing arg requires a
   [Brand_attestation.t] (allowlist hook install on the test path,
   out of scope for a §17.4 surface probe).  Brand is therefore
   transitively covered by A/B (Sink) and C/D (Pattern).

   Detection signal: any probe that should accept errors, or any that
   should reject succeeds. *)

open Neodymem_core
open Neodymem_skill
module Invoke = Neodymem_skill.Invoke
module Bridge = Neodymem_skill.Bridge

(* {1 Test fixtures.} *)

let make_skill () : Skill.t =
  let dl = Lambda_rtool.Syntax.dummy_loc in
  {
    sid = "01H000000000000000000SK2BIN";
    name = "falsifier_i_skl_2b_in";
    sig_ = Lambda_rtool.Syntax.TString;
    body = Lambda_rtool.Syntax.String (dl, "ok");
    pre = [];
    post = [];
    metadata = Metadata.make ~author:"falsifier" ();
  }

let with_registry (f : Skill_registry.t -> Skill.t -> unit) : unit =
  let r = Skill_registry.create () in
  let s = make_skill () in
  let _ = Skill_registry.register r s in
  f r s

(* {1 Pre-flight probe driver.} *)

let probe_pre_flight
    ~(registry : Skill_registry.t) ~(skill : Skill.t)
    ~(arg : Neo_d.value) ~(declared : Refinement.t)
    ~(should_accept : bool) ~(label : string)
  : unit =
  let result =
    Invoke.invoke
      ~registry ~skill ~args:[arg]
      ~slot_refinements:[declared]
      ~slot_names:["arg0"]
      ()
  in
  match result, should_accept with
  | Ok _, true -> ()
  | Ok _, false ->
      Alcotest.failf
        "I-SKL-2b-in [%s] violated: pre-flight accepted an argument \
         whose runtime refinement does not satisfy the declared \
         parameter refinement" label
  | Error (Refinement_violation _), false -> ()
  | Error (Skill_invocation_blocked_by_taint _), false ->
      (* Final-sink + non-template lineage maps to a taint error, not a
         refinement error.  That's also a valid "reject" outcome for
         I-SKL-2b-in's purposes: the under-refined value is blocked. *)
      ()
  | Error (Refinement_violation _), true ->
      Alcotest.failf
        "I-SKL-2b-in [%s] violated: pre-flight rejected a compliant \
         argument with Refinement_violation" label
  | Error other, _ ->
      Alcotest.failf
        "I-SKL-2b-in [%s] violated: unexpected error variant %s"
        label (Neodymem_error.to_string other)

(* {1 Refinement constructors.} *)

let r_top = Refinement.top

let r_sink_final_template =
  { Refinement.top with
    sink = Some { sink_kind = "SQL"; position = "Final" };
    taint_lineage = TL_template { template_kind  = "SQL";
                                  producer_skill = None };
  }

let r_pattern_uuid =
  { Refinement.top with pattern = Some "UUID" }

let r_pattern_email =
  { Refinement.top with pattern = Some "Email" }

let r_enum xs = { Refinement.top with enum = Some xs }

let r_range lo hi = { Refinement.top with range = Some (Int64.of_int lo,
                                                         Int64.of_int hi) }

let r_len lo hi = { Refinement.top with len = Some (lo, hi) }

let r_bottom = Refinement.bottom

(* {1 Value constructors.}  [v_string_with_refinements] strips brand
   per §10.4.1 but preserves sink/pattern/enum/range/len/lineage. *)

let v_str_top s = Neo_d.v_string_plain s

let v_str_with r s = Neo_d.v_string_with_refinements ~s ~refinements:r

let v_int_with r i =
  Neo_d.v_int_with_refinements ~i:(Int64.of_int i) ~refinements:r

(* {1 Per-component scenarios.} *)

let scenario_a_sink_required_no_sink (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_top "x") ~declared:r_sink_final_template
    ~should_accept:false ~label:"A sink_required×no_sink"

let scenario_b_sink_match (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with r_sink_final_template "SELECT 1")
    ~declared:r_sink_final_template
    ~should_accept:true ~label:"B sink_required×sink_match"

let scenario_c_pattern_required_none (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_top "x") ~declared:r_pattern_uuid
    ~should_accept:false ~label:"C pattern_required×no_pattern"

let scenario_d_pattern_match (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with r_pattern_uuid "abc-uuid")
    ~declared:r_pattern_uuid
    ~should_accept:true ~label:"D pattern_match"

let scenario_d2_pattern_mismatch (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with r_pattern_email "user@example.com")
    ~declared:r_pattern_uuid
    ~should_accept:false ~label:"D2 pattern_required×pattern_other"

let scenario_e_enum_disjoint (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with (r_enum ["c"]) "c")
    ~declared:(r_enum ["a"; "b"])
    ~should_accept:false ~label:"E enum_disjoint"

let scenario_f_enum_subset (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with (r_enum ["a"]) "a")
    ~declared:(r_enum ["a"; "b"; "c"])
    ~should_accept:true ~label:"F enum_subset"

let scenario_g_range_wider (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_int_with (r_range (-5) 15) 0)
    ~declared:(r_range 0 10)
    ~should_accept:false ~label:"G range_wider"

let scenario_h_range_subset (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_int_with (r_range 2 8) 5)
    ~declared:(r_range 0 10)
    ~should_accept:true ~label:"H range_subset"

let scenario_i_len_wider (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with (r_len 1 20) "abcdefghij")
    ~declared:(r_len 3 10)
    ~should_accept:false ~label:"I len_wider"

let scenario_j_len_subset (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with (r_len 5 8) "abcdef")
    ~declared:(r_len 3 10)
    ~should_accept:true ~label:"J len_subset"

let scenario_k_bottom_arg (r, s) =
  (* bottom ≤ anything via the [componentwise_subtype] short-circuit. *)
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_with r_bottom "x") ~declared:r_pattern_uuid
    ~should_accept:true ~label:"K bottom_arg"

let scenario_m_top_baseline (r, s) =
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_top "x") ~declared:r_top
    ~should_accept:true ~label:"M top_baseline"

let scenario_n_bottom_expected (r, s) =
  (* Nothing other than bottom itself is below bottom; the
     [if sup.is_bottom then false] short-circuit must fire. *)
  probe_pre_flight ~registry:r ~skill:s
    ~arg:(v_str_top "x") ~declared:r_bottom
    ~should_accept:false ~label:"N top_arg×bottom_expected"

(* {1 Bridge preservation: Final + TL_template → VFragment.}

   Direct probe of [Bridge.of_neo_d_value]: the only refinement the
   substrate→λ-RTool bridge ferries is [sink=Final + TL_template _]
   (introduced as [VFragment]).  A regression that demoted Final-sink
   values to plain VString would silently launder the [<sink=Final>]
   tag away and break I-SKL-3 entry point #8 in the input direction. *)

let scenario_l_final_sink_bridge_preservation () =
  let v = v_str_with r_sink_final_template "SELECT id FROM t" in
  match Bridge.of_neo_d_value v with
  | Ok (Lambda_rtool.Eval.VFragment (sp, "SELECT id FROM t")) ->
      let neo_sp = Bridge.lrt_sink_to_neo_d sp in
      if neo_sp.sink_kind <> "SQL" || neo_sp.position <> "Final" then
        Alcotest.failf
          "I-SKL-2b-in [L] violated: VFragment sink_position drift, \
           got %s[%s]" neo_sp.sink_kind neo_sp.position
  | Ok other ->
      Alcotest.failf
        "I-SKL-2b-in [L] violated: Final+TL_template arg did NOT \
         bridge to VFragment, got %s"
        (Lambda_rtool.string_of_value other)
  | Error e ->
      Alcotest.failf
        "I-SKL-2b-in [L] violated: bridge rejected a compliant \
         Final+TL_template arg: %s" (Bridge.error_to_string e)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    with_registry (fun r s ->
      scenario_a_sink_required_no_sink (r, s);
      scenario_b_sink_match (r, s);
      scenario_c_pattern_required_none (r, s);
      scenario_d_pattern_match (r, s);
      scenario_d2_pattern_mismatch (r, s);
      scenario_e_enum_disjoint (r, s);
      scenario_f_enum_subset (r, s);
      scenario_g_range_wider (r, s);
      scenario_h_range_subset (r, s);
      scenario_i_len_wider (r, s);
      scenario_j_len_subset (r, s);
      scenario_k_bottom_arg (r, s);
      scenario_m_top_baseline (r, s);
      scenario_n_bottom_expected (r, s));
    scenario_l_final_sink_bridge_preservation ())
