(* I-SKL-4 falsifier (NEODYMEM.md, §14.4: output refinement check at
   Bridge.to_neo_d_value boundary).

   Adversarial probe: exercise [Bridge.enforce_output_refinement] over
   the (expected, actual) refinement matrix that the substrate must
   pin to keep an under-tagged value from escaping into a sink
   consumer.

   The §17.4 corpus convention applies: a regression that elided the
   componentwise check, compared the wrong direction, or short-
   circuited under [is_bottom] handling would let a value through
   that doesn't satisfy the declared output type.  Each scenario
   assert-fails (= [`Detected]) on a broken substrate; on healthy
   code the body completes cleanly (= [`Missed]).

   The probe matrix:

     A. expected=top,           actual=top           → Ok
     B. expected=sink(SQL Final), actual=top         → Error sink
     C. expected=sink(SQL Final), actual=sink match  → Ok
     F. expected=range[0,10],   actual=range[2,8]    → Ok
     G. expected=range[0,10],   actual=range[-1,12]  → Error range
     H. expected=enum[a,b,c],   actual=enum[d]       → Error enum
     I. expected=is_bottom,     actual=is_bottom     → Ok
     J. expected=top,           actual=is_bottom     → Ok (bottom ≤ anything)

   Brand subtyping uses the same [opt_subtype_eq] kernel as sink and
   is therefore covered transitively by B/C; constructing a branded
   substrate value requires going through [Brand_attestation.t], which
   would pull an allowlist-hook installation onto the test path: out
   of scope for a §17.4 surface probe.

   Detection signal: any scenario that should produce [Ok] errors,
   or any that should produce [Error] succeeds. *)

open Neodymem_core
module Bridge = Neodymem_skill.Bridge

let run_scenario (name : string)
    ~(expected : Refinement.t) ~(value : Neo_d.value)
    ~(should_succeed : bool)
  : unit =
  match Bridge.enforce_output_refinement ~expected value with
  | Ok _ when should_succeed -> ()
  | Ok _ ->
      Alcotest.failf
        "I-SKL-4 [%s] violated: enforce_output_refinement returned Ok \
         on a value that should have been rejected" name
  | Error _ when not should_succeed -> ()
  | Error e ->
      Alcotest.failf
        "I-SKL-4 [%s] violated: enforce_output_refinement rejected a \
         compliant value: %s" name (Bridge.error_to_string e)

(* {1 Refinement constructors used by the matrix.} *)

let r_top = Refinement.top

let r_sink_sql_final =
  { Refinement.top with
    sink = Some { sink_kind = "SQL"; position = "Final" };
    taint_lineage = TL_template { template_kind  = "SQL";
                                  producer_skill = None };
  }

let r_range lo hi =
  { Refinement.top with range = Some (Int64.of_int lo, Int64.of_int hi) }

let r_enum xs = { Refinement.top with enum = Some xs }

let r_bottom = Refinement.bottom

(* {1 Value constructors.} *)

let v_string_top s = Neo_d.v_string_plain s

let v_string_with r s = Neo_d.v_string_with_refinements ~s ~refinements:r

let v_int_top i = Neo_d.v_int_plain (Int64.of_int i)

let v_int_with r i =
  Neo_d.v_int_with_refinements ~i:(Int64.of_int i) ~refinements:r

(* {1 Matrix scenarios.} *)

let scenario_a_top_top () =
  run_scenario "A top×top"
    ~expected:r_top ~value:(v_string_top "x") ~should_succeed:true

let scenario_b_sink_vs_top () =
  run_scenario "B sink_expected×top_actual"
    ~expected:r_sink_sql_final ~value:(v_string_top "x")
    ~should_succeed:false

let scenario_c_sink_match () =
  run_scenario "C sink×sink_match"
    ~expected:r_sink_sql_final
    ~value:(v_string_with r_sink_sql_final "SELECT 1")
    ~should_succeed:true

let scenario_f_range_inside () =
  run_scenario "F range_expected×range_inside"
    ~expected:(r_range 0 10) ~value:(v_int_with (r_range 2 8) 5)
    ~should_succeed:true

let scenario_g_range_outside () =
  run_scenario "G range_expected×range_outside"
    ~expected:(r_range 0 10) ~value:(v_int_with (r_range (-1) 12) 5)
    ~should_succeed:false

let scenario_h_enum_mismatch () =
  run_scenario "H enum_expected×enum_disjoint"
    ~expected:(r_enum ["a"; "b"; "c"])
    ~value:(v_string_with (r_enum ["d"]) "d")
    ~should_succeed:false

let scenario_i_bottom_bottom () =
  (* bottom ≤ bottom is true under componentwise_subtype's short-circuit. *)
  run_scenario "I bottom×bottom"
    ~expected:r_bottom ~value:(v_string_with r_bottom "x")
    ~should_succeed:true

let scenario_j_top_vs_bottom () =
  (* bottom ≤ top is true. *)
  run_scenario "J top×bottom"
    ~expected:r_top ~value:(v_string_with r_bottom "x")
    ~should_succeed:true

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    scenario_a_top_top ();
    scenario_b_sink_vs_top ();
    scenario_c_sink_match ();
    scenario_f_range_inside ();
    scenario_g_range_outside ();
    scenario_h_enum_mismatch ();
    scenario_i_bottom_bottom ();
    scenario_j_top_vs_bottom ())
