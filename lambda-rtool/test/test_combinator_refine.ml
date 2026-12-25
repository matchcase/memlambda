(** Tests for combinator refinement propagation (SPEC §4.5.6 + §7.3).

    [map] and [traverse] preserve the input list's length on the output and
    propagate per-element refinements into the callback body via a checking-
    mode binding (the parameter is bound at the meet of declared and
    input-derived types). [filter] preserves the element type verbatim and
    widens the length to [0..n_hi]. [fold] is unchanged (accumulator-widened
    per the existing rule). *)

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

let is_type_mismatch = function
  | Typing.TypeMismatch _ -> true | _ -> false

(* === Map: length preservation === *)

(* [1; 2; 3] has length 3..3; the tool requires List<len 3..3, Int>. After
   [map (fn x: Int => x) xs], the length must still be 3..3. *)
let test_map_preserves_length () =
  should_typecheck {|
    tool consume: {xs: List<len 3..3, Int>} -{Read}-> Unit;
    let xs = [1, 2, 3] in
    let ys = map (fn x: Int => x) xs in
    match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e }
  |} ()

let test_map_length_mismatch_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (map output length 3..3 vs sink 5..5)"
    {|
      tool consume: {xs: List<len 5..5, Int>} -{Read}-> Unit;
      let xs = [1, 2, 3] in
      let ys = map (fn x: Int => x) xs in
      match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* === Map: element refinement propagation into body === *)

(* The tool returns [List<len 3..3, Int<0..100>>]. Inside [map (fn x: Int =>
   x + 1)], the parameter [x] is bound at the meet of declared [Int] and
   input-derived [Int<0..100>], i.e. [Int<0..100>]. By refined arithmetic
   (SPEC §4.4.1), [x + 1] has type [Int<1..101>]. The output flows into a
   sink expecting [List<len 3..3, Int<1..101>>]. *)
let test_map_propagates_element_refinement () =
  should_typecheck {|
    tool gen: Unit -{Read}-> List<len 3..3, Int<0..100>>;
    tool consume: {xs: List<len 3..3, Int<1..101>>} -{Read}-> Unit;
    match exec tool gen () {
      Ok(xs) =>
        let ys = map (fn x: Int => x + 1) xs in
        match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e },
      Err(e) => e
    }
  |} ()

(* If the body's refinement does not subtype the sink's refinement, the
   call site is rejected. Without propagation, [x : Int] gives [x + 1 :
   Int] and the sink's [Int<0..0>] always rejects; the *interesting* case
   is one that would erroneously pass without the meet, which is harder to
   construct. We pin the failure direction here as a baseline. *)
let test_map_element_refinement_rejected_when_out_of_range () =
  should_fail_with is_refinement_violation
    "RefinementViolation (map output Int<1..101> ⊄ Int<0..0>)"
    {|
      tool gen: Unit -{Read}-> List<len 3..3, Int<0..100>>;
      tool consume: {xs: List<len 3..3, Int<0..0>>} -{Read}-> Unit;
      match exec tool gen () {
        Ok(xs) =>
          let ys = map (fn x: Int => x + 1) xs in
          match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e },
        Err(e) => e
      }
    |}
    ()

(* === Map: structural mismatch === *)

let test_map_structural_mismatch_rejected () =
  match parse_and_check
    "map (fn x: Int => x + 1) [\"hello\", \"world\"]"
  with
  | Error (`Type _) -> ()
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Ok _ -> Alcotest.fail "Expected type error on Int callback over String list"

(* === Map: non-Lam callback (named function via let) === *)

let test_map_named_callback () =
  should_typecheck {|
    let f = fn x: Int => x + 1 in
    map f [1, 2, 3]
  |} ()

(* === Filter: element refinement preserved === *)

let test_filter_preserves_element_refinement () =
  should_typecheck {|
    tool gen: Unit -{Read}-> List<len 0..10, Int<0..100>>;
    tool consume: {xs: List<len 0..10, Int<0..100>>} -{Read}-> Unit;
    match exec tool gen () {
      Ok(xs) =>
        let ys = filter (fn x: Int => x > 50) xs in
        match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e },
      Err(e) => e
    }
  |} ()

(* === Filter: length is widened to 0..n_hi === *)

(* Filter on a list of length [3..3] returns length [0..3]; the lower
   bound drops to 0 because every element could be removed. A sink
   demanding length [3..3] must reject. *)
let test_filter_widens_lower_bound () =
  should_fail_with is_refinement_violation
    "RefinementViolation (filter output 0..3 ⊄ 3..3)"
    {|
      tool consume: {xs: List<len 3..3, Int>} -{Read}-> Unit;
      let xs = [1, 2, 3] in
      let ys = filter (fn x: Int => x > 0) xs in
      match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

let test_filter_widens_to_at_least_one_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (filter output 0..3 ⊄ ≥ 1)"
    {|
      tool consume: {xs: List<len 1..10, Int>} -{Read}-> Unit;
      let xs = [1, 2, 3] in
      let ys = filter (fn x: Int => x > 0) xs in
      match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e }
    |}
    ()

(* Filter preserves the upper bound; output length subtypes 0..3. *)
let test_filter_preserves_upper_bound () =
  should_typecheck {|
    tool consume: {xs: List<len 0..3, Int>} -{Read}-> Unit;
    let xs = [1, 2, 3] in
    let ys = filter (fn x: Int => x > 0) xs in
    match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e }
  |} ()

(* === Filter: predicate non-Bool still rejected === *)

let test_filter_non_bool_predicate_rejected () =
  should_fail_with is_type_mismatch "TypeMismatch (filter wants Bool)"
    "filter (fn x: Int => 42) [1, 2, 3]"
    ()

(* === Traverse: length preserved on inner list === *)

let test_traverse_preserves_inner_length () =
  should_typecheck {|
    tool ping: Int -{Read}-> Int;
    tool consume: {xs: List<len 3..3, Int>} -{Read}-> Unit;
    let xs = [1, 2, 3] in
    let ts = traverse (fn x: Int => exec tool ping x) xs in
    match ts {
      Ok(ys) => match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e },
      Err(_) => "err"
    }
  |} ()

let test_traverse_inner_length_mismatch_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (traverse inner len 3..3 vs sink 5..5)"
    {|
      tool ping: Int -{Read}-> Int;
      tool consume: {xs: List<len 5..5, Int>} -{Read}-> Unit;
      let xs = [1, 2, 3] in
      let ts = traverse (fn x: Int => exec tool ping x) xs in
      match ts {
        Ok(ys) => match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e },
        Err(_) => "err"
      }
    |}
    ()

(* === Compatibility with existing tests === *)

let test_pure_map_callback_accepted () =
  should_typecheck "map (fn x: Int => x + 1) [1, 2, 3]" ()

let test_pure_filter_callback_accepted () =
  should_typecheck "filter (fn x: Int => x > 2) [1, 2, 3]" ()

let test_traverse_basic_accepted () =
  should_typecheck {|
    tool t: Int -{Read}-> Int;
    match traverse (fn x: Int => exec tool t x) [1, 2, 3] {
      Ok(_) => "ok",
      Err(e) => e
    }
  |} ()

(* Effect violations still fire on non-pure map/filter callbacks. *)
let test_map_effectful_callback_still_rejected () =
  let is_effect_violation = function
    | Typing.EffectViolation _ -> true | _ -> false
  in
  should_fail_with is_effect_violation "EffectViolation"
    {|
      tool t: Int -{Read}-> Int;
      let f = fn x: Int =>
        match exec tool t x { Ok(v) => v, Err(_) => 0 }
      in
      map f [1, 2]
    |}
    ()

(* === NotAList: combinator over non-list === *)

let test_map_not_a_list () =
  let is_not_a_list = function
    | Typing.NotAList _ -> true | _ -> false
  in
  should_fail_with is_not_a_list "NotAList (map over int)"
    "map (fn x: Int => x + 1) 42"
    ()

let test_filter_not_a_list () =
  let is_not_a_list = function
    | Typing.NotAList _ -> true | _ -> false
  in
  should_fail_with is_not_a_list "NotAList (filter over int)"
    "filter (fn x: Int => true) 42"
    ()

let test_traverse_not_a_list () =
  let is_not_a_list = function
    | Typing.NotAList _ -> true | _ -> false
  in
  should_fail_with is_not_a_list "NotAList (traverse over int)"
    {|
      tool t: Int -{Read}-> Int;
      traverse (fn x: Int => exec tool t x) 42
    |}
    ()

(* === Soundness: declared narrower than input is rejected ===

   Per SPEC §4.5.6 and arrow contravariance, a callback cannot promise to
   accept a NARROWER input type than the list provides. If the LLM writes
   [fn x: Int<5..5> => ...] but the list contains all of [1, 2, 3], the
   binding [x : Int<5..5>] is a lie; at runtime [x] is bound to [1],
   violating the per-kind value-validity invariant (T5). The combinator
   call site must reject. *)
let test_map_declared_narrower_than_input_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (declared Int<5..5> ⊄ input Int)"
    {|
      let consume_5 = fn n: Int<5..5> => n in
      map (fn x: Int<5..5> => consume_5 x) [1, 2, 3]
    |}
    ()

(* Same shape, range case: declared Int<10..20>, input Int<0..100>. *)
let test_map_declared_subrange_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (Int<0..100> ⊄ Int<10..20>)"
    {|
      tool gen: Unit -{Read}-> List<len 3..3, Int<0..100>>;
      match exec tool gen () {
        Ok(xs) =>
          let consume = fn n: Int<10..20> => n in
          let ys = map (fn x: Int<10..20> => consume x) xs in
          ys,
        Err(_) => ([]: Int)
      }
    |}
    ()

let test_filter_declared_narrower_than_input_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (filter declared Int<5..5> ⊄ input Int)"
    {|
      let inspect_5 = fn n: Int<5..5> => true in
      filter (fn x: Int<5..5> => inspect_5 x) [1, 2, 3]
    |}
    ()

let test_traverse_declared_narrower_than_input_rejected () =
  should_fail_with is_refinement_violation
    "RefinementViolation (traverse declared Int<5..5> ⊄ input Int)"
    {|
      tool t: Int<5..5> -{Read}-> Int;
      traverse (fn x: Int<5..5> => exec tool t x) [1, 2, 3]
    |}
    ()

(* === Soundness: arrow-effect subtyping on nested arrows ===

   When the input list contains effectful arrows ([List<_, Unit -{Write}->
   Int>]) and the callback declares a Pure-arrow parameter, the standard
   refinement subtype check passes (no refinements at the outer position),
   but the body would invoke an effectful function as if it were Pure.
   [check_arrow_effects] walks containers to catch this.

   This was the round-1 P0 finding: with only [subtype_refinements], a
   non-Lam callback bypasses arrow-effect subtyping entirely (the named
   function was typed at its declaration site under a Pure-arrow
   parameter, so its body has empty effects, and [map] sees a Pure
   callback). *)
let is_effect_violation = function
  | Typing.EffectViolation _ -> true | _ -> false

let test_map_named_callback_arrow_effect_leak_rejected () =
  should_fail_with is_effect_violation
    "EffectViolation (named callback's Pure arrow ⊄ Write input arrow)"
    {|
      tool produce_effectful: Unit -{Read}-> List<len 1..1, Unit -{Write}-> Int>;
      let invoke = fn f: Unit -> Int => f () in
      match exec tool produce_effectful () {
        Ok(funcs) => map invoke funcs,
        Err(_) => ([]: Int)
      }
    |}
    ()

let test_map_lam_callback_arrow_effect_leak_rejected () =
  should_fail_with is_effect_violation
    "EffectViolation (lam callback's body fires Write via input arrow)"
    {|
      tool produce_effectful: Unit -{Read}-> List<len 1..1, Unit -{Write}-> Int>;
      match exec tool produce_effectful () {
        Ok(funcs) => map (fn f: Unit -> Int => f ()) funcs,
        Err(_) => ([]: Int)
      }
    |}
    ()

let test_traverse_named_callback_arrow_effect_leak_rejected () =
  should_fail_with is_effect_violation
    "EffectViolation (named traverse callback Pure ⊄ Write)"
    {|
      tool produce_effectful: Unit -{Read}-> List<len 1..1, Unit -{Write}-> Int>;
      tool wrap: Int -{Pure}-> Int;
      let safe_invoke = fn f: Unit -> Int =>
        exec tool wrap (f ())
      in
      match exec tool produce_effectful () {
        Ok(funcs) => match traverse safe_invoke funcs {
          Ok(_) => 0,
          Err(_) => 0
        },
        Err(_) => 0
      }
    |}
    ()

(* Nested-container variants: arrow buried inside a record field or a
   Result arm. The walker must traverse TRecord rows and TResult arms
   recursively; these tests pin that walk against future regressions. *)
let test_map_record_field_arrow_effect_leak_rejected () =
  should_fail_with is_effect_violation
    "EffectViolation (record field arrow Pure ⊄ Write)"
    {|
      tool gen: Unit -{Read}-> List<len 1..1, {f: Unit -{Write}-> Int}>;
      let invoke = fn r: {f: Unit -> Int} => (r.f) () in
      match exec tool gen () {
        Ok(rs) => map invoke rs,
        Err(_) => ([]: Int)
      }
    |}
    ()

let test_map_result_arm_arrow_effect_leak_rejected () =
  should_fail_with is_effect_violation
    "EffectViolation (Result Ok arm arrow Pure ⊄ Write)"
    {|
      tool gen: Unit -{Read}-> List<len 1..1, Result<Unit -{Write}-> Int, String>>;
      let pick = fn r: Result<Unit -> Int, String> =>
        match r { Ok(f) => f (), Err(_) => 0 }
      in
      match exec tool gen () {
        Ok(xs) => map pick xs,
        Err(_) => ([]: Int)
      }
    |}
    ()

(* Filter predicate parameter contains a nested arrow with mismatched
   effects; same exploit shape as map. *)
let test_filter_named_callback_arrow_effect_leak_rejected () =
  should_fail_with is_effect_violation
    "EffectViolation (filter named callback Pure ⊄ Write)"
    {|
      tool produce_effectful: Unit -{Read}-> List<len 1..1, Unit -{Write}-> Int>;
      let truthy = fn f: Unit -> Int => true in
      match exec tool produce_effectful () {
        Ok(funcs) => filter truthy funcs,
        Err(_) => ([]: Unit -{Write}-> Int)
      }
    |}
    ()

(* === Empty list preserves length 0..0 through map === *)

let test_map_empty_list_length () =
  should_typecheck {|
    tool consume: {xs: List<len 0..0, Int>} -{Read}-> Unit;
    let ys = map (fn x: Int => x + 1) ([]:Int) in
    match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e }
  |} ()

(* === Filter-narrow (SPEC §4.5.6 P): the predicate's then-branch
       refinement is meet'd into the output element type ====================== *)

(* [filter (fn x => x > 5) xs] narrows the output list's element to
   [Int<6..>]. The combinator-call output type can flow into a sink
   that expects the narrowed bound. *)
let test_filter_narrow_int_gt () =
  should_typecheck {|
    let consume = fn x: Int<6..> => x in
    fn xs: List Int =>
      map consume (filter (fn x: Int => x > 5) xs)
  |} ()

(* [filter (fn x => x == 5) xs] narrows to [Int<5..5>]. *)
let test_filter_narrow_int_eq () =
  should_typecheck {|
    let consume = fn x: Int<5..5> => x in
    fn xs: List Int =>
      map consume (filter (fn x: Int => x == 5) xs)
  |} ()

(* [filter (fn s => length(s) > 0) xs] narrows the output element to
   [String<len 1..>]. SPEC §4.5.5 leaf form for the Length component. *)
let test_filter_narrow_length () =
  should_typecheck {|
    let consume = fn s: String<len 1..> => s in
    fn xs: List String =>
      map consume (filter (fn s: String => length(s) > 0) xs)
  |} ()

(* Filter-narrow does NOT widen beyond the input element refinement;
   the meet preserves the original bound. Asking for a tighter bound
   than the predicate provides must fail. *)
let test_filter_narrow_does_not_satisfy_tighter_bound () =
  should_fail_with is_refinement_violation
    "RefinementViolation (filter narrow Int<6..> ⊄ Int<10..>)"
    {|
      let consume = fn x: Int<10..> => x in
      fn xs: List Int =>
        map consume (filter (fn x: Int => x > 5) xs)
    |}
    ()

(* Filter-narrow composes with the input refinement: filter on a
   [List Int<0..100>] with predicate [x > 5] yields [List Int<6..100>]
   (meet of input and narrow). *)
let test_filter_narrow_meets_input_refinement () =
  should_typecheck {|
    tool gen: Unit -{Read}-> List<len 0..10, Int<0..100>>;
    tool consume: {xs: List<len 0..10, Int<6..100>>} -{Read}-> Unit;
    match exec tool gen () {
      Ok(xs) =>
        let ys = filter (fn x: Int => x > 5) xs in
        match exec tool consume {xs = ys} { Ok(_) => "ok", Err(e) => e },
      Err(e) => e
    }
  |} ()

(* Non-Lam callback (let-bound, Var) doesn't narrow; sound default
   when we can't statically inspect the predicate body. *)
let test_filter_narrow_non_lam_callback_does_not_narrow () =
  should_fail_with is_refinement_violation
    "RefinementViolation (named callback doesn't narrow)"
    {|
      let pred = fn x: Int => x > 5 in
      let consume = fn x: Int<6..> => x in
      fn xs: List Int =>
        map consume (filter pred xs)
    |}
    ()

(* Unrecognized predicate (e.g., conjunction with non-leaf form);
   parse_predicate returns PUnknown for forms outside the closed
   grammar. Falls through to the input element type. *)
let test_filter_narrow_unrecognized_predicate () =
  (* [if x > 5 then true else false] is structurally [If], not a
     leaf-form BinOp; falls through. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (unrecognized predicate falls through)"
    {|
      let consume = fn x: Int<6..> => x in
      fn xs: List Int =>
        map consume
          (filter (fn x: Int => if x > 5 then true else false) xs)
    |}
    ()

(* SPEC §4.5.6: Brand and Taint preserved verbatim. The predicate
   only constrains Range, so a sink-tagged input retains its taint
   in the output. *)
let test_filter_narrow_preserves_taint () =
  should_typecheck {|
    sanitizer escape: String<raw> -{Pure}->
      Result<String<sink=SQL[Fragment(Literal)]>, String<{"E"}>>;
    fn xs: List String<sink=SQL[Fragment(Literal)]> =>
      let ys = filter (fn s: String => length(s) > 0) xs in
      ys
  |} ()

(* === Test suite === *)

let () =
  Alcotest.run "combinator-refine" [
    "map-length", [
      "preserves", `Quick, test_map_preserves_length;
      "mismatch-rejected", `Quick, test_map_length_mismatch_rejected;
      "empty-list", `Quick, test_map_empty_list_length;
    ];
    "map-element", [
      "propagates-refinement", `Quick, test_map_propagates_element_refinement;
      "out-of-range-rejected", `Quick, test_map_element_refinement_rejected_when_out_of_range;
      "structural-mismatch", `Quick, test_map_structural_mismatch_rejected;
      "named-callback", `Quick, test_map_named_callback;
    ];
    "filter", [
      "preserves-element", `Quick, test_filter_preserves_element_refinement;
      "widens-lower-bound", `Quick, test_filter_widens_lower_bound;
      "widens-non-empty-rejected", `Quick, test_filter_widens_to_at_least_one_rejected;
      "preserves-upper-bound", `Quick, test_filter_preserves_upper_bound;
      "non-bool-predicate", `Quick, test_filter_non_bool_predicate_rejected;
    ];
    "filter-narrow", [
      "narrow-int-gt", `Quick, test_filter_narrow_int_gt;
      "narrow-int-eq", `Quick, test_filter_narrow_int_eq;
      "narrow-length", `Quick, test_filter_narrow_length;
      "tighter-bound-rejected", `Quick,
        test_filter_narrow_does_not_satisfy_tighter_bound;
      "meets-input-refinement", `Quick,
        test_filter_narrow_meets_input_refinement;
      "non-lam-callback-no-narrow", `Quick,
        test_filter_narrow_non_lam_callback_does_not_narrow;
      "unrecognized-predicate-no-narrow", `Quick,
        test_filter_narrow_unrecognized_predicate;
      "preserves-taint", `Quick, test_filter_narrow_preserves_taint;
    ];
    "traverse", [
      "preserves-inner-length", `Quick, test_traverse_preserves_inner_length;
      "inner-mismatch-rejected", `Quick, test_traverse_inner_length_mismatch_rejected;
      "basic", `Quick, test_traverse_basic_accepted;
    ];
    "compatibility", [
      "pure-map", `Quick, test_pure_map_callback_accepted;
      "pure-filter", `Quick, test_pure_filter_callback_accepted;
      "map-effectful-rejected", `Quick, test_map_effectful_callback_still_rejected;
    ];
    "not-a-list", [
      "map", `Quick, test_map_not_a_list;
      "filter", `Quick, test_filter_not_a_list;
      "traverse", `Quick, test_traverse_not_a_list;
    ];
    "soundness", [
      "map-declared-narrower", `Quick, test_map_declared_narrower_than_input_rejected;
      "map-declared-subrange", `Quick, test_map_declared_subrange_rejected;
      "filter-declared-narrower", `Quick, test_filter_declared_narrower_than_input_rejected;
      "traverse-declared-narrower", `Quick, test_traverse_declared_narrower_than_input_rejected;
      "map-named-arrow-effect", `Quick, test_map_named_callback_arrow_effect_leak_rejected;
      "map-lam-arrow-effect", `Quick, test_map_lam_callback_arrow_effect_leak_rejected;
      "traverse-named-arrow-effect", `Quick, test_traverse_named_callback_arrow_effect_leak_rejected;
      "filter-named-arrow-effect", `Quick, test_filter_named_callback_arrow_effect_leak_rejected;
      "map-record-field-arrow-effect", `Quick, test_map_record_field_arrow_effect_leak_rejected;
      "map-result-arm-arrow-effect", `Quick, test_map_result_arm_arrow_effect_leak_rejected;
    ];
  ]
