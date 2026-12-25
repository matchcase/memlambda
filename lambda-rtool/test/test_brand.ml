(** Surface-syntax + typing tests for the Brand kind (SPEC §4.2.5). *)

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

let is_coercion_trivial = function
  | Typing.CoercionTrivialInput _ -> true | _ -> false

let is_duplicate_brand = function
  | Typing.DuplicateBrand _ -> true | _ -> false

(* === Parsing brand declarations === *)

let test_parse_brand_decl () =
  match Lambda_rtool.parse_string {|
    brand UserId : String;
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

let test_parse_brand_annotation () =
  match Lambda_rtool.parse_string {|
    brand UserId : String;
    tool fetch_user: {id: String<:UserId>} -{Read}-> {name: String};
    "ok"
  |} with
  | Ok _ -> ()
  | Error e -> Alcotest.fail ("Parse: " ^ e)

(* === Coercion declarations === *)

let test_coercion_with_pattern_input_accepted () =
  should_typecheck {|
    brand UserId : String;
    coercion mint_userid : String<pat=UUID> -{Pure}-> String<:UserId>;
    "ok"
  |} ()

let test_coercion_with_enum_input_accepted () =
  should_typecheck {|
    brand StatusKey : String;
    coercion mint_status : String<{"OPEN","CLOSED"}> -{Pure}-> String<:StatusKey>;
    "ok"
  |} ()

let test_coercion_with_range_input_accepted () =
  should_typecheck {|
    brand SmallId : Int;
    coercion mint_id : Int<1..100> -{Pure}-> Int<:SmallId>;
    "ok"
  |} ()

let test_coercion_with_unrefined_input_rejected () =
  should_fail_with is_coercion_trivial
    "CoercionTrivialInput"
    {|
      brand UserId : String;
      coercion bad : String -{Pure}-> String<:UserId>;
      "ok"
    |}
    ()

let test_coercion_with_non_pure_rejected () =
  match Lambda_rtool.parse_string {|
    brand UserId : String;
    coercion bad : String<pat=UUID> -{Read}-> String<:UserId>;
    "ok"
  |} with
  | Error msg when (try
                      ignore (Str.search_forward (Str.regexp "must be Pure") msg 0);
                      true
                    with Not_found -> false) -> ()
  | Error msg -> Alcotest.fail ("expected 'must be Pure', got: " ^ msg)
  | Ok _ -> Alcotest.fail "expected parse error on non-pure coercion"

(* === Brand subtype is nominal disjointness === *)

let test_distinct_brands_disjoint () =
  should_fail_with is_refinement_violation
    "RefinementViolation (UserId vs OrderId)"
    {|
      brand UserId : String;
      brand OrderId : String;
      coercion mint_user : String<pat=UUID> -{Pure}-> String<:UserId>;
      tool place_order: {customer: String<:OrderId>} -{Write}-> Unit;
      let uid = mint_user "550e8400-e29b-41d4-a716-446655440000" in
      match exec tool place_order {customer = uid} {
        Ok(_) => "ok",
        Err(e) => e
      }
    |}
    ()

let test_brand_flows_into_matching_param () =
  should_typecheck {|
    brand UserId : String;
    coercion mint_user : String<pat=UUID> -{Pure}-> String<:UserId>;
    tool fetch_user: {id: String<:UserId>} -{Read}-> {name: String};
    let uid = mint_user "550e8400-e29b-41d4-a716-446655440000" in
    match exec tool fetch_user {id = uid} {
      Ok(u) => u.name,
      Err(e) => e
    }
  |} ()

(* Regression for v4 review P1: DuplicateBrand variant (was DuplicateTool). *)
let test_duplicate_brand_rejected () =
  should_fail_with is_duplicate_brand
    "DuplicateBrand"
    {|
      brand UserId : String;
      brand UserId : Int;
      "ok"
    |}
    ()

let test_unbranded_string_rejected_for_branded_param () =
  should_fail_with is_refinement_violation
    "RefinementViolation (raw string for branded param)"
    {|
      brand UserId : String;
      tool fetch_user: {id: String<:UserId>} -{Read}-> {name: String};
      match exec tool fetch_user {id = "raw-string"} {
        Ok(u) => u.name,
        Err(e) => e
      }
    |}
    ()

(* === Test suite === *)

let () =
  Alcotest.run "brand" [
    "parsing", [
      "brand-decl", `Quick, test_parse_brand_decl;
      "brand-annotation", `Quick, test_parse_brand_annotation;
    ];
    "coercion-well-formed", [
      "pattern-input", `Quick, test_coercion_with_pattern_input_accepted;
      "enum-input", `Quick, test_coercion_with_enum_input_accepted;
      "range-input", `Quick, test_coercion_with_range_input_accepted;
      "trivial-input-rejected", `Quick, test_coercion_with_unrefined_input_rejected;
      "non-pure-rejected", `Quick, test_coercion_with_non_pure_rejected;
    ];
    "nominal-subtype", [
      "distinct-disjoint", `Quick, test_distinct_brands_disjoint;
      "matching-flows", `Quick, test_brand_flows_into_matching_param;
      "unbranded-rejected", `Quick, test_unbranded_string_rejected_for_branded_param;
    ];
    "duplicates", [
      "duplicate-brand", `Quick, test_duplicate_brand_rejected;
    ];
  ]
