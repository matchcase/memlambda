(** Surface-syntax + typing tests for the Pattern kind (SPEC §4.2.4).

    Pattern is the runtime-validated kind: at the type level it documents
    the expected format and triggers (in a future commit) error-enum
    elaboration on tool I/O boundaries. Static subtyping is permissive:
    any String can flow into a Pattern-typed parameter, since the actual
    validation happens at the JSON I/O boundary at runtime. *)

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

(* === Parsing of frozen library names === *)

let parse_check_pattern_name name =
  let prog = Printf.sprintf {|
    tool t: {x: String<pat=%s>} -{Read}-> Unit;
    "ok"
  |} name in
  match Lambda_rtool.parse_string prog with
  | Ok _ -> ()
  | Error e -> Alcotest.fail (Printf.sprintf "%s: %s" name e)

let test_parse_each_library_name () =
  let names = [
    "UUID"; "ISO8601"; "Email"; "URL"; "URLPath";
    "IPv4"; "IPv6"; "IntegerString"; "DecimalString";
    "Base64"; "Base64URL"; "Hex"; "Slug"; "Identifier";
    "SafeFilename"; "MIMEType"; "LanguageTag";
    "CountryCode"; "CurrencyCode"; "JWT";
  ] in
  List.iter parse_check_pattern_name names

let test_parse_unknown_pattern_rejected () =
  match Lambda_rtool.parse_string {|
    tool t: {x: String<pat=NotARealPattern>} -{Read}-> Unit;
    "ok"
  |} with
  | Error msg when String.length msg > 0 ->
    if not (String.length msg >= 7 &&
            (* The error message mentions "Unknown Pattern" *)
            try
              ignore (Str.search_forward (Str.regexp "Unknown Pattern") msg 0);
              true
            with Not_found -> false) then
      Alcotest.fail ("expected 'Unknown Pattern' in error, got: " ^ msg)
  | Error _ -> ()  (* still parse error, just different message *)
  | Ok _ -> Alcotest.fail "expected parse error on unknown pattern"

(* === Permissive flow at use sites (runtime validation, not static) === *)

let test_string_literal_into_pattern_param_accepted () =
  (* Any string flows into a Pattern-typed parameter at the type level;
     runtime regex validation is the actual enforcement (when implemented). *)
  should_typecheck {|
    tool fetch_user: {id: String<pat=UUID>} -{Read}-> {name: String};
    match exec tool fetch_user {id = "550e8400-e29b-41d4-a716-446655440000"} {
      Ok(u) => u.name,
      Err(e) => e
    }
  |} ()

let test_arbitrary_string_into_pattern_param_accepted () =
  (* Even strings that obviously don't match the pattern type-check:
     the static check is permissive; runtime catches the violation. *)
  should_typecheck {|
    tool fetch_user: {id: String<pat=UUID>} -{Read}-> {name: String};
    match exec tool fetch_user {id = "not-a-uuid"} {
      Ok(u) => u.name,
      Err(e) => e
    }
  |} ()

(* === Pattern composition with other kinds === *)

let test_pattern_with_length () =
  should_typecheck {|
    tool t: {q: String<pat=Email>} -{Read}-> Unit;
    let q = "user@example.com" in
    match exec tool t {q = q} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_pattern_in_list () =
  should_typecheck {|
    tool t: {ids: List String<pat=UUID>} -{Read}-> Unit;
    match exec tool t {ids = ["a", "b"]} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

(* === Runtime boundary enforcement (SPEC §4.2.4 / §11, T11) ===
   The Pattern kind is enforced at the tool I/O boundary at evaluation time:
   a string flowing into a Pattern-annotated parameter (or out of a
   Pattern-annotated result) must match the named pattern's regex, else the
   evaluator returns a catchable [PatternViolation]. The default executor
   succeeds for any input, so any [PatternViolation] we observe comes from the
   boundary check, not the tool body. *)

let eval_prog s =
  match Lambda_rtool.parse_string s with
  | Error e -> Alcotest.failf "parse error: %s" e
  | Ok prog ->
    (match Typing.check_program prog with
     | Error errs ->
       Alcotest.failf "type error: %s"
         (String.concat "; " (List.map Typing.format_error errs))
     | Ok _ -> Eval.eval_program prog)

(* Bad input into a [pat=UUID] parameter is rejected at runtime, naming the
   parameter path ("id") and pattern ("UUID"). With the pre-fix evaluator this
   silently succeeded (the check was wired nowhere). *)
let test_bad_input_violation () =
  let prog = {|
    tool fetch_user: {id: String<pat=UUID>} -{Read}-> {name: String};
    match exec tool fetch_user {id = "not-a-uuid"} {
      Ok(u) => u.name,
      Err(e) => e
    }
  |} in
  match eval_prog prog with
  | Error (Eval.PatternViolation v) ->
    Alcotest.(check string) "tool" "fetch_user" v.tool;
    Alcotest.(check string) "path" "id" v.path;
    Alcotest.(check string) "pattern" "UUID" v.pattern;
    Alcotest.(check string) "direction" "input" v.direction
  | Error e ->
    Alcotest.failf "expected PatternViolation, got: %s"
      (Eval.pretty_runtime_error e)
  | Ok _ -> Alcotest.fail "expected PatternViolation, but evaluation succeeded"

(* A well-formed UUID passes the input boundary and the program evaluates. *)
let test_good_input_passes () =
  let prog = {|
    tool fetch_user: {id: String<pat=UUID>} -{Read}-> {name: String};
    match exec tool fetch_user {id = "550e8400-e29b-41d4-a716-446655440000"} {
      Ok(u) => u.name,
      Err(e) => e
    }
  |} in
  match eval_prog prog with
  | Ok _ -> ()
  | Error (Eval.PatternViolation _) ->
    Alcotest.fail "valid UUID should not raise a PatternViolation"
  | Error e ->
    (* The default executor returns a placeholder record without a [name]
       field; a missing-field runtime error is unrelated to Pattern
       enforcement and acceptable here. *)
    (match e with
     | Eval.TypeErrorAtRuntime _ -> ()
     | _ -> Alcotest.failf "unexpected error: %s" (Eval.pretty_runtime_error e))

(* A bad email inside a list element is caught (the path threads through the
   list element marker). *)
let test_bad_input_in_list () =
  let prog = {|
    tool t: {emails: List String<pat=Email>} -{Read}-> Unit;
    match exec tool t {emails = ["a@b.com", "not-an-email"]} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} in
  match eval_prog prog with
  | Error (Eval.PatternViolation v) ->
    Alcotest.(check string) "pattern" "Email" v.pattern;
    Alcotest.(check bool) "path mentions list elem"
      true
      (try ignore (Str.search_forward (Str.regexp_string "[]") v.path 0); true
       with Not_found -> false)
  | Error e ->
    Alcotest.failf "expected PatternViolation, got: %s"
      (Eval.pretty_runtime_error e)
  | Ok _ -> Alcotest.fail "expected PatternViolation on bad email in list"

(* All elements valid: the list-of-Email boundary passes. *)
let test_good_input_in_list () =
  let prog = {|
    tool t: {emails: List String<pat=Email>} -{Read}-> Unit;
    match exec tool t {emails = ["a@b.com", "c@d.org"]} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} in
  match eval_prog prog with
  | Ok _ -> ()
  | Error (Eval.PatternViolation _) ->
    Alcotest.fail "valid emails should not raise a PatternViolation"
  | Error e -> Alcotest.failf "unexpected error: %s" (Eval.pretty_runtime_error e)

(* === Test suite === *)

let () =
  Alcotest.run "pattern" [
    "parsing", [
      "library-names", `Quick, test_parse_each_library_name;
      "unknown-rejected", `Quick, test_parse_unknown_pattern_rejected;
    ];
    "permissive-flow", [
      "literal-accepted", `Quick, test_string_literal_into_pattern_param_accepted;
      "arbitrary-accepted", `Quick, test_arbitrary_string_into_pattern_param_accepted;
    ];
    "composition", [
      "pattern-with-length", `Quick, test_pattern_with_length;
      "pattern-in-list", `Quick, test_pattern_in_list;
    ];
    "runtime-enforcement", [
      "bad-input-violation", `Quick, test_bad_input_violation;
      "good-input-passes", `Quick, test_good_input_passes;
      "bad-input-in-list", `Quick, test_bad_input_in_list;
      "good-input-in-list", `Quick, test_good_input_in_list;
    ];
  ]
