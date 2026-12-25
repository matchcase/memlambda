(* §19.3: Writer queue (single-writer, three-tier back-pressure).

   The queue is the only path to the append-only log: producers
   [submit] commands; a single consumer thread (launched by [start]
   when the store opens, joined by [stop]) drains them via
   [pop_blocking], converts each to a [Log.payload], appends, and
   [fsync]s per the §5.3 [--sync] policy so acknowledged writes
   survive a crash.

   [create] alone does NOT spawn the thread; tests that want to
   inspect submitted commands drain the queue manually via
   [pop_blocking]; the store calls [start] explicitly. *)

open Neodymem_core

type cmd =
  | C_append_event           of bytes
  | C_append_fluent          of bytes
  | C_add_assumption         of Atms_types.assumption
  | C_retract_assumption     of { aid: Atms_types.assumption_id;
                                  reason: string;
                                  at: Time.t }
  | C_register_skill         of bytes
  | C_register_mop           of bytes
  | C_register_default       of bytes
  | C_episode_begin          of Id.episode_id * string * Id.context_id
  | C_episode_begin_v2       of { eid      : Id.episode_id;
                                  name     : string;
                                  ctx      : Id.context_id;
                                  started  : Time.t;
                                  mop_inst : bytes option }
  | C_episode_attach_event   of { eid      : Id.episode_id;
                                  event_id : Id.event_id }
  | C_episode_end            of Id.episode_id * bytes
  | C_mid_bind               of { mid: Id.memory_id; bid: Id.belief_id }
  | C_classification         of { instance: Id.entity_id; concept: string }
  | C_api_remember           of bytes
                               (* api-layer remember record; appended
                                  verbatim as [Log.L_api_remember]. *)
  | C_pending_deferred_enqueue  of { aid: Atms_types.assumption_id;
                                     deadline: Time.t;
                                     consequents_remaining: int }
  | C_pending_deferred_advance  of { aid: Atms_types.assumption_id;
                                     batch_cursor: Id.belief_id option;
                                     consequents_remaining: int }
  | C_pending_deferred_remove   of Atms_types.assumption_id
  | C_audit_prune_batch         of { from_t: Time.t; to_t: Time.t; rows: int }
  | C_atomic_envelope_apply     of { envelope_id: int64;
                                     entries: Atms_types.undo_entry list }
  | C_audit                  of bytes  (* bin_prot of Audit.event_serializable *)

type submit_result =
  | Submitted
  | Rejected_full
  | Rejected_byte_budget
  (* The queue is closed: [stop] ran, or the consumer thread failed.  A
     queue-only producer must treat this like any other rejection (back
     off / surface an error); unlike a cap rejection a retry cannot
     succeed until the writer is recreated. *)
  | Rejected_closed

type completion_error =
  | Queue_rejected of submit_result
  | Not_started
  | Stopped
  | Unsupported
  | Indeterminate of exn

type ticket = { tm: Mutex.t; tc: Condition.t;
                mutable outcome: (int64, completion_error) result option }
let new_ticket () = { tm = Mutex.create (); tc = Condition.create (); outcome = None }
let settle ticket result =
  Mutex.lock ticket.tm;
  (match ticket.outcome with None -> ticket.outcome <- Some result | Some _ -> ());
  Condition.broadcast ticket.tc; Mutex.unlock ticket.tm
let await ticket =
  Mutex.lock ticket.tm;
  while ticket.outcome = None do Condition.wait ticket.tc ticket.tm done;
  let r = Option.get ticket.outcome in Mutex.unlock ticket.tm; r

type config = {
  warn_count        : int;
  warn_bytes        : int;
  soft_cap_count    : int;
  soft_cap_bytes    : int;
  hard_cap_count    : int;
  hard_cap_bytes    : int;
}

let default_config = {
  warn_count     = 1_024;
  warn_bytes     = 64 * 1024 * 1024;
  soft_cap_count = 8_192;
  soft_cap_bytes = 128 * 1024 * 1024;
  hard_cap_count = 32_768;
  hard_cap_bytes = 256 * 1024 * 1024;
}

(* §5.3: fsync policy.  [Sync_always] flushes after every appended
   record (one-record crash window); [Sync_batch] flushes once per
   drained batch (default; up to one batch-window may be lost on
   crash); [Sync_never] never flushes (test / throwaway substrates). *)
type sync_policy = Sync_never | Sync_batch | Sync_always
type work = cmd * ticket option

type t = {
  config        : config;
  queue         : work Queue.t;
  mutable bytes : int;
  mtx           : Mutex.t;
  cond          : Condition.t;
  mutable stopped : bool;
  (* Shutdown synchronization.  [joining] marks the single [stop] caller
     that owns the worker join; [joined] records that the join completed.
     Concurrent [stop] callers wait on [cond] until [joined] so none of
     them returns before the worker thread has actually exited.
     [stop_entrants] counts callers that reached [stop], so tests can
     prove every caller was inside the call before the worker is
     released. *)
  mutable joining : bool;
  mutable joined  : bool;
  mutable stop_entrants : int;
  (* Consumer side: populated by [start].  [create] leaves these
     unset so the queue can be drained manually (tests). *)
  mutable log     : Log.t option;
  mutable sync    : sync_policy;
  mutable thread  : Thread.t option;
  mutable failure : exn option;
  mutable append_hook : (unit -> unit) option;
  mutable fsync_hook : (unit -> unit) option;
}

let create ?(config=default_config) () = {
  config;
  queue = Queue.create ();
  bytes = 0;
  mtx = Mutex.create ();
  cond = Condition.create ();
  stopped = false;
  joining = false;
  joined  = false;
  stop_entrants = 0;
  log     = None;
  sync    = Sync_batch;
  thread  = None;
  failure = None;
  append_hook = None;
  fsync_hook = None;
}

let set_fault_hooks t ?append ?fsync () =
  t.append_hook <- append;
  t.fsync_hook <- fsync

(* Approximate command size in bytes; used for the byte-budget cap.
   Real implementation measures Bin_prot serialized size. *)
let approx_size = function
  | C_append_event b | C_append_fluent b
  | C_register_skill b | C_register_mop b | C_register_default b
  | C_audit b | C_episode_end (_, b) | C_api_remember b -> Bytes.length b + 64
  | C_episode_begin_v2 { mop_inst = Some b; _ } -> Bytes.length b + 128
  | _ -> 256

(* depth/queued_bytes must hold the mutex on OCaml 5: Queue mutation
   on the writer thread races with this read otherwise.  The lock is
   uncontended in practice (queue ops are O(1)), so the cost is a
   single atomic CAS. *)
let depth t =
  Mutex.lock t.mtx;
  let n = Queue.length t.queue in
  Mutex.unlock t.mtx;
  n

let queued_bytes t =
  Mutex.lock t.mtx;
  let b = t.bytes in
  Mutex.unlock t.mtx;
  b

let submit t cmd : submit_result =
  Mutex.lock t.mtx;
  let result =
    if t.stopped || Option.is_some t.failure then Rejected_closed
    else begin
      let sz = approx_size cmd in
      let new_count = Queue.length t.queue + 1 in
      let new_bytes = t.bytes + sz in
      if new_count > t.config.hard_cap_count then Rejected_full
      else if new_bytes > t.config.hard_cap_bytes then Rejected_byte_budget
      else begin
        Queue.add (cmd, None) t.queue;
        t.bytes <- new_bytes;
        Condition.signal t.cond;
        Submitted
      end
    end
  in
  Mutex.unlock t.mtx;
  result

(* Test/diagnostic accessors for the shutdown state machine. *)
let is_stopped t = Mutex.lock t.mtx; let b = t.stopped in Mutex.unlock t.mtx; b
let is_joining t = Mutex.lock t.mtx; let b = t.joining in Mutex.unlock t.mtx; b
let is_joined  t = Mutex.lock t.mtx; let b = t.joined  in Mutex.unlock t.mtx; b
let stop_entrants t =
  Mutex.lock t.mtx; let n = t.stop_entrants in Mutex.unlock t.mtx; n

let pop_work_blocking t =
  Mutex.lock t.mtx;
  while Queue.is_empty t.queue && not t.stopped do
    Condition.wait t.cond t.mtx
  done;
  let r =
    if t.stopped && Queue.is_empty t.queue then None
    else begin
      let work = Queue.pop t.queue in
      let cmd, _ = work in
      t.bytes <- t.bytes - approx_size cmd;
      Some work
    end
  in
  Mutex.unlock t.mtx;
  r

let pop_blocking t =
  match pop_work_blocking t with
  | None -> None
  | Some (cmd, ticket) ->
      (* A manually drained queue has no durable completion consumer. *)
      Option.iter (fun ticket -> settle ticket (Error Stopped)) ticket;
      Some cmd

(* {1 Command → log payload.}

   Maps the subset of commands that represent durable log entries to
   their [Log.payload].  Index-side bookkeeping commands (deferred-
   retract queue maintenance, atomic-undo spill, audit-prune batch)
   are not log entries; they mutate LMDB and return [None].

   The [bytes]-carrying commands ([C_episode_end], [C_api_remember],
   [C_audit]) are appended into the matching bytes-carrying payload
   verbatim; the emitter and replay decoder agree on the inner
   encoding (Log §5.1 layering note). *)
let payload_of_cmd (c : cmd) : Log.payload option =
  match c with
  | C_add_assumption a -> Some (Log.L_assumption a)
  | C_retract_assumption { aid; reason; at } ->
      Some (Log.L_retract { aid; reason; at })
  | C_episode_begin (eid, name, ctx) ->
      Some (Log.L_episode_begin (eid, name, ctx))
  | C_episode_begin_v2 { eid; name; ctx; started; mop_inst } ->
      Some (Log.L_episode_begin_v2 { eid; name; ctx; started; mop_inst })
  | C_episode_attach_event { eid; event_id } ->
      Some (Log.L_episode_attach_event { eid; event_id })
  | C_episode_end (eid, b) -> Some (Log.L_episode_end (eid, b))
  | C_register_skill b -> Some (Log.L_skill_register b)
  | C_register_mop b -> Some (Log.L_mop_register b)
  | C_register_default b -> Some (Log.L_default_register b)
  | C_mid_bind { mid; bid } -> Some (Log.L_mid_bind { mid; bid })
  | C_classification { instance; concept } ->
      Some (Log.L_classification { instance; concept })
  | C_api_remember b -> Some (Log.L_api_remember b)
  | C_audit b ->
      (* bytes = bin_prot of Audit.event_serializable. *)
      (try
         let n = Bytes.length b in
         let buf = Bin_prot.Common.create_buf n in
         Bin_prot.Common.blit_bytes_buf b buf ~len:n;
         let pos_ref = ref 0 in
         let ev = Audit.bin_read_event_serializable buf ~pos_ref in
         Some (Log.L_audit ev)
       with _ -> None)
  (* Bytes whose inner shape the live path never produces yet, plus the
     index-only bookkeeping commands: no log entry. *)
  | C_append_event _ | C_append_fluent _
  | C_pending_deferred_enqueue _ | C_pending_deferred_advance _
  | C_pending_deferred_remove _ | C_audit_prune_batch _
  | C_atomic_envelope_apply _ -> None

let submit_and_wait t cmd : (int64, completion_error) result =
  let ticket = new_ticket () in
  Mutex.lock t.mtx;
  let result =
    if Option.is_none (payload_of_cmd cmd) then Some (Error Unsupported)
    else if t.sync = Sync_never then Some (Error Unsupported)
    else match t.failure with
      | Some exn -> Some (Error (Indeterminate exn))
      | None when t.stopped -> Some (Error Stopped)
      | None when Option.is_none t.thread || Option.is_none t.log ->
          Some (Error Not_started)
      | None ->
          let sz = approx_size cmd in
          let count = Queue.length t.queue + 1 in
          let bytes = t.bytes + sz in
          if count > t.config.hard_cap_count then
            Some (Error (Queue_rejected Rejected_full))
          else if bytes > t.config.hard_cap_bytes then
            Some (Error (Queue_rejected Rejected_byte_budget))
          else begin
            Queue.add (cmd, Some ticket) t.queue;
            t.bytes <- bytes;
            Condition.signal t.cond;
            None
          end
  in
  Mutex.unlock t.mtx;
  match result with Some r -> r | None -> await ticket

(* The drain loop: pop one command, append it (if it maps to a log
   payload), and fsync per policy.  On [Sync_batch] we fsync only when
   the queue has drained to empty, amortizing the flush over a burst.
   Append/fsync run OUTSIDE the queue mutex so producers never block on
   disk; [Log.t] is single-consumer here (only this thread appends). *)
let run_consumer t =
  let log = match t.log with
    | Some l -> l
    | None -> failwith "Writer.run_consumer: no log attached" in
  let dirty = ref false in
  let batch_tickets : (int64 * ticket) list ref = ref [] in
  let current : ticket option ref = ref None in
  let complete_batch () =
    List.iter (fun (offset, ticket) -> settle ticket (Ok offset)) !batch_tickets;
    batch_tickets := []
  in
  let fail exn =
    Mutex.lock t.mtx;
    t.failure <- Some exn;
    t.stopped <- true;
    while not (Queue.is_empty t.queue) do
      let cmd, ticket = Queue.pop t.queue in
      (* Keep queued-byte accounting consistent with the drained queue:
         otherwise [queued_bytes] reports phantom pressure after a
         consumer failure. *)
      t.bytes <- max 0 (t.bytes - approx_size cmd);
      Option.iter (fun ticket -> settle ticket (Error (Indeterminate exn))) ticket
    done;
    t.bytes <- 0;
    Condition.broadcast t.cond;
    Mutex.unlock t.mtx;
    Option.iter (fun ticket -> settle ticket (Error (Indeterminate exn))) !current;
    List.iter (fun (_, ticket) -> settle ticket (Error (Indeterminate exn))) !batch_tickets;
    batch_tickets := []
  in
  let rec loop () =
    match pop_work_blocking t with
    | None ->
        (* shutting down + queue empty: final flush of anything pending. *)
        if !dirty && t.sync <> Sync_never then begin
          Option.iter (fun f -> f ()) t.fsync_hook;
          Log.fsync log;
          complete_batch ()
        end
    | Some (cmd, ticket) ->
        current := ticket;
        (match payload_of_cmd cmd with
         | None -> Option.iter (fun x -> settle x (Error Unsupported)) ticket
         | Some p ->
             Option.iter (fun f -> f ()) t.append_hook;
             let off = Log.append log p in
             dirty := true;
             (match ticket with Some x -> batch_tickets := (off, x) :: !batch_tickets | None -> ());
        );
        (* Check batching after every queue item, including index-only
           commands.  Otherwise an unsupported item behind a durable item
           could keep the earlier waiter pending indefinitely. *)
        (match t.sync with
         | Sync_never -> ()
         | Sync_always when !dirty ->
             Option.iter (fun f -> f ()) t.fsync_hook;
             Log.fsync log; dirty := false; complete_batch ()
         | Sync_batch when !dirty &&
                           (Option.is_some ticket || depth t = 0) ->
             Option.iter (fun f -> f ()) t.fsync_hook;
             Log.fsync log; dirty := false; complete_batch ()
         | Sync_always | Sync_batch -> ());
        current := None;
        loop ()
  in
  try loop () with exn -> fail exn

let start ?(sync = Sync_batch) t ~log : unit =
  Mutex.lock t.mtx;
  if t.stopped then (Mutex.unlock t.mtx; invalid_arg "Writer.start: stopped")
  else if Option.is_some t.thread then
    (Mutex.unlock t.mtx; invalid_arg "Writer.start: already started")
  else begin
  t.log <- Some log;
  t.sync <- sync;
  try
    let tid = Thread.create run_consumer t in
    t.thread <- Some tid;
    Mutex.unlock t.mtx
  with exn -> Mutex.unlock t.mtx; raise exn
  end

let stop t =
  Mutex.lock t.mtx;
  t.stopped <- true;
  t.stop_entrants <- t.stop_entrants + 1;
  Condition.broadcast t.cond;
  let worker = t.thread in
  (* Exactly one caller owns the worker join; the rest wait for it.  The
     old code cleared [t.thread] before joining, so a second concurrent
     [stop] saw [None] and returned while the worker was still live. *)
  let i_join =
    match worker with
    | None ->
        if not t.joined then begin
          while not (Queue.is_empty t.queue) do
            let cmd, ticket = Queue.pop t.queue in
            t.bytes <- max 0 (t.bytes - approx_size cmd);
            Option.iter (fun ticket -> settle ticket (Error Stopped)) ticket
          done;
          t.bytes <- 0;
          t.joined <- true;
          Condition.broadcast t.cond
        end;
        false
    | Some _ ->
        if t.joining then false
        else begin t.joining <- true; true end
  in
  Mutex.unlock t.mtx;
  (* Parenthesize the whole join/wait block: without the explicit [begin
     ... end] an unparenthesized trailing [match t.failure] binds inside
     the [Some _] branch, so the join owner and every later caller would
     skip the failure check and swallow a worker error. *)
  (if i_join then begin
     (* Join outside the queue mutex: the worker's [fail] path needs it. *)
     (match worker with Some tid -> Thread.join tid | None -> ());
     Mutex.lock t.mtx;
     t.thread <- None;
     t.joining <- false;
     t.joined <- true;
     Condition.broadcast t.cond;
     Mutex.unlock t.mtx
   end else
     match worker with
     | None -> ()
     | Some _ ->
         (* Another caller is joining (or already finished): wait for it so
            this caller cannot close the log before the worker exits. *)
         Mutex.lock t.mtx;
         while not t.joined do Condition.wait t.cond t.mtx done;
         Mutex.unlock t.mtx);
  (* Every caller (join owner, waiter, and repeated [stop]) reads the
     settled failure under the mutex after synchronization and re-raises
     it, so a worker error can never be silently swallowed. *)
  Mutex.lock t.mtx;
  let failure = t.failure in
  Mutex.unlock t.mtx;
  match failure with
  | Some exn -> raise exn
  | None -> ()
