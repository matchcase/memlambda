(** Tests for [Audit.collect] / [Audit.collect_coercions] / [Audit.pretty]
    / [Audit.to_json] / [Audit.missing_attestation] (SPEC §5.4 condition 6,
    §4.2.5, §4.2.6, §4.2.7).

    Each test parses a minimal program, runs the audit walker, and asserts
    properties of the result (which sites are present, their kinds, and
    site-specific details such as Brand->Brand flagging). *)

open Lambda_rtool

let parse_or_fail s =
  match Lambda_rtool.parse_string s with
  | Error e -> Alcotest.failf "parse failed: %s\n---\n%s" e s
  | Ok prog -> prog

let kinds sites =
  List.map (fun (s : Audit.site) -> Audit.kind_label s.kind) sites

let count_kind k sites =
  List.length (List.filter (fun (s : Audit.site) -> s.kind = k) sites)

let names_of_kind k sites =
  sites
  |> List.filter (fun (s : Audit.site) -> s.kind = k)
  |> List.map (fun (s : Audit.site) -> s.name)

(* === Empty program: no sites ============================================= *)

let test_empty_program () =
  let prog = parse_or_fail "0" in
  let sites = Audit.collect prog in
  Alcotest.(check (list string)) "no sites" [] (kinds sites)

(* === Each individual site kind =========================================== *)

let test_coercion_listed () =
  let src = {|
    brand UserId : Int;
    coercion mark_user : Int<0..> -{Pure}-> Int<:UserId>;
    0
  |} in
  let prog = parse_or_fail src in
  let sites = Audit.collect prog in
  Alcotest.(check int) "one coercion site" 1 (count_kind Audit.KCoercion sites);
  Alcotest.(check (list string)) "named mark_user"
    ["mark_user"] (names_of_kind Audit.KCoercion sites)

let test_sanitizer_listed () =
  let src = {|
    sanitizer escape_sql : String<raw> -{Pure}->
      Result<String<sink=SQL[Fragment(Literal)]>, String<{"BadInput"}>>;
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "one sanitizer site" 1 (count_kind Audit.KSanitizer sites);
  Alcotest.(check (list string)) "named escape_sql"
    ["escape_sql"] (names_of_kind Audit.KSanitizer sites)

let test_trusted_source_direct_listed () =
  let src = {|
    trusted_source app_const : String<sink=SQL[Fragment(Literal)]>
      from env "APP_CONST";
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "one trusted_source"
    1 (count_kind Audit.KTrustedSource sites)

let test_trusted_source_via_listed () =
  let src = {|
    sanitizer escape_kw : String<raw> -{Pure}->
      Result<String<sink=SQL[Fragment(Keyword)]>, String<{"BadKw"}>>;
    trusted_source kw : String<sink=SQL[Fragment(Keyword)]>
      from env "DB_KW" via escape_kw;
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "one sanitizer + one trusted_source" 1
    (count_kind Audit.KTrustedSource sites);
  let kw_site = List.find (fun (s : Audit.site) ->
    s.kind = Audit.KTrustedSource) sites in
  let needle = "via escape_kw" in
  let has_via =
    let h = kw_site.detail and n = needle in
    let nl = String.length n in
    let rec loop i =
      if i + nl > String.length h then false
      else if String.sub h i nl = n then true
      else loop (i + 1)
    in loop 0
  in
  Alcotest.(check bool) "detail mentions via" true has_via

let test_trusted_literal_listed () =
  let src = {|
    let x = trusted "5" : String<sink=SQL[Fragment(Literal)]> in 0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "one trusted literal"
    1 (count_kind Audit.KTrustedLiteral sites)

let test_sql_fragment_intro_listed () =
  let src = {|
    let f = sql_lit_frag (trusted "1" : String<sink=SQL[Fragment(Literal)]>) in
    let _ = f in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "one fragment intro"
    1 (count_kind Audit.KSqlFragmentIntro sites);
  Alcotest.(check int) "one trusted literal" 1
    (count_kind Audit.KTrustedLiteral sites)

let test_template_combinator_listed () =
  let src = {|
    fn _ : Unit =>
      let tmpl = trusted "SELECT ?:Identifier"
                  : String<sink=SQL[Template]> in
      let id = trusted "users" : String<sink=SQL[Fragment(Identifier)]> in
      template_sql tmpl [sql_ident_frag id]
  |} in
  let prog = parse_or_fail src in
  let sites = Audit.collect prog in
  Alcotest.(check int) "one template combinator"
    1 (count_kind Audit.KTemplateCombinator sites)

let test_dangerously_assert_sink_listed () =
  let src = {|
    let bad = dangerously_assert_sink("foo",
                                      SQL[Fragment(Literal)],
                                      "SEC-1234 see https://example.com",
                                      "alice@team") in
    let _ = bad in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "one assert sink" 1
    (count_kind Audit.KAssertSink sites);
  let s = List.find (fun (s : Audit.site) ->
    s.kind = Audit.KAssertSink) sites in
  Alcotest.(check bool) "not structurally attested" false s.attested

let test_sink_lambda_binder_listed () =
  let src = {|
    let g = fn s : String<sink=SQL[Fragment(Literal)]> => s in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "one sink lambda binder" 1
    (count_kind Audit.KSinkLambdaBinder sites);
  let s = List.find (fun (s : Audit.site) ->
    s.kind = Audit.KSinkLambdaBinder) sites in
  Alcotest.(check bool) "not structurally attested" false s.attested;
  Alcotest.(check string) "binder name is s" "s" s.name

let test_non_sink_lambda_not_listed () =
  let src = {|
    let h = fn x : Int => x in
    let _ = h in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "no sink lambda binders" 0
    (count_kind Audit.KSinkLambdaBinder sites)

(* P1-A regression: sink hidden inside a record field is still flagged. *)
let test_sink_inside_record_param_listed () =
  let src = {|
    let g = fn r : {q: String<sink=SQL[Fragment(Literal)]>} => r in
    let _ = g in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "record-wrapped sink param flagged" 1
    (count_kind Audit.KSinkLambdaBinder sites)

(* P1-A regression: sink hidden inside a List is still flagged. *)
let test_sink_inside_list_param_listed () =
  let src = {|
    let g = fn xs : List String<sink=SQL[Fragment(Literal)]> => xs in
    let _ = g in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  Alcotest.(check int) "list-wrapped sink param flagged" 1
    (count_kind Audit.KSinkLambdaBinder sites)

(* === Brand->Brand coercion is flagged ==================================== *)

let test_brand_to_brand_flagged () =
  let src = {|
    brand A : String;
    brand B : String;
    coercion relabel : String<:A> -{Pure}-> String<:B>;
    0
  |} in
  let cs = Audit.collect_coercions (parse_or_fail src) in
  Alcotest.(check int) "one coercion" 1 (List.length cs);
  match cs with
  | [c] ->
    Alcotest.(check bool) "brand_to_brand flagged" true c.brand_to_brand
  | _ -> Alcotest.fail "expected exactly one coercion site"

let test_non_brand_to_brand_not_flagged () =
  let src = {|
    brand UserId : Int;
    coercion mark_user : Int<0..> -{Pure}-> Int<:UserId>;
    0
  |} in
  let cs = Audit.collect_coercions (parse_or_fail src) in
  match cs with
  | [c] ->
    Alcotest.(check bool) "not brand_to_brand" false c.brand_to_brand
  | _ -> Alcotest.fail "expected exactly one coercion site"

(* === collect_coercions filters to coercions only ========================= *)

let test_collect_coercions_filters () =
  let src = {|
    sanitizer s : String<raw> -{Pure}->
      Result<String<sink=SQL[Fragment(Literal)]>, String<{"E"}>>;
    brand B : Int;
    coercion c : Int<0..> -{Pure}-> Int<:B>;
    0
  |} in
  let prog = parse_or_fail src in
  let all = Audit.collect prog in
  let cs = Audit.collect_coercions prog in
  Alcotest.(check bool) "all has both" true
    (count_kind Audit.KSanitizer all = 1
     && count_kind Audit.KCoercion all = 1);
  Alcotest.(check int) "coercions-only is one" 1 (List.length cs);
  Alcotest.(check int) "no sanitizer in cs" 0
    (count_kind Audit.KSanitizer cs)

(* === Source order of sites =============================================== *)

let test_sites_in_source_order () =
  let src = {|
    sanitizer s : String<raw> -{Pure}->
      Result<String<sink=SQL[Fragment(Literal)]>, String<{"E"}>>;
    brand B : Int;
    coercion c : Int<0..> -{Pure}-> Int<:B>;
    let lit = trusted "0" : String<sink=SQL[Fragment(Literal)]> in
    let _ = lit in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  let sorted_lines = List.map (fun (s : Audit.site) -> s.loc.start_line) sites in
  let rec is_sorted = function
    | [] | [_] -> true
    | a :: (b :: _ as rest) -> a <= b && is_sorted rest
  in
  Alcotest.(check bool) "sites in source order" true (is_sorted sorted_lines)

(* === JSON output structure =============================================== *)

let test_json_includes_required_keys () =
  let src = {|
    let lit = trusted "x" : String<sink=SQL[Fragment(Literal)]> in
    let _ = lit in
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  let j = Audit.to_json sites in
  match j with
  | `List entries ->
    Alcotest.(check int) "one entry" 1 (List.length entries);
    (match List.hd entries with
     | `Assoc fields ->
       List.iter (fun key ->
         if not (List.mem_assoc key fields) then
           Alcotest.failf "missing JSON key: %s" key)
         ["kind"; "name"; "loc"; "detail"; "brand_to_brand"; "attested"]
     | _ -> Alcotest.fail "entry must be an object")
  | _ -> Alcotest.fail "to_json must yield a `List"

(* === Attestation ========================================================= *)

let test_attestation_missing_for_lambda_binder () =
  let src =
{|let g = fn s : String<sink=SQL[Fragment(Literal)]> => s in
0|}
  in
  let sites = Audit.collect (parse_or_fail src) in
  let missing = Audit.missing_attestation ~source:src sites in
  Alcotest.(check int) "one missing attestation" 1 (List.length missing)

let test_attestation_present_above_lambda_binder () =
  (* The attestation comment lives on the line directly above the binder;
     [missing_attestation] looks at start_line and start_line - 1. *)
  let src =
{|// audited: alice, 2026-05-08, SEC-1234
let g = fn s : String<sink=SQL[Fragment(Literal)]> => s in
0|}
  in
  let sites = Audit.collect (parse_or_fail src) in
  let missing = Audit.missing_attestation ~source:src sites in
  Alcotest.(check int) "no missing attestations" 0 (List.length missing)

let test_attestation_present_inline_with_binder () =
  let src =
{|let g = fn s : String<sink=SQL[Fragment(Literal)]> => s in // audited: alice, 2026-05-08, SEC-1234
0|}
  in
  let sites = Audit.collect (parse_or_fail src) in
  let missing = Audit.missing_attestation ~source:src sites in
  Alcotest.(check int) "no missing attestations" 0 (List.length missing)

let test_attestation_invalid_no_comma () =
  (* SPEC requires reviewer, date, and ticket, separated by commas. A
     comment with no comma is obviously malformed; we reject it. *)
  let src =
{|// audited: alice
let g = fn s : String<sink=SQL[Fragment(Literal)]> => s in
0|}
  in
  let sites = Audit.collect (parse_or_fail src) in
  let missing = Audit.missing_attestation ~source:src sites in
  Alcotest.(check int) "missing because no comma" 1 (List.length missing)

(* P1-B regression: only one comma is also malformed (need two for the
   reviewer/date/ticket triple). *)
let test_attestation_invalid_one_comma () =
  let src =
{|// audited: alice, 2026-05-08
let g = fn s : String<sink=SQL[Fragment(Literal)]> => s in
0|}
  in
  let sites = Audit.collect (parse_or_fail src) in
  let missing = Audit.missing_attestation ~source:src sites in
  Alcotest.(check int) "missing because only one comma"
    1 (List.length missing)

let test_attestation_skips_structural_sites () =
  (* Sanitizers/coercions/trusted_source/trusted/sql_*_frag/template_sql are
     [attested = true] structurally; they are skipped by the comment check. *)
  let src =
{|brand B : Int;
coercion c : Int<0..> -{Pure}-> Int<:B>;
let lit = trusted "0" : String<sink=SQL[Fragment(Literal)]> in
let _ = lit in
0|}
  in
  let sites = Audit.collect (parse_or_fail src) in
  let missing = Audit.missing_attestation ~source:src sites in
  Alcotest.(check int) "structural sites skipped" 0 (List.length missing)

let test_attestation_assert_sink_required () =
  let src =
{|let bad = dangerously_assert_sink("foo",
                                   SQL[Fragment(Literal)],
                                   "no attestation: SEC-1234 https://example.com",
                                   "alice@team") in
let _ = bad in
0|}
  in
  let sites = Audit.collect (parse_or_fail src) in
  let missing = Audit.missing_attestation ~source:src sites in
  Alcotest.(check int) "assert_sink without // audited: comment is missing"
    1 (List.length missing)

(* === Diff filtering ====================================================== *)

let test_parse_unified_diff_simple () =
  (* Single hunk adding two lines starting at 5. *)
  let out = "@@ -3,1 +5,2 @@\n+new line A\n+new line B\n" in
  let lines = Audit.parse_unified_diff out in
  let sorted = List.sort_uniq compare lines in
  Alcotest.(check (list int)) "lines 5..6" [5; 6] sorted

let test_parse_unified_diff_no_count () =
  (* Default count of 1 when no comma. *)
  let out = "@@ -10 +12 @@\n+x\n" in
  let lines = Audit.parse_unified_diff out in
  Alcotest.(check (list int)) "single line 12" [12] lines

let test_parse_unified_diff_pure_deletion () =
  (* +c,0 means deletion in the new file; contribute nothing. *)
  let out = "@@ -3,2 +5,0 @@\n-removed\n-removed\n" in
  let lines = Audit.parse_unified_diff out in
  Alcotest.(check (list int)) "no added lines" [] lines

let test_parse_unified_diff_multiple_hunks () =
  let out =
    "@@ -1,1 +1,1 @@\n-old\n+new\n\
     @@ -10,0 +12,3 @@\n+a\n+b\n+c\n" in
  let lines = Audit.parse_unified_diff out in
  let sorted = List.sort_uniq compare lines in
  Alcotest.(check (list int)) "1 + 12..14" [1; 12; 13; 14] sorted

let test_filter_changed_lines () =
  let src = {|
    sanitizer s : String<raw> -{Pure}->
      Result<String<sink=SQL[Fragment(Literal)]>, String<{"E"}>>;
    brand B : Int;
    coercion c : Int<0..> -{Pure}-> Int<:B>;
    let lit = trusted "0" : String<sink=SQL[Fragment(Literal)]> in
    let _ = lit in
    0
  |} in
  let prog = parse_or_fail src in
  let all = Audit.collect prog in
  Alcotest.(check bool) "all has at least 3 sites" true (List.length all >= 3);
  (* Filter to a line that no site lives on. *)
  let none = Audit.filter_changed_lines [9999] all in
  Alcotest.(check int) "no sites on bogus line" 0 (List.length none);
  (* Filter to the exact start line of an existing site. *)
  match all with
  | [] -> Alcotest.fail "expected sites"
  | first :: _ ->
    let kept = Audit.filter_changed_lines [first.loc.start_line] all in
    Alcotest.(check bool) "first site kept" true
      (List.exists (fun (s : Audit.site) ->
         s.loc.start_line = first.loc.start_line) kept)

(* === Tests for [pretty] output (smoke) =================================== *)

let test_pretty_smoke () =
  let src = {|
    brand B : Int;
    coercion c : Int<0..> -{Pure}-> Int<:B>;
    0
  |} in
  let sites = Audit.collect (parse_or_fail src) in
  let s = Audit.pretty sites in
  Alcotest.(check bool) "header present" true
    (String.length s > 0);
  let has_substr h needle =
    let nl = String.length needle in
    let rec loop i =
      if i + nl > String.length h then false
      else if String.sub h i nl = needle then true
      else loop (i + 1)
    in loop 0
  in
  Alcotest.(check bool) "mentions coercion" true (has_substr s "coercion");
  Alcotest.(check bool) "mentions binder name" true (has_substr s "c")

(* === Test suite registration ============================================= *)

let () =
  Alcotest.run "audit" [
    "empty", [
      "no sites for empty program", `Quick, test_empty_program;
    ];
    "kinds", [
      "coercion listed", `Quick, test_coercion_listed;
      "sanitizer listed", `Quick, test_sanitizer_listed;
      "trusted_source direct listed", `Quick, test_trusted_source_direct_listed;
      "trusted_source via listed", `Quick, test_trusted_source_via_listed;
      "trusted literal listed", `Quick, test_trusted_literal_listed;
      "sql fragment intro listed", `Quick, test_sql_fragment_intro_listed;
      "template combinator listed", `Quick, test_template_combinator_listed;
      "dangerously_assert_sink listed", `Quick,
        test_dangerously_assert_sink_listed;
      "sink lambda binder listed", `Quick, test_sink_lambda_binder_listed;
      "non-sink lambda not listed", `Quick, test_non_sink_lambda_not_listed;
      "sink inside record param listed", `Quick,
        test_sink_inside_record_param_listed;
      "sink inside list param listed", `Quick,
        test_sink_inside_list_param_listed;
    ];
    "coercions", [
      "Brand->Brand flagged", `Quick, test_brand_to_brand_flagged;
      "non-Brand->Brand not flagged", `Quick,
        test_non_brand_to_brand_not_flagged;
      "collect_coercions filters", `Quick, test_collect_coercions_filters;
    ];
    "ordering", [
      "sites in source order", `Quick, test_sites_in_source_order;
    ];
    "json", [
      "JSON includes required keys", `Quick, test_json_includes_required_keys;
    ];
    "attestation", [
      "missing for lambda binder", `Quick,
        test_attestation_missing_for_lambda_binder;
      "present above lambda binder", `Quick,
        test_attestation_present_above_lambda_binder;
      "present inline with binder", `Quick,
        test_attestation_present_inline_with_binder;
      "invalid (no comma)", `Quick, test_attestation_invalid_no_comma;
      "invalid (one comma only)", `Quick,
        test_attestation_invalid_one_comma;
      "skips structural sites", `Quick,
        test_attestation_skips_structural_sites;
      "assert_sink requires attestation", `Quick,
        test_attestation_assert_sink_required;
    ];
    "pretty", [
      "smoke", `Quick, test_pretty_smoke;
    ];
    "diff", [
      "parse simple hunk", `Quick, test_parse_unified_diff_simple;
      "parse no-count default", `Quick, test_parse_unified_diff_no_count;
      "parse pure deletion (+c,0) yields nothing", `Quick,
        test_parse_unified_diff_pure_deletion;
      "parse multiple hunks", `Quick, test_parse_unified_diff_multiple_hunks;
      "filter_changed_lines", `Quick, test_filter_changed_lines;
    ];
  ]
