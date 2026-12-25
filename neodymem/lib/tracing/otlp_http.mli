(** §21.5 OTLP/HTTP transport for the [Neodymem_tracing] surface.

    Exporter that buffers spans in a bounded queue and POSTs them as
    OTLP/HTTP JSON to a configured endpoint (e.g.,
    [http://otel-collector.local:4318/v1/traces]).

    {2 Design.}

    The exporter is sync-with-bounded-buffer:
    - Spans are appended to an in-memory queue under a mutex.
    - When the queue depth crosses [batch_size] (default 64), the
      next [emit] flushes the whole batch via a single HTTP POST.
    - [flush] forces a flush regardless of queue depth; the daemon
      calls this on shutdown.
    - On overflow ([queue_cap], default 1024) oldest spans are
      dropped and a warning counter is incremented.
    - Network failures are swallowed (the exporter must not propagate
      exceptions back to the substrate).  Failed batches are dropped;
      the dropped-batch counter is exposed via [stats].

    The transport speaks HTTP/1.1 directly over a Unix socket
    (no cohttp dependency).  TLS is not implemented; deployers
    point this at a local OTLP collector and let the collector
    forward upstream over TLS.

    Per §21.5: tracing is opt-in.  When [tracing-otlp-endpoint] is
    empty, the daemon does not call [register]. *)

type t

(** [parse_endpoint "http://host:4318/v1/traces"] → [Some (host, port, path)]. *)
val parse_endpoint : string -> (string * int * string) option

type stats = {
  spans_emitted   : int;
  batches_sent    : int;
  spans_dropped   : int;
  batches_failed  : int;
}

val stats : t -> stats

(** [create ~endpoint ?batch_size ?queue_cap ()] returns an exporter
    handle and the [Tracing.exporter] callback to register.

    Defaults: [batch_size = 64], [queue_cap = 1024].

    The returned [flush] function should be called on daemon shutdown
    to drain the buffer. *)
val create :
  endpoint:string ->
  ?batch_size:int ->
  ?queue_cap:int ->
  unit ->
  (t * (Tracing.span -> unit) * (unit -> unit)) option

(** [register cfg] reads [Config.tracing_otlp_endpoint] and, if
    non-empty, builds an exporter, calls
    [Tracing.set_exporter] with it, and returns the handle so the
    daemon can invoke [flush] at shutdown.  Returns [None] if no
    endpoint is configured. *)
val register : Neodymem_config.Config.t -> t option

(** [flush_global ()] drains whatever exporter [register] last
    installed.  No-op if [register] returned [None]. *)
val flush_global : unit -> unit
