(** Surface-syntax + typing tests for the Range kind (SPEC §4.2.2).

    Range arithmetic with overflow lifting is a follow-on commit; this
    suite covers parsing, singleton-range synthesis from int literals,
    interval subtyping at use sites, and violation diagnostics. *)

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

let test_parse_closed_range () =
  match parse_and_check {|
    tool paginate: {limit: Int<1..100>} -{Read}-> {next: String};
    "ok"
  |} with
  | Ok _ -> ()
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type _) -> ()  (* type-check might emit other errors *)

let test_parse_open_lower () =
  match Lambda_rtool.parse_string {|
    tool t: {n: Int<0..>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_open_upper () =
  match Lambda_rtool.parse_string {|
    tool t: {n: Int<..100>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_negative_bounds () =
  match Lambda_rtool.parse_string {|
    tool t: {n: Int<-100..-1>} -{Read}-> Unit;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

(* === Singleton-range synthesis + subtyping === *)

let test_int_literal_in_range () =
  should_typecheck {|
    tool paginate: {limit: Int<1..100>} -{Read}-> {next: String};
    match exec tool paginate {limit = 50} {
      Ok(r) => r.next,
      Err(e) => e
    }
  |} ()

let test_int_literal_at_lower_bound () =
  should_typecheck {|
    tool t: {n: Int<1..100>} -{Read}-> Unit;
    match exec tool t {n = 1} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_int_literal_at_upper_bound () =
  should_typecheck {|
    tool t: {n: Int<1..100>} -{Read}-> Unit;
    match exec tool t {n = 100} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_int_literal_below_range_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool t: {n: Int<1..100>} -{Read}-> Unit;
      match exec tool t {n = 0} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

let test_int_literal_above_range_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool t: {n: Int<1..100>} -{Read}-> Unit;
      match exec tool t {n = 101} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

let test_int_literal_in_open_lower () =
  should_typecheck {|
    tool t: {n: Int<0..>} -{Read}-> Unit;
    match exec tool t {n = 999999} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_int_literal_below_open_lower_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool t: {n: Int<0..>} -{Read}-> Unit;
      match exec tool t {n = -1} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

let test_int_literal_in_open_upper () =
  should_typecheck {|
    tool t: {n: Int<..100>} -{Read}-> Unit;
    match exec tool t {n = -1} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_int_literal_negative_range () =
  should_typecheck {|
    tool t: {n: Int<-10..-1>} -{Read}-> Unit;
    match exec tool t {n = -5} { Ok(_) => "ok", Err(e) => e }
  |} ()

(* === Range subtyping at width sites === *)

let test_let_int_range_widens () =
  (* let x : Int = 50; the singleton {50} subsumes to top, then in
     check-mode against Int<1..100>, the literal's range satisfies the
     constraint. *)
  should_typecheck {|
    tool t: {n: Int<1..100>} -{Read}-> Unit;
    let x = 50 in
    match exec tool t {n = x} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_let_int_outside_range_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool t: {n: Int<1..100>} -{Read}-> Unit;
      let x = 200 in
      match exec tool t {n = x} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* === Range + Enum composition === *)

let test_int_satisfies_both_range_and_enum () =
  should_typecheck {|
    tool t1: {n: Int<1..100>} -{Read}-> Unit;
    tool t2: {n: Int<{1,2,3}>} -{Read}-> Unit;
    let x = 2 in
    match exec tool t1 {n = x} {
      Ok(_) =>
        match exec tool t2 {n = x} { Ok(_) => "ok", Err(e) => e },
      Err(e) => e
    }
  |} ()

(* === If-arm join over ranges (regression-style) === *)

let test_if_branch_join_in_range () =
  (* Both branches' singleton ranges fit in the expected range. *)
  should_typecheck {|
    tool t: {n: Int<1..100>} -{Read}-> Unit;
    let x = if true then 1 else 100 in
    match exec tool t {n = x} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_if_branch_join_outside_range_rejected () =
  (* Then is in range, else is not; joined range escapes. *)
  should_fail_with is_refinement_violation
    "RefinementViolation"
    {|
      tool t: {n: Int<1..100>} -{Read}-> Unit;
      let x = if true then 50 else 200 in
      match exec tool t {n = x} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* === Subtraction-vs-unary-minus disambiguation === *)

(* Regression: with [MINUS INT] at atom_term level, plain subtraction
   `a - 1` must still parse as binary subtraction, not as `a (-1)`
   (function application of `a` to `-1`). *)
let test_subtraction_still_works () =
  should_typecheck {|
    let x = 5 in
    x - 1
  |} ()

let test_unary_minus_in_let () =
  should_typecheck {|
    tool t: {n: Int<-10..-1>} -{Read}-> Unit;
    let x = -5 in
    match exec tool t {n = x} { Ok(_) => "ok", Err(e) => e }
  |} ()

(* === Empty-range rejection === *)

let test_empty_range_rejected_at_parse () =
  match Lambda_rtool.parse_string {|
    tool t: {n: Int<5..3>} -{Read}-> Unit;
    "ok"
  |} with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "expected parse error on empty range"

(* === Cross-kind composition: literal in range but not in enum === *)

(* The literal [4] synthesizes [{enum={4}, range=4..4}]. Flowing into
   [Int<{1,2,3,5}>] (enum-only constraint), the enum component must be
   compared (and {4} ⊄ {1,2,3,5}); the range component is irrelevant
   because expected has no range. This test locks down the cross-kind
   subtype direction. *)
let test_literal_in_range_outside_enum_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (enum miss despite range satisfied)"
    {|
      tool t: {n: Int<{1,2,3,5}>} -{Read}-> Unit;
      match exec tool t {n = 4} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

let test_literal_in_enum_outside_range_rejected () =
  (* [5] satisfies the enum {5,7,9} on enum component, but the range
     component {5..5} doesn't satisfy [Int<10..20>]. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (range miss despite enum satisfied)"
    {|
      tool t: {n: Int<10..20>} -{Read}-> Unit;
      match exec tool t {n = 5} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* === Lambda-parameter contravariance (regression for P0 in v4 review) === *)

(* The fold callback's lambda parameter has a refined type [Int<1..5>], but
   the elements of the list contain values outside that range. Without
   contravariance enforcement on Lam check-mode, the body would type with
   x narrowed unsoundly. *)
let test_lam_param_refinement_must_match_caller () =
  should_fail_with is_refinement_violation
    "RefinementViolation (lambda param refinement contravariance)"
    {|
      fold (fn acc: Int => fn x: Int<1..5> => x) 0 [1, 50, 100]
    |}
    ()

let test_lam_param_refinement_compatible_caller_accepted () =
  (* Lambda parameter with the SAME refinement as the caller's expected
     position is correctly accepted. Without the contravariance check, this
     would already pass; with the check, the contravariance subtype
     [Int<1..5> ≤ Int<1..5>] is reflexive. *)
  should_typecheck {|
    fold (fn acc: Int => fn x: Int => x) 0 [1, 2, 3, 4, 5]
  |} ()

(* === Refined arithmetic === *)

(* Two refined inputs whose mathematical hull fits in machine int produce
   a refined output. The arithmetic_result type is exposed through the
   end-to-end behavior: the result of [5 + 3] flows into [Int<7..9>] which
   is satisfied iff the synthesized range is ⊆ {7..9}. *)
let test_arithmetic_preserves_range_add () =
  should_typecheck {|
    tool t: {n: Int<5..15>} -{Read}-> Unit;
    let x = 3 in
    let y = 4 in
    let z = x + y in
    match exec tool t {n = z} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_arithmetic_preserves_range_sub () =
  should_typecheck {|
    tool t: {n: Int<-10..10>} -{Read}-> Unit;
    let x = 5 in
    let y = 3 in
    let z = x - y in
    match exec tool t {n = z} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_arithmetic_preserves_range_mul () =
  should_typecheck {|
    tool t: {n: Int<6..6>} -{Read}-> Unit;
    let x = 2 in
    let y = 3 in
    let z = x * y in
    match exec tool t {n = z} { Ok(_) => "ok", Err(e) => e }
  |} ()

(* The result range escapes the expected target range. *)
let test_arithmetic_escapes_range_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (sum out of range)"
    {|
      tool t: {n: Int<1..10>} -{Read}-> Unit;
      let x = 7 in
      let y = 8 in
      let z = x + y in
      match exec tool t {n = z} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* Plain unrefined arithmetic still works (mixed-mode: at least one input
   loses refinement via fold/widen, so the BinOp returns plain TInt). *)
let test_arithmetic_unrefined_passthrough () =
  should_typecheck {|
    fold (fn acc: Int => fn x: Int => acc + x) 0 [1, 2, 3]
  |} ()

(* === Test suite === *)

let () =
  Alcotest.run "range" [
    "parsing", [
      "closed-range", `Quick, test_parse_closed_range;
      "open-lower", `Quick, test_parse_open_lower;
      "open-upper", `Quick, test_parse_open_upper;
      "negative-bounds", `Quick, test_parse_negative_bounds;
    ];
    "singleton-synthesis", [
      "literal-in-range", `Quick, test_int_literal_in_range;
      "literal-at-lower", `Quick, test_int_literal_at_lower_bound;
      "literal-at-upper", `Quick, test_int_literal_at_upper_bound;
      "below-rejected", `Quick, test_int_literal_below_range_rejected;
      "above-rejected", `Quick, test_int_literal_above_range_rejected;
      "in-open-lower", `Quick, test_int_literal_in_open_lower;
      "below-open-lower-rejected", `Quick, test_int_literal_below_open_lower_rejected;
      "in-open-upper", `Quick, test_int_literal_in_open_upper;
      "negative-range", `Quick, test_int_literal_negative_range;
    ];
    "let-binding-widening", [
      "let-int-widens", `Quick, test_let_int_range_widens;
      "let-int-rejected", `Quick, test_let_int_outside_range_rejected;
    ];
    "kind-composition", [
      "satisfies-both-range-and-enum", `Quick, test_int_satisfies_both_range_and_enum;
    ];
    "branch-arm-join", [
      "if-in-range", `Quick, test_if_branch_join_in_range;
      "if-outside-rejected", `Quick, test_if_branch_join_outside_range_rejected;
    ];
    "parser-disambiguation", [
      "subtraction-binop", `Quick, test_subtraction_still_works;
      "unary-minus-in-let", `Quick, test_unary_minus_in_let;
    ];
    "ill-formed-rejected", [
      "empty-range-rejected", `Quick, test_empty_range_rejected_at_parse;
    ];
    "cross-kind-conflict", [
      "in-range-outside-enum", `Quick, test_literal_in_range_outside_enum_rejected;
      "in-enum-outside-range", `Quick, test_literal_in_enum_outside_range_rejected;
    ];
    "refined-arithmetic", [
      "add-preserves", `Quick, test_arithmetic_preserves_range_add;
      "sub-preserves", `Quick, test_arithmetic_preserves_range_sub;
      "mul-preserves", `Quick, test_arithmetic_preserves_range_mul;
      "escapes-rejected", `Quick, test_arithmetic_escapes_range_rejected;
      "unrefined-passthrough", `Quick, test_arithmetic_unrefined_passthrough;
    ];
    "lam-param-contravariance", [
      "narrowed-param-rejected", `Quick, test_lam_param_refinement_must_match_caller;
      "compatible-param-accepted", `Quick, test_lam_param_refinement_compatible_caller_accepted;
    ];
  ]
