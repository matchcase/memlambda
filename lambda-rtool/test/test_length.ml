(** Surface-syntax + typing tests for the Length kind (SPEC §4.2.3). *)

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

(* === Parsing === *)

let test_parse_string_length () =
  match Lambda_rtool.parse_string {|
    tool t: {q: String<len 1..100>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_string_length_open_lower () =
  match Lambda_rtool.parse_string {|
    tool t: {q: String<len 1..>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_list_length () =
  match Lambda_rtool.parse_string {|
    tool t: {xs: List<len 1..10, Int>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_negative_length_rejected () =
  match Lambda_rtool.parse_string {|
    tool t: {q: String<len -1..10>} -{Read}-> Unit;
    "ok"
  |} with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "expected parse error on negative length"

(* === String length synthesis === *)

let test_string_literal_length_satisfies () =
  should_typecheck {|
    tool t: {q: String<len 1..10>} -{Read}-> Unit;
    match exec tool t {q = "hello"} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_empty_string_below_length_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (empty string vs len ≥ 1)"
    {|
      tool t: {q: String<len 1..10>} -{Read}-> Unit;
      match exec tool t {q = ""} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

let test_long_string_above_length_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (string above max length)"
    {|
      tool t: {q: String<len 1..3>} -{Read}-> Unit;
      match exec tool t {q = "hello"} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* === List length synthesis === *)

let test_list_literal_length_satisfies () =
  should_typecheck {|
    tool t: {xs: List<len 1..10, Int>} -{Read}-> Unit;
    match exec tool t {xs = [1, 2, 3]} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_empty_list_below_length_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (empty list vs len ≥ 1)"
    {|
      tool t: {xs: List<len 1..10, Int>} -{Read}-> Unit;
      match exec tool t {xs = ([]:Int)} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

let test_too_long_list_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (list above max length)"
    {|
      tool t: {xs: List<len 1..2, Int>} -{Read}-> Unit;
      match exec tool t {xs = [1, 2, 3]} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* === Length + element refinement composition === *)

let test_list_length_plus_element_refinement () =
  should_typecheck {|
    tool t: {tags: List<len 1..5, String<{"info","warn","error"}>>}
            -{Write}-> Unit;
    match exec tool t {tags = ["info", "warn"]} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

let test_list_length_satisfied_but_element_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (length OK but element fails)"
    {|
      tool t: {tags: List<len 1..5, String<{"info","warn","error"}>>}
              -{Write}-> Unit;
      match exec tool t {tags = ["info", "BAD"]} {
        Ok(_) => "ok",
        Err(e) => e
      }
    |}
    ()

(* === Test suite === *)

let () =
  Alcotest.run "length" [
    "parsing", [
      "string-length", `Quick, test_parse_string_length;
      "string-length-open", `Quick, test_parse_string_length_open_lower;
      "list-length", `Quick, test_parse_list_length;
      "negative-length-rejected", `Quick, test_parse_negative_length_rejected;
    ];
    "string-synthesis", [
      "literal-satisfies", `Quick, test_string_literal_length_satisfies;
      "empty-rejected", `Quick, test_empty_string_below_length_rejected;
      "too-long-rejected", `Quick, test_long_string_above_length_rejected;
    ];
    "list-synthesis", [
      "literal-satisfies", `Quick, test_list_literal_length_satisfies;
      "empty-rejected", `Quick, test_empty_list_below_length_rejected;
      "too-long-rejected", `Quick, test_too_long_list_rejected;
    ];
    "kind-composition", [
      "length-plus-element", `Quick, test_list_length_plus_element_refinement;
      "length-ok-element-fails", `Quick, test_list_length_satisfied_but_element_rejected;
    ];
  ]
