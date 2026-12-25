(** λ-Tool: A Prescriptive Type System for Safe LLM Tool Composition

    This library provides a type system with four static guarantees:
    1. No unhandled errors - Result types must be pattern matched
    2. No missing field errors - Row types ensure field existence
    3. No unsafe retry - Linear types prevent double use
    4. Termination - Only bounded iteration constructs *)

(** Re-exported modules *)
module Syntax = Syntax
module Effects = Effects
module Context = Context
module Typing = Typing
module Eval = Eval
module Mock_tools = Mock_tools
module Refine = Refine
module Sql_template = Sql_template
module Openapi = Openapi
module Audit = Audit
module Bridge = Bridge

(** {1 Parsing} *)

(** Parse a program from a string *)
val parse_string : string -> (Syntax.program, string) result

(** Parse a program from a file *)
val parse_file : string -> (Syntax.program, string) result

(** Parse just a term from a string *)
val parse_term : string -> (Syntax.term, string) result

(** Parse just a [Syntax.ty] from a string.  Counterpart of
    [string_of_ty] for surface-syntax round-trip. *)
val parse_ty : string -> (Syntax.ty, string) result

(** {1 Type Checking} *)

(** Type check a program, returning its type and effects.
    [?audit_mode] gates SPEC §4.2.6 strict-mode checks on
    [dangerously_assert_sink] sites (default [Permissive]).
    [?thresholds] overrides the strict-mode count caps
    (default [Typing.default_strict_thresholds]). *)
val typecheck :
  ?audit_mode:Typing.audit_mode ->
  ?thresholds:Typing.strict_thresholds ->
  Syntax.program ->
  (Syntax.ty * Effects.t, Typing.type_error list) result

(** {1 Evaluation} *)

(** Type check and evaluate a program *)
val run :
  ?audit_mode:Typing.audit_mode ->
  ?thresholds:Typing.strict_thresholds ->
  Syntax.program ->
  (Eval.value * Syntax.ty * Effects.t,
   [> `TypeErrors of Typing.type_error list
    | `RuntimeError of Eval.runtime_error]) result

(** Type check and evaluate a program with custom tool executors *)
val run_with_tools :
  ?audit_mode:Typing.audit_mode ->
  ?thresholds:Typing.strict_thresholds ->
  (string -> Eval.tool_executor) ->
  Syntax.program ->
  (Eval.value * Syntax.ty * Effects.t,
   [> `TypeErrors of Typing.type_error list
    | `RuntimeError of Eval.runtime_error]) result

(** Type check and evaluate a string *)
val run_string :
  ?audit_mode:Typing.audit_mode ->
  ?thresholds:Typing.strict_thresholds ->
  string ->
  (Eval.value * Syntax.ty * Effects.t,
   [> `ParseError of string
    | `TypeErrors of Typing.type_error list
    | `RuntimeError of Eval.runtime_error]) result

(** Type check and evaluate a string with custom tool executors *)
val run_string_with_tools :
  ?audit_mode:Typing.audit_mode ->
  ?thresholds:Typing.strict_thresholds ->
  (string -> Eval.tool_executor) ->
  string ->
  (Eval.value * Syntax.ty * Effects.t,
   [> `ParseError of string
    | `TypeErrors of Typing.type_error list
    | `RuntimeError of Eval.runtime_error]) result

(** {1 Pretty Printing}

    All printers in this section emit {b surface syntax}; the same
    form the CLI prints. The auto-derived [Syntax.pp_ty] / [Effects.pp]
    from [ppx_deriving.show] are debug formatters that emit OCaml
    constructor names ([Syntax.TInt], [Effects.Read]); they remain
    accessible on the underlying modules but are rarely what a library
    consumer wants. *)

(** Pretty-print a type in surface syntax (e.g. ["Int"], ["String<{\"a\"}>"]). *)
val pp_ty : Format.formatter -> Syntax.ty -> unit

(** Render a type as a surface-syntax string. *)
val string_of_ty : Syntax.ty -> string

(** Pretty-print a term in surface syntax (parser-readable: the
    output is accepted by [parse_term]).  Output is fully parenthesized;
    byte-form is deterministic on a fixed AST. *)
val pp_term : Format.formatter -> Syntax.term -> unit

(** Render a term as a surface-syntax string (parser-readable). *)
val string_of_term : Syntax.term -> string

(** Pretty-print a value in surface syntax (matches the CLI's
    "[Result: ...]" line). *)
val pp_value : Format.formatter -> Eval.value -> unit

(** Render a value as a surface-syntax string. *)
val string_of_value : Eval.value -> string

(** Pretty-print an effect set as e.g. ["{Read, Network}"]. *)
val pp_effs : Format.formatter -> Effects.t -> unit

(** Render an effect set as a string (e.g. ["{Read, Network}"]). *)
val string_of_effs : Effects.t -> string
