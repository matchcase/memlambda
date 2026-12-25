(** Codec for the [--serve-tools] host bridge (SPEC: real tool execution).

    The CLI forwards each tool invocation to the host as one JSON request line
    on stdout and blocks reading one JSON reply line on stdin:

      request (CLI -> host):
        {"type":"tool_call","id":N,"tool":"<name>","args":[<arg>]}
      reply (host -> CLI):
        {"id":N,"ok":<value>}      tool succeeded, returning <value>
        {"id":N,"error":"<msg>"}   tool signalled an error

    [<arg>] is the single λ-RTool argument value serialized exactly as the
    JSON output already serializes values; it is wrapped in a one-element array
    to honour the [args:[...]] shape. These functions are the pure codec; the
    blocking stdio loop and the [value <-> json] mapping live in the CLI. *)

(** Build the request line JSON for a tool call. [arg_json] is the already
    value-serialized single argument; it is placed as the sole element of the
    [args] array. *)
let encode_request ~id ~tool ~arg_json : Yojson.Basic.t =
  `Assoc [
    ("type", `String "tool_call");
    ("id", `Int id);
    ("tool", `String tool);
    ("args", `List [arg_json]);
  ]

(** The decoded outcome of a host reply line, before mapping the JSON payload
    back to a runtime value. *)
type reply =
  | Reply_ok of Yojson.Basic.t   (** {"ok": <value>}; carries the raw payload *)
  | Reply_error of string        (** {"error": "msg"} or a non-string error *)
  | Reply_protocol of string     (** malformed reply / id mismatch; a host bug *)

(** Decode one host reply for the request with the given [expected_id]. If the
    reply carries an [id] it must equal [expected_id]; a mismatch is a
    [Reply_protocol] (the host desynchronised). A reply with neither [ok] nor
    [error] is also a protocol violation. *)
let decode_reply ~expected_id (json : Yojson.Basic.t) : reply =
  match json with
  | `Assoc fields ->
    (match List.assoc_opt "id" fields with
     | Some (`Int reply_id) when reply_id <> expected_id ->
       Reply_protocol (Printf.sprintf
         "bridge protocol desync: expected reply id %d, got %d"
         expected_id reply_id)
     | _ ->
       (match List.assoc_opt "ok" fields with
        | Some v -> Reply_ok v
        | None ->
          match List.assoc_opt "error" fields with
          | Some (`String msg) -> Reply_error msg
          | Some v -> Reply_error (Yojson.Basic.to_string v)
          | None ->
            Reply_protocol "bridge reply must have an 'ok' or 'error' key"))
  | _ -> Reply_protocol "bridge reply must be a JSON object"
