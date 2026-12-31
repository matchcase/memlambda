(** Audit subcommand (SPEC §5.4 condition 6, §4.2.5, §4.2.6, §4.2.7).

    [lambda_rtool audit FILE] enumerates the trust-boundary frontier of a
    program: every declaration and term whose review is part of the
    deployment-discipline corollary (T13). The closed family of
    sink-introducing keywords ([sanitizer], [coercion], [template_S],
    SQL fragment intro forms) is listed alongside the open user-declared
    sites ([trusted "..."] literals, [dangerously_assert_sink], and
    user [let]/[fn] binders whose parameter type carries [<sink=S[P]>])
    so the deployer review can run against a single audit table.

    [lambda_rtool audit-coercions FILE] is the [coercion]-only restriction
    (SPEC §4.2.5) and adds a flag for Brand→Brand re-labelings. *)

(** Categories of audit-listed sites. *)
type kind =
  | KSanitizer
  | KCoercion
  | KTrustedSource
  | KTrustedLiteral
  | KSqlFragmentIntro
  | KTemplateCombinator
  | KAssertSink
  | KSinkLambdaBinder

val kind_label : kind -> string

(** A single audit-listed site. *)
type site = {
  kind : kind;
  loc : Syntax.loc;
  name : string;
  (** Site-specific identifier: binder/declaration name, or a
      conventional label like ["trusted"], ["template_sql"], etc. *)

  detail : string;
  (** Human-readable extra info (input/output type, sink+position, etc.). *)

  brand_to_brand : bool;
  (** Coercion-only: true iff both input and output carry a Brand
      refinement (the [audit-coercions] flagged case). *)

  attested : bool;
  (** True iff the site is one of the closed forms whose attestation
      is structural (sanitizer/coercion/trusted_source/trusted/sql_*_frag/
      template_sql); i.e. attestation is the declaration itself. False
      for [DangerouslyAssertSink] and [SinkLambdaBinder] which require an
      [// audited: ...] comment in the source under [--require-attestation]. *)
}

(** Walk a program and return every audit-listed site, in source order. *)
val collect : Syntax.program -> site list

(** Subset of [collect] limited to [KCoercion] sites. *)
val collect_coercions : Syntax.program -> site list

(** Render a list of sites as a plain-text report (one row per site). *)
val pretty : site list -> string

(** JSON serialisation for [--json] output. *)
val to_json : site list -> Yojson.Basic.t

(** Given the original source text and a list of sites, return the subset
    of sites that {b require} an [// audited: <reviewer>, <date>, <ticket-id>]
    comment but lack one within the two-line window above their start line.

    Sites with [attested = true] are skipped (their attestation is the
    structural declaration); only [KAssertSink] and [KSinkLambdaBinder]
    are checked. SPEC §5.4 condition 6 ([--require-attestation]). *)
val missing_attestation : source:string -> site list -> site list

(** [filter_changed_lines lines sites] keeps only sites whose [start_line]
    is one of the integers in [lines]. SPEC §5.4 condition 6
    ([--diff <ref>]): the deployer reviews only the audit rows that
    overlap with the working-tree diff against [<ref>], so a long-lived
    program does not require re-review of every existing site on each
    PR. *)
val filter_changed_lines : int list -> site list -> site list

(** [parse_unified_diff out] extracts the set of "added" line numbers
    from [git diff --unified=0]-formatted output. Hunk headers
    [@@ -a,b +c,d @@] contribute lines [c .. c + (max d 1) - 1] (a
    [d=0] header denotes a pure deletion in the new file and contributes
    nothing). Other hunk lines are ignored; we only need the line set,
    not the actual content. The result is unsorted and may contain
    duplicates; pass through [List.sort_uniq compare] if needed. *)
val parse_unified_diff : string -> int list
