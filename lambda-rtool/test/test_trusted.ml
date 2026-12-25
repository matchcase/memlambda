(** Tests for [trusted "..." : Type] literals and [trusted_source]
    declarations (SPEC §4.2.6). *)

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

let is_type_mismatch = function
  | Typing.TypeMismatch _ -> true | _ -> false

let is_invalid_sink_position = function
  | Typing.InvalidSinkPosition _ -> true | _ -> false

let is_unknown_sanitizer = function
  | Typing.UnknownSanitizer _ -> true | _ -> false

let is_sanitizer_output_mismatch = function
  | Typing.SanitizerOutputMismatch _ -> true | _ -> false

(* === trusted "..." literals === *)

let test_trusted_literal_into_sink_param () =
  should_typecheck {|
    tool query: {q: String<sink=SQL[Fragment(Literal)]>} -{Write}-> Unit;
    let safe = trusted "literal-value" : String<sink=SQL[Fragment(Literal)]> in
    match exec tool query {q = safe} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

let test_trusted_literal_html_body () =
  should_typecheck {|
    tool render: {body: String<sink=HTML[Body]>} -{Write}-> Unit;
    let safe = trusted "<p>hello</p>" : String<sink=HTML[Body]> in
    match exec tool render {body = safe} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

let test_trusted_literal_with_non_taint_type_rejected () =
  (* trusted requires a sink-tagged String type. A bare String<{...}>
     enum is rejected. *)
  should_fail_with is_type_mismatch
    "TypeMismatch (trusted with non-taint annotation)"
    {|
      let bad = trusted "x" : String<{"x"}> in
      bad
    |}
    ()

(* === trusted_source declarations === *)

let test_trusted_source_env_literal () =
  should_typecheck {|
    trusted_source db_endpoint : String<sink=SQL[Fragment(Literal)]>
                               from env "DB_ENDPOINT";
    tool query: {q: String<sink=SQL[Fragment(Literal)]>} -{Write}-> Unit;
    match exec tool query {q = db_endpoint} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

let test_trusted_source_with_via_sanitizer () =
  should_typecheck {|
    sanitizer escape_ident : String<raw> -{Pure}->
                             Result<String<sink=SQL[Fragment(Identifier)]>,
                                     String<{"InvalidInput"}>>;
    trusted_source feature_table : String<sink=SQL[Fragment(Identifier)]>
                                   from env "DB_FEATURE_TABLE"
                                   via escape_ident;
    "ok"
  |} ()

let test_trusted_source_from_file () =
  should_typecheck {|
    trusted_source manifest : String<sink=SQL[Fragment(Literal)]>
                              from file "/etc/manifest.txt";
    manifest
  |} ()

(* === Position-tag enforcement (SPEC §4.2.7, §6.5) === *)

let test_trusted_with_final_position_rejected () =
  (* Final positions are produced ONLY by template_S; trusted cannot mint
     them. Repro of P0 from the post-v4 review. *)
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (trusted with Final)"
    {|
      let evil = trusted "DROP TABLE users" : String<sink=SQL> in
      evil
    |}
    ()

let test_trusted_with_template_position_accepted () =
  (* Template IS allowed for trusted; the spec says Template is introduced
     ONLY by trusted "..." literals (whose body is a parameterized template). *)
  should_typecheck {|
    let tmpl = trusted "SELECT * FROM users WHERE id = ?:Literal" :
               String<sink=SQL[Template]> in
    tmpl
  |} ()

let test_trusted_source_with_final_rejected () =
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (trusted_source Final)"
    {|
      trusted_source x : String<sink=SQL> from env "X";
      x
    |}
    ()

let test_trusted_source_with_template_rejected () =
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (trusted_source Template)"
    {|
      trusted_source x : String<sink=SQL[Template]> from env "X";
      x
    |}
    ()

let test_trusted_source_direct_form_keyword_rejected () =
  (* Repro of the SPEC-cited "trusted_source Keyword/Identifier bypass":
     a deployer cannot directly assert that an env value is
     SQL[Fragment(Keyword)]; they must run it through a sanitizer that
     validates the byte sequence. *)
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (direct form non-Literal)"
    {|
      trusted_source evil : String<sink=SQL[Fragment(Keyword)]>
                            from env "USER_INPUT";
      evil
    |}
    ()

let test_trusted_source_direct_form_identifier_rejected () =
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (direct form Identifier)"
    {|
      trusted_source evil : String<sink=SQL[Fragment(Identifier)]>
                            from env "TABLE_NAME";
      evil
    |}
    ()

let test_trusted_source_direct_form_literal_accepted () =
  (* Fragment(Literal) is the one position safe for direct-form
     trusted_source; its safe-conversion rules permit treating an env
     value as a literal SQL fragment without a sanitizer. *)
  should_typecheck {|
    trusted_source endpoint : String<sink=SQL[Fragment(Literal)]>
                              from env "DB_ENDPOINT";
    endpoint
  |} ()

let test_trusted_source_direct_plaintext_accepted () =
  (* Non-sink trusted_sources don't claim a sink guarantee, so the
     position restriction doesn't apply. *)
  should_typecheck {|
    trusted_source greeting : String<plaintext> from env "GREETING";
    greeting
  |} ()

(* === via-sanitizer validation (SPEC §6.5 (b2)) === *)

let test_trusted_source_via_unknown_sanitizer_rejected () =
  should_fail_with is_unknown_sanitizer
    "UnknownSanitizer"
    {|
      trusted_source x : String<sink=SQL[Fragment(Identifier)]>
                          from env "X" via no_such_sanitizer;
      x
    |}
    ()

let test_trusted_source_via_mismatched_output_rejected () =
  (* Sanitizer outputs Fragment(Literal); trusted_source declares
     Fragment(Identifier). The sanitizer's guarantee doesn't cover the
     declared type; silently allowing this would be a soundness escape. *)
  should_fail_with is_sanitizer_output_mismatch
    "SanitizerOutputMismatch"
    {|
      sanitizer escape_lit : String<raw> -{Pure}->
                              Result<String<sink=SQL[Fragment(Literal)]>,
                                      String<{"InvalidInput"}>>;
      trusted_source x : String<sink=SQL[Fragment(Identifier)]>
                          from env "X" via escape_lit;
      x
    |}
    ()

let test_trusted_source_via_matching_output_accepted () =
  should_typecheck {|
    sanitizer escape_kw : String<raw> -{Pure}->
                          Result<String<sink=SQL[Fragment(Keyword)]>,
                                  String<{"InvalidInput"}>>;
    trusted_source x : String<sink=SQL[Fragment(Keyword)]>
                        from env "X" via escape_kw;
    x
  |} ()

let test_trusted_source_via_fragment_literal_rejected () =
  (* SPEC §6.5 partitions trusted_sources into (b1) direct = exclusively
     [Fragment(Literal)] and (b2) via = exclusively non-[Fragment(Literal)].
     Mixing the two paths for Literal would create two routes for the same
     obligation; direct should be the unique province of Literal. *)
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (via form with Fragment(Literal))"
    {|
      sanitizer escape_lit : String<raw> -{Pure}->
                              Result<String<sink=SQL[Fragment(Literal)]>,
                                      String<{"InvalidInput"}>>;
      trusted_source x : String<sink=SQL[Fragment(Literal)]>
                          from env "X" via escape_lit;
      x
    |}
    ()

(* === Position rejection on file-source origin (SPEC §6.5) === *)

let test_trusted_source_from_file_with_final_rejected () =
  (* Final/Template rejection must run regardless of origin; a refactor
     that splits validation per-origin should not bypass file sources. *)
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (from file with Final)"
    {|
      trusted_source manifest : String<sink=SQL>
                                from file "/etc/manifest.txt";
      manifest
    |}
    ()

let test_trusted_source_from_file_with_template_rejected () =
  should_fail_with is_invalid_sink_position
    "InvalidSinkPosition (from file with Template)"
    {|
      trusted_source manifest : String<sink=SQL[Template]>
                                from file "/etc/manifest.txt";
      manifest
    |}
    ()

(* === Trusted shape (SPEC §4.2.6) === *)

let test_trusted_with_raw_rejected () =
  (* trusted requires a SINK tag; the construct's purpose is to mint a
     sanitized fragment from a literal. Allowing trusted "..." : <raw>
     would be a no-op that confuses audit. *)
  should_fail_with is_type_mismatch
    "TypeMismatch (trusted with raw)"
    {|
      let pointless = trusted "x" : String<raw> in
      pointless
    |}
    ()

(* === Test suite === *)

let () =
  Alcotest.run "trusted" [
    "literals", [
      "into-sink-param", `Quick, test_trusted_literal_into_sink_param;
      "html-body", `Quick, test_trusted_literal_html_body;
      "non-taint-rejected", `Quick, test_trusted_literal_with_non_taint_type_rejected;
      "raw-rejected", `Quick, test_trusted_with_raw_rejected;
      "final-rejected", `Quick, test_trusted_with_final_position_rejected;
      "template-accepted", `Quick, test_trusted_with_template_position_accepted;
    ];
    "trusted_source", [
      "env-literal", `Quick, test_trusted_source_env_literal;
      "via-sanitizer", `Quick, test_trusted_source_with_via_sanitizer;
      "from-file", `Quick, test_trusted_source_from_file;
    ];
    "trusted_source-positions", [
      "final-rejected", `Quick, test_trusted_source_with_final_rejected;
      "template-rejected", `Quick, test_trusted_source_with_template_rejected;
      "direct-keyword-rejected", `Quick, test_trusted_source_direct_form_keyword_rejected;
      "direct-identifier-rejected", `Quick, test_trusted_source_direct_form_identifier_rejected;
      "direct-literal-accepted", `Quick, test_trusted_source_direct_form_literal_accepted;
      "direct-plaintext-accepted", `Quick, test_trusted_source_direct_plaintext_accepted;
    ];
    "trusted_source-via", [
      "unknown-sanitizer", `Quick, test_trusted_source_via_unknown_sanitizer_rejected;
      "mismatched-output", `Quick, test_trusted_source_via_mismatched_output_rejected;
      "matching-output", `Quick, test_trusted_source_via_matching_output_accepted;
      "fragment-literal-rejected", `Quick, test_trusted_source_via_fragment_literal_rejected;
    ];
    "trusted_source-file-positions", [
      "final-rejected", `Quick, test_trusted_source_from_file_with_final_rejected;
      "template-rejected", `Quick, test_trusted_source_from_file_with_template_rejected;
    ];
  ]
