(** Surface-syntax + typing tests for sanitizer declarations (SPEC §4.2.6). *)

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

let is_type_mismatch = function
  | Typing.TypeMismatch _ -> true | _ -> false

let is_invalid_sink_position = function
  | Typing.InvalidSinkPosition _ -> true | _ -> false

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

(* === Parsing === *)

let test_parse_sanitizer_decl () =
  match Lambda_rtool.parse_string {|
    sanitizer escape_sql_literal : String<raw> -{Pure}->
                                   Result<String<sink=SQL[Fragment(Literal)]>,
                                           String<{"InvalidInput"}>>;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_html_body_sanitizer () =
  match Lambda_rtool.parse_string {|
    sanitizer escape_html_body : String<raw> -{Pure}->
                                 Result<String<sink=HTML[Body]>,
                                         String<{"InvalidInput"}>>;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_non_pure_sanitizer_rejected () =
  match Lambda_rtool.parse_string {|
    sanitizer bad : String<raw> -{Read}->
                    Result<String<sink=SQL[Fragment(Literal)]>,
                            String<{"InvalidInput"}>>;
    "ok"
  |} with
  | Error msg when (try
                      ignore (Str.search_forward (Str.regexp "must be Pure") msg 0);
                      true
                    with Not_found -> false) -> ()
  | Error msg -> Alcotest.fail ("expected 'must be Pure', got: " ^ msg)
  | Ok _ -> Alcotest.fail "expected parse error on non-pure sanitizer"

(* === Output type validation === *)

let test_sanitizer_with_non_result_output_rejected () =
  match parse_and_check {|
    sanitizer bad : String<raw> -{Pure}-> String<sink=SQL[Fragment(Literal)]>;
    "ok"
  |} with
  | Error (`Type errs) ->
    if List.exists is_type_mismatch errs then ()
    else Alcotest.fail "expected TypeMismatch on non-Result sanitizer output"
  | _ -> Alcotest.fail "expected type error"

let test_sanitizer_with_unsanitized_ok_arm_rejected () =
  match parse_and_check {|
    sanitizer bad : String<raw> -{Pure}->
                    Result<String<plaintext>, String<{"InvalidInput"}>>;
    "ok"
  |} with
  | Error (`Type errs) ->
    if List.exists is_type_mismatch errs then ()
    else Alcotest.fail "expected TypeMismatch on unsanitized Ok arm"
  | _ -> Alcotest.fail "expected type error"

(* === Position-tag enforcement (SPEC §4.2.7) === *)

let test_sanitizer_with_final_output_rejected () =
  (* Final positions are produced ONLY by template combinators;
     a sanitizer claiming to produce Final defeats the structural rule. *)
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (sanitizer output Final)"
    {|
      sanitizer bad : String<raw> -{Pure}->
                      Result<String<sink=SQL>, String<{"InvalidInput"}>>;
      "ok"
    |}
    ()

let test_sanitizer_with_template_output_rejected () =
  (* Template positions are introduced ONLY by [trusted "..."] literals,
     whose body the parser inspects for typed slots. A sanitizer claiming
     to produce Template would let opaque byte strings impersonate
     parameterized templates. *)
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (sanitizer output Template)"
    {|
      sanitizer bad : String<raw> -{Pure}->
                      Result<String<sink=SQL[Template]>,
                              String<{"InvalidInput"}>>;
      "ok"
    |}
    ()

(* === Input type validation (SPEC §4.2.6) === *)

let test_sanitizer_with_non_raw_input_rejected () =
  (* SPEC §4.2.6: sanitizers convert raw strings into sanitized fragments;
     the input must be String<raw>. A sanitizer accepting a sink-tagged
     string would let already-tagged values be retagged to a different sink. *)
  should_fail_with is_type_mismatch
    "TypeMismatch (sanitizer input not <raw>)"
    {|
      sanitizer bad : String -{Pure}->
                      Result<String<sink=SQL[Fragment(Literal)]>,
                              String<{"InvalidInput"}>>;
      "ok"
    |}
    ()

let test_sanitizer_with_sink_input_rejected () =
  should_fail_with is_type_mismatch
    "TypeMismatch (sanitizer input is sink-tagged)"
    {|
      sanitizer bad : String<sink=SQL[Fragment(Identifier)]> -{Pure}->
                      Result<String<sink=SQL[Fragment(Literal)]>,
                              String<{"InvalidInput"}>>;
      "ok"
    |}
    ()

(* === Sanitizer is callable as a function === *)

let test_sanitizer_callable () =
  (* Sanitizer output is [Fragment(Literal)]-tagged, which by SPEC §4.2.6
     CANNOT directly flow into a [<sink=SQL>] (= Final) tool parameter;
     that would defeat the "no sanitized-fragment passes for final" hole.
     Real production code composes fragments via template_sql (next
     feature commit). This test verifies the sanitizer can be called and
     its result handled; the [accepts_fragment] tool here is illustrative,
     standing in for what a Fragment-position downstream consumer would
     look like in a future template combinator chain. *)
  should_typecheck {|
    sanitizer escape_sql : String<raw> -{Pure}->
                           Result<String<sink=SQL[Fragment(Literal)]>,
                                   String<{"InvalidInput"}>>;
    tool fetch_user_input : Unit -{Read}-> String<raw>;
    tool accepts_fragment: {q: String<sink=SQL[Fragment(Literal)]>}
                           -{Write}-> Unit;
    match exec tool fetch_user_input () {
      Ok(untrusted) =>
        match (escape_sql untrusted) {
          Ok(safe) =>
            match exec tool accepts_fragment {q = safe} {
              Ok(_) => "ok",
              Err(e) => e
            },
          Err(_) => "invalid input"
        },
      Err(e) => e
    }
  |} ()

(* === Test suite === *)

let () =
  Alcotest.run "sanitizer" [
    "parsing", [
      "sql-literal", `Quick, test_parse_sanitizer_decl;
      "html-body", `Quick, test_parse_html_body_sanitizer;
      "non-pure-rejected", `Quick, test_parse_non_pure_sanitizer_rejected;
    ];
    "output-validation", [
      "non-result-rejected", `Quick, test_sanitizer_with_non_result_output_rejected;
      "unsanitized-ok-rejected", `Quick, test_sanitizer_with_unsanitized_ok_arm_rejected;
      "final-output-rejected", `Quick, test_sanitizer_with_final_output_rejected;
      "template-output-rejected", `Quick, test_sanitizer_with_template_output_rejected;
    ];
    "input-validation", [
      "non-raw-rejected", `Quick, test_sanitizer_with_non_raw_input_rejected;
      "sink-input-rejected", `Quick, test_sanitizer_with_sink_input_rejected;
    ];
    "use-site", [
      "sanitizer-callable", `Quick, test_sanitizer_callable;
    ];
  ]
