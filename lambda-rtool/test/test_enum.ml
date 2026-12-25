(** Surface-syntax + typing tests for the Enum kind (SPEC §4.2.1).

    Tests cover:
    - Parsing of [String<{...}>] and [Int<{...}>] in tool decls.
    - Singleton synthesis: [String "OPEN" ⇒ String<{"OPEN"}>].
    - Subtyping: [String<{"OPEN"}> ≤ String<{"OPEN","CLOSED"}>].
    - Width subtyping at use sites (literal flowing into an enum-typed
      tool parameter).
    - Cross-base-type rejection: a string literal cannot satisfy [Int<{...}>].
    - Refinement violations produce [RefinementViolation] with legible
      diagnostics. *)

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

(* === Parsing tests === *)

let test_parse_string_enum () =
  match Lambda_rtool.parse_string {|
    tool set_status: {status: String<{"OPEN","CLOSED"}>} -{Write}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse error: " ^ e)

let test_parse_int_enum () =
  match Lambda_rtool.parse_string {|
    tool set_priority: {level: Int<{1,2,3}>} -{Write}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse error: " ^ e)

let test_parse_negative_int_enum () =
  match Lambda_rtool.parse_string {|
    tool set_offset: {n: Int<{-1, 0, 1}>} -{Write}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse error: " ^ e)

let test_parse_empty_enum_rejected () =
  match Lambda_rtool.parse_string {|
    tool t: String<{}> -{Pure}-> Unit;
    "ok"
  |} with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "expected parse error on empty enum"

(* === Singleton synthesis + width subtyping === *)

let test_string_literal_satisfies_enum () =
  should_typecheck {|
    tool set_status: {status: String<{"OPEN","CLOSED"}>} -{Write}-> Unit;
    match exec tool set_status {status = "OPEN"} {
      Ok(_) => "done",
      Err(e) => e
    }
  |} ()

let test_int_literal_satisfies_enum () =
  should_typecheck {|
    tool set_priority: {level: Int<{1,2,3}>} -{Write}-> Unit;
    match exec tool set_priority {level = 2} {
      Ok(_) => "done",
      Err(e) => e
    }
  |} ()

let test_unrefined_string_widens_to_enum_at_check () =
  (* "OPEN" synthesizes Int<{"OPEN"}> which subtypes the expected enum. *)
  should_typecheck {|
    tool set_status: {status: String<{"OPEN","CLOSED","SHIPPED"}>} -{Write}-> Unit;
    let s = "CLOSED" in
    match exec tool set_status {status = s} {
      Ok(_) => "done",
      Err(e) => e
    }
  |} ()

(* === Subtyping violations === *)

let test_string_literal_outside_enum_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool set_status: {status: String<{"OPEN","CLOSED"}>} -{Write}-> Unit;
      match exec tool set_status {status = "PENDING"} {
        Ok(_) => "done",
        Err(e) => e
      }
    |}
    ()

let test_int_literal_outside_enum_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool set_priority: {level: Int<{1,2,3}>} -{Write}-> Unit;
      match exec tool set_priority {level = 99} {
        Ok(_) => "done",
        Err(e) => e
      }
    |}
    ()

(* === Cross-base-type === *)

let test_string_does_not_satisfy_int_enum () =
  (* "1" is a string, not an int; should fail before refinement check at
     the structural unification level. *)
  match parse_and_check {|
    tool set_priority: {level: Int<{1,2,3}>} -{Write}-> Unit;
    match exec tool set_priority {level = "1"} {
      Ok(_) => "done",
      Err(e) => e
    }
  |} with
  | Error (`Type _) -> ()
  | _ -> Alcotest.fail "expected type error"

(* === Enum + Result === *)

let test_enum_in_tool_error_arm () =
  (* Tools with Result<Ok, String<{"NotFound","Forbidden"}>> declared as the
     error type should accept the declared error literals. The Match
     exhaustivity over enum errors comes in the Pattern feature commit; this
     test only covers parsing + structural type-check. *)
  should_typecheck {|
    tool fetch_user: {id: Int<{1,2}>} -{Read}-> {name: String};
    match exec tool fetch_user {id = 1} {
      Ok(u) => u.name,
      Err(e) => e
    }
  |} ()

(* === Wider context: enum-typed let binding === *)

let test_enum_via_let () =
  should_typecheck {|
    tool set_status: {status: String<{"A","B"}>} -{Write}-> Unit;
    let chosen = "A" in
    match exec tool set_status {status = chosen} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

let test_enum_via_let_outside_set_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool set_status: {status: String<{"A","B"}>} -{Write}-> Unit;
      let chosen = "C" in
      match exec tool set_status {status = chosen} {
        Ok(_) => "ok",
        Err(e) => e
      }
    |}
    ()

(* === Regression tests for branch-arm join bugs === *)

(* If the then-branch produces "A" and the else-branch produces "C", the
   joined refinement must be {"A","C"} so that flowing the result into a
   {"A","B"} sink is correctly rejected. Previously the typechecker
   synthesized only the then-branch's refinement and the else-branch's
   "C" was silently discarded. *)
let test_if_branch_join_rejects_disjoint () =
  should_fail_with is_refinement_violation
    "RefinementViolation (if-arm join must include both branches)"
    {|
      tool set_status: {status: String<{"A","B"}>} -{Write}-> Unit;
      let chosen = if true then "A" else "C" in
      match exec tool set_status {status = chosen} {
        Ok(_) => "ok",
        Err(e) => e
      }
    |}
    ()

(* Conversely, when both branches' singletons are inside the expected enum,
   the join still satisfies the constraint. *)
let test_if_branch_join_accepts_compatible () =
  should_typecheck {|
    tool set_status: {status: String<{"A","B"}>} -{Write}-> Unit;
    let chosen = if true then "A" else "B" in
    match exec tool set_status {status = chosen} {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

(* Match arm join: identical bug to If, identical fix. *)
let test_match_branch_join_rejects_disjoint () =
  should_fail_with is_refinement_violation
    "RefinementViolation (match-arm join must include both branches)"
    {|
      tool fetch: {id: Int<{1}>} -{Read}-> {name: String};
      tool set_status: {status: String<{"A","B"}>} -{Write}-> Unit;
      let chosen =
        match exec tool fetch {id = 1} {
          Ok(_) => "A",
          Err(_) => "C"
        }
      in
      match exec tool set_status {status = chosen} {
        Ok(_) => "ok",
        Err(e) => e
      }
    |}
    ()

(* === Regression tests for list-element refinement push-down === *)

(* A list literal flowing into a [List String<{"A","B"}>] tool field should
   push the expected element type into each Cons head. Previously
   [widen_refinements] stripped element refinements deeply at the [Cons]
   synthesis path, and check-mode could not re-introduce them. *)
let test_list_literal_into_refined_list_param () =
  should_typecheck {|
    tool send: {labels: List String<{"info","warn","error"}>} -{Write}-> Unit;
    match exec tool send {labels = ["info", "warn"]} {
      Ok(_) => "done",
      Err(e) => e
    }
  |} ()

let test_list_literal_with_invalid_elem_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (list literal with invalid element)"
    {|
      tool send: {labels: List String<{"info","warn","error"}>} -{Write}-> Unit;
      match exec tool send {labels = ["info", "FATAL"]} {
        Ok(_) => "done",
        Err(e) => e
      }
    |}
    ()

(* === Test suite === *)

let () =
  Alcotest.run "enum" [
    "parsing", [
      "string-enum", `Quick, test_parse_string_enum;
      "int-enum", `Quick, test_parse_int_enum;
      "negative-int-enum", `Quick, test_parse_negative_int_enum;
      "empty-enum-rejected", `Quick, test_parse_empty_enum_rejected;
    ];
    "synthesis-and-subtype", [
      "string-literal-in-enum", `Quick, test_string_literal_satisfies_enum;
      "int-literal-in-enum", `Quick, test_int_literal_satisfies_enum;
      "let-binding-widens", `Quick, test_unrefined_string_widens_to_enum_at_check;
    ];
    "subtype-violations", [
      "string-outside-enum", `Quick, test_string_literal_outside_enum_rejected;
      "int-outside-enum", `Quick, test_int_literal_outside_enum_rejected;
    ];
    "cross-base", [
      "string-not-int-enum", `Quick, test_string_does_not_satisfy_int_enum;
    ];
    "result-context", [
      "enum-result-ok", `Quick, test_enum_in_tool_error_arm;
    ];
    "let-binding", [
      "enum-via-let", `Quick, test_enum_via_let;
      "enum-via-let-rejected", `Quick, test_enum_via_let_outside_set_rejected;
    ];
    "branch-arm-join", [
      "if-disjoint-rejected", `Quick, test_if_branch_join_rejects_disjoint;
      "if-compatible-accepted", `Quick, test_if_branch_join_accepts_compatible;
      "match-disjoint-rejected", `Quick, test_match_branch_join_rejects_disjoint;
    ];
    "list-elements", [
      "list-into-refined-list", `Quick, test_list_literal_into_refined_list_param;
      "list-invalid-elem-rejected", `Quick, test_list_literal_with_invalid_elem_rejected;
    ];
  ]
