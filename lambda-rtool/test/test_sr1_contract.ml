(* Finite conformance checks for the bounded SR-1 contract.

   These are deliberately small falsifiers. They exercise the public
   refinement operations and a few end-to-end boundaries; they are not a
   mechanized soundness proof. *)

open Lambda_rtool
open Refine

let bounded lo hi = { lo = Bounded lo; hi = Bounded hi }

let endpoint = function
  | Bounded n -> n
  | NegInf -> min_int
  | PosInf -> max_int

let contains r n = endpoint r.lo <= n && n <= endpoint r.hi

let assert_hull_contains name r values =
  List.iter (fun n ->
    Alcotest.(check bool) (name ^ " contains " ^ string_of_int n)
      true (contains r n)) values

let test_finite_range_arithmetic_is_conservative () =
  let xs = [ -3; -1; 0; 1; 4 ] in
  let ys = [ -2; 0; 3 ] in
  let check_result name op expected =
    match op with
    | Hull r -> assert_hull_contains name r expected
    | HullOverflow _ -> Alcotest.fail (name ^ " unexpectedly overflowed")
  in
  check_result "add" (range_add (bounded (-3) 4) (bounded (-2) 3))
    (List.flatten (List.map (fun x -> List.map (fun y -> x + y) ys) xs));
  check_result "sub" (range_sub (bounded (-3) 4) (bounded (-2) 3))
    (List.flatten (List.map (fun x -> List.map (fun y -> x - y) ys) xs));
  check_result "mul" (range_mul (bounded (-3) 4) (bounded (-2) 3))
    (List.flatten (List.map (fun x -> List.map (fun y -> x * y) ys) xs));
  check_result "neg" (range_neg (bounded (-3) 4)) (List.map (fun x -> -x) xs)

let test_overflow_is_explicit () =
  match range_add (bounded (max_int - 1) max_int) (bounded 1 1) with
  | HullOverflow _ -> ()
  | Hull _ -> Alcotest.fail "overflow must be represented as HullOverflow"

let test_runtime_mul_overflow_does_not_wrap_to_zero () =
  (* 2^32 * 2^32 = 2^64 wraps to 0 in 64-bit Int64.mul; runtime checked_mul
     must return Err("Overflow"), never Ok(0). *)
  let source = {|
    let a = 4294967296 in
    let b = 4294967296 in
    match a * b {
      Ok(_) => "wrapped",
      Err(e) => e
    }
  |} in
  match Lambda_rtool.parse_string source with
  | Error e -> Alcotest.fail ("parse error: " ^ e)
  | Ok prog ->
    (match Typing.check_program prog with
     | Error errors ->
       Alcotest.fail (String.concat "; " (List.map Typing.format_error errors))
     | Ok _ ->
       match Eval.eval_program prog with
       | Ok (Eval.VString "Overflow") -> ()
       | Ok (Eval.VString s) -> Alcotest.fail ("expected Overflow, got: " ^ s)
       | Ok _ -> Alcotest.fail "expected VString \"Overflow\""
       | Error err -> Alcotest.fail (Eval.pretty_runtime_error err))

let test_pattern_overlap_preserves_intersection () =
  Alcotest.(check bool) "IntegerString accepts 12" true
    (pattern_matches PatIntegerString "12");
  Alcotest.(check bool) "DecimalString accepts 12" true
    (pattern_matches PatDecimalString "12");
  let inter = pattern_meet PatIntegerString PatDecimalString in
  Alcotest.(check bool) "overlapping pattern meet is NOT bottom" false
    (pattern_is_bot inter);
  Alcotest.(check bool) "intersection still accepts shared witness 12" true
    (pattern_matches inter "12");
  Alcotest.(check bool) "intersection rejects DecimalString-only 12.5" false
    (pattern_matches inter "12.5");
  Alcotest.(check bool) "intersection ≤ IntegerString" true
    (pattern_subtype inter PatIntegerString);
  Alcotest.(check bool) "intersection ≤ DecimalString" true
    (pattern_subtype inter PatDecimalString);
  Alcotest.(check bool) "provably disjoint UUID ⊓ Email = bottom" true
    (pattern_is_bot (pattern_meet PatUUID PatEmail));
  (* Additional structurally disjoint pairs (first-char, separator counts,
     first-hyphen position) and empty-conjunction consistency: *)
  Alcotest.(check bool) "UUID ⊓ ISO8601 = bottom" true
    (pattern_is_bot (pattern_meet PatUUID PatISO8601));
  Alcotest.(check bool) "UUID ⊓ LanguageTag = bottom" true
    (pattern_is_bot (pattern_meet PatUUID PatLanguageTag));
  Alcotest.(check bool) "URLPath ⊓ MIMEType = bottom" true
    (pattern_is_bot (pattern_meet PatURLPath PatMIMEType));
  Alcotest.(check bool) "IPv4 ⊓ JWT = bottom" true
    (pattern_is_bot (pattern_meet PatIPv4 PatJWT));
  Alcotest.(check bool) "IntegerString ⊓ Identifier = bottom" true
    (pattern_is_bot (pattern_meet PatIntegerString PatIdentifier));
  Alcotest.(check bool) "PatAnd [] is bottom" true
    (pattern_is_bot (PatAnd []));
  Alcotest.(check bool) "PatAnd [] matches nothing" false
    (pattern_matches (PatAnd []) "42");
  Alcotest.(check bool) "nested PatAnd [PatAnd []; PatHex] is bottom" true
    (pattern_is_bot (PatAnd [PatAnd []; PatHex]))

let test_brand_and_sink_joins_are_partial () =
  Alcotest.(check bool) "distinct brands have no implicit join" true
    (brand_join (Brand "UserId") (Brand "OrderId") = None);
  Alcotest.(check bool) "distinct sink positions have no certified join" true
    (taint_join (Sink ("SQL", SqlFragmentLiteral))
       (Sink ("SQL", SqlFragmentIdentifier)) = None)

let test_unimplemented_take_is_rejected () =
  match Lambda_rtool.parse_string "take 1 []" with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "SR-1 must not silently accept unsupported take"

let test_pattern_boundary_is_catchable () =
  let source = {|
    tool fetch_user: {id: String<pat=UUID>} -{Read}-> Unit;
    match exec tool fetch_user {id = "bad"} {
      Ok(_) => "ok",
      Err(_) => "err"
    }
  |} in
  match Lambda_rtool.parse_string source with
  | Error e -> Alcotest.fail ("parse error: " ^ e)
  | Ok prog ->
    (match Typing.check_program prog with
     | Error errors ->
       Alcotest.fail (String.concat "; " (List.map Typing.format_error errors))
     | Ok _ ->
       match Eval.eval_program prog with
       | Error (Eval.PatternViolation { pattern = "UUID"; direction = "input"; _ }) -> ()
       | Error error -> Alcotest.fail (Eval.pretty_runtime_error error)
       | Ok _ -> Alcotest.fail "invalid Pattern input crossed the boundary")

let () =
  Alcotest.run "sr1-contract" [
    "domains", [
      "finite arithmetic", `Quick, test_finite_range_arithmetic_is_conservative;
      "overflow is explicit", `Quick, test_overflow_is_explicit;
      "runtime mul overflow", `Quick, test_runtime_mul_overflow_does_not_wrap_to_zero;
      "pattern overlap preserves intersection", `Quick, test_pattern_overlap_preserves_intersection;
      "partial joins", `Quick, test_brand_and_sink_joins_are_partial;
      "unsupported take", `Quick, test_unimplemented_take_is_rejected;
    ];
    "boundaries", [
      "pattern failure", `Quick, test_pattern_boundary_is_catchable;
    ];
  ]
