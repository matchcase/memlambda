(** Bidirectional type checker for λ-Tool

    Checking mode pushes expected types into lambdas and nil literals,
    and enforces effect subset constraints on arrow types.

    This implements the four guarantees:
    1. No unhandled errors - Result types must be pattern matched
    2. No missing field errors - Row types ensure field existence
    3. No unsafe retry - Linear types prevent double use
    4. Termination - Only bounded iteration constructs

    {b Important}: The type checker uses module-level mutable state for
    unification substitutions. Only {!check_program} properly resets this
    state. Do not call internal functions directly. *)

open Syntax

(** Type errors *)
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
          same base type. *)
  | CoercionTrivialInput of {
      loc : loc;
      name : string;
    }
      (** Coercion's input refinement is trivial (SPEC §4.2.5). *)
  | UnannotatedToolStringParam of {
      loc : loc;
      tool_name : string;
      param_path : string;
    }
      (** Tool's String parameter lacks <sink=S>/<raw>/<plaintext> (§4.2.6). *)
  | DuplicateBrand of { loc : loc; name : string }
  | InvalidSinkPosition of {
      loc : loc;
      construct : string;
      position : Refine.sink_position;
      reason : string;
    }
      (** A construct ([trusted], [trusted_source], [sanitizer] output) targets
          a sink position forbidden in that construct (SPEC §4.2.6 / §4.2.7 /
          §6.5). *)
  | UnknownSanitizer of {
      loc : loc;
      sanitizer_name : string;
      referenced_by : string;
    }
      (** A [trusted_source ... via SAN] clause names an undeclared sanitizer. *)
  | SanitizerOutputMismatch of {
      loc : loc;
      sanitizer_name : string;
      referenced_by : string;
      expected : ty;
      actual : ty;
    }
      (** A [trusted_source x : T from ... via SAN] declaration's [T] is not
          a supertype of [SAN]'s Ok-arm output type. *)
  | TemplateParseError of {
      loc : loc;
      message : string;
    }
      (** [trusted "..." : String<sink=SQL[Template]>] literal body failed
          template-parse (SPEC §4.2.7). *)
  | SqlFragmentInDecl of {
      loc : loc;
      construct : string;
    }
      (** A deployer-supplied decl (tool, coercion, sanitizer,
          trusted_source, or brand) has [SqlFragment] anywhere in its
          type signature. SPEC §4.2.7 closed-family violation: only the
          5 fragment intro forms produce [SqlFragment]. *)
  | JustificationFormatViolation of {
      loc : loc;
      justification : string;
    }
      (** Strict-mode only (SPEC §4.2.6): the [dangerously_assert_sink]
          justification literal does not contain any of the required
          attestation forms (issue ticket, URL, [Signed-off-by:]). *)
  | StrictModeReviewerEmpty of { loc : loc }
      (** Strict-mode only (SPEC §4.2.6): the [dangerously_assert_sink]
          reviewer literal is empty. *)
  | StrictModeAssertCountExceeded of {
      loc : loc;
      count : int;
      threshold : int;
    }
      (** Strict-mode only (SPEC §4.2.6): the program contains more
          than [K_total] [dangerously_assert_sink] calls. The default
          [K_total = 5]; under strict mode the hard cap is [≤ 20].
          Higher counts indicate the deployer should be writing a
          sanitizer, not asserting per call. *)
  | StrictModeAssertPositionCountExceeded of {
      loc : loc;
      sink : string;
      position : Refine.sink_position;
      count : int;
      threshold : int;
    }
      (** Strict-mode only (SPEC §4.2.6): the program contains more
          than [K_per_position] [dangerously_assert_sink] calls
          targeting the same [(S, P)] pair. The default
          [K_per_position = 2]; hard cap is [≤ 5]. *)
[@@deriving show]

(** Audit-mode discipline (SPEC §4.2.6 strict checks). [Permissive] is
    the development default; [Strict] enforces justification format,
    reviewer non-emptiness, and (in a follow-up) per-program count
    thresholds. *)
type audit_mode = Permissive | Strict
[@@deriving show]

(** Pretty print a type error *)
val pp_error : Format.formatter -> type_error -> unit

(** Format error with source location *)
val format_error : type_error -> string

(** Strict-mode count thresholds (SPEC §4.2.6).

    [strict_k_total] caps the total number of [dangerously_assert_sink]
    calls in a program; [strict_k_per_position] caps the count per
    [(sink, position)] pair. Hard caps under strict are
    [strict_k_total ≤ 20] and [strict_k_per_position ≤ 5]; deployer
    overrides above the cap are rejected at startup. *)
type strict_thresholds = {
  k_total : int;
  k_per_position : int;
}

val default_strict_thresholds : strict_thresholds
val strict_max_k_total : int          (** hard cap = 20 *)
val strict_max_k_per_position : int   (** hard cap = 5 *)

(** Type check a complete program.

    This is the only safe entry point. It resets all mutable unification
    state before type checking, ensuring no stale substitutions leak
    between invocations.

    The optional [?audit_mode] (default [Permissive]) controls
    SPEC §4.2.6 strict-mode discipline on [dangerously_assert_sink]
    sites. The optional [?thresholds] (default
    [default_strict_thresholds]) overrides the [K_total] /
    [K_per_position] caps; only meaningful under [Strict]. Negative
    values, or values exceeding the SPEC hard caps, raise [Failure]
    at the call site (before any type-checking work). *)
val check_program :
  ?audit_mode:audit_mode ->
  ?thresholds:strict_thresholds ->
  program -> (ty * Effects.t, type_error list) result

(** A predicate over [BinOp] term nodes: [true] iff that physical node's
    arithmetic result type was lifted to [Result<Int<…>, String<{"Overflow"}>>]
    because its static hull may overflow machine [int] (SPEC §4.4.1). The
    predicate uses {b physical} identity, so it must be queried with the very
    same term nodes that were type-checked. The evaluator uses this to agree
    with the typer at overflow-lifted sites. *)
type overflow_table = Syntax.term -> bool

(** Like {!check_program}, but also returns the overflow-lifting decision for
    every arithmetic [BinOp] node visited during checking. The single
    decision procedure lives in the [BinOp] case of inference; this just
    surfaces the recorded set. Whether the program type-checks or not, the
    returned table reflects the sites visited (the evaluator only consults it
    for well-typed programs). *)
val check_program_with_overflow :
  ?audit_mode:audit_mode ->
  ?thresholds:strict_thresholds ->
  program -> (ty * Effects.t, type_error list) result * overflow_table
