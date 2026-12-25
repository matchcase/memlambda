(* §19.3: writer-queue back-pressure surfaced through the API.

   Durable write paths (remember / forget / retract / episode
   begin+end) submit their log record BEFORE mutating in-memory state;
   a rejected [Writer.submit] must surface as a [Backpressure_*] error
   and leave the substrate exactly as it was; no phantom memory that
   would vanish on restart, no dropped memory whose retract record
   never reached the log.

   Determinism: a [hard_cap_count = 0] writer config rejects every
   submit (the consumer thread never gets a chance to matter), so the
   rejected paths are exercised without racing the drain. *)

open Neodymem_core
open Neodymem_store
open Neodymem_api

let rec rm_rf path =
  if Sys.is_directory path then begin
    Array.iter (fun n -> rm_rf (Filename.concat path n)) (Sys.readdir path);
    Unix.rmdir path
  end else
    Sys.remove path

let reject_all_config =
  { Writer.default_config with Writer.hard_cap_count = 0 }

let fresh_dir () =
  let tmp = Filename.temp_file "neodymem-bp-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  tmp

let open_with ~writer_config dir =
  match Api.create_with ~writer_config ~dir ~map_size_gib:1L with
  | Ok api -> api
  | Error e ->
      Alcotest.failf "Api.create_with: %s" (Neodymem_error.to_string e)

let open_default dir =
  match Api.create ~dir ~map_size_gib:1L with
  | Ok api -> api
  | Error e -> Alcotest.failf "Api.create: %s" (Neodymem_error.to_string e)

let close_api api =
  match Api.close api with Ok () -> () | Error _ -> ()

let light_on () =
  { Neo_d.fid = Id.fresh (); predicate = "lightOn"; args = [] }

let is_backpressure = function
  | Neodymem_error.Backpressure_writer_full _
  | Neodymem_error.Backpressure_byte_budget _ -> true
  | _ -> false

(* A rejected remember returns Backpressure_* and installs NOTHING:
   no Ec event (holds_now = None), and the substrate stays usable. *)
let test_remember_rejected () =
  let dir = fresh_dir () in
  Fun.protect ~finally:(fun () -> try rm_rf dir with _ -> ())
    (fun () ->
      let api = open_with ~writer_config:reject_all_config dir in
      Fun.protect ~finally:(fun () -> close_api api)
        (fun () ->
          let f = light_on () in
          (match Api.remember_proposition api (Neo_d.P_holds f) with
           | Ok _ -> Alcotest.fail "remember succeeded under hard_cap 0"
           | Error e ->
               Alcotest.(check bool) "backpressure error"
                 true (is_backpressure e));
          let pat = Api.fluent_pattern_of_neo_d_fluent f in
          match Api.holds_now api pat with
          | Ok None -> ()
          | Ok (Some _) ->
              Alcotest.fail "rejected remember left a live Ec event"
          | Error e ->
              Alcotest.failf "holds_now: %s" (Neodymem_error.to_string e)))

(* A rejected begin_episode surfaces Backpressure_* (the episode never
   comes into existence). *)
let test_begin_episode_rejected () =
  let dir = fresh_dir () in
  Fun.protect ~finally:(fun () -> try rm_rf dir with _ -> ())
    (fun () ->
      let api = open_with ~writer_config:reject_all_config dir in
      Fun.protect ~finally:(fun () -> close_api api)
        (fun () ->
          match Api.begin_episode api ~name:"ep" () with
          | Ok _ -> Alcotest.fail "begin_episode succeeded under hard_cap 0"
          | Error e ->
              Alcotest.(check bool) "backpressure error"
                true (is_backpressure e)))

(* A rejected forget must NOT drop the memory: the retract record never
   reached the log, so dropping it in memory would resurrect it on
   restart while this process claims it is gone.  Remember under the
   default config, reopen under hard_cap 0, forget → Backpressure_*,
   and the memory must still hold. *)
let test_forget_rejected_preserves_memory () =
  let dir = fresh_dir () in
  Fun.protect ~finally:(fun () -> try rm_rf dir with _ -> ())
    (fun () ->
      let f = light_on () in
      let api = open_default dir in
      let mid =
        match Api.remember_proposition api (Neo_d.P_holds f) with
        | Ok mid -> mid
        | Error e ->
            close_api api;
            Alcotest.failf "remember: %s" (Neodymem_error.to_string e)
      in
      close_api api;
      let api = open_with ~writer_config:reject_all_config dir in
      Fun.protect ~finally:(fun () -> close_api api)
        (fun () ->
          (match Api.forget api mid with
           | Ok () -> Alcotest.fail "forget succeeded under hard_cap 0"
           | Error e ->
               Alcotest.(check bool) "backpressure error"
                 true (is_backpressure e));
          (* The memory survives the rejected forget. *)
          let pat = Api.fluent_pattern_of_neo_d_fluent f in
          match Api.holds_now api pat with
          | Ok (Some _) -> ()
          | Ok None -> Alcotest.fail "rejected forget dropped the memory"
          | Error e ->
              Alcotest.failf "holds_now: %s" (Neodymem_error.to_string e)))

(* Same property for retract: rejection preserves the memory and does
   not record a retract reason. *)
let test_retract_rejected_preserves_memory () =
  let dir = fresh_dir () in
  Fun.protect ~finally:(fun () -> try rm_rf dir with _ -> ())
    (fun () ->
      let f = light_on () in
      let api = open_default dir in
      let mid =
        match Api.remember_proposition api (Neo_d.P_holds f) with
        | Ok mid -> mid
        | Error e ->
            close_api api;
            Alcotest.failf "remember: %s" (Neodymem_error.to_string e)
      in
      close_api api;
      let api = open_with ~writer_config:reject_all_config dir in
      Fun.protect ~finally:(fun () -> close_api api)
        (fun () ->
          (match Api.retract api mid ~reason:"stale" with
           | Ok () -> Alcotest.fail "retract succeeded under hard_cap 0"
           | Error e ->
               Alcotest.(check bool) "backpressure error"
                 true (is_backpressure e));
          match Api.holds_now api (Api.fluent_pattern_of_neo_d_fluent f) with
          | Ok (Some _) -> ()
          | Ok None -> Alcotest.fail "rejected retract dropped the memory"
          | Error e ->
              Alcotest.failf "holds_now: %s" (Neodymem_error.to_string e)))

(* §5.3 replay-corruption policy: an undecodable L_api_remember record
   (framing intact, inner decode fails) must fail the open loudly with
   Index_corrupt, unless NEODYMEM_REPLAY_SKIP_CORRUPT=1 opts into
   lossy recovery, in which case the open succeeds and the intact
   memories survive. *)
let test_replay_corrupt_remember_record () =
  let dir = fresh_dir () in
  Fun.protect ~finally:(fun () -> try rm_rf dir with _ -> ())
    (fun () ->
      let f = light_on () in
      let api = open_default dir in
      (match Api.remember_proposition api (Neo_d.P_holds f) with
       | Ok _ -> ()
       | Error e ->
           close_api api;
           Alcotest.failf "remember: %s" (Neodymem_error.to_string e));
      close_api api;
      (* Append a well-framed but undecodable remember record. *)
      let log_path = Filename.concat dir "log.bin" in
      let log = Log.open_existing ~path:log_path in
      let _ : int =  Log.recover log in
      let _ : int64 =
        Log.append log (Log.L_api_remember (Bytes.of_string "garbage")) in
      Log.close log;
      (* Default policy: the open fails loudly. *)
      (match Api.create ~dir ~map_size_gib:1L with
       | Ok api ->
           close_api api;
           Alcotest.fail "create succeeded over a corrupt remember record"
       | Error (Neodymem_error.Index_corrupt _) -> ()
       | Error e ->
           Alcotest.failf "expected Index_corrupt, got %s"
             (Neodymem_error.to_string e));
      (* Explicit recovery mode: open succeeds, intact memory survives. *)
      Unix.putenv "NEODYMEM_REPLAY_SKIP_CORRUPT" "1";
      Fun.protect
        ~finally:(fun () -> Unix.putenv "NEODYMEM_REPLAY_SKIP_CORRUPT" "")
        (fun () ->
          let api = open_default dir in
          Fun.protect ~finally:(fun () -> close_api api)
            (fun () ->
              match
                Api.holds_now api (Api.fluent_pattern_of_neo_d_fluent f)
              with
              | Ok (Some _) -> ()
              | Ok None ->
                  Alcotest.fail "recovery mode lost the intact memory"
              | Error e ->
                  Alcotest.failf "holds_now: %s"
                    (Neodymem_error.to_string e))))

let () =
  Alcotest.run "neodymem-backpressure"
    [
      "writer back-pressure", [
        Alcotest.test_case "remember rejected, no residue" `Quick
          test_remember_rejected;
        Alcotest.test_case "begin_episode rejected" `Quick
          test_begin_episode_rejected;
        Alcotest.test_case "forget rejected preserves memory" `Quick
          test_forget_rejected_preserves_memory;
        Alcotest.test_case "retract rejected preserves memory" `Quick
          test_retract_rejected_preserves_memory;
      ];
      "replay corruption", [
        Alcotest.test_case "corrupt remember record fails open" `Quick
          test_replay_corrupt_remember_record;
      ];
    ]
