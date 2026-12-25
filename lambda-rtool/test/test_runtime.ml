(** Runtime tests for top-level declarations: coercions, sanitizers, and
    trusted_source bindings. The previous test suite only verified that
    these declarations type-check, not that the runtime actually installs
    them and that values flow correctly through the program env.

    Without these tests, the regression where the CLI bypassed
    [Eval.build_program_env] (and any program using these decls crashed
    at runtime with [UnboundVar]) was undetectable from the test suite. *)

open Lambda_rtool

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

let expect_runtime_error pred desc s () =
  match run_string s with
  | Error (`Runtime e) ->
    if pred e then ()
    else Alcotest.fail
      ("Expected " ^ desc ^ ", got: " ^ Eval.pretty_runtime_error e)
  | Ok v -> Alcotest.fail
    ("Expected runtime error " ^ desc ^ ", got value: " ^ Eval.string_of_value v)
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Type: " ^ msg)

let is_string s = function Eval.VString s' -> s = s' | _ -> false
let is_int n = function Eval.VInt n' -> n = n' | _ -> false

(* Substring match on the StartupError message. Tightens "any startup error"
   tests that would otherwise pass even if a refactor swaps file-handling
   for env-handling (or vice versa). *)
let contains_substr ~needle s =
  let nl = String.length needle and sl = String.length s in
  let rec scan i =
    if i + nl > sl then false
    else if String.sub s i nl = needle then true
    else scan (i + 1)
  in
  scan 0

let is_startup_error_with ~needle = function
  | Eval.StartupError msg -> contains_substr ~needle msg
  | _ -> false

(* === Coercion runtime: the value must flow through the closure === *)

let test_coercion_runtime_pass_through () =
  expect_value (is_int 42) "VInt 42"
    {|
      brand UserId : Int;
      coercion as_user : Int<1..1000> -{Pure}-> Int<:UserId>;
      as_user 42
    |} ()

(* === Sanitizer runtime: pass-through closure returns Ok(value) === *)

let test_sanitizer_runtime_returns_ok () =
  (* The sanitizer in the reference impl is a pass-through that wraps
     the input in Ok. We feed it a raw value from a tool output (string
     literals don't carry the <raw> tag, so we need a tool here). The
     default tool executor returns a placeholder record, but we don't
     consume it; we just route control through the Ok arm. *)
  expect_value
    (function Eval.VString s -> s = "ok-path" | _ -> false)
    "VString \"ok-path\" (Ok arm taken)"
    {|
      sanitizer escape_lit : String<raw> -{Pure}->
                             Result<String<sink=SQL[Fragment(Literal)]>,
                                     String<{"InvalidInput"}>>;
      tool fetch: Unit -{Read}-> String<raw>;
      match exec tool fetch () {
        Ok(untrusted) =>
          match (escape_lit untrusted) {
            Ok(_) => "ok-path",
            Err(_) => "rejected"
          },
        Err(_) => "fetch-failed"
      }
    |} ()

(* === trusted_source: env var set === *)

let test_trusted_source_env_var_set () =
  Unix.putenv "LT_RUNTIME_TEST_OK" "production";
  expect_value (is_string "production") "VString \"production\""
    {|
      trusted_source env_value : String<sink=SQL[Fragment(Literal)]>
                                  from env "LT_RUNTIME_TEST_OK";
      env_value
    |} ()

let test_trusted_source_env_var_missing () =
  (* The env var is intentionally not set by this test. Per SPEC §6.5,
     this should panic at startup: surfaced here as StartupError, not
     deferred to a confusing UnboundVar at first use. We probe rather
     than unset (Unix.unsetenv is not in the OCaml stdlib portably).

     Tighten with substring match so a refactor that accidentally swaps
     file-handling for env-handling still surfaces here. *)
  expect_runtime_error
    (is_startup_error_with ~needle:"env var")
    "StartupError mentioning env var"
    {|
      trusted_source no_such : String<sink=SQL[Fragment(Literal)]>
                                from env "LT_RUNTIME_TEST_MISSING";
      no_such
    |} ()

let test_trusted_source_via_sanitizer_runtime () =
  (* The via-sanitizer is invoked at startup; the resulting value (Ok in
     the pass-through reference impl) is bound under the trusted_source
     name. This test verifies the binding exists at runtime; when the
     CLI bypassed build_program_env, this would have been UnboundVar. *)
  Unix.putenv "LT_RUNTIME_TEST_VIA" "users";
  expect_value (is_string "users") "VString \"users\""
    {|
      sanitizer escape_id : String<raw> -{Pure}->
                            Result<String<sink=SQL[Fragment(Identifier)]>,
                                    String<{"InvalidInput"}>>;
      trusted_source table : String<sink=SQL[Fragment(Identifier)]>
                              from env "LT_RUNTIME_TEST_VIA"
                              via escape_id;
      table
    |} ()

(* === trusted_source: file origin === *)

let with_temp_file ~contents ~suffix f =
  (* [Filename.temp_file] creates the file before we enter [Fun.protect],
     so we must register cleanup BEFORE attempting to write; otherwise
     a failure in [output_string] / [close_out] leaks the temp file. *)
  let path = Filename.temp_file "lt_runtime_" suffix in
  Fun.protect ~finally:(fun () -> try Sys.remove path with Sys_error _ -> ())
    (fun () ->
       let oc = open_out path in
       Fun.protect ~finally:(fun () -> close_out_noerr oc)
         (fun () -> output_string oc contents);
       f path)

let test_trusted_source_file_runtime () =
  with_temp_file ~contents:"file-contents" ~suffix:".txt" (fun path ->
    expect_value (is_string "file-contents") "VString \"file-contents\""
      (Printf.sprintf
         "trusted_source manifest : \
            String<sink=SQL[Fragment(Literal)]> from file %S; manifest"
         path)
      ())

let test_trusted_source_file_missing_runtime () =
  (* A non-existent file path must surface as StartupError at program env
     construction time, not deferred to a confusing UnboundVar. The
     substring match keeps file-vs-env handling distinguishable in tests. *)
  expect_runtime_error
    (is_startup_error_with ~needle:"file")
    "StartupError mentioning file"
    {|
      trusted_source manifest : String<sink=SQL[Fragment(Literal)]>
                                from file "/nonexistent/lt_runtime_test_path";
      manifest
    |} ()

(* === Trusted literal ===
   Note: [trusted "..."] is reduced inline in [eval_term] (it does not
   flow through [build_program_env]). This test covers the inline path. *)

let test_trusted_literal_runtime () =
  expect_value (is_string "literal-value") "VString \"literal-value\""
    {|
      let v = trusted "literal-value" : String<sink=SQL[Fragment(Literal)]> in
      v
    |} ()

(* === Test suite === *)

let () =
  Alcotest.run "runtime" [
    "coercion", [
      "pass-through", `Quick, test_coercion_runtime_pass_through;
    ];
    "sanitizer", [
      "returns-ok", `Quick, test_sanitizer_runtime_returns_ok;
    ];
    "trusted_source", [
      "env-var-set", `Quick, test_trusted_source_env_var_set;
      "env-var-missing", `Quick, test_trusted_source_env_var_missing;
      "via-sanitizer", `Quick, test_trusted_source_via_sanitizer_runtime;
      "file-read", `Quick, test_trusted_source_file_runtime;
      "file-missing", `Quick, test_trusted_source_file_missing_runtime;
    ];
    "trusted", [
      "literal", `Quick, test_trusted_literal_runtime;
    ];
  ]
