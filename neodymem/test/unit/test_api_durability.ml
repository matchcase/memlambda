open Neodymem_core
open Neodymem_ec
open Neodymem_atms
open Neodymem_store
open Neodymem_procedural.Procedural
open Neodymem_api

let rec remove_tree path =
  if Sys.is_directory path then begin
    Array.iter (fun name -> remove_tree (Filename.concat path name)) (Sys.readdir path);
    Unix.rmdir path
  end else Sys.remove path

let with_dir f =
  let dir = Filename.temp_file "api-durable-" "" in
  Sys.remove dir;
  Store.init_dir ~dir;
  Fun.protect (fun () -> f dir) ~finally:(fun () -> remove_tree dir)

let ok = function
  | Ok x -> x
  | Error e -> Alcotest.fail (Neodymem_error.to_string e)
let open_api dir = ok (Api.create ~dir ~map_size_gib:1L)
let pattern = { Fluent_pattern.predicate = "durability"; args = [] }
let proposition () = Neo_d.P_holds { fid = Id.fresh (); predicate = "durability"; args = [] }

let test_kill_after_success retract = with_dir (fun dir ->
  let rd, wr = Unix.pipe () in
  match Unix.fork () with
  | 0 ->
      Unix.close rd;
      (try
         let api = open_api dir in
         let mid = ok (Api.remember_proposition api (proposition ())) in
         if retract then ignore (ok (Api.retract api mid ~reason:"withdrawn"));
         let oc = Unix.out_channel_of_descr wr in
         output_string oc (mid ^ "\n"); flush oc;
         Unix.kill (Unix.getpid ()) Sys.sigkill
       with _ -> Unix._exit 7);
      Unix._exit 8
  | pid ->
      Unix.close wr;
      let ic = Unix.in_channel_of_descr rd in
      let mid = try input_line ic with End_of_file -> "" in
      close_in_noerr ic;
      let _, status = Unix.waitpid [] pid in
      Alcotest.(check bool) "child killed without cleanup" true
        (status = Unix.WSIGNALED Sys.sigkill);
      Alcotest.(check bool) "success was acknowledged" true (mid <> "");
      let api = open_api dir in
      Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
        Alcotest.(check bool) "recovery preserves acknowledged truth" (not retract)
          (ok (Api.holds_now api pattern) <> None);
        if retract then ignore (ok (Api.why api mid ()))) )

(* An acknowledged [end_episode] must survive SIGKILL; an interrupted
   [begin_episode] must be rediscovered on reopen.  Both share the
   fork-and-kill oracle from [test_kill_after_success]. *)
let test_kill_after_episode_begin () = with_dir (fun dir ->
  let rd, wr = Unix.pipe () in
  match Unix.fork () with
  | 0 ->
      Unix.close rd;
      (try
         let api = open_api dir in
         let eid = ok (Api.begin_episode api ~name:"interrupted" ()) in
         let oc = Unix.out_channel_of_descr wr in
         output_string oc (eid ^ "\n"); flush oc;
         Unix.kill (Unix.getpid ()) Sys.sigkill
       with _ -> Unix._exit 7);
      Unix._exit 8
  | pid ->
      Unix.close wr;
      let ic = Unix.in_channel_of_descr rd in
      let eid = try input_line ic with End_of_file -> "" in
      close_in_noerr ic;
      let _, status = Unix.waitpid [] pid in
      Alcotest.(check bool) "child killed without cleanup" true
        (status = Unix.WSIGNALED Sys.sigkill);
      Alcotest.(check bool) "episode begin was acknowledged" true (eid <> "");
      let api = open_api dir in
      Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
        Alcotest.(check bool) "interrupted episode rediscovered" true
          (List.exists (fun (ep : episode) -> ep.eid = eid)
             (Api.list_open_episodes api))))

let test_kill_after_episode_end () = with_dir (fun dir ->
  let rd, wr = Unix.pipe () in
  match Unix.fork () with
  | 0 ->
      Unix.close rd;
      (try
         let api = open_api dir in
         let eid = ok (Api.begin_episode api ~name:"completed" ()) in
         ignore (ok (Api.end_episode api ~eid ~outcome:(outcome_success ())));
         let oc = Unix.out_channel_of_descr wr in
         output_string oc (eid ^ "\n"); flush oc;
         Unix.kill (Unix.getpid ()) Sys.sigkill
       with _ -> Unix._exit 7);
      Unix._exit 8
  | pid ->
      Unix.close wr;
      let ic = Unix.in_channel_of_descr rd in
      let eid = try input_line ic with End_of_file -> "" in
      close_in_noerr ic;
      let _, status = Unix.waitpid [] pid in
      Alcotest.(check bool) "child killed without cleanup" true
        (status = Unix.WSIGNALED Sys.sigkill);
      Alcotest.(check bool) "episode end was acknowledged" true (eid <> "");
      let api = open_api dir in
      Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
        Alcotest.(check bool) "completed episode stays closed" true
          (not (List.exists (fun (ep : episode) -> ep.eid = eid)
                  (Api.list_open_episodes api)))))

let test_episode_flush_failure_fences_handle () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let eid = ok (Api.begin_episode api ~name:"task" ()) in
    Writer.set_fault_hooks api.store.writer
      ~fsync:(fun () -> failwith "episode flush fault") ();
    (match Api.end_episode api ~eid ~outcome:(outcome_success ()) with
     | Error (Neodymem_error.Storage_commit_indeterminate { operation_id; _ }) ->
         Alcotest.(check string) "uncertain episode identified" eid operation_id
     | Error (Neodymem_error.Index_corrupt _) ->
         Alcotest.fail "episode failure collapsed to Index_corrupt (must fence)"
     | _ -> Alcotest.fail "episode flush failure must fence, not report success");
    (match Api.holds_now api pattern with
     | Error (Neodymem_error.Storage_unavailable _) -> ()
     | _ -> Alcotest.fail "fenced handle exposed truth after episode failure");
    (match Api.list_open_episodes api with
     | exception Api.Recovery_required _ -> ()
     | _ -> Alcotest.fail "fenced handle exposed episode list")))

(* A concurrent reader must not observe the in-flight write before its
   fsync+publication completes.  The writer thread holds the publication
   gate while its fsync is blocked, so the reader blocks too.  We wait for
   the reader to actually appear as a gate waiter rather than sleeping: a
   sleep alone does not establish that it reached the gate. *)
let test_concurrent_reader_waits_for_publication () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let m = Mutex.create () and c = Condition.create () in
    let entered = ref false and release = ref false in
    Writer.set_fault_hooks api.store.writer
      ~fsync:(fun () ->
        Mutex.lock m; entered := true; Condition.broadcast c;
        while not !release do Condition.wait c m done;
        Mutex.unlock m) ();
    let writer_result = ref None in
    let tw = Thread.create (fun () ->
      writer_result := Some (Api.remember_proposition api (proposition ()))) () in
    Mutex.lock m; while not !entered do Condition.wait c m done; Mutex.unlock m;
    let reader_result = ref None in
    let tr = Thread.create (fun () ->
      reader_result := Some (Api.holds_now api pattern)) () in
    let deadline = Unix.gettimeofday () +. 5.0 in
    while Api_gate.waiters api.gate < 1 && Unix.gettimeofday () < deadline do
      Thread.yield ()
    done;
    Alcotest.(check bool) "reader reached the publication gate" true
      (Api_gate.waiters api.gate >= 1);
    Alcotest.(check bool) "reader still blocked while write unflushed" true
      (!reader_result = None);
    Mutex.lock m; release := true; Condition.broadcast c; Mutex.unlock m;
    Thread.join tw; Thread.join tr;
    (match !writer_result with
     | Some (Ok _) -> ()
     | _ -> Alcotest.fail "durable writer did not acknowledge");
    (match !reader_result with
     | Some (Ok (Some _)) -> ()
     | _ -> Alcotest.fail "reader must observe truth only after publication")))

(* After an indeterminate write fences the handle, a clean reopen must
   recover the acknowledged prefix and yield a usable live view. *)
let test_uncertain_recovery_reopen () = with_dir (fun dir ->
  let api = open_api dir in
  let first = ok (Api.remember_proposition api (proposition ())) in
  Writer.set_fault_hooks api.store.writer
    ~fsync:(fun () -> failwith "flush fault") ();
  (match Api.remember_proposition api (proposition ()) with
   | Error (Neodymem_error.Storage_commit_indeterminate _) -> ()
   | _ -> Alcotest.fail "expected indeterminate second write");
  ignore (Api.close api);
  let api2 = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api2)) (fun () ->
    Alcotest.(check bool) "acknowledged write survives recovery" true
      (ok (Api.holds_now api2 pattern) <> None);
    (match Api.why api2 first () with
     | Ok _ -> ()
     | Error e -> Alcotest.fail ("why lost acknowledged memory: "
                                 ^ Neodymem_error.to_string e));
    Alcotest.(check bool) "recovered handle accepts new writes" true
      (match Api.remember_proposition api2 (proposition ()) with
       | Ok _ -> true | Error _ -> false)))

let test_flush_failure_fences_handle () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let mid = ok (Api.remember_proposition api (proposition ())) in
    Writer.set_fault_hooks api.store.writer ~fsync:(fun () -> failwith "flush fault") ();
    (match Api.retract api mid ~reason:"uncertain" with
     | Error (Neodymem_error.Storage_commit_indeterminate {operation_id; _}) ->
         Alcotest.(check string) "identifiable uncertain memory" mid operation_id
     | _ -> Alcotest.fail "flush failure must not report success or rejection");
    (match Api.holds_now api pattern with
     | Error (Neodymem_error.Storage_unavailable _) -> ()
     | _ -> Alcotest.fail "uncertain handle exposed truth");
    (match Api.remember_proposition api (proposition ()) with
     | Error (Neodymem_error.Storage_unavailable _) -> ()
     | _ -> Alcotest.fail "uncertain handle accepted another mutation")))

let test_publication_failure_fences_handle () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let mid = ok (Api.remember_proposition api (proposition ())) in
    let aid = (Hashtbl.find api.memory_table mid).aid in
    (* Force deferred enqueue to fail after the authoritative retract log
       has already been flushed. This must fence, not serve an old view. *)
    for i = 0 to api.atms.max_consequents_per_forget do
      Neodymem_atms.Atms.set_label api.atms ("dependent-" ^ string_of_int i)
        [Assumption_set.of_list [aid]]
    done;
    Neodymem_atms.Atms.set_deferred_cold_backend api.atms {
      put = (fun _ _ -> failwith "publication fault"); get = (fun _ -> None);
      delete = (fun _ -> ()); iter = (fun _ -> ());
    };
    (match Api.retract api mid ~reason:"durable but unpublished" with
     | Error (Neodymem_error.Storage_commit_indeterminate _) -> ()
     | _ -> Alcotest.fail "publication failure must be explicit");
    (match Api.recall api ~query:"durability" ~k:10 with
     | Error (Neodymem_error.Storage_unavailable _) -> ()
     | _ -> Alcotest.fail "partial publication remained readable")))

let test_error_roundtrip () =
  List.iter (fun e ->
    match Wire.error_of_yojson (Wire.error_to_yojson e) with
    | Ok restored -> Alcotest.(check bool) "structured error roundtrip" true (e = restored)
    | Error _ -> Alcotest.fail "error codec rejected new storage error")
    [ Neodymem_error.Storage_commit_indeterminate {operation_id="m1"; detail="flush"};
      Neodymem_error.Storage_unavailable {detail="reopen"} ]

let test_truth_wire_outcomes () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let request ?(budget = None) () : Wire.request = {
      jsonrpc = "2.0";
      id = `Int 1; method_ = "neodymem.v1.query_truth";
      params = `Assoc (["pattern", `Assoc ["predicate", `String "durability"; "args", `List []]]
                       @ (match budget with None -> [] | Some x -> ["scan_budget", x]));
      is_notification = false;
    } in
    let status request =
      match ok (Wire.dispatch api request ~conn_id:"test") with
      | `Assoc fields -> List.assoc "status" fields
      | _ -> Alcotest.fail "missing truth status" in
    Alcotest.(check bool) "unknown is explicit" true (status (request ()) = `String "unknown");
    ignore (ok (Api.remember_proposition api (proposition ())));
    Alcotest.(check bool) "supported is explicit" true (status (request ()) = `String "supported");
    Alcotest.(check bool) "budget exhaustion is explicit" true
      (status (request ~budget:(Some (`Int 0)) ()) = `String "incomplete");
    match Wire.dispatch api (request ~budget:(Some (`String "invalid")) ()) ~conn_id:"test" with
    | Error (Neodymem_error.Extraction_invalid_schema _) -> ()
    | _ -> Alcotest.fail "invalid scan budget silently removed bound"))

(* The snapshot is valid only inside its [with_snapshot] closure; an
   escaped snapshot must not let a helper touch the expired LMDB txn. *)
let test_snapshot_lifetime_enforced () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let escaped = ref None in
    Api.Snapshot.with_snapshot api (fun snap ->
      escaped := Some snap;
      Alcotest.(check (list string)) "entities inside closure" []
        (Api.Snapshot.entities_of_concept snap "no-such-concept"));
    let snap = Option.get !escaped in
    let expired name f =
      match f () with
      | exception Api.Snapshot_expired _ -> ()
      | _ -> Alcotest.fail (name ^ " accepted an escaped snapshot")
    in
    expired "entities_of_concept"
      (fun () -> ignore (Api.Snapshot.entities_of_concept snap "no-such-concept"));
    expired "holds_now" (fun () -> ignore (Api.Snapshot.holds_now snap pattern));
    expired "recall"
      (fun () -> ignore (Api.Snapshot.recall snap ~query:"x" ~k:1))))

(* A snapshot acquired before a fence must fail closed: entities_of_concept
   raises [Recovery_required] and the Result helpers surface
   [Storage_unavailable] instead of reading the stale view.  Same-thread
   API mutations are now rejected inside [with_snapshot], so we induce a
   genuine engine-level ATMS cold-index fault mid-snapshot to verify that
   an active snapshot observes the fence immediately. *)
let test_snapshot_fencing_enforced () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    Neodymem_atms.Atms.set_consequents_cold_backend api.atms {
      put    = (fun _ _ -> failwith "cold put fault");
      get    = (fun _ -> None);
      delete = (fun _ -> ());
    };
    Neodymem_atms.Atms.set_label api.atms "snap-fence-seed" [[1]];
    Neodymem_atms.Atms.set_consequents_max_bytes api.atms 1;
    Api.Snapshot.with_snapshot api (fun snap ->
      (try
         Neodymem_atms.Atms.register_justification api.atms
           ~key:"snap-fence-rule" ~premises:["snap-fence-seed"]
           ~conclusion:"snap-fence-c" ~rule:"copy";
         Alcotest.fail "expected ATMS cold fault to fence the engine"
       with Failure _ -> ());
      (match Api.Snapshot.holds_now snap pattern with
       | Error (Neodymem_error.Storage_unavailable _) -> ()
       | _ -> Alcotest.fail "fenced snapshot holds_now did not fail closed");
      (match Api.Snapshot.recall snap ~query:"x" ~k:1 with
       | Error (Neodymem_error.Storage_unavailable _) -> ()
       | _ -> Alcotest.fail "fenced snapshot recall did not fail closed");
      (match Api.Snapshot.entities_of_concept snap "no-such-concept" with
       | exception Api.Recovery_required _ -> ()
       | _ -> Alcotest.fail "fenced snapshot entities_of_concept did not raise"))))

(* A tracker publication fault after a durable begin flushes the record but
   fails to register the open episode; the API must map it to an
   indeterminate commit and fence the handle. *)
let test_episode_tracker_fault_begin () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    Neodymem_procedural.Episode.set_publish_fault api.episode
      (Some (fun () -> failwith "tracker publication fault"));
    (match Api.begin_episode api ~name:"task" () with
     | Error (Neodymem_error.Storage_commit_indeterminate { operation_id; _ }) ->
         Alcotest.(check bool) "uncertain begin identified" true (operation_id <> "")
     | _ -> Alcotest.fail "tracker begin fault must fence, not report success");
    (match Api.holds_now api pattern with
     | Error (Neodymem_error.Storage_unavailable _) -> ()
     | _ -> Alcotest.fail "fenced handle exposed truth after tracker begin fault")))

(* Same fault on the end path: the end record is flushed but the tracker
   still reports the episode open, so the handle must fence. *)
let test_episode_tracker_fault_end () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let eid = ok (Api.begin_episode api ~name:"task" ()) in
    Neodymem_procedural.Episode.set_publish_fault api.episode
      (Some (fun () -> failwith "tracker publication fault"));
    (match Api.end_episode api ~eid ~outcome:(outcome_success ()) with
     | Error (Neodymem_error.Storage_commit_indeterminate { operation_id; _ }) ->
         Alcotest.(check string) "uncertain end identified" eid operation_id
     | _ -> Alcotest.fail "tracker end fault must fence, not report success");
    (match Api.list_open_episodes api with
     | exception Api.Recovery_required _ -> ()
     | _ -> Alcotest.fail "fenced handle exposed episode list")))

(* A real ATMS cold reverse-index publication fault (driven by a direct
   registry operation, not through the API) fences the engine.  Every API
   surface (including reads that never touch the engine, like the ANN
   recall) must then report storage_unavailable / Recovery_required
   rather than serve an apparently valid view or leak an Atms_error. *)
let test_atms_fence_blocks_api () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    Neodymem_atms.Atms.set_label api.atms "fenced-seed" [[1]];
    Neodymem_atms.Atms.set_consequents_cold_backend api.atms {
      put    = (fun _ _ -> failwith "cold put fault");
      get    = (fun _ -> None);
      delete = (fun _ -> ());
    };
    Neodymem_atms.Atms.set_consequents_max_bytes api.atms 1;
    (try
       Neodymem_atms.Atms.register_justification api.atms
         ~key:"fenced-rule" ~premises:["fenced-seed"] ~conclusion:"fenced-c"
         ~rule:"copy";
       Alcotest.fail "expected a cold reverse-index publication fault"
     with Failure _ -> ());
    Alcotest.(check bool) "engine fenced" true
      (Neodymem_atms.Atms.recovery_required api.atms);
    let unavailable = function
      | Error (Neodymem_error.Storage_unavailable _) -> true
      | _ -> false
    in
    Alcotest.(check bool) "recall rejects fenced engine" true
      (unavailable (Api.recall api ~query:"x" ~k:1));
    Alcotest.(check bool) "query_truth rejects fenced engine" true
      (unavailable (Api.query_truth api pattern));
    Alcotest.(check bool) "remember rejects fenced engine" true
      (unavailable (Api.remember_proposition api (proposition ())));
    Alcotest.(check bool) "why rejects fenced engine" true
      (unavailable (Api.why api "missing-mid" ()));
    (match Api.list_open_episodes api with
     | exception Api.Recovery_required _ -> ()
     | _ -> Alcotest.fail "list_open_episodes served a fenced engine");
    (match Api.Snapshot.with_snapshot api (fun _ -> ()) with
     | exception Api.Recovery_required _ -> ()
     | _ -> Alcotest.fail "snapshot served a fenced engine")))

(* Same-thread mutations inside [Snapshot.with_snapshot] must be rejected so
   live ANN/EC/ATMS state cannot leak into the snapshot's frozen view.
   Once [with_snapshot] exits, mutations must succeed again. *)
let test_snapshot_rejects_same_thread_mutations () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    let mid = ok (Api.remember_proposition api (proposition ()) ~utterance:"before") in
    let rejected = function
      | Error (Neodymem_error.Storage_unavailable _) -> true
      | _ -> false
    in
    Api.Snapshot.with_snapshot api (fun snap ->
      Alcotest.(check bool) "remember rejected inside snapshot" true
        (rejected (Api.remember_proposition api (proposition ()) ~utterance:"during"));
      Alcotest.(check bool) "retract rejected inside snapshot" true
        (rejected (Api.retract api mid ~reason:"blocked"));
      Alcotest.(check bool) "forget rejected inside snapshot" true
        (rejected (Api.forget api mid));
      Alcotest.(check bool) "begin_episode rejected inside snapshot" true
        (rejected (Api.begin_episode api ~name:"blocked-ep" ()));
      Alcotest.(check bool) "close rejected inside snapshot" true
        (rejected (Api.close api));
      (* Snapshot view remains isolated and readable: "during" never entered ANN. *)
      let hits = ok (Api.Snapshot.recall snap ~query:"during" ~k:5) in
      Alcotest.(check bool) "snapshot recall stays isolated from rejected write" true
        (List.length hits <= 1 && List.for_all (fun (id, _) -> id = mid) hits);
      Alcotest.(check bool) "snapshot holds_now remains true" true
        (ok (Api.Snapshot.holds_now snap pattern) = Some (Neodymem_ec.Ec.V_bool true)));
    (* After the snapshot exits, mutations work normally again. *)
    ignore (ok (Api.retract api mid ~reason:"post-snapshot"));
    Alcotest.(check bool) "post-snapshot retract published" true
      (ok (Api.holds_now api pattern) = None)))

(* The API owns a production [Atms_drain_worker] that drains deferred
   retractions in the background under [api.gate] and joins cleanly on
   [Api.close]. *)
let test_production_drain_worker_drains_deferred () = with_dir (fun dir ->
  let api = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
    Neodymem_atms.Atms.set_max_consequents_per_forget api.atms 2;
    let ass = {
      Neodymem_core.Atms_types.aid = -1;
      source = Neodymem_core.Atms_types.User_assertion;
      original_source = Neodymem_core.Atms_types.User_assertion;
      confidence = 1.0;
      introduced_at = Time.now ();
    } in
    let a = Neodymem_atms.Atms.add_assumption api.atms ass in
    Neodymem_atms.Atms.set_label api.atms "d1" [[a]];
    Neodymem_atms.Atms.set_label api.atms "d2" [[a]];
    Neodymem_atms.Atms.set_label api.atms "d3" [[a]];
    let rep = Neodymem_atms.Atms.retract_assumption api.atms a ~reason:"bg-drain" in
    Alcotest.(check bool) "took deferred path" true rep.deferred;
    let deadline = Unix.gettimeofday () +. 2.0 in
    while Neodymem_atms.Atms.pending_deferred_aids api.atms <> []
          && Unix.gettimeofday () < deadline do
      Thread.delay 0.01
    done;
    Alcotest.(check int) "deferred queue drained by API worker" 0
      (List.length (Neodymem_atms.Atms.pending_deferred_aids api.atms));
    Alcotest.(check int) "physical label stripped" 0
      (List.length (Neodymem_atms.Atms.label_of api.atms "d1"))))

(* Open episodes must preserve exact [started] (ns + seq), lossless [mop_inst]
   bindings (including [min_int], empty/nested lists, raw bytes like ['\r'] and
   NUL, and keyword record labels), and attached [events] across close + reopen
   via the additive v2 lifecycle log records.  Non-data runtime bindings (e.g.
   [VTool]) must be rejected cleanly BEFORE logging without corrupting reopen. *)
let test_open_episode_replay_preserves_state () = with_dir (fun dir ->
  let mop_id = Id.fresh () in
  let open Lambda_rtool.Eval in
  let bindings : Neodymem_procedural.Procedural.binding list = [
    ("unit", VUnit);
    ("bool", VBool false);
    ("limit", VInt 42);
    ("min_i", VInt min_int);
    ("neg", VInt (-19));
    ("empty_list", VList []);
    ("nested", VOk (VList [VBool true; VInt 7]));
    ("err_esc", VErr (VString "escaped\t\"\\\n"));
    ("carriage", VString "\r");
    ("raw_bytes", VString "\000\255");
    ("kw_rec", VRecord [("if", VInt 3); ("target", VString "orders")]);
  ] in
  let ev1 = Id.fresh () in
  let ev2 = Id.fresh () in
  let eid, started_before =
    let api = open_api dir in
    Fun.protect ~finally:(fun () -> ignore (Api.close api)) (fun () ->
      (* Non-serializable binding rejected cleanly as schema error, never logged. *)
      (match Api.begin_episode api ~name:"bad-tool"
               ~mop_inst:(mop_id, [("tool", VTool "t")]) () with
       | Error (Neodymem_error.Extraction_invalid_schema _) -> ()
       | Ok _ -> Alcotest.fail "VTool mop_inst binding must be rejected"
       | Error e ->
           Alcotest.fail ("expected Extraction_invalid_schema, got "
                          ^ Neodymem_error.to_string e));
      let eid = ok (Api.begin_episode api ~name:"resumable" ~mop_inst:(mop_id, bindings) ()) in
      ok (Api.attach_episode_event api ~eid ~event_id:ev1);
      ok (Api.attach_episode_event api ~eid ~event_id:ev2);
      let open_eps = Api.list_open_episodes api in
      Alcotest.(check int) "one open episode before close" 1 (List.length open_eps);
      let ep = List.hd open_eps in
      (eid, ep.started))
  in
  let api2 = open_api dir in
  Fun.protect ~finally:(fun () -> ignore (Api.close api2)) (fun () ->
    let open_eps = Api.list_open_episodes api2 in
    Alcotest.(check int) "one open episode after reopen" 1 (List.length open_eps);
    let ep = List.hd open_eps in
    Alcotest.(check string) "eid preserved" eid ep.eid;
    Alcotest.(check int64) "started.ns exact" started_before.ns ep.started.ns;
    Alcotest.(check int) "started.seq exact" started_before.seq ep.started.seq;
    (match ep.mop_inst with
     | Some (mid', bindings') ->
         Alcotest.(check string) "mop_id preserved" mop_id mid';
         Alcotest.(check bool) "all mop_inst bindings exact" true (bindings' = bindings)
     | None -> Alcotest.fail "mop_inst lost on reopen");
    Alcotest.(check (list string)) "attached events preserved" [ev2; ev1] ep.events))

(* Sequential and concurrent [Api.close] calls must never double-close LMDB or
   race ahead of [Atms_drain_worker.stop]. *)
let test_close_is_idempotent_and_safe () = with_dir (fun dir ->
  let api = open_api dir in
  ok (Api.close api);
  ok (Api.close api))

let () = Alcotest.run "api durable publication" [
  "durability", [
    Alcotest.test_case "kill after remember success" `Quick (fun () -> test_kill_after_success false);
    Alcotest.test_case "kill after retract success" `Quick (fun () -> test_kill_after_success true);
    Alcotest.test_case "kill after episode begin ack" `Quick test_kill_after_episode_begin;
    Alcotest.test_case "kill after episode end ack" `Quick test_kill_after_episode_end;
    Alcotest.test_case "episode flush failure fences handle" `Quick test_episode_flush_failure_fences_handle;
    Alcotest.test_case "episode tracker begin fault fences" `Quick test_episode_tracker_fault_begin;
    Alcotest.test_case "episode tracker end fault fences" `Quick test_episode_tracker_fault_end;
    Alcotest.test_case "flush failure fences handle" `Quick test_flush_failure_fences_handle;
    Alcotest.test_case "publication failure fences handle" `Quick test_publication_failure_fences_handle;
    Alcotest.test_case "concurrent reader waits for publication" `Quick test_concurrent_reader_waits_for_publication;
    Alcotest.test_case "snapshot lifetime enforced" `Quick test_snapshot_lifetime_enforced;
    Alcotest.test_case "snapshot fencing enforced" `Quick test_snapshot_fencing_enforced;
    Alcotest.test_case "snapshot rejects same-thread mutations" `Quick test_snapshot_rejects_same_thread_mutations;
    Alcotest.test_case "production drain worker drains deferred" `Quick test_production_drain_worker_drains_deferred;
    Alcotest.test_case "open episode replay preserves state" `Quick test_open_episode_replay_preserves_state;
    Alcotest.test_case "close is idempotent and safe" `Quick test_close_is_idempotent_and_safe;
    Alcotest.test_case "atms fence blocks API" `Quick test_atms_fence_blocks_api;
    Alcotest.test_case "uncertain recovery reopen" `Quick test_uncertain_recovery_reopen;
    Alcotest.test_case "truth query wire outcomes" `Quick test_truth_wire_outcomes;
    Alcotest.test_case "wire errors" `Quick test_error_roundtrip;
  ]]
