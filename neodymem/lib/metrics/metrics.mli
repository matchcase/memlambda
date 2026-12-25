(** §21.5 Metrics surface: Prometheus text-format exporter.

    The substrate's metric families are stable; this module provides
    the typed registry, the operations to update them, and a
    [encode_text] producing the Prometheus text format.  No HTTP
    listener lives here; the exposition layer (M11) wires
    [encode_text] to a socket on [--metrics-listen]; library callers
    can also dump directly.

    Label-cardinality cap (§21.5 final paragraph): each family +
    label name pair tracks distinct values up to
    [Config.metrics_max_label_cardinality]; values past the cap are
    folded to ["_other"] and an [metrics_label_cardinality_capped]
    audit row is emitted (rate-limited to one per [(family, label)]
    per hour). *)

type registry

(** Build a fresh registry with the given cardinality cap. *)
val create : ?cap:int -> unit -> registry

type counter
type gauge
type histogram

(** {1 Family declarations.}

    Returned handles are intern'd; calling [counter] twice with the
    same [name] returns the same handle. *)

val counter   : registry -> name:string -> help:string -> counter
val gauge     : registry -> name:string -> help:string -> gauge
val histogram : registry -> name:string -> help:string ->
                buckets:float list -> histogram

(** {1 Update operations.}  Each takes an associative list of
    [(label_name, label_value)] pairs.  Empty list = unlabeled. *)

val inc      : counter   -> ?by:float -> (string * string) list -> unit
val set      : gauge     -> float -> (string * string) list -> unit
val observe  : histogram -> float -> (string * string) list -> unit

(** {1 Exposition.} *)

(** Render the registry in Prometheus text format (§21.5).  One
    [# HELP ...] + [# TYPE ...] block per family, then per-label
    sample lines.  Stable line ordering (family-name lex, then
    label-set lex) so diffs across scrapes are deterministic. *)
val encode_text : registry -> string

(** {1 Cardinality cap audit hook.}

    The registry doesn't directly emit audits (the [Audit] machinery
    is in [Neodymem_api]).  Callers wire a sink at [create] time;
    when a label crosses the cap, the registry calls
    [audit_sink ~family ~label ~cardinality].  Pass [nop_audit_sink]
    in tests; production wires this to [Api.emit_audit ~kind:
    "metrics_label_cardinality_capped"]. *)
type audit_sink =
  family:string -> label:string -> cardinality:int -> unit

val nop_audit_sink : audit_sink

val attach_audit_sink : registry -> audit_sink -> unit
