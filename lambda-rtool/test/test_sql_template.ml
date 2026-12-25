(** Tests for the shared SQL template scanner (SPEC §4.2.7).

    [Sql_template] is the single implementation consumed by both
    [Typing] (compile-time slot extraction / static sharpening) and
    [Eval] (dynamic slot check + fragment substitution). These tests
    exercise the scanner directly AND both consumers end-to-end, for
    every slot kind the template grammar supports:
    Literal, Identifier, Keyword, NumericLiteral, LikePattern. *)

open Lambda_rtool

(* === The five slot kinds and their intro forms === *)

(* (slot name, sink position, fragment intro form, sample fragment text) *)
let slot_kinds = [
  "Literal", Refine.SqlFragmentLiteral, "sql_lit_frag", "alice";
  "Identifier", Refine.SqlFragmentIdentifier, "sql_ident_frag", "users";
  "Keyword", Refine.SqlFragmentKeyword, "sql_keyword_frag", "ASC";
  "NumericLiteral", Refine.SqlFragmentNumericLiteral, "sql_numlit_frag", "42";
  "LikePattern", Refine.SqlFragmentLikePattern, "sql_like_frag", "%foo%";
]

let position = Alcotest.testable Refine.pp_sink_position
    Refine.equal_sink_position

(* substring containment, stdlib-only *)
let contains haystack needle =
  let hl = String.length haystack and nl = String.length needle in
  let rec go i = i + nl <= hl && (String.sub haystack i nl = needle || go (i + 1)) in
  go 0

(* === Scanner: Sql_template.parse / slots / substitute === *)

let test_parse_no_slots () =
  match Sql_template.parse "SELECT 1" with
  | Ok [Sql_template.Text "SELECT 1"] -> ()
  | Ok _ -> Alcotest.fail "expected a single Text piece"
  | Error e -> Alcotest.fail ("parse error: " ^ e)

let test_parse_empty () =
  match Sql_template.parse "" with
  | Ok [] -> ()
  | Ok _ -> Alcotest.fail "expected no pieces"
  | Error e -> Alcotest.fail ("parse error: " ^ e)

(* Each slot kind parses to its sink position, alone in a template. *)
let test_parse_each_kind () =
  List.iter (fun (name, pos, _, _) ->
    let body = Printf.sprintf "WHERE x = ?:%s" name in
    match Sql_template.parse body with
    | Ok pieces ->
      Alcotest.(check (list position)) ("slots of ?:" ^ name)
        [pos] (Sql_template.slots pieces)
    | Error e -> Alcotest.fail (Printf.sprintf "?:%s: %s" name e))
    slot_kinds

(* All five kinds in one template, in order. *)
let all_kinds_body =
  "?:Keyword col FROM ?:Identifier WHERE a = ?:Literal AND \
   b < ?:NumericLiteral AND c LIKE ?:LikePattern"

let test_parse_all_kinds_in_order () =
  match Sql_template.parse all_kinds_body with
  | Ok pieces ->
    Alcotest.(check (list position)) "slot vector"
      [Refine.SqlFragmentKeyword; Refine.SqlFragmentIdentifier;
       Refine.SqlFragmentLiteral; Refine.SqlFragmentNumericLiteral;
       Refine.SqlFragmentLikePattern]
      (Sql_template.slots pieces)
  | Error e -> Alcotest.fail ("parse error: " ^ e)

let test_parse_unknown_slot_rejected () =
  match Sql_template.parse "WHERE x = ?:NotARealPosition" with
  | Error msg ->
    if not (String.length msg > 0
            && contains msg "NotARealPosition")
    then Alcotest.fail ("error should name the bad slot: " ^ msg)
  | Ok _ -> Alcotest.fail "unknown slot should be rejected"

(* Boundary check: `?:LiteralX` must NOT parse as `?:Literal` + "X". *)
let test_parse_slot_name_boundary () =
  match Sql_template.parse "?:LiteralX" with
  | Error _ -> ()
  | Ok pieces ->
    Alcotest.fail
      (Printf.sprintf "?:LiteralX parsed as %d slot(s); expected an error"
         (List.length (Sql_template.slots pieces)))

(* Longest match: `?:NumericLiteral` is one NumericLiteral slot, not a
   parse of some shorter name plus trailing text. *)
let test_parse_longest_match () =
  match Sql_template.parse "?:NumericLiteral" with
  | Ok pieces ->
    Alcotest.(check (list position)) "longest name wins"
      [Refine.SqlFragmentNumericLiteral] (Sql_template.slots pieces)
  | Error e -> Alcotest.fail ("parse error: " ^ e)

(* A lone `?` (not followed by `:`) is literal text; the classic
   prepared-statement placeholder stays inert. *)
let test_parse_bare_question_mark_is_text () =
  match Sql_template.parse "a ? b" with
  | Ok pieces ->
    Alcotest.(check (list position)) "no slots" []
      (Sql_template.slots pieces);
    Alcotest.(check string) "text preserved" "a ? b"
      (Sql_template.substitute pieces [])
  | Error e -> Alcotest.fail ("parse error: " ^ e)

(* `?:` with no (or an unknown) slot name is an error, matching the
   historical typing.ml/eval.ml scanners: a template author who wrote
   `?:` almost certainly meant a slot, so silence would hide a typo. *)
let test_parse_bare_slot_marker_rejected () =
  match Sql_template.parse "a ?: b" with
  | Error _ -> ()
  | Ok _ -> Alcotest.fail "bare '?:' should be rejected"

let test_substitute_all_kinds () =
  match Sql_template.parse all_kinds_body with
  | Error e -> Alcotest.fail ("parse error: " ^ e)
  | Ok pieces ->
    let frags = List.map (fun (_, pos, _, text) -> (pos, text))
        [List.nth slot_kinds 2;  (* Keyword *)
         List.nth slot_kinds 1;  (* Identifier *)
         List.nth slot_kinds 0;  (* Literal *)
         List.nth slot_kinds 3;  (* NumericLiteral *)
         List.nth slot_kinds 4]  (* LikePattern *)
    in
    Alcotest.(check string) "substituted"
      "ASC col FROM users WHERE a = alice AND b < 42 AND c LIKE %foo%"
      (Sql_template.substitute pieces frags)

(* Defensive path: fewer fragments than slots emits the remaining slots
   back as their canonical text (callers check arity beforehand). *)
let test_substitute_fragment_exhaustion () =
  match Sql_template.parse "?:Identifier = ?:Literal" with
  | Error e -> Alcotest.fail ("parse error: " ^ e)
  | Ok pieces ->
    Alcotest.(check string) "exhausted frags emit slot text"
      "users = ?:Literal"
      (Sql_template.substitute pieces
         [(Refine.SqlFragmentIdentifier, "users")])

(* QCheck property: a body with no '?' has no slots and substitutes to
   itself. *)
let prop_no_question_mark_roundtrip =
  QCheck.Test.make ~count:200
    ~name:"parse/substitute round-trips '?'-free text"
    QCheck.(string_of (Gen.char_range 'a' 'z'))
    (fun s ->
       match Sql_template.parse s with
       | Ok pieces ->
         Sql_template.slots pieces = []
         && Sql_template.substitute pieces [] = s
       | Error _ -> false)

(* === Typing path (compile-time slot extraction, per slot kind) === *)

(* A statically-sharpened template_sql over a single ?:<Kind> slot: the
   typer must parse the slot, match it against the literal fragment
   vector, and sharpen the result to String<sink=SQL[Final]>. *)
let program_for (name, _pos, intro, text) = Printf.sprintf {|
    template_sql
      (trusted "SELECT * FROM t WHERE x = ?:%s"
        : String<sink=SQL[Template]>)
      [%s (trusted "%s" : String<sink=SQL[Fragment(%s)]>)]
  |} name intro text name

let is_sql_final = function
  | Syntax.TRefined (Syntax.TString, r) ->
    (match r.Refine.taint with
     | Some (Refine.Sink ("SQL", Refine.SqlFinal)) -> true
     | _ -> false)
  | _ -> false

let typecheck s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    (match Typing.check_program prog with
     | Error errs -> Error (`Type errs)
     | Ok (ty, eff) -> Ok (ty, eff))

let test_typing_each_kind () =
  List.iter (fun kind ->
    let (name, _, _, _) = kind in
    match typecheck (program_for kind) with
    | Ok (ty, _) ->
      if not (is_sql_final ty) then
        Alcotest.fail (Printf.sprintf
          "?:%s: expected sharpened String<sink=SQL[Final]>, got %s"
          name (Syntax.show_ty ty))
    | Error (`Parse e) ->
      Alcotest.fail (Printf.sprintf "?:%s: parse error: %s" name e)
    | Error (`Type errs) ->
      Alcotest.fail (Printf.sprintf "?:%s: type error: %s" name
        (String.concat "\n" (List.map Typing.format_error errs))))
    slot_kinds

(* The typer rejects an unknown slot in a Template-typed literal. *)
let test_typing_unknown_slot_rejected () =
  match typecheck {|
      let t = trusted "?:Bogus" : String<sink=SQL[Template]> in "ok"
    |} with
  | Error (`Type errs)
    when List.exists
        (function Typing.TemplateParseError _ -> true | _ -> false) errs
    -> ()
  | Error (`Type errs) ->
    Alcotest.fail ("expected TemplateParseError, got: " ^
      String.concat "\n" (List.map Typing.format_error errs))
  | Error (`Parse e) -> Alcotest.fail ("parse error: " ^ e)
  | Ok _ -> Alcotest.fail "unknown slot should be a type error"

(* === Eval path (dynamic slot check + substitution, per slot kind) === *)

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

let expect_vstring expected s () =
  match run_string s with
  | Ok (Eval.VString got) -> Alcotest.(check string) "result" expected got
  | Ok v ->
    Alcotest.fail ("expected VString, got: " ^ Eval.string_of_value v)
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type errs) ->
    Alcotest.fail ("Type: " ^
      String.concat "\n" (List.map Typing.format_error errs))
  | Error (`Runtime e) ->
    Alcotest.fail ("Runtime: " ^ Eval.pretty_runtime_error e)

(* Sharpened path: the runtime substitutes each kind's fragment. *)
let test_eval_each_kind_sharpened () =
  List.iter (fun kind ->
    let (_, _, _, text) = kind in
    expect_vstring
      (Printf.sprintf "SELECT * FROM t WHERE x = %s" text)
      (program_for kind) ())
    slot_kinds

(* Dynamic (let-bound) path: the template flows through a let binding, so
   the runtime re-parses the body via Sql_template and substitutes. One
   program covering all five kinds at once. *)
let test_eval_all_kinds_let_bound () =
  expect_vstring
    "SELECT ASC col FROM users WHERE a = alice AND b < 42 \
     AND c LIKE %foo%"
    {|
      let tmpl = trusted "SELECT ?:Keyword col FROM ?:Identifier WHERE a = ?:Literal AND b < ?:NumericLiteral AND c LIKE ?:LikePattern"
                  : String<sink=SQL[Template]> in
      match template_sql tmpl
        [sql_keyword_frag (trusted "ASC" :
                            String<sink=SQL[Fragment(Keyword)]>),
         sql_ident_frag (trusted "users" :
                          String<sink=SQL[Fragment(Identifier)]>),
         sql_lit_frag (trusted "alice" :
                        String<sink=SQL[Fragment(Literal)]>),
         sql_numlit_frag (trusted "42" :
                           String<sink=SQL[Fragment(NumericLiteral)]>),
         sql_like_frag (trusted "%foo%" :
                         String<sink=SQL[Fragment(LikePattern)]>)]
      { Ok(s) => s, Err(e) => e }
    |} ()

(* === Test suite === *)

let () =
  Alcotest.run "sql_template" [
    "scanner", [
      "no-slots", `Quick, test_parse_no_slots;
      "empty", `Quick, test_parse_empty;
      "each-kind", `Quick, test_parse_each_kind;
      "all-kinds-in-order", `Quick, test_parse_all_kinds_in_order;
      "unknown-slot-rejected", `Quick, test_parse_unknown_slot_rejected;
      "slot-name-boundary", `Quick, test_parse_slot_name_boundary;
      "longest-match", `Quick, test_parse_longest_match;
      "bare-question-mark-is-text", `Quick,
        test_parse_bare_question_mark_is_text;
      "bare-slot-marker-rejected", `Quick,
        test_parse_bare_slot_marker_rejected;
      "substitute-all-kinds", `Quick, test_substitute_all_kinds;
      "substitute-exhaustion", `Quick, test_substitute_fragment_exhaustion;
      QCheck_alcotest.to_alcotest prop_no_question_mark_roundtrip;
    ];
    "typing-path", [
      "each-kind-sharpens", `Quick, test_typing_each_kind;
      "unknown-slot-rejected", `Quick, test_typing_unknown_slot_rejected;
    ];
    "eval-path", [
      "each-kind-sharpened-substitution", `Quick,
        test_eval_each_kind_sharpened;
      "all-kinds-let-bound", `Quick, test_eval_all_kinds_let_bound;
    ];
  ]
