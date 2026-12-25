(* §13.2: Episode lifecycle.

   Begin/end primitives that submit [C_episode_begin] / [C_episode_end]
   commands through [Store.Writer].  An open-episode tracker keeps the
   substrate's view of which episodes are live so [Skill.invoke] /
   ingestion can attach [event_id]s to the correct episode (the
   [events] field on [Procedural.episode]).  Per I-EP-1, every
   [L_episode_begin] gets a matching [L_episode_end] before the
   episode closes; the tracker enforces "open before close" but the
   replay-time match check is in [Store.replay] (M9+).

   M7 ships:
     - [Episode.t]: in-memory tracker handle;
     - [begin_episode] / [end_episode]: log-emitting primitives;
     - [attach_event]: append an event_id to the episode's events list;
     - [is_open]: query for the daemon's per-context dispatch;
     - [outcome_serializable] for the [bytes] payload of L_episode_end. *)

open Neodymem_store

(* In-memory tracker.  Single-process, single-substrate; the writer
   thread serializes all log writes through Writer.submit so this
   tracker doesn't need its own mutex for cross-thread invariants. *)
type t = {
  open_episodes : (Id.episode_id, Procedural.episode) Hashtbl.t;
  writer        : Writer.t;
  durable       : bool;
  (* Deterministic tracker-fault injection point, exercised after the
     writer has durably acknowledged a begin/end record but before the
     open-episode tracker is mutated.  A raise here models a post-fsync
     publication failure: the log is authoritative and the live tracker
     disagrees, so the API must fence.  [None] in production. *)
  mutable publish_fault : (unit -> unit) option;
}

let create_with_durability ~writer ~durable = {
  open_episodes = Hashtbl.create 16;
  writer;
  durable;
  publish_fault = None;
}

let set_publish_fault t (f : (unit -> unit) option) = t.publish_fault <- f

let run_publish_fault t = match t.publish_fault with Some f -> f () | None -> ()

(* Keep the historical [create ~writer] call shape for manual-queue users;
   the API layer opts into the durable variant explicitly. *)
let create ~writer = create_with_durability ~writer ~durable:false
let create_durable ~writer = create_with_durability ~writer ~durable:true

(* Outcome wire form: spec NEODYMEM.md:1233 puts L_episode_end's outcome
   payload as [Procedural.outcome].  The store layer ships it as [bytes]
   (Log.payload layering note) carrying [Procedural.outcome_serializable]'s
   bin_prot encoding; see [Procedural.outcome_to_serializable] for the
   closed-tag string round-trip.  Replay decodes via bin_read followed
   by [Procedural.outcome_of_serializable]; a corrupted record fails on
   the bin_io decode, an unknown kind tag fails on the of_serializable
   resolve. *)
let outcome_kind_to_string = Procedural.outcome_kind_string

let outcome_kind_of_string = Procedural.outcome_kind_of_string

let outcome_to_bytes (o : Procedural.outcome) : bytes =
  let s = Procedural.outcome_to_serializable o in
  let buf =
    Bin_prot.Utils.bin_dump Procedural.bin_writer_outcome_serializable s
  in
  let n = Bin_prot.Common.buf_len buf in
  let b = Bytes.create n in
  Bin_prot.Common.blit_buf_bytes buf b ~len:n;
  b

let outcome_of_bytes (b : bytes) : (Procedural.outcome, string) result =
  try
    let n = Bytes.length b in
    let buf = Bin_prot.Common.create_buf n in
    Bin_prot.Common.blit_bytes_buf b buf ~len:n;
    let pos_ref = ref 0 in
    let s = Procedural.bin_read_outcome_serializable buf ~pos_ref in
    Procedural.outcome_of_serializable s
  with exn ->
    Error ("outcome: bin_io decode failed: " ^ Printexc.to_string exn)

let mop_inst_to_bytes (mi : Id.mop_id * Procedural.binding list)
  : (bytes, string) result =
  match Procedural.mop_inst_to_serializable mi with
  | Error _ as e -> e
  | Ok s ->
      let buf =
        Bin_prot.Utils.bin_dump Procedural.bin_writer_mop_inst_serializable s
      in
      let n = Bin_prot.Common.buf_len buf in
      let b = Bytes.create n in
      Bin_prot.Common.blit_buf_bytes buf b ~len:n;
      Ok b

let mop_inst_of_bytes (b : bytes)
  : (Id.mop_id * Procedural.binding list, string) result =
  try
    let n = Bytes.length b in
    let buf = Bin_prot.Common.create_buf n in
    Bin_prot.Common.blit_bytes_buf b buf ~len:n;
    let pos_ref = ref 0 in
    let s = Procedural.bin_read_mop_inst_serializable buf ~pos_ref in
    Procedural.mop_inst_of_serializable s
  with exn ->
    Error ("mop_inst: bin_io decode failed: " ^ Printexc.to_string exn)

exception Episode_already_open of Id.episode_id
exception Episode_not_open of Id.episode_id
exception Episode_invalid_mop_inst of string

exception Episode_log_rejected of {
  eid    : Id.episode_id;
  op     : [ `Begin | `End | `Attach ];
  result : Writer.submit_result;
}

exception Episode_log_failed of {
  eid   : Id.episode_id;
  op    : [ `Begin | `End | `Attach ];
  error : Writer.completion_error;
}

exception Episode_publish_failed of {
  eid : Id.episode_id;
  op  : [ `Begin | `End | `Attach ];
  exn : exn;
}

let begin_episode t ~name ~ctx
    ?(mop_inst : (Id.mop_id * Procedural.binding list) option = None)
    ()
  : Id.episode_id =
  let eid = Id.fresh () in
  if Hashtbl.mem t.open_episodes eid then
    raise (Episode_already_open eid);
  let started = Time.now () in
  let mop_inst_bytes =
    match mop_inst with
    | None -> None
    | Some mi ->
        (match mop_inst_to_bytes mi with
         | Ok b -> Some b
         | Error msg -> raise (Episode_invalid_mop_inst msg))
  in
  let ep : Procedural.episode = {
    eid;
    name;
    started;
    ended    = None;
    outcome  = None;
    context  = ctx;
    mop_inst;
    events   = [];
  } in
  let cmd = Writer.C_episode_begin_v2 {
    eid; name; ctx; started; mop_inst = mop_inst_bytes;
  } in
  (* Submit BEFORE registering the episode as open: a rejected submit
     means the begin record will never replay, so the episode must not
     come into existence.  The tracker mutation is the post-fsync
     publication step; a fault there is reported as
     [Episode_publish_failed] (log authoritative, tracker stale) rather
     than allowed to escape as a generic error. *)
  if t.durable then begin
    (match Writer.submit_and_wait t.writer cmd with
     | Ok _ -> ()
     | Error (Writer.Queue_rejected r) ->
         raise (Episode_log_rejected { eid; op = `Begin; result = r })
     | Error error -> raise (Episode_log_failed { eid; op = `Begin; error }));
    (try
       run_publish_fault t;
       Hashtbl.add t.open_episodes eid ep
     with exn -> raise (Episode_publish_failed { eid; op = `Begin; exn }))
  end else begin
    (match Writer.submit t.writer cmd with
     | Writer.Submitted -> ()
     | (Writer.Rejected_full | Writer.Rejected_byte_budget
       | Writer.Rejected_closed) as r ->
         raise (Episode_log_rejected { eid; op = `Begin; result = r }));
    Hashtbl.add t.open_episodes eid ep
  end;
  eid

let end_episode t ~eid ~outcome : (Procedural.episode, exn) result =
  match Hashtbl.find_opt t.open_episodes eid with
  | None -> Error (Episode_not_open eid)
  | Some ep ->
      let now = Time.now () in
      let ep' = { ep with ended = Some now; outcome = Some outcome } in
      (* Submit BEFORE closing the tracker entry: on rejection the
         episode stays open (I-EP-1's begin/end pairing must hold on
         replay) and the caller gets [Episode_log_rejected] to retry.
         After a durable acknowledgement the tracker removal is the
         publication step; a fault there yields
         [Episode_publish_failed] so the API can fence. *)
      if t.durable then
        (match Writer.submit_and_wait t.writer
                 (C_episode_end (eid, outcome_to_bytes outcome)) with
         | Ok _ ->
             (try
                run_publish_fault t;
                Hashtbl.remove t.open_episodes eid;
                Ok ep'
              with exn -> Error (Episode_publish_failed { eid; op = `End; exn }))
         | Error (Writer.Queue_rejected r) ->
             Error (Episode_log_rejected { eid; op = `End; result = r })
         | Error error ->
             Error (Episode_log_failed { eid; op = `End; error }))
      else
        (match Writer.submit t.writer
                 (C_episode_end (eid, outcome_to_bytes outcome)) with
         | Writer.Submitted ->
             Hashtbl.remove t.open_episodes eid;
             Ok ep'
         | (Writer.Rejected_full | Writer.Rejected_byte_budget
           | Writer.Rejected_closed) as r ->
             Error (Episode_log_rejected { eid; op = `End; result = r }))

let attach_event t ~eid ~event_id =
  match Hashtbl.find_opt t.open_episodes eid with
  | None -> raise (Episode_not_open eid)
  | Some ep ->
      let cmd = Writer.C_episode_attach_event { eid; event_id } in
      if t.durable then begin
        (match Writer.submit_and_wait t.writer cmd with
         | Ok _ -> ()
         | Error (Writer.Queue_rejected r) ->
             raise (Episode_log_rejected { eid; op = `Attach; result = r })
         | Error error ->
             raise (Episode_log_failed { eid; op = `Attach; error }));
        (try
           run_publish_fault t;
           Hashtbl.replace t.open_episodes eid
             { ep with events = event_id :: ep.events }
         with exn ->
           raise (Episode_publish_failed { eid; op = `Attach; exn }))
      end else begin
        (match Writer.submit t.writer cmd with
         | Writer.Submitted -> ()
         | (Writer.Rejected_full | Writer.Rejected_byte_budget
           | Writer.Rejected_closed) as r ->
             raise (Episode_log_rejected { eid; op = `Attach; result = r }));
        Hashtbl.replace t.open_episodes eid
          { ep with events = event_id :: ep.events }
      end

(* {1 Replay-time rehydration + open-episode listing.}

   The tracker starts empty on every process start, and the store-level
   replay applier treats episode lifecycle records as engine no-ops.
   The api layer's replay loop calls these helpers to rebuild open
   episodes from both legacy [L_episode_begin] records and additive
   [L_episode_begin_v2] / [L_episode_attach_event] records. *)

let replay_begin_v2 t ~eid ~name ~ctx ~started ~mop_inst : unit =
  if not (Hashtbl.mem t.open_episodes eid) then
    Hashtbl.replace t.open_episodes eid
      { Procedural.eid; name; started; ended = None; outcome = None;
        context = ctx; mop_inst; events = [] }

let replay_begin t ~eid ~name ~ctx ~started : unit =
  replay_begin_v2 t ~eid ~name ~ctx ~started ~mop_inst:None

let replay_attach_event t ~eid ~event_id : unit =
  match Hashtbl.find_opt t.open_episodes eid with
  | None -> ()
  | Some ep ->
      Hashtbl.replace t.open_episodes eid
        { ep with events = event_id :: ep.events }

let replay_end t ~eid : unit =
  Hashtbl.remove t.open_episodes eid

(* Open episodes, oldest first: a stable order for wire clients. *)
let list_open t : Procedural.episode list =
  Hashtbl.fold (fun _ ep acc -> ep :: acc) t.open_episodes []
  |> List.sort (fun (a : Procedural.episode) (b : Procedural.episode) ->
       Time.compare a.started b.started)

let is_open t eid =
  Hashtbl.mem t.open_episodes eid

let lookup t eid = Hashtbl.find_opt t.open_episodes eid

let open_count t = Hashtbl.length t.open_episodes
