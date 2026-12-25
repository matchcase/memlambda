(** Unit tests for the λ-Tool type checker *)

open Lambda_rtool

(* Test helpers *)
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

(* Check that typecheck fails with a specific error constructor *)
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

let is_effect_violation = function
  | Typing.EffectViolation _ -> true | _ -> false

let is_unhandled_result = function
  | Typing.UnhandledResult _ -> true | _ -> false

let is_missing_field = function
  | Typing.MissingField _ -> true | _ -> false

let is_type_mismatch = function
  | Typing.TypeMismatch _ -> true | _ -> false

let is_unbound_variable = function
  | Typing.UnboundVariable _ -> true | _ -> false

let is_unbound_tool = function
  | Typing.UnboundTool _ -> true | _ -> false

let is_duplicate_field = function
  | Typing.DuplicateField _ -> true | _ -> false

let is_duplicate_tool = function
  | Typing.DuplicateTool _ -> true | _ -> false

let is_not_a_record = function
  | Typing.NotARecord _ -> true | _ -> false

let is_not_a_function = function
  | Typing.NotAFunction _ -> true | _ -> false

let is_not_a_list = function
  | Typing.NotAList _ -> true | _ -> false

let is_not_a_result = function
  | Typing.NotAResult _ -> true | _ -> false

let is_row_unification_failed = function
  | Typing.RowUnificationFailed _ -> true | _ -> false

let is_linearity_violation = function
  | Typing.LinearityViolation _ -> true | _ -> false

let is_unused_linear = function
  | Typing.UnusedLinear _ -> true | _ -> false

(* Test cases *)

(* Basic expressions type check *)
let test_literals =
  let open Alcotest in
  [
    test_case "unit" `Quick (should_typecheck "()");
    test_case "bool true" `Quick (should_typecheck "true");
    test_case "bool false" `Quick (should_typecheck "false");
    test_case "int" `Quick (should_typecheck "42");
    test_case "string" `Quick (should_typecheck "\"hello\"");
  ]

(* Lambda and application *)
let test_functions =
  let open Alcotest in
  [
    test_case "identity" `Quick
      (should_typecheck "fn x: Int => x");
    test_case "const" `Quick
      (should_typecheck "fn x: Int => fn y: Bool => x");
    test_case "application" `Quick
      (should_typecheck "(fn x: Int => x) 42");
  ]

(* Let bindings *)
let test_let =
  let open Alcotest in
  [
    test_case "let simple" `Quick
      (should_typecheck "let x = 42 in x");
    test_case "let nested" `Quick
      (should_typecheck "let x = 42 in let y = true in x");
  ]

(* Records and projections *)
let test_records =
  let open Alcotest in
  [
    test_case "empty record" `Quick
      (should_typecheck "{}");
    test_case "simple record" `Quick
      (should_typecheck "{name = \"alice\", age = 30}");
    test_case "field projection" `Quick
      (should_typecheck "{name = \"alice\"}.name");
    test_case "missing field fails" `Quick
      (should_fail_with is_missing_field "MissingField" "{name = \"alice\"}.age");
  ]

(* Result types - mandatory handling *)
let test_results =
  let open Alcotest in
  [
    test_case "Ok construction" `Quick
      (should_typecheck "match Ok 42 { Ok(x) => x, Err(e) => 0 }");
    test_case "Err construction" `Quick
      (should_typecheck "match Err \"error\" { Ok(x) => x, Err(e) => 0 }");
    test_case "unhandled Ok rejected" `Quick
      (should_fail_with is_unhandled_result "UnhandledResult" "Ok 42");
    test_case "unhandled Err rejected" `Quick
      (should_fail_with is_unhandled_result "UnhandledResult" "Err \"error\"");
    test_case "match both branches" `Quick
      (should_typecheck
        "match Ok 42 { Ok(x) => x, Err(e) => 0 }");
    test_case "match preserves type" `Quick
      (should_typecheck
        "match Err \"oops\" { Ok(x) => x, Err(e) => 0 }");
  ]

(* Lists and bounded iteration *)
let test_lists =
  let open Alcotest in
  [
    test_case "empty list" `Quick
      (should_typecheck "[]: Int");
    test_case "cons" `Quick
      (should_typecheck "[1 | []: Int]");
    test_case "list literal" `Quick
      (should_typecheck "[1, 2, 3]");
    test_case "map" `Quick
      (should_typecheck "map (fn x: Int => x) [1, 2, 3]");
    test_case "filter" `Quick
      (should_typecheck "filter (fn x: Int => true) [1, 2, 3]");
    test_case "fold" `Quick
      (should_typecheck "fold (fn acc: Int => fn x: Int => acc) 0 [1, 2, 3]");
  ]

(* Tools *)
let test_tools =
  let open Alcotest in
  [
    test_case "tool declaration and use" `Quick
      (should_typecheck
        "tool query: String -{Read}-> {rows: Int};\n\
         match exec tool query \"SELECT 1\" { Ok(r) => r.rows, Err(e) => 0 }");
    test_case "unhandled tool result rejected" `Quick
      (should_fail_with is_unhandled_result "UnhandledResult"
        "tool query: String -{Read}-> {rows: Int};\n\
         exec tool query \"SELECT 1\"");
    test_case "tool returns Result" `Quick
      (should_typecheck
        "tool query: String -{Read}-> {rows: Int};\n\
         match exec tool query \"SELECT 1\" { Ok(r) => r.rows, Err(e) => 0 }");
  ]

(* Traverse - effectful iteration *)
let test_traverse =
  let open Alcotest in
  [
    test_case "traverse success" `Quick
      (should_typecheck
        "tool fetch: String -{Network}-> String;\n\
         match traverse (tool fetch) [\"a\", \"b\"] { Ok(xs) => xs, Err(e) => []: String }");
    test_case "unhandled traverse rejected" `Quick
      (should_fail_with is_unhandled_result "UnhandledResult"
        "tool fetch: String -{Network}-> String;\n\
         traverse (tool fetch) [\"a\", \"b\"]");
  ]

(* Binary operations *)
let test_binop =
  let open Alcotest in
  [
    test_case "int addition" `Quick
      (should_typecheck "1 + 2");
    test_case "int multiplication" `Quick
      (should_typecheck "3 * 4");
    test_case "int division" `Quick
      (should_typecheck "10 / 2");
    test_case "int comparison lt" `Quick
      (should_typecheck "1 < 2");
    test_case "int comparison ge" `Quick
      (should_typecheck "5 >= 3");
    test_case "equality" `Quick
      (should_typecheck "1 == 2");
    test_case "inequality" `Quick
      (should_typecheck "\"a\" != \"b\"");
    test_case "logical and" `Quick
      (should_typecheck "true && false");
    test_case "logical or" `Quick
      (should_typecheck "true || false");
    test_case "add non-int fails" `Quick
      (should_fail_with is_type_mismatch "TypeMismatch" "\"a\" + \"b\"");
    test_case "lt non-int fails" `Quick
      (should_fail_with is_type_mismatch "TypeMismatch" "\"a\" < \"b\"");
    test_case "and non-bool fails" `Quick
      (should_fail_with is_type_mismatch "TypeMismatch" "1 && 2");
    test_case "nested arithmetic" `Quick
      (should_typecheck "(1 + 2) * 3");
    test_case "comparison in let" `Quick
      (should_typecheck "let x = 5 in x > 3");
  ]

(* Conditionals *)
let test_if =
  let open Alcotest in
  [
    test_case "simple if" `Quick
      (should_typecheck "if true then 1 else 2");
    test_case "if with comparison" `Quick
      (should_typecheck "let x = 5 in if x > 3 then \"big\" else \"small\"");
    test_case "if with record projection" `Quick
      (should_typecheck
        "let r = {score = 10, active = true} in \
         if r.active then r.score else 0");
    test_case "if non-bool condition fails" `Quick
      (should_fail_with is_type_mismatch "TypeMismatch" "if 1 then 2 else 3");
    test_case "if branch type mismatch fails" `Quick
      (should_fail_with is_type_mismatch "TypeMismatch" "if true then 1 else \"no\"");
    test_case "if in fold" `Quick
      (should_typecheck
        "fold (fn acc: Int => fn x: Int => if x > acc then x else acc) 0 [1, 5, 3]");
  ]

(* Effects *)
let test_effects =
  let open Alcotest in
  [
    test_case "effectful fold function rejected" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool fetch: Int -{Network}-> Int;\n\
         fold (fn acc: Int => fn x: Int => \
           match exec tool fetch x { Ok(v) => acc, Err(e) => acc }) 0 [1, 2]");
    test_case "pure fold function accepted" `Quick
      (should_typecheck
        "fold (fn acc: Int => fn x: Int => acc) 0 [1, 2]");

    (* Read effect enforcement: fold requires pure callbacks *)
    test_case "Read tool in fold callback rejected" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool query: String -{Read}-> Int;\n\
         fold (fn acc: Int => fn x: String => \
           match exec tool query x { Ok(v) => acc, Err(e) => acc }) 0 [\"a\"]");

    (* Write effect enforcement *)
    test_case "Write tool in Read-only arrow rejected" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool save: Int -{Write}-> Int;\n\
         (fn f: Int -{Read}-> Int => 0) (fn x: Int => match exec tool save x \
           { Ok(v) => v, Err(e) => 0 })");

    (* Network effect enforcement *)
    test_case "Network tool requires Network effect" `Quick
      (should_typecheck
        "tool fetch: String -{Network}-> String;\n\
         match exec tool fetch \"url\" { Ok(s) => s, Err(e) => \"\" }");

    (* Pure arrow syntax *)
    test_case "Pure arrow is empty effect set" `Quick
      (should_typecheck
        "(fn f: Int -{Pure}-> Int => f 1) (fn x: Int => x)");

    (* Empty effect set arrow *)
    test_case "Empty effect set arrow" `Quick
      (should_typecheck
        "(fn f: Int -{}-> Int => f 1) (fn x: Int => x)");

    (* Effect propagation through exec *)
    test_case "exec propagates tool effects" `Quick
      (should_typecheck
        "tool query: String -{Read}-> Int;\n\
         match exec tool query \"x\" { Ok(v) => v, Err(e) => 0 }");

    (* Multiple effects *)
    test_case "tool with multiple effects accepted" `Quick
      (should_typecheck
        "tool rpc: String -{Read, Network}-> String;\n\
         match exec tool rpc \"call\" { Ok(s) => s, Err(e) => \"\" }");

    (* Effect bypass via pre-bound variable; critical soundness test *)
    test_case "effectful pre-bound fold callback rejected" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool query: String -{Read}-> Int;\n\
         let f = fn acc: Int => fn x: Int => \
           match exec tool query \"x\" { Ok(v) => acc + v, Err(e) => acc } in \
         fold f 0 [1, 2]");

    test_case "effectful var passed as pure arrow rejected" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool query: String -{Read}-> Int;\n\
         let g = fn x: Int => match exec tool query \"x\" { Ok(v) => v, Err(e) => 0 } in \
         (fn f: Int -{Pure}-> Int => f 1) g");

    test_case "pure pre-bound fold callback accepted" `Quick
      (should_typecheck
        "let f = fn acc: Int => fn x: Int => acc + x in \
         fold f 0 [1, 2, 3]");

    (* Regression: join_types must union arrow effects across [if]/[match]
       arms. Before the fix, [if c then pure_fn else read_fn] had type
       [Int -> Int] (pure), discarding the else-arm's Read effect, which
       lets the joined arrow flow into a pure-arrow consumer slot. *)
    test_case "if-join of pure/effectful arrows preserves both effects" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool query: String -{Read}-> Int;\n\
         let pure_fn = fn x: Int => x in \
         let eff_fn = fn x: Int => match exec tool query \"u\" \
           { Ok(v) => v, Err(e) => x } in \
         (fn f: Int -{Pure}-> Int => f 1) \
           (if true then pure_fn else eff_fn)");

    (* Regression: meet_types over TArrow must INTERSECT effects (not union).
       This is the contravariant dual of the if-join test above. When two
       higher-order arrows are joined, the joined parameter type is itself
       a meet of inner arrows. The meet must promise the *fewest* effects:
       anything else accepts argument-arrows that exceed what the chosen
       branch can handle, breaking effect-soundness.

       Concretely: if [chosen = if c then h1 else h2] where
         h1 : (Int -{Pure}-> Int) -{Pure}-> Int
         h2 : (Int -{Read}-> Int) -{Pure}-> Int
       then the joined param is meet of inner arrows = Int -{Pure∩Read}->
       Int = Int -{}->Int. Passing a Read-effectful callback must be
       rejected. With the buggy union, the joined param had effect Read,
       and a Read callback was accepted, yet at runtime if h1 fires it
       calls the callback, executing Read under a statically-Pure outer. *)
    test_case "meet of pure/effectful arrows in contravariant position" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool query: String -{Read}-> Int;\n\
         let h1 = fn k: Int -{Pure}-> Int => k 5 in \
         let h2 = fn k: Int -{Read}-> Int => 42 in \
         let read_fn = fn x: Int => match exec tool query \"u\" \
           { Ok(v) => v, Err(e) => x } in \
         let chosen = if true then h1 else h2 in \
         chosen read_fn");

    (* Regression: [check_arrow_effects] must walk into contravariant param
       positions. Previously it recursed into [_ret] only, meaning an
       arrow-typed argument's inner-arrow effect mismatch (param-of-param)
       slipped past, since [unify] explicitly skips effects.

       Repro:
         invoke_pure : (Int -{Pure}-> Int) -{Pure}-> Int
       used where
         (Int -{Read}-> Int) -{Pure}-> Int
       is expected. Contravariantly, the expected param-arrow has effect
       Read; the inferred has Pure. The substitutability rule is
       Read ⊆ Pure; false. Without the param walk, this was accepted, and
       a Read callback could be smuggled into a Pure-promising body. *)
    test_case "check fallback walks param contravariance" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool fetch: Int -{Read}-> Int;\n\
         let read_fn = fn x: Int => match exec tool fetch x \
           { Ok(v) => v, Err(e) => 0 } in \
         let invoke_pure = fn p: Int -{Pure}-> Int => p 0 in \
         let hof = fn k: (Int -{Read}-> Int) -{Pure}-> Int => k read_fn in \
         hof invoke_pure");

    (* Regression: containers carrying arrows. Without TList traversal in
       [check_arrow_effects], an effectful arrow inside a list could be
       checked against a Pure-arrow expected element type and silently
       accepted. A [map] over such a list would then call an effectful
       callback under a Pure-typed traversal. *)
    test_case "check fallback walks into list element arrows" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool fetch: Int -{Read}-> Int;\n\
         let read_fn = fn x: Int => match exec tool fetch x \
           { Ok(v) => v, Err(e) => 0 } in \
         let take_pure_list = fn fs: List (Int -{Pure}-> Int) => 0 in \
         let xs = [read_fn] in \
         take_pure_list xs");

    (* map/filter purity enforcement *)
    test_case "effectful map callback rejected (inline)" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool fetch: Int -{Read}-> Int;\n\
         map (fn x: Int => match exec tool fetch x { Ok(v) => v, Err(e) => 0 }) [1, 2]");

    test_case "effectful map callback rejected (pre-bound)" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool fetch: Int -{Read}-> Int;\n\
         let f = fn x: Int => match exec tool fetch x { Ok(v) => v, Err(e) => 0 } in \
         map f [1, 2]");

    test_case "effectful filter predicate rejected (inline)" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool check: Int -{Read}-> Bool;\n\
         filter (fn x: Int => match exec tool check x { Ok(v) => v, Err(e) => false }) [1, 2]");

    test_case "effectful filter predicate rejected (pre-bound)" `Quick
      (should_fail_with is_effect_violation "EffectViolation"
        "tool check: Int -{Read}-> Bool;\n\
         let p = fn x: Int => match exec tool check x { Ok(v) => v, Err(e) => false } in \
         filter p [1, 2]");

    test_case "pure map callback accepted" `Quick
      (should_typecheck "map (fn x: Int => x + 1) [1, 2, 3]");

    test_case "pure filter predicate accepted" `Quick
      (should_typecheck "filter (fn x: Int => x > 2) [1, 2, 3]");
  ]

(* Error variants: ensure every type_error variant is triggered *)
let test_error_variants =
  let open Alcotest in
  [
    test_case "UnboundVariable" `Quick
      (should_fail_with is_unbound_variable "UnboundVariable" "x");

    test_case "UnboundTool" `Quick
      (should_fail_with is_unbound_tool "UnboundTool"
        "exec tool nonexistent 42");

    test_case "DuplicateField in record" `Quick
      (should_fail_with is_duplicate_field "DuplicateField"
        "{name = 1, name = 2}");

    test_case "DuplicateTool in tool names" `Quick
      (should_fail_with is_duplicate_tool "DuplicateTool"
        "tool f: Int -{Read}-> Int;\n\
         tool f: Int -{Write}-> Int;\n\
         42");

    test_case "NotARecord: proj from int" `Quick
      (should_fail_with is_not_a_record "NotARecord" "42.name");

    test_case "NotARecord: proj from string" `Quick
      (should_fail_with is_not_a_record "NotARecord" "\"hello\".size");

    test_case "NotAFunction: apply int" `Quick
      (should_fail_with is_not_a_function "NotAFunction" "42 1");

    test_case "NotAFunction: exec non-function" `Quick
      (should_fail_with is_not_a_function "NotAFunction" "exec 42 1");

    test_case "NotAList: fold on int" `Quick
      (should_fail_with is_not_a_list "NotAList"
        "fold (fn acc: Int => fn x: Int => acc) 0 42");

    test_case "NotAResult: match on int" `Quick
      (should_fail_with is_not_a_result "NotAResult"
        "match 42 { Ok(x) => x, Err(e) => 0 }");

    test_case "NotAResult: traverse non-Result function" `Quick
      (should_fail_with is_not_a_result "NotAResult"
        "traverse (fn x: Int => x) [1, 2]");

    test_case "LinearityViolation: double use" `Quick
      (should_fail_with is_linearity_violation "LinearityViolation"
        "fn token: !Int => let x = token in let y = token in x");

    test_case "UnusedLinear: unused param" `Quick
      (should_fail_with is_unused_linear "UnusedLinear"
        "fn token: !Int => 42");

    test_case "filter predicate non-Bool rejected" `Quick
      (should_fail_with is_type_mismatch "TypeMismatch"
        "filter (fn x: Int => 42) [1, 2, 3]");

    test_case "RowUnificationFailed: incompatible records" `Quick
      (should_fail_with is_row_unification_failed "RowUnificationFailed"
        "(fn f: {a: Int} -> Int => f {b = 1}) (fn r: {a: Int} => r.a)");

    test_case "OccursCheck: infinite type" `Quick
      (fun () ->
        (* Construct directly: fn x: a -> a => x applied to itself
           The App rule infers x: a -> a, then applies x to x,
           which unifies (a -> a) with a, triggering occurs check *)
        let loc = Syntax.dummy_loc in
        let ty_a = Syntax.TVar "a" in
        let arrow_a = Syntax.TArrow (ty_a, Effects.empty, ty_a) in
        let body = Syntax.App (loc,
          Syntax.Var (loc, "x"), Syntax.Var (loc, "x")) in
        let lam = Syntax.Lam (loc, "x", arrow_a, body) in
        let prog = { Syntax.tools = []; brands = []; coercions = []; sanitizers = []; trusted_sources = []; body = lam } in
        match Typing.check_program prog with
        | Error errs ->
          if List.exists (function Typing.OccursCheck _ -> true | _ -> false) errs then ()
          else
            let msg = String.concat "\n" (List.map Typing.format_error errs) in
            Alcotest.fail ("Expected OccursCheck but got:\n" ^ msg)
        | Ok (ty, _) ->
          Alcotest.fail ("Expected OccursCheck but got: " ^ Syntax.show_ty ty));
  ]

(* Parser disambiguation pins (see the grammar comments in parser.mly).
   These lock in the deliberate resolutions of the grammar's inherent
   ambiguities; if one of these fails after touching parser.mly, the
   production order / %prec anchors changed parse semantics. *)
let parse_term s =
  match Lambda_rtool.parse_string s with
  | Ok prog -> prog.Syntax.body
  | Error e -> Alcotest.fail ("Parse error: " ^ e)

let test_parser_disambiguation = [
  (* `a - 1` is subtraction, never application to a negative literal:
     reduce/reduce resolved by production order (bare INT first). *)
  Alcotest.test_case "a - 1 is subtraction" `Quick (fun () ->
    match parse_term "let a = 3 in a - 1" with
    | Syntax.Let (_, _, _, Syntax.BinOp (_, _, Syntax.Sub, _)) -> ()
    | t -> Alcotest.fail ("expected Sub, got: " ^ Syntax.show_term t));
  Alcotest.test_case "let x = -1 is a negative literal" `Quick (fun () ->
    match parse_term "let x = -1 in x" with
    | Syntax.Let (_, _, Syntax.Int (_, -1), _) -> ()
    | t -> Alcotest.fail ("expected Int -1, got: " ^ Syntax.show_term t));
  Alcotest.test_case "f (-1) applies a negative literal" `Quick (fun () ->
    match parse_term "fn x : Int => x (-1)" with
    | Syntax.Lam (_, _, _, Syntax.App (_, _, Syntax.Int (_, -1))) -> ()
    | t -> Alcotest.fail ("expected App to Int -1, got: "
                          ^ Syntax.show_term t));
  (* `Int<` in an annotation opens a refinement (BELOW_LANGLE %prec):
     the annotated comparison needs parens. *)
  Alcotest.test_case "Int< opens a refinement, not a comparison" `Quick
    (fun () ->
      match parse_term "(trusted \"3\" : Int<0..9>)" with
      | Syntax.Trusted (_, _, Syntax.TRefined (Syntax.TInt, _)) -> ()
      | t -> Alcotest.fail ("expected refined Trusted, got: "
                            ^ Syntax.show_term t));
  (* TOOL at the top of a program starts a declaration (BELOW_TOOL
     %prec); a bare tool-reference body needs parens. *)
  Alcotest.test_case "tool at top level is a declaration" `Quick (fun () ->
    match Lambda_rtool.parse_string
            "tool f : Int -{Pure}-> Int; (tool f) 3" with
    | Ok { Syntax.tools = [_]; body = Syntax.App (_, _, _); _ } -> ()
    | Ok _ -> Alcotest.fail "expected one tool decl + App body"
    | Error e -> Alcotest.fail ("Parse error: " ^ e));
]

(* Run all tests *)
let () =
  let open Alcotest in
  run "λ-Tool Type Checker" [
    ("parser disambiguation", test_parser_disambiguation);
    ("literals", test_literals);
    ("functions", test_functions);
    ("let", test_let);
    ("records", test_records);
    ("results", test_results);
    ("lists", test_lists);
    ("tools", test_tools);
    ("traverse", test_traverse);
    ("binop", test_binop);
    ("if", test_if);
    ("effects", test_effects);
    ("error variants", test_error_variants);
  ]
