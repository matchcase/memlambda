(* Substrate handle.  Owns the log + LMDB env + writer queue. *)

(* §3.4: cryptographic entropy.  Read [n] bytes from /dev/urandom.
   The previous [Random.int 256] loop used OCaml's *unseeded* PRNG, so
   every substrate ever initialized minted the byte-identical snapshot
   HMAC key: a snapshot forged against one substrate verifies against
   all of them.  We read the OS CSPRNG instead and fail loud if it is
   unavailable rather than silently degrading to a predictable key. *)
let read_urandom (n : int) : Bytes.t =
  let fd = Unix.openfile "/dev/urandom" [ Unix.O_RDONLY ] 0 in
  Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ())
    (fun () ->
      let b = Bytes.create n in
      let rec fill at =
        if at >= n then ()
        else
          let r = Unix.read fd b at (n - at) in
          if r <= 0 then
            failwith "Store: /dev/urandom returned EOF reading entropy"
          else fill (at + r)
      in
      fill 0;
      b)

type t = {
  dir               : string;
  log               : Log.t;
  env               : Lmdb_env.t;
  writer            : Writer.t;
  concept_instances : Concept_instances.t;
}

let init_dir ~dir =
  if Sys.file_exists dir then
    failwith ("neodymem init: directory already exists: " ^ dir);
  Unix.mkdir dir 0o700;
  let log_path = Filename.concat dir "log.bin" in
  let log = Log.create ~path:log_path in
  Log.close log;
  Unix.mkdir (Filename.concat dir "idx") 0o700;
  Unix.mkdir (Filename.concat dir "snapshots") 0o700;
  Unix.mkdir (Filename.concat dir "ontology") 0o700;
  Unix.mkdir (Filename.concat dir "ontology/extensions") 0o700;
  (* Snapshot HMAC key per §3.4: 32 bytes from the OS CSPRNG, 0600.
     Read from /dev/urandom (not OCaml's unseeded [Random]) so the key
     is unique and unpredictable per substrate. *)
  let key_path = Filename.concat dir "snapshot.key" in
  let key_fd = Unix.openfile key_path
    [Unix.O_RDWR; Unix.O_CREAT; Unix.O_EXCL] 0o600 in
  let key = read_urandom 32 in
  let _ = Unix.write key_fd key 0 32 in
  Unix.close key_fd;
  ()

(* [writer_config] overrides the writer queue's back-pressure caps;
   production uses [Writer.default_config]; tests shrink the hard caps
   to exercise the rejected-submit paths deterministically. *)
let open_existing_with ~writer_config ~dir ~map_size_gib =
  let log_path = Filename.concat dir "log.bin" in
  let idx_path = Filename.concat dir "idx" in
  if not (Sys.file_exists idx_path) then Unix.mkdir idx_path 0o700;
  let log = Log.open_existing ~path:log_path in
  (* Partial-open safety: if anything after the log open fails, close the
     handles already acquired so a failed open does not leak the log fd
     or leave the LMDB env locked against a retry.  [log_closed] makes
     the cleanup idempotent so a retry can never close a later fd. *)
  let log_closed = ref false in
  let close_log () =
    if not !log_closed then begin
      log_closed := true;
      (try Log.close log with _ -> ())
    end
  in
  try
    (* §5.4 I-LOG-1: recover the log tail (truncate trailing garbage /
       partial frame) before anything reads or appends to it. *)
    let _truncated = Log.recover log in
    let env = Lmdb_env.open_env ~path:idx_path ~map_size_gib in
    (try
       let writer = Writer.create ~config:writer_config () in
       let concept_instances = Concept_instances.open_existing env in
       { dir; log; env; writer; concept_instances }
     with e ->
       (try Lmdb_env.close env with _ -> ());
       close_log ();
       raise e)
  with e ->
    close_log ();
    raise e

let open_existing ~dir ~map_size_gib =
  open_existing_with ~writer_config:Writer.default_config ~dir ~map_size_gib

(* §5.3: replay the persisted log into the live engine.  Called by the
   [api] layer after [open_existing] (which has the Atms / Ec handles
   the store does not own) and BEFORE [start_writer], so the replay's
   reads never interleave with the consumer thread's appends. *)
let replay t (f : Log.payload -> unit) : unit =
  Log.replay t.log f

(* Launch the single writer-consumer thread that drains the queue to
   the log.  Deferred from [open_existing] until after [replay] so a
   freshly-opened substrate finishes recovery before live writes flow.
   This is the store coming fully online. *)
let start_writer ?(sync = Writer.Sync_batch) t : unit =
  Writer.start ~sync t.writer ~log:t.log

let close t =
  (* [Writer.stop] joins the consumer thread so every queued write is
     flushed before we close the log fd. *)
  Fun.protect (fun () -> Writer.stop t.writer)
    ~finally:(fun () ->
      Fun.protect (fun () -> Log.close t.log)
        ~finally:(fun () -> Lmdb_env.close t.env))

(* §5.3 / I-BRAND-2: replay-abort exception.  Raised when a payload
   fails one of the §5.3 replay-time invariant checks.  Wired through
   [apply_payload]; callers either let the exception propagate
   (failing the replay loud) or catch it to emit the corresponding
   audit entry per the §22.3 table. *)
exception Replay_aborted of { kind: string; aid: int; bid: string; offset: int }

(* §14.4 / I-BRAND-2: Real-context-cleanliness check.

   Spec NEODYMEM.md:1336: "if [Belief.context_of bid] is Real, every
   inner set of [lab] must contain only assumptions whose
   [source ≠ Hypothetical _].  Violation aborts replay."

   The check is gated on the belief's context: Real-context bids
   must not have Hypothetical-source aids in their label; Hypothetical-
   context bids are exempt (per literal spec text; cross-context
   Hypothetical bleed is I-BRAND-1's surface, separately invariant-
   tracked).  The belief's context is carried on the [L_label_update]
   payload's [ctx] field (see [Log.belief_ctx]) since [Id.belief_id]
   is an opaque ULID with no structural context encoding.

   Aids are resolved against the engine's live [assumptions] table.
   Per §5.3 the substrate's replayer is a two-pass affair (pass 1:
   L_assumption + L_context; pass 2: aid-bearing entries), so the
   Hypothetical source is observable by the time L_label_update is
   applied.  Pinned by I-BRAND-2 (§14.4). *)
let check_real_context_cleanliness (atms : Neodymem_atms.Atms.t)
    ~(bid : string) ~(ctx : Log.belief_ctx)
    (lab : Neodymem_core.Atms_types.label) : unit =
  match ctx with
  | Log.Bc_hypothetical _ -> ()  (* Hypothetical-context labels are exempt
                                    per spec; cross-context bleed is
                                    I-BRAND-1's surface. *)
  | Log.Bc_real ->
      List.iter (fun s ->
        List.iter (fun aid ->
          match Hashtbl.find_opt atms.assumptions aid with
          | None -> ()  (* dangling-aid check is I-LOG-1 territory *)
          | Some a ->
              (match a.source with
               | Neodymem_core.Atms_types.Hypothetical _ ->
                   raise (Replay_aborted {
                     kind = "replay_brand_violation";
                     aid;
                     bid;
                     offset = -1;  (* M2 wires real offset from Log iter *)
                   })
               | _ -> ())
        ) s
      ) lab

(* §5.3 / I-SKL-7': replay-time payload application.

   For each [Log.payload] read off the log, re-derive the engine state
   *without* consulting live clocks or ULID generators: the payload
   already carries every value [Time.now ()] / [Id.fresh ()] would
   have produced on the live path.

     - [L_assumption a]: install with logged [aid] + [introduced_at]
       via [Atms.install_assumption], bypassing [mint_aid]/[Time.now].
     - [L_label_update { bid; lab }]: re-install the label.  The lab
       record already carries every aid by value, so the live and
       replay paths produce byte-equal hash-table contents.
     - [L_retract { aid; reason; at }]: drive the retract path through
       [retract_assumption_at], passing the logged [at] verbatim.  The
       nogood record's [at] field and the deferred-retract row's
       [deadline] both source from this value rather than [Time.now],
       so the persisted nogood DBI rows are byte-equal across live and
       replay.

   Payloads not yet wired into the replay path are accepted silently;
   the M2 milestone restricts I-SKL-7' coverage to the subset above. *)
let apply_payload (atms : Neodymem_atms.Atms.t) (p : Log.payload) : unit =
  match p with
  | L_assumption a ->
      Neodymem_atms.Atms.install_assumption atms a
  | L_label_update { bid; lab; ctx } ->
      check_real_context_cleanliness atms ~bid ~ctx lab;
      Neodymem_atms.Atms.set_label atms bid lab
  | L_retract { aid; reason; at } ->
      let _ =
        Neodymem_atms.Atms.retract_assumption_at atms aid ~reason ~at in
      ()
  (* Payloads below are decoded into typed records via bin_io at read
     time (§5.1 wire); replay-time side-effects on the engine are wired
     by the higher layer that owns each carrier (M9 ingestion for
     events/fluents, M9 replay for *_register, audit pass-through per
     spec NEODYMEM.md:1339).  The bin_io decode itself acts as the
     schema-version check: a corrupted or shape-divergent record fails
     loud at [Log.read_frame] rather than being silently swallowed. *)
  | L_event _ | L_fluent_init _ | L_fluent_term _
  | L_episode_begin _ | L_episode_begin_v2 _
  | L_episode_attach_event _ | L_episode_end _
  | L_skill_register _ | L_mop_register _ | L_default_register _
  | L_classification _ | L_mid_bind _ | L_audit _
  (* [L_api_remember] is decoded + applied by the [api] layer's replay
     loop (it owns the Ec / memory_table / ANN state); the engine-level
     applier treats it as a no-op so it can still be passed through. *)
  | L_api_remember _ -> ()
