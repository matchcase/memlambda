(* §16.7 Configuration surface: see config.mli for module rationale. *)

type mutability =
  | Startup
  | Runtime
  | Compile_time

type t = {
  workers                       : int;
  lmdb_map_size_gib             : int64;
  lmdb_freelist_warn_pages      : int;
  log_recovery_scan_bytes       : int;
  audit_retention_days          : int;
  audit_prune_batch_size        : int;
  audit_prune_interval_sec      : int;
  rpc_max_message_bytes         : int;
  rpc_response_buffer_bytes     : int;
  rpc_slow_client_block_ms      : int;
  writer_queue_warn_threshold   : int;
  writer_queue_warn_bytes       : int;
  writer_queue_soft_cap         : int;
  writer_queue_soft_bytes       : int;
  writer_queue_hard_cap         : int;
  writer_queue_hard_bytes       : int;
  writer_fairness_reserved_pct  : int;
  metrics_listen                : string;
  metrics_max_label_cardinality : int;
  tracing_otlp_endpoint         : string;
  tracing_sample_pct            : int;
  (* §7 ATMS knobs. *)
  atms_candidate_cap            : int;
  atms_inner_set_cap            : int;
  atms_focus_cap                : int;
  atms_mem_warn_bytes           : int;
  atms_mem_hard_bytes           : int;
  atms_context_belief_cap       : int;
  atms_consequents_cache_max_bytes : int;
  atms_consequents_eviction_batch  : int;
  atms_consequents_decay_period_sec : int;
  atms_atomic_buffer_bytes      : int;
  (* §12 HNSW knobs. *)
  hnsw_mem_warn_bytes           : int;
  hnsw_mem_hard_bytes           : int;
  hnsw_build_parallelism        : int;
  hnsw_checkpoint_interval      : int;
  hnsw_m                        : int;
  hnsw_ef_construction          : int;
  hnsw_ef_search                : int;
  (* §15.3 / §7.4 commit. *)
  commit_deferred_await_ms      : int;
  (* §19.2 holds_now classification. *)
  holds_now_classify_fence_ms   : int;
  strict_classify_consistency   : bool;
  (* §22.5 forget sweep. *)
  forget_cron_period_sec        : int;
  forget_batch_size             : int;
  forget_soft_cap               : int;
  no_forget_sweep               : bool;
  (* §11.5 entity. *)
  entity_resolve_context_bytes  : int;
  (* §3.4 / §7.3.1. *)
  snapshot_key_path             : string;
  ignore_hardware_checks        : bool;
  (* §20.2 AMR sidecar knobs. *)
  amr_parse_timeout_sec         : int;
  amr_max_output_bytes          : int;
  amr_max_recursion_depth       : int;
  amr_batch_size                : int;
  amr_circuit_cooldown_sec      : int;
  amr_workers                   : int;
  amr_ping_interval_sec         : int;
  amr_max_restarts_per_hour     : int;
  amr_oom_cooldown_sec          : int;
  amr_oom_window_sec            : int;
  amr_boot_warmup_timeout_sec   : int;
  amr_skip_boot_check           : bool;
  (* §5.3. *)
  sync_mode                     : string;  (* "never" | "batch" | "always" *)
}

let default = {
  workers                       = 8;
  lmdb_map_size_gib             = 64L;
  lmdb_freelist_warn_pages      = 100_000;
  log_recovery_scan_bytes       = 64 * 1024 * 1024;
  audit_retention_days          = 30;
  audit_prune_batch_size        = 10_000;
  audit_prune_interval_sec      = 3_600;
  rpc_max_message_bytes         = 16 * 1024 * 1024;
  rpc_response_buffer_bytes     = 64 * 1024 * 1024;
  rpc_slow_client_block_ms      = 5_000;
  writer_queue_warn_threshold   = 1_024;
  writer_queue_warn_bytes       = 64 * 1024 * 1024;
  writer_queue_soft_cap         = 8_192;
  writer_queue_soft_bytes       = 128 * 1024 * 1024;
  writer_queue_hard_cap         = 32_768;
  writer_queue_hard_bytes       = 256 * 1024 * 1024;
  writer_fairness_reserved_pct  = 25;
  metrics_listen                = ":9090";
  metrics_max_label_cardinality = 1_024;
  tracing_otlp_endpoint         = "";
  tracing_sample_pct            = 1;
  atms_candidate_cap            = 4_096;
  atms_inner_set_cap            = 16;
  atms_focus_cap                = 32;
  atms_mem_warn_bytes           = 4 * 1024 * 1024 * 1024;
  atms_mem_hard_bytes           = 8 * 1024 * 1024 * 1024;
  atms_context_belief_cap       = 1_000_000;
  atms_consequents_cache_max_bytes = 256 * 1024 * 1024;
  atms_consequents_eviction_batch  = 256;
  atms_consequents_decay_period_sec = 300;
  atms_atomic_buffer_bytes      = 1 * 1024 * 1024;
  hnsw_mem_warn_bytes           = 8 * 1024 * 1024 * 1024;
  hnsw_mem_hard_bytes           = 12 * 1024 * 1024 * 1024;
  hnsw_build_parallelism        = 4;
  hnsw_checkpoint_interval      = 1_000;
  hnsw_m                        = 16;
  hnsw_ef_construction          = 200;
  hnsw_ef_search                = 64;
  commit_deferred_await_ms      = 5_000;
  holds_now_classify_fence_ms   = 100;
  strict_classify_consistency   = true;
  forget_cron_period_sec        = 60;
  forget_batch_size             = 64;
  forget_soft_cap               = 256;
  no_forget_sweep               = false;
  entity_resolve_context_bytes  = 2_048;
  snapshot_key_path             = "";
  ignore_hardware_checks        = false;
  amr_parse_timeout_sec         = 10;
  amr_max_output_bytes          = 65_536;
  amr_max_recursion_depth       = 64;
  amr_batch_size                = 8;
  amr_circuit_cooldown_sec      = 60;
  amr_workers                   = 4;
  amr_ping_interval_sec         = 5;
  amr_max_restarts_per_hour     = 10;
  amr_oom_cooldown_sec          = 30;
  amr_oom_window_sec            = 300;
  amr_boot_warmup_timeout_sec   = 60;
  amr_skip_boot_check           = false;
  sync_mode                     = "batch";
}

(* {1 Parsers.}

   Bytes: [123], [16M] (= 16 MiB), [4G] (= 4 GiB).  The §16.7 footnote
   pins binary IEC suffixes (M/G ⇒ MiB/GiB), not SI.

   Durations are NOT yet wired here; none of the v1 tunables exposed
   in this slice take a duration argument; when [audit_prune_interval]
   etc. are added, the parser lives in this module. *)

let parse_int s =
  match int_of_string_opt s with
  | Some n -> Ok n
  | None -> Error (Printf.sprintf "expected int, got %S" s)

let parse_int64 s =
  match Int64.of_string_opt s with
  | Some n -> Ok n
  | None -> Error (Printf.sprintf "expected int64, got %S" s)

let parse_bytes s : (int, string) result =
  let n = String.length s in
  if n = 0 then Error "expected bytes spec, got empty string"
  else
    let last = s.[n - 1] in
    let prefix, multiplier =
      match last with
      | 'K' | 'k' -> String.sub s 0 (n - 1), 1024
      | 'M' | 'm' -> String.sub s 0 (n - 1), 1024 * 1024
      | 'G' | 'g' -> String.sub s 0 (n - 1), 1024 * 1024 * 1024
      | _         -> s, 1
    in
    match int_of_string_opt prefix with
    | None ->
        Error (Printf.sprintf "bytes: cannot parse %S (suffix M/G allowed)" s)
    | Some n -> Ok (n * multiplier)

let parse_pct s : (int, string) result =
  match parse_int s with
  | Error e -> Error e
  | Ok p ->
      if p < 0 || p > 100 then
        Error (Printf.sprintf "percent must be in [0,100], got %d" p)
      else Ok p

let parse_bool s : (bool, string) result =
  match String.lowercase_ascii s with
  | "true" | "yes" | "on"  | "1" -> Ok true
  | "false" | "no" | "off" | "0" -> Ok false
  | _ -> Error (Printf.sprintf "expected bool, got %S" s)

(* §16.7 footnote: time columns accept s/min/h/d suffixes uniformly.
   Bare integer ⇒ seconds. *)
let parse_seconds s : (int, string) result =
  let n = String.length s in
  if n = 0 then Error "expected duration, got empty string"
  else
    let try_suffix suf mul =
      let slen = String.length suf in
      if n > slen && String.sub s (n - slen) slen = suf then
        match int_of_string_opt (String.sub s 0 (n - slen)) with
        | Some k -> Some (Ok (k * mul))
        | None ->
            Some (Error (Printf.sprintf
              "duration: cannot parse number before %s in %S" suf s))
      else None
    in
    match try_suffix "min" 60 with
    | Some r -> r
    | None ->
        match try_suffix "h" 3_600 with
        | Some r -> r
        | None ->
            match try_suffix "d" 86_400 with
            | Some r -> r
            | None ->
                match try_suffix "s" 1 with
                | Some r -> r
                | None ->
                    (match int_of_string_opt s with
                     | Some k -> Ok k
                     | None ->
                         Error (Printf.sprintf
                           "duration: %S (s/min/h/d allowed)" s))

(* {1 Per-key set table.}

   Each row: key, mutability, parser-applier, getter-as-string.  The
   parser-applier returns [Ok t'] with the field updated, or [Error]. *)

type setter = t -> string -> (t, string) result

let setters : (string * mutability * setter) list = [
  "workers", Startup, (fun t v ->
    Result.map (fun n -> { t with workers = n }) (parse_int v));
  "lmdb-map-size", Startup, (fun t v ->
    Result.map (fun n -> { t with lmdb_map_size_gib = n }) (parse_int64 v));
  "lmdb-freelist-warn-pages", Runtime, (fun t v ->
    Result.map (fun n -> { t with lmdb_freelist_warn_pages = n }) (parse_int v));
  "log-recovery-scan-bytes", Startup, (fun t v ->
    Result.map (fun n -> { t with log_recovery_scan_bytes = n }) (parse_bytes v));
  "audit-retention-days", Runtime, (fun t v ->
    Result.map (fun n -> { t with audit_retention_days = n }) (parse_int v));
  "audit-prune-batch-size", Runtime, (fun t v ->
    Result.map (fun n -> { t with audit_prune_batch_size = n }) (parse_int v));
  "audit-prune-interval", Runtime, (fun t v ->
    Result.map (fun n -> { t with audit_prune_interval_sec = n }) (parse_seconds v));
  "rpc-max-message-bytes", Startup, (fun t v ->
    Result.map (fun n -> { t with rpc_max_message_bytes = n }) (parse_bytes v));
  "rpc-response-buffer-bytes", Startup, (fun t v ->
    Result.map (fun n -> { t with rpc_response_buffer_bytes = n }) (parse_bytes v));
  "rpc-slow-client-block-ms", Startup, (fun t v ->
    Result.map (fun n -> { t with rpc_slow_client_block_ms = n }) (parse_int v));
  "writer-queue-warn-threshold", Runtime, (fun t v ->
    Result.map (fun n -> { t with writer_queue_warn_threshold = n }) (parse_int v));
  "writer-queue-warn-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with writer_queue_warn_bytes = n }) (parse_bytes v));
  "writer-queue-soft-cap", Runtime, (fun t v ->
    Result.map (fun n -> { t with writer_queue_soft_cap = n }) (parse_int v));
  "writer-queue-soft-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with writer_queue_soft_bytes = n }) (parse_bytes v));
  "writer-queue-hard-cap", Runtime, (fun t v ->
    Result.map (fun n -> { t with writer_queue_hard_cap = n }) (parse_int v));
  "writer-queue-hard-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with writer_queue_hard_bytes = n }) (parse_bytes v));
  "writer-fairness-reserved-pct", Runtime, (fun t v ->
    Result.map (fun n -> { t with writer_fairness_reserved_pct = n }) (parse_pct v));
  "metrics-listen", Startup, (fun t v ->
    Ok { t with metrics_listen = v });
  "metrics-max-label-cardinality", Runtime, (fun t v ->
    Result.map (fun n -> { t with metrics_max_label_cardinality = n }) (parse_int v));
  "tracing-otlp-endpoint", Startup, (fun t v ->
    Ok { t with tracing_otlp_endpoint = v });
  "tracing-sample-pct", Runtime, (fun t v ->
    Result.map (fun n -> { t with tracing_sample_pct = n }) (parse_pct v));
  (* §7 ATMS knobs. *)
  "atms-candidate-cap", Startup, (fun t v ->
    Result.map (fun n -> { t with atms_candidate_cap = n }) (parse_int v));
  "atms-inner-set-cap", Startup, (fun t v ->
    Result.map (fun n -> { t with atms_inner_set_cap = n }) (parse_int v));
  "atms-focus-cap", Startup, (fun t v ->
    Result.map (fun n -> { t with atms_focus_cap = n }) (parse_int v));
  "atms-mem-warn-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with atms_mem_warn_bytes = n }) (parse_bytes v));
  "atms-mem-hard-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with atms_mem_hard_bytes = n }) (parse_bytes v));
  "atms-context-belief-cap", Runtime, (fun t v ->
    Result.map (fun n -> { t with atms_context_belief_cap = n }) (parse_int v));
  "atms-consequents-cache-max-mb", Runtime, (fun t v ->
    Result.map (fun n -> { t with atms_consequents_cache_max_bytes = n }) (parse_bytes v));
  "atms-consequents-eviction-batch", Runtime, (fun t v ->
    Result.map (fun n -> { t with atms_consequents_eviction_batch = n }) (parse_int v));
  "atms-consequents-decay-period", Runtime, (fun t v ->
    Result.map (fun n -> { t with atms_consequents_decay_period_sec = n })
      (parse_seconds v));
  "atms-atomic-buffer-bytes", Startup, (fun t v ->
    Result.map (fun n -> { t with atms_atomic_buffer_bytes = n }) (parse_bytes v));
  (* §12 HNSW knobs. *)
  "hnsw-mem-warn-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with hnsw_mem_warn_bytes = n }) (parse_bytes v));
  "hnsw-mem-hard-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with hnsw_mem_hard_bytes = n }) (parse_bytes v));
  "hnsw-build-parallelism", Startup, (fun t v ->
    Result.map (fun n -> { t with hnsw_build_parallelism = n }) (parse_int v));
  "hnsw-checkpoint-interval", Runtime, (fun t v ->
    Result.map (fun n -> { t with hnsw_checkpoint_interval = n }) (parse_int v));
  "hnsw-m", Startup, (fun t v ->
    Result.map (fun n -> { t with hnsw_m = n }) (parse_int v));
  "hnsw-ef-construction", Startup, (fun t v ->
    Result.map (fun n -> { t with hnsw_ef_construction = n }) (parse_int v));
  "hnsw-ef-search", Runtime, (fun t v ->
    Result.map (fun n -> { t with hnsw_ef_search = n }) (parse_int v));
  (* §15.3 / §7.4 commit. *)
  "commit-deferred-await-ms", Runtime, (fun t v ->
    Result.map (fun n -> { t with commit_deferred_await_ms = n }) (parse_int v));
  (* §19.2 holds_now. *)
  "holds-now-classify-fence-ms", Runtime, (fun t v ->
    Result.map (fun n -> { t with holds_now_classify_fence_ms = n }) (parse_int v));
  "strict-classify-consistency", Runtime, (fun t v ->
    Result.map (fun b -> { t with strict_classify_consistency = b }) (parse_bool v));
  (* §22.5 forget. *)
  "forget-cron-period", Runtime, (fun t v ->
    Result.map (fun n -> { t with forget_cron_period_sec = n }) (parse_seconds v));
  "forget-batch-size", Runtime, (fun t v ->
    Result.map (fun n -> { t with forget_batch_size = n }) (parse_int v));
  "forget-soft-cap", Runtime, (fun t v ->
    Result.map (fun n -> { t with forget_soft_cap = n }) (parse_int v));
  "no-forget-sweep", Startup, (fun t v ->
    Result.map (fun b -> { t with no_forget_sweep = b }) (parse_bool v));
  (* §11.5 entity. *)
  "entity-resolve-context-bytes", Runtime, (fun t v ->
    Result.map (fun n -> { t with entity_resolve_context_bytes = n }) (parse_bytes v));
  (* §3.4 / §7.3.1. *)
  "snapshot-key-path", Startup, (fun t v ->
    Ok { t with snapshot_key_path = v });
  "ignore-hardware-checks", Startup, (fun t v ->
    Result.map (fun b -> { t with ignore_hardware_checks = b }) (parse_bool v));
  (* §20.2 AMR sidecar. *)
  "amr-parse-timeout", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_parse_timeout_sec = n }) (parse_seconds v));
  "amr-max-output-bytes", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_max_output_bytes = n }) (parse_bytes v));
  "amr-max-recursion-depth", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_max_recursion_depth = n }) (parse_int v));
  "amr-batch-size", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_batch_size = n }) (parse_int v));
  "amr-circuit-cooldown", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_circuit_cooldown_sec = n }) (parse_seconds v));
  "amr-workers", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_workers = n }) (parse_int v));
  "amr-ping-interval", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_ping_interval_sec = n }) (parse_seconds v));
  "amr-max-restarts-per-hour", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_max_restarts_per_hour = n }) (parse_int v));
  "amr-oom-cooldown", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_oom_cooldown_sec = n }) (parse_seconds v));
  "amr-oom-window", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_oom_window_sec = n }) (parse_seconds v));
  "amr-boot-warmup-timeout", Startup, (fun t v ->
    Result.map (fun n -> { t with amr_boot_warmup_timeout_sec = n }) (parse_seconds v));
  "amr-skip-boot-check", Startup, (fun t v ->
    Result.map (fun b -> { t with amr_skip_boot_check = b }) (parse_bool v));
  (* §5.3 sync mode (enum). *)
  "sync", Startup, (fun t v ->
    match v with
    | "never" | "batch" | "always" -> Ok { t with sync_mode = v }
    | _ -> Error (Printf.sprintf
                    "sync: expected one of {never,batch,always}, got %S" v));
]

let getters : (string * (t -> string)) list = [
  "workers",                       (fun t -> string_of_int t.workers);
  "lmdb-map-size",                 (fun t -> Int64.to_string t.lmdb_map_size_gib);
  "lmdb-freelist-warn-pages",      (fun t -> string_of_int t.lmdb_freelist_warn_pages);
  "log-recovery-scan-bytes",       (fun t -> string_of_int t.log_recovery_scan_bytes);
  "audit-retention-days",          (fun t -> string_of_int t.audit_retention_days);
  "audit-prune-batch-size",        (fun t -> string_of_int t.audit_prune_batch_size);
  "audit-prune-interval",          (fun t -> string_of_int t.audit_prune_interval_sec);
  "rpc-max-message-bytes",         (fun t -> string_of_int t.rpc_max_message_bytes);
  "rpc-response-buffer-bytes",     (fun t -> string_of_int t.rpc_response_buffer_bytes);
  "rpc-slow-client-block-ms",      (fun t -> string_of_int t.rpc_slow_client_block_ms);
  "writer-queue-warn-threshold",   (fun t -> string_of_int t.writer_queue_warn_threshold);
  "writer-queue-warn-bytes",       (fun t -> string_of_int t.writer_queue_warn_bytes);
  "writer-queue-soft-cap",         (fun t -> string_of_int t.writer_queue_soft_cap);
  "writer-queue-soft-bytes",       (fun t -> string_of_int t.writer_queue_soft_bytes);
  "writer-queue-hard-cap",         (fun t -> string_of_int t.writer_queue_hard_cap);
  "writer-queue-hard-bytes",       (fun t -> string_of_int t.writer_queue_hard_bytes);
  "writer-fairness-reserved-pct",  (fun t -> string_of_int t.writer_fairness_reserved_pct);
  "metrics-listen",                (fun t -> t.metrics_listen);
  "metrics-max-label-cardinality", (fun t -> string_of_int t.metrics_max_label_cardinality);
  "tracing-otlp-endpoint",         (fun t -> t.tracing_otlp_endpoint);
  "tracing-sample-pct",            (fun t -> string_of_int t.tracing_sample_pct);
  "atms-candidate-cap",            (fun t -> string_of_int t.atms_candidate_cap);
  "atms-inner-set-cap",            (fun t -> string_of_int t.atms_inner_set_cap);
  "atms-focus-cap",                (fun t -> string_of_int t.atms_focus_cap);
  "atms-mem-warn-bytes",           (fun t -> string_of_int t.atms_mem_warn_bytes);
  "atms-mem-hard-bytes",           (fun t -> string_of_int t.atms_mem_hard_bytes);
  "atms-context-belief-cap",       (fun t -> string_of_int t.atms_context_belief_cap);
  "atms-consequents-cache-max-mb", (fun t -> string_of_int t.atms_consequents_cache_max_bytes);
  "atms-consequents-eviction-batch", (fun t -> string_of_int t.atms_consequents_eviction_batch);
  "atms-consequents-decay-period", (fun t -> string_of_int t.atms_consequents_decay_period_sec);
  "atms-atomic-buffer-bytes",      (fun t -> string_of_int t.atms_atomic_buffer_bytes);
  "hnsw-mem-warn-bytes",           (fun t -> string_of_int t.hnsw_mem_warn_bytes);
  "hnsw-mem-hard-bytes",           (fun t -> string_of_int t.hnsw_mem_hard_bytes);
  "hnsw-build-parallelism",        (fun t -> string_of_int t.hnsw_build_parallelism);
  "hnsw-checkpoint-interval",      (fun t -> string_of_int t.hnsw_checkpoint_interval);
  "hnsw-m",                        (fun t -> string_of_int t.hnsw_m);
  "hnsw-ef-construction",          (fun t -> string_of_int t.hnsw_ef_construction);
  "hnsw-ef-search",                (fun t -> string_of_int t.hnsw_ef_search);
  "commit-deferred-await-ms",      (fun t -> string_of_int t.commit_deferred_await_ms);
  "holds-now-classify-fence-ms",   (fun t -> string_of_int t.holds_now_classify_fence_ms);
  "strict-classify-consistency",   (fun t -> string_of_bool t.strict_classify_consistency);
  "forget-cron-period",            (fun t -> string_of_int t.forget_cron_period_sec);
  "forget-batch-size",             (fun t -> string_of_int t.forget_batch_size);
  "forget-soft-cap",               (fun t -> string_of_int t.forget_soft_cap);
  "no-forget-sweep",               (fun t -> string_of_bool t.no_forget_sweep);
  "entity-resolve-context-bytes",  (fun t -> string_of_int t.entity_resolve_context_bytes);
  "snapshot-key-path",             (fun t -> t.snapshot_key_path);
  "ignore-hardware-checks",        (fun t -> string_of_bool t.ignore_hardware_checks);
  "amr-parse-timeout",             (fun t -> string_of_int t.amr_parse_timeout_sec);
  "amr-max-output-bytes",          (fun t -> string_of_int t.amr_max_output_bytes);
  "amr-max-recursion-depth",       (fun t -> string_of_int t.amr_max_recursion_depth);
  "amr-batch-size",                (fun t -> string_of_int t.amr_batch_size);
  "amr-circuit-cooldown",          (fun t -> string_of_int t.amr_circuit_cooldown_sec);
  "amr-workers",                   (fun t -> string_of_int t.amr_workers);
  "amr-ping-interval",             (fun t -> string_of_int t.amr_ping_interval_sec);
  "amr-max-restarts-per-hour",     (fun t -> string_of_int t.amr_max_restarts_per_hour);
  "amr-oom-cooldown",              (fun t -> string_of_int t.amr_oom_cooldown_sec);
  "amr-oom-window",                (fun t -> string_of_int t.amr_oom_window_sec);
  "amr-boot-warmup-timeout",       (fun t -> string_of_int t.amr_boot_warmup_timeout_sec);
  "amr-skip-boot-check",           (fun t -> string_of_bool t.amr_skip_boot_check);
  "sync",                          (fun t -> t.sync_mode);
]

let lookup_setter key : (mutability * setter, string) result =
  match List.find_opt (fun (k, _, _) -> k = key) setters with
  | Some (_, m, s) -> Ok (m, s)
  | None -> Error (Printf.sprintf "unknown config key: %s" key)

let set_runtime t ~key ~value =
  match lookup_setter key with
  | Error e -> Error e
  | Ok (Compile_time, _) ->
      Error (Printf.sprintf "%s is compile-time only" key)
  | Ok (Startup, _) ->
      Error (Printf.sprintf
        "%s is startup-only; restart with --%s=<value>" key key)
  | Ok (Runtime, set) -> set t value

(* CLI parser: walks pairs ["--key"; "value"; ...].  Strict: any token
   not starting with [--] is an error.  Equals form ["--key=value"]
   also accepted. *)
let of_args (args : string list) : (t, string) result =
  let rec loop t = function
    | [] -> Ok t
    | a :: rest when String.length a > 2 && String.sub a 0 2 = "--" ->
        let key, value, rest' =
          match String.index_opt a '=' with
          | Some i ->
              String.sub a 2 (i - 2), String.sub a (i + 1) (String.length a - i - 1), rest
          | None ->
              (match rest with
               | v :: r' -> String.sub a 2 (String.length a - 2), v, r'
               | [] -> "", "", [])
        in
        if key = "" then
          Error (Printf.sprintf "missing value for %s" a)
        else
          (match lookup_setter key with
           | Error e -> Error e
           | Ok (_, set) ->
               (match set t value with
                | Error e -> Error (Printf.sprintf "--%s: %s" key e)
                | Ok t' -> loop t' rest'))
    | other :: _ ->
        Error (Printf.sprintf "expected --flag, got %S" other)
  in
  loop default args

let show (t : t) : (string * string * mutability) list =
  List.map (fun (key, getter) ->
    let mutability =
      match List.find_opt (fun (k, _, _) -> k = key) setters with
      | Some (_, m, _) -> m
      | None -> Startup
    in
    key, getter t, mutability) getters

(* {1 Accessors.} *)

let workers t                  = t.workers
let lmdb_map_size_gib t        = t.lmdb_map_size_gib
let lmdb_freelist_warn_pages t = t.lmdb_freelist_warn_pages
let log_recovery_scan_bytes t  = t.log_recovery_scan_bytes
let audit_retention_days t     = t.audit_retention_days
let audit_prune_batch_size t   = t.audit_prune_batch_size
let audit_prune_interval_sec t = t.audit_prune_interval_sec
let rpc_max_message_bytes t    = t.rpc_max_message_bytes
let rpc_response_buffer_bytes t = t.rpc_response_buffer_bytes
let rpc_slow_client_block_ms t = t.rpc_slow_client_block_ms
let writer_queue_warn_threshold t = t.writer_queue_warn_threshold
let writer_queue_warn_bytes t  = t.writer_queue_warn_bytes
let writer_queue_soft_cap t    = t.writer_queue_soft_cap
let writer_queue_soft_bytes t  = t.writer_queue_soft_bytes
let writer_queue_hard_cap t    = t.writer_queue_hard_cap
let writer_queue_hard_bytes t  = t.writer_queue_hard_bytes
let writer_fairness_reserved_pct t = t.writer_fairness_reserved_pct
let metrics_listen t           = t.metrics_listen
let metrics_max_label_cardinality t = t.metrics_max_label_cardinality
let tracing_otlp_endpoint t    = t.tracing_otlp_endpoint
let tracing_sample_pct t       = t.tracing_sample_pct
let atms_candidate_cap t       = t.atms_candidate_cap
let atms_inner_set_cap t       = t.atms_inner_set_cap
let atms_focus_cap t           = t.atms_focus_cap
let atms_mem_warn_bytes t      = t.atms_mem_warn_bytes
let atms_mem_hard_bytes t      = t.atms_mem_hard_bytes
let atms_context_belief_cap t  = t.atms_context_belief_cap
let atms_consequents_cache_max_bytes t = t.atms_consequents_cache_max_bytes
let atms_consequents_eviction_batch t  = t.atms_consequents_eviction_batch
let atms_consequents_decay_period_sec t = t.atms_consequents_decay_period_sec
let atms_atomic_buffer_bytes t = t.atms_atomic_buffer_bytes
let hnsw_mem_warn_bytes t      = t.hnsw_mem_warn_bytes
let hnsw_mem_hard_bytes t      = t.hnsw_mem_hard_bytes
let hnsw_build_parallelism t   = t.hnsw_build_parallelism
let hnsw_checkpoint_interval t = t.hnsw_checkpoint_interval
let hnsw_m t                   = t.hnsw_m
let hnsw_ef_construction t     = t.hnsw_ef_construction
let hnsw_ef_search t           = t.hnsw_ef_search
let commit_deferred_await_ms t = t.commit_deferred_await_ms
let holds_now_classify_fence_ms t = t.holds_now_classify_fence_ms
let strict_classify_consistency t = t.strict_classify_consistency
let forget_cron_period_sec t   = t.forget_cron_period_sec
let forget_batch_size t        = t.forget_batch_size
let forget_soft_cap t          = t.forget_soft_cap
let no_forget_sweep t          = t.no_forget_sweep
let entity_resolve_context_bytes t = t.entity_resolve_context_bytes
let snapshot_key_path t        = t.snapshot_key_path
let ignore_hardware_checks t   = t.ignore_hardware_checks
let amr_parse_timeout_sec t    = t.amr_parse_timeout_sec
let amr_max_output_bytes t     = t.amr_max_output_bytes
let amr_max_recursion_depth t  = t.amr_max_recursion_depth
let amr_batch_size t           = t.amr_batch_size
let amr_circuit_cooldown_sec t = t.amr_circuit_cooldown_sec
let amr_workers t              = t.amr_workers
let amr_ping_interval_sec t    = t.amr_ping_interval_sec
let amr_max_restarts_per_hour t = t.amr_max_restarts_per_hour
let amr_oom_cooldown_sec t     = t.amr_oom_cooldown_sec
let amr_oom_window_sec t       = t.amr_oom_window_sec
let amr_boot_warmup_timeout_sec t = t.amr_boot_warmup_timeout_sec
let amr_skip_boot_check t      = t.amr_skip_boot_check
let sync_mode t                = t.sync_mode
