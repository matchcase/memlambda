(* §10.2: AMRBART sidecar driver.

   Spawns a Python sidecar process and exchanges JSON requests
   over stdin / stdout, one JSON object per line.  The wire format
   per §10.2:

     client → sidecar:  { "kind": "parse", "text": "...",
                          "hint": ?Concept }
     sidecar → client:  { "amr": <amr_node JSON>,
                          "confidence": 0.0..1.0,
                          "spans": [[lo, hi], ...] }

   The amr_node JSON schema:
     {"variable": "g", "concept": "give-01",
      "args": [
        [":ARG0", {"kind": "node", "value": <amr_node>}],
        [":ARG1", {"kind": "string", "value": "..."}],
        [":ARG2", {"kind": "var_ref", "value": "x1"}],
        [":ARG3", {"kind": "int", "value": 42}]
      ]}

   The driver itself is binary-agnostic; it only cares about the
   wire protocol.  The deployer points it at a Python wrapper around
   AMRBART that converts Penman → this JSON tree.  Tests substitute
   a tiny shell script that echoes a known JSON response.

   M9 follow-on scope:
     - persistent sidecar (one process across many [parse] calls);
     - no concurrency control beyond the natural OCaml runtime
       (one in-flight request at a time per sidecar handle);
     - synchronous, blocking I/O (Lwt-ification deferred to M11
       once the daemon RPC layer wants concurrency).

   Pinned by:
     - I-EXT-1 (deterministic normalization downstream; driver
       only delivers the [amr_node] tree; determinism comes from
       the normalizer);
     - I-EXT-2 (caller is still responsible for the confidence
       floor; the driver returns the parser's reported confidence
       verbatim and lets [Extract.extract] route it). *)

(* {1 Errors and configuration.} *)

type spawn_error =
  | Spawn_failed              of string
  | Sidecar_io_failed         of string
  | Sidecar_response_malformed of string
  | Sidecar_closed_unexpectedly

let spawn_error_to_string = function
  | Spawn_failed s -> Printf.sprintf "Spawn_failed: %s" s
  | Sidecar_io_failed s -> Printf.sprintf "Sidecar_io_failed: %s" s
  | Sidecar_response_malformed s ->
      Printf.sprintf "Sidecar_response_malformed: %s" s
  | Sidecar_closed_unexpectedly -> "Sidecar_closed_unexpectedly"

type config = {
  cmd  : string;        (* path to sidecar binary *)
  args : string array;  (* extra CLI args; argv[0] auto-prepended *)
}

(* {1 Sidecar handle.}  One subprocess + a pair of channels.  Held
   across multiple [parse] calls so AMRBART's Python startup cost
   is amortised. *)

type t = {
  pid       : int;
  to_child  : out_channel;
  from_child: in_channel;
  cmd       : string;          (* held for diagnostics *)
  closed    : bool ref;
}

(* {1 Spawn.}  Uses [Unix.create_process] with explicit pipe pairs
   so we own both directions of stdio without going through the
   [open_process_args] helpers (which sometimes fail on read errors
   in surprising ways).  The child inherits stderr from the parent;
   this is intentional: AMRBART progress / warning logs surface in
   the daemon journal rather than getting swallowed. *)

let start (cfg : config) : (t, spawn_error) result =
  (* Track the four pipe fds in refs so the [with] handler can close
     whatever was opened before the failure.  Each fd is set to [None]
     once ownership transfers (to the child via [create_process], or to
     an OCaml channel via [{out,in}_channel_of_descr]); the cleanup
     loop only closes fds still owned by us at the failure point. *)
  let to_child_read    = ref None in
  let to_child_write   = ref None in
  let from_child_read  = ref None in
  let from_child_write = ref None in
  let close_owned_fds () =
    List.iter (fun r ->
      match !r with
      | Some fd ->
          (try Unix.close fd with _ -> ());
          r := None
      | None -> ()
    ) [to_child_read; to_child_write; from_child_read; from_child_write]
  in
  try
    let r1, w1 = Unix.pipe () in
    to_child_read  := Some r1;
    to_child_write := Some w1;
    let r2, w2 = Unix.pipe () in
    from_child_read  := Some r2;
    from_child_write := Some w2;
    Unix.set_close_on_exec w1;
    Unix.set_close_on_exec r2;
    let argv = Array.append [| cfg.cmd |] cfg.args in
    let pid =
      Unix.create_process cfg.cmd argv
        r1   (* child stdin  *)
        w2   (* child stdout *)
        Unix.stderr         (* child stderr → parent stderr *)
    in
    (* Parent's copies of the child-side ends are no longer needed. *)
    Unix.close r1; to_child_read := None;
    Unix.close w2; from_child_write := None;
    let to_child = Unix.out_channel_of_descr w1 in
    to_child_write := None;     (* ownership transferred to channel *)
    let from_child = Unix.in_channel_of_descr r2 in
    from_child_read := None;    (* ownership transferred to channel *)
    Ok {
      pid;
      to_child;
      from_child;
      cmd = cfg.cmd;
      closed = ref false;
    }
  with
  | Unix.Unix_error (e, fn, arg) ->
      close_owned_fds ();
      Error (Spawn_failed
               (Printf.sprintf "%s: %s(%s)" (Unix.error_message e) fn arg))
  | e ->
      close_owned_fds ();
      Error (Spawn_failed (Printexc.to_string e))

let close (t : t) : unit =
  if not !(t.closed) then begin
    t.closed := true;
    (try close_out_noerr t.to_child with _ -> ());
    (try close_in_noerr t.from_child with _ -> ());
    (* Reap the child so we don't leave a zombie.  We don't enforce
       a graceful-exit deadline here; the M11 daemon supervisor is
       the right layer for that.  WNOHANG first; if the process is
       still alive after a stdin close we send SIGTERM. *)
    (try
       match Unix.waitpid [Unix.WNOHANG] t.pid with
       | 0, _ ->
           (try Unix.kill t.pid Sys.sigterm with _ -> ());
           let _ = Unix.waitpid [] t.pid in ()
       | _ -> ()
     with _ -> ())
  end

(* {1 JSON encoders for [amr_node].} *)

(* The AMR JSON schema described in the file header.  Encoders here
   exist for the sidecar-side wire shape; the driver itself only
   decodes (the request side has a flat shape; no recursive args).
   Encoders kept here so the test sidecar can construct fixtures
   and round-trip them. *)

let rec amr_arg_to_json (arg : Amr_types.amr_arg) : Yojson.Safe.t =
  match arg with
  | AA_node n ->
      `Assoc [("kind", `String "node"); ("value", amr_node_to_json n)]
  | AA_string s ->
      `Assoc [("kind", `String "string"); ("value", `String s)]
  | AA_int i ->
      (* Int64 → Intlit string to avoid OCaml-int range loss on 32-bit
         platforms; the sidecar parses it back as int64. *)
      `Assoc [("kind", `String "int"); ("value", `Intlit (Int64.to_string i))]
  | AA_var_ref name ->
      `Assoc [("kind", `String "var_ref"); ("value", `String name)]

and amr_node_to_json (n : Amr_types.amr_node) : Yojson.Safe.t =
  let args_json =
    `List (List.map (fun (arc, arg) ->
             `List [`String arc; amr_arg_to_json arg])
             n.args)
  in
  `Assoc [
    "variable", `String n.variable;
    "concept",  `String n.concept;
    "args",     args_json;
  ]

(* {1 JSON decoders.}  Defensive: anything not matching the
   declared schema returns [Sidecar_response_malformed] rather
   than raising. *)

exception Bad_response of string

let bad_response s = raise (Bad_response s)

let expect_string = function
  | `String s -> s
  | other ->
      bad_response
        (Printf.sprintf "expected string, got %s"
           (Yojson.Safe.to_string other))

let expect_assoc = function
  | `Assoc kvs -> kvs
  | other ->
      bad_response
        (Printf.sprintf "expected object, got %s"
           (Yojson.Safe.to_string other))

let expect_list = function
  | `List xs -> xs
  | other ->
      bad_response
        (Printf.sprintf "expected array, got %s"
           (Yojson.Safe.to_string other))

let lookup_field name kvs =
  match List.assoc_opt name kvs with
  | Some v -> v
  | None ->
      bad_response (Printf.sprintf "missing field %S" name)

let expect_float = function
  | `Float f -> f
  | `Int i -> float_of_int i
  | other ->
      bad_response
        (Printf.sprintf "expected number, got %s"
           (Yojson.Safe.to_string other))

let expect_int = function
  | `Int i -> i
  | `Intlit s ->
      (try int_of_string s
       with _ ->
         bad_response (Printf.sprintf "non-int Intlit: %s" s))
  | other ->
      bad_response
        (Printf.sprintf "expected int, got %s"
           (Yojson.Safe.to_string other))

let rec amr_arg_of_json (j : Yojson.Safe.t) : Amr_types.amr_arg =
  let kvs = expect_assoc j in
  let kind = expect_string (lookup_field "kind" kvs) in
  let value = lookup_field "value" kvs in
  match kind with
  | "node"    -> AA_node (amr_node_of_json value)
  | "string"  -> AA_string (expect_string value)
  | "int"     ->
      (match value with
       | `Int i -> AA_int (Int64.of_int i)
       | `Intlit s ->
           (try AA_int (Int64.of_string s)
            with _ ->
              bad_response (Printf.sprintf "bad int64: %s" s))
       | other ->
           bad_response
             (Printf.sprintf "AA_int payload not numeric: %s"
                (Yojson.Safe.to_string other)))
  | "var_ref" -> AA_var_ref (expect_string value)
  | other ->
      bad_response (Printf.sprintf "unknown arg kind: %S" other)

and amr_node_of_json (j : Yojson.Safe.t) : Amr_types.amr_node =
  let kvs = expect_assoc j in
  let variable = expect_string (lookup_field "variable" kvs) in
  let concept = expect_string (lookup_field "concept" kvs) in
  let args_json = expect_list (lookup_field "args" kvs) in
  let args =
    List.map (fun pair ->
      match expect_list pair with
      | [arc_j; arg_j] ->
          let arc = expect_string arc_j in
          let arg = amr_arg_of_json arg_j in
          (arc, arg)
      | _ ->
          bad_response "args entry must be a 2-element [arc, arg] array"
    ) args_json
  in
  { variable; concept; args }

(* {1 The [parse] call.}  Synchronous request/response on the wire. *)

type parsed = {
  amr        : Amr_types.amr_node;
  confidence : float;
  spans      : (int * int) list;
}

let parse_response_json (j : Yojson.Safe.t) : (parsed, spawn_error) result =
  try
    let kvs = expect_assoc j in
    let amr = amr_node_of_json (lookup_field "amr" kvs) in
    let confidence = expect_float (lookup_field "confidence" kvs) in
    let spans =
      List.map (fun pair ->
        match expect_list pair with
        | [a; b] -> (expect_int a, expect_int b)
        | _ -> bad_response "span must be [lo, hi]"
      ) (expect_list (lookup_field "spans" kvs))
    in
    Ok { amr; confidence; spans }
  with
  | Bad_response s -> Error (Sidecar_response_malformed s)

let request_json ~text ~hint : Yojson.Safe.t =
  let base = [
    "kind", `String "parse";
    "text", `String text;
  ] in
  let kvs =
    match hint with
    | None -> base
    | Some h -> base @ ["hint", `String h]
  in
  `Assoc kvs

let parse (t : t) ~text ~hint : (parsed, spawn_error) result =
  if !(t.closed) then Error Sidecar_closed_unexpectedly
  else begin
    (* Any error during request/response is irrecoverable for this
       handle: a failed write may have left the request half-buffered
       in the kernel pipe, and a malformed response leaves the
       line-framed wire desynchronised (the next [parse]'s
       [input_line] would consume stale data and decode it as the new
       reply).  We poison the handle on every error so subsequent
       calls fail-fast with [Sidecar_closed_unexpectedly] and the
       supervisor (M11) can restart cleanly. *)
    let poison () = t.closed := true in
    (* 1. Write request line.  Yojson emits without trailing newline;
       we add one so the sidecar can [readline()] cleanly. *)
    let req = request_json ~text ~hint |> Yojson.Safe.to_string in
    let send () =
      output_string t.to_child req;
      output_char t.to_child '\n';
      flush t.to_child
    in
    let send_result =
      try Ok (send ())
      with
      | Sys_error s -> poison (); Error (Sidecar_io_failed s)
      | End_of_file -> poison (); Error Sidecar_closed_unexpectedly
    in
    match send_result with
    | Error e -> Error e
    | Ok () ->
        (* 2. Read one response line.  EOF mid-line is treated as
           sidecar closure. *)
        let line_result =
          try
            let line = input_line t.from_child in
            Ok line
          with
          | End_of_file -> poison (); Error Sidecar_closed_unexpectedly
          | Sys_error s -> poison (); Error (Sidecar_io_failed s)
        in
        (match line_result with
         | Error e -> Error e
         | Ok line ->
             let json_result =
               try Ok (Yojson.Safe.from_string line)
               with Yojson.Json_error msg ->
                 poison ();
                 Error (Sidecar_response_malformed
                          (Printf.sprintf "invalid JSON: %s" msg))
             in
             (match json_result with
              | Error e -> Error e
              | Ok j ->
                  (match parse_response_json j with
                   | Ok p -> Ok p
                   | Error e -> poison (); Error e)))
  end
