open Neodymem_core
open Neodymem_store

let check_error name expected actual =
  Alcotest.(check bool) name true
    (match actual, expected with
     | Error Writer.Not_started, `Not_started -> true
     | Error Writer.Unsupported, `Unsupported -> true
     | Error Writer.Stopped, `Stopped -> true
     | Error (Writer.Queue_rejected _), `Rejected -> true
     | Error (Writer.Indeterminate _), `Indeterminate -> true
     | _ -> false)

let cmd = Writer.C_classification { instance = "i"; concept = "c" }

let gate () =
  let m = Mutex.create () and c = Condition.create () in
  let open_ = ref false and entered = ref false in
  let hook () =
    Mutex.lock m; entered := true; Condition.broadcast c;
    while not !open_ do Condition.wait c m done;
    Mutex.unlock m
  in
  let wait_entered () =
    Mutex.lock m; while not !entered do Condition.wait c m done; Mutex.unlock m
  in
  let release () = Mutex.lock m; open_ := true; Condition.broadcast c; Mutex.unlock m in
  hook, wait_entered, release

let test_states () =
  let w = Writer.create () in
  check_error "not started" `Not_started (Writer.submit_and_wait w cmd);
  Writer.stop w;
  check_error "stopped" `Stopped (Writer.submit_and_wait w cmd);
  Alcotest.(check bool) "legacy submit rejected after stop" true
    (Writer.submit w cmd = Writer.Rejected_closed);
  let w = Writer.create () in
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  Writer.start ~sync:Writer.Sync_never w ~log;
  check_error "sync never unsupported" `Unsupported
    (Writer.submit_and_wait w cmd);
  Writer.stop w; Log.close log; Sys.remove path

let test_reopen_offset () =
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  let w = Writer.create () in
  Writer.start w ~log;
  let off = Writer.submit_and_wait w cmd in
  Writer.stop w; Log.close log;
  let log2 = Log.open_existing ~path in
  let seen = ref 0 in
  Log.replay log2 (fun _ -> incr seen);
  Log.close log2; Sys.remove path;
  (match off with
   | Ok n -> Alcotest.(check bool) "offset is frame start" true (n >= Log.body_start_offset)
   | Error _ -> Alcotest.fail "durable submission failed");
  Alcotest.(check int) "reopened record" 1 !seen

let test_flush_failure_and_rejection () =
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  let w = Writer.create () in
  Writer.set_fault_hooks w ~fsync:(fun () -> failwith "injected flush") ();
  Writer.start w ~log;
  check_error "flush failure is indeterminate" `Indeterminate
    (Writer.submit_and_wait w cmd);
  (try Writer.stop w with Failure _ -> ()); Log.close log; Sys.remove path;
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  let cfg = { Writer.default_config with hard_cap_count = 0 } in
  let w = Writer.create ~config:cfg () in
  Writer.start w ~log;
  check_error "queue rejection" `Rejected (Writer.submit_and_wait w cmd);
  Writer.stop w; Log.close log; Sys.remove path

let test_blocked_flush_and_trailing_unsupported () =
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  let w = Writer.create () in
  let hook, entered, release = gate () in
  Writer.set_fault_hooks w ~fsync:hook ();
  Writer.start w ~log;
  let result = ref None in
  let th = Thread.create (fun () -> result := Some (Writer.submit_and_wait w cmd)) () in
  entered ();
  Alcotest.(check bool) "blocked flush has no result" true (!result = None);
  (* An ordinary unsupported command behind the durable item must not strand it. *)
  ignore (Writer.submit w (Writer.C_pending_deferred_remove 1));
  release (); Thread.join th;
  Alcotest.(check bool) "durable result after release" true
    (match !result with Some (Ok _) -> true | _ -> false);
  Writer.stop w; Log.close log; Sys.remove path

let test_failure_settles_queued_waiters () =
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  let w = Writer.create () in
  let entered, wait_entered, release =
    let hook, wait, release = gate () in
    (fun () -> hook (); failwith "injected append"), wait, release
  in
  Writer.set_fault_hooks w ~append:entered ();
  Writer.start w ~log;
  let a = ref None and b = ref None in
  let ta = Thread.create (fun () -> a := Some (Writer.submit_and_wait w cmd)) () in
  wait_entered ();
  (* The first waiter is the consumer's [current] append, so the queue is
     empty.  Submit the second waiter and wait until it is actually
     enqueued BEFORE releasing the failing append; otherwise the "queued"
     waiter could reach the queue after [fail] already drained it (or
     before, racing). *)
  let tb = Thread.create (fun () -> b := Some (Writer.submit_and_wait w cmd)) () in
  let deadline = Unix.gettimeofday () +. 5.0 in
  while Writer.depth w < 1 && Unix.gettimeofday () < deadline do Thread.yield () done;
  Alcotest.(check bool) "second request queued before failure" true
    (Writer.depth w >= 1 && Writer.queued_bytes w > 0);
  release (); Thread.join ta; Thread.join tb;
  let indeterminate = function
    | Some (Error (Writer.Indeterminate _)) -> true | _ -> false
  in
  Alcotest.(check bool) "first waiter settled" true (indeterminate !a);
  Alcotest.(check bool) "queued waiter settled" true (indeterminate !b);
  Alcotest.(check int) "queued bytes drained after failure" 0
    (Writer.queued_bytes w);
  Alcotest.(check bool) "legacy submit rejected after failure" true
    (Writer.submit w cmd = Writer.Rejected_closed);
  (try Writer.stop w with Failure _ -> ());
  Log.close log; Sys.remove path

(* A stop issued while the consumer is blocked mid-fsync must wait for the
   worker to join before returning, and every concurrent stop caller must
   wait for that same join.  Both callers are proven to have entered
   [stop] (via [stop_entrants]) before the flush is released. *)
let test_stop_during_blocked_flush () =
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  let w = Writer.create () in
  let hook, entered, release = gate () in
  Writer.set_fault_hooks w ~fsync:hook ();
  Writer.start w ~log;
  let result = ref None in
  let tw = Thread.create (fun () -> result := Some (Writer.submit_and_wait w cmd)) () in
  entered ();
  let stop_done = Array.make 2 false in
  let stops = Array.init 2 (fun i -> Thread.create (fun () ->
      (try Writer.stop w with _ -> ());
      stop_done.(i) <- true) ()) in
  let deadline = Unix.gettimeofday () +. 5.0 in
  while Writer.stop_entrants w < 2 && Unix.gettimeofday () < deadline do
    Thread.yield ()
  done;
  Alcotest.(check int) "both stop callers entered stop" 2
    (Writer.stop_entrants w);
  Alcotest.(check bool) "first stop has not returned while flush blocked" false
    stop_done.(0);
  Alcotest.(check bool) "second stop has not returned while flush blocked" false
    stop_done.(1);
  release ();
  Array.iter Thread.join stops;
  Thread.join tw;
  Alcotest.(check bool) "first stop returned after join" true stop_done.(0);
  Alcotest.(check bool) "second stop returned after join" true stop_done.(1);
  Alcotest.(check bool) "durable write flushed despite concurrent stop" true
    (match !result with Some (Ok _) -> true | _ -> false);
  Log.close log; Sys.remove path

(* A failing flush must be re-raised by EVERY stop caller, including the
   join owner and a repeated [stop] after the worker has already exited.
   The old unparenthesized trailing [match t.failure] bound inside the
   [Some _] worker branch, so the join owner and later callers swallowed
   the error. *)
let test_stop_failure_raised_by_all_callers () =
  let path = Filename.temp_file "writer-completion" ".log" in
  Sys.remove path;
  let log = Log.create ~path in
  let w = Writer.create () in
  let hook, entered, release = gate () in
  Writer.set_fault_hooks w ~fsync:(fun () -> hook (); failwith "injected flush") ();
  Writer.start w ~log;
  let result = ref None in
  let tw = Thread.create (fun () -> result := Some (Writer.submit_and_wait w cmd)) () in
  entered ();
  let raised = Array.make 2 false in
  let stops = Array.init 2 (fun i -> Thread.create (fun () ->
      try Writer.stop w
      with Failure _ -> raised.(i) <- true) ()) in
  let deadline = Unix.gettimeofday () +. 5.0 in
  while Writer.stop_entrants w < 2 && Unix.gettimeofday () < deadline do
    Thread.yield ()
  done;
  Alcotest.(check int) "both stop callers entered stop" 2
    (Writer.stop_entrants w);
  release ();
  Array.iter Thread.join stops;
  Thread.join tw;
  Alcotest.(check bool) "first stop caller re-raised worker failure" true
    raised.(0);
  Alcotest.(check bool) "second stop caller re-raised worker failure" true
    raised.(1);
  Alcotest.(check bool) "waiter observed indeterminate failure" true
    (match !result with Some (Error (Writer.Indeterminate _)) -> true | _ -> false);
  let repeated = (try Writer.stop w; false with Failure _ -> true) in
  Alcotest.(check bool) "repeated stop still raises worker failure" true repeated;
  Log.close log; Sys.remove path

let () =
  Alcotest.run "writer completion"
    ["completion", [
       Alcotest.test_case "states" `Quick test_states;
       Alcotest.test_case "reopen" `Quick test_reopen_offset;
       Alcotest.test_case "failure and rejection" `Quick test_flush_failure_and_rejection;
       Alcotest.test_case "blocked flush" `Quick test_blocked_flush_and_trailing_unsupported;
       Alcotest.test_case "stop during blocked flush" `Quick test_stop_during_blocked_flush;
       Alcotest.test_case "stop failure raised by all" `Quick test_stop_failure_raised_by_all_callers;
       Alcotest.test_case "queued failure settlement" `Quick test_failure_settles_queued_waiters]]
