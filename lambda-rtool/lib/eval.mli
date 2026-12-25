(** Reference interpreter for λ-Tool

    This interpreter is designed to demonstrate that well-typed programs
    don't get stuck. It uses fuel-based evaluation for termination testing. *)

open Syntax

(** Runtime values *)
type value =
  | VUnit
  | VBool of bool
  | VInt of int
  | VString of string
  | VRecord of (string * value) list
  | VList of value list
  | VOk of value
  | VErr of value
  | VClosure of string * ty * term * env
  | VTool of string
  | VLinear of value * bool ref  (** Linear value with used flag *)
  | VFragment of Refine.sink_position * string
      (** SQL template fragment (SPEC §4.2.7); opaque tagged-string
          tagged with its static position; consumed only by [TemplateSql]. *)

(** Runtime environment *)
and env = (string * value) list
[@@deriving show]

(** Runtime errors (should not occur for well-typed programs, except
    [StartupError] which signals deployer-config issues at startup). *)
type runtime_error =
  | UnboundVar of string
  | UnboundTool of string
  | TypeErrorAtRuntime of string
  | LinearAlreadyUsed of string
  | OutOfFuel
  | StartupError of string
      (** A top-level declaration could not be installed at startup
          (missing env var, file, or [via] sanitizer rejection).
          SPEC §6.5: panic at startup, not deferred to first use. *)
  | PatternViolation of {
      tool : string;
      path : string;
      pattern : string;
      value : string;
      direction : string;
    }
      (** A string crossing a tool I/O boundary failed its declared Pattern
          refinement (SPEC §4.2.4 / §11). Raised as a catchable
          [Result.Error] naming the offending parameter/field and pattern. *)
  | BoundaryViolation of {
      tool : string;
      path : string;
      refinement : string;
      value : string;
      direction : string;
    }
      (** A value crossing a tool I/O boundary failed a declared VALUE
          refinement other than Pattern: Range over an Int, Length over a
          String/List, or Enum membership (PAPER W-b). Same catchable
          contract as [PatternViolation]; provenance refinements
          (Taint/Brand/Sink) are the audited trust base and are never
          runtime-checked. *)
[@@deriving show]

(** Human-readable runtime error message *)
val pretty_runtime_error : runtime_error -> string

(** Alias for [pretty_runtime_error], parallel to
    [Typing.format_error] for consumers that pattern-match on
    runtime errors and want a name in the same naming convention. *)
val format_runtime_error : runtime_error -> string

(** Evaluate a term with unlimited fuel *)
val eval : env -> tool_decl list -> term -> (value, runtime_error) result

(** Evaluate a term with limited fuel (for termination testing) *)
val eval_with_fuel : int -> env -> tool_decl list -> term -> (value, runtime_error) result

(** Build the runtime environment from program-level declarations:
    coercions, sanitizers, and trusted_source bindings. Returns
    [Error (StartupError ...)] if a [trusted_source] cannot be initialized
    (missing env var/file, or [via] sanitizer rejecting the byte sequence). *)
val build_program_env : program -> (env, runtime_error) result

(** Evaluate a complete program (typecheck-then-run pipeline must build
    the program env before invoking [eval]). Errors from
    [build_program_env] propagate as [StartupError]. *)
val eval_program : program -> (value, runtime_error) result

(** Evaluate with fuel and return remaining fuel *)
val eval_counted : int -> env -> tool_decl list -> term -> (value * int, runtime_error) result

(** {2 Tool Simulation} *)

(** Tool executor function type *)
type tool_executor = value -> (value, string) result

(** Default tool executor (always succeeds with a placeholder) *)
val default_executor : string -> tool_executor

(** Evaluate with custom tool executors *)
val eval_with_tools :
  (string -> tool_executor) ->
  env ->
  tool_decl list ->
  term ->
  (value, runtime_error) result

(** Evaluate with custom tool executors under a fuel bound. Combines
    [eval_with_tools] (host-backed / bridge executor) with [eval_with_fuel]'s
    termination budget; all tool-boundary refinement enforcement applies
    identically to the unbounded case. *)
val eval_with_tools_fuel :
  int ->
  (string -> tool_executor) ->
  env ->
  tool_decl list ->
  term ->
  (value, runtime_error) result

(** {2 Value Utilities} *)

(** Convert value to string for display *)
val string_of_value : value -> string

(** Check if a value is an error *)
val is_error : value -> bool

(** Check if a value is OK *)
val is_ok : value -> bool

(** Extract the inner value from Result *)
val unwrap : value -> value option
