(* §16.1: Public OCaml API.

   A single bundled handle [t] owns Store + Atms + Ec + Entity +
   Episode + Skill_registry, with thin Result-typed wrappers around the
   live subsystem primitives.  Read-side and hypothetical entry points
   are wired straight through; the write side (remember / forget /
   retract / why) runs the Extract → Entity.resolve → Store.append →
   Atms.add_assumption ingestion pipeline and persists via the writer
   queue (rejections surface as [Backpressure_*] errors; see
   [backpressure_error]).

   I-T10-1 (recall/expand cap) is enforced here as the canonical
   chokepoint: any caller (OCaml in-process or the RPC dispatcher in
   [wire.ml]) that goes through this module gets the cap.

   Snapshot.t (opaque in [api.mli]) is a frozen-time read-only view:
   (engine handle + ctx + freeze time + LMDB read txn) captured at
   [with_snapshot].  LMDB-backed reads inside the closure share one MVCC
   version of the env; in-memory reads are bounded to [≤ at].  The
   snapshot is valid ONLY for the closure's duration; see the
   [Snapshot] module below. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_entity
open Neodymem_retrieve
open Neodymem_hypo
open Neodymem_skill
open Neodymem_procedural
open Neodymem_store
open Neodymem_extract

(* I-T10-1 length caps.  Public so callers / tests can assert. *)
let recall_max_k       = 1024
let expand_max_budget  = 8192

(* §4.6 / §16.6: memory_id table.  In-memory bridge from public
   memory_id handles to the live Atms assumption_id.  Every successful
   [remember*] call binds a fresh memory_id; [forget] / [retract] look
   up here.  The hour_bucket records when the last [forget_noop] audit
   entry was emitted for a given (mid, hour); I-API-1's rate limit. *)
type memory_record = {
  aid           : Atms_types.assumption_id;
  introduced_at : Time.t;
}

(* I-API-1 audit-rate-limit state.  Per (memory_id, hour) bucket: the
   bucket key is (mid, ns / 3600_000_000_000), the value is the
   number of [forget] calls observed in that bucket. *)
type forget_noop_bucket = {
  mutable count : int;
  hour_ns       : int64;  (* truncated wall ns / 3600e9 *)
}

(* Substrate audit log for §5.3 audit kinds.  Currently an in-memory
   ref-cell list so tests can inspect it; routing through
   [Writer.submit (C_audit ...)] to the persistent log is still
   pending. *)
type audit_entry = {
  kind   : string;
  fields : (string * string) list;
  at     : Time.t;
}

(* §4.7 / M10-A.3-followon: cross-belief derivation provenance.

   When a memory_id was produced by a §7 derivation rule (rather
   than a primitive [remember]), we record (rule, premise_mids)
   here so [why] can build a [J_derived] tree expanding each
   premise recursively.  Absent entries fall back to the single-
   [J_assumption] root form. *)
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
  (* §12.1: per-instance ANN index.  Populated by [remember_proposition]
     (Embedding.embed + Ann.add) and rebuilt on replay so [recall] over
     a reopened substrate finds persisted memories.  Keyed by
     memory_id so [recall] results feed straight into [why]. *)
  ann            : Ann.index;
  (* memory_id -> the content text that was embedded; lets [recall]
     return ranked (memory_id, content) pairs. *)
  content_table  : (Id.memory_id, string) Hashtbl.t;
  forget_buckets : (Id.memory_id, forget_noop_bucket) Hashtbl.t;
  derivation_table : (Id.memory_id, derivation_record) Hashtbl.t;
  (* §16.1 retract: memory_id -> the human-supplied retract reason.
     Retract drops the [memory_table] / [content_table] / ANN bindings
     (so the belief no longer surfaces as live in [recall] / [holds_now]),
     but unlike [forget] it records the reason here so [why] can still
     answer "why is this gone?" with the verbatim reason.  Rebuilt on
     replay from the persisted [L_retract.reason], so the reason stays
     queryable across a daemon restart. *)
  retracted_table : (Id.memory_id, string) Hashtbl.t;
  (* Optional AMR sidecar handle.  Owned by the daemon supervisor in
     M11 (one persistent driver across requests, restart-on-crash);
     M10 lets host code attach a driver post-[create] via
     [attach_amr_driver].  When [None], [remember utterance] returns
     [Extraction_failed] with a reason a human can act on. *)
  mutable amr_driver : Amr_driver.t option;
  (* Counter incremented on every [bucket_step] call.  When it
     crosses [bucket_sweep_stride] we run an opportunistic
     [bucket_sweep_stale] to drop hour-buckets older than
     [bucket_sweep_max_age_ns]: keeps [forget_buckets] from
     growing without bound for memory_ids that were no-op-forgotten
     once and then never again.  M11's daemon supervisor can also
     drive [bucket_sweep_stale] on a wall-clock timer. *)
  mutable bucket_step_calls : int;
  audit_log      : audit_entry list ref;
}

(* Opportunistic-sweep tunables.  Stride deliberately chosen so an
   ingestion-heavy workload never sweeps in the hot path; [max_age]
   is two hours so a bucket that already had its rate-limited
   summary emitted on roll-over (its count was > 1) gets reaped on
   the very next sweep, while buckets that *might* still see a
   roll-over within the same hour are kept. *)
let bucket_sweep_stride = 1024
let bucket_sweep_max_age_ns = 7_200_000_000_000L  (* 2 hours *)

exception Recovery_required of string

(* Raised when a [Snapshot.t] is used after its [with_snapshot] closure
   has returned.  The underlying LMDB read transaction is only valid for
   the closure's duration, so an escaped snapshot is a use-after-free of
   the txn: every helper checks this before touching storage. *)
exception Snapshot_expired of string

(* An uncertain write fences the whole handle until authoritative replay.
   Returning an error must not leave a partly published view usable.

   The ATMS engine can also fence itself: a cold reverse-index publication
   fault cannot be rolled back, so [Atms.recovery_required] turns true and
   every subsequent engine read/mutation raises
   [Atms_types.Atms_error].  That is just as unusable as an API-level
   fence, and some reads (the ANN [recall]) never consult the engine.  We
   therefore (a) refuse every live call while the engine is fenced and
   (b) conservatively fence the API if an [Atms_error] surfaces mid-call
   and the engine is fenced. *)
let atms_fenced_detail = "engine recovery required (atms publication fenced)"

(* The single fence inspection used by both Result and non-Result entry
   points.  A fenced ATMS engine is latched into the API handle's own
   [recovery_required] so the fence is sticky and reported consistently. *)
let live_fence_reason t : string option =
  match t.recovery_required with
  | Some detail -> Some detail
  | None ->
      if Atms.recovery_required t.atms then begin
        t.recovery_required <- Some atms_fenced_detail;
        Some atms_fenced_detail
      end else None

let require_live t =
  match live_fence_reason t with
  | Some detail -> raise (Recovery_required detail)
  | None -> ()

let with_live t f =
  Api_gate.with_lock t.gate (fun () ->
    match live_fence_reason t with
    | Some detail -> Error (Neodymem_error.Storage_unavailable { detail })
    | None ->
        try f () with
        | Atms_types.Atms_error (_, msg) when Atms.recovery_required t.atms ->
            t.recovery_required <- Some msg;
            Error (Neodymem_error.Storage_unavailable { detail = msg }))

(* Same-thread snapshot isolation: [Api_gate] is reentrant so snapshot
   helpers can execute inside [Snapshot.with_snapshot], but mutating
   live ANN/EC/ATMS state while a snapshot is active would break the
   snapshot's frozen view.  Reject every mutating entry point while
   [active_snapshots > 0]. *)
let snapshot_mutation_detail =
  "mutation rejected while same-thread snapshot is active"

let with_live_mut t f =
  Api_gate.with_lock t.gate (fun () ->
    if t.active_snapshots > 0 then
      Error (Neodymem_error.Storage_unavailable
               { detail = snapshot_mutation_detail })
    else
      match live_fence_reason t with
      | Some detail -> Error (Neodymem_error.Storage_unavailable { detail })
      | None ->
          try f () with
          | Atms_types.Atms_error (_, msg) when Atms.recovery_required t.atms ->
              t.recovery_required <- Some msg;
              Error (Neodymem_error.Storage_unavailable { detail = msg }))

(* {1 Lifecycle.} *)

(* §7.5 default hot-tier byte budget for [assumption_consequents].
   The spec leaves this configurable; 256 MiB matches the §7.3.2 LMDB
   resident-set warn threshold and means a long-lived substrate stops
   accumulating reverse-index entries in OCaml heap and instead spills
   them to the LMDB cold DBI.  Tests / bench runs that don't open
   millions of beliefs never hit eviction. *)
let default_consequents_max_bytes = 256 * 1024 * 1024

(* §5.3: apply one [L_api_remember] record on replay.  Reconstructs
   the same engine + bookkeeping state [remember_proposition] produced
   on the live path, WITHOUT re-submitting to the writer (which would
   duplicate the log entry):
     - install the assumption with its logged aid + introduced_at
       ([Atms.install_assumption], I-SKL-7' byte-equality);
     - re-append the Ec event (when [has_event]) under the logged label;
     - bind [memory_table] and [content_table];
     - re-embed [content] into the ANN instance index. *)
let apply_remember_record
      ~(atms : Atms.t) ~(ec : Ec.t)
      ~(memory_table : (Id.memory_id, memory_record) Hashtbl.t)
      ~(content_table : (Id.memory_id, string) Hashtbl.t)
      ~(ann : Ann.index)
      (r : Remember_log.t) : unit =
  Atms.install_assumption atms r.assumption;
  if r.has_event then
    Ec.append ec
      { Ec.event_id = r.event_id;
        kind   = Remember_log.ec_kind_of_ev r.kind;
        fluent = r.fluent;
        value  = r.value;
        at     = r.assumption.introduced_at;
        ctx    = r.ctx;
        label  = r.label };
  Hashtbl.replace memory_table r.mid
    { aid = r.assumption.aid; introduced_at = r.assumption.introduced_at };
  if r.content <> "" then begin
    Hashtbl.replace content_table r.mid r.content;
    let v = !Embedding.embed r.content in
    Ann.add_to ann ~bid:r.mid ~vector:v
  end

let create_with ~writer_config ~dir ~map_size_gib
  : (t, Neodymem_error.t) result =
  let opened_store = ref None in
  try
    let store  = Store.open_existing_with ~writer_config ~dir ~map_size_gib in
    opened_store := Some store;
    let atms   = Atms.create () in
    (* Slice 9/10 wiring: install the LMDB-backed cold backends on the
       atms hot/cold splits.  Without this the consequents reverse
       index lives entirely in RAM (unbounded growth in production)
       and the deferred-retract queue does not survive daemon
       restart.  Resume the pending_deferred queue from cold on open
       so any rows persisted before a crash come back live. *)
    let consequents_cold =
      Atms_consequents_lmdb.open_existing store.env in
    Atms.set_consequents_cold_backend atms
      (Atms_consequents_lmdb.make_backend consequents_cold);
    Atms.set_consequents_max_bytes atms default_consequents_max_bytes;
    let deferred_cold =
      Atms_deferred_lmdb.open_existing store.env in
    Atms.set_deferred_cold_backend atms
      (Atms_deferred_lmdb.make_backend deferred_cold);
    Atms.resume_pending_deferred atms;
    let ec     = Ec.create atms in
    let entity = Entity.create_with_env ~env:store.env atms in
    Entity.install_brand_check entity;
    let episode = Episode.create_durable ~writer:store.writer in
    let skill_registry = Skill_registry.create () in
    let memory_table = Hashtbl.create 256 in
    let content_table = Hashtbl.create 256 in
    let retracted_table = Hashtbl.create 64 in
    let ann = Ann.create () in
    (* §5.3: replay the persisted log into the live engine + indexes
       BEFORE the writer thread starts appending live writes.  Engine-
       level payloads (assumptions, labels, retracts) go through
       [Store.apply_payload]; the api-owned [L_api_remember] /
       [L_mid_bind] records rebuild [memory_table] / Ec / ANN here. *)
    Store.replay store (fun (p : Log.payload) ->
      match p with
      | Log.L_api_remember b ->
          (match Remember_log.of_bytes b with
           | Ok r ->
               apply_remember_record ~atms ~ec ~memory_table ~content_table
                 ~ann r
           | Error msg ->
               (* A record that survived [Log.recover]'s framing check yet
                  fails to decode is real corruption (or version skew), not
                  a torn tail; skipping it silently would drop a memory
                  the caller was once told is durable.  Fail the open
                  (surfaced as [Index_corrupt] by [create_with]) unless the
                  operator explicitly opts into lossy recovery. *)
               if Sys.getenv_opt "NEODYMEM_REPLAY_SKIP_CORRUPT" = Some "1"
               then
                 Printf.eprintf
                   "neodymem: WARNING: replay skipping undecodable \
                    remember record: %s\n%!" msg
               else
                 failwith
                   (Printf.sprintf
                      "replay: undecodable L_api_remember record (%s); \
                       set NEODYMEM_REPLAY_SKIP_CORRUPT=1 to skip \
                       corrupt frames" msg))
      | Log.L_retract { aid; reason; at = _ } ->
          (* Drop the corresponding memory_table binding so a reopened
             substrate does not resurrect a forgotten/retracted memory.
             The engine-level retract is applied by [apply_payload], which
             re-records the singleton nogood {[aid]} so [Ec.visible_in_ctx]
             keeps clipping the retracted memory's timeline post-replay.

             §16.1: for a *retract* (reason <> "forget") we also rebuild
             [retracted_table] so [why] can still answer with the verbatim
             reason after a daemon restart.  [forget] uses the sentinel
             reason "forget" and is a hard drop (no [why] survivor). *)
          let to_drop =
            Hashtbl.fold (fun mid (r : memory_record) acc ->
              if r.aid = aid then mid :: acc else acc) memory_table [] in
          List.iter (fun mid ->
            Hashtbl.remove memory_table mid;
            Hashtbl.remove content_table mid;
            Ann.remove_from ann mid;
            if reason <> "forget" then
              Hashtbl.replace retracted_table mid reason) to_drop;
          Store.apply_payload atms p
      | Log.L_episode_begin (eid, name, ctx) ->
          (* Legacy compatibility path for pre-v2 logs without clock/mop_inst. *)
          let started =
            match Id.timestamp_ms eid with
            | Some ms -> { Time.ns = Int64.mul ms 1_000_000L; seq = 0 }
            | None -> Time.now ()
          in
          Episode.replay_begin episode ~eid ~name ~ctx ~started;
          Store.apply_payload atms p
      | Log.L_episode_begin_v2 { eid; name; ctx; started; mop_inst } ->
          let decoded_mop_inst =
            match mop_inst with
            | None -> None
            | Some b ->
                (match Episode.mop_inst_of_bytes b with
                 | Ok mi -> Some mi
                 | Error msg ->
                     if Sys.getenv_opt "NEODYMEM_REPLAY_SKIP_CORRUPT" = Some "1"
                     then begin
                       Printf.eprintf
                         "neodymem: WARNING: replay skipping undecodable \
                          episode mop_inst (%s): %s\n%!" eid msg;
                       None
                     end else
                       failwith
                         (Printf.sprintf
                            "replay: undecodable L_episode_begin_v2 mop_inst (%s): %s"
                            eid msg))
          in
          Episode.replay_begin_v2 episode ~eid ~name ~ctx ~started
            ~mop_inst:decoded_mop_inst;
          Store.apply_payload atms p
      | Log.L_episode_attach_event { eid; event_id } ->
          Episode.replay_attach_event episode ~eid ~event_id;
          Store.apply_payload atms p
      | Log.L_episode_end (eid, _outcome) ->
          Episode.replay_end episode ~eid;
          Store.apply_payload atms p
      | other ->
          (* Assumption / label_update / classification / audit /
             event / fluent: delegate to the store's replay-time applier
             (which enforces the §5.3 replay-time invariant checks). *)
          Store.apply_payload atms other);
    (* §5.3: the store comes fully online: launch the writer-consumer
       thread that drains the queue to the log, and the §7.4 ATMS
       deferred-retract drain worker coordinated under [gate]. *)
    Store.start_writer store;
    let gate = Api_gate.create () in
    let drain_enabled = ref true in
    let drain_worker =
      Atms_drain_worker.start_with_lock atms
        ~with_lock:(fun f ->
          Api_gate.with_lock gate (fun () ->
            if !drain_enabled then f ()))
        ~batch_size:64 ~poll_interval_ms:10
    in
    Ok { gate;
         recovery_required = None;
         active_snapshots = 0;
         close_state = `Open;
         drain_enabled;
         drain_worker = Some drain_worker;
         store; atms; ec; entity; episode; skill_registry;
         memory_table;
         ann;
         content_table;
         retracted_table;
         forget_buckets   = Hashtbl.create 64;
         derivation_table = Hashtbl.create 64;
         amr_driver       = None;
         bucket_step_calls = 0;
         audit_log        = ref [] }
  with
  | Failure msg ->
      (* A replay/decode failure after the store opened must not leak the
         log fd / LMDB env: close them before surfacing the error so a
         retry can reopen the substrate. *)
      Option.iter (fun s -> (try Store.close s with _ -> ())) !opened_store;
      Error (Neodymem_error.Index_corrupt
               { dbi = "store_open"; detail = msg })
  | e ->
      Option.iter (fun s -> (try Store.close s with _ -> ())) !opened_store;
      Error (Neodymem_error.Index_corrupt
               { dbi = "store_open"; detail = Printexc.to_string e })

let create ~dir ~map_size_gib : (t, Neodymem_error.t) result =
  create_with ~writer_config:Writer.default_config ~dir ~map_size_gib

let close t : (unit, Neodymem_error.t) result =
  (* Lock-ordering invariant: transition [Open -> Closing], disable drain
     work, detach the drain worker, and latch the close fence under [t.gate];
     join the worker thread OUTSIDE [t.gate] (preventing deadlock with a
     worker waiting on [t.gate]); then close LMDB/log under [t.gate] and
     transition [Closing -> Closed].  A concurrent [close] observes [Closing]
     and cannot race ahead to call [Store.close] while the drain worker is
     still stopping; a subsequent [close] observes [Closed] and succeeds
     idempotently. *)
  let prep =
    Api_gate.with_lock t.gate (fun () ->
      if t.active_snapshots > 0 then
        `Error (Neodymem_error.Storage_unavailable
                  { detail = "cannot close while snapshot is active" })
      else match t.close_state with
      | `Closed -> `Already_closed
      | `Closing ->
          `Error (Neodymem_error.Storage_unavailable
                    { detail = "store close already in progress" })
      | `Open ->
          t.close_state <- `Closing;
          t.recovery_required <- Some "store closed";
          t.drain_enabled := false;
          let dw = t.drain_worker in
          t.drain_worker <- None;
          `Proceed dw)
  in
  match prep with
  | `Error e -> Error e
  | `Already_closed -> Ok ()
  | `Proceed dw ->
      (try
         Option.iter Atms_drain_worker.stop dw;
         Api_gate.with_lock t.gate (fun () ->
           Fun.protect
             ~finally:(fun () -> t.close_state <- `Closed)
             (fun () -> Store.close t.store));
         Ok ()
       with e ->
         Error (Neodymem_error.Index_corrupt
                  { dbi = "store_close"; detail = Printexc.to_string e }))

let real_ctx = Atms.real_context_id

(* §19.3 / §16.4: map a rejected [Writer.submit] to the error the
   caller sees.  Durable write paths submit their log record BEFORE
   mutating in-memory state; a rejection therefore means the operation
   did NOT happen (nothing to roll back beyond what the call site
   compensates itself), and the caller must observe the failure rather
   than a success that would never survive a restart. *)
let backpressure_error (w : Writer.t) (r : Writer.submit_result)
  : Neodymem_error.t =
  let cfg = w.Writer.config in
  match r with
  | Writer.Rejected_full ->
      Neodymem_error.Backpressure_writer_full
        { depth = Writer.depth w; cap = cfg.Writer.hard_cap_count }
  | Writer.Rejected_byte_budget ->
      Neodymem_error.Backpressure_byte_budget
        { bytes = Int64.of_int (Writer.queued_bytes w);
          cap   = Int64.of_int cfg.Writer.hard_cap_bytes }
  | Writer.Rejected_closed ->
      (* The queue is closed (stop ran or the consumer failed): this is
         not transient back-pressure, no durable writer is available. *)
      Neodymem_error.Storage_unavailable {
        detail = "writer queue is closed (stopped or failed)" }
  | Writer.Submitted ->
      (* Callers only reach here on a rejection. *)
      Neodymem_error.Index_corrupt
        { dbi = "writer"; detail = "backpressure_error on Submitted" }

let commit_indeterminate t ~operation_id exn =
  let detail = Printexc.to_string exn in
  t.recovery_required <- Some ("reopen required after uncertain operation " ^ operation_id);
  Neodymem_error.Storage_commit_indeterminate { operation_id; detail }

(* Map a writer completion failure onto the public error surface.  An
   [Indeterminate] outcome is the only one that fences the handle: the
   record may or may not have reached stable storage, so subsequent
   reads must not serve a view that disagrees with recovery.  Rejections
   happened before acceptance (nothing was written) and an unavailable
   writer means nothing was accepted, so neither fences. *)
let completion_error t ~operation_id (err : Writer.completion_error)
  : Neodymem_error.t =
  match err with
  | Writer.Queue_rejected r -> backpressure_error t.store.writer r
  | Writer.Indeterminate exn -> commit_indeterminate t ~operation_id exn
  | Writer.Not_started | Writer.Stopped | Writer.Unsupported ->
      Neodymem_error.Storage_unavailable {
        detail = "durable writer unavailable (stopped, not started, or unsupported command/sync policy)" }

let submit_durable t ~operation_id cmd =
  match Writer.submit_and_wait t.store.writer cmd with
  | Ok offset -> Ok offset
  | Error err -> Error (completion_error t ~operation_id err)

let publish_durable t ~operation_id f =
  try f () with exn -> Error (commit_indeterminate t ~operation_id exn)

(* {1 Audit emission; internal helper.}

   The audit log is in-memory (see [audit_entry] above); routing these
   through [Writer.submit (C_audit ...)] so the entries land on the
   persistent log alongside the substrate's own audit kinds is still
   pending.  Tests reach the log via [audit_log_for_testing]. *)

let emit_audit t ~kind ~fields =
  t.audit_log := { kind; fields; at = Time.now () } :: !(t.audit_log)

let audit_log_for_testing t = List.rev !(t.audit_log)

(* §14.4 / I-BRAND-3: every [from_wire] call (pass or fail) at a
   deserialization boundary records this row.  The wire decoders thread
   an [audit_sink] callback that lands here. *)
let render_wire_origin (o : Brand_attestation.Internal.wire_origin) : string =
  match o with
  | WO_replay { offset } ->
      "replay:offset=" ^ Int64.to_string offset
  | WO_rpc { method_name; conn_id } ->
      "rpc:" ^ method_name ^ ":" ^ conn_id
  | WO_snapshot { snapshot_id; signature_verified } ->
      "snapshot:" ^ snapshot_id ^ ":sig=" ^ string_of_bool signature_verified

let emit_brand_reattestation_audit t ~origin ~brand ~outcome =
  emit_audit t
    ~kind:"brand_reattestation"
    ~fields:[
      "origin",  render_wire_origin origin;
      "brand",   brand;
      "outcome", outcome;
    ]

(* {1 Writing; remember / forget / retract.}

   §16.1 entry points + I-API-1 idempotent-on-absent + audit rate-limit. *)

(* §10.2 / M10-A.3-followon: attach a live AMR sidecar handle.

   The daemon supervisor (M11) holds the lifecycle; this entry just
   stashes the handle so [remember utterance] can route through
   [Extract.extract_via_sidecar].  Replacing an existing driver
   simply overwrites; the previous handle's [close] is the
   supervisor's responsibility, since this layer doesn't know
   whether the caller plans to reuse it. *)
let attach_amr_driver t (driver : Amr_driver.t) : unit =
  t.amr_driver <- Some driver

let detach_amr_driver t : unit =
  t.amr_driver <- None

let amr_driver_attached t = Option.is_some t.amr_driver

(* Convert a Neo_d.fluent (typed args) to a Fluent_pattern.t (string-
   coded args) so the Ec engine can hash it canonically.  The Ec/M1
   substrate uses Fluent_pattern.arg, not Neo_d.value, so we project
   here.  V_id → A_entity, V_int → A_int, V_string → A_string;
   anything else flattens to A_string of its canonical form so a
   round-trip stays deterministic. *)
let fluent_arg_of_value (v : Neo_d.value) : Fluent_pattern.arg =
  match v with
  | V_id (eid, _) -> Fluent_pattern.A_entity eid
  | V_string { s; _ } -> Fluent_pattern.A_string s
  | V_int { i; _ } -> Fluent_pattern.A_int i
  | V_bool b -> Fluent_pattern.A_string (string_of_bool b)
  | V_float f -> Fluent_pattern.A_string (Printf.sprintf "%g" f)
  | V_time t -> Fluent_pattern.A_int t.Time.ns
  | V_event eid -> Fluent_pattern.A_entity eid
  | V_list _ -> Fluent_pattern.A_string "<list>"

let fluent_pattern_of_neo_d_fluent (f : Neo_d.fluent) : Fluent_pattern.t =
  { Fluent_pattern.predicate = f.predicate;
    args = List.map fluent_arg_of_value f.args }

(* Deterministic text rendering of a fluent pattern, used as the
   [content] embedded for ANN recall when the caller supplied no
   [utterance].  "pred arg1 arg2 ..."; argument values are flattened
   to their bare strings so recall over the structured-commit path
   still matches on predicate + entity tokens. *)
let content_of_pattern (pat : Fluent_pattern.t) : string =
  let arg_s = function
    | Fluent_pattern.A_string s -> s
    | Fluent_pattern.A_int i -> Int64.to_string i
    | Fluent_pattern.A_entity e -> e
  in
  String.concat " " (pat.Fluent_pattern.predicate :: List.map arg_s pat.args)

(* Structured-input variant: takes a pre-extracted proposition,
   installs the corresponding Ec event under a freshly-minted
   assumption, and binds a memory_id to that assumption.  This is
   the path used by integration code that has its own extractor
   (e.g., test fixtures, host applications that bypass the AMR/LLM
   path).  M10-A.3 routes the production sidecar output through
   here.

   Proposition handling:
     P_holds f       → Init event for [f] (value = none; M9 extraction
                       carries values via the ec_value, deferred)
     P_not_holds f   → Term event for [f]
     P_happens / _   → mint the assumption only; the dedicated event
                       constructors require pred_brand attestation
                       (§4.3) and lower-level event-id minting which
                       M10-A.3's sidecar adapter takes care of. *)
let remember_proposition t ?(confidence = 1.0)
                            ?(utterance : string option)
                            ?(ctx = real_ctx)
                            (p : Neo_d.proposition)
  : (Id.memory_id, Neodymem_error.t) result =
  let mid : Id.memory_id = Id.fresh () in
  let original_source : Atms_types.assumption_source =
    match utterance with
    | Some u ->
        Atms_types.Extraction { utterance = u; parser_confidence = confidence }
    | None -> Atms_types.User_assertion
  in
  let now = Time.now () in
  let placeholder : Atms.assumption = {
    aid           = -1;
    source        = original_source;
    original_source;
    confidence;
    introduced_at = now;
  } in
  let aid = Atms.add_assumption t.atms placeholder in
  (* [add_assumption] mints the aid; capture the realized assumption so
     the persistence record carries byte-identical aid + introduced_at
     (I-SKL-7' replay equivalence). *)
  let assumption : Atms.assumption = { placeholder with aid } in
  let label = [Assumption_set.of_list [aid]] in
  let event_id = Id.fresh () in
  (* Capture the Ec-event shape (if any) so we can both append it live
     and persist it for replay.  [has_event] is false only for the
     event-shape propositions that mint the assumption alone. *)
  let has_event, ek, pat_opt, value =
    match p with
    | Neo_d.P_holds f ->
        let pat = fluent_pattern_of_neo_d_fluent f in
        (* §6.1: Init carries a value; [Ec.holds_now] returns
           [latest.value], so an Init with [value = None] would read
           as "not holding" even though the event IS visible.  For a
           [P_holds] proposition without a typed value, install
           [V_bool true] so the fluent reads as holding. *)
        (true, Ec.Init, Some pat, Some (Ec.V_bool true))
    | Neo_d.P_not_holds f ->
        let pat = fluent_pattern_of_neo_d_fluent f in
        (true, Ec.Term, Some pat, None)
    | Neo_d.P_happens _ | Neo_d.P_not_happens _ ->
        (* Event-shape propositions need a properly attested pred_brand
           via Skill.mint_registered_tool_brand (§4.3); that path lands
           in M10-A.3.  Until then we record the assumption (so [why]
           and [retract] still work) but do not install an Ec event. *)
        (false, Ec.Init, None, None)
  in
  let pat = match pat_opt with
    | Some p -> p
    | None -> { Fluent_pattern.predicate = "__event__"; args = [] }
  in
  (* §12.1: content text = the verbatim utterance when present, else a
     deterministic rendering of the committed pattern. *)
  let content =
    match utterance with
    | Some u when u <> "" -> u
    | _ -> if has_event then content_of_pattern pat else ""
  in
  (* §3.4 / §5.3: persist FIRST.  One [L_api_remember] record carries
     the assumption, the Ec event, the mid binding, and the content text
     so the memory survives a close/reopen.  The submit happens BEFORE
     any further in-memory mutation: if the writer queue rejects (queue
     pressure), we must not report success while holding state that
     would silently vanish on restart.  The only mutation that precedes
      the submit is the aid mint ([add_assumption]; the record has to
      carry the realized aid for I-SKL-7' replay byte-equality); on any
      submission failure (queue rejection or an indeterminate completion)
      we compensate by removing the freshly-minted assumption, which
      nothing else references yet (no Ec event, no table binding), and
      the caller observes the failure rather than a phantom success.
      [next_aid] stays monotone per I-ATMS-9 (aids are never re-minted). *)
  let record : Remember_log.t = {
    mid;
    assumption;
    event_id;
    has_event;
    fluent = pat;
    kind = Remember_log.ev_kind_of_ec ek;
    value;
    ctx;
    label;
    content;
    confidence;
  } in
  match
    submit_durable t ~operation_id:mid
      (Writer.C_api_remember (Remember_log.to_bytes record))
  with
  | Error e ->
      Hashtbl.remove t.atms.Atms.assumptions aid;
      t.atms.Atms.real_world.focus <-
        Assumption_set.remove aid t.atms.Atms.real_world.focus;
      Error e
  | Ok _offset ->
      publish_durable t ~operation_id:mid (fun () ->
      if has_event then
        Ec.append t.ec
          { Ec.event_id; kind = ek; fluent = pat; value; at = now; ctx;
            label };
      Hashtbl.replace t.memory_table mid { aid; introduced_at = now };
      (* §12.1: index the memory for recall: embed + add to the
         per-instance ANN index and remember the text so [recall] can
         return it. *)
      if content <> "" then begin
        Hashtbl.replace t.content_table mid content;
        let v = !Embedding.embed content in
        Ann.add_to t.ann ~bid:mid ~vector:v
      end;
      emit_audit t ~kind:"remember"
        ~fields:[ "mid", Id.to_string mid;
                  "aid", string_of_int aid;
                  "confidence", Printf.sprintf "%.3f" confidence ];
      Ok mid)

(* §10.1 / §16.1: utterance-form [remember].

   Routes free-text utterance through the AMR sidecar (via
   [Extract.extract_via_sidecar]), translates the resulting
   [event_or_fluent] into a [Neo_d.proposition], and feeds the
   structured-input path.  The §10.4 sanitizer + §10.4.1 brand
   stripping are applied inside [Extract] before we see the
   result; we just project the resulting term into the proposition
   shape [remember_proposition] consumes.

   Source preservation: the assumption's [source] is set to
   [Extraction { utterance; parser_confidence = result.confidence }]
   so [why] returns a [J_assumption] node whose [source_kind] is
   [`Extraction] (and the un-redacted utterance text is reachable
   only via Hypothetical-context callers per I-WHY-1).

   Errors propagate verbatim from [Extract.extract_via_sidecar];
   if no driver is attached, return [Extraction_failed] with a
   reason a human / supervisor can act on. *)
let proposition_of_extracted_term (term : Neo_d.event_or_fluent)
                                     ~at:_
  : Neo_d.proposition =
  match term with
  | EF_event e ->
      Neo_d.P_happens {
        predicate = e.predicate;
        roles     = e.roles;
        at        = e.happens_at;
      }
  | EF_fluent { fluent; polarity = `Init; _ } ->
      Neo_d.P_holds fluent
  | EF_fluent { fluent; polarity = `Term; _ } ->
      Neo_d.P_not_holds fluent

let remember t (utterance : string) ?type_hint ()
  : (Id.memory_id, Neodymem_error.t) result =
  match t.amr_driver with
  | None ->
      Error (Neodymem_error.Extraction_failed {
        reason = "Api.remember: no AMR sidecar attached; \
                  call [attach_amr_driver] first or use \
                  [remember_proposition] for structured input";
      })
  | Some driver ->
      let at = Time.now () in
      let input : Extract.input = {
        utterance;
        hint = type_hint;
      } in
      (match Extract.extract_via_sidecar ~driver ~input ~at with
       | Error e -> Error e
       | Ok result ->
           let prop = proposition_of_extracted_term result.term ~at in
           emit_audit t ~kind:"extracted"
             ~fields:[ "utterance", utterance;
                       "confidence", Printf.sprintf "%.3f" result.confidence;
                       "weak_tag",
                         (match Extract.confidence_tag result.confidence with
                          | `Strong -> "strong"
                          | `Weak -> "weak"
                          | `Very_weak -> "very_weak") ];
           remember_proposition t
             ~confidence:result.confidence
             ~utterance
             prop)

(* I-API-1 hour-bucket key: ns / 3_600_000_000_000.  Returns the
   bucket-truncated ns. *)
let hour_bucket_of (t : Time.t) : int64 =
  Int64.mul
    (Int64.div t.Time.ns 3_600_000_000_000L)
    3_600_000_000_000L

(* Drop hour-buckets older than [max_age_ns] from [now].  If a
   stale bucket still has [count > 1] we emit its rate-limited
   summary first: same flush rule as a roll-over, just triggered
   by the sweep instead of a new no-op call.  Returns the number
   of entries reaped (for tests / diagnostics). *)
let bucket_sweep_stale_unlocked t ?(now = Time.now ())
                                ?(max_age_ns = bucket_sweep_max_age_ns) ()
  : int =
  let cur_hour = hour_bucket_of now in
  let cutoff = Int64.sub cur_hour max_age_ns in
  let reaped = ref 0 in
  let to_remove = ref [] in
  Hashtbl.iter (fun mid b ->
    if Int64.compare b.hour_ns cutoff < 0 then begin
      if b.count > 1 then
        emit_audit t ~kind:"forget_noop_rate_limited"
          ~fields:[ "mid", Id.to_string mid;
                    "count_in_hour", string_of_int b.count ];
      to_remove := mid :: !to_remove;
      incr reaped
    end
  ) t.forget_buckets;
  List.iter (Hashtbl.remove t.forget_buckets) !to_remove;
  !reaped

let bucket_sweep_stale t ?(now = Time.now ())
                         ?(max_age_ns = bucket_sweep_max_age_ns) ()
  : int =
  Api_gate.with_lock t.gate (fun () ->
    if t.active_snapshots > 0 then 0
    else bucket_sweep_stale_unlocked t ~now ~max_age_ns ())

(* Bucket roll-over handler: flush prior bucket as a summary if its
   count > 1, then start fresh.  Every [bucket_sweep_stride]th call
   we also sweep stale orphan buckets so the table can't grow for a
   workload that no-op-forgets a different mid each time. *)
let bucket_step t mid now =
  t.bucket_step_calls <- t.bucket_step_calls + 1;
  if t.bucket_step_calls mod bucket_sweep_stride = 0 then
    ignore (bucket_sweep_stale_unlocked t ~now ());
  let cur_hour = hour_bucket_of now in
  match Hashtbl.find_opt t.forget_buckets mid with
  | Some b when b.hour_ns = cur_hour ->
      b.count <- b.count + 1;
      `Continued b
  | Some b ->
      (* Roll-over: emit summary if prior count > 1 (i.e., the no-op
         repeated within that hour), then start a new bucket. *)
      if b.count > 1 then
        emit_audit t ~kind:"forget_noop_rate_limited"
          ~fields:[ "mid", Id.to_string mid;
                    "count_in_hour", string_of_int b.count ];
      let nb = { count = 1; hour_ns = cur_hour } in
      Hashtbl.replace t.forget_buckets mid nb;
      `Started nb
  | None ->
      let nb = { count = 1; hour_ns = cur_hour } in
      Hashtbl.add t.forget_buckets mid nb;
      `Started nb

(* Test/diagnostic: number of forget_buckets entries currently held. *)
let forget_buckets_size t = Hashtbl.length t.forget_buckets

(* Submit the retract and wait for append+fsync before dropping memory/ANN
   bookkeeping.  A rejection leaves those views unchanged; only a durable
   completion lets us mutate the live view.  The drop itself is the
   post-fsync publication step, so a fault there fences the handle. *)
let drop_and_persist_retract t ~mid ~aid ~reason ~at
  : (unit, Neodymem_error.t) result =
  match submit_durable t ~operation_id:mid
          (Writer.C_retract_assumption { aid; reason; at }) with
  | Error e -> Error e
  | Ok _offset ->
      publish_durable t ~operation_id:mid (fun () ->
        (* The log is authoritative. Apply semantic revocation before
           dropping API indices; any publication failure fences the handle. *)
        ignore (Atms.retract_assumption_at t.atms aid ~at
                  ~reason:Atms_nogood.EC_user_constraint);
        Hashtbl.remove t.memory_table mid;
        Hashtbl.remove t.content_table mid;
        Ann.remove_from t.ann mid;
        Ok ())

(* §16.6 I-API-1.  Idempotent on absent + audit rate-limited. *)
let forget t (mid : Id.memory_id)
  : (unit, Neodymem_error.t) result =
  match Hashtbl.find_opt t.memory_table mid with
  | Some { aid; _ } ->
      let at = Time.now () in
      (match drop_and_persist_retract t ~mid ~aid ~reason:"forget" ~at with
       | Error e -> Error e
       | Ok () ->
           emit_audit t ~kind:"forget"
             ~fields:[ "mid", Id.to_string mid;
                       "aid", string_of_int aid ];
           Ok ())
  | None ->
      let now = Time.now () in
      (match bucket_step t mid now with
       | `Started _ ->
           (* First no-op in this hour bucket: emit one [forget_noop]
              entry per I-API-1's "at most one per (mid, hour)". *)
           emit_audit t ~kind:"forget_noop"
             ~fields:[ "mid", Id.to_string mid ]
       | `Continued _ ->
           (* Subsequent calls in same bucket: no audit entry; the
              bucket counter records them, and the rate-limited summary
              is emitted on bucket roll-over.  This is exactly the
              I-API-1 falsifier-rejecting behaviour. *)
           ());
      Ok ()

(* §16.1 [retract].  Same engine path as [forget] but always emits an
   audit row carrying the user-supplied reason; never deduplicated.
   The audit-rate-limit applies only to no-op forgets per I-API-1. *)
let retract t (mid : Id.memory_id) ~reason
  : (unit, Neodymem_error.t) result =
  match Hashtbl.find_opt t.memory_table mid with
  | Some { aid; _ } ->
      let at = Time.now () in
      (match drop_and_persist_retract t ~mid ~aid ~reason ~at with
       | Error e -> Error e
       | Ok () ->
           (* Unlike [forget], retract keeps the reason queryable via
              [why]: remember mid -> reason so [why] returns a
              [J_redacted_hypo { reason = Retracted reason }] node rather
              than erroring with [Unknown_memory_id]. *)
           Hashtbl.replace t.retracted_table mid reason;
           emit_audit t ~kind:"retract"
             ~fields:[ "mid", Id.to_string mid;
                       "aid", string_of_int aid;
                       "reason", reason ];
           Ok ())
  | None ->
      Error (Neodymem_error.Unknown_memory_id { mid })

(* {1 Explanation; why.}

   §16.1 [why mid].  Returns a [Justification.tree] (§4.7) carrying
   the assumption's source as a [J_assumption] node, or, if the
   caller is Real and the source is [Hypothetical _], rewritten to
   [J_redacted_hypo] per I-WHY-1.  The redaction is applied inside
   [Justification.traverse] / [pretty] / [root_node]; consumers
   cannot reach the underlying [Atms_types.assumption.source]
   directly because [Justification.node] is private and the
   [node_view] projection hides the [source] field.

   Cross-belief premise tracking ([J_derived { rule; premises }])
   lands with the §7 derivation registry; M10-A.3b ships the
   single-aid root form, which is what every memory_id-keyed why
   returns until then. *)

let caller_kind_of_context_kind = function
  | Context.Real -> Justification.Caller_ctx_kind.Real
  | Context.Hypothetical -> Justification.Caller_ctx_kind.Hypothetical

(* Resolve [mid] to a [Justification.node].  If the mid has a
   [derivation_table] entry, build a [J_derived { rule; premises }]
   node by recursively resolving each premise mid.  Otherwise return
   the underlying [J_assumption a].  A premise mid that is missing
   from [memory_table] (e.g., already retracted) renders as a
   [J_redacted_hypo { ctx_id = real_ctx; reason = Tombstoned }] node
   so the redaction discipline keeps a uniform shape; the rest of
   the tree stays self-consistent rather than dropping a premise on
   the floor. *)
let rec node_of_mid t mid : (Justification.node, Neodymem_error.t) result =
  match Hashtbl.find_opt t.derivation_table mid with
  | Some { rule; premise_mids } ->
      let rec collect = function
        | [] -> Ok []
        | pm :: rest ->
            (match node_of_mid t pm with
             | Error e -> Error e
             | Ok n ->
                 (match collect rest with
                  | Error e -> Error e
                  | Ok ns -> Ok (n :: ns)))
      in
      (match collect premise_mids with
       | Error e -> Error e
       | Ok premises ->
           Ok (Justification.derived_premise ~rule ~premises))
  | None ->
      (match Hashtbl.find_opt t.memory_table mid with
       | None ->
           Ok (Justification.J_redacted_hypo
                 { ctx_id = real_ctx;
                   reason = Justification.Tombstoned })
       | Some { aid; _ } ->
           (match Atms.find_assumption t.atms aid with
            | None ->
                Error (Neodymem_error.Index_corrupt
                         { dbi = "memory_table";
                           detail = "aid in memory_table missing in atms" })
            | Some a ->
                Ok (Justification.assumption_premise a)))

let why t (mid : Id.memory_id)
        ?(caller_ctx_kind = Context.Real) ()
  : (Justification.tree, Neodymem_error.t) result =
  let ckind = caller_kind_of_context_kind caller_ctx_kind in
  match Hashtbl.find_opt t.derivation_table mid with
  | Some { rule; premise_mids } ->
      let rec collect = function
        | [] -> Ok []
        | pm :: rest ->
            (match node_of_mid t pm with
             | Error e -> Error e
             | Ok n ->
                 (match collect rest with
                  | Error e -> Error e
                  | Ok ns -> Ok (n :: ns)))
      in
      (match collect premise_mids with
       | Error e -> Error e
       | Ok premises ->
           Ok (Justification.from_derived
                 ~caller_ctx_kind:ckind ~rule ~premises))
  | None ->
      (match Hashtbl.find_opt t.memory_table mid with
       | None ->
           (* §16.1: a retracted memory has no live [memory_table]
              binding, but its reason is still queryable: return a
              [J_redacted_hypo { reason = Retracted reason }] node so the
              caller learns *why* it no longer stands.  A truly unknown
              mid (never remembered, or hard-forgotten) still errors. *)
           (match Hashtbl.find_opt t.retracted_table mid with
            | Some reason ->
                Ok (Justification.tree_of_node
                      (Justification.J_redacted_hypo
                         { ctx_id = real_ctx;
                           reason = Justification.Retracted reason }))
            | None -> Error (Neodymem_error.Unknown_memory_id { mid }))
       | Some { aid; _ } ->
           (match Atms.find_assumption t.atms aid with
            | None ->
                Error (Neodymem_error.Index_corrupt
                         { dbi = "memory_table";
                           detail = "aid in memory_table missing in atms" })
            | Some a ->
                Ok (Justification.from_assumption
                      ~caller_ctx_kind:ckind a)))

(* §4.7 / M10-A.3-followon: record a derivation.

   The producing rule supplies (a) the resulting proposition, (b) a
   confidence score, (c) the rule's identifier, and (d) the list of
   premise memory_ids.  We mint a fresh memory_id, install the
   resulting proposition just like [remember_proposition] would, and
   record the (rule, premise_mids) entry so future [why] calls can
   reconstruct the derivation tree.

   The §7 derivation registry will drive this; M10-A.3 followon
   ships the data path so [why] is ready when the registry lands. *)
let remember_derived t ~rule ~premise_mids
                       ?(confidence = 1.0) ?(ctx = real_ctx)
                       (p : Neo_d.proposition)
  : (Id.memory_id, Neodymem_error.t) result =
  match remember_proposition t ~confidence ~ctx p with
  | Error e -> Error e
  | Ok mid ->
      Hashtbl.replace t.derivation_table mid { rule; premise_mids };
      emit_audit t ~kind:"remember_derived"
        ~fields:[ "mid", Id.to_string mid;
                  "rule", rule;
                  "n_premises", string_of_int (List.length premise_mids) ];
      Ok mid

(* {1 Reading; truth.}

   §16.1 [holds_now] / [valid_range] / [conflicts_with] / [expand_conflicts].
   The latter two thread through the ATMS conflict resolver and are
   M10-A.3 work; for M10-A we ship the EC-direct primitives. *)

let holds_now t ?(ctx = real_ctx) (pat : Fluent_pattern.t)
  : (Ec.value option, Neodymem_error.t) result =
  Ok (Ec.holds_now t.ec pat ~ctx)

let valid_range t ?(ctx = real_ctx) (pat : Fluent_pattern.t)
  : (Time.interval list, Neodymem_error.t) result =
  Ok (Ec.valid_range t.ec pat ~ctx)

(* §16.1 [conflicts_with mid]: mids whose underlying assumptions
   are nogood-incident with [mid]'s.  We scan [atms.nogoods] for
   records that contain [mid]'s aid; for each match we pull every
   *other* aid in the nogood, map back to a memory_id via the
   memory_table reverse lookup, and union the result.

   Map-back behaviour: an aid that has no memory_id binding (e.g.,
   minted by the §10.4 extractor for an internal coercion that was
   never surfaced through [remember]) is dropped; public-surface
   conflicts are mid-keyed.  An aid that maps to multiple mids is
   reported once per mid (the same retract path retracts both).

   Reverse lookup is built fresh on each call.  M11 will cache it
   on every memory_table mutation if profiling motivates; for now
   the table is small (one entry per remember + remember_derived). *)
let mids_for_aid t aid : Id.memory_id list =
  Hashtbl.fold (fun mid r acc ->
    if r.aid = aid then mid :: acc else acc) t.memory_table []

let conflicts_with t (mid : Id.memory_id)
  : (Id.memory_id list, Neodymem_error.t) result =
  match Hashtbl.find_opt t.memory_table mid with
  | None -> Error (Neodymem_error.Unknown_memory_id { mid })
  | Some { aid = self_aid; _ } ->
      let nogoods = Atms_nogood.all t.atms.Atms.nogoods in
      let other_aids =
        List.fold_left (fun acc (ng : Atms_nogood.t) ->
          if Assumption_set.mem self_aid ng.assumptions then
            List.fold_left (fun acc a ->
              if a = self_aid then acc
              else if List.mem a acc then acc else a :: acc)
              acc (Assumption_set.to_list ng.assumptions)
          else acc) [] nogoods
      in
      let mids =
        List.fold_left (fun acc a ->
          List.fold_left (fun acc m ->
            if List.mem m acc then acc else m :: acc) acc
            (mids_for_aid t a)) [] other_aids
      in
      Ok (List.rev mids)

(* §16.1 [expand_conflicts seeds ~budget]; transitive closure of
   [conflicts_with] over the nogood graph, breadth-first, capped at
   [budget] new mids visited (the cap covers discovered mids, not
   total queue length).  Returns mids in BFS-discovery order
   (deterministic given a stable [seeds] input).  Seeds themselves
   are NOT included in the output unless they re-occur via
   transitive conflict; the caller's question is "what else is at
   risk", not "what did I ask about".

   An unknown seed mid is silently skipped: callers expanding a
   batch shouldn't have one stale id abort the whole walk. *)
let expand_conflicts t ~seeds ~budget
  : (Id.memory_id list, Neodymem_error.t) result =
  let budget = max 0 (min budget expand_max_budget) in
  let visited = Hashtbl.create 64 in
  List.iter (fun s -> Hashtbl.replace visited s ()) seeds;
  let result = ref [] in
  let queue = Queue.create () in
  List.iter (fun s -> Queue.add s queue) seeds;
  let count = ref 0 in
  while not (Queue.is_empty queue) && !count < budget do
    let m = Queue.pop queue in
    match conflicts_with t m with
    | Error _ -> ()                  (* skip unknown seed *)
    | Ok cs ->
        List.iter (fun c ->
          if !count < budget && not (Hashtbl.mem visited c) then begin
            Hashtbl.add visited c ();
            result := c :: !result;
            incr count;
            Queue.add c queue
          end) cs
  done;
  Ok (List.rev !result)

(* {1 Reading; retrieval.}

   §16.1 [recall ~k] / [expand ~budget], capped per I-T10-1. *)

let recall t ~query ~k
  : ((Id.belief_id * float) list, Neodymem_error.t) result =
  let k = max 0 (min k recall_max_k) in
  (* §12.1: query THIS substrate's ANN index (populated by
     [remember_proposition] + replay), not the process-global default.
     Two open substrates in one process keep isolated retrieval state. *)
  Ok (Retrieve.recall_in t.ann ~query ~k ())

let expand t ?(ctx = real_ctx) ~budget ~seeds ()
  : ((Id.belief_id * float) list, Neodymem_error.t) result =
  let budget = max 0 (min budget expand_max_budget) in
  Ok (Retrieve.expand ~atms:t.atms ~ec:t.ec ~ctx ~budget seeds)

(* {1 Hypothetical reasoning.}

   §16.1 entry points wrap [Hypo.*] directly.  [commit_with_recheck]
   composes [would_conflict_on_commit] + [commit] under one call so
   the OCaml host has the same "no cross-call TOCTOU" guarantee that
   the §16.2 RPC variant gives a remote client. *)

module Context = Context

let assume t ?(parent : Context.t option) ?(confidence = 1.0)
           ?(utterance : string option)
           (p : Neo_d.proposition)
  : (Context.t, Neodymem_error.t) result =
  Ok (Hypo.assume ~atms:t.atms ?parent ~confidence ?utterance p ())

let holds_in t (ctx : Context.t) (pat : Fluent_pattern.t)
  : (Ec.value option, Neodymem_error.t) result =
  Ok (Hypo.holds_in ~ec:t.ec ctx pat)

let would_conflict_on_commit t (ctx : Context.t)
  : (Hypo.conflict list, Neodymem_error.t) result =
  Ok (Hypo.would_conflict_on_commit ~atms:t.atms ctx)

let commit t (ctx : Context.t) ~on_conflict
  : (Hypo.commit_report, Neodymem_error.t) result =
  Ok (Hypo.commit ~atms:t.atms ctx ~on_conflict)

(* §15.3 / §16.1 atomic re-check + commit.

   The §16.1 contract REQUIRES [conflicts_observed]: the caller's
   prior would_conflict_on_commit reading.  At commit time we
   recompute the live conflicts and compare; if they differ, return
   [Commit_conflict_changed] rather than silently committing under a
   different conflict set.  This is the one entry point that closes
   the cross-RPC TOCTOU window (§14.3); the bare [commit] above
   keeps the legacy behaviour for callers that re-fetch on Failed.

   Comparison is by canonical conflict tuples (parent_aid, child_aid,
   belief_id) rather than full structural equality, so transient
   non-load-bearing field drift (e.g., [over_fluent] becoming Some)
   doesn't trip the recheck.  The encoded [detail] string lists the
   added/removed tuples in deterministic order so the audit log /
   client can diagnose. *)
let conflict_key (c : Hypo.conflict) =
  (c.Hypo.parent_assumption, c.competing_assumption, c.with_belief)

let conflict_keys_str cs =
  cs
  |> List.map conflict_key
  |> List.sort compare
  |> List.map (fun (p, c, b) -> Printf.sprintf "(%d,%d,%s)" p c b)
  |> String.concat ","

let commit_with_recheck t (ctx : Context.t)
                          ~conflicts_observed
                          ~on_conflict
  : (Hypo.commit_report, Neodymem_error.t) result =
  let live = Hypo.would_conflict_on_commit ~atms:t.atms ctx in
  let live_keys = List.sort compare (List.map conflict_key live) in
  let observed_keys =
    List.sort compare (List.map conflict_key conflicts_observed)
  in
  if live_keys <> observed_keys then
    Error (Neodymem_error.Commit_conflict_changed {
      detail = Printf.sprintf "observed=[%s] live=[%s]"
                 (conflict_keys_str conflicts_observed)
                 (conflict_keys_str live)
    })
  else
    Ok (Hypo.commit ~atms:t.atms ctx ~on_conflict)

let diff (a : Context.t) (b : Context.t) : Hypo.context_diff =
  Hypo.diff a b

(* {1 Episode lifecycle.}

   §16.1 [begin_episode] / [end_episode].  Episode.end_episode raises
   [Episode_not_open] for unknown episode_ids; we surface that as
   [Unknown_memory_id] (episode_id is the [Id.memory_id] family in
   §16.4's error-code map). *)

let begin_episode t ~name ?(ctx = real_ctx) ?mop_inst ()
  : (Id.episode_id, Neodymem_error.t) result =
  try Ok (Episode.begin_episode t.episode ~name ~ctx ~mop_inst ())
  with
  | Episode.Episode_invalid_mop_inst detail ->
      Error (Neodymem_error.Extraction_invalid_schema { detail })
  | Episode.Episode_log_rejected { result = r; _ } ->
      Error (backpressure_error t.store.writer r)
  | Episode.Episode_log_failed { eid; op = _; error } ->
      (* Durable episode writes are acknowledged only after append+fsync.
         [Episode_log_failed] carries the writer completion failure: an
         [Indeterminate] outcome fences the handle (recovery decides),
         a rejection is back-pressure, and an unavailable writer means
         nothing was accepted.  Never report a lifecycle result here. *)
      Error (completion_error t ~operation_id:eid error)
  | Episode.Episode_publish_failed { eid; op = _; exn } ->
      (* The begin record was flushed but the tracker mutation failed:
         the log and the live view disagree, so map to an indeterminate
         commit and fence the handle. *)
      Error (commit_indeterminate t ~operation_id:eid exn)
  | e ->
      Error (Neodymem_error.Index_corrupt
               { dbi = "episode_begin"; detail = Printexc.to_string e })

let attach_episode_event t ~eid ~event_id
  : (unit, Neodymem_error.t) result =
  try
    Episode.attach_event t.episode ~eid ~event_id;
    Ok ()
  with
  | Episode.Episode_not_open mid ->
      Error (Neodymem_error.Unknown_memory_id { mid })
  | Episode.Episode_invalid_mop_inst detail ->
      Error (Neodymem_error.Extraction_invalid_schema { detail })
  | Episode.Episode_log_rejected { result = r; _ } ->
      Error (backpressure_error t.store.writer r)
  | Episode.Episode_log_failed { eid; op = _; error } ->
      Error (completion_error t ~operation_id:eid error)
  | Episode.Episode_publish_failed { eid; op = _; exn } ->
      Error (commit_indeterminate t ~operation_id:eid exn)
  | e ->
      Error (Neodymem_error.Index_corrupt
               { dbi = "episode_attach"; detail = Printexc.to_string e })

let end_episode t ~eid ~outcome
  : (Procedural.episode, Neodymem_error.t) result =
  match Episode.end_episode t.episode ~eid ~outcome with
  | Ok ep -> Ok ep
  | Error (Episode.Episode_not_open mid) ->
      Error (Neodymem_error.Unknown_memory_id { mid })
  | Error (Episode.Episode_log_rejected { result = r; _ }) ->
      Error (backpressure_error t.store.writer r)
  | Error (Episode.Episode_log_failed { eid; op = _; error }) ->
      Error (completion_error t ~operation_id:eid error)
  | Error (Episode.Episode_publish_failed { eid; op = _; exn }) ->
      Error (commit_indeterminate t ~operation_id:eid exn)
  | Error e ->
      Error (Neodymem_error.Index_corrupt
               { dbi = "episode_end"; detail = Printexc.to_string e })

(* Crash-resume discovery: the daemon's authoritative view of
   interrupted work.  Covers episodes begun in this process AND
   episodes rehydrated from the log by replay (begun before a restart,
   never ended). *)
let list_open_episodes t : Procedural.episode list =
  Episode.list_open t.episode

(* {1 Skill invocation.}

   Wraps [Invoke.invoke] verbatim; that path already returns
   [(Neo_d.value, Neodymem_error.t) result] per §14.2. *)

let invoke_skill t ~skill ~args ~slot_refinements ~slot_names
  : (Neo_d.value, Neodymem_error.t) result =
  Invoke.invoke
    ~registry:t.skill_registry
    ~skill ~args ~slot_refinements ~slot_names ()

(* {1 Snapshot.}

   §16.1 + §19.3 [Snapshot.t] is opaque on the public surface; callers
   construct one via [with_snapshot] and consume it via the snapshot-
   scoped read entry points.  Opacity is enforced here through inline
   module-signature ascription: the body's record fields ([ec_handle],
   [ctx], [at], [txn]) cannot be reached from outside [Snapshot].
   This is the spec's load-bearing constraint per §16.1; the wire
   surface never sees [Lmdb.Txn.t] or any other storage handle, and
   library callers cannot peek at the freeze time / context the
   snapshot was forked from.

   §19.3 implementation note: the snapshot opens a real
   [Lmdb.Txn.go Ro] for the closure's duration, so LMDB-backed reads
   inside [f] (entity lookups, concept_instances, etc.) see one MVCC
   version regardless of concurrent writes.  The OCaml lmdb binding
   does not expose [renew]/[reset] for slot reuse (the spec's
   per-RPC optimization is an LMDB C-API affordance only), so each
   [with_snapshot] pays one fresh-txn cost.  In-memory reads
   (Ec.holds_at, Retrieve.recall) take their consistency from the
   frozen [at] timestamp + the api_mutex serialization. *)

module Snapshot : sig
  type api_handle = t
  type t  (* opaque *)

  val with_snapshot : api_handle -> ?ctx:Id.context_id -> (t -> 'a) -> 'a

  val holds_now : t -> Fluent_pattern.t ->
                  (Ec.value option, Neodymem_error.t) result
  val recall    : t -> query:string -> k:int ->
                  ((Id.belief_id * float) list, Neodymem_error.t) result
  val entities_of_concept : t -> string -> string list
end = struct
  type api_handle = t
  type t = {
    api : api_handle;
    ec_handle : Ec.t;
    store     : Store.t;
    ann       : Ann.index;
    ctx       : Id.context_id;
    at        : Time.t;
    txn       : [`Read] Lmdb.Txn.t;
    (* Lifetime flag: true only while [with_snapshot]'s closure runs and
       the LMDB read txn is open.  Cleared in a [Fun.protect] finally so
       an escaped snapshot can never silently use an expired txn. *)
    mutable valid : bool;
  }

  (* [with_snapshot] holds the publication gate for the whole closure, so
     a helper invoked from another thread blocks until the closure ends
     (and then observes [valid = false]); a same-thread recursive helper
     call re-enters the gate and proceeds.  Checking [valid] under the
     gate therefore enforces callback lifetime deterministically. *)
  let with_valid_live (snap : t) (f : unit -> ('a, Neodymem_error.t) result)
    : ('a, Neodymem_error.t) result =
    Api_gate.with_lock snap.api.gate (fun () ->
      if not snap.valid then
        raise (Snapshot_expired "snapshot used outside its with_snapshot closure");
      match live_fence_reason snap.api with
      | Some detail -> Error (Neodymem_error.Storage_unavailable { detail })
      | None -> f ())

  let with_valid_live_exn (snap : t) (f : unit -> 'a) : 'a =
    Api_gate.with_lock snap.api.gate (fun () ->
      if not snap.valid then
        raise (Snapshot_expired "snapshot used outside its with_snapshot closure");
      require_live snap.api;
      f ())

  let with_snapshot (api : api_handle) ?(ctx = real_ctx) (f : t -> 'a) : 'a =
    Api_gate.with_lock api.gate (fun () ->
    require_live api;
    Lmdb_env.with_read_txn api.store.env (fun txn ->
      let snap = {
        api;
        ec_handle = api.ec;
        store     = api.store;
        ann       = api.ann;
        ctx;
        at        = Time.now ();
        txn;
        valid     = true;
      } in
      api.active_snapshots <- api.active_snapshots + 1;
      Fun.protect
        ~finally:(fun () ->
          snap.valid <- false;
          api.active_snapshots <- max 0 (api.active_snapshots - 1))
        (fun () -> f snap)))

  let holds_now (snap : t) (pat : Fluent_pattern.t)
    : (Ec.value option, Neodymem_error.t) result =
    with_valid_live snap (fun () ->
      Ok (Ec.holds_at snap.ec_handle pat ~at:snap.at ~ctx:snap.ctx))

  let recall (snap : t) ~query ~k
    : ((Id.belief_id * float) list, Neodymem_error.t) result =
    let k = max 0 (min k recall_max_k) in
    with_valid_live snap (fun () ->
      Ok (Retrieve.recall_in snap.ann ~query ~k ()))

  let entities_of_concept (snap : t) (concept : string) : string list =
    with_valid_live_exn snap (fun () ->
      Concept_instances.entities_of_concept ~txn:snap.txn
        snap.store.concept_instances concept)
end


(* Keep the implementation bodies above composable; the public bindings
   serialize each complete call, including durable wait and publication.
   Mutating entry points additionally use [with_live_mut] to reject
   same-thread mutations while a [Snapshot.with_snapshot] is active. *)
let remember_proposition_impl = remember_proposition
let remember_proposition t ?confidence ?utterance ?ctx p =
  with_live_mut t (fun () -> remember_proposition_impl t ?confidence ?utterance ?ctx p)
let remember_impl = remember
let remember t utterance ?type_hint () =
  with_live_mut t (fun () -> remember_impl t utterance ?type_hint ())
let remember_derived_impl = remember_derived
let remember_derived t ~rule ~premise_mids ?confidence ?ctx p =
  with_live_mut t (fun () -> remember_derived_impl t ~rule ~premise_mids ?confidence ?ctx p)
let forget_impl = forget
let forget t mid = with_live_mut t (fun () -> forget_impl t mid)
let retract_impl = retract
let retract t mid ~reason = with_live_mut t (fun () -> retract_impl t mid ~reason)
let why_impl = why
let why t mid ?caller_ctx_kind () =
  with_live t (fun () -> why_impl t mid ?caller_ctx_kind ())
let holds_now_impl = holds_now
let holds_now t ?ctx pat = with_live t (fun () -> holds_now_impl t ?ctx pat)
let valid_range_impl = valid_range
let valid_range t ?ctx pat = with_live t (fun () -> valid_range_impl t ?ctx pat)
let recall_impl = recall
let recall t ~query ~k = with_live t (fun () -> recall_impl t ~query ~k)
let expand_impl = expand
let expand t ?ctx ~budget ~seeds () =
  with_live t (fun () -> expand_impl t ?ctx ~budget ~seeds ())
let conflicts_with_impl = conflicts_with
let conflicts_with t mid =
  with_live t (fun () -> conflicts_with_impl t mid)
let expand_conflicts_impl = expand_conflicts
let expand_conflicts t ~seeds ~budget =
  with_live t (fun () -> expand_conflicts_impl t ~seeds ~budget)
let assume_impl = assume
let assume t ?parent ?confidence ?utterance p =
  with_live_mut t (fun () -> assume_impl t ?parent ?confidence ?utterance p)
let holds_in_impl = holds_in
let holds_in t ctx pat = with_live t (fun () -> holds_in_impl t ctx pat)
let would_conflict_on_commit_impl = would_conflict_on_commit
let would_conflict_on_commit t ctx =
  with_live t (fun () -> would_conflict_on_commit_impl t ctx)
let commit_impl = commit
let commit t ctx ~on_conflict = with_live_mut t (fun () -> commit_impl t ctx ~on_conflict)
let commit_with_recheck_impl = commit_with_recheck
let commit_with_recheck t ctx ~conflicts_observed ~on_conflict =
  with_live_mut t (fun () -> commit_with_recheck_impl t ctx ~conflicts_observed ~on_conflict)
let begin_episode_impl = begin_episode
let begin_episode t ~name ?ctx ?mop_inst () =
  with_live_mut t (fun () -> begin_episode_impl t ~name ?ctx ?mop_inst ())
let attach_episode_event_impl = attach_episode_event
let attach_episode_event t ~eid ~event_id =
  with_live_mut t (fun () -> attach_episode_event_impl t ~eid ~event_id)
let end_episode_impl = end_episode
let end_episode t ~eid ~outcome = with_live_mut t (fun () -> end_episode_impl t ~eid ~outcome)
let invoke_skill_impl = invoke_skill
let invoke_skill t ~skill ~args ~slot_refinements ~slot_names =
  with_live_mut t (fun () -> invoke_skill_impl t ~skill ~args ~slot_refinements ~slot_names)

let list_open_episodes_impl = list_open_episodes
let list_open_episodes t =
  Api_gate.with_lock t.gate (fun () ->
    require_live t;
    list_open_episodes_impl t)


let query_truth t ?(ctx = real_ctx) ?scan_budget pat =
  with_live t (fun () -> Ok (Ec.query_now ?scan_budget t.ec pat ~ctx))
