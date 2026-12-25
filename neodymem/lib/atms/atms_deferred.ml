(* §7.4 / I-ATMS-8: deferred-retract queue with crash recovery.

   When [Atms.retract_assumption a] is called with [|consequents a| >
   MAX_CONSEQUENTS_PER_FORGET], the synchronous path returns [Ok] with
   [deferred = true] and the consequent cleanup is handed to the
   deferred-retract worker.  Per §7.4, the queue is *not* purely in
   memory; every enqueue persists a row to the [pending_deferred_retracts]
   LMDB DBI (key = aid, value = row).  On crash, [Store.open] iterates
   the DBI and re-enqueues every row before serving any RPC, so the
   live engine's "I told you a is retracted" promise survives a daemon
   restart.

   This module owns:

     - the in-RAM hot table of [aid -> row];
     - the optional pluggable backend (LMDB shim in production, Hashtbl
       shim in tests);
     - the resume-from-cold scan called at substrate boot;
     - cursor-advance / removal bookkeeping used by the drain loop.

   The drain loop itself lives in [Atms.drain_deferred_batch] because
   it needs [Atms.consequents] and [Atms.label_of]; this module is
   the queue, not the worker.

   Pinned by I-ATMS-8: after enqueue, even a crash-and-restart sequence
   leaves the queue's view of "what still needs draining" intact, so
   the final [belief_label] state once draining completes is byte-equal
   to the no-crash baseline. *)

open Neodymem_core

type aid = Atms_types.assumption_id
type bid = Id.belief_id
type row = Atms_types.pending_deferred_row

(* Backend trait.  The substrate's LMDB-backed implementation lives
   behind this without dragging [lmdb] into [neodymem.atms]; the test
   shim is a Hashtbl wrapper that survives a simulated crash. *)
type backend = {
  put    : aid -> row -> unit;
  get    : aid -> row option;
  delete : aid -> unit;
  iter   : (aid -> row -> unit) -> unit;
}

type t = {
  hot              : (aid, row) Hashtbl.t;
  mutable cold     : backend option;

  (* Counters: the I-ATMS-8 falsifier (scenario "counter sanity")
     asserts these advance whenever the drain path executes; without
     them, a regression that no-ops persistence would pass equality
     checks vacuously. *)
  mutable enqueues : int;
  mutable advances : int;
  mutable removes  : int;
  mutable resumes  : int;
}

(* {1 Construction.} *)

let create () : t = {
  hot      = Hashtbl.create 64;
  cold     = None;
  enqueues = 0;
  advances = 0;
  removes  = 0;
  resumes  = 0;
}

let set_cold_backend t b = t.cold <- Some b
let clear_cold_backend t = t.cold <- None

(* {1 Hot/cold writes.}

   Every state change goes to cold *before* mutating hot, so a crash
   between the two leaves cold authoritative and hot will be rebuilt
   on the next [resume_from_cold].  In the in-memory test shim this
   ordering is symbolic (no real durability), but the contract is the
   same the real LMDB-backed implementation will obey: persist first,
   then update RAM. *)

let enqueue t aid (r : row) =
  (match t.cold with
   | Some b -> b.put aid r
   | None -> ());
  Hashtbl.replace t.hot aid r;
  t.enqueues <- t.enqueues + 1

let advance t aid ~batch_cursor ~consequents_remaining =
  match Hashtbl.find_opt t.hot aid with
  | None -> ()
  | Some prev ->
      let r : row = {
        Atms_types.deadline = prev.Atms_types.deadline;
        consequents_remaining;
        batch_cursor;
      } in
      (match t.cold with
       | Some b -> b.put aid r
       | None -> ());
      Hashtbl.replace t.hot aid r;
      t.advances <- t.advances + 1

let remove t aid =
  if Hashtbl.mem t.hot aid then begin
    (match t.cold with
     | Some b -> b.delete aid
     | None -> ());
    Hashtbl.remove t.hot aid;
    t.removes <- t.removes + 1
  end

(* {1 Reads.} *)

let find t aid = Hashtbl.find_opt t.hot aid
let mem t aid = Hashtbl.mem t.hot aid
let pending_count t = Hashtbl.length t.hot

let all_pending_aids t =
  Hashtbl.fold (fun aid _ acc -> aid :: acc) t.hot []

let iter t f = Hashtbl.iter f t.hot

(* {1 Crash-recovery resume.}

   Called at [Store.open] (and in tests, after a simulated crash that
   drops the in-RAM [hot] table).  Re-enqueues every row found in cold
   into hot, *without* re-persisting (those rows are already on disk).
   After this returns, [find] / [iter] reflect the persisted queue and
   the drain worker can pick up from each row's [batch_cursor]. *)
let resume_from_cold t =
  Hashtbl.clear t.hot;
  (match t.cold with
   | None -> ()
   | Some b ->
       b.iter (fun aid r -> Hashtbl.replace t.hot aid r));
  t.resumes <- t.resumes + 1

(* {1 Diagnostics.} *)

let stats t = (t.enqueues, t.advances, t.removes, t.resumes)
