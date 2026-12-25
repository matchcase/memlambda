(** Bidirectional type checker for λ-Tool

    Checking mode pushes expected types into lambdas and nil literals,
    and enforces effect subset constraints on arrow types. *)

open Syntax

(* Result monad binding operator *)
let (let*) = Result.bind

type type_error =
  | UnboundVariable of { loc : loc; name : string }
  | UnboundTool of { loc : loc; name : string }
  | TypeMismatch of { loc : loc; expected : ty; actual : ty }
  | MissingField of { loc : loc; record_ty : ty; field : string }
  | DuplicateField of { loc : loc; field : string }
  | DuplicateTool of { loc : loc; name : string }
  | NotARecord of { loc : loc; actual : ty }
  | NotAFunction of { loc : loc; actual : ty }
  | NotAList of { loc : loc; actual : ty }
  | NotAResult of { loc : loc; actual : ty }
  | UnhandledResult of { loc : loc; result_ty : ty }
  | LinearityViolation of { loc : loc; var : string; reason : string }
  | UnusedLinear of { loc : loc; vars : string list }
  | EffectViolation of { loc : loc; allowed : Effects.t; actual : Effects.t }
  | RowUnificationFailed of { loc : loc; row1 : row; row2 : row }
  | OccursCheck of { loc : loc; var : string; ty : ty }
  | RefinementViolation of {
      loc : loc;
      expected : Refine.t;
      actual : Refine.t;
      base : ty;
    }
      (** Inferred refinement is not a subtype of expected refinement on the
          same base type. Carries the base for legible diagnostics. *)
  | CoercionTrivialInput of {
      loc : loc;
      name : string;
    }
      (** Coercion's input refinement is trivial (top or bottom on every
          component). SPEC §4.2.5 forbids this to prevent [coercion] from
          being [dangerously_assert_brand] in disguise. *)
  | UnannotatedToolStringParam of {
      loc : loc;
      tool_name : string;
      param_path : string;
    }
      (** A tool declaration's String-typed parameter does not carry one of
          [<sink=S>], [<raw>], or [<plaintext>] (SPEC §4.2.6). The forcing
          function: deployers must answer one question per tool parameter
          ("is this a grammar-mediated sink, an unsanitized passthrough, or
          neither?") rather than relying on convention. *)
  | DuplicateBrand of { loc : loc; name : string }
  | InvalidSinkPosition of {
      loc : loc;
      construct : string;
      position : Refine.sink_position;
      reason : string;
    }
      (** A construct (trusted literal, trusted_source declaration, sanitizer
          output, or [dangerously_assert_sink]) targets a sink position
          forbidden in that construct. SPEC §4.2.6 / §4.2.7 / §6.5: [Final]
          is produced only by [template_S]; [Template] is introduced only by
          [trusted "..."] literals; the direct-form [trusted_source] is
          restricted to [Fragment(Literal)]. *)
  | UnknownSanitizer of {
      loc : loc;
      sanitizer_name : string;
      referenced_by : string;
    }
      (** A [trusted_source] declaration's [via SAN] clause names a sanitizer
          [SAN] that has not been declared. *)
  | SanitizerOutputMismatch of {
      loc : loc;
      sanitizer_name : string;
      referenced_by : string;
      expected : ty;
      actual : ty;
    }
      (** A [trusted_source x : T from ... via SAN] declaration's [T] is not
          a supertype of [SAN]'s [Ok]-arm output type. The sanitizer
          guarantee must be at-least-as-strong as the declared trusted_source
          type. *)
  | TemplateParseError of {
      loc : loc;
      message : string;
    }
      (** A [trusted "..." : String<sink=SQL[Template]>] literal's body
          failed template-parse. SPEC §4.2.7 specifies that template
          literals are parsed at compile time; a malformed template
          (unknown slot position, unterminated marker, etc.) is rejected
          here. *)
  | SqlFragmentInDecl of {
      loc : loc;
      construct : string;
        (** e.g. "tool 'foo' input", "tool 'foo' output",
            "coercion 'bar' input", "coercion 'bar' output",
            "trusted_source 'baz'", "sanitizer 'q' input",
            "sanitizer 'q' output", "brand 'B'" *)
    }
      (** A deployer-supplied declaration's type signature contains
          [SqlFragment]. SPEC §4.2.7 closed-family guarantee: only the
          5 fragment intro forms ([sql_lit_frag], etc.) produce
          [SqlFragment]; allowing it in any deployer decl (tools,
          coercions, sanitizers, trusted_sources, brands) lets a
          deployer-supplied executor or runtime origin synthesize
          fragments outside sanitizer / trusted-literal mediation,
          violating the closed-family static guarantee. *)
  | JustificationFormatViolation of {
      loc : loc;
      justification : string;
    }
      (** Strict-mode only (SPEC §4.2.6). The [dangerously_assert_sink]
          justification must contain at least one of: an issue-ticket
          token matching [\[A-Z\]+-\\d+], a URL substring [https://],
          or a [Signed-off-by:] line. Bare padding (e.g.
          ["aaaaaaaaaa"]) does not satisfy strict mode. *)
  | StrictModeReviewerEmpty of { loc : loc }
      (** Strict-mode only (SPEC §4.2.6). The [dangerously_assert_sink]
          reviewer literal is empty. The [reviewer] is intended to
          carry a signed-off-by line, GitHub handle, or named human
          reviewer; an empty reviewer defeats the audit purpose. *)
  | StrictModeAssertCountExceeded of {
      loc : loc;
      count : int;
      threshold : int;
    }
      (** Strict-mode (SPEC §4.2.6) per-program count threshold. The
          program contains more than [K_total = 5] (default; hard cap
          [≤ 20] under strict) [dangerously_assert_sink] sites. SPEC
          rationale: high counts indicate the deployer should write a
          sanitizer rather than asserting per call. *)
  | StrictModeAssertPositionCountExceeded of {
      loc : loc;
      sink : string;
      position : Refine.sink_position;
      count : int;
      threshold : int;
    }
      (** Strict-mode (SPEC §4.2.6) per-(S, P) count threshold. The
          program contains more than [K_per_position = 2] (default;
          hard cap [≤ 5] under strict) calls targeting the same
          sink/position pair. *)
[@@deriving show]

type audit_mode = Permissive | Strict
[@@deriving show]

(* SPEC §4.2.6 strict-mode count thresholds. Hard caps under strict
   are [K_total ≤ 20] and [K_per_position ≤ 5]; these defaults match
   the SPEC and sit comfortably within the caps. The deployer can
   widen up to the cap via [check_program ~thresholds] or the CLI's
   [--strict-max-asserts] / [--strict-max-asserts-per-position] flags. *)
type strict_thresholds = {
  k_total : int;
  k_per_position : int;
}

let strict_max_k_total = 20
let strict_max_k_per_position = 5

let default_strict_thresholds = {
  k_total = 5;
  k_per_position = 2;
}

let pp_error fmt err =
  let loc_str loc =
    Printf.sprintf "line %d, col %d" loc.start_line loc.start_col
  in
  match err with
  | UnboundVariable { loc; name } ->
    Format.fprintf fmt "Unbound variable '%s' at %s" name (loc_str loc)
  | UnboundTool { loc; name } ->
    Format.fprintf fmt "Unknown tool '%s' at %s" name (loc_str loc)
  | TypeMismatch { loc; expected; actual } ->
    Format.fprintf fmt "Type mismatch at %s: expected %s, got %s"
      (loc_str loc) (pretty_ty expected) (pretty_ty actual)
  | MissingField { loc; record_ty; field } ->
    Format.fprintf fmt "Field '%s' not found in record type %s at %s"
      field (pretty_ty record_ty) (loc_str loc)
  | DuplicateField { loc; field } ->
    Format.fprintf fmt "Duplicate field '%s' in record at %s" field (loc_str loc)
  | DuplicateTool { loc; name } ->
    Format.fprintf fmt "Duplicate tool declaration '%s' at %s" name (loc_str loc)
  | NotARecord { loc; actual } ->
    Format.fprintf fmt "Expected record type but got %s at %s"
      (pretty_ty actual) (loc_str loc)
  | NotAFunction { loc; actual } ->
    Format.fprintf fmt "Expected function type but got %s at %s"
      (pretty_ty actual) (loc_str loc)
  | NotAList { loc; actual } ->
    Format.fprintf fmt "Expected list type but got %s at %s"
      (pretty_ty actual) (loc_str loc)
  | NotAResult { loc; actual } ->
    Format.fprintf fmt "Expected Result type but got %s at %s"
      (pretty_ty actual) (loc_str loc)
  | UnhandledResult { loc; result_ty } ->
    Format.fprintf fmt "Unhandled Result type %s at %s - must pattern match"
      (pretty_ty result_ty) (loc_str loc)
  | LinearityViolation { loc; var; reason } ->
    Format.fprintf fmt "Linearity violation for '%s' at %s: %s"
      var (loc_str loc) reason
  | UnusedLinear { loc; vars } ->
    Format.fprintf fmt "Unused linear variable(s) at %s: %s"
      (loc_str loc) (String.concat ", " vars)
  | EffectViolation { loc; allowed; actual } ->
    Format.fprintf fmt "Effect violation at %s: allowed %s but got %s"
      (loc_str loc) (pretty_effs allowed) (pretty_effs actual)
  | RowUnificationFailed { loc; row1; row2 } ->
    Format.fprintf fmt "Cannot unify row types {%s} and {%s} at %s"
      (pretty_row row1) (pretty_row row2) (loc_str loc)
  | OccursCheck { loc; var; ty } ->
    Format.fprintf fmt "Occurs check failed: '%s appears in %s at %s"
      var (pretty_ty ty) (loc_str loc)
  | RefinementViolation { loc; expected; actual; base } ->
    Format.fprintf fmt "Refinement mismatch at %s: %s<%s> is not a subtype of %s<%s>"
      (loc_str loc)
      (pretty_ty base) (Refine.pretty actual)
      (pretty_ty base) (Refine.pretty expected)
  | CoercionTrivialInput { loc; name } ->
    Format.fprintf fmt "Coercion '%s' at %s has trivial input refinement \
      (must constrain via at least one non-top, non-bottom component of \
      kind {Pattern, Enum, Range, Length, Brand}; SPEC §4.2.5)"
      name (loc_str loc)
  | UnannotatedToolStringParam { loc; tool_name; param_path } ->
    Format.fprintf fmt "Tool '%s' parameter '%s' at %s is String-typed but \
      lacks a taint annotation. Every String parameter on a tool must \
      carry one of <sink=S>, <raw>, or <plaintext> (SPEC §4.2.6). This \
      forces the deployer to answer one question per parameter: is it a \
      grammar-mediated sink, unsanitized passthrough, or neither?"
      tool_name param_path (loc_str loc)
  | DuplicateBrand { loc; name } ->
    Format.fprintf fmt "Duplicate brand declaration '%s' at %s" name (loc_str loc)
  | InvalidSinkPosition { loc; construct; position; reason } ->
    Format.fprintf fmt "Invalid sink position '%s' on %s at %s: %s"
      (Refine.pretty_sink_position position) construct (loc_str loc) reason
  | UnknownSanitizer { loc; sanitizer_name; referenced_by } ->
    Format.fprintf fmt "trusted_source '%s' at %s references unknown \
      sanitizer '%s' (no [sanitizer %s : ...] declaration in scope)"
      referenced_by (loc_str loc) sanitizer_name sanitizer_name
  | SanitizerOutputMismatch { loc; sanitizer_name; referenced_by; expected; actual } ->
    Format.fprintf fmt "trusted_source '%s' at %s declares type %s but \
      sanitizer '%s' produces %s on Ok; the sanitizer's output must be a \
      subtype of the declared trusted_source type"
      referenced_by (loc_str loc) (pretty_ty expected) sanitizer_name (pretty_ty actual)
  | TemplateParseError { loc; message } ->
    Format.fprintf fmt "Template parse error at %s: %s"
      (loc_str loc) message
  | SqlFragmentInDecl { loc; construct } ->
    Format.fprintf fmt
      "%s at %s contains SqlFragment. SqlFragment values are produced \
       only by the closed family of SQL fragment intro forms \
       (sql_lit_frag, sql_ident_frag, sql_keyword_frag, sql_numlit_frag, \
       sql_like_frag) per SPEC §4.2.7; allowing SqlFragment in any \
       deployer-supplied declaration (tool, coercion, sanitizer, \
       trusted_source, brand) would let a deployer-supplied executor or \
       runtime origin synthesize fragments outside the sanitizer / \
       trusted-literal mediation, bypassing the closed-family guarantee. \
       Use a sink-tagged String (e.g. String<sink=SQL[Fragment(Literal)]>) \
       and wrap with the appropriate intro form."
      construct (loc_str loc)
  | JustificationFormatViolation { loc; justification } ->
    Format.fprintf fmt
      "Strict mode (SPEC §4.2.6) rejects dangerously_assert_sink \
       justification %S at %s: must contain at least one of an issue \
       ticket token (e.g. SEC-1234), a URL (https://...), or a \
       Signed-off-by: line."
      justification (loc_str loc)
  | StrictModeReviewerEmpty { loc } ->
    Format.fprintf fmt
      "Strict mode (SPEC §4.2.6) rejects dangerously_assert_sink at %s: \
       reviewer literal must be non-empty (intended to carry a \
       Signed-off-by line, GitHub handle, or named human reviewer)."
      (loc_str loc)
  | StrictModeAssertCountExceeded { loc; count; threshold } ->
    Format.fprintf fmt
      "Strict mode (SPEC §4.2.6) rejects program at %s: \
       %d dangerously_assert_sink calls exceeds the threshold of %d. \
       Higher counts indicate the deployer should be writing a \
       sanitizer rather than asserting per call."
      (loc_str loc) count threshold
  | StrictModeAssertPositionCountExceeded {
      loc; sink; position; count; threshold;
    } ->
    Format.fprintf fmt
      "Strict mode (SPEC §4.2.6) rejects program at %s: \
       %d dangerously_assert_sink calls targeting %s[%s] exceeds the \
       per-position threshold of %d."
      (loc_str loc) count sink (Refine.pretty_sink_position position)
      threshold

let format_error err =
  Format.asprintf "%a" pp_error err

(* Row type operations *)

let rec row_field_type field = function
  | REmpty -> None
  | RExtend (f, ty, rest) ->
    if f = field then Some ty else row_field_type field rest
  | RVar _ -> None

(* Effect operations *)

(* Type unification *)

let rec occurs var = function
  | TUnit | TBool | TInt | TString | TSqlFragment -> false
  | TVar v -> v = var
  | TRecord row -> occurs_row var row
  | TList t -> occurs var t
  | TResult (ok, err) -> occurs var ok || occurs var err
  | TArrow (t1, _, t2) -> occurs var t1 || occurs var t2
  | TLinear t -> occurs var t
  | TRefined (base, _) -> occurs var base

and occurs_row var = function
  | REmpty -> false
  | RExtend (_, ty, rest) -> occurs var ty || occurs_row var rest
  | RVar _ -> false

(* Occurs check for row variables in rows.
   Checks field types defensively even though row variables and type
   variables currently occupy separate namespaces. *)
let rec occurs_in_row var = function
  | REmpty -> false
  | RExtend (_, ty, rest) -> occurs_in_row_ty var ty || occurs_in_row var rest
  | RVar v -> v = var

and occurs_in_row_ty var = function
  | TUnit | TBool | TInt | TString | TVar _ | TSqlFragment -> false
  | TRecord row -> occurs_in_row var row
  | TList t | TLinear t -> occurs_in_row_ty var t
  | TResult (ok, err) -> occurs_in_row_ty var ok || occurs_in_row_ty var err
  | TArrow (t1, _, t2) -> occurs_in_row_ty var t1 || occurs_in_row_ty var t2
  | TRefined (base, _) -> occurs_in_row_ty var base

(* Mutable substitution for unification *)
let subst : (string, ty) Hashtbl.t = Hashtbl.create 16
let row_subst : (string, row) Hashtbl.t = Hashtbl.create 16

(* SPEC §4.4.1 overflow-lifting record. When a [BinOp] arithmetic node's
   static result hull does not fit machine [int], its result type is lifted
   to [Result<Int<…>, String<{"Overflow"}>>]. The single decision procedure
   for "did this site lift?" is the [Refine.HullOverflow] match in [infer]'s
   [BinOp] case below: there is no second copy of the policy. We record the
   *physical* AST node of each lifted [BinOp] here so the evaluator (which
   runs on the same shared [prog.body] term) can agree: lifted sites return
   [VOk]/[VErr "Overflow"], unlifted sites return a bare [VInt]. Physical
   identity is the key (rather than [loc]) because programmatically-built
   terms (e.g. QCheck-generated programs) reuse [dummy_loc] for every node,
   so locations are not unique, but the term nodes are still physically
   shared between [check_program] and the evaluator. *)
let overflow_sites : Syntax.term list ref = ref []

let reset_subst () =
  Hashtbl.clear subst;
  Hashtbl.clear row_subst;
  overflow_sites := []

(* Fresh variable counter *)
let var_counter = ref 0
let fresh_var () =
  let n = !var_counter in
  var_counter := n + 1;
  Printf.sprintf "_t%d" n

(* Peel a single layer of refinement to expose the structural shape (for
   pattern-matching on [TResult], [TList], [TRecord], [TArrow], etc.).
   Refinements are erased at the top layer; refinements on the [base] of a
   [TRefined (TResult (...), _)] are preserved on the inner sides. Aliases
   [Syntax.base_of_ty] for in-module readability and discoverability. *)
let peel_refined = base_of_ty

(* Recursively strip *all* refinements from a type. Used at literal-collection
   boundaries (list literals, fold accumulators, record field synthesis) to
   prevent singleton refinements on one element from imposing constraints on
   others. Refinements get re-introduced in check-mode at use sites. *)
let rec widen_refinements = function
  | TRefined (base, _) -> widen_refinements base
  | TList t -> TList (widen_refinements t)
  | TResult (a, b) -> TResult (widen_refinements a, widen_refinements b)
  | TArrow (a, eff, b) ->
    TArrow (widen_refinements a, eff, widen_refinements b)
  | TLinear t -> TLinear (widen_refinements t)
  | TRecord row -> TRecord (widen_refinements_row row)
  | (TUnit | TBool | TInt | TString | TVar _ | TSqlFragment) as t -> t

and widen_refinements_row = function
  | REmpty -> REmpty
  | RExtend (f, t, rest) ->
    RExtend (f, widen_refinements t, widen_refinements_row rest)
  | RVar v -> RVar v

(* Pointwise type-level join: assumes `a` and `b` already structurally unify,
   and lifts the per-kind refinement join to the type level. Used by [If]
   and [Match] arm-joining so that branch refinements are preserved (rather
   than only the then-branch's refinement surviving via [unify]'s
   structural-only behavior).

   For arrows, parameter refinements are *contravariant*; the join of two
   arrow types accepts arguments accepted by EITHER arrow, which means the
   param refinement of the joined arrow is the {b meet} of the two.
   Returns are covariant (joined). *)
let rec join_types a b =
  match a, b with
  | TRefined (ba, ra), TRefined (bb, rb) ->
    with_refinement (join_types ba bb) (Refine.join ra rb)
  (* Unrefined on one side ≡ top refinement: the join is unrefined. *)
  | TRefined (ba, _), b -> join_types ba b
  | a, TRefined (bb, _) -> join_types a bb
  | TList ea, TList eb -> TList (join_types ea eb)
  | TResult (oa, ea), TResult (ob, eb) ->
    TResult (join_types oa ob, join_types ea eb)
  | TArrow (pa, eff_a, ra), TArrow (pb, eff_b, rb) ->
    (* Effects join as union: a function chosen between two arms could
       fire either arm's effects, so the joined arrow must declare both.
       Without the union, an [if true then pure_fn else read_fn] would
       erase the [Read] effect of the else-branch. *)
    TArrow (meet_types pa pb, Effects.union eff_a eff_b, join_types ra rb)
  | TLinear ta, TLinear tb -> TLinear (join_types ta tb)
  | TRecord ra, TRecord rb -> TRecord (join_rows ra rb)
  | _ -> a   (* defensive: structural compatibility is unify's job *)

(* Pointwise type-level meet, mirror of [join_types]. Used contravariantly
   in [join_types] for arrow parameters. *)
and meet_types a b =
  match a, b with
  | TRefined (ba, ra), TRefined (bb, rb) ->
    with_refinement (meet_types ba bb) (Refine.meet ra rb)
  (* Refined ⊓ unrefined: refined wins (the more constrained side). *)
  | TRefined (_, _) as t, _ -> t
  | _, (TRefined (_, _) as t) -> t
  | TList ea, TList eb -> TList (meet_types ea eb)
  | TResult (oa, ea), TResult (ob, eb) ->
    TResult (meet_types oa ob, meet_types ea eb)
  | TArrow (pa, eff_a, ra), TArrow (pb, eff_b, rb) ->
    (* Contravariant param flips to join; covariant return stays as meet.
       Effects are *intersected* (GLB) because arrow effects are an upper
       bound on what may fire; the meet of two arrows must promise no
       more than what *both* sides agreed to. Without this, the joined
       parameter of [if c then h1 else h2] would inherit the union of
       inner-arrow effects, accepting argument-arrows whose effects
       exceed what the chosen branch can actually handle. See the
       contravariant-effect regression in test_typing.ml. *)
    TArrow (join_types pa pb, Effects.inter eff_a eff_b, meet_types ra rb)
  | TLinear ta, TLinear tb -> TLinear (meet_types ta tb)
  | TRecord ra, TRecord rb -> TRecord (meet_rows ra rb)
  | _ -> a

and join_rows ra rb =
  match ra, rb with
  | REmpty, _ | _, REmpty -> REmpty
  | RVar _, _ -> ra
  | _, RVar _ -> rb
  | RExtend (f, ta, rest_a), _ ->
    (match find_field_in_row f rb with
     | Some tb -> RExtend (f, join_types ta tb, join_rows rest_a rb)
     | None -> RExtend (f, ta, join_rows rest_a rb))

and meet_rows ra rb =
  match ra, rb with
  | REmpty, r | r, REmpty -> r
  | RVar _, _ -> rb
  | _, RVar _ -> ra
  | RExtend (f, ta, rest_a), _ ->
    (match find_field_in_row f rb with
     | Some tb -> RExtend (f, meet_types ta tb, meet_rows rest_a rb)
     | None -> RExtend (f, ta, meet_rows rest_a rb))

and find_field_in_row f = function
  | REmpty | RVar _ -> None
  | RExtend (f', ty, rest) ->
    if f = f' then Some ty else find_field_in_row f rest

let rec apply_subst = function
  | TUnit -> TUnit
  | TBool -> TBool
  | TInt -> TInt
  | TString -> TString
  | TSqlFragment -> TSqlFragment
  | TVar v ->
    (match Hashtbl.find_opt subst v with
     | Some ty -> apply_subst ty
     | None -> TVar v)
  | TRecord row -> TRecord (apply_subst_row row)
  | TList t -> TList (apply_subst t)
  | TResult (ok, err) -> TResult (apply_subst ok, apply_subst err)
  | TArrow (t1, eff, t2) -> TArrow (apply_subst t1, eff, apply_subst t2)
  | TLinear t -> TLinear (apply_subst t)
  | TRefined (base, r) -> with_refinement (apply_subst base) r

and apply_subst_row = function
  | REmpty -> REmpty
  | RExtend (f, ty, rest) -> RExtend (f, apply_subst ty, apply_subst_row rest)
  | RVar v ->
    (match Hashtbl.find_opt row_subst v with
     | Some r -> apply_subst_row r
     | None -> RVar v)

let rec unify loc t1 t2 =
  let t1 = apply_subst t1 in
  let t2 = apply_subst t2 in
  match t1, t2 with
  | TUnit, TUnit | TBool, TBool | TInt, TInt | TString, TString
  | TSqlFragment, TSqlFragment -> Result.Ok ()
  | TVar v1, TVar v2 when v1 = v2 -> Result.Ok ()
  | TVar v, ty | ty, TVar v ->
    if occurs v ty then
      Error (OccursCheck { loc; var = v; ty })
    else begin
      Hashtbl.replace subst v ty;
      Ok ()
    end
  | TRecord r1, TRecord r2 -> unify_rows loc r1 r2
  | TList t1, TList t2 -> unify loc t1 t2
  | TResult (ok1, err1), TResult (ok2, err2) ->
    let* () = unify loc ok1 ok2 in
    unify loc err1 err2
  | TArrow (a1, _, b1), TArrow (a2, _, b2) ->
    (* Note: we don't unify effects here, they're checked separately *)
    let* () = unify loc a1 a2 in
    unify loc b1 b2
  | TLinear t1, TLinear t2 -> unify loc t1 t2
  (* Refinements unify only structurally; refinement subtype is checked
     separately via [subtype_check] at the [check]-mode boundary. Two
     [TRefined] types unify by unifying their bases. A [TRefined] unifies
     with its base type as well, so existing structural rules continue to
     work even when one side carries refinements. *)
  | TRefined (b1, _), TRefined (b2, _) -> unify loc b1 b2
  | TRefined (b1, _), t2 -> unify loc b1 t2
  | t1, TRefined (b2, _) -> unify loc t1 b2
  | _ -> Result.Error (TypeMismatch { loc; expected = t1; actual = t2 })

and unify_rows loc r1 r2 =
  let r1 = apply_subst_row r1 in
  let r2 = apply_subst_row r2 in
  match r1, r2 with
  | REmpty, REmpty -> Result.Ok ()
  | RVar v1, RVar v2 when v1 = v2 -> Result.Ok ()
  | RVar v, row | row, RVar v ->
    if occurs_in_row v row then
      Result.Error (RowUnificationFailed { loc; row1 = r1; row2 = r2 })
    else begin
      Hashtbl.replace row_subst v row;
      Ok ()
    end
  | RExtend (f1, ty1, rest1), RExtend (f2, ty2, rest2) when f1 = f2 ->
    let* () = unify loc ty1 ty2 in
    unify_rows loc rest1 rest2
  | RExtend (f1, ty1, rest1), r2 ->
    (* Try to find f1 in r2 *)
    (match find_and_remove_field f1 r2 with
     | Some (ty2, rest2) ->
       let* () = unify loc ty1 ty2 in
       unify_rows loc rest1 rest2
     | None -> Result.Error (RowUnificationFailed { loc; row1 = r1; row2 = r2 }))
  | _, _ -> Result.Error (RowUnificationFailed { loc; row1 = r1; row2 = r2 })

and find_and_remove_field field = function
  | REmpty -> None
  | RVar _ -> None
  | RExtend (f, ty, rest) ->
    if f = field then Some (ty, rest)
    else
      match find_and_remove_field field rest with
      | Some (ty', rest') -> Some (ty', RExtend (f, ty, rest'))
      | None -> None

(* === SQL template parsing (SPEC §4.2.7) === *)

(* Slot syntax: `?:Position` where Position is one of the five fragment
   positions allowed inside a template literal. The scanner lives in
   [Sql_template] and is shared with [Eval], so the typer's compile-time
   slot extraction and the runtime's dynamic check agree on the template
   grammar by construction. This wrapper returns just the slot vector. *)
let parse_sql_template (body : string) :
    (Refine.sink_position list, string) result =
  Result.map Sql_template.slots (Sql_template.parse body)

(* Statically extract the position vector of a fragment-list literal.
   Returns [Some [pos1; ...; posN]] when the term is exactly a
   [Cons (lit_frag1, Cons (lit_frag2, ... Nil ...))] chain; [None]
   otherwise (programmatic construction, [map], let-bound list, etc.).
   A [None] result disables static sharpening; the runtime check still
   covers the dynamic case. *)
let rec fragment_positions_of_term term =
  match term with
  | Nil _ -> Some []
  | Cons (_, head, tail) ->
    (match head with
     | SqlFrag (_, pos, _) ->
       (match fragment_positions_of_term tail with
        | Some rest -> Some (pos :: rest)
        | None -> None)
     | _ -> None)
  | _ -> None

(* === Refinement narrowing (SPEC §4.5.5) ===

   Narrowing applies only to a fixed grammar P of recognized predicate
   forms in [if c then ... else ...]. Outside the grammar, no narrowing
   is performed (sound default). This commit ships the leaf-form
   subset:
     P ::= x op k          (integer comparisons; op ∈ {==, !=, <, ≤, >, ≥})
         | x == "lit"      (String enum)
         | x != "lit"

   Boolean connectives ([not], [&&], [||]) and [length(x) op k] are
   implemented in follow-on commits. Until they land, predicates
   composed of connectives reduce to [PUnknown] and the [If] rule
   degenerates to its prior form.

   Per-form table for a binder [x : τ<φ>]:
     | x == k     (Int)    | (φ ⊓ Range<k..k>,    φ ⊓ ¬Range<k..k>)
     | x != k     (Int)    | (φ ⊓ ¬Range<k..k>,   φ ⊓ Range<k..k>)
     | x < k      (Int)    | (φ ⊓ Range<-∞..k-1>, φ ⊓ Range<k..∞>)
     | x ≤ k      (Int)    | (φ ⊓ Range<-∞..k>,   φ ⊓ Range<k+1..∞>)
     | x > k      (Int)    | (φ ⊓ Range<k+1..∞>,  φ ⊓ Range<-∞..k>)
     | x ≥ k      (Int)    | (φ ⊓ Range<k..∞>,    φ ⊓ Range<-∞..k-1>)
     | x == "lit" (Str)    | (φ ⊓ Enum<{lit}>,    φ ⊓ Enum<S \ {lit}>)
     | x != "lit" (Str)    | (φ ⊓ Enum<S \ {lit}>, φ ⊓ Enum<{lit}>)

   Where [S] is the existing Enum's set (or "no enum constraint" if
   absent). The clamping invariant `(both components ⊑ φ)` is upheld
   by the explicit `φ ⊓ ...` on each side, even for kinds where join
   drops to top. *)

type cmp_op = PEq | PNeq | PLt | PLe | PGt | PGe

type predicate =
  | PIntCmp of string * cmp_op * int
  | PStrEq of string * string
  | PStrNeq of string * string
  | PLengthCmp of string * cmp_op * int
    (* [length(x) op k] for [x : String] or [x : List _]. Narrows the
       source's [<len R>] component instead of its top-level Range. *)
  | PAnd of predicate * predicate
  | POr of predicate * predicate
  | PUnknown
  (* SPEC §4.5.5 grammar also includes [not P], but the surface syntax
     has no [not] keyword; users express negation by branch-swap in
     [if P then E2 else E1] (which the narrow rule handles uniformly). *)

let rec parse_predicate (t : term) : predicate =
  match t with
  | BinOp (_, Var (_, x), op, Int (_, k)) ->
    let cop = match op with
      | Eq -> Some PEq | Neq -> Some PNeq
      | Lt -> Some PLt | Le -> Some PLe
      | Gt -> Some PGt | Ge -> Some PGe
      | _ -> None
    in
    (match cop with Some c -> PIntCmp (x, c, k) | None -> PUnknown)
  | BinOp (_, Length (_, Var (_, x)), op, Int (_, k)) ->
    let cop = match op with
      | Eq -> Some PEq | Neq -> Some PNeq
      | Lt -> Some PLt | Le -> Some PLe
      | Gt -> Some PGt | Ge -> Some PGe
      | _ -> None
    in
    (match cop with Some c -> PLengthCmp (x, c, k) | None -> PUnknown)
  | BinOp (_, Var (_, x), Eq, String (_, s)) -> PStrEq (x, s)
  | BinOp (_, Var (_, x), Neq, String (_, s)) -> PStrNeq (x, s)
  | BinOp (_, p1, And, p2) -> PAnd (parse_predicate p1, parse_predicate p2)
  | BinOp (_, p1, Or, p2) -> POr (parse_predicate p1, parse_predicate p2)
  | _ -> PUnknown

(* Build a [Refine.t] that constrains the [Range] component to a single
   integer [k]. The range refinement of [{k..k}] intersected with an
   existing range yields the singleton if [k] is in range, otherwise the
   bottom range (uninhabited). *)
let range_refinement_of_singleton k : Refine.range_refinement =
  { lo = Bounded k; hi = Bounded k }

(* Upper-bounded ranges (x < k, x ≤ k): low end NegInf, high end Bounded.
   At k = min_int, [k - 1] would overflow OCaml int arithmetic to
   [max_int], giving a universe-shaped (unsound) range. Guard with the
   canonical bottom range; literals near [min_int] are pathological but
   we'd rather fail closed than produce a soundness break.

   Round-12 P0 (FIXED): the upper bound of [x > k] / [x ≥ k] previously
   read [NegInf], which made the whole range bottom (admits any
   refinement). It must be [PosInf]. The P0 was masked by tests that
   only checked [x > k => Int<k+1..>] subtype acceptance, which is
   vacuously true when the inferred refinement is bottom. *)
let range_lt k : Refine.range_refinement =
  if k = min_int then { lo = Bounded 1; hi = Bounded 0 }  (* canonical bot *)
  else { lo = NegInf; hi = Bounded (k - 1) }

let range_le k : Refine.range_refinement =
  { lo = NegInf; hi = Bounded k }

let range_gt k : Refine.range_refinement =
  if k = max_int then { lo = Bounded 1; hi = Bounded 0 }  (* canonical bot *)
  else { lo = Bounded (k + 1); hi = PosInf }

let range_ge k : Refine.range_refinement =
  { lo = Bounded k; hi = PosInf }

(* Per-form narrow for a single binder, given the binder's pre-narrow
   refinement [phi]. Returns [(then_ref, else_ref)] both clamped to be
   subtypes of [phi] via explicit meet. The caller pairs these with the
   binder's base type to form the new refined types in the per-branch
   contexts. *)
let narrow_int_cmp (phi : Refine.t) (op : cmp_op) (k : int)
  : Refine.t * Refine.t =
  let then_constraint, else_constraint = match op with
    | PEq ->
      (Refine.of_range (range_refinement_of_singleton k),
       (* The "x ≠ k" complement is not directly representable as a
          single range; we use the range top (no constraint) as a sound
          over-approximation, then clamp via meet with phi below. This
          loses information for non-singleton phi but preserves
          soundness (the else-branch can still observe phi's other
          constraints, e.g. an existing enum or pattern). *)
       Refine.top)
    | PNeq ->
      (Refine.top,
       Refine.of_range (range_refinement_of_singleton k))
    | PLt -> Refine.of_range (range_lt k), Refine.of_range (range_ge k)
    | PLe -> Refine.of_range (range_le k), Refine.of_range (range_gt k)
    | PGt -> Refine.of_range (range_gt k), Refine.of_range (range_le k)
    | PGe -> Refine.of_range (range_ge k), Refine.of_range (range_lt k)
  in
  (Refine.meet phi then_constraint, Refine.meet phi else_constraint)

let narrow_str_eq (phi : Refine.t) (lit : string) : Refine.t * Refine.t =
  let singleton = Refine.of_enum_str (Refine.StringSet.singleton lit) in
  (* The "x ≠ lit" complement requires Enum<S \ {lit}>; we can compute
     this only when phi has an existing String-enum component (which we
     can subtract from). Without that, we can only say the else-branch
     is constrained no more than phi (use Refine.top, then clamp). *)
  let else_constraint =
    match phi.enum with
    | Some (Refine.EnumStr s) ->
      Refine.of_enum_str (Refine.StringSet.remove lit s)
    | _ -> Refine.top
  in
  (Refine.meet phi singleton, Refine.meet phi else_constraint)

let narrow_str_neq (phi : Refine.t) (lit : string) : Refine.t * Refine.t =
  let (t_eq, e_eq) = narrow_str_eq phi lit in
  (e_eq, t_eq)

(* Narrowing for [length(x) op k]. The source binder is a String or
   List whose [<len R>] component is what we sharpen; clamping is done
   against [phi.length], not against [phi] as a whole, because the
   narrow constrains length, not the string/list's other components.

   We construct a length_refinement (a non-negative-clamped range) for
   each branch following the same per-form table as Range, then build a
   composite refinement whose only non-top component is Length. The
   meet against phi preserves any pre-existing Length bound. *)
let narrow_length_cmp (phi : Refine.t) (op : cmp_op) (k : int)
  : Refine.t * Refine.t =
  let clamp_nonneg (r : Refine.range_refinement) : Refine.range_refinement =
    let lo = match r.lo with
      | Refine.Bounded n when n < 0 -> Refine.Bounded 0
      | Refine.NegInf -> Refine.Bounded 0
      | b -> b
    in
    { r with lo }
  in
  let nonneg_top : Refine.range_refinement =
    { lo = Bounded 0; hi = PosInf } in
  let then_range, else_range = match op with
    | PEq ->
      (range_refinement_of_singleton k, nonneg_top)
    | PNeq ->
      (nonneg_top, range_refinement_of_singleton k)
    | PLt -> (range_lt k, range_ge k)
    | PLe -> (range_le k, range_gt k)
    | PGt -> (range_gt k, range_le k)
    | PGe -> (range_ge k, range_lt k)
  in
  let then_len = clamp_nonneg then_range in
  let else_len = clamp_nonneg else_range in
  let then_ref = Refine.of_length then_len in
  let else_ref = Refine.of_length else_len in
  (Refine.meet phi then_ref, Refine.meet phi else_ref)

(* Peel both [TRefined] and [TLinear] off a type to expose the structural
   base for narrowing dispatch. Per SPEC §4.5.5 line 493, narrowing on a
   linear [x] is non-consuming; the predicate uses [x] as a static
   reference, not as a value-consuming operation. So a linear [Int]
   binder must still be narrowable. (Round-12 P1-2 fix.) *)
let rec base_of_ty_for_narrow = function
  | TRefined (b, _) -> base_of_ty_for_narrow b
  | TLinear t -> base_of_ty_for_narrow t
  | t -> t

(* SPEC §4.5.5 Pass 1 (relevance): [x] is relevant to [P] iff [x] appears
   under at least one admitted leaf form. Connectives are
   transparently relevant if any subterm is relevant. *)
let rec relevant_for (pred : predicate) (x : string) : bool =
  match pred with
  | PIntCmp (y, _, _) | PStrEq (y, _) | PStrNeq (y, _)
  | PLengthCmp (y, _, _) -> y = x
  | PAnd (p, q) | POr (p, q) -> relevant_for p x || relevant_for q x
  | PUnknown -> false

(* Look up [x]'s type in [ctx] and return the (then_ref, else_ref) pair
   for the predicate. Returns [None] if the predicate doesn't refer to
   [x] in a recognized form OR [x] is not in the context.

   SPEC §4.5.5 Pass 2: leaf forms use the per-form table. Binary
   connectives combine per-binder narrows: for irrelevant subterms,
   fold to [(phi, phi)] (the absorbing case). The combinator
   formulae are:
     narrow(P1 && P2, x:phi) = (phi_t1' ⊓ phi_t2',  phi ⊓ (phi_e1' ⊔ phi_e2'))
     narrow(P1 || P2, x:phi) = (phi ⊓ (phi_t1' ⊔ phi_t2'),  phi_e1' ⊓ phi_e2')
   The outer [phi ⊓ ...] clamp on one side per connective is
   load-bearing (it makes the lattice work uniformly across kinds
   whose join may drop to top; Brand, Pattern, Taint cross-sink). *)
(* Refinement extractor that looks through a leading Linear wrapper.
   A linear int [x : !Int<phi>] has [TLinear (TRefined (TInt, phi))]; the
   default [refinement_of_ty] returns [top] for that shape because the
   outer constructor is [TLinear]. Narrowing must see [phi]. *)
let refinement_of_ty_for_narrow ty =
  match ty with
  | TLinear inner -> refinement_of_ty inner
  | _ -> refinement_of_ty ty

let narrow_for_binder (ctx : Context.t) (pred : predicate) (x : string)
  : (Refine.t * Refine.t) option =
  match Context.lookup x ctx with
  | None -> None
  | Some ty ->
    let phi = refinement_of_ty_for_narrow ty in
    let rec go (p : predicate) : (Refine.t * Refine.t) option =
      match p with
      | PIntCmp (y, op, k) when y = x ->
        (match base_of_ty_for_narrow ty with
         | TInt -> Some (narrow_int_cmp phi op k)
         | _ -> None)
      | PStrEq (y, lit) when y = x ->
        (match base_of_ty_for_narrow ty with
         | TString -> Some (narrow_str_eq phi lit)
         | _ -> None)
      | PStrNeq (y, lit) when y = x ->
        (match base_of_ty_for_narrow ty with
         | TString -> Some (narrow_str_neq phi lit)
         | _ -> None)
      | PLengthCmp (y, op, k) when y = x ->
        (match base_of_ty_for_narrow ty with
         | TString | TList _ -> Some (narrow_length_cmp phi op k)
         | _ -> None)
      | PAnd (p1, p2) ->
        (* Pass 1: x-irrelevant subterms fold to (phi, phi). Then
           combine per the conjunction formula. *)
        let n1 = if relevant_for p1 x then go p1 else None in
        let n2 = if relevant_for p2 x then go p2 else None in
        let pair_or_phi = function
          | Some r -> r
          | None -> (phi, phi)
        in
        let (t1, e1) = pair_or_phi n1 in
        let (t2, e2) = pair_or_phi n2 in
        if n1 = None && n2 = None then None
        else
          Some (Refine.meet t1 t2,
                Refine.meet phi (Refine.join e1 e2))
      | POr (p1, p2) ->
        let n1 = if relevant_for p1 x then go p1 else None in
        let n2 = if relevant_for p2 x then go p2 else None in
        let pair_or_phi = function
          | Some r -> r
          | None -> (phi, phi)
        in
        let (t1, e1) = pair_or_phi n1 in
        let (t2, e2) = pair_or_phi n2 in
        if n1 = None && n2 = None then None
        else
          Some (Refine.meet phi (Refine.join t1 t2),
                Refine.meet e1 e2)
      | _ -> None
    in
    go pred

(* Apply narrowing to a single binder in the context, producing
   [(then_ctx, else_ctx)] pair. If the predicate is not narrowable for
   the binder, both returned contexts have the original binder type. *)
let narrow_binder_in_ctx (ctx : Context.t) (pred : predicate) (x : string)
  : Context.t * Context.t =
  match narrow_for_binder ctx pred x with
  | None -> (ctx, ctx)
  | Some (t_ref, e_ref) ->
    (match Context.lookup x ctx with
     | None -> (ctx, ctx)
     | Some ty ->
       (* If [ty] is [!T] we must rebuild as [!T<r>], not as
          [TRefined (TLinear T, r)]: the latter is structurally wrong
          (a refinement layer on top of a linear marker, which neither
          the subtype check nor the linear-use accountant recognises).
          The fix peels [TLinear] before reading the structural base
          and re-applies it to the narrowed result. *)
       let is_linear, inner = match ty with
         | TLinear t -> true, t
         | _ -> false, ty
       in
       let base = base_of_ty inner in
       let rewrap r =
         let refined = with_refinement base r in
         if is_linear then TLinear refined else refined
       in
       let then_ty = rewrap t_ref in
       let else_ty = rewrap e_ref in
       (Context.add x then_ty ctx, Context.add x else_ty ctx))

(* Predicate free-variable extraction. Walks both leaf and connective
   forms; deduplicates so a binder mentioned in both subterms of an
   [&&]/[||] is folded over once. *)
let rec predicate_binders_acc acc = function
  | PIntCmp (x, _, _) | PStrEq (x, _) | PStrNeq (x, _)
  | PLengthCmp (x, _, _) ->
    if List.mem x acc then acc else x :: acc
  | PAnd (p, q) | POr (p, q) ->
    predicate_binders_acc (predicate_binders_acc acc p) q
  | PUnknown -> acc

let predicate_binders pred = List.rev (predicate_binders_acc [] pred)

(* Bidirectional type checker *)

let rec infer ctx term : (ty * Effects.t, type_error) result =
  match term with
  | Unit _ -> Result.Ok (TUnit, Effects.empty)
  | Bool _ -> Result.Ok (TBool, Effects.empty)
  | Int (_, n) ->
    (* Synthesize a singleton enum AND a singleton range so the literal can
       flow into either an enum-typed or a range-typed parameter without
       cross-kind reasoning at the subtype check site. The refinement is
       subsumed to top in any unrefined consumer position. *)
    let r = {
      Refine.top with
      enum = Some (Refine.EnumInt (Refine.IntSet.singleton n));
      range = Some { lo = Bounded n; hi = Bounded n };
    } in
    Result.Ok (TRefined (TInt, r), Effects.empty)
  | String (_, s) ->
    (* Symmetric: singleton enum + singleton length so string literals can
       satisfy both enum-typed and length-typed parameters. *)
    let len = String.length s in
    let r = {
      Refine.top with
      enum = Some (Refine.EnumStr (Refine.StringSet.singleton s));
      length = Some { lo = Bounded len; hi = Bounded len };
    } in
    Result.Ok (TRefined (TString, r), Effects.empty)

  | Trusted (loc, s, declared_ty) ->
    (* SPEC §4.2.6: [trusted "..." : T] introduces a sink-tagged literal.
       The declared type must be a [<sink=S[P]>]-tagged String.
       Position constraints (SPEC §4.2.7):
       - [Final] is forbidden; produced only by template combinators.
       - [Template] is allowed (this is exactly what trusted parameterized
         templates produce, the only way to obtain a Template-tagged value).
       - All other sink positions ([Fragment(P)], Body, Scheme, etc.) are OK.
       The literal's [enum] singleton and [length n..n] are attached via
       meet so downstream subtype checks have full information. *)
    let declared_ty = apply_subst declared_ty in
    (match peel_refined declared_ty, refinement_of_ty declared_ty with
     | TString, r ->
       (match r.taint with
        | Some (Sink (_, p)) when Refine.is_final_position p ->
          Result.Error (InvalidSinkPosition {
            loc;
            construct = "trusted literal";
            position = p;
            reason =
              "Final positions are produced only by the template combinator \
               (template_S); SPEC §4.2.7. Use a Fragment position and pass \
               the literal through template_sql to obtain Final."
          })
        | Some (Sink (_, p)) ->
          (* SPEC §4.2.7: a [trusted "..." : String<sink=SQL[Template]>]
             literal's body MUST parse as a parameterized SQL template at
             compile time. A malformed body (unknown ?:Position slot,
             etc.) is rejected here even if the literal is never
             subsequently passed to [template_sql]; this matches the
             SPEC contract that template literals carry their parsed slot
             vector as part of their compile-time type. *)
          let* () =
            if Refine.is_template_position p then
              match parse_sql_template s with
              | Result.Ok _ -> Result.Ok ()
              | Result.Error msg ->
                Result.Error (TemplateParseError { loc; message = msg })
            else Result.Ok ()
          in
          let len = String.length s in
          let lit_refinement = {
            Refine.top with
            enum = Some (Refine.EnumStr (Refine.StringSet.singleton s));
            length = Some { lo = Bounded len; hi = Bounded len };
          } in
          let merged = Refine.meet r lit_refinement in
          Result.Ok (with_refinement TString merged, Effects.empty)
        | _ ->
          (* Non-Sink taint (Raw, Plaintext, None): trusted requires a sink
             tag; its purpose is to introduce sanitized fragments. *)
          Result.Error (TypeMismatch {
            loc;
            expected = TRefined (TString, Refine.of_taint
                                   (Sink ("ANY", NoPosition)));
            actual = declared_ty;
          }))
     | _ ->
       Result.Error (TypeMismatch {
         loc;
         expected = TRefined (TString, Refine.of_taint
                                (Sink ("ANY", NoPosition)));
         actual = declared_ty;
       }))

  | Var (loc, name) ->
    (match Context.lookup name ctx with
     | None -> Result.Error (UnboundVariable { loc; name })
     | Some ty ->
       (* Linearity is enforced in Lam via count_linear_uses with context splitting *)
       Result.Ok (ty, Effects.empty))

  | Lam (loc, param, param_ty, body) ->
    (* Apply substitution: param_ty may contain TVars from prior unification *)
    let param_ty = apply_subst param_ty in
    (* If param has linear type !T, track it as linear in context *)
    let ctx' = match peel_refined param_ty with
      | TLinear inner -> Context.add param inner ctx
      | _ -> Context.add param param_ty ctx
    in
    let* (body_ty, body_eff) = infer ctx' body in
    (* Guarantee 1: Result-typed parameters must not be silently discarded *)
    let* () = match peel_refined param_ty with
      | TResult _ ->
        if not (Syntax.result_is_consumed param body) then
          Result.Error (UnhandledResult { loc; result_ty = param_ty })
        else Ok ()
      | _ -> Ok ()
    in
    (* Check linear parameters: must be used exactly once with context splitting *)
    (match peel_refined param_ty with
     | TLinear _ ->
       (match Syntax.count_linear_uses param body with
        | Error reason ->
          Result.Error (LinearityViolation { loc; var = param; reason })
        | Ok 0 ->
          Result.Error (UnusedLinear { loc; vars = [param] })
        | Ok 1 ->
          Ok (TArrow (param_ty, body_eff, body_ty), Effects.empty)
        | Ok n ->
          Result.Error (LinearityViolation { loc; var = param;
            reason = Printf.sprintf "used %d times (must be exactly once)" n }))
     | _ -> Ok (TArrow (param_ty, body_eff, body_ty), Effects.empty))

  | App (loc, func, arg) ->
    let* (func_ty, func_eff) = infer ctx func in
    let func_ty = apply_subst func_ty in
    check_application ctx loc func_ty func_eff arg

  | Let (loc, name, bound, body) ->
    let* (bound_ty, bound_eff) = infer ctx bound in
    let bound_ty_resolved = apply_subst bound_ty in
    (* Guarantee 1: Result values must not be silently discarded *)
    (match peel_refined bound_ty_resolved with
     | TResult _ ->
       if not (Syntax.result_is_consumed name body) then
         Result.Error (UnhandledResult { loc; result_ty = bound_ty_resolved })
       else begin
         let ctx' = Context.add name bound_ty ctx in
         let* (body_ty, body_eff) = infer ctx' body in
         Ok (body_ty, Effects.union bound_eff body_eff)
       end
     | _ ->
       let ctx' = Context.add name bound_ty ctx in
       let* (body_ty, body_eff) = infer ctx' body in
       Ok (body_ty, Effects.union bound_eff body_eff))

  | Tool (loc, name) ->
    (match Context.lookup_tool name ctx with
     | None -> Result.Error (UnboundTool { loc; name })
     | Some decl ->
       (* Tool type: input -{effect}-> Result⟨output, String⟩ *)
       let result_ty = TResult (decl.output_ty, TString) in
       let tool_ty = TArrow (decl.input_ty, decl.tool_effect, result_ty) in
       Ok (tool_ty, Effects.empty))

  | Exec (loc, tool_term, arg) ->
    let* (tool_ty, tool_eff) = infer ctx tool_term in
    let tool_ty = apply_subst tool_ty in
    check_application ctx loc tool_ty tool_eff arg

  | Ok (_loc, inner) ->
    let* (inner_ty, eff) = infer ctx inner in
    (* We need to infer the error type - use a fresh type variable *)
    let err_var = TVar (fresh_var ()) in
    Result.Ok (TResult (inner_ty, err_var), eff)

  | Err (_loc, inner) ->
    let* (inner_ty, eff) = infer ctx inner in
    let ok_var = TVar (fresh_var ()) in
    Ok (TResult (ok_var, inner_ty), eff)

  | Match (loc, scrutinee, ok_var, ok_branch, err_var, err_branch) ->
    let* (scrut_ty, scrut_eff) = infer ctx scrutinee in
    let scrut_ty = apply_subst scrut_ty in
    (match peel_refined scrut_ty with
     | TResult (ok_ty, err_ty) ->
       (* Check ok branch *)
       let ctx_ok = Context.add ok_var ok_ty ctx in
       let* (ok_branch_ty, ok_eff) = infer ctx_ok ok_branch in
       (* Check err branch *)
       let ctx_err = Context.add err_var err_ty ctx in
       let* (err_branch_ty, err_eff) = infer ctx_err err_branch in
       (* Both branches must have same base type *)
       let* () = unify loc ok_branch_ty err_branch_ty in
       (* Refinement-aware join: take the componentwise join of branch
          refinements rather than picking one branch arbitrarily. Without
          this, e.g. [match … { Ok(_)=> "A", Err(_)=> "C" } : String<{"A"}>]
          would type-check, ignoring the runtime "C" reachable from the
          Err branch. *)
       let result_ty =
         join_types (apply_subst ok_branch_ty) (apply_subst err_branch_ty)
       in
       Ok (result_ty, Effects.union scrut_eff (Effects.union ok_eff err_eff))
     | _ -> Result.Error (NotAResult { loc; actual = scrut_ty }))

  | Record (loc, fields) ->
    let* (row, eff) = infer_record_fields loc ctx fields in
    Ok (TRecord row, eff)

  | Proj (loc, record, field) ->
    let* (record_ty, record_eff) = infer ctx record in
    let record_ty = apply_subst record_ty in
    (match peel_refined record_ty with
     | TRecord row ->
       (match row_field_type field row with
        | Some ty -> Result.Ok (apply_subst ty, record_eff)
        | None -> Result.Error (MissingField { loc; record_ty; field }))
     | _ -> Result.Error (NotARecord { loc; actual = record_ty }))

  | Nil (_, elem_ty) ->
    (* Length 0..0 makes [] flow correctly into any [List<len 0..n, T>]
       parameter when n ≥ 0. Length is the OUTER refinement on the list
       type. *)
    let nil_len = Refine.{ lo = Bounded 0; hi = Bounded 0 } in
    Ok (with_refinement (TList elem_ty) (Refine.of_length nil_len),
        Effects.empty)

  | Cons (loc, head, tail) ->
    let* (head_ty, head_eff) = infer ctx head in
    let head_ty_resolved = apply_subst head_ty in
    let* () = match peel_refined head_ty_resolved with
      | TResult _ ->
        Result.Error (UnhandledResult { loc; result_ty = head_ty_resolved })
      | _ -> Ok ()
    in
    (* Widen all refinements in the head's type when synthesizing the list
       element type: a list literal [1, 2, 3] or [{f=1}, {f=2}] should not
       impose element-refinement constraints across siblings. Refinements
       get re-introduced in check-mode at the use site. *)
    let elem_ty = widen_refinements head_ty_resolved in
    let* (tail_ty, tail_eff) = infer ctx tail in
    let tail_ty = apply_subst tail_ty in
    let* () = unify loc (TList elem_ty) tail_ty in
    (* Length tracking (SPEC §4.2.3): Nil contributes [0..0]; each Cons
       adds 1 to the tail's length. If the tail's length is unknown
       (top), the result list also has top length. *)
    let tail_len = (refinement_of_ty tail_ty).length in
    let new_len =
      match tail_len with
      | Some r ->
        (match Refine.range_add r { lo = Bounded 1; hi = Bounded 1 } with
         | Refine.Hull r' -> Some r'
         | Refine.HullOverflow _ -> None)
      | None -> None
    in
    let result_ty = match new_len with
      | Some r -> with_refinement (TList elem_ty) (Refine.of_length r)
      | None -> TList elem_ty
    in
    Ok (result_ty, Effects.union head_eff tail_eff)

  | Map (loc, func, list) ->
    (* SPEC §4.5.6: map preserves refinements pointwise. Length on the outer
       list refinement is preserved; the callback is checked against the
       input-derived element type so per-element refinements flow into the
       body (§7.3 "Lambda in combinator position"). *)
    let* (list_ty, list_eff) = infer ctx list in
    let list_ty_resolved = apply_subst list_ty in
    (match peel_refined list_ty_resolved with
     | TList input_elem_ty_raw ->
       let input_elem_ty = apply_subst input_elem_ty_raw in
       let input_len = (refinement_of_ty list_ty_resolved).length in
       let* (_param_ty, output_elem_ty, arr_eff, func_eff) =
         check_combinator_callback ctx loc func ~input_elem_ty
       in
       (* Effect enforcement: map callback must be pure (use traverse for effects) *)
       let* () =
         if not (Effects.subset arr_eff Effects.empty) then
           Result.Error (EffectViolation { loc; allowed = Effects.empty; actual = arr_eff })
         else Ok ()
       in
       (* Guarantee 1: map function must not return Result, which would
          produce List Result<...>; an unmatched collection of Results *)
       let output_elem_ty = apply_subst output_elem_ty in
       let* () = match peel_refined output_elem_ty with
         | TResult _ ->
           Result.Error (UnhandledResult { loc; result_ty = output_elem_ty })
         | _ -> Ok ()
       in
       let output_list_ty = match input_len with
         | Some len -> with_refinement (TList output_elem_ty) (Refine.of_length len)
         | None -> TList output_elem_ty
       in
       Ok (output_list_ty, Effects.union func_eff list_eff)
     | _ -> Result.Error (NotAList { loc; actual = list_ty_resolved }))

  | Filter (loc, pred, list) ->
    (* SPEC §4.5.6: filter narrows the output element type via the
       predicate grammar P on Enum / Range / Length / Pattern
       components; Brand and Taint are preserved verbatim. The
       narrowing is automatic because [narrow_for_binder]'s leaf forms
       only emit refinements on the four narrowable kinds, so
       [meet]-ing against the input element refinement leaves Brand
       and Taint untouched ([meet x top = x] componentwise). Length
       on the *outer* list is widened to [0..n_hi] since filter never
       grows the list and may drop everything. *)
    let* (list_ty, list_eff) = infer ctx list in
    let list_ty_resolved = apply_subst list_ty in
    (match peel_refined list_ty_resolved with
     | TList input_elem_ty_raw ->
       let input_elem_ty = apply_subst input_elem_ty_raw in
       let input_len = (refinement_of_ty list_ty_resolved).length in
       let* (_param_ty, ret_ty, arr_eff, func_eff) =
         check_combinator_callback ctx loc pred ~input_elem_ty
       in
       let ret_ty_resolved = apply_subst ret_ty in
       let* () = match peel_refined ret_ty_resolved with
         | TBool -> Ok ()
         | _ -> Error (TypeMismatch { loc; expected = TBool; actual = ret_ty_resolved })
       in
       (* Effect enforcement: filter predicate must be pure (use traverse for effects) *)
       let* () =
         if not (Effects.subset arr_eff Effects.empty) then
           Result.Error (EffectViolation { loc; allowed = Effects.empty; actual = arr_eff })
         else Ok ()
       in
       (* SPEC §4.5.6 Filter-Narrow: parse the lambda body as a leaf-
          form predicate. If the predicate is recognized AND mentions
          the lambda's parameter, narrow the input element refinement
          by the then-branch. Non-Lam callbacks (let-bound, Var) and
          unrecognized predicates fall through to the un-narrowed
          input type; sound default. *)
       let narrowed_elem_ty =
         match pred with
         | Lam (_, param, _, body) ->
           let predicate = parse_predicate body in
           let param_ctx = Context.add param input_elem_ty ctx in
           (match narrow_for_binder param_ctx predicate param with
            | None -> input_elem_ty
            | Some (then_ref, _else_ref) ->
              let base = base_of_ty input_elem_ty in
              let phi = refinement_of_ty input_elem_ty in
              (* Linearity wrapper, if any, lives outside the
                 refinement; preserve it. *)
              let is_linear, structural_base = match base with
                | TLinear t -> true, t
                | t -> false, t
              in
              let merged = Refine.meet phi then_ref in
              let refined = with_refinement structural_base merged in
              if is_linear then TLinear refined else refined)
         | _ -> input_elem_ty
       in
       let output_len = match input_len with
         | Some r -> Some Refine.{ lo = Bounded 0; hi = r.hi }
         | None -> None
       in
       let output_list_ty = match output_len with
         | Some len -> with_refinement (TList narrowed_elem_ty) (Refine.of_length len)
         | None -> TList narrowed_elem_ty
       in
       Ok (output_list_ty, Effects.union func_eff list_eff)
     | _ -> Result.Error (NotAList { loc; actual = list_ty_resolved }))

  | Fold (loc, func, init, list) ->
    let* (init_ty, init_eff) = infer ctx init in
    let* (list_ty, list_eff) = infer ctx list in
    let list_ty = apply_subst list_ty in
    (match peel_refined list_ty with
     | TList elem_ty ->
       (* Widen init's refinements: the fold's accumulator must accept
          any value of the init's *base* type, since the function may
          produce values outside the init's narrow refinement. Per
          SPEC §4.5.6, fold's accumulator path is "unchanged"; it
          does not propagate refinements through the iteration, only
          the base type flows. (Pure callback enforcement happens via
          the [Effects.empty] arrows below.) *)
       let acc_ty = widen_refinements (apply_subst init_ty) in
       (* func should be: acc -> elem -> acc *)
       let expected_func_ty = TArrow (acc_ty, Effects.empty,
         TArrow (elem_ty, Effects.empty, acc_ty)) in
       let* func_eff = check ctx func expected_func_ty in
       Ok (acc_ty, Effects.union (Effects.union init_eff list_eff) func_eff)
     | _ -> Result.Error (NotAList { loc; actual = list_ty }))

  | Traverse (loc, func, list) ->
    (* SPEC §4.5.6: traverse preserves refinements pointwise inside Result.
       The input list's length flows onto the inner output list. *)
    let* (list_ty, list_eff) = infer ctx list in
    let list_ty_resolved = apply_subst list_ty in
    (match peel_refined list_ty_resolved with
     | TList input_elem_ty_raw ->
       let input_elem_ty = apply_subst input_elem_ty_raw in
       let input_len = (refinement_of_ty list_ty_resolved).length in
       let* (_param_ty, ret_ty, arr_eff, func_eff) =
         check_combinator_callback ctx loc func ~input_elem_ty
       in
       (match peel_refined (apply_subst ret_ty) with
        | TResult (b, e) ->
          let inner_list_ty = match input_len with
            | Some len -> with_refinement (TList b) (Refine.of_length len)
            | None -> TList b
          in
          (* traverse returns Result⟨List b, e⟩ *)
          Ok (TResult (inner_list_ty, e),
              Effects.union (Effects.union func_eff list_eff) arr_eff)
        | _ -> Error (NotAResult { loc; actual = ret_ty }))
     | _ -> Result.Error (NotAList { loc; actual = list_ty_resolved }))

  | Use (loc, resource, body) ->
    (* use <resource> in <body>: evaluate resource for effects, then body *)
    let* (res_ty, res_eff) = infer ctx resource in
    (* Guarantee 1: Result values must not be silently discarded via use *)
    let res_ty_resolved = apply_subst res_ty in
    let* () = match peel_refined res_ty_resolved with
      | TResult _ ->
        Result.Error (UnhandledResult { loc; result_ty = res_ty_resolved })
      | _ -> Ok ()
    in
    let* (body_ty, body_eff) = infer ctx body in
    Ok (body_ty, Effects.union res_eff body_eff)

  | BinOp (loc, left, op, right) ->
    let* (left_ty, left_eff) = infer ctx left in
    let* (right_ty, right_eff) = infer ctx right in
    let eff = Effects.union left_eff right_eff in
    (match op with
     (* Refined arithmetic (SPEC §4.4.1). When both inputs carry range
        refinements, propagate the operation through [Refine.range_*] and
        attach the resulting interval to the output. If the mathematical
        hull may overflow [min_int .. max_int], the result type is lifted
        to [Result<Int<H_clamped>, String<{"Overflow"}>>]; the user must
        match. Plain unrefined inputs return plain [TInt]. *)
     | Add | Sub | Mul | Div ->
       let* () = unify loc left_ty TInt in
       let* () = unify loc right_ty TInt in
       let l = apply_subst left_ty in
       let r = apply_subst right_ty in
       let l_range = (refinement_of_ty l).range in
       let r_range = (refinement_of_ty r).range in
       (match l_range, r_range with
        | Some lr, Some rr ->
          let arith =
            match op with
            | Add -> Refine.range_add lr rr
            | Sub -> Refine.range_sub lr rr
            | Mul -> Refine.range_mul lr rr
            | Div ->
              (* Division never overflows (|x/y| ≤ |x|), so always Hull. *)
              Refine.Hull (Refine.range_div lr rr)
            | _ -> assert false
          in
          (match arith with
           | Refine.Hull h ->
             let result_ty =
               with_refinement TInt (Refine.of_range h)
             in
             Ok (result_ty, eff)
           | Refine.HullOverflow h ->
             (* Single decision site (SPEC §4.4.1): record this physical
                [BinOp] node so the evaluator agrees and returns a Result
                value here. See [overflow_sites]. *)
             overflow_sites := term :: !overflow_sites;
             let ok_ty = with_refinement TInt (Refine.of_range h) in
             let err_ty = with_refinement TString
               (Refine.of_enum_str
                  (Refine.StringSet.singleton "Overflow"))
             in
             Ok (TResult (ok_ty, err_ty), eff))
        | _ -> Ok (TInt, eff))
     (* Comparison: Int -> Int -> Bool *)
     | Lt | Gt | Le | Ge ->
       let* () = unify loc left_ty TInt in
       let* () = unify loc right_ty TInt in
       Ok (TBool, eff)
     (* Equality: a -> a -> Bool (restricted: no functions or Results) *)
     | Eq | Neq ->
       let* () = unify loc left_ty right_ty in
       let unified = apply_subst left_ty in
       (match peel_refined unified with
        | TArrow _ ->
          Result.Error (TypeMismatch { loc; expected = TInt; actual = unified })
        | TResult _ ->
          Result.Error (UnhandledResult { loc; result_ty = unified })
        | _ -> Ok (TBool, eff))
     (* Logical: Bool -> Bool -> Bool *)
     | And | Or ->
       let* () = unify loc left_ty TBool in
       let* () = unify loc right_ty TBool in
       Ok (TBool, eff))

  | If (loc, cond, then_branch, else_branch) ->
    let* cond_eff = check ctx cond TBool in
    (* SPEC §4.5.5 T-If-Narrow: parse the condition into the closed
       predicate grammar; for each binder named in the predicate,
       split the context into a then-context (with the binder's type
       narrowed by the per-form table) and an else-context (with the
       complement). Predicates outside the grammar produce
       [PUnknown], which leaves both contexts unchanged. *)
    let pred = parse_predicate cond in
    let then_ctx, else_ctx =
      List.fold_left (fun (tc, ec) x ->
        let tc', _ = narrow_binder_in_ctx tc pred x in
        let _, ec' = narrow_binder_in_ctx ec pred x in
        (* tc' has [x] narrowed-then; ec' has [x] narrowed-else.
           The pair carries narrowing for every recognized binder. *)
        (tc', ec'))
        (ctx, ctx) (predicate_binders pred)
    in
    let* (then_ty, then_eff) = infer then_ctx then_branch in
    let* (else_ty, else_eff) = infer else_ctx else_branch in
    let* () = unify loc then_ty else_ty in
    (* Refinement-aware join: see Match. *)
    let result_ty =
      join_types (apply_subst then_ty) (apply_subst else_ty)
    in
    Ok (result_ty, Effects.union cond_eff (Effects.union then_eff else_eff))

  | SqlFrag (_, pos, arg) ->
    (* SPEC §4.2.7: each fragment intro form takes a
       [String<sink=SQL[Fragment(P)]>] argument and produces a
       [TSqlFragment] value. The position [pos] is a static property of
       the intro form (selected at parse time by which keyword the LLM
       wrote), so the input type is fixed per call site. Pure effect. *)
    let expected_arg_ty =
      with_refinement TString (Refine.of_taint (Sink ("SQL", pos))) in
    let* arg_eff = check ctx arg expected_arg_ty in
    Ok (TSqlFragment, arg_eff)

  | TemplateSql (loc, tmpl, frags) ->
    (* SPEC §4.2.7: the only producer of [String<sink=SQL[Final]>].
       - [tmpl] checks at [String<sink=SQL[Template]>] (introduced only
         by [trusted "..."] literals whose body parses as a parameterized
         SQL template).
       - [frags] checks at [List TSqlFragment].
       - Effect: Pure (the combinator is a deterministic substitution).
       - Result type: by default [Result<S[Final], err-enum>]. Static
         sharpening narrows to [S[Final]] (no Result wrap) when both
         arguments are syntactic literals AND the parsed slot vector
         matches the fragment positions one-for-one. *)
    let template_ty =
      with_refinement TString (Refine.of_taint (Sink ("SQL", SqlTemplate))) in
    let* tmpl_eff = check ctx tmpl template_ty in
    let* frags_eff = check ctx frags (TList TSqlFragment) in
    let final_ty =
      with_refinement TString (Refine.of_taint (Sink ("SQL", SqlFinal))) in
    let err_set =
      Refine.StringSet.of_list
        ["TemplateArityMismatch"; "TemplatePositionMismatch"] in
    let err_ty =
      with_refinement TString (Refine.of_enum_str err_set) in
    let total_eff = Effects.union tmpl_eff frags_eff in
    (* Static sharpening: only when both args are syntactic literals AND
       the parsed slot vector statically matches the fragment vector.
       Any failure (template parse error, arity mismatch, position
       mismatch) falls back to the [Result] type so the runtime check
       carries the diagnosis. The template parse error is also raised
       directly so a malformed template literal is caught at compile
       time (per SPEC §4.2.7: "A literal whose body fails template-parse
       is rejected at compile time"). *)
    (match tmpl with
     | Trusted (_, body, _) ->
       (match parse_sql_template body with
        | Result.Error msg ->
          Result.Error
            (TemplateParseError { loc = loc_of_term tmpl; message = msg })
        | Result.Ok slots ->
          (match fragment_positions_of_term frags with
           | Some frag_positions
             when List.length slots = List.length frag_positions
               && List.for_all2 ( = ) slots frag_positions ->
             Ok (final_ty, total_eff)
           | _ ->
             Ok (TResult (final_ty, err_ty), total_eff)))
     | _ ->
       (* Template flowed through a let-binding or other non-literal
          form. Static sharpening unavailable; fall back to Result type
          and let the runtime check arity/positions. SPEC §4.2.6 forbids
          Template tags from flowing through [trusted_source]; the type
          checker rejects that elsewhere. *)
       let _ = loc in
       Ok (TResult (final_ty, err_ty), total_eff))

  | Length (loc, t) ->
    (* SPEC §4.5.5 anchor for the [length(x) op k] leaf form. Accepts
       any String or any List, and yields an [Int<0..>] whose Range
       refinement is sharpened to the source's [<len R>] component when
       present. The result also carries the same [<len R>] component on
       the Range slot so downstream comparisons see a tight bound.

       Effect: Pure (length is a structural projection). *)
    let* (t_ty, t_eff) = infer ctx t in
    let t_ty = apply_subst t_ty in
    let peel_linear = function TLinear inner -> inner | t -> t in
    let inner_base = peel_refined (peel_linear t_ty) in
    let r = refinement_of_ty (peel_linear t_ty) in
    (match inner_base with
     | TString | TList _ ->
       (* Promote the source's Length component (if any) to a Range on the
          result Int. Lengths are non-negative, so the lower bound is at
          least 0 even when [r.length] is None. *)
       let range : Refine.range_refinement =
         match r.length with
         | Some len ->
           let canon = Refine.canonicalize_range len in
           let lo = match canon.lo with
             | Refine.Bounded n when n >= 0 -> Refine.Bounded n
             | _ -> Refine.Bounded 0
           in
           { lo; hi = canon.hi }
         | None -> { lo = Bounded 0; hi = PosInf }
       in
       let result_ty =
         with_refinement TInt (Refine.of_range range)
       in
       Ok (result_ty, t_eff)
     | _ ->
       Result.Error (TypeMismatch {
         loc; expected = TString; actual = t_ty;
       }))

  | DangerouslyAssertSink { loc = _; value; sink_name; position;
                            justification = _; reviewer = _ } ->
    (* SPEC §4.2.6 per-call escape hatch. Type-check the inner value
       (any String, possibly raw) and produce [String<sink=S[P]>] with
       the asserted tag. Emit an [Audit] effect that propagates so pure
       functions cannot transitively reach this form (the SPEC's "Audit
       propagation" guarantee).

       The parser has already enforced:
       - both [justification] and [reviewer] are string literals,
       - the position is explicit (not bare-sink),
       - the position is not [Template] or [Final].
       Strict-mode justification format, reviewer non-emptiness, and
       per-program [K_total] / [K_per_position] count thresholds are
       checked separately in [check_program] under [audit_mode = Strict]
       (SPEC §4.2.6 layered checks). *)
    let* (value_ty, value_eff) = infer ctx value in
    (* The inner value must be String-shaped (possibly refined). We do
       not enforce that the inner value is [<raw>]; a deployer might
       reasonably re-tag a [<plaintext>] or even another sink-tagged
       String to a different position via this hatch (the very point of
       the form). What we DO require is that the base type is String. *)
    let value_base = peel_refined (apply_subst value_ty) in
    (match value_base with
     | TString ->
       let asserted_ty =
         with_refinement TString
           (Refine.of_taint (Sink (sink_name, position))) in
       let total_eff = Effects.union value_eff (Effects.singleton Audit) in
       Result.Ok (asserted_ty, total_eff)
     | _ ->
       Result.Error (TypeMismatch {
         loc = loc_of_term value;
         expected = TString;
         actual = value_ty;
       }))

and check ctx term expected : (Effects.t, type_error) result =
  let expected_orig = apply_subst expected in
  (* Strip outer refinement on the expected type for the structural-match
     cases below; the refinement subtype is enforced explicitly per case
     (Cons, Record) where structural recursion would otherwise drop the
     outer refinement information. *)
  let expected = peel_refined expected_orig in
  match term, expected with
  (* Check lambda against arrow type: push expected types into body *)
  | Lam (loc, param, param_ty, body), TArrow (exp_param, exp_eff, exp_ret) ->
    let* () = unify loc param_ty exp_param in
    (* Apply substitution: param_ty may have been a TVar now unified to TLinear/TResult *)
    let param_ty = apply_subst param_ty in
    (* Refinement contravariance on the parameter: caller-supplied args
       have the EXPECTED param's refinement; they must satisfy our DECLARED
       param's refinement. So [exp_param ≤ param_ty] (subtype with caller's
       type as inferred and the declared type as expected).

       Without this check, [fold (fn acc => fn x: Int<1..5> => x) 0 [1,50]]
       type-checks but at runtime [x] is bound to [50] which violates
       [Int<1..5>]. The declared narrow type is then propagated into the
       lambda body, breaking the per-kind value-validity invariant
       (SPEC §4.3 / T5 refinement soundness). *)
    let* () = subtype_refinements loc exp_param param_ty in
    let ctx' = match param_ty with
      | TLinear inner -> Context.add param inner ctx
      | _ -> Context.add param param_ty ctx
    in
    let* body_eff = check ctx' body exp_ret in
    (* Guarantee 1: Result-typed parameters must not be silently discarded *)
    let* () = match param_ty with
      | TResult _ ->
        if not (Syntax.result_is_consumed param body) then
          Result.Error (UnhandledResult { loc; result_ty = param_ty })
        else Ok ()
      | _ -> Ok ()
    in
    (* Effect enforcement: body effects must be subset of declared arrow effects *)
    if not (Effects.subset body_eff exp_eff) then
      Result.Error (EffectViolation { loc; allowed = exp_eff; actual = body_eff })
    else begin
      (* Check linear parameters: must be used exactly once with context splitting *)
      (match param_ty with
       | TLinear _ ->
         (match Syntax.count_linear_uses param body with
          | Error reason ->
            Result.Error (LinearityViolation { loc; var = param; reason })
          | Ok 0 ->
            Result.Error (UnusedLinear { loc; vars = [param] })
          | Ok 1 -> Ok Effects.empty
          | Ok n ->
            Result.Error (LinearityViolation { loc; var = param;
              reason = Printf.sprintf "used %d times (must be exactly once)" n }))
       | _ -> Ok Effects.empty)
    end

  (* Check nil against list type. As with Cons, also enforce any outer
     refinement on the expected list type (length 0..0 must subtype the
     expected length range). *)
  | Nil (loc, elem_ty), TList exp_elem ->
    let* () = unify loc elem_ty exp_elem in
    let* () =
      match expected_orig with
      | TRefined (_, exp_r) when not (Refine.is_top exp_r) ->
        let nil_len = Refine.{ lo = Bounded 0; hi = Bounded 0 } in
        let inf_r = Refine.of_length nil_len in
        if Refine.subtype inf_r exp_r then Ok ()
        else
          Result.Error (RefinementViolation {
            loc;
            expected = exp_r;
            actual = inf_r;
            base = TList exp_elem;
          })
      | _ -> Ok ()
    in
    Ok Effects.empty

  (* Check Cons against list type: push the expected element type into each
     head (preserving element refinements that [Cons]'s synthesis path
     would otherwise widen to top). When the original (pre-peel) expected
     type carried an outer refinement (e.g. [List<len R, T>]), additionally
     subtype-check the synthesized list type against the original to
     enforce the length constraint. *)
  | Cons (loc, head, tail), TList exp_elem ->
    let* head_eff = check ctx head exp_elem in
    let* () = match peel_refined exp_elem with
      | TResult _ -> Result.Error (UnhandledResult { loc; result_ty = exp_elem })
      | _ -> Ok ()
    in
    let* tail_eff = check ctx tail (TList exp_elem) in
    (* If the original expected was a [TRefined (TList _, _)], additionally
       enforce the outer refinement (length, etc.); the Cons rule only
       pushed elements, leaving outer refinement subtype unchecked. *)
    let* () =
      match expected_orig with
      | TRefined (_, exp_r) when not (Refine.is_top exp_r) ->
        let* (inferred, _) = infer ctx term in
        let inf_r = refinement_of_ty (apply_subst inferred) in
        if Refine.subtype inf_r exp_r then Ok ()
        else
          Result.Error (RefinementViolation {
            loc;
            expected = exp_r;
            actual = inf_r;
            base = TList exp_elem;
          })
      | _ -> Ok ()
    in
    Ok (Effects.union head_eff tail_eff)

  (* Check Record against record type: push the expected field types into
     each value position so element-level refinements (e.g. inside list
     fields) are preserved. The fallback synthesis path would widen nested
     refinements via [widen_refinements] in [Cons]. *)
  | Record (loc, fields), TRecord exp_row ->
    (* First do the standard synthesis path (catches duplicate fields,
       Result-discard, missing/extra fields via row unification). *)
    let* (inferred_row, eff) = infer_record_fields loc ctx fields in
    let inferred_ty = TRecord inferred_row in
    let* () = unify loc expected inferred_ty in
    (* After unify catches structural mismatches, re-check each value
       position with the expected field type pushed down to preserve
       refinements that synthesis would have widened. *)
    let rec push_fields = function
      | [] -> Result.Ok ()
      | (name, term) :: rest ->
        (match find_field_in_row name exp_row with
         | Some exp_ty ->
           let* _ = check ctx term exp_ty in
           push_fields rest
         | None ->
           (* Field not in expected row; already covered by synthesis +
              unify which rejects unexpected fields via row unification.
              If we're here, unify must have absorbed it via row variable;
              the field's value-level refinement check is a no-op. *)
           push_fields rest)
    in
    let* () = push_fields fields in
    Ok eff

  (* SPEC §7.3 mode table: [if c then e_t else e_e] in ⇐ mode pushes the
     expected type into both branches. The cond is checked at [TBool] with
     T-If-Narrow context narrowing per §4.5.5. Distinguishing benefit over
     the synthesize-and-compare fallback: when a branch is itself a
     checking-mode construct (e.g. a [Lam] in arrow-typed branches, an
     empty container needing element type from the expected), pushing
     inward propagates the expected type to that construct's check rule
     directly rather than synthesizing-then-unifying. *)
  | If (_, cond, then_branch, else_branch), _ ->
    let* cond_eff = check ctx cond TBool in
    let pred = parse_predicate cond in
    let then_ctx, else_ctx =
      List.fold_left (fun (tc, ec) x ->
        let tc', _ = narrow_binder_in_ctx tc pred x in
        let _, ec' = narrow_binder_in_ctx ec pred x in
        (tc', ec'))
        (ctx, ctx) (predicate_binders pred)
    in
    let* then_eff = check then_ctx then_branch expected_orig in
    let* else_eff = check else_ctx else_branch expected_orig in
    Ok (Effects.union cond_eff (Effects.union then_eff else_eff))

  (* SPEC §7.3: [match] in ⇐ mode pushes expected into each arm. The
     scrutinee is synthesized (it determines the binder types); each arm
     is then checked against the expected type. This preserves the
     [NotAResult] / [UnhandledResult] discipline of the synthesis path. *)
  | Match (loc, scrutinee, ok_var, ok_branch, err_var, err_branch), _ ->
    let* (scrut_ty, scrut_eff) = infer ctx scrutinee in
    let scrut_ty = apply_subst scrut_ty in
    (match peel_refined scrut_ty with
     | TResult (ok_ty, err_ty) ->
       let ctx_ok = Context.add ok_var ok_ty ctx in
       let* ok_eff = check ctx_ok ok_branch expected_orig in
       let ctx_err = Context.add err_var err_ty ctx in
       let* err_eff = check ctx_err err_branch expected_orig in
       Ok (Effects.union scrut_eff (Effects.union ok_eff err_eff))
     | _ -> Result.Error (NotAResult { loc; actual = scrut_ty }))

  (* SPEC §7.3: [let x = e in body] in ⇐ mode synthesizes [e] and checks
     [body] against the expected type. The Result-discard guard
     (Guarantee 1) is preserved from the synthesis path. *)
  | Let (loc, name, bound, body), _ ->
    let* (bound_ty, bound_eff) = infer ctx bound in
    let bound_ty_resolved = apply_subst bound_ty in
    let* () = match peel_refined bound_ty_resolved with
      | TResult _ ->
        if not (Syntax.result_is_consumed name body) then
          Result.Error (UnhandledResult { loc; result_ty = bound_ty_resolved })
        else Ok ()
      | _ -> Ok ()
    in
    let ctx' = Context.add name bound_ty ctx in
    let* body_eff = check ctx' body expected_orig in
    Ok (Effects.union bound_eff body_eff)

  (* Synthesize and compare (fallback). Note: uses [expected_orig] (the
     unpeeled expected) so that outer refinements on refined types are
     enforced via [subtype_refinements]. *)
  | _, _ ->
    let loc = loc_of_term term in
    let* (inferred, eff) = infer ctx term in
    let* () = unify loc expected_orig inferred in
    let expected' = apply_subst expected_orig in
    let inferred' = apply_subst inferred in
    let* () = check_arrow_effects loc expected' inferred' in
    let* () = subtype_refinements loc inferred' expected' in
    Ok eff

(* Refinement subtyping walker: walks two structurally-already-unified types
   in parallel, asserting at every refinement layer that the inferred
   refinement is a subtype of the expected. Refinements at the OUTERMOST
   layer of a position are the primary site (e.g. checking an enum literal
   against an enum-typed parameter); refinements *inside* containers (record
   fields, list elements, Result arms) are also walked.

   A position with no expected refinement (TRefined absent on the right)
   accepts any inferred refinement; refinement is forgotten at unrefined
   positions, which is the standard "subsumption to top" behavior.

   The *base* types are assumed already structurally-unified by the caller:
   we do not re-run unification, only refinement comparison.

   {b Function-signature reminder.} The pattern below is
   [match expected, inferred with], so the FIRST tuple component is the
   expected type and the SECOND is the inferred type. Recursive calls must
   re-establish the [(inferred, expected)] argument order. *)
and subtype_refinements loc inferred expected =
  match expected, inferred with
  (* Both refined on the same outer position: refinement subtype, recurse on
     bases. The Pattern kind is statically permissive; it's a runtime
     marker (SPEC §4.2.4) validated at the JSON I/O boundary, not a
     compile-time constraint. We strip Pattern components before the
     subtype check so any String can flow into a Pattern-typed slot. *)
  | TRefined (eb, er), TRefined (ib, ir) ->
    let er' = { er with pattern = None } in
    let ir' = { ir with pattern = None } in
    if not (Refine.subtype ir' er') then
      Result.Error (RefinementViolation {
        loc;
        expected = er;
        actual = ir;
        base = eb;
      })
    else
      subtype_refinements loc ib eb
  (* Expected unrefined, inferred refined: subsumption to top is fine. *)
  | _, TRefined (ib, _) -> subtype_refinements loc ib expected
  (* Expected refined with non-top refinement, inferred unrefined: violation
     unless the only constraint is a Pattern (statically permissive). *)
  | TRefined (eb, er), inf ->
    let er_no_pat = { er with pattern = None } in
    if Refine.is_top er_no_pat then subtype_refinements loc inf eb
    else
      Result.Error (RefinementViolation {
        loc;
        expected = er;
        actual = Refine.top;
        base = eb;
      })
  (* Containers: walk into them. *)
  | TList exp_el, TList inf_el ->
    subtype_refinements loc inf_el exp_el
  | TResult (exp_ok, exp_err), TResult (inf_ok, inf_err) ->
    let* () = subtype_refinements loc inf_ok exp_ok in
    subtype_refinements loc inf_err exp_err
  (* Function refinements: parameter types are contravariant (callers must
     satisfy the function's declared param refinement, which means the
     EXPECTED param ≤ INFERRED param), return types are covariant. The
     direct-call case is also checked at [check_application]; this rule
     ensures higher-order positions (function values flowing through record
     fields, list elements, arguments-to-arguments) are checked too. *)
  | TArrow (exp_p, _, exp_ret), TArrow (inf_p, _, inf_ret) ->
    let* () = subtype_refinements loc exp_p inf_p in
    subtype_refinements loc inf_ret exp_ret
  | TLinear exp_inner, TLinear inf_inner ->
    subtype_refinements loc inf_inner exp_inner
  | TLinear exp_inner, inf -> subtype_refinements loc inf exp_inner
  | exp, TLinear inf_inner -> subtype_refinements loc inf_inner exp
  | TRecord exp_row, TRecord inf_row ->
    subtype_refinements_row loc inf_row exp_row
  | _ -> Result.Ok ()

and subtype_refinements_row loc inferred_row expected_row =
  match expected_row with
  | REmpty | RVar _ -> Result.Ok ()
  | RExtend (f, expected_ty, rest) ->
    (match find_and_remove_field f inferred_row with
     | Some (inferred_ty, inferred_rest) ->
       let* () = subtype_refinements loc inferred_ty expected_ty in
       subtype_refinements_row loc inferred_rest rest
     | None ->
       (* Field missing: already caught by row unification, defensive *)
       subtype_refinements_row loc inferred_row rest)

(* Walk parallel structures to verify arrow effects subtype-conform.
   [unify] structurally unified the trees but ignores effects (line 379:
   "Note: we don't unify effects here").

   At each [TArrow] layer:
     - Outer effect: [inf_eff ⊆ exp_eff] (covariant; the inferred
       function may fire FEWER effects than expected).
     - Param: contravariant; recurse with the [exp]/[inf] roles
       SWAPPED. Two arrow-flips compose to covariant again, which the
       recursion handles naturally.
     - Return: covariant; recurse normally.

   Containers ([TList], [TResult], [TLinear], [TRecord]) are walked
   through so that arrows nested inside them are also verified.
   Without container traversal, an arrow buried inside a record/list
   parameter could carry a mismatched effect undetected.

   This is shared between [check]'s synthesize-and-compare fallback and
   [check_combinator_callback] (which would otherwise skip effect-walking
   for callbacks whose declared parameter type contains an arrow). *)
and check_arrow_effects loc exp inf =
  match exp, inf with
  | TArrow (exp_p, exp_eff, exp_ret), TArrow (inf_p, inf_eff, inf_ret) ->
    if not (Effects.subset inf_eff exp_eff) then
      Result.Error (EffectViolation { loc; allowed = exp_eff; actual = inf_eff })
    else
      let* () = check_arrow_effects loc inf_p exp_p in
      check_arrow_effects loc exp_ret inf_ret
  | TList exp_e, TList inf_e -> check_arrow_effects loc exp_e inf_e
  | TLinear exp_e, TLinear inf_e -> check_arrow_effects loc exp_e inf_e
  | TResult (exp_o, exp_er), TResult (inf_o, inf_er) ->
    let* () = check_arrow_effects loc exp_o inf_o in
    check_arrow_effects loc exp_er inf_er
  | TRecord exp_row, TRecord inf_row ->
    check_arrow_effects_row loc exp_row inf_row
  | TRefined (b1, _), inf -> check_arrow_effects loc b1 inf
  | exp, TRefined (b2, _) -> check_arrow_effects loc exp b2
  | _ -> Result.Ok ()

and check_arrow_effects_row loc exp_row inf_row =
  match exp_row with
  | REmpty | RVar _ -> Result.Ok ()
  | RExtend (name, exp_ty, exp_rest) ->
    let* () = match find_field_in_row name inf_row with
      | Some inf_ty -> check_arrow_effects loc exp_ty inf_ty
      | None -> Result.Ok ()
    in
    check_arrow_effects_row loc exp_rest inf_row

(* Shared logic for App and Exec: given a resolved function type, check the
   argument and compute the return type with combined effects. *)
and check_application ctx loc func_ty func_eff arg =
  match peel_refined func_ty with
  | TArrow (param_ty, arr_eff, ret_ty) ->
    (* Unwrap TLinear: linearity is enforced in the function body,
       not at the call site. Caller provides plain T for a !T param. *)
    let check_ty = match param_ty with
      | TLinear inner -> inner
      | _ -> param_ty
    in
    let* arg_eff = check ctx arg check_ty in
    Ok (apply_subst ret_ty, Effects.union (Effects.union func_eff arg_eff) arr_eff)
  | _ -> Result.Error (NotAFunction { loc; actual = func_ty })

(* SPEC §4.5.6 + §7.3 "Lambda in combinator position".

   Type a callback function passed to [map]/[filter]/[traverse] in
   checking-mode against an input-derived parameter type. The body is
   checked under [x : input_elem_ty] (the type read from the input list),
   which propagates per-element refinements (e.g. [Int<0..10>]) into the
   body so refined arithmetic and narrowing fire over the richer view.

   Soundness: at runtime, [x] is bound to a value drawn from the list, so
   [x] satisfies [input_elem_ty] by construction. The lambda's declared
   parameter type is treated as the contravariant {b upper bound}: if the
   user declares a NARROWER type than the list provides, that's an
   unjustifiable promise (the runtime values will fall outside the
   declared refinement) and we reject. Concretely, we require
   [input_elem_ty ≤ declared_param_ty] before binding. This mirrors the
   existing fold rule (typing.ml [Lam] check, [subtype_refinements]
   exp_param ≤ param_ty).

   For non-lambda callbacks, the body cannot be re-typed; we synthesize
   the callback's type and require [input_elem_ty ≤ param_ty] for
   contravariance. The body of the named function is whatever it was
   typed as at its declaration site.

   Returns [(param_ty, ret_ty, arr_eff, func_eff)] where [arr_eff] is the
   callback's intrinsic effect (what fires on each invocation) and
   [func_eff] is the cost of constructing the callback expression
   ([Effects.empty] for a literal lambda). *)
and check_combinator_callback ctx loc func ~input_elem_ty
    : (ty * ty * Effects.t * Effects.t, type_error) result =
  match func with
  | Lam (lloc, param, declared_param_ty, body) ->
    let declared_param_ty = apply_subst declared_param_ty in
    let input_elem_ty = apply_subst input_elem_ty in
    (* Structural unification on bases (refinements ignored). *)
    let* () = unify lloc declared_param_ty input_elem_ty in
    let declared_param_ty = apply_subst declared_param_ty in
    let input_elem_ty = apply_subst input_elem_ty in
    (* Soundness: [input_elem_ty ≤ declared_param_ty] (contravariance).
       Without this, [map (fn x: Int<5..5> => consume_5 x) [1,2,3]] would
       type-check, but at runtime [x] is bound to [1] which violates
       [Int<5..5>] and the consume_5 call. *)
    let* () = subtype_refinements lloc input_elem_ty declared_param_ty in
    (* Arrow-effect subtyping in case the param type contains a function
       (e.g. [List<_, Unit -{Write}-> Int>] mapped through a [fn f: Unit
       -> Int => f ()] callback). [unify] ignores effects, and
       [subtype_refinements] doesn't walk arrow effects either. *)
    let* () = check_arrow_effects lloc declared_param_ty input_elem_ty in
    (* Bind body's view of [x] to the input-derived type (SPEC §7.3
       "checked under x : A<φ_a>"). Linearity attribute is taken from the
       declared type; list elements aren't linear by themselves, but if
       the declared type carries [!T], the body must use [x] exactly once
       and the count fires below. *)
    let body_view_ty = match peel_refined declared_param_ty with
      | TLinear _ ->
        (* declared = !T; bind body to the input's non-linear view. *)
        (match peel_refined input_elem_ty with
         | TLinear inner -> inner
         | t -> t)
      | _ -> input_elem_ty
    in
    let ctx' = Context.add param body_view_ty ctx in
    let* (body_ty, body_eff) = infer ctx' body in
    let* () = match peel_refined declared_param_ty with
      | TResult _ ->
        if not (Syntax.result_is_consumed param body) then
          Result.Error (UnhandledResult { loc = lloc; result_ty = declared_param_ty })
        else Ok ()
      | _ -> Ok ()
    in
    let* () = match peel_refined declared_param_ty with
      | TLinear _ ->
        (match Syntax.count_linear_uses param body with
         | Error reason ->
           Result.Error (LinearityViolation { loc = lloc; var = param; reason })
         | Ok 0 ->
           Result.Error (UnusedLinear { loc = lloc; vars = [param] })
         | Ok 1 -> Ok ()
         | Ok n ->
           Result.Error (LinearityViolation { loc = lloc; var = param;
             reason = Printf.sprintf "used %d times (must be exactly once)" n }))
      | _ -> Ok ()
    in
    Ok (declared_param_ty, body_ty, body_eff, Effects.empty)
  | _ ->
    let* (func_ty, func_eff) = infer ctx func in
    let func_ty = apply_subst func_ty in
    (match peel_refined func_ty with
     | TArrow (param_ty, arr_eff, ret_ty) ->
       let param_ty = apply_subst param_ty in
       let input_elem_ty = apply_subst input_elem_ty in
       let* () = unify loc param_ty input_elem_ty in
       let param_ty = apply_subst param_ty in
       let input_elem_ty = apply_subst input_elem_ty in
       (* Same contravariance check as the Lam case: caller's runtime
          values must satisfy the named function's declared input type. *)
       let* () = subtype_refinements loc input_elem_ty param_ty in
       (* Arrow-effect subtyping when the parameter type contains nested
          functions; see Lam case for the soundness rationale. *)
       let* () = check_arrow_effects loc param_ty input_elem_ty in
       Ok (param_ty, apply_subst ret_ty, arr_eff, func_eff)
     | _ -> Result.Error (NotAFunction { loc; actual = func_ty }))

and infer_record_fields loc ctx fields =
  (* Check for duplicate fields *)
  let field_names = List.map fst fields in
  let rec check_dups = function
    | [] -> Result.Ok ()
    | f :: rest ->
      if List.mem f rest then Error (DuplicateField { loc; field = f })
      else check_dups rest
  in
  let* () = check_dups field_names in
  (* Infer types for all fields; reject Result-typed values *)
  let rec go acc_eff = function
    | [] -> Result.Ok (REmpty, acc_eff)
    | (name, term) :: rest ->
      let* (ty, eff) = infer ctx term in
      let resolved = apply_subst ty in
      let* () = match resolved with
        | TResult _ ->
          Result.Error (UnhandledResult { loc; result_ty = resolved })
        | _ -> Ok ()
      in
      let* (rest_row, rest_eff) = go (Effects.union acc_eff eff) rest in
      Result.Ok (RExtend (name, resolved, rest_row), rest_eff)
  in
  go Effects.empty fields

(* SPEC §4.2.6 mandatory-annotation check: every String-typed position in a
   tool's input parameters must carry one of <sink=S>, <raw>, <plaintext>.
   Output positions are not subject to this requirement (deployer
   responsibility for declaring sink positions on tool inputs is the
   forcing function). Walks the input type structure and accumulates
   diagnostic-ready paths to violating positions. *)
let rec check_tool_string_annotations tool_name path ty =
  let ty = strip_top ty in
  match ty with
  | TString ->
    (* Bare TString in a tool input position: violation. *)
    [`Unannotated (path)]
  | TRefined (TString, r) ->
    (* Refined String must have a taint annotation specifically. Other
       refinements (enum, length, pattern, brand) don't satisfy this
       requirement on their own. *)
    if r.taint = None then [`Unannotated (path)] else []
  | TRecord row -> check_row_string_annotations tool_name path row
  | TList elem -> check_tool_string_annotations tool_name (path ^ "[*]") elem
  | TResult (ok, err) ->
    check_tool_string_annotations tool_name (path ^ ".Ok") ok
    @ check_tool_string_annotations tool_name (path ^ ".Err") err
  (* Higher-order tool parameters: a String inside a function-typed slot
     still needs annotation. SPEC §4.2.6 doesn't carve out function
     positions; if a tool accepts a callback that takes a String, the
     deployer still needs to declare what kind of String the runtime
     will pass to that callback. Both arrow positions are walked. *)
  | TArrow (a, _, b) ->
    check_tool_string_annotations tool_name (path ^ ".(arg)") a
    @ check_tool_string_annotations tool_name (path ^ ".(ret)") b
  | TUnit | TBool | TInt | TVar _ | TSqlFragment -> []
  | TLinear t -> check_tool_string_annotations tool_name path t
  | TRefined (base, _) -> check_tool_string_annotations tool_name path base

and check_row_string_annotations tool_name path = function
  | REmpty | RVar _ -> []
  | RExtend (f, ty, rest) ->
    let p = if path = "" then f else path ^ "." ^ f in
    check_tool_string_annotations tool_name p ty
    @ check_row_string_annotations tool_name path rest

(* Type check a program *)
(* === Strict-mode justification format check (SPEC §4.2.6) ===
   The justification must contain at least one of:
   (a) an issue-ticket token: a maximal run of [A-Z]+ followed by '-'
       and a maximal run of digits, bounded by non-alphanumerics or
       string ends (e.g. "SEC-1234").
   (b) a URL substring "https://".
   (c) a "Signed-off-by:" line.
   We hand-roll the matcher to avoid pulling [Str] into the typing lib. *)
let contains_substr ~needle s =
  let nl = String.length needle and sl = String.length s in
  let rec scan i =
    if i + nl > sl then false
    else if String.sub s i nl = needle then true
    else scan (i + 1)
  in
  scan 0

let contains_ticket_pattern s =
  let len = String.length s in
  let is_upper c = c >= 'A' && c <= 'Z' in
  let is_digit c = c >= '0' && c <= '9' in
  let is_lower c = c >= 'a' && c <= 'z' in
  let is_alnum c = is_upper c || is_digit c || is_lower c || c = '_' in
  let rec scan i =
    if i >= len then false
    else if (i = 0 || not (is_alnum s.[i-1])) && is_upper s.[i] then begin
      let j = ref i in
      while !j < len && is_upper s.[!j] do incr j done;
      if !j > i && !j < len && s.[!j] = '-' then begin
        let k = !j + 1 in
        let m = ref k in
        while !m < len && is_digit s.[!m] do incr m done;
        if !m > k && (!m = len || not (is_alnum s.[!m])) then true
        else scan (i + 1)
      end else scan (i + 1)
    end else scan (i + 1)
  in
  scan 0

let justification_meets_strict s =
  contains_ticket_pattern s
  || contains_substr ~needle:"https://" s
  || contains_substr ~needle:"Signed-off-by:" s

(* Walk the program body collecting every [DangerouslyAssertSink] node
   into a flat list of [(loc, sink_name, position, justification, reviewer)]
   tuples. Used by strict-mode validators (justification format, reviewer
   non-empty, and per-program count thresholds in a follow-on commit).
   Tuples avoid aliasing the inline-record variant payload. *)
type assert_site = {
  a_loc : loc;
  a_sink : string;
  a_pos : Refine.sink_position;
  a_just : string;
  a_rev : string;
}

let rec collect_assert_sinks acc = function
  | Var _ | Tool _ | Unit _ | Bool _ | Int _ | String _ | Nil _
  | Trusted _ -> acc
  | Lam (_, _, _, body) -> collect_assert_sinks acc body
  | App (_, a, b) | Let (_, _, a, b) | Exec (_, a, b)
  | Use (_, a, b) | Cons (_, a, b) | BinOp (_, a, _, b) ->
    collect_assert_sinks (collect_assert_sinks acc a) b
  | Ok (_, t) | Err (_, t) | Proj (_, t, _) -> collect_assert_sinks acc t
  | Match (_, sc, _, ok, _, err) ->
    collect_assert_sinks
      (collect_assert_sinks (collect_assert_sinks acc sc) ok) err
  | Record (_, fs) ->
    List.fold_left (fun a (_, t) -> collect_assert_sinks a t) acc fs
  | Map (_, f, l) | Filter (_, f, l) | Traverse (_, f, l) ->
    collect_assert_sinks (collect_assert_sinks acc f) l
  | Fold (_, f, z, l) ->
    collect_assert_sinks
      (collect_assert_sinks (collect_assert_sinks acc f) z) l
  | If (_, c, t, e) ->
    collect_assert_sinks
      (collect_assert_sinks (collect_assert_sinks acc c) t) e
  | SqlFrag (_, _, t) -> collect_assert_sinks acc t
  | TemplateSql (_, t1, t2) ->
    collect_assert_sinks (collect_assert_sinks acc t1) t2
  | Length (_, t) -> collect_assert_sinks acc t
  | DangerouslyAssertSink {
      loc; value; sink_name; position; justification; reviewer
    } ->
    let site = {
      a_loc = loc; a_sink = sink_name; a_pos = position;
      a_just = justification; a_rev = reviewer;
    } in
    let acc' = site :: acc in
    collect_assert_sinks acc' value

let check_program
    ?(audit_mode = Permissive)
    ?(thresholds = default_strict_thresholds)
    prog =
  (* Reject thresholds above the SPEC hard caps at startup so deployers
     can't disable strict mode by inflating the limits. The caps are
     fixed (SPEC §4.2.6 layered checks); the defaults are the only
     numbers under deployer control. *)
  if thresholds.k_total < 0 || thresholds.k_per_position < 0 then
    failwith (Printf.sprintf
      "strict-mode thresholds must be non-negative: \
       k_total=%d, k_per_position=%d"
      thresholds.k_total thresholds.k_per_position);
  if thresholds.k_total > strict_max_k_total
     || thresholds.k_per_position > strict_max_k_per_position then
    failwith (Printf.sprintf
      "strict-mode thresholds exceed SPEC hard caps: \
       k_total=%d (max %d), k_per_position=%d (max %d)"
      thresholds.k_total strict_max_k_total
      thresholds.k_per_position strict_max_k_per_position);
  let strict_k_total = thresholds.k_total in
  let strict_k_per_position = thresholds.k_per_position in
  reset_subst ();
  var_counter := 0;
  (* Check for duplicate tool names *)
  let rec check_dup_tools = function
    | [] -> Result.Ok ()
    | (decl : tool_decl) :: rest ->
      if List.exists (fun (d : tool_decl) -> d.tool_name = decl.tool_name) rest then
        Result.Error [DuplicateTool { loc = decl.tool_loc; name = decl.tool_name }]
      else check_dup_tools rest
  in
  let* () = check_dup_tools prog.tools in
  (* SPEC §4.2.7 closed-family guarantee: only the 5 SQL fragment intro
     forms ([sql_lit_frag], etc.) can produce a [SqlFragment] value.
     If a tool declares [SqlFragment] anywhere in its input or output
     type, a deployer-supplied executor can hand the runtime a fragment
     with arbitrary unsanitized bytes, bypassing all sanitizer/trusted
     checks. Reject [SqlFragment] in tool I/O types at decl time;
     analogous to how [Final]/[Template] positions are parse-rejected
     in user-writable type annotations. *)
  let rec ty_contains_sql_fragment = function
    | TSqlFragment -> true
    | TUnit | TBool | TInt | TString | TVar _ -> false
    | TRefined (b, _) -> ty_contains_sql_fragment b
    | TList t | TLinear t -> ty_contains_sql_fragment t
    | TResult (a, b) ->
      ty_contains_sql_fragment a || ty_contains_sql_fragment b
    | TArrow (a, _, b) ->
      ty_contains_sql_fragment a || ty_contains_sql_fragment b
    | TRecord row -> row_contains_sql_fragment row
  and row_contains_sql_fragment = function
    | REmpty | RVar _ -> false
    | RExtend (_, t, rest) ->
      ty_contains_sql_fragment t || row_contains_sql_fragment rest
  in
  let* () =
    let violation loc construct =
      [SqlFragmentInDecl { loc; construct }]
    in
    let check_ty loc construct ty =
      if ty_contains_sql_fragment ty then violation loc construct
      else []
    in
    let tool_violations = List.concat_map (fun (d : tool_decl) ->
      check_ty d.tool_loc
        (Printf.sprintf "tool '%s' input" d.tool_name) d.input_ty
      @ check_ty d.tool_loc
        (Printf.sprintf "tool '%s' output" d.tool_name) d.output_ty)
      prog.tools
    in
    let coercion_violations = List.concat_map (fun (c : coercion_decl) ->
      check_ty c.coercion_loc
        (Printf.sprintf "coercion '%s' input" c.coercion_name)
        c.coercion_input
      @ check_ty c.coercion_loc
        (Printf.sprintf "coercion '%s' output" c.coercion_name)
        c.coercion_output)
      prog.coercions
    in
    let sanitizer_violations = List.concat_map (fun (s : sanitizer_decl) ->
      check_ty s.sanitizer_loc
        (Printf.sprintf "sanitizer '%s' input" s.sanitizer_name)
        s.sanitizer_input
      @ check_ty s.sanitizer_loc
        (Printf.sprintf "sanitizer '%s' output" s.sanitizer_name)
        s.sanitizer_output)
      prog.sanitizers
    in
    let trusted_source_violations = List.concat_map
      (fun (t : trusted_source_decl) ->
        check_ty t.trusted_source_loc
          (Printf.sprintf "trusted_source '%s'" t.trusted_source_name)
          t.trusted_source_ty)
      prog.trusted_sources
    in
    let brand_violations = List.concat_map (fun (b : brand_decl) ->
      check_ty b.brand_loc
        (Printf.sprintf "brand '%s'" b.brand_name) b.brand_base)
      prog.brands
    in
    let violations =
      tool_violations @ coercion_violations @ sanitizer_violations
      @ trusted_source_violations @ brand_violations
    in
    if violations <> [] then Result.Error violations
    else Result.Ok ()
  in
  (* SPEC §4.2.6: every String-typed input parameter on every tool must
     carry a taint annotation. We apply this check only when the program
     already uses *some* Taint annotation; that way pre-Taint λ-Tool
     programs continue to type-check. Once a program opts in to Taint
     anywhere (a single `<sink=...>`, `<raw>`, or `<plaintext>`), all
     String tool params are subjected to the strict requirement. The
     forcing function is preserved within taint-aware programs. *)
  let rec ty_uses_taint = function
    | TRefined (b, r) -> r.taint <> None || ty_uses_taint b
    | TList t | TLinear t -> ty_uses_taint t
    | TResult (a, b) -> ty_uses_taint a || ty_uses_taint b
    | TArrow (a, _, b) -> ty_uses_taint a || ty_uses_taint b
    | TRecord row -> row_uses_taint row
    | TUnit | TBool | TInt | TString | TVar _ | TSqlFragment -> false
  and row_uses_taint = function
    | REmpty | RVar _ -> false
    | RExtend (_, t, rest) -> ty_uses_taint t || row_uses_taint rest
  in
  (* In-body taint usage: a [fn x: String<sink=...> => ...] or a
     [trusted "..." : String<sink=...>] in the program body should opt
     into the strict-mode audit even if no top-level decl uses taint.
     Strict-mode is about the program *as a whole* knowing about sinks. *)
  let rec term_uses_taint = function
    | Var _ | Tool _ | Unit _ | Bool _ | Int _ | String _ -> false
    | Lam (_, _, ty, body) -> ty_uses_taint ty || term_uses_taint body
    | App (_, a, b) -> term_uses_taint a || term_uses_taint b
    | Let (_, _, a, b) -> term_uses_taint a || term_uses_taint b
    | Exec (_, a, b) -> term_uses_taint a || term_uses_taint b
    | Ok (_, a) | Err (_, a) | Proj (_, a, _) -> term_uses_taint a
    | Match (_, sc, _, ok, _, err) ->
      term_uses_taint sc || term_uses_taint ok || term_uses_taint err
    | Record (_, fs) -> List.exists (fun (_, t) -> term_uses_taint t) fs
    | Nil (_, ty) -> ty_uses_taint ty
    | Cons (_, h, t) -> term_uses_taint h || term_uses_taint t
    | Map (_, f, l) | Filter (_, f, l) | Traverse (_, f, l) ->
      term_uses_taint f || term_uses_taint l
    | Fold (_, f, z, l) ->
      term_uses_taint f || term_uses_taint z || term_uses_taint l
    | Use (_, a, b) -> term_uses_taint a || term_uses_taint b
    | BinOp (_, a, _, b) -> term_uses_taint a || term_uses_taint b
    | If (_, c, t, e) ->
      term_uses_taint c || term_uses_taint t || term_uses_taint e
    | Trusted (_, _, ty) -> ty_uses_taint ty
    | SqlFrag _ | TemplateSql _ ->
      (* SQL fragment intro forms and the template combinator are
         sink-tag introducers/consumers by construction (argument types
         carry [<sink=SQL[Fragment(P)]>]; outputs/consumed types carry
         [<sink=SQL[Template]>] / [<sink=SQL[Final]>]). Their presence
         in the body opts the program into strict-mode. *)
      true
    | DangerouslyAssertSink _ ->
      (* The escape hatch produces a sink-tagged String by construction;
         its presence opts the program into strict-mode. *)
      true
    | Length (_, t) -> term_uses_taint t
  in
  (* Scan everywhere a Taint annotation could plausibly appear at the
     program level: tool I/O types, brand decl bases, coercion I/O. A user
     who writes `coercion s : String<sink=SQL[Fragment(Literal)]> -> ...`
     should be opting in even if no tool itself uses Taint yet. *)
  let program_uses_taint =
    List.exists (fun (d : tool_decl) ->
      ty_uses_taint d.input_ty || ty_uses_taint d.output_ty)
      prog.tools
    || List.exists (fun (b : brand_decl) -> ty_uses_taint b.brand_base)
         prog.brands
    || List.exists (fun (c : coercion_decl) ->
         ty_uses_taint c.coercion_input || ty_uses_taint c.coercion_output)
         prog.coercions
    || List.exists (fun (s : sanitizer_decl) ->
         ty_uses_taint s.sanitizer_input || ty_uses_taint s.sanitizer_output)
         prog.sanitizers
    || List.exists (fun (t : trusted_source_decl) ->
         ty_uses_taint t.trusted_source_ty)
         prog.trusted_sources
    || term_uses_taint prog.body
  in
  let* () =
    if not program_uses_taint then Ok ()
    else
      let violations = List.concat_map (fun (decl : tool_decl) ->
        check_tool_string_annotations decl.tool_name "" decl.input_ty
        |> List.map (fun (`Unannotated path) ->
          UnannotatedToolStringParam {
            loc = decl.tool_loc;
            tool_name = decl.tool_name;
            param_path = if path = "" then "<input>" else path;
          }))
        prog.tools
      in
      if violations <> [] then Result.Error violations
      else Ok ()
  in
  (* Brand decls: collect names, check for duplicates. Brands don't enter
     the term context; they're nominal tags referenced in type
     annotations. *)
  let brand_names = List.map (fun (b : brand_decl) -> b.brand_name) prog.brands in
  let* () =
    let rec check_dups = function
      | [] -> Result.Ok ()
      | n :: rest ->
        if List.mem n rest then
          Result.Error [DuplicateBrand {
            loc = (List.find (fun b -> b.brand_name = n) prog.brands).brand_loc;
            name = n
          }]
        else check_dups rest
    in
    check_dups brand_names
  in
  (* Add tool declarations to context *)
  let ctx = List.fold_left
    (fun c decl -> Context.add_tool decl c)
    Context.empty
    prog.tools
  in
  (* Coercion decls: validate non-trivial input, register as variables of
     arrow type so users can call them like ordinary functions. *)
  let* coercion_ctx =
    List.fold_left (fun acc (c : coercion_decl) ->
      let* ctx = acc in
      let input_r = refinement_of_ty c.coercion_input in
      if not (Refine.is_non_trivial input_r) then
        Result.Error [CoercionTrivialInput {
          loc = c.coercion_loc;
          name = c.coercion_name;
        }]
      else
        let arrow_ty = TArrow (c.coercion_input, Effects.empty,
                               c.coercion_output) in
        Ok (Context.add c.coercion_name arrow_ty ctx))
      (Ok ctx)
      prog.coercions
  in
  let ctx = coercion_ctx in
  (* Sanitizer decls (SPEC §4.2.6): three soundness conditions on the
     declared signature.
     1. Input must be [String<raw>]: sanitizers are precisely the way to
        bridge raw bytes to a sink-tagged form; non-raw inputs would
        permit retargeting an already-tagged value to a different sink.
     2. Output must be [Result<String<sink=S[P]>, ε>] for some sink [S]
        and position [P].
     3. The output position [P] must {b not} be [Final] or [Template].
        [Final] is produced only by template combinators (SPEC §4.2.7);
        [Template] is introduced only by [trusted "..."] literals.
     Pure effect is already validated at parse time. *)
  let* sanitizer_ctx =
    List.fold_left (fun acc (s : sanitizer_decl) ->
      let* ctx = acc in
      (* (1) Input must be String<raw>. *)
      let* () =
        match peel_refined s.sanitizer_input,
              (refinement_of_ty s.sanitizer_input).taint with
        | TString, Some Raw -> Result.Ok ()
        | _ ->
          Result.Error [TypeMismatch {
            loc = s.sanitizer_loc;
            expected = TRefined (TString, Refine.of_taint Raw);
            actual = s.sanitizer_input;
          }]
      in
      (* (2)+(3): output shape and position. *)
      match peel_refined s.sanitizer_output with
      | TResult (ok_arm, _) ->
        let ok_peeled = peel_refined ok_arm in
        let ok_refinement = refinement_of_ty ok_arm in
        (match ok_peeled, ok_refinement.taint with
         | TString, Some (Sink (_, p)) when Refine.is_final_position p ->
           Result.Error [InvalidSinkPosition {
             loc = s.sanitizer_loc;
             construct =
               Printf.sprintf "sanitizer '%s' output" s.sanitizer_name;
             position = p;
             reason =
               "Final positions are produced only by template combinators \
                (template_S); SPEC §4.2.7. A sanitizer's Ok arm must be a \
                Fragment-typed (or equivalent non-Final) sink position."
           }]
         | TString, Some (Sink (_, p)) when Refine.is_template_position p ->
           Result.Error [InvalidSinkPosition {
             loc = s.sanitizer_loc;
             construct =
               Printf.sprintf "sanitizer '%s' output" s.sanitizer_name;
             position = p;
             reason =
               "Template positions are introduced only by [trusted \"...\"] \
                literals; SPEC §4.2.6."
           }]
         | TString, Some (Sink (_, _)) ->
           let arrow_ty = TArrow (s.sanitizer_input, Effects.empty,
                                  s.sanitizer_output) in
           Ok (Context.add s.sanitizer_name arrow_ty ctx)
         | _ ->
           Result.Error [TypeMismatch {
             loc = s.sanitizer_loc;
             expected = TResult (TRefined (TString, Refine.of_taint
                                 (Sink ("ANY", NoPosition))), TString);
             actual = s.sanitizer_output;
           }])
      | _ ->
        Result.Error [TypeMismatch {
          loc = s.sanitizer_loc;
          expected = TResult (TRefined (TString, Refine.of_taint
                              (Sink ("ANY", NoPosition))), TString);
          actual = s.sanitizer_output;
        }])
      (Ok ctx)
      prog.sanitizers
  in
  let ctx = sanitizer_ctx in
  (* Trusted sources (SPEC §6.5 (b1) and (b2)). Validation rules:
     - Position [Final] and [Template] are forbidden in both forms.
     - Direct form (no [via]): if sink-tagged, must be [Fragment(Literal)];
       the most syntactically constrained position with the strongest
       safe-conversion properties. Other sink positions require [via SAN].
     - Sanitized form ([via SAN]): [SAN] must be a declared sanitizer, and
       its Ok output type must be a subtype of the trusted_source's
       declared type. (Sanitizer's guarantee must dominate the declared
       constraint, not the other way around.) *)
  let* () =
    let sanitizers_table = List.map
      (fun (s : sanitizer_decl) -> (s.sanitizer_name, s)) prog.sanitizers
    in
    List.fold_left (fun acc (t : trusted_source_decl) ->
      let* () = acc in
      let ty = apply_subst t.trusted_source_ty in
      let r = refinement_of_ty ty in
      let peeled = peel_refined ty in
      (* Common: reject Final and Template positions outright. *)
      let* () = match peeled, r.taint with
        | TString, Some (Sink (_, p)) when Refine.is_final_position p ->
          Result.Error [InvalidSinkPosition {
            loc = t.trusted_source_loc;
            construct =
              Printf.sprintf "trusted_source '%s'" t.trusted_source_name;
            position = p;
            reason =
              "Final positions are produced only by template combinators \
               (template_S); they cannot be asserted by trusted_source. \
               SPEC §6.5."
          }]
        | TString, Some (Sink (_, p)) when Refine.is_template_position p ->
          Result.Error [InvalidSinkPosition {
            loc = t.trusted_source_loc;
            construct =
              Printf.sprintf "trusted_source '%s'" t.trusted_source_name;
            position = p;
            reason =
              "Template positions are introduced only by [trusted \"...\"] \
               literals (whose body the parser inspects for typed slots); \
               they cannot be asserted by trusted_source. SPEC §6.5."
          }]
        | _ -> Result.Ok ()
      in
      match t.trusted_source_via with
      | None ->
        (* (b1) Direct form: sink-tagged trusted_sources must be
           [Fragment(Literal)] only. Non-sink types ([raw], [plaintext],
           or absent taint) are unrestricted; those don't claim a sink
           guarantee and so don't admit the Keyword/Identifier-bypass
           threat the position restriction is meant to prevent. *)
        (match peeled, r.taint with
         | TString, Some (Sink (_, SqlFragmentLiteral)) -> Result.Ok ()
         | TString, Some (Sink (_, p)) ->
           Result.Error [InvalidSinkPosition {
             loc = t.trusted_source_loc;
             construct = Printf.sprintf
               "trusted_source '%s' (direct form)" t.trusted_source_name;
             position = p;
             reason =
               "Direct-form trusted_source is restricted to \
                <sink=SQL[Fragment(Literal)]>; other sink positions \
                require a `via SANITIZER` clause that validates the byte \
                sequence at startup. SPEC §6.5 closes the \
                'trusted_source Keyword/Identifier bypass'."
           }]
         | _ -> Result.Ok ())
      | Some san_name ->
        (* (b2) Sanitized form: SPEC §6.5 partitions trusted_sources into
           (b1) direct = exclusively [Fragment(Literal)] and (b2) via =
           exclusively non-[Fragment(Literal)]. The via form's purpose is
           to constrain *byte sequences* (identifiers, keywords, ...) at
           startup; literals do not need the validator and would only
           confuse the deployer about which path applies. *)
        let* () = match peeled, r.taint with
          | TString, Some (Sink (_, SqlFragmentLiteral)) ->
            Result.Error [InvalidSinkPosition {
              loc = t.trusted_source_loc;
              construct = Printf.sprintf
                "trusted_source '%s' (via form)" t.trusted_source_name;
              position = SqlFragmentLiteral;
              reason =
                "[Fragment(Literal)] is the unique province of the direct \
                 form (drop the `via SAN` clause). Mixing direct and via \
                 paths for Literal would create two routes for the same \
                 obligation. SPEC §6.5 (b1)/(b2)."
            }]
          | _ -> Result.Ok ()
        in
        (* [SAN] must exist, and its Ok-arm output must be a subtype of
           the trusted_source's declared type. *)
        (match List.assoc_opt san_name sanitizers_table with
         | None ->
           Result.Error [UnknownSanitizer {
             loc = t.trusted_source_loc;
             sanitizer_name = san_name;
             referenced_by = t.trusted_source_name;
           }]
         | Some (san : sanitizer_decl) ->
           (match peel_refined san.sanitizer_output with
            | TResult (ok_arm, _) ->
              let ok_arm = apply_subst ok_arm in
              (match subtype_refinements t.trusted_source_loc ok_arm ty with
               | Result.Ok () -> Result.Ok ()
               | Result.Error _ ->
                 Result.Error [SanitizerOutputMismatch {
                   loc = t.trusted_source_loc;
                   sanitizer_name = san_name;
                   referenced_by = t.trusted_source_name;
                   expected = ty;
                   actual = ok_arm;
                 }])
            | _ ->
              (* Sanitizer output validation already rejected non-Result
                 outputs; this branch is defensive. *)
              Result.Ok ())))
      (Ok ())
      prog.trusted_sources
  in
  let ctx =
    List.fold_left (fun ctx (t : trusted_source_decl) ->
      Context.add t.trusted_source_name t.trusted_source_ty ctx)
      ctx prog.trusted_sources
  in
  (* SPEC §4.2.6 strict-mode validation of [dangerously_assert_sink]
     sites. Permissive mode skips. Strict mode enforces:
     - The justification literal contains an issue ticket (e.g.
       SEC-1234), a URL (https://...), or a Signed-off-by: line.
     - The reviewer literal is non-empty (after trimming).
     Per-program count thresholds (SPEC's [K_total] and
     [K_per_position]) are enforced below using the deployer's
     [strict_thresholds] (default 5/2; hard caps 20/5). *)
  let* () =
    match audit_mode with
    | Permissive -> Result.Ok ()
    | Strict ->
      let sites = collect_assert_sinks [] prog.body in
      let per_site_violations = List.concat_map (fun site ->
        let just_violation =
          if not (justification_meets_strict site.a_just) then
            [JustificationFormatViolation {
               loc = site.a_loc;
               justification = site.a_just;
             }]
          else []
        in
        let rev_violation =
          (* Trim before length-check: a whitespace-only reviewer
             defeats the audit purpose just as completely as the empty
             string. (Round-10 P2-H.) *)
          if String.length (String.trim site.a_rev) = 0 then
            [StrictModeReviewerEmpty { loc = site.a_loc }]
          else []
        in
        (* Emit [rev; just] per site so that the post-reverse below
           lands on [just; rev] in source order; matching the textual
           argument order at the call site (justification appears
           before reviewer). (Round-11 P2-1.) *)
        rev_violation @ just_violation)
        sites
      in
      (* Per-program count: SPEC §4.2.6 [K_total]. *)
      let total = List.length sites in
      let body_loc = loc_of_term prog.body in
      let total_violation =
        if total > strict_k_total then
          [StrictModeAssertCountExceeded {
             loc = body_loc;
             count = total;
             threshold = strict_k_total;
           }]
        else []
      in
      (* Per-(sink, position) count: SPEC §4.2.6 [K_per_position].
         Group by (a_sink, a_pos) and report the first overflow site
         per group as the [loc]. *)
      let groups = List.fold_left (fun acc site ->
        let key = (site.a_sink, site.a_pos) in
        let existing =
          try List.assoc key acc with Not_found -> []
        in
        (key, site :: existing) :: List.remove_assoc key acc)
        [] sites
      in
      let per_position_violations = List.concat_map
        (fun ((sink, position), group_sites) ->
          let count = List.length group_sites in
          if count > strict_k_per_position then
            (* [sites] is built reverse-source-order by the prepending
               walker; folding-left over it and prepending into each
               group's list re-reverses, so [group_sites] is in
               source order. The first source-order site is therefore
               [List.hd group_sites]: point the deployer at the
               earliest occurrence so they can clean up forward.
               (Round-10 P1: the prior implementation used
               [List.nth … (length-1)] which selected the LAST site.) *)
            let first_site = List.hd group_sites in
            [StrictModeAssertPositionCountExceeded {
               loc = first_site.a_loc;
               sink; position; count;
               threshold = strict_k_per_position;
             }]
          else [])
        groups
      in
      (* [sites] from the walker is reverse-source-order; reverse it
         here so per-site violations (justification / reviewer) report
         in source order rather than reverse. (Round-10 P2-B.) *)
      let per_site_violations_sorted = List.rev per_site_violations in
      let violations =
        per_site_violations_sorted @ total_violation
        @ per_position_violations
      in
      if violations <> [] then Result.Error violations
      else Result.Ok ()
  in
  (* Type check the body *)
  match infer ctx prog.body with
  | Result.Ok (ty, eff) ->
    let final_ty = apply_subst ty in
    (* Guarantee 1: top-level Result must be handled *)
    (match final_ty with
     | TResult _ ->
       let loc = loc_of_term prog.body in
       Result.Error [UnhandledResult { loc; result_ty = final_ty }]
     | _ -> Result.Ok (final_ty, eff))
  | Result.Error e -> Result.Error [e]

type overflow_table = Syntax.term -> bool

let check_program_with_overflow ?audit_mode ?thresholds prog =
  let result = check_program ?audit_mode ?thresholds prog in
  (* [check_program] resets [overflow_sites] at entry and accumulates the
     lifted physical nodes during inference; snapshot them now. Physical
     identity ([List.memq]) is required because [dummy_loc]-built terms are
     structurally indistinguishable. *)
  let sites = !overflow_sites in
  let table node = List.memq node sites in
  (result, table)
