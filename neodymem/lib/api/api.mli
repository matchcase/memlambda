(** §16.1: Public OCaml API for Neodymem.

    The [t] handle bundles every substrate subsystem (Store / Atms /
    Ec / Entity / Episode / Skill_registry / optional AMR sidecar)
    plus the in-process bookkeeping tables ([memory_table] for the
    public memory_id ↔ aid bridge, [forget_buckets] for the I-API-1
    audit rate-limit, [derivation_table] for cross-belief premise
    tracking).

    The record is exposed to callers so that test code and host
    integrations that bypass this layer (e.g., the wire shim) can
    reach engine state, but consumers should prefer the documented
    entry points; internal helpers ([bucket_step], [emit_audit],
    [hour_bucket_of], [conflict_key], etc.) are NOT exported through
    this signature. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_entity
open Neodymem_hypo
open Neodymem_skill
open Neodymem_procedural
open Neodymem_store
open Neodymem_extract

(** {1 I-T10-1 length caps.}  Public so tests can assert. *)

val recall_max_k       : int
val expand_max_budget  : int

(** {1 Internal record types.}

    These are exposed because in-process integration code (and the
    test suite) reads [memory_table] / [audit_log] directly.  Host
    callers should treat the layout as observable but not stable. *)

type memory_record = {
  aid           : Atms_types.assumption_id;
  introduced_at : Time.t;
}

type forget_noop_bucket = {
  mutable count : int;
  hour_ns       : int64;
}

type audit_entry = {
  kind   : string;
  fields : (string * string) list;
  at     : Time.t;
}

type derivation_record = {
  rule         : string;
  premise_mids : Id.memory_id list;
}

type t = {
  gate : Api_gate.t;
  mutable recovery_required : string option;
  mutable active_snapshots  : int;
  mutable close_state       : [ `Open | `Closing | `Closed ];
  drain_enabled             : bool ref;
  mutable drain_worker      : Atms_drain_worker.t option;
  store          : Store.t;
  atms           : Atms.t;
  ec             : Ec.t;
  entity         : Entity.t;
  episode        : Episode.t;
  skill_registry : Skill_registry.t;
  memory_table   : (Id.memory_id, memory_record) Hashtbl.t;
  ann            : Neodymem_retrieve.Ann.index;
  content_table  : (Id.memory_id, string) Hashtbl.t;
  forget_buckets : (Id.memory_id, forget_noop_bucket) Hashtbl.t;
  derivation_table : (Id.memory_id, derivation_record) Hashtbl.t;
  (* §16.1 retract: memory_id -> verbatim retract reason, so [why]
     can answer a retracted memory with the reason rather than
     [Unknown_memory_id].  Rebuilt on replay from [L_retract.reason]. *)
  retracted_table : (Id.memory_id, string) Hashtbl.t;
  mutable amr_driver : Amr_driver.t option;
  mutable bucket_step_calls : int;
  audit_log      : audit_entry list ref;
}

(** Serialize public API reads/publication and reject a handle requiring recovery.
    The callback may call API functions recursively on the same thread. *)
val with_live : t -> (unit -> ('a, Neodymem_error.t) result) ->
  ('a, Neodymem_error.t) result

(** Raised by non-Result snapshot/list helpers when the handle is fenced. *)
exception Recovery_required of string

(** Raised by any snapshot helper called after its [with_snapshot] closure
    has returned (the LMDB read txn is no longer valid). *)
exception Snapshot_expired of string

(** Tunables for the orphan-bucket sweep; exposed so tests and the
    M11 daemon supervisor can override them. *)
val bucket_sweep_stride     : int
val bucket_sweep_max_age_ns : int64

(** {1 Lifecycle.} *)

(** Open the substrate at [dir] using an LMDB map of [map_size_gib]
    gigabytes.  Returns [Index_corrupt] on storage open failure. *)
val create : dir:string -> map_size_gib:int64 -> (t, Neodymem_error.t) result

(** [create] with an explicit writer-queue back-pressure configuration.
    Production uses [Writer.default_config] (via [create]); tests shrink
    the hard caps to exercise the rejected-submit paths
    deterministically. *)
val create_with :
  writer_config:Writer.config -> dir:string -> map_size_gib:int64 ->
  (t, Neodymem_error.t) result

(** Close the substrate.  Idempotent at the LMDB level via
    [Store.close]. *)
val close  : t -> (unit, Neodymem_error.t) result

(** The Real context's id (substrate-wide constant). *)
val real_ctx : Id.context_id

(** {1 Audit log (for tests / host introspection).} *)

val audit_log_for_testing : t -> audit_entry list

(** §14.4 / I-BRAND-3: record one [brand_reattestation] audit row.
    Emitted by the wire layer for every brand string seen at a
    deserialization boundary, pass or fail.  [outcome] is one of
    [accepted], [rejected_unknown_brand], [rejected_hook_not_installed],
    [rejected_origin_disallowed]. *)
val emit_brand_reattestation_audit
  :  t
  -> origin:Brand_attestation.Internal.wire_origin
  -> brand:string
  -> outcome:string
  -> unit

(** {1 AMR sidecar attachment.}

    The daemon supervisor (M11) typically owns one persistent
    [Amr_driver.t] across the lifetime of the daemon and attaches
    it after [create].  When no driver is attached, [remember]
    returns [Extraction_failed]. *)

val attach_amr_driver  : t -> Amr_driver.t -> unit
val detach_amr_driver  : t -> unit
val amr_driver_attached : t -> bool

(** {1 Writing; remember / forget / retract.} *)

(** Utterance-form remember.  Routes through
    [Extract.extract_via_sidecar] using the attached driver,
    translates the resulting [event_or_fluent] to a [proposition],
    and feeds [remember_proposition].  Returns [Extraction_failed]
    if no driver is attached. *)
val remember
  :  t
  -> string
  -> ?type_hint:Top_ontology.concept
  -> unit
  -> (Id.memory_id, Neodymem_error.t) result

(** Structured-input remember.  Skips extraction; the caller
    supplies a parsed [proposition].  When [utterance] is supplied,
    the assumption's source is set to [Extraction { utterance;
    parser_confidence = confidence }]; otherwise it is
    [User_assertion]. *)
val remember_proposition
  :  t
  -> ?confidence:float
  -> ?utterance:string
  -> ?ctx:Id.context_id
  -> Neo_d.proposition
  -> (Id.memory_id, Neodymem_error.t) result

(** §4.7 / M10-A.3-followon: record a derivation. *)
val remember_derived
  :  t
  -> rule:string
  -> premise_mids:Id.memory_id list
  -> ?confidence:float
  -> ?ctx:Id.context_id
  -> Neo_d.proposition
  -> (Id.memory_id, Neodymem_error.t) result

(** §16.6 I-API-1.  Idempotent on absent + audit rate-limited. *)
val forget : t -> Id.memory_id -> (unit, Neodymem_error.t) result

(** §16.1 retract: same engine path as [forget] but always emits
    an audit row carrying [reason]; errors on unknown mid. *)
val retract :
  t -> Id.memory_id -> reason:string -> (unit, Neodymem_error.t) result

(** Drop hour-buckets older than [max_age_ns] from [now].  If a
    stale bucket still has [count > 1], its rate-limited summary
    is emitted to the audit log before reaping.  Returns the
    number of entries reaped. *)
val bucket_sweep_stale
  :  t
  -> ?now:Time.t
  -> ?max_age_ns:int64
  -> unit
  -> int

(** Diagnostic: number of [forget_buckets] entries currently held. *)
val forget_buckets_size : t -> int

(** {1 Explanation; why.} *)

module Context = Context

(** §16.1 [why mid].  Returns a [Justification.tree] (§4.7) carrying
    the assumption's source as a [J_assumption] node, or, if the
    derivation_table records this mid, a [J_derived { rule; premises }]
    tree expanding each premise recursively.  Real callers see
    Hypothetical-source descendants rewritten to [J_redacted_hypo]
    per I-WHY-1. *)
val why
  :  t
  -> Id.memory_id
  -> ?caller_ctx_kind:Neodymem_hypo.Context.kind
  -> unit
  -> (Justification.tree, Neodymem_error.t) result

(** Internal helper exposed for in-process callers (tests, host
    code) that need to construct an [Ec.t] event with the same
    fluent-pattern projection [remember_proposition] uses. *)
val fluent_pattern_of_neo_d_fluent : Neo_d.fluent -> Fluent_pattern.t

(** {1 Reading; truth.} *)

val holds_now
  :  t
  -> ?ctx:Id.context_id
  -> Fluent_pattern.t
  -> (Ec.value option, Neodymem_error.t) result

val valid_range
  :  t
  -> ?ctx:Id.context_id
  -> Fluent_pattern.t
  -> (Time.interval list, Neodymem_error.t) result

(** §16.1 [conflicts_with mid]: mids whose underlying assumptions
    are nogood-incident with [mid]'s.  Returns [Unknown_memory_id]
    if [mid] is not in [memory_table]. *)
val conflicts_with
  :  t
  -> Id.memory_id
  -> (Id.memory_id list, Neodymem_error.t) result

(** §16.1 [expand_conflicts]: BFS over the nogood graph from
    [seeds], capped at [budget] new mids visited.  Unknown seeds
    are silently skipped.  Seeds themselves are not included in
    the result. *)
val expand_conflicts
  :  t
  -> seeds:Id.memory_id list
  -> budget:int
  -> (Id.memory_id list, Neodymem_error.t) result

(** {1 Reading; retrieval.} *)

val recall
  :  t
  -> query:string
  -> k:int
  -> ((Id.belief_id * float) list, Neodymem_error.t) result

val expand
  :  t
  -> ?ctx:Id.context_id
  -> budget:int
  -> seeds:(Id.belief_id * float) list
  -> unit
  -> ((Id.belief_id * float) list, Neodymem_error.t) result

(** {1 Hypothetical reasoning.} *)

val assume
  :  t
  -> ?parent:Context.t
  -> ?confidence:float
  -> ?utterance:string
  -> Neo_d.proposition
  -> (Context.t, Neodymem_error.t) result

val holds_in
  :  t
  -> Context.t
  -> Fluent_pattern.t
  -> (Ec.value option, Neodymem_error.t) result

val would_conflict_on_commit
  :  t
  -> Context.t
  -> (Hypo.conflict list, Neodymem_error.t) result

val commit
  :  t
  -> Context.t
  -> on_conflict:[`Defer | `Fail | `Retract]
  -> (Hypo.commit_report, Neodymem_error.t) result

(** §15.3 / §16.1 atomic re-check + commit (closes the cross-RPC
    TOCTOU window per §14.3). *)
val commit_with_recheck
  :  t
  -> Context.t
  -> conflicts_observed:Hypo.conflict list
  -> on_conflict:[`Defer | `Fail | `Retract]
  -> (Hypo.commit_report, Neodymem_error.t) result

val diff : Context.t -> Context.t -> Hypo.context_diff

(** {1 Episode lifecycle.} *)

val begin_episode
  :  t
  -> name:string
  -> ?ctx:Id.context_id
  -> ?mop_inst:(Id.mop_id * Procedural.binding list)
  -> unit
  -> (Id.episode_id, Neodymem_error.t) result

val attach_episode_event
  :  t
  -> eid:Id.episode_id
  -> event_id:Id.event_id
  -> (unit, Neodymem_error.t) result

val end_episode
  :  t
  -> eid:Id.episode_id
  -> outcome:Procedural.outcome
  -> (Procedural.episode, Neodymem_error.t) result

val list_open_episodes : t -> Procedural.episode list
(** Episodes begun but not yet ended, oldest first, including episodes
    rehydrated from the log after a daemon restart, so a resuming agent
    can discover work its previous incarnation left interrupted. *)

(** {1 Skill invocation.} *)

val invoke_skill
  :  t
  -> skill:Skill.t
  -> args:Neo_d.value list
  -> slot_refinements:Refinement.t list
  -> slot_names:string list
  -> (Neo_d.value, Neodymem_error.t) result

(** {1 Snapshot.}

    §16.1 + §19.3: [Snapshot.t] is opaque.  Construct via
    [with_snapshot] and consume via the snapshot-scoped read entry
    points; LMDB-backed reads inside the closure share one MVCC
    version of the env via a [Lmdb.Txn.go Ro] held for the closure's
    duration.  In-memory reads ([holds_now], [recall]) take their
    consistency from the frozen [at] timestamp.

    The snapshot is valid ONLY inside the [with_snapshot] closure.  Every
    helper checks the handle's fence state and the snapshot lifetime;
    using an escaped snapshot raises [Snapshot_expired] (and a fenced
    handle raises [Recovery_required] from [entities_of_concept] or
    returns [Storage_unavailable] from the Result-returning helpers). *)

module Snapshot : sig
  type api_handle = t
  type t

  val with_snapshot :
    api_handle -> ?ctx:Id.context_id -> (t -> 'a) -> 'a

  val holds_now :
    t -> Fluent_pattern.t -> (Ec.value option, Neodymem_error.t) result

  val recall :
    t -> query:string -> k:int ->
    ((Id.belief_id * float) list, Neodymem_error.t) result

  (** §11.5 / §19.3: enumerate entities classified under [concept]
      using the snapshot's read txn.  All cursor reads inside one
      [with_snapshot] closure see the same MVCC version.  Raises
      [Snapshot_expired] after the closure and [Recovery_required] when
      the handle is fenced. *)
  val entities_of_concept : t -> string -> string list
end


(** Additive truth API. Termination is distinct from no evidence; a budget
    exhausted after context filtering is explicit. Legacy holds_now is unchanged. *)
val query_truth : t -> ?ctx:Id.context_id -> ?scan_budget:int -> Fluent_pattern.t ->
  (Ec.query_result, Neodymem_error.t) result
