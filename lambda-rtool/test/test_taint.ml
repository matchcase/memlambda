(** Surface-syntax + typing tests for the Taint kind (SPEC §4.2.6). *)

open Lambda_rtool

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

let should_fail_with pred desc s () =
  match parse_and_check s with
  | Error (`Type errs) ->
    if List.exists pred errs then ()
    else
      let msg = String.concat "\n" (List.map Typing.format_error errs) in
      Alcotest.fail ("Expected " ^ desc ^ " but got:\n" ^ msg)
  | Error (`Parse e) -> Alcotest.fail ("Parse error: " ^ e)
  | Ok (ty, _) ->
    Alcotest.fail ("Expected " ^ desc ^ " but got: " ^ Syntax.show_ty ty)

let is_refinement_violation = function
  | Typing.RefinementViolation _ -> true | _ -> false

let is_unannotated_param = function
  | Typing.UnannotatedToolStringParam _ -> true | _ -> false

(* === Parsing taint annotations === *)

let test_parse_raw () =
  match Lambda_rtool.parse_string {|
    tool t: {x: String<raw>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_plaintext () =
  match Lambda_rtool.parse_string {|
    tool t: {x: String<plaintext>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_sink_sql_bare () =
  match Lambda_rtool.parse_string {|
    tool t: {q: String<sink=SQL>} -{Write}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_sink_sql_fragment_literal () =
  match Lambda_rtool.parse_string {|
    tool t: {q: String<sink=SQL[Fragment(Literal)]>} -{Write}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_sink_html_body () =
  match Lambda_rtool.parse_string {|
    tool t: {body: String<sink=HTML[Body]>} -{Write}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_sink_url_scheme () =
  match Lambda_rtool.parse_string {|
    tool t: {url: String<sink=URL[Scheme]>} -{Network}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_sink_argv () =
  match Lambda_rtool.parse_string {|
    tool t: {arg: String<sink=ArgV>} -{Write}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_unknown_sink_position_rejected () =
  match Lambda_rtool.parse_string {|
    tool t: {x: String<sink=SQL[NotARealPosition]>} -{Write}-> Unit;
    "ok"
  |} with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "expected parse error on unknown sink position"

(* === Mandatory tool-param annotation === *)

let test_unannotated_string_param_rejected_in_taint_program () =
  (* Once any tool uses Taint, all String params must be annotated. *)
  should_fail_with is_unannotated_param
    "UnannotatedToolStringParam"
    {|
      tool query: {sql: String<sink=SQL>, name: String} -{Write}-> Unit;
      "ok"
    |}
    ()

let test_all_annotated_passes () =
  should_typecheck {|
    tool query: {sql: String<sink=SQL>, name: String<plaintext>} -{Write}-> Unit;
    "ok"
  |} ()

let test_raw_annotation_satisfies () =
  should_typecheck {|
    tool log: {msg: String<raw>} -{Write}-> Unit;
    tool emit: {evt: String<sink=HTML[Body]>} -{Write}-> Unit;
    "ok"
  |} ()

(* === Sink subtype: anti-chain across positions === *)

let test_distinct_sink_positions_disjoint () =
  should_fail_with is_refinement_violation
    "RefinementViolation (Fragment(Literal) vs Fragment(Identifier))"
    {|
      tool literal_sink: {x: String<sink=SQL[Fragment(Literal)]>} -{Write}-> Unit;
      tool ident_sink: {x: String<sink=SQL[Fragment(Identifier)]>} -{Write}-> Unit;
      let f = fn s: String<sink=SQL[Fragment(Identifier)]> =>
        match exec tool literal_sink {x = s} { Ok(_) => "ok", Err(e) => e }
      in f "raw"
    |}
    ()

(* === Final ≤ Raw rule (SPEC §4.2.6) === *)

let test_sql_final_subsumes_to_raw () =
  (* A value typed [String<sink=SQL[Final]>] (or just [String<sink=SQL>])
     can subsume to [String<raw>] for non-sink uses. *)
  should_typecheck {|
    tool produce_final: {} -{Pure}-> String<sink=SQL>;
    tool log_raw: {msg: String<raw>} -{Write}-> Unit;
    match exec tool produce_final {} {
      Ok(s) =>
        match exec tool log_raw {msg = s} { Ok(_) => "ok", Err(e) => e },
      Err(e) => e
    }
  |} ()

(* === Plaintext is incomparable === *)

let test_plaintext_does_not_satisfy_sink () =
  should_fail_with is_refinement_violation
    "RefinementViolation (plaintext into sink position)"
    {|
      tool sql_sink: {q: String<sink=SQL>} -{Write}-> Unit;
      let pt = fn s: String<plaintext> =>
        match exec tool sql_sink {q = s} { Ok(_) => "ok", Err(e) => e }
      in pt "raw text"
    |}
    ()

(* === Opt-in scope expansion (regression for P1 in v4 review) === *)

(* A program that uses Taint *only* in a coercion declaration should still
   trigger the strict mandatory-annotation check on its tools. Previously
   the [program_uses_taint] scan only looked at tool I/O, so a coercion-only
   taint use was a silent opt-out. *)
let test_taint_in_coercion_triggers_strict_check () =
  should_fail_with is_unannotated_param
    "UnannotatedToolStringParam (taint via coercion opted in)"
    {|
      brand SqlSafe : String;
      coercion mint : String<sink=SQL[Fragment(Literal)]> -{Pure}-> String<:SqlSafe>;
      tool insecure: {q: String} -{Write}-> Unit;
      "ok"
    |}
    ()

(* === Arrow-typed tool param annotation (regression for P1 in v4 review) === *)

(* A String inside a function-typed tool parameter should still require a
   taint annotation. Before the fix, [TArrow] was a leaf in the walker. *)
let test_string_inside_arrow_tool_param_requires_annotation () =
  should_fail_with is_unannotated_param
    "UnannotatedToolStringParam (String inside higher-order param)"
    {|
      tool higher: {f: String -{Pure}-> Unit} -{Write}-> Unit;
      tool taint_marker: {y: String<raw>} -{Write}-> Unit;
      "ok"
    |}
    ()

(* A program that uses Taint *only* in a sanitizer declaration should
   trigger the strict mandatory-annotation check on its tools. Without
   the sanitizer-arm of [program_uses_taint], a sanitizer-only program
   would silently opt out. *)
let test_taint_in_sanitizer_triggers_strict_check () =
  should_fail_with is_unannotated_param
    "UnannotatedToolStringParam (taint via sanitizer opted in)"
    {|
      sanitizer s : String<raw> -{Pure}->
                    Result<String<sink=SQL[Fragment(Literal)]>,
                            String<{"InvalidInput"}>>;
      tool insecure: {q: String} -{Write}-> Unit;
      "ok"
    |}
    ()

(* Same for trusted_source-only opt-in. *)
let test_taint_in_trusted_source_triggers_strict_check () =
  should_fail_with is_unannotated_param
    "UnannotatedToolStringParam (taint via trusted_source opted in)"
    {|
      trusted_source x : String<sink=SQL[Fragment(Literal)]> from env "X";
      tool insecure: {q: String} -{Write}-> Unit;
      "ok"
    |}
    ()

(* A program that uses Taint *only* via a [trusted "..." : T] literal in
   the body should still trigger the strict mandatory-annotation check.
   The [term_uses_taint] walker handles the [Trusted] arm; this test
   pins that behavior so a future refactor can't silently drop it. *)
let test_taint_in_trusted_literal_triggers_strict_check () =
  should_fail_with is_unannotated_param
    "UnannotatedToolStringParam (taint via trusted literal opted in)"
    {|
      tool insecure: {q: String} -{Write}-> Unit;
      let s = trusted "x" : String<sink=SQL[Fragment(Literal)]> in
      "ok"
    |}
    ()

(* In-body lambda parameter with a sink-tagged annotation should also
   opt the program into strict mode, even with no top-level taint decl. *)
let test_taint_in_body_lambda_param_triggers_strict_check () =
  should_fail_with is_unannotated_param
    "UnannotatedToolStringParam (taint via body lambda param opted in)"
    {|
      tool insecure: {q: String} -{Write}-> Unit;
      let f = fn x: String<sink=SQL[Fragment(Literal)]> => x in
      "ok"
    |}
    ()

(* === Test suite === *)

let () =
  Alcotest.run "taint" [
    "parsing", [
      "raw", `Quick, test_parse_raw;
      "plaintext", `Quick, test_parse_plaintext;
      "sql-bare", `Quick, test_parse_sink_sql_bare;
      "sql-fragment-literal", `Quick, test_parse_sink_sql_fragment_literal;
      "html-body", `Quick, test_parse_sink_html_body;
      "url-scheme", `Quick, test_parse_sink_url_scheme;
      "argv", `Quick, test_parse_sink_argv;
      "unknown-position-rejected", `Quick, test_parse_unknown_sink_position_rejected;
    ];
    "mandatory-annotation", [
      "unannotated-rejected", `Quick, test_unannotated_string_param_rejected_in_taint_program;
      "all-annotated-ok", `Quick, test_all_annotated_passes;
      "raw-satisfies", `Quick, test_raw_annotation_satisfies;
    ];
    "sink-subtype", [
      "distinct-positions-disjoint", `Quick, test_distinct_sink_positions_disjoint;
      "sql-final-leq-raw", `Quick, test_sql_final_subsumes_to_raw;
      "plaintext-incomparable", `Quick, test_plaintext_does_not_satisfy_sink;
    ];
    "opt-in-scope", [
      "taint-via-coercion", `Quick, test_taint_in_coercion_triggers_strict_check;
      "string-in-arrow-param", `Quick, test_string_inside_arrow_tool_param_requires_annotation;
      "taint-via-sanitizer", `Quick, test_taint_in_sanitizer_triggers_strict_check;
      "taint-via-trusted_source", `Quick, test_taint_in_trusted_source_triggers_strict_check;
      "taint-via-trusted-literal", `Quick, test_taint_in_trusted_literal_triggers_strict_check;
      "taint-via-body-lambda", `Quick, test_taint_in_body_lambda_param_triggers_strict_check;
    ];
  ]
