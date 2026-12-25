(* I-SKL-2b-out falsifier (NEODYMEM.md:2621, §14.4; combinator output
   refinement bound, substrate side of T8 output direction).

   Adversarial probe: for every λ-RTool combinator the substrate
   evaluates inside a Skill body (`map`, `filter`, `traverse`, `fold`,
   `match`, `if`-narrow), the value emitted at runtime must satisfy
   the declared output refinement [Ry] under
   [Refinement.componentwise_subtype ~sub:R ~sup:Ry].

   The substrate-side check fires in [Bridge.enforce_output_refinement]
   at the [to_neo_d_value] boundary inside [Skill.invoke].  λ-RTool's
   runtime carriers other than [VFragment] bridge back with
   [Refinement.top], so a non-trivial declared output [Ry] makes the
   check load-bearing: it rejects under-tagged values rather than
   letting them escape into a downstream sink.

   The companion I-SKL-4 falsifier already probes the unit-level
   [enforce_output_refinement] over the (expected, actual) matrix.
   This falsifier instead drives the check via [Invoke.invoke] over
   each combinator-bearing body separately, so a regression that
   skipped the check for one combinator branch (e.g. an "optimization"
   that elided the output check after [Map] on the assumption that
   Map's result type is already typed) would surface here but not in
   I-SKL-4.

   Per [[feedback_review_branch_coverage]] every combinator branch is
   probed in both the reject and accept directions.

   The probe matrix:

     A. map_reject       map body, tight Ry → reject (top ≰ Ry)
     B. map_accept       map body, top  Ry → accept (top ≤ top)
     C. filter_reject    filter body, tight Ry → reject
     D. filter_accept    filter body, top  Ry → accept
     E. fold_reject      fold body (Int result), tight range Ry → reject
     F. fold_accept      fold body (Int result), top Ry → accept
     G. traverse_reject  traverse body (Result-wrapped), tight Ry → reject
     H. traverse_accept  traverse body, top Ry → accept
     I. match_reject     match body (String result), tight Ry → reject
     J. match_accept     match body, top Ry → accept
     K. if_reject        if-narrow body (String result), tight Ry → reject
     L. if_accept        if-narrow body, top Ry → accept
     M. proj_reject      row projection body, tight Ry → reject
     N. proj_accept      row projection body, top Ry → accept

   Row projection (M/N) is named explicitly in the §14.4 invariant text
   at NEODYMEM.md:2621; without it the matrix matched the §17.4 row at
   :3502 (which enumerates only 6 combinators) but not the §14.4
   invariant body.

   Detection signal: any scenario that should reject succeeds, or any
   that should accept errors with [Refinement_violation]. *)

open Neodymem_core
open Neodymem_skill
module Invoke = Neodymem_skill.Invoke

(* {1 Test fixtures.} *)

let dl = Lambda_rtool.Syntax.dummy_loc

(* Build a Skill with the given body.  [sig_] is set to [TString];
   λ-RTool types the body independently and the output refinement check
   is driven through the explicit [expected_output_refinement] parameter,
   so [sig_] only needs to be a well-formed ty for [Skill.t] construction. *)
let make_skill_with_body (body : Lambda_rtool.Syntax.term) : Skill.t =
  {
    sid = "01H000000000000000000SKL2BOUT";
    name = "falsifier_i_skl_2b_out";
    sig_ = Lambda_rtool.Syntax.TString;
    body;
    pre = [];
    post = [];
    metadata = Metadata.make ~author:"falsifier" ();
  }

let with_registry (s : Skill.t) (f : Skill_registry.t -> Skill.t -> unit) : unit =
  let r = Skill_registry.create () in
  let _ = Skill_registry.register r s in
  f r s

(* {1 Combinator body constructors.}  Each returns a closed term that
   exercises one combinator and produces a value whose substrate-side
   refinement, after [Bridge.to_neo_d_value], is [Refinement.top]. *)

let id_string : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Lam (dl, "x", TString, Var (dl, "x"))

let always_true : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Lam (dl, "_x", TString,
    Lambda_rtool.Syntax.Bool (dl, true))

(* fold step: acc:int → x:string → acc; ignores x.  curried lam. *)
let fold_step_keep_acc : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Lam (dl, "acc", TInt,
    Lambda_rtool.Syntax.Lam (dl, "_x", TString,
      Var (dl, "acc")))

(* traverse fn: x:string → Result string string; returns Ok x. *)
let traverse_ok : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Lam (dl, "x", TString,
    Lambda_rtool.Syntax.Ok (dl, Var (dl, "x")))

let body_map : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Map (dl, id_string,
    Lambda_rtool.Syntax.Nil (dl, TString))

let body_filter : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Filter (dl, always_true,
    Lambda_rtool.Syntax.Nil (dl, TString))

let body_fold : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Fold (dl,
    fold_step_keep_acc,
    Lambda_rtool.Syntax.Int (dl, 0),
    Lambda_rtool.Syntax.Nil (dl, TString))

(* Traverse returns [Result (List _) _].  Lambda_rtool's typer rejects
   any top-level body whose final type is a [Result] (per skill.md:125 +
   typing.ml:199; "Unhandled Result type ... must pattern match"), so
   the body wraps the traverse in a [Match] that unwraps both branches to
   the same list type.  The boundary check still fires on the final
   bridged value, which is what Traverse produced through its Ok branch.

   The input list is a non-empty Cons so [traverse_ok] actually fires on
   at least one element; an empty list would make Traverse's reducer
   body inert (see [Lambda_rtool.Eval.Traverse] in eval.ml:362-377), and
   a regression in the per-element apply path would not be exercised. *)
let body_traverse : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Match (dl,
    Lambda_rtool.Syntax.Traverse (dl, traverse_ok,
      Lambda_rtool.Syntax.Cons (dl,
        Lambda_rtool.Syntax.String (dl, "x"),
        Lambda_rtool.Syntax.Nil (dl, TString))),
    "v", Var (dl, "v"),
    "e", Lambda_rtool.Syntax.Nil (dl, TString))

(* Row projection per spec NEODYMEM.md:2621 (combinator list explicitly
   includes "row projection").  Body: build a one-field record, project
   the field.  Bridges back as a plain VString → top refinement; the
   reject scenario fires on a tight pattern expected.  Without this
   scenario the original 6-combinator matrix matched the §17.4 row at
   :3502 but not the §14.4 invariant text at :2621. *)
let body_proj : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Proj (dl,
    Lambda_rtool.Syntax.Record (dl,
      [ "x", Lambda_rtool.Syntax.String (dl, "v") ]),
    "x")

let body_match : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.Match (dl,
    Lambda_rtool.Syntax.Ok (dl, Lambda_rtool.Syntax.String (dl, "v")),
    "v", Var (dl, "v"),
    "e", Var (dl, "e"))

let body_if : Lambda_rtool.Syntax.term =
  Lambda_rtool.Syntax.If (dl,
    Lambda_rtool.Syntax.Bool (dl, true),
    Lambda_rtool.Syntax.String (dl, "x"),
    Lambda_rtool.Syntax.String (dl, "y"))

(* {1 Refinement constructors.} *)

let r_top = Refinement.top

(* A tight refinement that no top-refinement value can satisfy.  We use
   pattern=UUID because the runtime bridge produces top, and top.pattern
   = None ≰ Some "UUID" per [Refinement.opt_subtype_eq]. *)
let r_tight_pattern =
  { Refinement.top with pattern = Some "UUID" }

(* Tight range bound for int-returning combinators (fold). *)
let r_tight_range =
  { Refinement.top with range = Some (1L, 100L) }

(* {1 Probe driver.} *)

let probe_combinator
    ~(label : string) ~(body : Lambda_rtool.Syntax.term)
    ~(expected : Refinement.t) ~(should_accept : bool) : unit =
  let s = make_skill_with_body body in
  with_registry s (fun r s ->
    let result =
      Invoke.invoke
        ~registry:r ~skill:s ~args:[]
        ~slot_refinements:[] ~slot_names:[]
        ~expected_output_refinement:expected ()
    in
    match result, should_accept with
    | Ok _, true -> ()
    | Ok _, false ->
        Alcotest.failf
          "I-SKL-2b-out [%s] violated: combinator output passed the \
           substrate boundary with refinement weaker than the declared \
           bound; under-tagged value escaped"
          label
    | Error (Refinement_violation _), false -> ()
    | Error (Refinement_violation _), true ->
        Alcotest.failf
          "I-SKL-2b-out [%s] violated: combinator output rejected by \
           the substrate boundary even though it satisfies the declared \
           bound (over-rejection)"
          label
    | Error other, _ ->
        let detail = match other with
          | Skill_error { reason = SE_reducer_typed_err d; _ } ->
              "SE_reducer_typed_err: " ^ d
          | Skill_error { reason = SE_panic { detail; _ }; _ } ->
              "SE_panic: " ^ detail
          | _ -> Neodymem_error.to_string other
        in
        Alcotest.failf
          "I-SKL-2b-out [%s] violated: unexpected error variant; %s"
          label detail)

(* {1 Per-combinator scenarios.} *)

let scenario_a_map_reject () =
  probe_combinator ~label:"A map_reject"
    ~body:body_map ~expected:r_tight_pattern ~should_accept:false

let scenario_b_map_accept () =
  probe_combinator ~label:"B map_accept"
    ~body:body_map ~expected:r_top ~should_accept:true

let scenario_c_filter_reject () =
  probe_combinator ~label:"C filter_reject"
    ~body:body_filter ~expected:r_tight_pattern ~should_accept:false

let scenario_d_filter_accept () =
  probe_combinator ~label:"D filter_accept"
    ~body:body_filter ~expected:r_top ~should_accept:true

let scenario_e_fold_reject () =
  probe_combinator ~label:"E fold_reject"
    ~body:body_fold ~expected:r_tight_range ~should_accept:false

let scenario_f_fold_accept () =
  probe_combinator ~label:"F fold_accept"
    ~body:body_fold ~expected:r_top ~should_accept:true

let scenario_g_traverse_reject () =
  probe_combinator ~label:"G traverse_reject"
    ~body:body_traverse ~expected:r_tight_pattern ~should_accept:false

let scenario_h_traverse_accept () =
  probe_combinator ~label:"H traverse_accept"
    ~body:body_traverse ~expected:r_top ~should_accept:true

let scenario_i_match_reject () =
  probe_combinator ~label:"I match_reject"
    ~body:body_match ~expected:r_tight_pattern ~should_accept:false

let scenario_j_match_accept () =
  probe_combinator ~label:"J match_accept"
    ~body:body_match ~expected:r_top ~should_accept:true

let scenario_k_if_reject () =
  probe_combinator ~label:"K if_reject"
    ~body:body_if ~expected:r_tight_pattern ~should_accept:false

let scenario_l_if_accept () =
  probe_combinator ~label:"L if_accept"
    ~body:body_if ~expected:r_top ~should_accept:true

let scenario_m_proj_reject () =
  probe_combinator ~label:"M proj_reject"
    ~body:body_proj ~expected:r_tight_pattern ~should_accept:false

let scenario_n_proj_accept () =
  probe_combinator ~label:"N proj_accept"
    ~body:body_proj ~expected:r_top ~should_accept:true

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    scenario_a_map_reject ();
    scenario_b_map_accept ();
    scenario_c_filter_reject ();
    scenario_d_filter_accept ();
    scenario_e_fold_reject ();
    scenario_f_fold_accept ();
    scenario_g_traverse_reject ();
    scenario_h_traverse_accept ();
    scenario_i_match_reject ();
    scenario_j_match_accept ();
    scenario_k_if_reject ();
    scenario_l_if_accept ();
    scenario_m_proj_reject ();
    scenario_n_proj_accept ())
