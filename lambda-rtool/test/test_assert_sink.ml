(** Tests for [dangerously_assert_sink] (SPEC §4.2.6).

    The form is the per-call escape hatch. Surface syntax:

        dangerously_assert_sink ( <value-expr> ,
                                  S[P] ,
                                  "justification" ,
                                  "reviewer" )

    - Both justification and reviewer must be string literals (parser
      enforces).
    - The position must be explicit (no bare-S form except the
      already-position-less ArgV).
    - S[Template] and S[Final] are parse-rejected.
    - Result type: [String<sink=S[P]>].
    - Effect: [Audit] (propagates so pure functions cannot transitively
      contain a sink assertion).

    This commit ships the core form and effect propagation; strict-mode
    justification regex / reviewer non-empty / per-program count
    thresholds are deferred to follow-on commits. *)

open Lambda_rtool

let parse_only s =
  Lambda_rtool.parse_string s

let parse_and_check s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    match Typing.check_program prog with
    | Error errs -> Error (`Type errs)
    | Ok (ty, eff) -> Ok (ty, eff)

let should_typecheck s () =
  match parse_and_check s with
  | Ok _ -> ()
  | Error (`Parse e) -> Alcotest.fail ("Parse error: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Type error: " ^ msg)

let should_typecheck_with_audit_eff s () =
  match parse_and_check s with
  | Ok (_, eff) ->
    if not (Effects.mem Effects.Audit eff) then
      Alcotest.fail
        ("Expected Audit effect in result effect set, got: "
         ^ Effects.show eff)
  | Error (`Parse e) -> Alcotest.fail ("Parse error: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Type error: " ^ msg)

let should_fail_parse_with ~contains s () =
  match parse_only s with
  | Error msg ->
    let nl = String.length contains and ml = String.length msg in
    let rec find i =
      if i + nl > ml then false
      else if String.sub msg i nl = contains then true
      else find (i + 1)
    in
    if not (find 0) then
      Alcotest.fail
        ("Expected parse error containing '" ^ contains ^ "', got: " ^ msg)
  | Ok _ ->
    Alcotest.fail
      ("Expected parse error containing '" ^ contains ^ "', but parsed OK")

let should_fail_type_with pred desc s () =
  match parse_and_check s with
  | Error (`Type errs) ->
    if List.exists pred errs then ()
    else
      let msg = String.concat "\n" (List.map Typing.format_error errs) in
      Alcotest.fail ("Expected " ^ desc ^ " but got:\n" ^ msg)
  | Error (`Parse e) -> Alcotest.fail ("Parse error: " ^ e)
  | Ok (ty, _) ->
    Alcotest.fail ("Expected " ^ desc ^ " but got: " ^ Syntax.show_ty ty)

let is_type_mismatch = function
  | Typing.TypeMismatch _ -> true | _ -> false

let is_effect_violation = function
  | Typing.EffectViolation _ -> true | _ -> false

(* === Basic form: typechecks and produces the asserted sink-tagged type === *)

let test_assert_sink_basic_typechecks () =
  should_typecheck {|
    let raw_value = "user-input" in
    let sql_safe =
      dangerously_assert_sink(raw_value,
                              SQL[Fragment(Literal)],
                              "SEC-1234",
                              "reviewer@example.com") in
    sql_safe
  |} ()

(* === Audit effect propagates === *)

let test_assert_sink_emits_audit_effect () =
  should_typecheck_with_audit_eff {|
    dangerously_assert_sink("x",
                            SQL[Fragment(Literal)],
                            "SEC-1234",
                            "alice")
  |} ()

(* === Audit effect prevents calls inside Pure functions (SPEC §4.2.6
       "pure functions cannot transitively call dangerously_assert_sink") === *)

let test_assert_sink_inside_pure_lambda_rejected () =
  (* A Pure-typed callback that contains dangerously_assert_sink emits
     Audit, which is not subset of {Pure}; the existing arrow-effect
     check at the application site fires. *)
  should_fail_type_with is_effect_violation
    "EffectViolation (Audit not in Pure)"
    {|
      tool higher: {f: String<raw> -{Pure}-> String<sink=SQL[Fragment(Literal)]>}
                    -{Read}-> Unit;
      let unsafe = fn x: String<raw> =>
        dangerously_assert_sink(x,
                                SQL[Fragment(Literal)],
                                "SEC-1234",
                                "alice") in
      match exec tool higher {f = unsafe} { Ok(_) => "ok", Err(e) => e }
    |} ()

(* === Result flows into a tool param typed <sink=S> === *)

let test_assert_sink_result_flows_to_sink_param () =
  (* The asserted Final-equivalent value flows into a tool boundary
     once promoted via template_sql. Direct flow into <sink=SQL>
     (which elaborates to S[Final]) is rejected by SPEC §4.2.6
     position invariance; the assertion produces Fragment(Literal),
     not Final. So we test the Fragment case flowing into a Fragment
     position. *)
  should_typecheck {|
    tool consume_lit: {q: String<sink=SQL[Fragment(Literal)]>} -{Write}-> Unit;
    let asserted =
      dangerously_assert_sink("user-supplied",
                              SQL[Fragment(Literal)],
                              "SEC-1234",
                              "alice") in
    match exec tool consume_lit {q = asserted}
      { Ok(_) => "ok", Err(e) => e }
  |} ()

(* === Position-tag parse-time rejections === *)

let test_assert_sink_template_position_rejected () =
  should_fail_parse_with
    ~contains:"Template"
    {|
      dangerously_assert_sink("x",
                              SQL[Template],
                              "SEC-1234",
                              "alice")
    |} ()

let test_assert_sink_final_position_rejected () =
  should_fail_parse_with
    ~contains:"Final"
    {|
      dangerously_assert_sink("x",
                              SQL[Final],
                              "SEC-1234",
                              "alice")
    |} ()

(* === Non-literal justification/reviewer parse-rejected === *)

let test_assert_sink_non_literal_justification_rejected () =
  (* The parser rule only accepts STRING tokens for justification and
     reviewer. A variable in justification position is a parse error. *)
  should_fail_parse_with
    ~contains:"Parse error"
    {|
      let j = "SEC-1234" in
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              j,
                              "alice")
    |} ()

let test_assert_sink_non_literal_reviewer_rejected () =
  should_fail_parse_with
    ~contains:"Parse error"
    {|
      let r = "alice" in
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "SEC-1234",
                              r)
    |} ()

(* === Inner value must be String === *)

let test_assert_sink_non_string_inner_rejected () =
  should_fail_type_with is_type_mismatch
    "TypeMismatch (Int into dangerously_assert_sink)"
    {|
      dangerously_assert_sink(42,
                              SQL[Fragment(Literal)],
                              "SEC-1234",
                              "alice")
    |} ()

(* === Reaches sink positions across multiple sink families === *)

let test_assert_sink_html_body () =
  should_typecheck {|
    tool render: {body: String<sink=HTML[Body]>} -{Write}-> Unit;
    let asserted =
      dangerously_assert_sink("<p>untrusted</p>",
                              HTML[Body],
                              "SEC-1234",
                              "alice") in
    match exec tool render {body = asserted}
      { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_assert_sink_argv () =
  (* ArgV is the position-less sink; the parser accepts bare ArgV. *)
  should_typecheck {|
    tool spawn: {arg: String<sink=ArgV>} -{Write}-> Unit;
    let asserted =
      dangerously_assert_sink("--flag=value",
                              ArgV,
                              "SEC-1234",
                              "alice") in
    match exec tool spawn {arg = asserted}
      { Ok(_) => "ok", Err(e) => e }
  |} ()

(* === Position-downgrade is allowed (and audited).
       SPEC §4.2.6 framing: a deployer might reasonably re-tag an
       already-sink-tagged String to a different position via the hatch
       (e.g., re-asserting a Final value as Fragment for further
       composition). The Audit effect captures the assertion for review;
       the type system doesn't forbid the structural downgrade. Round-9
       P2 regression: lock in this design choice. === *)
let test_assert_sink_can_downgrade_final_to_fragment () =
  should_typecheck_with_audit_eff {|
    let final_v = template_sql
      (trusted "SELECT ?:Identifier" : String<sink=SQL[Template]>)
      [sql_ident_frag (trusted "users" :
                        String<sink=SQL[Fragment(Identifier)]>)] in
    dangerously_assert_sink(final_v,
                            SQL[Fragment(Literal)],
                            "SEC-9999",
                            "alice")
  |} ()

(* === Effect meet-with-Audit:
       round-3's P0 was meet_types using union instead of inter on
       arrow effects. Verify Audit on both branches of an If meets to
       Audit (not lost / not over-included). The if-of-arrows scenario
       hands the meeting arrow to a Pure-typed param, which must be
       rejected (the Audit effect must survive the meet). === *)
let test_audit_survives_arrow_effect_meet () =
  should_fail_type_with is_effect_violation
    "EffectViolation (Audit survives meet of two assert-bearing arrows)"
    {|
      tool higher: {f: String<raw> -{Pure}-> String<sink=SQL[Fragment(Literal)]>}
                    -{Read}-> Unit;
      let cb1 = fn x: String<raw> =>
        dangerously_assert_sink(x,
                                SQL[Fragment(Literal)],
                                "SEC-1",
                                "alice") in
      let cb2 = fn x: String<raw> =>
        dangerously_assert_sink(x,
                                SQL[Fragment(Literal)],
                                "SEC-2",
                                "bob") in
      let chosen = if true then cb1 else cb2 in
      match exec tool higher {f = chosen}
        { Ok(_) => "ok", Err(e) => e }
    |} ()

(* === Strict-mode justification format (SPEC §4.2.6) === *)

let parse_and_check_strict s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    match Typing.check_program ~audit_mode:Typing.Strict prog with
    | Error errs -> Error (`Type errs)
    | Ok r -> Ok r

let should_typecheck_strict s () =
  match parse_and_check_strict s with
  | Ok _ -> ()
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Strict-mode type error: " ^ msg)

let should_fail_strict_with pred desc s () =
  match parse_and_check_strict s with
  | Error (`Type errs) ->
    if List.exists pred errs then ()
    else
      let msg = String.concat "\n" (List.map Typing.format_error errs) in
      Alcotest.fail ("Expected strict-mode " ^ desc ^ " but got:\n" ^ msg)
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Ok _ ->
    Alcotest.fail ("Expected strict-mode " ^ desc ^ " but typecheck OK")

let is_justification_violation = function
  | Typing.JustificationFormatViolation _ -> true | _ -> false

let is_strict_reviewer_empty = function
  | Typing.StrictModeReviewerEmpty _ -> true | _ -> false

let test_strict_accepts_ticket_pattern () =
  should_typecheck_strict {|
    dangerously_assert_sink("x",
                            SQL[Fragment(Literal)],
                            "SEC-1234: vetted by appsec",
                            "alice")
  |} ()

let test_strict_accepts_url () =
  should_typecheck_strict {|
    dangerously_assert_sink("x",
                            SQL[Fragment(Literal)],
                            "see https://example.com/issue/42",
                            "alice")
  |} ()

let test_strict_accepts_signed_off_by () =
  should_typecheck_strict {|
    dangerously_assert_sink("x",
                            SQL[Fragment(Literal)],
                            "Signed-off-by: appsec",
                            "alice")
  |} ()

let test_strict_rejects_padding () =
  should_fail_strict_with is_justification_violation
    "JustificationFormatViolation (plain padding)"
    {|
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "aaaaaaaaaaaaaaaaaaaa",
                              "alice")
    |} ()

let test_strict_rejects_lowercase_ticket () =
  (* Ticket pattern requires uppercase letters per SPEC §4.2.6. *)
  should_fail_strict_with is_justification_violation
    "JustificationFormatViolation (lowercase ticket-like)"
    {|
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "sec-1234 not uppercase",
                              "alice")
    |} ()

let test_strict_rejects_ticket_without_digits () =
  should_fail_strict_with is_justification_violation
    "JustificationFormatViolation (uppercase letters but no digits)"
    {|
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "SEC-NODIGITS",
                              "alice")
    |} ()

let test_strict_rejects_http_only () =
  (* SPEC requires https://; http alone is rejected. *)
  should_fail_strict_with is_justification_violation
    "JustificationFormatViolation (http not https)"
    {|
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "see http://example.com/issue",
                              "alice")
    |} ()

let test_strict_rejects_embedded_ticket_in_word () =
  (* "FOOSEC-1234BAR" should NOT match ticket pattern because the
     ticket needs to be bounded by non-alphanumerics. *)
  should_fail_strict_with is_justification_violation
    "JustificationFormatViolation (ticket embedded in word)"
    {|
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "FOOSEC-1234BAR",
                              "alice")
    |} ()

let test_strict_rejects_empty_reviewer () =
  should_fail_strict_with is_strict_reviewer_empty
    "StrictModeReviewerEmpty"
    {|
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "SEC-1234",
                              "")
    |} ()

let test_strict_accepts_well_formed () =
  should_typecheck_strict {|
    dangerously_assert_sink("x",
                            SQL[Fragment(Literal)],
                            "SEC-1234 vetted by appsec",
                            "Signed-off-by: alice <alice@example.com>")
  |} ()

(* Strict mode flags ALL violations, not just the first. *)
let test_strict_reports_multiple_sites () =
  match parse_and_check_strict {|
    let a = dangerously_assert_sink("x",
                                    SQL[Fragment(Literal)],
                                    "padding-only",
                                    "alice") in
    let b = dangerously_assert_sink("y",
                                    SQL[Fragment(Literal)],
                                    "more padding",
                                    "bob") in
    a
  |} with
  | Error (`Type errs) ->
    let n = List.length (List.filter is_justification_violation errs) in
    if n < 2 then
      Alcotest.fail (Printf.sprintf
        "Expected at least 2 JustificationFormatViolations, got %d" n)
  | _ -> Alcotest.fail "Expected strict-mode failure"

(* Permissive mode (default) accepts the same programs strict mode rejects. *)
let test_permissive_accepts_padding () =
  should_typecheck {|
    dangerously_assert_sink("x",
                            SQL[Fragment(Literal)],
                            "aaaaaaaaaa",
                            "")
  |} ()

(* === Strict-mode count thresholds (SPEC §4.2.6) ===
       K_total = 5 default (strict-mode hard cap ≤ 20).
       K_per_position = 2 default (strict-mode hard cap ≤ 5). *)

let is_total_count_exceeded = function
  | Typing.StrictModeAssertCountExceeded _ -> true | _ -> false

let is_position_count_exceeded = function
  | Typing.StrictModeAssertPositionCountExceeded _ -> true | _ -> false

(* Build a program with [n] dangerously_assert_sink calls all targeting
   the same (sink, position). Each call has a unique justification so
   the format check passes; the test isolates the count threshold. *)
let nth_assert i =
  Printf.sprintf
    "dangerously_assert_sink(\"v%d\", \
       SQL[Fragment(Literal)], \"SEC-%04d\", \"alice\")" i i

let chain_n n =
  (* let v0 = ... in let v1 = ... in ... v0; chain n bindings. *)
  let buf = Buffer.create 256 in
  for i = 0 to n - 1 do
    Buffer.add_string buf
      (Printf.sprintf "let v%d = %s in " i (nth_assert i))
  done;
  Buffer.add_string buf "v0";
  Buffer.contents buf

(* Per-position count test uses *distinct* sink names per call so only
   K_total fires; per-position uses identical positions. We control
   which threshold we're testing by varying the position. *)
let nth_assert_distinct_positions i =
  let positions = [|
    "Literal"; "Identifier"; "Keyword"; "NumericLiteral"; "LikePattern";
  |] in
  let pos = positions.(i mod Array.length positions) in
  Printf.sprintf
    "dangerously_assert_sink(\"v%d\", \
       SQL[Fragment(%s)], \"SEC-%04d\", \"alice\")" i pos i

let chain_n_distinct n =
  let buf = Buffer.create 256 in
  for i = 0 to n - 1 do
    Buffer.add_string buf (Printf.sprintf "let v%d = %s in " i
                             (nth_assert_distinct_positions i))
  done;
  Buffer.add_string buf "v0";
  Buffer.contents buf

let test_strict_total_count_5_ok () =
  (* 5 calls = K_total. Should pass (the threshold is "more than"). *)
  should_typecheck_strict (chain_n_distinct 5) ()

let test_strict_total_count_6_rejects () =
  should_fail_strict_with is_total_count_exceeded
    "StrictModeAssertCountExceeded (6 > 5)"
    (chain_n_distinct 6) ()

(* Per-position threshold: 2 calls at SAME (S, P) is OK, 3 is rejected. *)
let test_strict_per_position_count_2_ok () =
  should_typecheck_strict (chain_n 2) ()

let test_strict_per_position_count_3_rejects () =
  (* 3 same-position calls. With distinct unique justifications so the
     format check doesn't fire instead. *)
  should_fail_strict_with is_position_count_exceeded
    "StrictModeAssertPositionCountExceeded (3 > 2 at SQL[Fragment(Literal)])"
    (chain_n 3) ()

(* Round-10 P1 regression: per-position diagnostic must point to the
   FIRST source-order site so the deployer can clean up forward.
   The previous implementation incorrectly used [List.nth (length-1)]
   which selected the last source-order site. *)
let test_strict_per_position_loc_is_first_site () =
  match parse_and_check_strict (chain_n 3) with
  | Error (`Type errs) ->
    let pos_errs = List.filter (function
      | Typing.StrictModeAssertPositionCountExceeded _ -> true
      | _ -> false) errs
    in
    (match pos_errs with
     | [Typing.StrictModeAssertPositionCountExceeded { loc; _ }] ->
       (* chain_n produces "let v0 = <first> in let v1 = <second> in
          let v2 = <third> in v0" all on a single line, but with our
          test fixture which uses a buffer, all three are on line 1.
          So we need a multiline fixture to disambiguate. The test
          [test_strict_per_position_loc_is_first_site_multiline] below
          exercises that. Here we just verify line is reported (and
          equal to the line of v0 if the fixture is line-uniform). *)
       Alcotest.(check int)
         "loc is at column 10 (start of v0's RHS)"
         10 loc.start_col
     | _ -> Alcotest.fail "Expected exactly one position-count error")
  | _ -> Alcotest.fail "Expected strict-mode failure"

(* Multiline variant: three sites on three separate lines. The
   diagnostic loc must be line 1 (first site), not line 3 (last). *)
let test_strict_per_position_loc_is_first_site_multiline () =
  let src =
    "let v0 = " ^ nth_assert 0 ^ " in\n"
    ^ "let v1 = " ^ nth_assert 1 ^ " in\n"
    ^ "let v2 = " ^ nth_assert 2 ^ " in\n"
    ^ "v0"
  in
  match parse_and_check_strict src with
  | Error (`Type errs) ->
    let pos_errs = List.filter (function
      | Typing.StrictModeAssertPositionCountExceeded _ -> true
      | _ -> false) errs
    in
    (match pos_errs with
     | [Typing.StrictModeAssertPositionCountExceeded { loc; _ }] ->
       Alcotest.(check int)
         "diagnostic points at line 1 (first site), not line 3"
         1 loc.start_line
     | _ -> Alcotest.fail "Expected exactly one position-count error")
  | _ -> Alcotest.fail "Expected strict-mode failure"

(* === Deployer-config knob (SPEC §4.2.6 thresholds, deferred from #34) ===
   The deployer can widen [K_total] / [K_per_position] up to the SPEC's
   hard caps (20 and 5). Lower values are also allowed (tighter than
   the default). Values above the hard caps are rejected at startup. *)

let parse_and_check_strict_thresholds total per s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    let thresholds : Typing.strict_thresholds =
      { k_total = total; k_per_position = per } in
    match Typing.check_program ~audit_mode:Typing.Strict
            ~thresholds prog with
    | Error errs -> Error (`Type errs)
    | Ok r -> Ok r

let test_threshold_widening_total_to_10_admits_8 () =
  (* 8 distinct-position calls. Default K_total = 5 would reject; with
     widened k_total = 10, this passes. *)
  match parse_and_check_strict_thresholds 10 5 (chain_n_distinct 8) with
  | Ok _ -> ()
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("widened total should accept 8 calls: " ^ msg)
  | Error (`Parse e) -> Alcotest.fail ("parse: " ^ e)

let test_threshold_widening_total_caps_at_hard_max () =
  (* Hard cap is 20. A request for k_total = 21 must be rejected. *)
  let raised =
    try
      let _ = Typing.check_program ~audit_mode:Typing.Strict
        ~thresholds:{ k_total = 21; k_per_position = 2 }
        { tools = []; brands = []; coercions = []; sanitizers = [];
          trusted_sources = [];
          body = Syntax.Int (Syntax.dummy_loc, 0) }
      in false
    with Failure _ -> true
  in
  Alcotest.(check bool) "k_total > 20 raises" true raised

let test_threshold_widening_per_position_to_5_admits_5 () =
  match parse_and_check_strict_thresholds 20 5 (chain_n 5) with
  | Ok _ -> ()
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("widened per-position should accept 5 calls: " ^ msg)
  | Error (`Parse e) -> Alcotest.fail ("parse: " ^ e)

let test_threshold_widening_per_position_caps_at_hard_max () =
  (* Hard cap is 5. A request for k_per_position = 6 must be rejected. *)
  let raised =
    try
      let _ = Typing.check_program ~audit_mode:Typing.Strict
        ~thresholds:{ k_total = 5; k_per_position = 6 }
        { tools = []; brands = []; coercions = []; sanitizers = [];
          trusted_sources = [];
          body = Syntax.Int (Syntax.dummy_loc, 0) }
      in false
    with Failure _ -> true
  in
  Alcotest.(check bool) "k_per_position > 5 raises" true raised

let test_threshold_default_unchanged () =
  (* Without widening, 6 distinct-position calls still rejects (K=5). *)
  match parse_and_check_strict (chain_n_distinct 6) with
  | Error (`Type errs) when
    List.exists (function
      | Typing.StrictModeAssertCountExceeded _ -> true
      | _ -> false) errs -> ()
  | _ -> Alcotest.fail "default K_total = 5 should still reject 6 calls"

(* Review-pass P1: [0] is a meaningful threshold meaning "forbid all
   dangerously_assert_sink calls". Earlier the CLI sentinel was [0 =
   default], which conflated this case with "flag not provided". We
   verify [k_total = 0] is honoured at the library boundary (the CLI
   sentinel is now [-1]). *)
let test_threshold_zero_forbids_any_assert () =
  (* Any single dangerously_assert_sink call should fail with k_total = 0. *)
  let src = nth_assert_distinct_positions 0 in
  match parse_and_check_strict_thresholds 0 0 src with
  | Error (`Type errs) when
    List.exists (function
      | Typing.StrictModeAssertCountExceeded _ -> true
      | _ -> false) errs -> ()
  | _ -> Alcotest.fail "k_total = 0 should reject any assert site"

(* Review-pass P1: negative threshold is rejected at startup. *)
let test_threshold_negative_rejected () =
  let raised =
    try
      let _ = Typing.check_program ~audit_mode:Typing.Strict
        ~thresholds:{ k_total = -1; k_per_position = 2 }
        { tools = []; brands = []; coercions = []; sanitizers = [];
          trusted_sources = [];
          body = Syntax.Int (Syntax.dummy_loc, 0) }
      in false
    with Failure _ -> true
  in
  Alcotest.(check bool) "negative k_total raises" true raised

(* Round-11 P2-1 regression: when a single site has BOTH a justification
   format violation AND an empty reviewer, the diagnostic order should
   place the justification violation before the reviewer violation
   (matching the textual order of the call-site arguments). *)
let test_strict_per_site_order_just_before_rev () =
  match parse_and_check_strict {|
    dangerously_assert_sink("x",
                            SQL[Fragment(Literal)],
                            "padding",
                            "")
  |} with
  | Error (`Type errs) ->
    (match errs with
     | Typing.JustificationFormatViolation _
       :: Typing.StrictModeReviewerEmpty _ :: _ -> ()
     | _ ->
       let names = List.map Typing.format_error errs in
       Alcotest.fail
         (Printf.sprintf "Expected [JustificationFormatViolation; \
                          StrictModeReviewerEmpty; ...] order, got: %s"
            (String.concat " | " names)))
  | _ -> Alcotest.fail "Expected strict-mode failure"

(* Round-10 P2-H regression: a whitespace-only reviewer should be
   treated as empty (defeats audit purpose). *)
let test_strict_rejects_whitespace_only_reviewer () =
  should_fail_strict_with is_strict_reviewer_empty
    "StrictModeReviewerEmpty (whitespace-only)"
    {|
      dangerously_assert_sink("x",
                              SQL[Fragment(Literal)],
                              "SEC-1234",
                              "   ")
    |} ()

(* Permissive mode allows arbitrary counts. *)
let test_permissive_unbounded_counts_ok () =
  should_typecheck (chain_n 10) ()

(* === Runtime: refinements erased, value flows through === *)

let run_string s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    match Typing.check_program prog with
    | Error errs -> Error (`Type errs)
    | Ok _ ->
      match Eval.eval_program prog with
      | Error e -> Error (`Runtime e)
      | Ok v -> Ok v

let expect_value pred desc s () =
  match run_string s with
  | Ok v ->
    if pred v then ()
    else Alcotest.fail
      ("Expected " ^ desc ^ ", got: " ^ Eval.string_of_value v)
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Type: " ^ msg)
  | Error (`Runtime e) ->
    Alcotest.fail ("Runtime: " ^ Eval.pretty_runtime_error e)

let is_vstring s = function Eval.VString s' -> s = s' | _ -> false

let test_assert_sink_runtime_passthrough () =
  expect_value (is_vstring "user-input") "VString \"user-input\""
    {|
      dangerously_assert_sink("user-input",
                              SQL[Fragment(Literal)],
                              "SEC-1234",
                              "alice")
    |} ()

(* === Test suite === *)

let () =
  Alcotest.run "assert_sink" [
    "basic", [
      "typechecks", `Quick, test_assert_sink_basic_typechecks;
      "emits-audit-effect", `Quick, test_assert_sink_emits_audit_effect;
      "result-flows-to-sink-param", `Quick,
        test_assert_sink_result_flows_to_sink_param;
    ];
    "audit-propagation", [
      "rejected-inside-pure-lambda", `Quick,
        test_assert_sink_inside_pure_lambda_rejected;
      "audit-survives-arrow-effect-meet", `Quick,
        test_audit_survives_arrow_effect_meet;
    ];
    "downgrade", [
      "final-to-fragment-allowed-and-audited", `Quick,
        test_assert_sink_can_downgrade_final_to_fragment;
    ];
    "parse-rejections", [
      "template-position", `Quick,
        test_assert_sink_template_position_rejected;
      "final-position", `Quick,
        test_assert_sink_final_position_rejected;
      "non-literal-justification", `Quick,
        test_assert_sink_non_literal_justification_rejected;
      "non-literal-reviewer", `Quick,
        test_assert_sink_non_literal_reviewer_rejected;
    ];
    "type-rejections", [
      "non-string-inner", `Quick, test_assert_sink_non_string_inner_rejected;
    ];
    "multi-sink", [
      "html-body", `Quick, test_assert_sink_html_body;
      "argv", `Quick, test_assert_sink_argv;
    ];
    "strict-justification", [
      "accepts-ticket-pattern", `Quick, test_strict_accepts_ticket_pattern;
      "accepts-url", `Quick, test_strict_accepts_url;
      "accepts-signed-off-by", `Quick, test_strict_accepts_signed_off_by;
      "rejects-padding", `Quick, test_strict_rejects_padding;
      "rejects-lowercase-ticket", `Quick,
        test_strict_rejects_lowercase_ticket;
      "rejects-ticket-without-digits", `Quick,
        test_strict_rejects_ticket_without_digits;
      "rejects-http-only", `Quick, test_strict_rejects_http_only;
      "rejects-embedded-ticket", `Quick,
        test_strict_rejects_embedded_ticket_in_word;
      "accepts-well-formed", `Quick, test_strict_accepts_well_formed;
    ];
    "strict-reviewer", [
      "rejects-empty", `Quick, test_strict_rejects_empty_reviewer;
    ];
    "strict-aggregation", [
      "reports-multiple-sites", `Quick, test_strict_reports_multiple_sites;
    ];
    "permissive-mode", [
      "accepts-padding-and-empty-reviewer", `Quick,
        test_permissive_accepts_padding;
      "unbounded-counts-ok", `Quick,
        test_permissive_unbounded_counts_ok;
    ];
    "strict-count-thresholds", [
      "total-count-5-ok", `Quick, test_strict_total_count_5_ok;
      "total-count-6-rejects", `Quick, test_strict_total_count_6_rejects;
      "per-position-count-2-ok", `Quick,
        test_strict_per_position_count_2_ok;
      "per-position-count-3-rejects", `Quick,
        test_strict_per_position_count_3_rejects;
      "per-position-loc-is-first-site", `Quick,
        test_strict_per_position_loc_is_first_site;
      "per-position-loc-is-first-site-multiline", `Quick,
        test_strict_per_position_loc_is_first_site_multiline;
    ];
    "deployer-config-thresholds", [
      "widen-total-to-10-admits-8", `Quick,
        test_threshold_widening_total_to_10_admits_8;
      "widen-total-above-cap-rejects", `Quick,
        test_threshold_widening_total_caps_at_hard_max;
      "widen-per-position-to-5-admits-5", `Quick,
        test_threshold_widening_per_position_to_5_admits_5;
      "widen-per-position-above-cap-rejects", `Quick,
        test_threshold_widening_per_position_caps_at_hard_max;
      "default-thresholds-unchanged", `Quick,
        test_threshold_default_unchanged;
      "zero-threshold-forbids-any-assert", `Quick,
        test_threshold_zero_forbids_any_assert;
      "negative-threshold-rejected", `Quick,
        test_threshold_negative_rejected;
    ];
    "strict-reviewer-trim", [
      "rejects-whitespace-only", `Quick,
        test_strict_rejects_whitespace_only_reviewer;
    ];
    "strict-error-order", [
      "per-site-just-before-rev", `Quick,
        test_strict_per_site_order_just_before_rev;
    ];
    "runtime", [
      "passthrough", `Quick, test_assert_sink_runtime_passthrough;
    ];
  ]
