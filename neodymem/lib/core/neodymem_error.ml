(* §16.4: unified error type.  Closed variant; lives in `core` with
   no upstream module deps so every layer can construct one. *)

type refinement_component = Refinement.refinement_component

type skill_panic_kind =
  [ `Failwith | `Assert_failure | `Match_failure
  | `Stack_overflow | `Out_of_memory | `Division_by_zero
  | `Other ]

type atomic_rollback_cause =
  [ `Candidate_cap_inner | `Atms_memory_inner
  | `Nogood_inner | `Belief_cap_inner | `Other ]

type default_fire_reason =
  [ `Prereq_unmet | `Justification_inconsistent | `Ctx_demoted
  | `Belief_cap | `Atms_memory_exhausted
  | `Episode_not_open | `Entity_brand_changed
  | `Candidate_cap | `Nogood
  | `Atomic_rollback of atomic_rollback_cause ]

type type_error_detail =
  [ `Refinement_subtype_failed
  | `Free_variable
  | `Stale_brand
  | `Effect_widened
  | `Pattern_mismatch
  | `Other of string ]

type type_error = {
  slot      : string;
  expected  : string;
  actual    : string;
  detail    : type_error_detail;
}

type skill_panic = { kind: skill_panic_kind; detail: string }

type skill_error_reason =
  | SE_panic of skill_panic
  | SE_audit_emit of string
  | SE_reducer_typed_err of string

type t =
  (* Extraction *)
  | Extraction_failed       of { reason: string }
  | Extraction_oversize     of { observed_bytes: int; cap: int }
  | Extraction_timeout      of { ms: int }
  | Extraction_invalid_schema of { detail: string }
  (* Skill / refinement *)
  | Refinement_violation    of { slot: string;
                                 component: refinement_component;
                                 sub: string;
                                 sup: string }
  | Skill_error             of { skill_id: Id.skill_id;
                                 reason: skill_error_reason }
  | Skill_parse_error       of { reason: string }
  | Skill_invocation_blocked_by_taint of { sink: Refinement.sink_position;
                                            lineage: Refinement.taint_lineage }
  (* Procedural / MOP *)
  | Type_error              of type_error
  (* Resolution *)
  | Resolve_ambiguous       of { candidates: Id.entity_id list }
  | Embedding_service_unreachable of { url: string; detail: string }
  (* IDs / generic *)
  | Unknown_context_id      of { cid: Id.context_id }
  | Unknown_memory_id       of { mid: Id.memory_id }
  | Unknown_skill_id        of { sid: Id.skill_id }
  | Context_demoted         of { cid: Id.context_id; demoted_at: Time.t }
  (* Storage *)
  | Storage_commit_indeterminate of { operation_id: string; detail: string }
  | Storage_unavailable of { detail: string }
  | Index_corrupt           of { dbi: string; detail: string }
  | Replay_aborted          of { kind: string; offset: int64 }
  | Snapshot_signature_invalid of { detail: string }
  | Log_corrupt_unrecoverable of { offset: int64; detail: string }
  (* ATMS *)
  | Atms_candidate_cap      of { product: int; cap: int }
  | Context_belief_cap      of { cid: Id.context_id; cap: int }
  | Atms_memory_exhausted   of { bytes: int64; cap: int64 }
  | Atms_aid_exhausted      of { aid: int }
  (* Defaults *)
  | Default_fire_failure    of { def_id: Atms_types.default_id;
                                 reason: default_fire_reason }
  (* Hypo *)
  | Commit_conflict         of { detail: string }
  | Commit_conflict_changed of { detail: string }
  | Commit_below_strong_threshold of { aid: int; observed: float }
  | Commit_consequent_fan_out of { aid: int; consequents: int; cap: int }
  | Commit_brand_reattestation_failed of { detail: string }
  | Commit_belief_cap_would_exceed of { cid: Id.context_id;
                                         post_count: int; cap: int }
  | Commit_deferred_retract_in_flight of { aid: int }
  | Commit_conflict_changed_v of { detail: string }
  (* Back-pressure *)
  | Backpressure_writer_full of { depth: int; cap: int }
  | Backpressure_byte_budget of { bytes: int64; cap: int64 }
  (* Wire *)
  | Wire_version_mismatch   of { client_min: int; client_max: int;
                                 server_min: int; server_max: int }
  | Wire_method_unknown     of { method_: string; supported: string list }
  | Wire_message_too_large  of { observed_bytes: int; cap: int }

let to_string = function
  | Extraction_failed { reason } -> "extraction_failed: " ^ reason
  | Extraction_oversize _ -> "extraction_oversize"
  | Extraction_timeout _ -> "extraction_timeout"
  | Extraction_invalid_schema _ -> "extraction_invalid_schema"
  | Refinement_violation _ -> "refinement_violation"
  | Skill_error _ -> "skill_error"
  | Skill_parse_error _ -> "skill_parse_error"
  | Skill_invocation_blocked_by_taint _ -> "skill_invocation_blocked_by_taint"
  | Type_error _ -> "type_error"
  | Resolve_ambiguous _ -> "resolve_ambiguous"
  | Embedding_service_unreachable _ -> "embedding_service_unreachable"
  | Unknown_context_id _ -> "unknown_context_id"
  | Unknown_memory_id _ -> "unknown_memory_id"
  | Unknown_skill_id _ -> "unknown_skill_id"
  | Context_demoted _ -> "context_demoted"
  | Storage_commit_indeterminate _ -> "storage_commit_indeterminate"
  | Storage_unavailable _ -> "storage_unavailable"
  | Index_corrupt _ -> "index_corrupt"
  | Replay_aborted _ -> "replay_aborted"
  | Snapshot_signature_invalid _ -> "snapshot_signature_invalid"
  | Log_corrupt_unrecoverable _ -> "log_corrupt_unrecoverable"
  | Atms_candidate_cap _ -> "atms_candidate_cap"
  | Context_belief_cap _ -> "context_belief_cap"
  | Atms_memory_exhausted _ -> "atms_memory_exhausted"
  | Atms_aid_exhausted _ -> "atms_aid_exhausted"
  | Default_fire_failure _ -> "default_fire_failure"
  | Commit_conflict _ -> "commit_conflict"
  | Commit_conflict_changed _ -> "commit_conflict_changed"
  | Commit_below_strong_threshold _ -> "commit_below_strong_threshold"
  | Commit_consequent_fan_out _ -> "commit_consequent_fan_out"
  | Commit_brand_reattestation_failed _ -> "commit_brand_reattestation_failed"
  | Commit_belief_cap_would_exceed _ -> "commit_belief_cap_would_exceed"
  | Commit_deferred_retract_in_flight _ -> "commit_deferred_retract_in_flight"
  | Commit_conflict_changed_v _ -> "commit_conflict_changed_v"
  | Backpressure_writer_full _ -> "backpressure_writer_full"
  | Backpressure_byte_budget _ -> "backpressure_byte_budget"
  | Wire_version_mismatch _ -> "wire_version_mismatch"
  | Wire_method_unknown _ -> "wire_method_unknown"
  | Wire_message_too_large _ -> "wire_message_too_large"

(* §16.4 JSON-RPC error-code mapping.  Closed and stable across v1.
   The (code, message) pair lands directly in the JSON-RPC error
   envelope; the [data] field carries the structured constructor
   payload (encoded by [Wire.error_to_yojson]). *)
let to_jsonrpc_code = function
  | Extraction_failed _              -> -32100, "extraction_failed"
  | Extraction_oversize _            -> -32101, "extraction_oversize"
  | Extraction_timeout _             -> -32102, "extraction_timeout"
  | Extraction_invalid_schema _      -> -32103, "extraction_invalid_schema"
  | Refinement_violation _           -> -32200, "refinement_violation"
  | Skill_error _                    -> -32201, "skill_error"
  | Skill_parse_error _              -> -32202, "skill_parse_error"
  | Skill_invocation_blocked_by_taint _
                                     -> -32203, "skill_invocation_blocked_by_taint"
  | Type_error _                     -> -32210, "type_error"
  | Resolve_ambiguous _              -> -32300, "resolve_ambiguous"
  | Embedding_service_unreachable _  -> -32301, "embedding_service_unreachable"
  | Unknown_context_id _             -> -32310, "unknown_context_id"
  | Unknown_memory_id _              -> -32311, "unknown_memory_id"
  | Unknown_skill_id _               -> -32312, "unknown_skill_id"
  | Context_demoted _                -> -32313, "context_demoted"
  | Storage_commit_indeterminate _   -> -32404, "storage_commit_indeterminate"
  | Storage_unavailable _            -> -32405, "storage_unavailable"
  | Index_corrupt _                  -> -32400, "index_corrupt"
  | Replay_aborted _                 -> -32401, "replay_aborted"
  | Snapshot_signature_invalid _     -> -32402, "snapshot_signature_invalid"
  | Log_corrupt_unrecoverable _      -> -32403, "log_corrupt_unrecoverable"
  | Atms_candidate_cap _             -> -32500, "atms_candidate_cap"
  | Context_belief_cap _             -> -32501, "context_belief_cap"
  | Atms_memory_exhausted _          -> -32502, "atms_memory_exhausted"
  | Atms_aid_exhausted _             -> -32503, "atms_aid_exhausted"
  | Default_fire_failure _           -> -32550, "default_fire_failure"
  | Commit_conflict _                -> -32600, "commit_conflict"
  | Commit_below_strong_threshold _  -> -32601, "commit_below_strong_threshold"
  | Commit_consequent_fan_out _      -> -32602, "commit_consequent_fan_out"
  | Commit_conflict_changed _        -> -32603, "commit_conflict_changed"
  | Commit_brand_reattestation_failed _
                                     -> -32604, "commit_brand_reattestation_failed"
  | Commit_belief_cap_would_exceed _ -> -32605, "commit_belief_cap_would_exceed"
  | Commit_deferred_retract_in_flight _
                                     -> -32606, "commit_deferred_retract_in_flight"
  | Commit_conflict_changed_v _      -> -32607, "commit_conflict_changed_v"
  | Backpressure_writer_full _       -> -32099, "backpressure_writer_full"
  | Backpressure_byte_budget _       -> -32098, "backpressure_byte_budget"
  | Wire_version_mismatch _          -> -32800, "wire_version_mismatch"
  | Wire_method_unknown _            -> -32801, "wire_method_unknown"
  | Wire_message_too_large _         -> -32802, "wire_message_too_large"

(* Reverse map.  Returns [None] for a code not in the table; the
   caller (typically a JSON-RPC client decoder) translates that into
   a synthetic [Wire_method_unknown] or surfaces the raw code.  We
   construct skeletal payloads where the structured fields aren't
   recoverable from (code, message) alone; the wire shim re-hydrates
   from the [data] field per §16.4. *)
let of_jsonrpc_code (code : int) (_msg : string) : t option =
  match code with
  | -32100 -> Some (Extraction_failed { reason = "" })
  | -32101 -> Some (Extraction_oversize { observed_bytes = 0; cap = 0 })
  | -32102 -> Some (Extraction_timeout { ms = 0 })
  | -32103 -> Some (Extraction_invalid_schema { detail = "" })
  | -32200 -> None  (* requires structured component/sub/sup; use [data] *)
  | -32201 -> None  (* requires skill_id + reason; use [data] *)
  | -32202 -> Some (Skill_parse_error { reason = "" })
  | -32203 -> None
  | -32210 -> None
  | -32300 -> Some (Resolve_ambiguous { candidates = [] })
  | -32301 -> Some (Embedding_service_unreachable { url = ""; detail = "" })
  | -32310 -> Some (Unknown_context_id { cid = "" })
  | -32311 -> Some (Unknown_memory_id { mid = "" })
  | -32312 -> Some (Unknown_skill_id { sid = "" })
  | -32313 -> None  (* requires Time.t; use [data] *)
  | -32404 -> Some (Storage_commit_indeterminate { operation_id = ""; detail = "" })
  | -32405 -> Some (Storage_unavailable { detail = "" })
  | -32400 -> Some (Index_corrupt { dbi = ""; detail = "" })
  | -32401 -> Some (Replay_aborted { kind = ""; offset = 0L })
  | -32402 -> Some (Snapshot_signature_invalid { detail = "" })
  | -32403 -> Some (Log_corrupt_unrecoverable { offset = 0L; detail = "" })
  | -32500 -> Some (Atms_candidate_cap { product = 0; cap = 0 })
  | -32501 -> Some (Context_belief_cap { cid = ""; cap = 0 })
  | -32502 -> Some (Atms_memory_exhausted { bytes = 0L; cap = 0L })
  | -32503 -> Some (Atms_aid_exhausted { aid = 0 })
  | -32550 -> None
  | -32600 -> Some (Commit_conflict { detail = "" })
  | -32601 -> Some (Commit_below_strong_threshold { aid = 0; observed = 0.0 })
  | -32602 -> Some (Commit_consequent_fan_out
                      { aid = 0; consequents = 0; cap = 0 })
  | -32603 -> Some (Commit_conflict_changed { detail = "" })
  | -32604 -> Some (Commit_brand_reattestation_failed { detail = "" })
  | -32605 -> Some (Commit_belief_cap_would_exceed
                      { cid = ""; post_count = 0; cap = 0 })
  | -32606 -> Some (Commit_deferred_retract_in_flight { aid = 0 })
  | -32607 -> Some (Commit_conflict_changed_v { detail = "" })
  | -32099 -> Some (Backpressure_writer_full { depth = 0; cap = 0 })
  | -32098 -> Some (Backpressure_byte_budget { bytes = 0L; cap = 0L })
  | -32800 -> Some (Wire_version_mismatch
                      { client_min = 0; client_max = 0;
                        server_min = 0; server_max = 0 })
  | -32801 -> Some (Wire_method_unknown { method_ = ""; supported = [] })
  | -32802 -> Some (Wire_message_too_large { observed_bytes = 0; cap = 0 })
  | _ -> None
