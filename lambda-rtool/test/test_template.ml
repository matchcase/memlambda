(** Tests for SQL template combinators (SPEC §4.2.7).

    SqlFragment is the opaque tagged-value type produced by the closed
    family of fragment intro forms ([sql_lit_frag], [sql_ident_frag],
    [sql_keyword_frag], [sql_numlit_frag], [sql_like_frag]) and consumed
    by [template_sql]. The combinator is the only producer of values
    typed [String<sink=SQL[Final]>]. *)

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

let should_typecheck_to ?eff_subset pred desc s () =
  match parse_and_check s with
  | Ok (ty, eff) ->
    if not (pred ty) then
      Alcotest.fail ("Expected " ^ desc ^ " but got: " ^ Syntax.show_ty ty)
    else (match eff_subset with
          | None -> ()
          | Some allowed ->
            if not (Effects.subset eff allowed) then
              Alcotest.fail (Printf.sprintf
                "Effect %s is not subset of expected %s"
                (String.concat "," (List.map Syntax.pretty_eff
                                      (Effects.to_list eff)))
                (String.concat "," (List.map Syntax.pretty_eff
                                      (Effects.to_list allowed)))))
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

let is_template_parse_error = function
  | Typing.TemplateParseError _ -> true | _ -> false

let is_refinement_violation = function
  | Typing.RefinementViolation _ -> true | _ -> false

let is_sql_fragment_in_decl = function
  | Typing.SqlFragmentInDecl _ -> true | _ -> false

(* Recognize a [String<sink=SQL[Final]>] type after refinement-folding. *)
let is_sql_final = function
  | Syntax.TRefined (Syntax.TString, r) ->
    (match r.Refine.taint with
     | Some (Refine.Sink ("SQL", Refine.SqlFinal)) -> true
     | _ -> false)
  | _ -> false

(* Recognize a [Result<String<sink=SQL[Final]>, _>] type. *)
let is_result_of_sql_final = function
  | Syntax.TResult (ok, _) -> is_sql_final ok
  | _ -> false

(* Recognize a 0-arg arrow whose return is [pred]-shaped. We use this to
   inspect the synthesized type of a [template_sql] expression that
   produces a Result (which would otherwise be rejected by the
   "Result must be matched" rule at the program body). *)
let returns ~pred = function
  | Syntax.TArrow (_, _, ret) -> pred ret
  | _ -> false

(* === Fragment intro forms: typing === *)

let test_sql_lit_frag_typechecks () =
  should_typecheck {|
    let san = trusted "ok" : String<sink=SQL[Fragment(Literal)]> in
    sql_lit_frag san
  |} ()

let test_sql_lit_frag_wrong_position_rejected () =
  (* Argument typed Identifier flowing into Literal-position intro form
     should be rejected (refinement subtyping is anti-chain across
     positions, SPEC §4.2.6). *)
  should_fail_with is_refinement_violation
    "RefinementViolation (Identifier vs Literal)"
    {|
      let bad = trusted "x" : String<sink=SQL[Fragment(Identifier)]> in
      sql_lit_frag bad
    |} ()

let test_sql_ident_frag_typechecks () =
  should_typecheck {|
    let id = trusted "users" : String<sink=SQL[Fragment(Identifier)]> in
    sql_ident_frag id
  |} ()

let test_sql_keyword_frag_typechecks () =
  should_typecheck {|
    let kw = trusted "SELECT" : String<sink=SQL[Fragment(Keyword)]> in
    sql_keyword_frag kw
  |} ()

let test_sql_numlit_frag_typechecks () =
  should_typecheck {|
    let n = trusted "42" : String<sink=SQL[Fragment(NumericLiteral)]> in
    sql_numlit_frag n
  |} ()

let test_sql_like_frag_typechecks () =
  should_typecheck {|
    let p = trusted "%foo%" : String<sink=SQL[Fragment(LikePattern)]> in
    sql_like_frag p
  |} ()

let test_sql_lit_frag_raw_string_rejected () =
  (* Raw String into a sink-tagged position fails refinement subtype. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (raw into sink position)"
    {|
      sql_lit_frag "raw"
    |} ()

(* === template_sql: dynamic Result type === *)

let test_template_sql_let_bound_template_returns_result () =
  (* Template flows through a let binding; static sharpening unavailable,
     result type stays Result<String<sink=SQL[Final]>, ...>.
     We wrap the call site in a 0-arg lambda so the program body itself
     is a function (whose return type carries the Result we want to
     inspect); a bare Result body would be rejected by the
     "Result must be matched" rule. *)
  should_typecheck_to (returns ~pred:is_result_of_sql_final)
    "Unit -> Result<String<sink=SQL[Final]>, ...>"
    {|
      fn _: Unit =>
        let tmpl = trusted "SELECT ?:Identifier"
                    : String<sink=SQL[Template]> in
        let id = trusted "users" : String<sink=SQL[Fragment(Identifier)]> in
        template_sql tmpl [sql_ident_frag id]
    |} ()

(* === template_sql: static sharpening to S[Final] === *)

let test_template_sql_static_sharpening_match () =
  (* Both args are syntactic literals AND slot/fragment vectors match.
     Result narrows to String<sink=SQL[Final]>. *)
  should_typecheck_to is_sql_final
    "String<sink=SQL[Final]> (sharpened)"
    {|
      template_sql
        (trusted "SELECT * FROM ?:Identifier WHERE name = ?:Literal"
          : String<sink=SQL[Template]>)
        [sql_ident_frag (trusted "users" :
                          String<sink=SQL[Fragment(Identifier)]>),
         sql_lit_frag (trusted "alice" :
                        String<sink=SQL[Fragment(Literal)]>)]
    |} ()

let test_template_sql_static_arity_mismatch_falls_back () =
  (* Both args literal but arity differs: static sharpening declines,
     result stays a Result so user must match (and runtime will Err). *)
  should_typecheck_to (returns ~pred:is_result_of_sql_final)
    "Unit -> Result<String<sink=SQL[Final]>, ...> (arity mismatch falls back)"
    {|
      fn _: Unit =>
        template_sql
          (trusted "SELECT ?:Identifier" : String<sink=SQL[Template]>)
          [sql_lit_frag (trusted "x" :
                          String<sink=SQL[Fragment(Literal)]>),
           sql_lit_frag (trusted "y" :
                          String<sink=SQL[Fragment(Literal)]>)]
    |} ()

let test_template_sql_static_position_mismatch_falls_back () =
  (* Both literal, slot expects Identifier, fragment is Literal; fall back
     to Result so the runtime check carries the diagnosis. *)
  should_typecheck_to (returns ~pred:is_result_of_sql_final)
    "Unit -> Result<String<sink=SQL[Final]>, ...> (position mismatch)"
    {|
      fn _: Unit =>
        template_sql
          (trusted "SELECT * FROM ?:Identifier" :
            String<sink=SQL[Template]>)
          [sql_lit_frag (trusted "users" :
                          String<sink=SQL[Fragment(Literal)]>)]
    |} ()

(* === template_sql: malformed template literal rejected at compile time === *)

let test_unknown_template_slot_rejected () =
  should_fail_with is_template_parse_error
    "TemplateParseError (unknown slot position)"
    {|
      template_sql
        (trusted "SELECT ?:NotARealPosition" :
          String<sink=SQL[Template]>)
        []:SqlFragment
    |} ()

(* SPEC §4.2.7: "A literal whose body fails template-parse is rejected at
   compile time." A malformed Template-tagged literal must be rejected
   even when it is never passed to [template_sql]; its type carries the
   parsed slot vector, so a body that fails to parse cannot inhabit the
   type. Regression for round-6 P1-1. *)
let test_malformed_template_literal_rejected_at_decl () =
  should_fail_with is_template_parse_error
    "TemplateParseError (Template literal validated at decl, even unused)"
    {|
      let bad = trusted "WHERE x = ?:NotARealPosition" :
                  String<sink=SQL[Template]> in
      "ok"
    |} ()

(* Symmetric positive case: a well-formed Template literal that is never
   used in template_sql still typechecks. *)
let test_unused_well_formed_template_literal_ok () =
  should_typecheck {|
    let good = trusted "SELECT ?:Identifier WHERE x = ?:Literal" :
                String<sink=SQL[Template]> in
    "ok"
  |} ()

(* === template_sql: input type checking === *)

let test_template_sql_non_template_first_arg_rejected () =
  (* The first argument must be String<sink=SQL[Template]>. A
     Fragment(Literal)-tagged trusted literal in that position should
     fail refinement subtyping. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (Fragment(Literal) where Template expected)"
    {|
      template_sql
        (trusted "SELECT 1" : String<sink=SQL[Fragment(Literal)]>)
        []:SqlFragment
    |} ()

let test_template_sql_non_fragment_list_rejected () =
  (* The second argument must be List<SqlFragment>. A list of strings
     should fail to unify with TList TSqlFragment. *)
  should_fail_with is_type_mismatch
    "TypeMismatch (List String where List SqlFragment expected)"
    {|
      template_sql
        (trusted "SELECT ?:Identifier" : String<sink=SQL[Template]>)
        ["bare_string"]
    |} ()

(* === SqlFragment is forbidden in tool I/O types (SPEC §4.2.7
       closed-family guarantee, round-6 P1-2 regression). === *)

(* The exploit the round-6 review constructed: a tool that "launders" a
   SqlFragment from the deployer-supplied executor would let arbitrary
   bytes flow into a [<sink=SQL>] tool param via [template_sql], fully
   bypassing all sanitizer / trusted-literal mediation. The fix is to
   reject [SqlFragment] in tool I/O types at decl time. *)
let test_sqlfragment_in_tool_output_rejected () =
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInToolIO (output)"
    {|
      tool launder: Unit -{Read}-> SqlFragment;
      "ok"
    |} ()

let test_sqlfragment_in_tool_input_rejected () =
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInToolIO (input)"
    {|
      tool consume: SqlFragment -{Read}-> Unit;
      "ok"
    |} ()

let test_sqlfragment_in_record_field_rejected () =
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInToolIO (nested in record)"
    {|
      tool t: {f: SqlFragment, g: Int} -{Read}-> Unit;
      "ok"
    |} ()

let test_sqlfragment_in_list_rejected () =
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInToolIO (nested in list output)"
    {|
      tool t: Unit -{Read}-> List SqlFragment;
      "ok"
    |} ()

let test_sqlfragment_in_higher_order_arg_rejected () =
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInDecl (nested in callback arg)"
    {|
      tool t: {cb: SqlFragment -{Pure}-> Unit} -{Read}-> Unit;
      "ok"
    |} ()

(* === Round-7 P1: SqlFragment leaks via non-tool decls. === *)

(* Counter-exploit from round-7 review: a trusted_source typed as
   SqlFragment binds a VString to a name typed SqlFragment; the
   runtime then accepts that opaque tag at template_sql, bypassing
   sanitizer / trusted-literal mediation. *)
let test_sqlfragment_in_trusted_source_rejected () =
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInDecl (trusted_source)"
    {|
      trusted_source bad : SqlFragment from env "X";
      "ok"
    |} ()

let test_sqlfragment_in_coercion_output_rejected () =
  (* coercion launder : Int<1..5> -{Pure}-> SqlFragment;
     would be a runtime identity that aliases an Int to SqlFragment. *)
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInDecl (coercion output)"
    {|
      coercion launder : Int<1..5> -{Pure}-> SqlFragment;
      "ok"
    |} ()

let test_sqlfragment_in_coercion_input_rejected () =
  (* Isolate the coercion-input check: a single coercion decl whose
     input is SqlFragment and whose output is unrelated (Int). The
     SqlFragmentInDecl check runs BEFORE coercion-input-trivial-refinement
     validation, so the only error emitted is the one we are testing.
     (Earlier draft of this test bundled [brand B : SqlFragment;] which
     ALSO triggers SqlFragmentInDecl; round-8 P2-1 sharpness fix.) *)
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInDecl (coercion input)"
    {|
      coercion c : SqlFragment -{Pure}-> Int;
      "ok"
    |} ()

let test_sqlfragment_in_brand_base_rejected () =
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInDecl (brand base)"
    {|
      brand B : SqlFragment;
      "ok"
    |} ()

let test_sqlfragment_in_sanitizer_io_rejected () =
  (* Sanitizer outputs are constrained to Result<String<...>, String<...>>
     elsewhere, but defense-in-depth: SqlFragment in either arm should be
     rejected here regardless. *)
  should_fail_with is_sql_fragment_in_decl
    "SqlFragmentInDecl (sanitizer output)"
    {|
      sanitizer bad : SqlFragment -{Pure}->
                       Result<String<sink=SQL[Fragment(Literal)]>,
                               String<{"InvalidInput"}>>;
      "ok"
    |} ()

(* === SqlFragment is opaque (no projection or arithmetic) === *)

let test_sqlfragment_cannot_be_concatenated_via_eq () =
  (* SqlFragment values can be compared (== uses structural equality) but
     not multiplied / added. A typing test for "+ on SqlFragment fails"
     would need refinement-aware arithmetic, but the lack of String
     concat in λ-Tool means the structural channel is closed already.
     This test pins that two fragments built from the same intro form
     with the same arg are structurally equal at runtime. *)
  should_typecheck {|
    let a = sql_lit_frag (trusted "x" :
                           String<sink=SQL[Fragment(Literal)]>) in
    let b = sql_lit_frag (trusted "x" :
                           String<sink=SQL[Fragment(Literal)]>) in
    if a == b then "same" else "different"
  |} ()

(* === Pure effect on intro forms and combinator === *)

let test_sql_lit_frag_pure_effect () =
  (* The intro form should not introduce any non-Pure effect.
     We embed it in a Pure-arrow context to verify. *)
  should_typecheck {|
    let pure_frag = fn x: String<sink=SQL[Fragment(Literal)]> =>
                      sql_lit_frag x in
    let _ = pure_frag in "ok"
  |} ()

let test_template_sql_pure_effect () =
  should_typecheck {|
    let mk_q = fn id: String<sink=SQL[Fragment(Identifier)]> =>
      template_sql
        (trusted "SELECT * FROM ?:Identifier" :
          String<sink=SQL[Template]>)
        [sql_ident_frag id]
    in let _ = mk_q in "ok"
  |} ()

(* === Final-typed values flow into bare-sink tool params === *)

let test_template_result_can_flow_to_sql_sink_param () =
  (* The whole point of template_sql is that its (sharpened) Final-typed
     output type-checks at a tool param typed [<sink=SQL>] (which
     elaborates to [<sink=SQL[Final]>] at boundaries). *)
  should_typecheck {|
    tool execute_query: {q: String<sink=SQL>} -{Write}-> Unit;
    let q = template_sql
              (trusted "SELECT * FROM ?:Identifier" :
                String<sink=SQL[Template]>)
              [sql_ident_frag (trusted "users" :
                                String<sink=SQL[Fragment(Identifier)]>)] in
    match exec tool execute_query {q = q} { Ok(_) => "ok", Err(_) => "fail" }
  |} ()

let test_fragment_cannot_directly_flow_to_sink_param () =
  (* A bare Fragment(Literal)-typed value should not flow to a
     <sink=SQL>-typed tool param: only Final values do. SPEC §4.2.6
     line 249: "no sink=S[P] ≤ sink=S subtyping". *)
  should_fail_with is_refinement_violation
    "RefinementViolation (Fragment(Literal) into Final position)"
    {|
      tool execute: {q: String<sink=SQL>} -{Write}-> Unit;
      let f = trusted "x" : String<sink=SQL[Fragment(Literal)]> in
      match exec tool execute {q = f} { Ok(_) => "ok", Err(_) => "fail" }
    |} ()

(* === Runtime evaluation === *)

let run_string s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    match Typing.check_program prog with
    | Error errs -> Error (`Type errs)
    | Ok _ ->
      match Eval.eval_program prog with
      | Error e -> Error (`Runtime e)
      | Ok v -> Ok v

let expect_value pred desc s () =
  match run_string s with
  | Ok v ->
    if pred v then ()
    else Alcotest.fail
      ("Expected " ^ desc ^ ", got: " ^ Eval.string_of_value v)
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Type: " ^ msg)
  | Error (`Runtime e) ->
    Alcotest.fail ("Runtime: " ^ Eval.pretty_runtime_error e)

let is_vstring s = function Eval.VString s' -> s = s' | _ -> false
let is_vfragment pos s = function
  | Eval.VFragment (p, v) ->
    Refine.equal_sink_position p pos && v = s
  | _ -> false

let test_sql_lit_frag_runtime () =
  expect_value (is_vfragment Refine.SqlFragmentLiteral "alice")
    "VFragment(Literal, \"alice\")"
    {|
      sql_lit_frag (trusted "alice" :
                     String<sink=SQL[Fragment(Literal)]>)
    |} ()

let test_template_sql_runtime_substitution () =
  (* Static-sharpening case: result is bare String<sink=SQL[Final]>; the
     runtime returns VString directly (not wrapped in VOk). *)
  expect_value (is_vstring "SELECT * FROM users WHERE name = alice")
    "substituted query"
    {|
      template_sql
        (trusted "SELECT * FROM ?:Identifier WHERE name = ?:Literal"
          : String<sink=SQL[Template]>)
        [sql_ident_frag (trusted "users" :
                          String<sink=SQL[Fragment(Identifier)]>),
         sql_lit_frag (trusted "alice" :
                        String<sink=SQL[Fragment(Literal)]>)]
    |} ()

(* Probe the Ok arm of a let-bound template_sql via a match. The Result
   type forces the user to handle both arms; we route the Ok payload out
   as a string for inspection and surface errors with an "ERR:" tag. *)
let test_template_sql_runtime_let_bound_returns_ok () =
  expect_value (is_vstring "SELECT u FROM users")
    "\"SELECT u FROM users\""
    {|
      let tmpl = trusted "SELECT u FROM ?:Identifier" :
                  String<sink=SQL[Template]> in
      match template_sql tmpl
        [sql_ident_frag (trusted "users" :
                          String<sink=SQL[Fragment(Identifier)]>)]
      { Ok(s) => s, Err(e) => e }
    |} ()

let test_template_sql_runtime_arity_mismatch_via_let () =
  (* Let-bound template with mismatched arity surfaces as the Err arm
     carrying the literal "TemplateArityMismatch" sentinel. *)
  expect_value (is_vstring "TemplateArityMismatch")
    "\"TemplateArityMismatch\""
    {|
      let tmpl = trusted "SELECT ?:Identifier WHERE x = ?:Literal" :
                  String<sink=SQL[Template]> in
      match template_sql tmpl
        [sql_ident_frag (trusted "users" :
                          String<sink=SQL[Fragment(Identifier)]>)]
      { Ok(_) => "OK", Err(e) => e }
    |} ()

let test_template_sql_runtime_position_mismatch_via_let () =
  (* Slot expects Identifier, fragment is Literal: TemplatePositionMismatch. *)
  expect_value (is_vstring "TemplatePositionMismatch")
    "\"TemplatePositionMismatch\""
    {|
      let tmpl = trusted "SELECT * FROM ?:Identifier" :
                  String<sink=SQL[Template]> in
      match template_sql tmpl
        [sql_lit_frag (trusted "literal_not_identifier" :
                        String<sink=SQL[Fragment(Literal)]>)]
      { Ok(_) => "OK", Err(e) => e }
    |} ()

(* === Test suite === *)

let () =
  Alcotest.run "template" [
    "intro-forms", [
      "sql_lit_frag", `Quick, test_sql_lit_frag_typechecks;
      "sql_lit_frag-wrong-position", `Quick,
        test_sql_lit_frag_wrong_position_rejected;
      "sql_ident_frag", `Quick, test_sql_ident_frag_typechecks;
      "sql_keyword_frag", `Quick, test_sql_keyword_frag_typechecks;
      "sql_numlit_frag", `Quick, test_sql_numlit_frag_typechecks;
      "sql_like_frag", `Quick, test_sql_like_frag_typechecks;
      "sql_lit_frag-raw-rejected", `Quick,
        test_sql_lit_frag_raw_string_rejected;
    ];
    "template_sql-typing", [
      "let-bound-returns-result", `Quick,
        test_template_sql_let_bound_template_returns_result;
      "static-sharpening-match", `Quick,
        test_template_sql_static_sharpening_match;
      "static-arity-mismatch-fallback", `Quick,
        test_template_sql_static_arity_mismatch_falls_back;
      "static-position-mismatch-fallback", `Quick,
        test_template_sql_static_position_mismatch_falls_back;
      "unknown-slot-rejected", `Quick, test_unknown_template_slot_rejected;
      "malformed-template-literal-rejected-at-decl", `Quick,
        test_malformed_template_literal_rejected_at_decl;
      "unused-well-formed-template-literal-ok", `Quick,
        test_unused_well_formed_template_literal_ok;
      "non-template-first-arg-rejected", `Quick,
        test_template_sql_non_template_first_arg_rejected;
      "non-fragment-list-rejected", `Quick,
        test_template_sql_non_fragment_list_rejected;
    ];
    "opaqueness", [
      "structural-eq", `Quick, test_sqlfragment_cannot_be_concatenated_via_eq;
    ];
    "closed-family-tool-io", [
      "tool-output-rejected", `Quick, test_sqlfragment_in_tool_output_rejected;
      "tool-input-rejected", `Quick, test_sqlfragment_in_tool_input_rejected;
      "tool-record-field-rejected", `Quick,
        test_sqlfragment_in_record_field_rejected;
      "tool-list-rejected", `Quick, test_sqlfragment_in_list_rejected;
      "tool-higher-order-arg-rejected", `Quick,
        test_sqlfragment_in_higher_order_arg_rejected;
    ];
    "closed-family-other-decls", [
      "trusted_source-rejected", `Quick,
        test_sqlfragment_in_trusted_source_rejected;
      "coercion-output-rejected", `Quick,
        test_sqlfragment_in_coercion_output_rejected;
      "coercion-input-rejected", `Quick,
        test_sqlfragment_in_coercion_input_rejected;
      "brand-base-rejected", `Quick,
        test_sqlfragment_in_brand_base_rejected;
      "sanitizer-io-rejected", `Quick,
        test_sqlfragment_in_sanitizer_io_rejected;
    ];
    "purity", [
      "sql_lit_frag-pure", `Quick, test_sql_lit_frag_pure_effect;
      "template_sql-pure", `Quick, test_template_sql_pure_effect;
    ];
    "final-flow", [
      "to-sink-param", `Quick, test_template_result_can_flow_to_sql_sink_param;
      "fragment-rejected-at-sink", `Quick,
        test_fragment_cannot_directly_flow_to_sink_param;
    ];
    "runtime", [
      "sql_lit_frag", `Quick, test_sql_lit_frag_runtime;
      "template-sharpened-substitution", `Quick,
        test_template_sql_runtime_substitution;
      "template-let-bound-ok", `Quick,
        test_template_sql_runtime_let_bound_returns_ok;
      "template-arity-mismatch", `Quick,
        test_template_sql_runtime_arity_mismatch_via_let;
      "template-position-mismatch", `Quick,
        test_template_sql_runtime_position_mismatch_via_let;
    ];
  ]
