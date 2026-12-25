(** §16.7 Configuration surface: runtime + startup tunables.

    Compile-time constants live in [Neodymem_core.Constants] and
    require a rebuild to change.  Tunables here are categorized by
    mutability column from the spec table (NEODYMEM.md:3252):

    - [`Startup]: parsed once from CLI on daemon start; immutable
      thereafter.  Examples: [workers], [lmdb_map_size_gib],
      [rpc_max_message_bytes].
    - [`Runtime]: settable via [neodymem config set <key> <value>].
      Examples: [audit_retention_days], [tracing_sample_pct],
      [writer_queue_warn_threshold].

    The substrate parses byte counts with binary IEC suffixes (M=MiB,
    G=GiB) and durations uniformly with s/min/h/d suffixes per the
    §16.7 "units convention" footnote. *)

(** Mutability tag per §16.7. *)
type mutability =
  | Startup
  | Runtime
  | Compile_time

type t

(** Spec defaults from the §16.7 table. *)
val default : t

(** Parse a list of [--key value] pairs into a config.  Unknown keys
    return [Error msg]; bad values return [Error msg].  Used by
    [bin/neodymem daemon] startup. *)
val of_args : string list -> (t, string) result

(** Set a runtime-mutable value by key (matches the table's [--name]
    minus the leading [--], e.g., ["audit-retention-days"]).  Returns
    [Error] if the key is unknown or compile-time/startup-only.

    The function returns a new [t] (config is immutable per call;
    callers thread the new value through their handle). *)
val set_runtime : t -> key:string -> value:string -> (t, string) result

(** Render the current config as a [(key, value, mutability)] list,
    in spec-table order.  Used by [neodymem config show]. *)
val show : t -> (string * string * mutability) list

(** {2 Accessors.}  Each tunable exposes a typed reader. *)

val workers                  : t -> int
val lmdb_map_size_gib        : t -> int64
val lmdb_freelist_warn_pages : t -> int
val log_recovery_scan_bytes  : t -> int
val audit_retention_days     : t -> int
val audit_prune_batch_size   : t -> int
val audit_prune_interval_sec : t -> int
val rpc_max_message_bytes    : t -> int
val rpc_response_buffer_bytes : t -> int
val rpc_slow_client_block_ms : t -> int
val writer_queue_warn_threshold : t -> int
val writer_queue_warn_bytes  : t -> int
val writer_queue_soft_cap    : t -> int
val writer_queue_soft_bytes  : t -> int
val writer_queue_hard_cap    : t -> int
val writer_queue_hard_bytes  : t -> int
val writer_fairness_reserved_pct : t -> int
val metrics_listen           : t -> string
val metrics_max_label_cardinality : t -> int
val tracing_otlp_endpoint    : t -> string
val tracing_sample_pct       : t -> int

(** {2 §7 ATMS knobs.} *)
val atms_candidate_cap       : t -> int
val atms_inner_set_cap       : t -> int
val atms_focus_cap           : t -> int
val atms_mem_warn_bytes      : t -> int
val atms_mem_hard_bytes      : t -> int
val atms_context_belief_cap  : t -> int
val atms_consequents_cache_max_bytes : t -> int
val atms_consequents_eviction_batch  : t -> int
val atms_consequents_decay_period_sec : t -> int
val atms_atomic_buffer_bytes : t -> int

(** {2 §12 HNSW knobs.} *)
val hnsw_mem_warn_bytes      : t -> int
val hnsw_mem_hard_bytes      : t -> int
val hnsw_build_parallelism   : t -> int
val hnsw_checkpoint_interval : t -> int
val hnsw_m                   : t -> int
val hnsw_ef_construction     : t -> int
val hnsw_ef_search           : t -> int

(** {2 §15.3 / §7.4 hypothetical commit.} *)
val commit_deferred_await_ms : t -> int

(** {2 §19.2 holds_now classification.} *)
val holds_now_classify_fence_ms : t -> int
val strict_classify_consistency : t -> bool

(** {2 §22.5 forget sweep.} *)
val forget_cron_period_sec   : t -> int
val forget_batch_size        : t -> int
val forget_soft_cap          : t -> int
val no_forget_sweep          : t -> bool

(** {2 §11.5 entity.} *)
val entity_resolve_context_bytes : t -> int

(** {2 §3.4 / §7.3.1 snapshot + hardware checks.} *)
val snapshot_key_path        : t -> string
val ignore_hardware_checks   : t -> bool

(** {2 §20.2 AMR sidecar knobs.} *)
val amr_parse_timeout_sec    : t -> int
val amr_max_output_bytes     : t -> int
val amr_max_recursion_depth  : t -> int
val amr_batch_size           : t -> int
val amr_circuit_cooldown_sec : t -> int
val amr_workers              : t -> int
val amr_ping_interval_sec    : t -> int
val amr_max_restarts_per_hour : t -> int
val amr_oom_cooldown_sec     : t -> int
val amr_oom_window_sec       : t -> int
val amr_boot_warmup_timeout_sec : t -> int
val amr_skip_boot_check      : t -> bool

(** {2 §5.3 fsync mode.}  One of [{ "never" ; "batch" ; "always" }].
    Default [batch]. *)
val sync_mode                : t -> string
