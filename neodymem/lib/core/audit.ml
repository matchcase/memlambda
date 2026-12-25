(* §5.1 / §21.6: Audit events.  Closed Sexp-typed payload per
   §5.1 / §21.6 audit kind registry.  [core] does NOT depend on
   yojson; the api layer provides Audit_json.of_event. *)

type event = {
  t              : Time.t;
  kind           : string;
  fields         : (string * Sexplib0.Sexp.t) list;
  schema_version : int;
} [@@deriving sexp]

(* Bin_prot derivation for [Sexplib0.Sexp.t] requires the user to
   either bring in [bin_prot]'s sexp adapter or define manually.  The
   store layer wants a typed [L_audit] payload (per spec NEODYMEM.md:1239)
   so we expose a sister [event_serializable] whose [fields] subterm is
   pre-rendered via [Marshal] (matching [Skill.serializable]'s precedent
   for [fluent_pattern], where Marshal travels only between the
   to_serializable and of_serializable endpoints inside one substrate
   process or one log file; see [Skill.fp_to_bytes]).  The original
   [event] retains its sexp-only derivation for the audit-emission
   paths that don't cross the persistence boundary.

   Replay-time check per spec NEODYMEM.md:1339: L_audit is pass-through
   beyond schema; the substrate validates the bin_io decode succeeds
   and leaves the inner sexp re-parse to higher layers (api/log
   exporters). *)

type event_serializable = {
  t_s              : Time.t;
  kind_s           : string;
  fields_bytes     : string;          (* Marshal of [(string * Sexp.t) list] *)
  schema_version_s : int;
} [@@deriving bin_io, sexp]

let make ?(schema_version=1) ~kind ~fields () =
  { t = Time.now (); kind; fields; schema_version }

let event_to_serializable (e : event) : event_serializable = {
  t_s              = e.t;
  kind_s           = e.kind;
  fields_bytes     = Bytes.to_string (Marshal.to_bytes e.fields []);
  schema_version_s = e.schema_version;
}

let event_of_serializable (s : event_serializable)
  : (event, string) result =
  try
    let fields : (string * Sexplib0.Sexp.t) list =
      Marshal.from_string s.fields_bytes 0
    in
    Ok { t              = s.t_s;
         kind           = s.kind_s;
         fields;
         schema_version = s.schema_version_s }
  with exn ->
    Error ("audit: fields unmarshal failed: " ^ Printexc.to_string exn)

(* §21.6 closed audit-kind registry: a string-list literal copy of the
   table.  CI gate `tool/check_audit_kinds.sh` greps lib/ for
   `L_audit { kind = "..."` references and rejects values not in this
   list. *)
let v1_kinds = [
  "default_fired";
  "default_skipped_inconsistent_after_prior_firing";
  "entity_ambiguous";
  "entity_resolve_judge";
  "world_demoted";
  "commit";
  "commit_source_rewrite";
  "atms_label_oversize";
  "atms_candidate_cap";
  "atms_memory_pressure";
  "atms_aid_space_low";
  "replay_brand_violation";
  "forget_noop";
  "forget_noop_rate_limited";
  "writer_queue_full";
  "writer_queue_depth_warn";
  "cold_budget_exceeded";
  "amrbart_running_on_cpu";
  "amr_oversize";
  "amr_throughput_hint";
  "amr_supervisor_circuit_open";
  "amrbart_boot_unwarm_exit";
  "hnsw_growth_paused";
  "hnsw_build_progress";
  "hnsw_degraded";
  "hnsw_rebuild_io_bound";
  "context_belief_cap";
  "recall_low_selectivity";
  "recall_cold_paged_in";
  "recall_embedding_failed";
  "brand_reattestation";
  "remember";
  "remember_derived";
  "extracted";
  "forget";
  "retract";
  "commit_deferred";
  "audit_pruned";
  "audit_prune_progress";
  "lmdb_freelist_warn";
  "log_tail_recovered";
  "rpc_slow_client_disconnect";
  "rpc_slow_client_blocked";
  "tbox_extended";
  "snapshot_signature_invalid";
  "atms_consequents_eviction";
  "atms_atomic_rollback";
  "atms_atomic_rollback_failed";
  "atms_real_warn_rate_limited";
  "nogood_match";
  "metrics_label_cardinality_capped";
  "commit_consequent_cumulative_warn";
  "holds_now_classify_pending";
]

let is_known_kind k = List.mem k v1_kinds
