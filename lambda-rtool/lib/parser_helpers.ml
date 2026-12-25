(** Auxiliary exceptions and helpers raised from semantic actions in
    {!Parser}. Kept separate to avoid embedding error logic inside the
    Menhir grammar file. *)

(** Raised by a [Int<a..b>] production when [a > b] (an empty interval).
    The catch in {!Lambda_rtool.parse_string} converts this to a parse
    error with a position. *)
exception Empty_range

(** Raised by a [String<len R>] or [List<len R, T>] production when [R]'s
    lower bound is negative. The catch in {!Lambda_rtool.parse_string}
    converts this to a parse error with a position. *)
exception Negative_length

(** Raised by a [String<pat=NAME>] production when [NAME] is not in the
    frozen Pattern library. Carries the offending name for the error message. *)
exception Unknown_pattern of string

(** Raised when a [coercion] declaration carries a non-empty effect set.
    Coercions must be Pure (SPEC §4.2.5). Carries the coercion name. *)
exception Coercion_not_pure of string

(** Raised when a [sanitizer] declaration carries a non-empty effect set.
    Sanitizers must be Pure (SPEC §4.2.6). Carries the sanitizer name. *)
exception Sanitizer_not_pure of string

(** Raised when a [sanitizer]'s output type is not the required shape
    [Result<String<sink=S[P]>, ε>]. Carries the sanitizer name. *)
exception Sanitizer_bad_output of string

(** Raised when a [coercion]'s input refinement is trivial (top or bottom on
    every component). Coercions are not [dangerously_assert_brand] in
    disguise (SPEC §4.2.5). Carries the coercion name. *)
exception Coercion_trivial_input of string

(** Raised when an unknown sink name or sink-position name is encountered.
    Carries the offending name. *)
exception Unknown_sink_position of string

(** Raised when [dangerously_assert_sink] targets a [Template] or [Final]
    position. Per SPEC §4.2.6, these are parse-rejected: [Template] is
    introduced only by [trusted "..."] literals, [Final] is produced only
    by [template_S] combinators; an assertion at either position would
    bypass the structural mediation. Carries a human-readable message. *)
exception Invalid_assert_sink_position of string

(** Resolves a (sink_name, position_name) pair to a [Refine.sink_position].
    [position_name = None] means the bare [<sink=S>] shorthand, which
    elaborates to [S[Final]] for sinks that have a Final position (SPEC
    §4.2.6). Fails with [Unknown_sink_position] for invalid combinations. *)
let resolve_sink_position sink_name position_opt fragment_arg =
  match sink_name, position_opt, fragment_arg with
  (* Bare sink name (Final shorthand). Currently only SQL has a Final
     position; other sinks must explicitly specify a position. *)
  | "SQL", None, _ -> Refine.SqlFinal
  (* SQL fragments: Fragment(Literal), Fragment(Identifier), etc. *)
  | "SQL", Some "Fragment", Some "Literal" -> Refine.SqlFragmentLiteral
  | "SQL", Some "Fragment", Some "Identifier" -> Refine.SqlFragmentIdentifier
  | "SQL", Some "Fragment", Some "Keyword" -> Refine.SqlFragmentKeyword
  | "SQL", Some "Fragment", Some "OrderDirection" -> Refine.SqlFragmentOrderDirection
  | "SQL", Some "Fragment", Some "NumericLiteral" -> Refine.SqlFragmentNumericLiteral
  | "SQL", Some "Fragment", Some "LikePattern" -> Refine.SqlFragmentLikePattern
  | "SQL", Some "Template", None -> Refine.SqlTemplate
  | "SQL", Some "Final", None -> Refine.SqlFinal
  (* Shell positions *)
  | "Shell", Some "DoubleQuoted", None -> Refine.ShellDoubleQuoted
  | "Shell", Some "SingleQuoted", None -> Refine.ShellSingleQuoted
  | "Shell", Some "Unquoted", None -> Refine.ShellUnquoted
  (* ArgV has no positions *)
  | "ArgV", None, _ -> Refine.NoPosition
  (* HTML positions *)
  | "HTML", Some "Body", None -> Refine.HtmlBody
  | "HTML", Some "AttrDoubleQuoted", None -> Refine.HtmlAttrDoubleQuoted
  | "HTML", Some "AttrSingleQuoted", None -> Refine.HtmlAttrSingleQuoted
  | "HTML", Some "AttrUnquoted", None -> Refine.HtmlAttrUnquoted
  | "HTML", Some "EventHandler", None -> Refine.HtmlEventHandler
  | "HTML", Some "URL", None -> Refine.HtmlURL
  | "HTML", Some "Script", None -> Refine.HtmlScript
  | "HTML", Some "ScriptJSON", None -> Refine.HtmlScriptJSON
  | "HTML", Some "Style", None -> Refine.HtmlStyle
  | "HTML", Some "Comment", None -> Refine.HtmlComment
  | "HTML", Some "IframeSrcdoc", None -> Refine.HtmlIframeSrcdoc
  (* URL positions *)
  | "URL", Some "Scheme", None -> Refine.UrlScheme
  | "URL", Some "Authority", None -> Refine.UrlAuthority
  | "URL", Some "UserInfo", None -> Refine.UrlUserInfo
  | "URL", Some "Path", None -> Refine.UrlPath
  | "URL", Some "Query", None -> Refine.UrlQuery
  | "URL", Some "Fragment", None -> Refine.UrlFragment
  (* Path *)
  | "Path", Some "Component", None -> Refine.PathComponent
  | _ ->
    let pos_str = match position_opt, fragment_arg with
      | None, _ -> "<bare>"
      | Some p, None -> p
      | Some p, Some a -> Printf.sprintf "%s(%s)" p a
    in
    raise (Unknown_sink_position
             (Printf.sprintf "%s[%s]" sink_name pos_str))
