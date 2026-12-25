(** Main entry point for λ-Tool library *)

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

(** Parse a program from a string *)
let parse_string s =
  let lexbuf = Lexing.from_string s in
  try
    Ok (Parser.program Lexer.token lexbuf)
  with
  | Lexer.LexError msg -> Error ("Lexer error: " ^ msg)
  | Parser_helpers.Empty_range ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Empty range refinement at line %d, column %d \
      (lower bound exceeds upper bound; likely a typo)"
      pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Negative_length ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Negative length bound at line %d, column %d \
      (lengths must be non-negative)"
      pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Unknown_pattern name ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Unknown Pattern name '%s' at line %d, column %d \
      (must be one of the frozen library: UUID, ISO8601, Email, URL, \
      URLPath, IPv4, IPv6, IntegerString, DecimalString, Base64, \
      Base64URL, Hex, Slug, Identifier, SafeFilename, MIMEType, \
      LanguageTag, CountryCode, CurrencyCode, JWT)"
      name pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Coercion_not_pure name ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Coercion '%s' at line %d, column %d must be Pure \
      (SPEC §4.2.5: brand-introducing coercions are pure by construction)"
      name pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Coercion_trivial_input name ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Coercion '%s' at line %d, column %d has a trivial \
      input refinement. Coercions must constrain their input via at least \
      one non-top, non-bottom component of kind {Pattern, Enum, Range, \
      Length, Brand}; otherwise the coercion is `dangerously_assert_brand` \
      in disguise (SPEC §4.2.5)."
      name pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Unknown_sink_position spec ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Unknown sink position '%s' at line %d, column %d. \
      Built-in sinks: SQL[Fragment(Literal|Identifier|Keyword|OrderDirection|\
      NumericLiteral|LikePattern)|Template|Final], Shell[Double|Single|Unquoted], \
      ArgV, HTML[Body|Attr*|EventHandler|URL|Script|ScriptJSON|Style|Comment|\
      IframeSrcdoc], URL[Scheme|Authority|UserInfo|Path|Query|Fragment], \
      Path[Component]"
      spec pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Sanitizer_not_pure name ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Sanitizer '%s' at line %d, column %d must be Pure \
      (SPEC §4.2.6: sanitizers run at the JSON I/O boundary and must not \
      perform tool calls or other effects)"
      name pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Sanitizer_bad_output name ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Sanitizer '%s' at line %d, column %d has an \
      ill-formed output type. Sanitizers must return \
      Result<String<sink=S[P]>, ε> (SPEC §4.2.6)."
      name pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))
  | Parser_helpers.Invalid_assert_sink_position msg ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf
      "Invalid dangerously_assert_sink target at line %d, column %d: %s. \
       SPEC §4.2.6: assertion targets must include an explicit position \
       tag (S[P]) and may not be S[Template] or S[Final]."
      pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1)
      msg)
  | Parser.Error ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Parse error at line %d, column %d"
      pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))

(** Parse a program from a file *)
let parse_file filename =
  let ic = open_in filename in
  Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
    let content = really_input_string ic (in_channel_length ic) in
    parse_string content)

(** Parse just a term from a string *)
let parse_term s =
  let lexbuf = Lexing.from_string s in
  try
    Ok (Parser.term_only Lexer.token lexbuf)
  with
  | Lexer.LexError msg -> Error ("Lexer error: " ^ msg)
  | Parser.Error ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Parse error at line %d, column %d"
      pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))

(** Parse just a [Syntax.ty] from a string.  Counterpart of
    [string_of_ty] / [pp_ty] for surface-syntax round-trip. *)
let parse_ty s =
  let lexbuf = Lexing.from_string s in
  try
    Ok (Parser.ty_only Lexer.token lexbuf)
  with
  | Lexer.LexError msg -> Error ("Lexer error: " ^ msg)
  | Parser.Error ->
    let pos = Lexing.lexeme_start_p lexbuf in
    Error (Printf.sprintf "Parse error at line %d, column %d"
      pos.Lexing.pos_lnum
      (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1))

(** Type check a program. Use [?audit_mode] to opt into SPEC §4.2.6
    strict-mode validation of [dangerously_assert_sink] sites; pass
    [?thresholds] to widen the [K_total] / [K_per_position] caps
    (clamped at the SPEC hard caps). *)
let typecheck ?audit_mode ?thresholds prog =
  Typing.check_program ?audit_mode ?thresholds prog

(** Type check and evaluate a program *)
let run ?audit_mode ?thresholds prog =
  match Typing.check_program ?audit_mode ?thresholds prog with
  | Error errs -> Error (`TypeErrors errs)
  | Ok (ty, eff) ->
    match Eval.eval_program prog with
    | Error e -> Error (`RuntimeError e)
    | Ok v -> Ok (v, ty, eff)

(** Type check and evaluate a program with custom tool executors. The
    coercion / sanitizer / trusted_source environment is built before
    evaluation; missing env vars (etc.) surface as [`RuntimeError
    (StartupError ...)]. *)
let run_with_tools ?audit_mode ?thresholds get_tool prog =
  match Typing.check_program ?audit_mode ?thresholds prog with
  | Error errs -> Error (`TypeErrors errs)
  | Ok (ty, eff) ->
    match Eval.build_program_env prog with
    | Error e -> Error (`RuntimeError e)
    | Ok env ->
      match Eval.eval_with_tools get_tool env prog.Syntax.tools prog.Syntax.body with
      | Error e -> Error (`RuntimeError e)
      | Ok v -> Ok (v, ty, eff)

(** Type check and evaluate a string *)
let run_string ?audit_mode ?thresholds s =
  match parse_string s with
  | Error e -> Error (`ParseError e)
  | Ok prog -> run ?audit_mode ?thresholds prog

(** Type check and evaluate a string with custom tool executors *)
let run_string_with_tools ?audit_mode ?thresholds get_tool s =
  match parse_string s with
  | Error e -> Error (`ParseError e)
  | Ok prog -> run_with_tools ?audit_mode ?thresholds get_tool prog

(** Pretty-print a type in surface syntax (matches the CLI). The
    auto-derived [Syntax.pp_ty] from ppx_deriving.show is a debug
    formatter that emits OCaml constructor names ([Syntax.TInt]); use
    [show_ty] / [Syntax.pp_ty] directly if you want that. *)
let pp_ty fmt ty = Format.pp_print_string fmt (Syntax.pretty_ty ty)

(** Render a type as a surface-syntax string (CLI form). *)
let string_of_ty = Syntax.pretty_ty

(** Pretty-print a term in surface syntax (parser-readable). *)
let pp_term fmt t = Format.pp_print_string fmt (Syntax.pretty_term t)

(** Render a term as a surface-syntax string (parser-readable). *)
let string_of_term = Syntax.pretty_term

(** Pretty-print a value (matches the CLI). *)
let pp_value fmt v =
  Format.fprintf fmt "%s" (Eval.string_of_value v)

(** Render a value as a string (CLI form). *)
let string_of_value = Eval.string_of_value

(** Pretty-print an effect set in surface syntax ([{Read, Network}]).
    The auto-derived [Effects.pp] from ppx_deriving.show is a debug
    formatter that emits [Effects.Read]; use it directly if you want that. *)
let pp_effs fmt eff = Format.pp_print_string fmt (Syntax.pretty_effs eff)

(** Render an effect set as a surface-syntax string. *)
let string_of_effs = Syntax.pretty_effs
