(* §7.4: deferred-retract drain worker.

   Spec §7.4 says: when [retract_assumption a] returns [Ok] with
   [deferred = true], a background worker drains the consequent label-
   stripping over time without blocking the foreground RPC.

   Concurrency model.

     - The substrate owns a gate/mutex (e.g. [Api_gate.with_lock] in
       production, or a [Mutex.t] in unit tests).  Every foreground
       writer that mutates [Atms.t] acquires it.
     - This worker thread acquires the *same* lock for the duration of
       each [drain_deferred_batch] pass, releases it via [Fun.protect],
       and sleeps [poll_interval_ms] before the next pass.
     - If the engine enters [recovery_required], the worker stops
       touching it rather than crashing or spinning on [Atms_error]. *)

type t = {
  engine            : Atms.t;
  with_lock         : (unit -> unit) -> unit;
  batch_size        : int;
  poll_interval_ms  : int;
  mutable stop_flag : bool;
  mutable tid       : Thread.t option;
  mutable ticks     : int;
  mutable drains    : int;
}

let make_loop (w : t) () =
  while not w.stop_flag do
    (try
       w.with_lock (fun () ->
         if not w.stop_flag && not (Atms.recovery_required w.engine) then begin
           let aids = Atms.pending_deferred_aids w.engine in
           List.iter (fun aid ->
             if not w.stop_flag && not (Atms.recovery_required w.engine) then
               match Atms.drain_deferred_batch w.engine aid ~batch_size:w.batch_size with
               | Atms.Drain_done -> w.drains <- w.drains + 1
               | Atms.Drain_progress _ -> ()
               | Atms.Drain_empty -> ()
           ) aids
         end)
     with
     | Neodymem_core.Atms_types.Atms_error _ -> ()
     | _ -> ());
    w.ticks <- w.ticks + 1;
    if not w.stop_flag then
      Thread.delay (float_of_int w.poll_interval_ms /. 1000.0)
  done

let start_with_lock engine ~with_lock ~batch_size ~poll_interval_ms : t =
  let w = {
    engine;
    with_lock;
    batch_size;
    poll_interval_ms;
    stop_flag = false;
    tid       = None;
    ticks     = 0;
    drains    = 0;
  } in
  let tid = Thread.create (make_loop w) () in
  w.tid <- Some tid;
  w

let start engine mutex ~batch_size ~poll_interval_ms : t =
  let with_lock f =
    Mutex.lock mutex;
    Fun.protect ~finally:(fun () -> Mutex.unlock mutex) f
  in
  start_with_lock engine ~with_lock ~batch_size ~poll_interval_ms

let stop (w : t) : unit =
  w.stop_flag <- true;
  match w.tid with
  | None -> ()
  | Some tid ->
      w.tid <- None;
      Thread.join tid

let tick_count (w : t) = w.ticks
let drain_count (w : t) = w.drains
