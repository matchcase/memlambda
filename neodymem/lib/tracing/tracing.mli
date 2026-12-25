(* §21.5 tracing surface: public.  See [tracing.ml] for design notes. *)

type trace_id = string  (* 32-hex-char OTLP trace_id, lowercase *)
type span_id  = string  (* 16-hex-char OTLP span_id,  lowercase *)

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

(** {1 Sampling.}  [sample ~sample_pct] returns [true] with probability
    roughly [sample_pct/100].  [sample_pct=0] always returns false;
    [sample_pct >= 100] always returns true.  Sampling decisions are
    made per-trace at root-span creation; child spans inherit. *)
val sample : sample_pct:int -> bool

(** {1 ID generation.} *)
val fresh_trace_id : unit -> trace_id
val fresh_span_id  : unit -> span_id

(** {1 Exporter registration.}

    The default exporter is a no-op.  Deployers register a real
    exporter (HTTP POST to OTLP/HTTP, file appender, etc.) once the
    transport is decided.  All [emit] calls run synchronously through
    the registered exporter; long-running exporters should buffer/
    queue internally. *)

type exporter = span -> unit
val set_exporter : exporter -> unit
val current_exporter : unit -> exporter
val emit : span -> unit

(** {1 Runtime sample-pct knob.}

    The daemon reads [Config.tracing_sample_pct] at boot and writes
    it here; [Server] consults [current_sample_pct ()] when wrapping
    each RPC so [tracing-sample-pct] takes effect without restart.
    Defaults to 100 so in-process callers (tests, bench harness) and
    the existing test suite see the prior behaviour. *)

val set_sample_pct : int -> unit
val current_sample_pct : unit -> int

(** {1 Span construction.} *)

(** [with_span ?parent ~name ~kind ?attributes ?sample_pct f] creates
    a sampled span around [f].  If sampling rejects this trace,
    [f None] runs unwrapped (zero overhead).  If sampling accepts,
    [f (Some span_ctx)] runs with timing captured; on return the span
    is built and exported.

    [span_ctx] is [(trace_id, span_id)]; child callees that want
    nested spans pass these through. *)

type span_ctx = trace_id * span_id

val with_span :
  ?parent:span_ctx ->
  name:string ->
  kind:kind ->
  ?attributes:(string * attr_value) list ->
  ?sample_pct:int ->
  (span_ctx option -> 'a) ->
  'a

(** {1 OTLP/HTTP encoder.}

    Produces the OTLP-spec resource→scope→span tree as a JSON
    object suitable for POST to /v1/traces.  Schema:

    {[
      {
        "resourceSpans": [
          { "resource": {...},
            "scopeSpans": [
              { "scope": {...},
                "spans": [ {span1}, {span2}, ... ] } ] } ]
      }
    ]} *)

val to_otlp_json : span list -> Yojson.Basic.t
