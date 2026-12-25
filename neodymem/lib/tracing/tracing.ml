(* §21.5 tracing surface: implementation.

   What this module is:
   - Span data type matching the OTLP wire schema (trace_id, span_id,
     parent_id, name, kind, start_ns/end_ns, attributes, status).
   - Sampling gate honoring [Config.tracing_sample_pct].
   - OTLP/HTTP-format JSON encoder (schema documented at
     opentelemetry-proto resourcespans).
   - Pluggable exporter callback so deployers can ship spans over
     whatever transport they prefer (HTTP, file, in-memory ring buffer).

   What it is NOT:
   - An HTTP exporter.  Wiring cohttp + the OTLP/HTTP transport is
     deferred to a later slice (same pattern as neodymem.metrics:
     we shipped the Prometheus encoder + cardinality cap but not the
     listener).

   Why this shape: the callable surface (with_span / set_exporter /
   to_otlp_json) is stable regardless of transport choice.  Once the
   HTTP exporter lands it slots in via [set_exporter] without
   touching call sites. *)

type trace_id = string
type span_id  = string

type kind = K_internal | K_server | K_client | K_producer | K_consumer

type status = S_unset | S_ok | S_error of string

type attr_value =
  | V_str   of string
  | V_int   of int
  | V_float of float
  | V_bool  of bool

type span = {
  trace_id   : trace_id;
  span_id    : span_id;
  parent_id  : span_id option;
  name       : string;
  kind       : kind;
  start_ns   : int64;
  end_ns     : int64;
  attributes : (string * attr_value) list;
  status     : status;
}

type span_ctx = trace_id * span_id

(* RNG state: thread-private to avoid blocking on Random global lock
   when the daemon hammers spans from multiple workers.  The seed
   pulls from /dev/urandom-equivalent on first touch (Random.self_init
   used here for portability; production deployment should swap to
   SecureRandom once we add it). *)

let rng_state =
  let s = Random.State.make_self_init () in
  s

let hex_chars = "0123456789abcdef"

let random_hex (len : int) : string =
  let b = Bytes.create len in
  for i = 0 to len - 1 do
    let n = Random.State.int rng_state 16 in
    Bytes.set b i hex_chars.[n]
  done;
  Bytes.unsafe_to_string b

let fresh_trace_id () : trace_id = random_hex 32
let fresh_span_id  () : span_id  = random_hex 16

let sample ~(sample_pct : int) : bool =
  if sample_pct <= 0 then false
  else if sample_pct >= 100 then true
  else Random.State.int rng_state 100 < sample_pct

(* Exporter registry: single mutable cell.  Concurrency: the daemon
   sets the exporter once at startup; reads happen on every emit and
   are atomic on a 64-bit boxed-pointer load. *)

type exporter = span -> unit

let _exporter : exporter ref = ref (fun _ -> ())

let set_exporter (e : exporter) : unit = _exporter := e
let current_exporter () : exporter = !_exporter

let emit (s : span) : unit = (!_exporter) s

(* §16.7 [tracing-sample-pct] runtime knob.  The daemon reads
   [Config.tracing_sample_pct] at boot and calls [set_sample_pct]
   before accepting connections; in-process callers (bench harness,
   tests) leave the default at 100.  Single mutable cell so
   [Server.dispatch_one] doesn't have to thread Config through every
   call site.  A negative input clamps to 0; > 100 clamps to 100. *)

let _sample_pct : int ref = ref 100

let set_sample_pct (n : int) : unit =
  let clamped = if n < 0 then 0 else if n > 100 then 100 else n in
  _sample_pct := clamped

let current_sample_pct () : int = !_sample_pct

let now_ns () : int64 =
  Int64.of_float (Unix.gettimeofday () *. 1e9)

let with_span
    ?(parent : span_ctx option)
    ~(name : string)
    ~(kind : kind)
    ?(attributes : (string * attr_value) list = [])
    ?(sample_pct : int = 100)
    (f : span_ctx option -> 'a)
  : 'a
  =
  let trace_id, parent_id =
    match parent with
    | Some (tid, pid) -> tid, Some pid
    | None ->
        if not (sample ~sample_pct) then "", None
        else fresh_trace_id (), None
  in
  if trace_id = "" then
    (* Sampling rejected: zero-overhead path: run f without a ctx. *)
    f None
  else begin
    let span_id = fresh_span_id () in
    let ctx = (trace_id, span_id) in
    let start_ns = now_ns () in
    match f (Some ctx) with
    | result ->
        let end_ns = now_ns () in
        let s : span = {
          trace_id; span_id; parent_id; name; kind;
          start_ns; end_ns; attributes; status = S_ok;
        } in
        emit s;
        result
    | exception exn ->
        let end_ns = now_ns () in
        let s : span = {
          trace_id; span_id; parent_id; name; kind;
          start_ns; end_ns; attributes;
          status = S_error (Printexc.to_string exn);
        } in
        emit s;
        raise exn
  end

(* OTLP/HTTP encoding.  Reference: opentelemetry-proto trace.proto.
   Times are stringified nanoseconds (per OTLP/HTTP "string-int64"
   convention for languages that lose precision in JSON numbers). *)

let kind_to_int = function
  | K_internal -> 1
  | K_server   -> 2
  | K_client   -> 3
  | K_producer -> 4
  | K_consumer -> 5

let attr_value_json : attr_value -> Yojson.Basic.t = function
  | V_str s   -> `Assoc [ "stringValue", `String s ]
  | V_int i   -> `Assoc [ "intValue",    `String (string_of_int i) ]
  | V_float f -> `Assoc [ "doubleValue", `Float f ]
  | V_bool b  -> `Assoc [ "boolValue",   `Bool b ]

let attr_pair (k, v) : Yojson.Basic.t =
  `Assoc [ "key", `String k; "value", attr_value_json v ]

let status_json : status -> Yojson.Basic.t = function
  | S_unset           -> `Assoc [ "code", `Int 0 ]
  | S_ok              -> `Assoc [ "code", `Int 1 ]
  | S_error msg       -> `Assoc [ "code", `Int 2; "message", `String msg ]

let span_to_json (s : span) : Yojson.Basic.t =
  let parent_field =
    match s.parent_id with
    | None -> []
    | Some pid -> [ "parentSpanId", `String pid ]
  in
  `Assoc ([
    "traceId",           `String s.trace_id;
    "spanId",            `String s.span_id;
    "name",              `String s.name;
    "kind",              `Int (kind_to_int s.kind);
    "startTimeUnixNano", `String (Int64.to_string s.start_ns);
    "endTimeUnixNano",   `String (Int64.to_string s.end_ns);
    "attributes",        `List (List.map attr_pair s.attributes);
    "status",            status_json s.status;
  ] @ parent_field)

let to_otlp_json (spans : span list) : Yojson.Basic.t =
  let resource_attrs =
    `List [
      attr_pair ("service.name", V_str "neodymem");
      attr_pair ("service.version", V_str "0.1.0");
    ]
  in
  let scope_spans = `Assoc [
    "scope", `Assoc [
      "name", `String "neodymem.tracing";
      "version", `String "0.1.0";
    ];
    "spans", `List (List.map span_to_json spans);
  ] in
  let resource_spans = `Assoc [
    "resource",   `Assoc [ "attributes", resource_attrs ];
    "scopeSpans", `List [ scope_spans ];
  ] in
  `Assoc [ "resourceSpans", `List [ resource_spans ] ]
