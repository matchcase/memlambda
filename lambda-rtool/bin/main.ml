(** CLI for λ-RTool *)

open Lambda_rtool

let usage = "Usage: lambda_rtool [options] [file.ltool]"

let typecheck_only = ref false
let eval_fuel = ref 0
let mocks_file = ref ""
let json_output = ref false
let interactive = ref false
let serve_tools = ref false
let audit_mode = ref "permissive"
(* Sentinel: [-1] means the flag was not given on the command line,
   so the [Typing.default_strict_thresholds] fields apply. We can't
   use [0] as the sentinel because [0] is itself a valid (and
   meaningful: "forbid all asserts") strict-mode threshold. *)
let strict_max_asserts = ref (-1)
let strict_max_asserts_per_position = ref (-1)

let spec = [
  ("--typecheck", Arg.Set typecheck_only, "Only type check, don't evaluate");
  ("--fuel", Arg.Set_int eval_fuel, "Set evaluation fuel (0 = unlimited)");
  ("--mocks", Arg.Set_string mocks_file, "Execute with mock tools from JSON file");
  ("--json", Arg.Set json_output, "Output results as JSON");
  ("--interactive", Arg.Set interactive, "Interactive tool callback mode (JSON over stdin/stdout)");
  ("--serve-tools", Arg.Set serve_tools,
   "Bridge tool execution to the host process: emit one JSON request line per \
    tool call ({\"type\":\"tool_call\",\"id\":N,\"tool\":...,\"args\":[...]}) on \
    stdout and block reading one reply line ({\"id\":N,\"ok\":...} or \
    {\"id\":N,\"error\":...}) from stdin");
  ("--audit-mode", Arg.Set_string audit_mode,
   "permissive|strict: strict enforces SPEC §4.2.6 \
    dangerously_assert_sink discipline (default: permissive)");
  ("--strict-max-asserts", Arg.Set_int strict_max_asserts,
   "N: override K_total under --audit-mode strict (default 5; \
    SPEC hard cap 20)");
  ("--strict-max-asserts-per-position",
   Arg.Set_int strict_max_asserts_per_position,
   "M: override K_per_position under --audit-mode strict \
    (default 2; SPEC hard cap 5)");
]

(* Build the [Typing.strict_thresholds] from the [--strict-max-asserts*]
   flags. A flag value of 0 (the unset sentinel) keeps the SPEC default;
   negatives or values above the hard cap exit non-zero. *)
let resolve_thresholds () =
  let open Typing in
  let total = if !strict_max_asserts < 0
              then default_strict_thresholds.k_total
              else !strict_max_asserts in
  let per = if !strict_max_asserts_per_position < 0
            then default_strict_thresholds.k_per_position
            else !strict_max_asserts_per_position in
  if total > strict_max_k_total then begin
    prerr_endline (Printf.sprintf
      "Error: --strict-max-asserts %d exceeds SPEC hard cap %d"
      total strict_max_k_total);
    exit 2
  end;
  if per > strict_max_k_per_position then begin
    prerr_endline (Printf.sprintf
      "Error: --strict-max-asserts-per-position %d exceeds SPEC hard cap %d"
      per strict_max_k_per_position);
    exit 2
  end;
  { k_total = total; k_per_position = per }

(* Resolve the [--audit-mode] flag to the typing audit_mode. Unknown
   strings are rejected at startup with a clear message. *)
let resolve_audit_mode () =
  match String.lowercase_ascii !audit_mode with
  | "permissive" -> Typing.Permissive
  | "strict" -> Typing.Strict
  | other ->
    prerr_endline (Printf.sprintf
      "Error: --audit-mode must be 'permissive' or 'strict' (got %S)"
      other);
    exit 2

(* JSON helpers *)

let rec value_to_json (v : Eval.value) : Yojson.Basic.t =
  match v with
  | VUnit -> `Null
  | VBool b -> `Bool b
  | VInt n -> `Int n
  | VString s -> `String s
  | VRecord fields ->
    `Assoc (List.map (fun (name, v) -> (name, value_to_json v)) fields)
  | VList vs -> `List (List.map value_to_json vs)
  | VOk v -> `Assoc [("Ok", value_to_json v)]
  | VErr v -> `Assoc [("Err", value_to_json v)]
  | VClosure _ -> `String "<closure>"
  | VTool name -> `String ("<tool:" ^ name ^ ">")
  | VLinear (v, _) -> value_to_json v
  | VFragment (pos, s) ->
    `Assoc [("sql_fragment",
             `Assoc [("position", `String (Refine.pretty_sink_position pos));
                     ("value", `String s)])]

let json_to_value = Mock_tools.json_to_value

let ty_to_string = Syntax.pretty_ty

let output_json json =
  print_endline (Yojson.Basic.to_string json)

let output_json_error errors =
  output_json (`Assoc [
    ("ok", `Bool false);
    ("errors", `List (List.map (fun e -> `String e) errors));
  ])

let output_json_success ?value ty eff =
  let fields = [
    ("ok", `Bool true);
    ("type", `String (ty_to_string ty));
    ("effects", `List (List.map (fun e -> `String (Syntax.pretty_eff e))
      (Effects.to_list eff)));
  ] in
  let fields = match value with
    | Some v -> fields @ [("value", value_to_json v)]
    | None -> fields
  in
  output_json (`Assoc fields)

(* Interactive tool callback mode *)

let interactive_executor tool_name arg =
  (* Write tool call request to stdout *)
  let arg_json = value_to_json arg in
  let request = `Assoc [
    ("tool_call", `Assoc [
      ("tool", `String tool_name);
      ("argument", arg_json);
    ]);
  ] in
  output_json request;
  flush stdout;
  (* Read tool result from stdin *)
  try
    let line = input_line stdin in
    let json = Yojson.Basic.from_string line in
    match json with
    | `Assoc fields ->
      (match List.assoc_opt "tool_result" fields with
       | Some (`Assoc result_fields) ->
         (match List.assoc_opt "ok" result_fields with
          | Some v -> Result.Ok (json_to_value v)
          | None ->
            match List.assoc_opt "error" result_fields with
            | Some (`String msg) -> Result.Error msg
            | Some v -> Result.Error (Yojson.Basic.to_string v)
            | None -> Result.Error "tool_result must have 'ok' or 'error' key")
       | _ -> Result.Error "response must contain 'tool_result' object")
    | _ -> Result.Error "response must be a JSON object"
  with
  | End_of_file -> Result.Error "stdin closed (no tool result received)"
  | Yojson.Json_error msg -> Result.Error ("JSON parse error: " ^ msg)

(* === [--serve-tools] bridge mode ===
   Each tool invocation is forwarded to the host process as one JSON line on
   stdout:
     {"type":"tool_call","id":N,"tool":"<name>","args":[<arg>]}
   where [<arg>] is the single λ-RTool argument value serialized with the
   same [value_to_json] the JSON output already uses (wrapped in a one-element
   array to honour the [args:[...]] shape). [main.exe] then flushes stdout and
   blocks reading ONE JSON line from stdin:
     {"id":N,"ok":<value>}    -> the tool succeeded, returning <value>
     {"id":N,"error":"msg"}   -> the tool signalled an error

   This executor is plugged into the very same [Eval.eval_with_tools] path the
   mock and interactive executors use, so all runtime refinement enforcement at
   tool boundaries (Pattern validation, taint/linearity discipline, fuel
   accounting) applies to bridge-returned values identically; there is no
   forked evaluation path. The monotonically increasing request id lets the
   host correlate replies and reject a stale/mismatched [id]. *)
let serve_tools_next_id = ref 0

let serve_tools_executor tool_name arg =
  let id = !serve_tools_next_id in
  incr serve_tools_next_id;
  let request =
    Bridge.encode_request ~id ~tool:tool_name ~arg_json:(value_to_json arg) in
  output_json request;
  flush stdout;
  (* Read exactly one reply line for this request and decode it with the
     shared [Bridge] codec (also exercised by the OCaml unit tests). *)
  try
    let line = input_line stdin in
    (match Bridge.decode_reply ~expected_id:id (Yojson.Basic.from_string line) with
     | Bridge.Reply_ok v -> Result.Ok (json_to_value v)
     | Bridge.Reply_error msg -> Result.Error msg
     | Bridge.Reply_protocol msg -> Result.Error msg)
  with
  | End_of_file -> Result.Error "stdin closed (no tool reply received)"
  | Yojson.Json_error msg -> Result.Error ("JSON parse error in bridge reply: " ^ msg)

let read_stdin () =
  let buf = Buffer.create 4096 in
  (try
    while true do
      let line = input_line stdin in
      Buffer.add_string buf line;
      Buffer.add_char buf '\n'
    done
  with End_of_file -> ());
  Buffer.contents buf

(* === [import-openapi] subcommand (SPEC §7.2) ===
   [lambda_rtool import-openapi spec.json] mechanically translates a
   JSON-form OpenAPI document into λ-RTool tool declarations. Emits
   warnings and sink stubs to stderr so they don't pollute the output
   stream when the deployer pipes the source into a file. *)

let import_openapi_main args =
  match args with
  | [] ->
    prerr_endline "Usage: lambda_rtool import-openapi <spec.json>";
    exit 2
  | filename :: _ ->
    let json =
      try Yojson.Basic.from_file filename with
      | Yojson.Json_error msg ->
        prerr_endline (Printf.sprintf "JSON parse error in %s: %s" filename msg);
        exit 1
      | Sys_error msg ->
        prerr_endline (Printf.sprintf "Cannot read %s: %s" filename msg);
        exit 1
    in
    match Openapi.translate json with
    | Error msg ->
      prerr_endline (Printf.sprintf "Translation failed: %s" msg);
      exit 1
    | Ok t ->
      print_string t.source;
      List.iter (fun (w : Openapi.warning) ->
        Printf.eprintf "warning: %s: %s\n" w.path w.message)
        t.warnings;
      List.iter (fun (s : Openapi.sink_stub) ->
        Printf.eprintf "sink-stub: tool=%s param=%s: %s\n"
          s.tool_name s.parameter_path s.reason)
        t.sink_stubs;
      let nw = List.length t.warnings and ns = List.length t.sink_stubs in
      if nw > 0 || ns > 0 then
        Printf.eprintf "Translation produced %d warning(s) and %d sink stub(s); \
                        review before deployment.\n" nw ns

(* === [audit] / [audit-coercions] subcommands (SPEC §5.4 condition 6) ===
   [lambda_rtool audit FILE] enumerates the trust-boundary frontier:
   sanitizer/coercion/trusted_source declarations, [trusted "..."]
   literals, SQL fragment intro forms, [template_sql] combinators,
   [dangerously_assert_sink] sites, and user [let]/[fn] binders whose
   parameter type carries [<sink=S[P]>]. [audit-coercions] is the
   coercion-only restriction (SPEC §4.2.5); Brand->Brand re-labelings
   are flagged.

   Flags:
     --json                    structured output
     --require-attestation     fail if a non-closed-form site lacks an
                               [// audited: <reviewer>, <date>, <ticket-id>]
                               comment within the line above. *)

let read_file_to_string filename =
  let ic = open_in filename in
  Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
    really_input_string ic (in_channel_length ic))

(* Parse a thin flag set without [Arg.parse] (we are inside a subcommand,
   not driving the global [spec]). Returns ([flags], positional-arg). *)
type audit_flags = {
  json : bool;
  require_attestation : bool;
  diff_ref : string option;
}

(* Hand-rolled flag parser. We accept [--diff <ref>] as either a
   space-separated pair or a single [--diff=<ref>] form. *)
let parse_audit_flags rest =
  let json = ref false in
  let req = ref false in
  let diff_ref = ref None in
  let positional = ref [] in
  let rec go = function
    | [] -> ()
    | "--json" :: tl -> json := true; go tl
    | "--require-attestation" :: tl -> req := true; go tl
    | "--diff" :: r :: tl -> diff_ref := Some r; go tl
    | "--diff" :: [] ->
      prerr_endline "audit: --diff requires a git ref argument";
      exit 2
    | flag :: tl when String.length flag > 7
                     && String.sub flag 0 7 = "--diff=" ->
      diff_ref := Some (String.sub flag 7 (String.length flag - 7));
      go tl
    | s :: _ when String.length s > 0 && s.[0] = '-' ->
      prerr_endline (Printf.sprintf "Unknown flag for audit subcommand: %s" s);
      exit 2
    | s :: tl -> positional := s :: !positional; go tl
  in
  go rest;
  ({ json = !json; require_attestation = !req; diff_ref = !diff_ref },
   List.rev !positional)

(* Run [git diff --unified=0 <ref> -- <file>] and return its stdout, or
   exit non-zero with a clear message if git is unavailable / the ref
   doesn't resolve / the file isn't tracked. *)
let git_diff_changed_lines ~git_ref ~filename =
  let cmd = Printf.sprintf
    "git diff --unified=0 --no-color %s -- %s 2>&1"
    (Filename.quote git_ref) (Filename.quote filename) in
  let ic = Unix.open_process_in cmd in
  let buf = Buffer.create 4096 in
  (try while true do Buffer.add_channel buf ic 4096 done
   with End_of_file -> ());
  let status = Unix.close_process_in ic in
  let out = Buffer.contents buf in
  match status with
  | Unix.WEXITED 0 -> Audit.parse_unified_diff out
  | Unix.WEXITED n ->
    prerr_endline (Printf.sprintf
      "git diff exited with code %d:\n%s" n out);
    exit 1
  | _ ->
    prerr_endline "git diff failed";
    exit 1

let audit_load_program filename =
  let source =
    try read_file_to_string filename with
    | Sys_error msg ->
      prerr_endline (Printf.sprintf "Cannot read %s: %s" filename msg);
      exit 1
  in
  match parse_string source with
  | Error msg ->
    prerr_endline msg;
    exit 1
  | Ok prog -> (source, prog)

let audit_main ~coercions_only args =
  let flags, positional = parse_audit_flags args in
  match positional with
  | [] ->
    prerr_endline (if coercions_only
                   then "Usage: lambda_rtool audit-coercions [--json] <file.ltool>"
                   else "Usage: lambda_rtool audit [--json] [--require-attestation] <file.ltool>");
    exit 2
  | filename :: _ ->
    let source, prog = audit_load_program filename in
    let all_sites = if coercions_only
                    then Audit.collect_coercions prog
                    else Audit.collect prog in
    let sites = match flags.diff_ref with
      | None -> all_sites
      | Some r ->
        let lines = git_diff_changed_lines ~git_ref:r ~filename in
        Audit.filter_changed_lines lines all_sites
    in
    let missing =
      if flags.require_attestation
      then Audit.missing_attestation ~source sites
      else []
    in
    if flags.json then begin
      let payload =
        if flags.require_attestation then
          `Assoc [
            ("sites", Audit.to_json sites);
            ("missing_attestation", Audit.to_json missing);
          ]
        else
          `Assoc [("sites", Audit.to_json sites)]
      in
      print_endline (Yojson.Basic.to_string payload)
    end else begin
      print_string (Audit.pretty sites);
      if flags.require_attestation && missing <> [] then begin
        Printf.eprintf
          "\nAttestation missing for %d site(s) (require [// audited: \
           <reviewer>, <date>, <ticket-id>] on/above each binder line):\n"
          (List.length missing);
        List.iter (fun (s : Audit.site) ->
          Printf.eprintf "  %s at %d:%d  %s\n"
            (Audit.kind_label s.kind)
            s.loc.start_line s.loc.start_col s.name)
          missing
      end
    end;
    if flags.require_attestation && missing <> [] then exit 1

let main () =
  (* Subcommand dispatch: divert [import-openapi]/[audit]/[audit-coercions]
     to their handlers; otherwise behave as the existing typecheck/run CLI. *)
  let argv = Array.to_list Sys.argv in
  (match argv with
   | _ :: "import-openapi" :: rest ->
     import_openapi_main rest;
     exit 0
   | _ :: "audit" :: rest ->
     audit_main ~coercions_only:false rest;
     exit 0
   | _ :: "audit-coercions" :: rest ->
     audit_main ~coercions_only:true rest;
     exit 0
   | _ -> ());
  let files = ref [] in
  Arg.parse spec (fun f -> files := f :: !files) usage;

  (* Read source: from file or stdin *)
  let source = match !files with
    | [] ->
      if Unix.isatty Unix.stdin && not !interactive then begin
        prerr_endline "Error: No input file specified (or pipe source via stdin)";
        prerr_endline usage;
        exit 1
      end;
      read_stdin ()
    | [filename] ->
      let ic = open_in filename in
      Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
        really_input_string ic (in_channel_length ic))
    | _ ->
      prerr_endline "Error: Only one input file supported";
      exit 1
  in

  (* Parse *)
  match parse_string source with
  | Error msg ->
    if !json_output then
      output_json_error [msg]
    else begin
      prerr_endline msg;
      exit 1
    end
  | Ok prog ->
    (* Type check *)
    let audit_mode = resolve_audit_mode () in
    let thresholds = resolve_thresholds () in
    match typecheck ~audit_mode ~thresholds prog with
    | Error errs ->
      if !json_output then
        output_json_error (List.map Typing.format_error errs)
      else begin
        prerr_endline "Type errors:";
        List.iter (fun e ->
          prerr_endline ("  " ^ Typing.format_error e)
        ) errs;
        exit 1
      end
    | Ok (ty, eff) ->
      if !typecheck_only then begin
        if !json_output then
          output_json_success ty eff
        else begin
          Printf.printf "Type: %s\n" (ty_to_string ty);
          Printf.printf "Effects: %s\n" (Syntax.pretty_effs eff)
        end
      end else begin
        if !eval_fuel > 0 && (!interactive || !mocks_file <> "") then
          prerr_endline "Warning: --fuel is ignored with --interactive/--mocks";
        let get_tool =
          if !interactive then
            interactive_executor
          else if !serve_tools then
            serve_tools_executor
          else if !mocks_file <> "" then
            match Mock_tools.load_mock_executor !mocks_file with
            | Error msg ->
              if !json_output then begin
                output_json_error ["Mock error: " ^ msg];
                exit 1
              end else begin
                prerr_endline ("Mock error: " ^ msg);
                exit 1
              end
            | Ok get_tool -> get_tool
          else
            Eval.default_executor
        in
        let result =
          (* Build the program env (coercions, sanitizers, trusted_sources)
             before evaluating. Bypassing this (as the previous CLI did
             with [[]]) makes any program using these declarations crash
             at runtime with [UnboundVar]. *)
          match Eval.build_program_env prog with
          | Result.Error e -> Result.Error e
          | Result.Ok env ->
            (* [--serve-tools] honours [--fuel] (when > 0) over the bridge by
               threading the host-backed [get_tool] through the same fueled
               evaluator the unmocked path uses; refinement enforcement and
               fuel accounting share one code path. *)
            if !eval_fuel > 0 && not !interactive && !mocks_file = "" then
              Eval.eval_with_tools_fuel !eval_fuel get_tool env
                prog.Syntax.tools prog.Syntax.body
            else
              Eval.eval_with_tools get_tool env prog.Syntax.tools prog.Syntax.body
        in
        match result with
        | Error e ->
          if !json_output then
            output_json_error [Eval.pretty_runtime_error e]
          else begin
            prerr_endline ("Runtime error: " ^ Eval.pretty_runtime_error e);
            exit 1
          end
        | Ok v ->
          if !json_output then
            output_json_success ~value:v ty eff
          else begin
            Printf.printf "Type: %s\n" (ty_to_string ty);
            Printf.printf "Effects: %s\n" (Syntax.pretty_effs eff);
            Printf.printf "Result: %s\n" (Eval.string_of_value v)
          end
      end

let () = main ()
