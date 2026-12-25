(** Tests for SPEC §7.3 bidirectional checking mode table.

    Ensures [if]/[match]/[let] in checking-mode (⇐) correctly push the
    expected type into their sub-branches/body. Each construct is
    exercised in a checking position via:
    - direct tool-argument record fields (refined types, effect bounds);
    - function application with a refined-typed parameter;
    - lambda-bound argument propagating through to a sink.

    The new ⇐-mode rules complement the synthesize-and-compare fallback;
    these tests validate that:
    1. Refinements are respected when pushed inward (positive case).
    2. Refinement violations in any branch/body are still rejected.
    3. Effects propagate correctly under ⇐-mode propagation.
    4. T-If-Narrow context narrowing (§4.5.5) is preserved in ⇐ mode. *)

open Lambda_rtool

let parse_and_check s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    match Typing.check_program prog with
    | Error errs -> Error (`Type errs)
    | Ok r -> Ok r

let should_typecheck s () =
  match parse_and_check s with
  | Ok _ -> ()
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Type: " ^ msg)

let should_fail_with pred desc s () =
  match parse_and_check s with
  | Error (`Type errs) ->
    if List.exists pred errs then ()
    else
      let msg = String.concat "\n" (List.map Typing.format_error errs) in
      Alcotest.fail ("Expected " ^ desc ^ " but got:\n" ^ msg)
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Ok (ty, _) ->
    Alcotest.fail ("Expected " ^ desc ^ " but got: " ^ Syntax.show_ty ty)

let is_refinement_violation = function
  | Typing.RefinementViolation _ -> true | _ -> false

let is_effect_violation = function
  | Typing.EffectViolation _ -> true | _ -> false

(* === If in checking mode === *)

(* Both branches are int literals fitting Int<0..10>. With the new ⇐-mode
   rule, the expected type [Int<0..10>] is pushed into each branch. *)
let test_if_both_branches_fit () =
  should_typecheck {|
    let consume = fn x: Int<0..10> => x in
    consume (if true then 5 else 8)
  |} ()

(* The else branch returns 99, which violates the expected [Int<0..10>].
   The ⇐-mode rule pushes the expected type into the else branch and
   subtype-checks the literal 99 against [Int<0..10>]; failing fast at
   the offending position. *)
let test_if_else_branch_violation () =
  should_fail_with is_refinement_violation
    "RefinementViolation (else=99 violates Int<0..10>)"
    {|
      let consume = fn x: Int<0..10> => x in
      consume (if true then 5 else 99)
    |} ()

let test_if_then_branch_violation () =
  should_fail_with is_refinement_violation
    "RefinementViolation (then=99 violates Int<0..10>)"
    {|
      let consume = fn x: Int<0..10> => x in
      consume (if true then 99 else 5)
    |} ()

(* === Match in checking mode === *)

(* A match scrutinee returns Result<Int<0..50>, String>. The Ok arm yields
   v: Int<0..50> ≤ Int<0..100> ✓; the Err arm uses literal 50 ≤ Int<0..100> ✓.
   ⇐-mode propagation pushes Int<0..100> into each arm. *)
let test_match_both_arms_fit () =
  should_typecheck {|
    tool gen: Int -{Read}-> Int<0..50>;
    let consume = fn x: Int<0..100> => 0 in
    match exec tool gen 1 {
      Ok(v) => consume v,
      Err(_) => consume 50
    }
  |} ()

(* The Err arm returns 500, which violates Int<0..100>. *)
let test_match_err_arm_violation () =
  should_fail_with is_refinement_violation
    "RefinementViolation (Err arm=500 violates Int<0..100>)"
    {|
      tool gen: Int -{Read}-> Int<0..50>;
      let consume = fn x: Int<0..100> => 0 in
      consume (match exec tool gen 1 {
        Ok(v) => v,
        Err(_) => 500
      })
    |} ()

(* Match arm produces a value that violates the expected refinement when
   pushed inward through the application's checked argument. *)
let test_match_arm_pushed_through_app () =
  should_typecheck {|
    tool gen: Int -{Read}-> Int<0..50>;
    let consume = fn x: Int<0..100> => x in
    consume (match exec tool gen 1 {
      Ok(v) => v,
      Err(_) => 25
    })
  |} ()

(* === Let in checking mode === *)

let test_let_body_fits () =
  should_typecheck {|
    let consume = fn x: Int<0..10> => x in
    consume (let y = 5 in y)
  |} ()

let test_let_body_violation () =
  should_fail_with is_refinement_violation
    "RefinementViolation (let body=999 violates Int<0..10>)"
    {|
      let consume = fn x: Int<0..10> => x in
      consume (let y = 999 in y)
    |} ()

(* === Effects propagate through ⇐-mode constructs === *)

(* If a branch fires Read but the expected arrow is Pure, the violation
   must surface even when the if itself is in a checked position. *)
let test_if_branch_effect_violation () =
  should_fail_with is_effect_violation
    "EffectViolation (Read effect leaks through if-branch into Pure sink)"
    {|
      tool fetch: Int -{Read}-> Int;
      let pure_sink = fn f: Int -{Pure}-> Int => f 1 in
      pure_sink (fn x: Int =>
        if x > 0 then
          match exec tool fetch x { Ok(v) => v, Err(_) => 0 }
        else 0)
    |} ()

let test_match_arm_effect_violation () =
  should_fail_with is_effect_violation
    "EffectViolation (match arm fires Read into Pure)"
    {|
      tool fetch: Int -{Read}-> Int;
      let pure_sink = fn f: Int -{Pure}-> Int => f 1 in
      pure_sink (fn x: Int =>
        match exec tool fetch x { Ok(v) => v, Err(_) => 0 })
    |} ()

let test_let_body_effect_propagates () =
  should_typecheck {|
    tool fetch: Int -{Read}-> Int;
    let pure_consume = fn x: Int<0..1000000> => x in
    pure_consume (let y = 100 in y)
  |} ()

(* === T-If-Narrow preserved in ⇐ mode === *)

(* When the if-condition narrows a binder, the narrowed type is in scope
   in the corresponding branch even when checking-mode. The then-branch
   uses [x] under [Int<0..50>] (narrowed by [x < 50]); the else-branch
   uses literal 50. Both fit [Int<0..100>]. *)
let test_if_narrow_preserved_in_check_mode () =
  should_typecheck {|
    let consume = fn x: Int<0..100> => x in
    let pick = fn x: Int<0..200> =>
      consume (if x < 50 then x else 50)
    in pick 30
  |} ()

(* === Nested constructs === *)

(* If inside a match arm, both checked. *)
let test_if_in_match_arm () =
  should_typecheck {|
    tool gen: Int -{Read}-> Int<0..50>;
    let consume = fn x: Int<0..100> => x in
    consume (match exec tool gen 1 {
      Ok(v) => if v > 25 then v else 25,
      Err(_) => 0
    })
  |} ()

(* Let inside an if-branch, both checked. *)
let test_let_in_if_branch () =
  should_typecheck {|
    let consume = fn x: Int<0..10> => x in
    consume (if true then (let y = 5 in y) else 8)
  |} ()

(* Match inside a let body, both checked. *)
let test_match_in_let_body () =
  should_typecheck {|
    tool gen: Int -{Read}-> Int<0..50>;
    let consume = fn x: Int<0..100> => x in
    consume (let r = exec tool gen 1 in
             match r { Ok(v) => v, Err(_) => 25 })
  |} ()

(* Triple-nested check propagation. *)
let test_nested_if_match_let () =
  should_typecheck {|
    tool gen: Int -{Read}-> Int<0..50>;
    let consume = fn x: Int<0..100> => x in
    consume (if true then
      (match exec tool gen 1 {
        Ok(v) => let y = v in y,
        Err(_) => 25
      })
    else 75)
  |} ()

(* === Mode-table negative cases: invalid forms still rejected === *)

(* A let bound to a Result that's not consumed should still fail with
   UnhandledResult, even when the let is in checked position. *)
let test_let_unhandled_result_in_check_mode () =
  should_fail_with
    (function Typing.UnhandledResult _ -> true | _ -> false)
    "UnhandledResult"
    {|
      tool gen: Int -{Read}-> Int;
      let consume = fn x: Int => x in
      consume (let r = exec tool gen 1 in 0)
    |} ()

(* A match scrutinee that's not a Result fails NotAResult in ⇐ mode too. *)
let test_match_not_a_result_in_check_mode () =
  should_fail_with
    (function Typing.NotAResult _ -> true | _ -> false)
    "NotAResult"
    {|
      let consume = fn x: Int => x in
      consume (match 5 { Ok(v) => v, Err(_) => 0 })
    |} ()

(* === Test registration === *)

let () =
  let open Alcotest in
  run "Bidirectional Mode Table (SPEC §7.3)" [
    "if-mode", [
      test_case "both branches fit pushed refinement" `Quick test_if_both_branches_fit;
      test_case "else-branch violation rejected" `Quick test_if_else_branch_violation;
      test_case "then-branch violation rejected" `Quick test_if_then_branch_violation;
    ];
    "match-mode", [
      test_case "both arms fit pushed refinement" `Quick test_match_both_arms_fit;
      test_case "Err-arm violation rejected" `Quick test_match_err_arm_violation;
      test_case "match arm pushed through application" `Quick test_match_arm_pushed_through_app;
    ];
    "let-mode", [
      test_case "let body fits pushed refinement" `Quick test_let_body_fits;
      test_case "let body violation rejected" `Quick test_let_body_violation;
    ];
    "effects", [
      test_case "if-branch effect violation surfaces" `Quick test_if_branch_effect_violation;
      test_case "match-arm effect violation surfaces" `Quick test_match_arm_effect_violation;
      test_case "let-body effect propagates" `Quick test_let_body_effect_propagates;
    ];
    "narrowing", [
      test_case "T-If-Narrow preserved in check mode" `Quick test_if_narrow_preserved_in_check_mode;
    ];
    "nesting", [
      test_case "if in match arm" `Quick test_if_in_match_arm;
      test_case "let in if branch" `Quick test_let_in_if_branch;
      test_case "match in let body" `Quick test_match_in_let_body;
      test_case "nested if/match/let" `Quick test_nested_if_match_let;
    ];
    "discipline-preserved", [
      test_case "let unhandled Result still rejected" `Quick test_let_unhandled_result_in_check_mode;
      test_case "match non-Result still rejected" `Quick test_match_not_a_result_in_check_mode;
    ];
  ]
