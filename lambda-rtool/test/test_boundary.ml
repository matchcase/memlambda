(** Runtime boundary enforcement for the non-Pattern VALUE kinds
    (PAPER W-b): Range over Ints, Length over Strings/Lists, Enum
    membership. The paper's C1 claim is about VALUE-LYING TOOLS (a tool
    declared [Int<1..100>] that returns 200), so these tests drive the
    OUTPUT direction with lying executors: the violation must surface as
    a catchable [BoundaryViolation] BEFORE the program observes the
    value. (Input-direction literals are largely caught statically by
    refinement subtyping, unlike Pattern, which is why the Pattern tests
    in test_pattern.ml can use literals and these cannot.)

    Provenance kinds (Taint/Brand/Sink) are deliberately absent: no
    runtime can inspect a value and decide where it came from; they are
    the audited trust base (PAPER §2), not a boundary check. *)

open Lambda_rtool

let parse_and_check s =
  match Lambda_rtool.parse_string s with
  | Error e -> Alcotest.failf "parse error: %s" e
  | Ok prog ->
    (match Typing.check_program prog with
     | Error errs ->
       Alcotest.failf "type error: %s"
         (String.concat "; " (List.map Typing.format_error errs))
     | Ok _ -> prog)

(* Run [prog_src] with every tool answering [payload] (the Ok arm's
   value, before VOk wrapping; exactly what a lying tool hands the
   boundary). *)
let run_lying prog_src payload =
  let prog = parse_and_check prog_src in
  match Eval.build_program_env prog with
  | Error e -> Alcotest.failf "startup: %s" (Eval.pretty_runtime_error e)
  | Ok env ->
    Eval.eval_with_tools (fun _name _arg -> Result.Ok payload)
      env prog.Syntax.tools prog.Syntax.body

let expect_violation name got ~refinement ~path =
  match got with
  | Error (Eval.BoundaryViolation v) ->
    Alcotest.(check string) (name ^ ": refinement") refinement v.refinement;
    Alcotest.(check string) (name ^ ": path") path v.path;
    Alcotest.(check string) (name ^ ": direction") "output" v.direction
  | Error e ->
    Alcotest.failf "%s: expected BoundaryViolation, got: %s"
      name (Eval.pretty_runtime_error e)
  | Ok _ ->
    Alcotest.failf "%s: expected BoundaryViolation, but evaluation succeeded"
      name

let score_prog = {|
  tool get_score: {id: String} -{Read}-> {score: Int<1..100>};
  match exec tool get_score {id = "x"} {
    Ok(r) => r.score,
    Err(_) => 0
  }
|}

(* Declared Int<1..100>, returns 200: the canonical value-lying tool. *)
let test_range_lie_rejected () =
  expect_violation "range"
    (run_lying score_prog (Eval.VRecord [("score", Eval.VInt 200)]))
    ~refinement:"Range<1..100>" ~path:"score"

(* An in-range value passes the same boundary. *)
let test_range_truth_passes () =
  match run_lying score_prog (Eval.VRecord [("score", Eval.VInt 42)]) with
  | Ok (Eval.VInt 42) -> ()
  | Ok v -> Alcotest.failf "unexpected value: %s" (Eval.string_of_value v)
  | Error e -> Alcotest.failf "unexpected error: %s" (Eval.pretty_runtime_error e)

let tag_prog = {|
  tool get_tag: {id: String} -{Read}-> {tag: String<len 1..8>};
  match exec tool get_tag {id = "x"} {
    Ok(r) => r.tag,
    Err(_) => "?"
  }
|}

let test_length_lie_rejected () =
  expect_violation "length"
    (run_lying tag_prog
       (Eval.VRecord [("tag", Eval.VString "way-too-long-tag")]))
    ~refinement:"Length<1..8>" ~path:"tag"

let test_length_truth_passes () =
  match run_lying tag_prog (Eval.VRecord [("tag", Eval.VString "ok")]) with
  | Ok (Eval.VString "ok") -> ()
  | Ok v -> Alcotest.failf "unexpected value: %s" (Eval.string_of_value v)
  | Error e -> Alcotest.failf "unexpected error: %s" (Eval.pretty_runtime_error e)

let status_prog = {|
  tool get_status: {id: String} -{Read}-> {status: String<{"OPEN","CLOSED"}>};
  match exec tool get_status {id = "x"} {
    Ok(r) => r.status,
    Err(_) => "?"
  }
|}

let test_enum_lie_rejected () =
  expect_violation "enum"
    (run_lying status_prog
       (Eval.VRecord [("status", Eval.VString "GARBAGE")]))
    ~refinement:"Enum{\"CLOSED\", \"OPEN\"}" ~path:"status"

let test_enum_truth_passes () =
  match run_lying status_prog
          (Eval.VRecord [("status", Eval.VString "OPEN")]) with
  | Ok (Eval.VString "OPEN") -> ()
  | Ok v -> Alcotest.failf "unexpected value: %s" (Eval.string_of_value v)
  | Error e -> Alcotest.failf "unexpected error: %s" (Eval.pretty_runtime_error e)

(* A lie nested in a list element: the path threads the [] marker. *)
let rows_prog = {|
  tool get_rows: {q: String} -{Read}-> {rows: List {n: Int<0..10>}};
  match exec tool get_rows {q = "x"} {
    Ok(r) => "ok",
    Err(_) => "err"
  }
|}

let test_nested_range_lie_rejected () =
  expect_violation "nested range"
    (run_lying rows_prog
       (Eval.VRecord
          [("rows", Eval.VList [Eval.VRecord [("n", Eval.VInt 3)];
                                Eval.VRecord [("n", Eval.VInt 99)]])]))
    ~refinement:"Range<0..10>" ~path:"rows[].n"

let () =
  Alcotest.run "boundary" [
    "value-lying tools (output boundary)", [
      "range lie rejected", `Quick, test_range_lie_rejected;
      "range truth passes", `Quick, test_range_truth_passes;
      "length lie rejected", `Quick, test_length_lie_rejected;
      "length truth passes", `Quick, test_length_truth_passes;
      "enum lie rejected", `Quick, test_enum_lie_rejected;
      "enum truth passes", `Quick, test_enum_truth_passes;
      "nested list range lie rejected", `Quick, test_nested_range_lie_rejected;
    ];
  ]
