(* §16.3: neodymem CLI.
   M0: `init`, `daemon` (no-op RPC).
   M2: `inspect` (classify an entity), `extend-tbox` (register
       extension concepts under the v1 top ontology). *)

open Cmdliner

(* §22.4: top.dl content embedded in the binary so `init` can
   write it into the substrate without depending on a particular
   install layout.  Mirrors ontology/top.dl in the source tree. *)
let embedded_top_dl = {|;; Neodymem v1 top ontology (§8.4).
;; This file is loaded by Dl.load_tbox at substrate startup.
;; Specialization concepts may be added beneath these via
;; `neodymem extend-tbox`; the 13 axioms below are pinned.

(tbox
  (subsumes Episode    (some has_outcome Outcome))
  (subsumes Belief     (some has_label AssumptionLabel))
  (subsumes Belief     (some asserts_proposition Proposition))
  (subsumes Justification (some justifies Belief))
  (subsumes Event      (some happens_at Time))
  (subsumes Fluent     (some predicate_arity_at_least_1 Top))
  (subsumes Skill      (some has_signature LambdaRToolType))
  (subsumes Skill      (and (some has_pre  FluentPattern)
                            (some has_post FluentPattern)))
  (subsumes Mop        (some defines_skill_template Skill))
  (subsumes Agent      (and Top (not Object)))
  (subsumes Object     (and Top (not Agent)))
  (subsumes Role       (and (some role_of Event)
                            (some role_filler Top)))
  (subsumes Context    (some defines_world AssumptionSet))
  (disjoint Agent Object)
  (disjoint RealContext HypotheticalContext))
|}

let write_top_dl ~dir =
  let path = Filename.concat dir "ontology/top.dl" in
  let oc = open_out path in
  output_string oc embedded_top_dl;
  close_out oc

let init_cmd =
  let dir =
    let doc = "Substrate directory to initialize." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"DIR" ~doc)
  in
  let run dir =
    try
      Neodymem_store.Store.init_dir ~dir;
      write_top_dl ~dir;
      Printf.printf "Initialized neodymem substrate at %s\n" dir;
      `Ok 0
    with Failure msg ->
      Printf.eprintf "neodymem init: %s\n" msg;
      `Error (false, msg)
  in
  let info = Cmd.info "init" ~doc:"Create a fresh neodymem substrate directory." in
  Cmd.v info Term.(ret (const run $ dir))

(* §16.2: JSON-RPC 2.0 daemon.  M10-C: per-connection serial dispatch
   through [Neodymem_api.Wire.dispatch] over a single shared [Api.t].  Pipelining
   is supported within a connection (request submission order is
   preserved); inter-connection concurrency lives behind an [Api]
   mutex so the substrate's non-thread-safe state stays consistent.

   Max-message-bytes (default 16 MiB per §16.2): each newline-delimited
   frame is read with a bounded buffer; a frame exceeding the cap is
   answered with [Wire_message_too_large] and the connection is
   dropped.

   Slow-client back-pressure (M10-C-minimal): writes are flushed
   per-response; SIGPIPE is ignored so a disappearing client doesn't
   crash the daemon.  The §16.2 ring-buffer-with-block-window scheme
   lands in M10-C.2 once the io path moves to non-blocking sockets. *)

let api_mutex = Mutex.create ()

let daemon_cmd =
  let dir =
    let doc = "Substrate directory." in
    Arg.(required & opt (some string) None & info ["dir"; "d"] ~docv:"DIR" ~doc)
  in
  let socket_path =
    let doc = "Unix domain socket path for JSON-RPC." in
    Arg.(value & opt string "/tmp/neodymem.sock"
         & info ["socket"; "s"] ~docv:"PATH" ~doc)
  in
  let map_size_gib =
    let doc = "LMDB map size in GiB (default 64)." in
    Arg.(value & opt int 64 & info ["lmdb-map-size-gib"] ~docv:"N" ~doc)
  in
  let max_message_bytes =
    let doc = "Per-frame max bytes (§16.2 default 16 MiB)." in
    Arg.(value & opt int (16 * 1024 * 1024)
         & info ["rpc-max-message-bytes"] ~docv:"N" ~doc)
  in
  let tracing_sample_pct =
    let doc = "§16.7 [tracing-sample-pct]: percent of RPCs to trace \
               (0 disables, 100 traces all)." in
    Arg.(value & opt int 1 & info ["tracing-sample-pct"] ~docv:"PCT" ~doc)
  in
  let tracing_otlp_endpoint =
    let doc = "§16.7 [tracing-otlp-endpoint]: OTLP/HTTP endpoint for \
               span export (empty disables; HTTP transport pending; \
               see Tracing.set_exporter for in-process wiring)." in
    Arg.(value & opt string "" & info ["tracing-otlp-endpoint"] ~docv:"URL" ~doc)
  in
  let max_connections =
    let doc = "Maximum concurrent client connections.  Connects beyond \
               the cap are refused with a JSON-RPC error line and \
               closed (one thread per connection: without a cap a stuck \
               client fleet exhausts daemon threads and fds)." in
    Arg.(value & opt int 64 & info ["max-connections"] ~docv:"N" ~doc)
  in
  let idle_timeout_s =
    let doc = "Per-connection idle timeout in seconds (SO_RCVTIMEO on \
               the client socket): a connection that sends nothing for \
               this long is dropped, freeing its thread.  0 disables." in
    Arg.(value & opt float 300.0 & info ["idle-timeout-s"] ~docv:"SECS" ~doc)
  in
  let run dir socket_path map_size_gib max_message_bytes
          tracing_sample_pct tracing_otlp_endpoint
          max_connections idle_timeout_s =
    let stop = ref false in
    let handle_signal _ = stop := true in
    Sys.set_signal Sys.sigint (Sys.Signal_handle handle_signal);
    Sys.set_signal Sys.sigterm (Sys.Signal_handle handle_signal);
    Sys.set_signal Sys.sigpipe Sys.Signal_ignore;

    Neodymem_tracing.Tracing.set_sample_pct tracing_sample_pct;
    let otlp_flush =
      if tracing_otlp_endpoint = "" then None
      else
        match Neodymem_tracing.Otlp_http.create
                ~endpoint:tracing_otlp_endpoint () with
        | None ->
            Printf.eprintf
              "neodymem daemon: tracing-otlp-endpoint=%S did not parse \
               (expected http://host:port[/path]); tracing disabled\n%!"
              tracing_otlp_endpoint;
            None
        | Some (_handle, callback, flush) ->
            Neodymem_tracing.Tracing.set_exporter callback;
            Printf.printf
              "neodymem daemon: tracing → %s (sample-pct=%d)\n%!"
              tracing_otlp_endpoint tracing_sample_pct;
            Some flush
    in

    match Neodymem_api.Api.create ~dir
            ~map_size_gib:(Int64.of_int map_size_gib) with
    | Error e ->
        Printf.eprintf "neodymem daemon: Api.create failed: %s\n"
          (Neodymem_core.Neodymem_error.to_string e);
        2
    | Ok api ->
        Printf.printf "neodymem daemon: opened %s, listening on %s\n%!"
          dir socket_path;
        (try Unix.unlink socket_path with Unix.Unix_error _ -> ());
        let server_fd = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
        Unix.bind server_fd (Unix.ADDR_UNIX socket_path);
        Unix.listen server_fd 8;
        let conn_counter = ref 0 in
        let active_conns = ref 0 in
        let conns_mtx = Mutex.create () in
        (* §16.2: one OS thread per accepted connection.  The accept
           loop must NOT run [serve_connection] inline: that handler
           blocks until its client disconnects, so an inline call would
           freeze every other client behind the first.  We hand the
           accepted fd to a fresh [Thread.create] (threads.posix is
           linked) and immediately loop back to [accept].  Each handler
           thread owns its fd and closes it on exit; the shared
           [api_mutex] (held exception-safely inside the handler)
           serializes substrate mutations across the threads.

           Two bounds keep the thread-per-connection model finite:
           [max_connections] caps concurrent handlers (over-cap connects
           get a JSON-RPC error line and a close), and [idle_timeout_s]
           sets SO_RCVTIMEO on each client socket so a silent client's
           read eventually raises and releases its thread + fd. *)
        let handle_conn client_fd conn_id () =
          Fun.protect
            ~finally:(fun () ->
              (try Unix.close client_fd with _ -> ());
              Mutex.lock conns_mtx;
              decr active_conns;
              Mutex.unlock conns_mtx)
            (fun () ->
              let ic = Unix.in_channel_of_descr client_fd in
              let oc = Unix.out_channel_of_descr client_fd in
              try
                Neodymem_api.Server.serve_connection
                  ~api ~conn_id ~cap:max_message_bytes ~mutex:api_mutex ic oc
              with exn ->
                Printf.eprintf "neodymem daemon: conn %s error: %s\n%!"
                  conn_id (Printexc.to_string exn))
        in
        let serve_one () =
          let client_fd, _ = Unix.accept server_fd in
          let admitted =
            Mutex.lock conns_mtx;
            let ok = !active_conns < max_connections in
            if ok then incr active_conns;
            Mutex.unlock conns_mtx;
            ok
          in
          if not admitted then begin
            Printf.eprintf
              "neodymem daemon: refusing connection (max-connections=%d)\n%!"
              max_connections;
            (try
               let msg =
                 Printf.sprintf
                   "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":\
                    {\"code\":-32097,\"message\":\
                    \"server at max-connections (%d)\"}}\n"
                   max_connections
               in
               ignore (Unix.write_substring client_fd msg 0
                         (String.length msg))
             with _ -> ());
            (try Unix.close client_fd with _ -> ())
          end else begin
            incr conn_counter;
            let conn_id = Printf.sprintf "c%d" !conn_counter in
            if idle_timeout_s > 0.0 then
              (try Unix.setsockopt_float client_fd Unix.SO_RCVTIMEO
                     idle_timeout_s
               with _ -> ());
            (* If the thread cannot be spawned (OS thread exhaustion),
               release the slot we just took and drop the fd; otherwise
               the cap leaks one slot per failure until no client can
               ever connect again. *)
            match Thread.create (handle_conn client_fd conn_id) () with
            | (_ : Thread.t) -> ()
            | exception exn ->
                Mutex.lock conns_mtx;
                decr active_conns;
                Mutex.unlock conns_mtx;
                (try Unix.close client_fd with _ -> ());
                Printf.eprintf
                  "neodymem daemon: could not spawn handler for %s: %s\n%!"
                  conn_id (Printexc.to_string exn)
          end
        in
        Printf.printf "neodymem daemon: ready (Ctrl-C to stop)\n%!";
        while not !stop do
          try serve_one ()
          with
          | Unix.Unix_error (Unix.EINTR, _, _) -> ()
          | exn ->
              Printf.eprintf "neodymem daemon: accept error: %s\n%!"
                (Printexc.to_string exn)
        done;
        Printf.printf "\nneodymem daemon: shutting down\n%!";
        (* Drain pending OTLP spans before close so a graceful shutdown
           doesn't lose telemetry. *)
        (match otlp_flush with Some f -> f () | None -> ());
        Unix.close server_fd;
        (try Unix.unlink socket_path with Unix.Unix_error _ -> ());
        (match Neodymem_api.Api.close api with Ok () -> () | Error _ -> ());
        0
  in
  let info = Cmd.info "daemon" ~doc:"Start the neodymem JSON-RPC daemon." in
  Cmd.v info Term.(const run $ dir $ socket_path $ map_size_gib
                          $ max_message_bytes
                          $ tracing_sample_pct $ tracing_otlp_endpoint
                          $ max_connections $ idle_timeout_s)

(* §20.3 M2 runnable: `inspect <entity_id>` prints classified concepts. *)
let inspect_cmd =
  let dir =
    let doc = "Substrate directory." in
    Arg.(required & opt (some string) None & info ["dir"; "d"] ~docv:"DIR" ~doc)
  in
  let abox_path =
    let doc = "ABox file (S-expr); see DL_ABOX format." in
    Arg.(required & opt (some string) None & info ["abox"] ~docv:"FILE" ~doc)
  in
  let entity =
    let doc = "Entity id to classify." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"ENTITY_ID" ~doc)
  in
  let run dir abox_path entity =
    try
      let onto_dir = Filename.concat dir "ontology" in
      let tbox = Neodymem_dl.Dl.load_full_tbox ~dir:onto_dir in
      let abox = Neodymem_dl.Dl.load_abox_file abox_path in
      let cs = Neodymem_dl.Dl.classify ~tbox ~abox entity in
      let names =
        List.filter_map (function
          | Neodymem_dl.Dl_types.C_atom s -> Some s
          | _ -> None) cs
      in
      let names = List.sort String.compare names in
      Printf.printf "entity %s classified as:\n" entity;
      List.iter (fun n -> Printf.printf "  %s\n" n) names;
      `Ok 0
    with
    | Neodymem_dl.Dl_types.Dl_error msg ->
        Printf.eprintf "neodymem inspect: dl error: %s\n" msg;
        `Error (false, msg)
    | Sys_error msg ->
        Printf.eprintf "neodymem inspect: %s\n" msg;
        `Error (false, msg)
  in
  let info = Cmd.info "inspect"
    ~doc:"Classify an entity against the top ontology + extensions."
  in
  Cmd.v info Term.(ret (const run $ dir $ abox_path $ entity))

(* §4.8 / §21.1: extend-tbox <file>: register extension concepts. *)
let extend_tbox_cmd =
  let dir =
    let doc = "Substrate directory." in
    Arg.(required & opt (some string) None & info ["dir"; "d"] ~docv:"DIR" ~doc)
  in
  let file =
    let doc = "Extension axioms file (S-expr)." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"FILE" ~doc)
  in
  let run dir file =
    try
      let onto_ext_dir = Filename.concat dir "ontology/extensions" in
      if not (Sys.file_exists onto_ext_dir) then Unix.mkdir onto_ext_dir 0o700;
      let s = Neodymem_dl.Dl.read_file file in
      let new_axioms = Neodymem_dl.Dl_parse.parse_axiom_decls s in
      let new_atoms =
        List.fold_left (fun acc (sub, sup) ->
          Neodymem_dl.Dl.atoms_of
            (Neodymem_dl.Dl.atoms_of acc sub) sup) [] new_axioms
      in
      List.iter (fun name ->
        if Neodymem_core.Top_ontology.of_string name = None then
          match Neodymem_core.Top_ontology.add name with
          | Ok _ -> Printf.printf "registered: %s\n" name
          | Error `Already_registered -> ()
          | Error `Reserved_name -> ()
      ) new_atoms;
      (* Persist: copy the file into ontology/extensions/<n>.dl
         using the next free numeric prefix so re-load order is
         deterministic (I-DL-4). *)
      let existing = Sys.readdir onto_ext_dir in
      let next_n =
        Array.fold_left (fun acc f ->
          try
            let stem = Filename.remove_extension f in
            max acc (1 + int_of_string stem)
          with _ -> acc
        ) 0 existing
      in
      let dest = Filename.concat onto_ext_dir
        (Printf.sprintf "%04d.dl" next_n) in
      let oc = open_out dest in
      output_string oc s;
      close_out oc;
      Printf.printf "wrote %s\n" dest;
      `Ok 0
    with
    | Neodymem_dl.Dl_types.Dl_error msg ->
        Printf.eprintf "neodymem extend-tbox: %s\n" msg;
        `Error (false, msg)
    | Sys_error msg ->
        Printf.eprintf "neodymem extend-tbox: %s\n" msg;
        `Error (false, msg)
  in
  let info = Cmd.info "extend-tbox"
    ~doc:"Register specialization concepts under the v1 top ontology."
  in
  Cmd.v info Term.(ret (const run $ dir $ file))

(* §20.3 M3/M4 runnable: `recall <query> --k 8 --seed-file <path>`.

   Without M9 entity extraction we have no live belief store, so the
   runnable accepts a tab-separated seed file.  Two shapes accepted:

     belief_id<TAB>text...                       (* 2-col, M3 *)
     belief_id<TAB>predicate<TAB>text...         (* 3-col, M4 *)

   M3 mode (--expand-budget 0, the default) only runs ANN.  When
   --expand-budget > 0, each seed is also registered as an Ec.event
   under [predicate] (default "seed") so Spread.activate has a graph
   to walk; the pipeline becomes recall ▷ expand ▷ identity-filter
   per §12.4. *)
let recall_cmd =
  let query =
    let doc = "Free-text query." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"QUERY" ~doc)
  in
  let k =
    let doc = "Top-K to return." in
    Arg.(value & opt int 8 & info ["k"] ~docv:"N" ~doc)
  in
  let seed_file =
    let doc = "TSV file: <belief_id>\\t[<predicate>\\t]<text> per line." in
    Arg.(required & opt (some string) None
         & info ["seed-file"] ~docv:"FILE" ~doc)
  in
  let expand_budget =
    let doc = "Spread.activate budget; 0 disables expand (M3 mode)." in
    Arg.(value & opt int 0 & info ["expand-budget"] ~docv:"N" ~doc)
  in
  let threshold =
    let doc = "Spread activation cutoff." in
    Arg.(value & opt float 0.1 & info ["threshold"] ~docv:"F" ~doc)
  in
  let neighbour_cap =
    let doc = "Per-node fan-out cap during Spread expansion." in
    Arg.(value & opt int 64 & info ["neighbour-cap"] ~docv:"N" ~doc)
  in
  let run query k seed_file expand_budget threshold neighbour_cap =
    try
      Neodymem_retrieve.Ann.clear ();
      let atms = Neodymem_atms.Atms.create () in
      let ec   = Neodymem_ec.Ec.create atms in
      let aid  = Neodymem_atms.Atms.add_assumption atms {
        aid = -1;
        source = User_assertion;
        original_source = User_assertion;
        confidence = 1.0;
        introduced_at = Neodymem_core.Time.now ();
      } in
      let real_ctx = Neodymem_atms.Atms.real_context_id in
      let ic = open_in seed_file in
      let n = ref 0 in
      let lineno = ref 0 in
      let skipped = ref 0 in
      Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
        try
          while true do
            let line = input_line ic in
            incr lineno;
            if String.length line > 0 then begin
              let parts = String.split_on_char '\t' line in
              match parts with
              | bid :: rest when bid <> "" ->
                  let predicate, text =
                    match rest with
                    | [text] -> "seed", text
                    | pred :: text_parts ->
                        pred, String.concat "\t" text_parts
                    | [] ->
                        incr skipped;
                        Printf.eprintf
                          "neodymem recall: skipping line %d (no TAB)\n" !lineno;
                        "seed", ""
                  in
                  if text <> "" then begin
                    let v = !Neodymem_retrieve.Embedding.embed text in
                    Neodymem_retrieve.Ann.add ~bid ~vector:v;
                    if expand_budget > 0 then begin
                      let ev : Neodymem_ec.Ec.event = {
                        event_id = bid;
                        kind = Neodymem_ec.Ec.Init;
                        fluent = { predicate; args = [A_string text] };
                        value = None;
                        at = Neodymem_core.Time.now ();
                        ctx = real_ctx;
                        label = [Neodymem_atms.Assumption_set.of_list [aid]];
                      } in
                      Neodymem_ec.Ec.append ec ev
                    end;
                    incr n
                  end
              | _ ->
                  incr skipped;
                  Printf.eprintf
                    "neodymem recall: skipping line %d (empty bid or no TAB)\n"
                    !lineno
            end
          done
        with End_of_file -> ());
      Printf.printf "indexed %d seed entries (skipped %d malformed lines)\n"
        !n !skipped;
      let hits = Neodymem_retrieve.Retrieve.recall ~query ~k () in
      let hits =
        if expand_budget > 0 then begin
          Printf.printf "expand ~budget:%d ~threshold:%.3f via Spread\n"
            expand_budget threshold;
          Neodymem_retrieve.Retrieve.expand
            ~atms ~ec ~ctx:real_ctx
            ~budget:expand_budget ~threshold ~neighbour_cap
            hits
        end else hits
      in
      Printf.printf "recall '%s' (k=%d):\n" query k;
      List.iter (fun (bid, score) ->
        Printf.printf "  %s\t%.6f\n" bid score
      ) hits;
      `Ok 0
    with Sys_error msg ->
      Printf.eprintf "neodymem recall: %s\n" msg;
      `Error (false, msg)
  in
  let info = Cmd.info "recall"
    ~doc:"ANN-recall over a TSV seed corpus (M3 runnable subset)."
  in
  Cmd.v info Term.(ret (const run $ query $ k $ seed_file
                        $ expand_budget $ threshold $ neighbour_cap))

(* §16.3: RPC-backed CLI subcommands.

   Each subcommand opens a fresh Unix-socket connection, runs the
   §16.5 handshake, sends one method, prints the result, and
   disconnects.  Errors print to stderr and the process exits with
   a non-zero code so shell scripts can detect failure. *)

let socket_arg =
  let doc = "Daemon Unix socket path." in
  Arg.(value & opt string "/tmp/neodymem.sock"
       & info ["socket"; "s"] ~docv:"PATH" ~doc)

(* Tiny S-expression-ish parser for [holds-now] / [valid-range]
   patterns.  Accepts:
     (predicate)
     (predicate arg1 arg2 ...)
   where each arg is one of:
     "string"   -> A_string "string"
     42         -> A_int 42L
     ULID-like  -> A_entity (the bare token)
   The §16.3 spec uses a `(predicate args...)` literal form on the
   CLI; this parser is intentionally minimal to match the CLI binding
   docs and not a general s-expr reader. *)
let parse_pattern s =
  let s = String.trim s in
  let n = String.length s in
  if n < 2 || s.[0] <> '(' || s.[n - 1] <> ')'
  then None
  else
    let inner = String.trim (String.sub s 1 (n - 2)) in
    if inner = "" then None
    else
      let tokens = String.split_on_char ' ' inner
                   |> List.filter (fun x -> x <> "") in
      match tokens with
      | [] -> None
      | pred :: rest ->
          let mk_arg tok =
            let l = String.length tok in
            if l >= 2 && tok.[0] = '"' && tok.[l - 1] = '"' then
              `Assoc [ "kind", `String "string";
                       "value", `String (String.sub tok 1 (l - 2)) ]
            else
              match int_of_string_opt tok with
              | Some i ->
                  `Assoc [ "kind", `String "int";
                           "value", `String (string_of_int i) ]
              | None ->
                  `Assoc [ "kind", `String "id"; "value", `String tok ]
          in
          let args = List.map mk_arg rest in
          Some (`Assoc [ "predicate", `String pred;
                         "args", `List args ])

let print_error_and_exit (e : Neodymem_core.Neodymem_error.t) =
  Printf.eprintf "neodymem: %s\n" (Neodymem_core.Neodymem_error.to_string e);
  exit 1

let with_client socket_path f =
  match Neodymem_api.Client.connect ~socket_path with
  | Error e -> print_error_and_exit e
  | Ok t ->
      let r = f t in
      Neodymem_api.Client.close t;
      r

let holds_now_cmd =
  let pattern_arg =
    let doc = "Pattern S-expression: (predicate args...)" in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"PATTERN" ~doc)
  in
  let run socket_path pattern =
    match parse_pattern pattern with
    | None ->
        Printf.eprintf "neodymem holds-now: malformed pattern\n";
        exit 1
    | Some p ->
        with_client socket_path (fun t ->
          match Neodymem_api.Client.call t
                  ~method_:"neodymem.v1.holds_now"
                  ~params:(`Assoc [ "pattern", p ])
          with
          | Error e -> print_error_and_exit e
          | Ok r ->
              print_endline (Yojson.Safe.pretty_to_string r);
              0)
  in
  let info = Cmd.info "holds-now" ~doc:"Query current truth of a fluent pattern." in
  Cmd.v info Term.(const run $ socket_arg $ pattern_arg)

let valid_range_cmd =
  let pattern_arg =
    let doc = "Pattern S-expression: (predicate args...)" in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"PATTERN" ~doc)
  in
  let run socket_path pattern =
    match parse_pattern pattern with
    | None ->
        Printf.eprintf "neodymem valid-range: malformed pattern\n";
        exit 1
    | Some p ->
        with_client socket_path (fun t ->
          match Neodymem_api.Client.call t
                  ~method_:"neodymem.v1.valid_range"
                  ~params:(`Assoc [ "pattern", p ])
          with
          | Error e -> print_error_and_exit e
          | Ok r ->
              print_endline (Yojson.Safe.pretty_to_string r);
              0)
  in
  let info = Cmd.info "valid-range"
    ~doc:"List intervals when the pattern was holding." in
  Cmd.v info Term.(const run $ socket_arg $ pattern_arg)

let recall_rpc_cmd =
  let query_arg =
    let doc = "Free-text query." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"QUERY" ~doc)
  in
  let k_arg =
    let doc = "Top-K to return." in
    Arg.(value & opt int 8 & info ["k"] ~docv:"N" ~doc)
  in
  let run socket_path query k =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.recall"
              ~params:(`Assoc [ "query", `String query; "k", `Int k ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  (* §16.3 names this command "recall" too, but our M3 runnable is
     also "recall"; we expose the RPC-backed one as "recall-rpc" to
     avoid shadowing.  The M3 runnable ships its own seed-file mode
     that doesn't talk to a daemon. *)
  let info = Cmd.info "recall-rpc"
    ~doc:"Daemon-backed retrieve.recall over the live store." in
  Cmd.v info Term.(const run $ socket_arg $ query_arg $ k_arg)

let remember_cmd =
  let utt_arg =
    let doc = "Utterance text to remember (free-form natural language)." in
    Arg.(required & pos 0 (some string) None
         & info [] ~docv:"UTTERANCE" ~doc)
  in
  let hint_arg =
    let doc = "Optional top-ontology concept hint." in
    Arg.(value & opt (some string) None
         & info ["type-hint"] ~docv:"CONCEPT" ~doc)
  in
  let run socket_path utterance type_hint =
    with_client socket_path (fun t ->
      let params =
        let base = ["utterance", `String utterance] in
        match type_hint with
        | None -> base
        | Some h -> base @ ["type_hint", `String h]
      in
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.remember"
              ~params:(`Assoc params)
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          (match r with
           | `Assoc fs ->
               (match List.assoc_opt "memory_id" fs with
                | Some (`String mid) -> Printf.printf "%s\n" mid; 0
                | _ -> print_endline (Yojson.Safe.to_string r); 0)
           | _ -> print_endline (Yojson.Safe.to_string r); 0))
  in
  let info = Cmd.info "remember"
    ~doc:"Remember an utterance (routes through the AMR sidecar; \
          requires a daemon-attached driver)." in
  Cmd.v info Term.(const run $ socket_arg $ utt_arg $ hint_arg)

let forget_cmd =
  let mid_arg =
    let doc = "Memory id to forget." in
    Arg.(required & pos 0 (some string) None
         & info [] ~docv:"MEMORY_ID" ~doc)
  in
  let run socket_path mid =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.forget"
              ~params:(`Assoc [ "memory_id", `String mid ])
      with
      | Error e -> print_error_and_exit e
      | Ok _ -> Printf.printf "ok\n"; 0)
  in
  let info = Cmd.info "forget"
    ~doc:"Forget a memory by id (idempotent on absent per I-API-1)." in
  Cmd.v info Term.(const run $ socket_arg $ mid_arg)

let retract_cmd =
  let mid_arg =
    let doc = "Memory id to retract." in
    Arg.(required & pos 0 (some string) None
         & info [] ~docv:"MEMORY_ID" ~doc)
  in
  let reason_arg =
    let doc = "Reason for retraction (audit-logged)." in
    Arg.(required & opt (some string) None
         & info ["reason"] ~docv:"TEXT" ~doc)
  in
  let run socket_path mid reason =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.retract"
              ~params:(`Assoc [ "memory_id", `String mid;
                                "reason", `String reason ])
      with
      | Error e -> print_error_and_exit e
      | Ok _ -> Printf.printf "ok\n"; 0)
  in
  let info = Cmd.info "retract"
    ~doc:"Retract a memory with a reason (errors on unknown mid)." in
  Cmd.v info Term.(const run $ socket_arg $ mid_arg $ reason_arg)

let begin_episode_cmd =
  let name_arg =
    let doc = "Episode name." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"NAME" ~doc)
  in
  let run socket_path name =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.begin_episode"
              ~params:(`Assoc [ "name", `String name ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "begin-episode" ~doc:"Open a new episode." in
  Cmd.v info Term.(const run $ socket_arg $ name_arg)

let end_episode_cmd =
  let eid_arg =
    let doc = "Episode id." in
    Arg.(required & pos 0 (some string) None
         & info [] ~docv:"EPISODE_ID" ~doc)
  in
  let outcome_arg =
    let doc = "Outcome kind: success | failure | partial | aborted | unknown." in
    Arg.(value & opt string "success"
         & info ["outcome"] ~docv:"KIND" ~doc)
  in
  let run socket_path eid outcome =
    let ok_kind =
      match String.lowercase_ascii outcome with
      | "success" -> "Success"
      | "failure" -> "Failure"
      | "partial" -> "Partial"
      | "aborted" -> "Aborted"
      | "unknown" -> "Unknown"
      | _ -> "Unknown"
    in
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.end_episode"
              ~params:(`Assoc [ "episode_id", `String eid;
                                "outcome_kind", `String ok_kind ])
      with
      | Error e -> print_error_and_exit e
      | Ok _ -> Printf.printf "ok\n"; 0)
  in
  let info = Cmd.info "end-episode" ~doc:"Close an open episode." in
  Cmd.v info Term.(const run $ socket_arg $ eid_arg $ outcome_arg)

(* §16.3: hypothetical/why CLI commands.  These build on the
   M10-A.3a wire dispatcher entries. *)

let assume_cmd =
  let pattern_arg =
    let doc = "Proposition fluent: (predicate args...).  Encoded as P_holds." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"PATTERN" ~doc)
  in
  let confidence_arg =
    let doc = "Assumption confidence in [0,1]." in
    Arg.(value & opt float 1.0 & info ["confidence"] ~docv:"F" ~doc)
  in
  let run socket_path pattern confidence =
    match parse_pattern pattern with
    | None ->
        Printf.eprintf "neodymem assume: malformed pattern\n"; exit 1
    | Some p ->
        let prop_j =
          `Assoc [ "kind", `String "holds"; "fluent", p ] in
        with_client socket_path (fun t ->
          match Neodymem_api.Client.call t
                  ~method_:"neodymem.v1.assume"
                  ~params:(`Assoc [ "proposition", prop_j;
                                    "confidence", `Float confidence ])
          with
          | Error e -> print_error_and_exit e
          | Ok r ->
              print_endline (Yojson.Safe.pretty_to_string r);
              0)
  in
  let info = Cmd.info "assume"
    ~doc:"Fork a hypothetical context with a P_holds proposition." in
  Cmd.v info Term.(const run $ socket_arg $ pattern_arg $ confidence_arg)

let holds_in_cmd =
  let ctx_arg =
    let doc = "Hypothetical context_id (from `assume`)." in
    Arg.(required & opt (some string) None
         & info ["ctx"] ~docv:"CTX_ID" ~doc)
  in
  let pattern_arg =
    let doc = "Pattern S-expression: (predicate args...)" in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"PATTERN" ~doc)
  in
  let run socket_path ctx pattern =
    match parse_pattern pattern with
    | None ->
        Printf.eprintf "neodymem holds-in: malformed pattern\n"; exit 1
    | Some p ->
        with_client socket_path (fun t ->
          match Neodymem_api.Client.call t
                  ~method_:"neodymem.v1.holds_in"
                  ~params:(`Assoc [ "context_id", `String ctx;
                                    "pattern", p ])
          with
          | Error e -> print_error_and_exit e
          | Ok r ->
              print_endline (Yojson.Safe.pretty_to_string r);
              0)
  in
  let info = Cmd.info "holds-in"
    ~doc:"Query truth in a hypothetical context." in
  Cmd.v info Term.(const run $ socket_arg $ ctx_arg $ pattern_arg)

let would_conflict_cmd =
  let ctx_arg =
    let doc = "Hypothetical context_id." in
    Arg.(required & opt (some string) None
         & info ["ctx"] ~docv:"CTX_ID" ~doc)
  in
  let run socket_path ctx =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.would_conflict_on_commit"
              ~params:(`Assoc [ "context_id", `String ctx ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "would-conflict-on-commit"
    ~doc:"List parent-belief conflicts a commit would retract/fail/defer on." in
  Cmd.v info Term.(const run $ socket_arg $ ctx_arg)

let commit_cmd =
  let ctx_arg =
    let doc = "Hypothetical context_id." in
    Arg.(required & opt (some string) None
         & info ["ctx"] ~docv:"CTX_ID" ~doc)
  in
  let on_conflict_arg =
    let doc = "On conflict: retract | fail | defer." in
    Arg.(value & opt string "retract"
         & info ["on-conflict"] ~docv:"KIND" ~doc)
  in
  let run socket_path ctx on_conflict =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.commit"
              ~params:(`Assoc [ "context_id", `String ctx;
                                "on_conflict", `String on_conflict ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "commit"
    ~doc:"Promote a hypothetical context's assumptions to Real." in
  Cmd.v info Term.(const run $ socket_arg $ ctx_arg $ on_conflict_arg)

(* §16.1 / §15.3 / §16.3: TOCTOU-safe commit subcommand.  The user
   passes the previously-observed conflict tuples as JSON on stdin
   (or `-`); the CLI forwards them as-is so the daemon's
   commit_with_recheck can compare against the live conflicts and
   error with Commit_conflict_changed if they drifted. *)
let commit_with_recheck_cmd =
  let ctx_arg =
    let doc = "Hypothetical context_id." in
    Arg.(required & opt (some string) None
         & info ["ctx"] ~docv:"CTX_ID" ~doc)
  in
  let on_conflict_arg =
    let doc = "On conflict: retract | fail | defer." in
    Arg.(value & opt string "retract"
         & info ["on-conflict"] ~docv:"KIND" ~doc)
  in
  let observed_path_arg =
    let doc = "Path to a JSON file containing the conflicts_observed \
               list (or '-' for stdin); see §16.2.  An empty list \
               (default) is acceptable when the caller asserts no \
               prior conflict reading." in
    Arg.(value & opt string "" & info ["observed-from"] ~docv:"PATH" ~doc)
  in
  let run socket_path ctx on_conflict observed_path =
    let observed_j =
      if observed_path = "" then `List []
      else if observed_path = "-" then
        Yojson.Safe.from_channel stdin
      else
        Yojson.Safe.from_file observed_path
    in
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.commit_with_recheck"
              ~params:(`Assoc [
                "context_id", `String ctx;
                "on_conflict", `String on_conflict;
                "conflicts_observed", observed_j ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "commit-with-recheck"
    ~doc:"Promote a context iff the live conflict set still matches \
          --observed-from (TOCTOU-safe)." in
  Cmd.v info Term.(const run $ socket_arg $ ctx_arg
                          $ on_conflict_arg $ observed_path_arg)

let invoke_skill_cmd =
  let sid_arg =
    let doc = "Skill id." in
    Arg.(required & pos 0 (some string) None & info [] ~docv:"SKILL_ID" ~doc)
  in
  let args_path_arg =
    let doc = "Path to a JSON file (or '-' for stdin) holding the \
               args list per §16.2: each element is a tagged value \
               object {kind, value, refinements?}." in
    Arg.(value & opt string "" & info ["args-from"] ~docv:"PATH" ~doc)
  in
  let run socket_path sid args_path =
    let args_j =
      if args_path = "" then `List []
      else if args_path = "-" then Yojson.Safe.from_channel stdin
      else Yojson.Safe.from_file args_path
    in
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.invoke_skill"
              ~params:(`Assoc [
                "skill_id", `String sid;
                "args", args_j;
                "slot_refinements", `List [];
                "slot_names", `List [] ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "invoke-skill"
    ~doc:"Invoke a registered skill via the §14.2 reducer." in
  Cmd.v info Term.(const run $ socket_arg $ sid_arg $ args_path_arg)

let diff_cmd =
  let ctx_a =
    let doc = "First context_id." in
    Arg.(required & opt (some string) None
         & info ["ctx-a"; "a"] ~docv:"CTX_ID" ~doc)
  in
  let ctx_b =
    let doc = "Second context_id." in
    Arg.(required & opt (some string) None
         & info ["ctx-b"; "b"] ~docv:"CTX_ID" ~doc)
  in
  let run socket_path a b =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.diff"
              ~params:(`Assoc [ "ctx_a", `String a; "ctx_b", `String b ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "diff" ~doc:"Symmetric focus diff of two contexts." in
  Cmd.v info Term.(const run $ socket_arg $ ctx_a $ ctx_b)

let why_cmd =
  let mid_arg =
    let doc = "Memory id to explain." in
    Arg.(required & pos 0 (some string) None
         & info [] ~docv:"MEMORY_ID" ~doc)
  in
  let caller_kind_arg =
    let doc = "Caller context kind: Real (default) or Hypothetical." in
    Arg.(value & opt string "Real"
         & info ["caller-kind"] ~docv:"KIND" ~doc)
  in
  let run socket_path mid caller_kind =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.why"
              ~params:(`Assoc [ "memory_id", `String mid;
                                "caller_ctx_kind", `String caller_kind ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "why"
    ~doc:"Explain a memory: returns the redacted-or-direct justification node." in
  Cmd.v info Term.(const run $ socket_arg $ mid_arg $ caller_kind_arg)

let conflicts_with_cmd =
  let mid_arg =
    let doc = "Memory id whose conflicts to enumerate." in
    Arg.(required & pos 0 (some string) None
         & info [] ~docv:"MEMORY_ID" ~doc)
  in
  let run socket_path mid =
    with_client socket_path (fun t ->
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.conflicts_with"
              ~params:(`Assoc [ "memory_id", `String mid ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "conflicts-with"
    ~doc:"List memory ids whose assumptions are nogood-incident with \
          the given mid (§16.1 conflicts_with)." in
  Cmd.v info Term.(const run $ socket_arg $ mid_arg)

let expand_conflicts_cmd =
  let seeds_arg =
    let doc = "Seed memory ids (comma-separated)." in
    Arg.(required & opt (some string) None
         & info ["seeds"] ~docv:"MID,MID,..." ~doc)
  in
  let budget_arg =
    let doc = "Visit budget (capped at expand_max_budget = 8192)." in
    Arg.(value & opt int 64 & info ["budget"] ~docv:"N" ~doc)
  in
  let run socket_path seeds_csv budget =
    with_client socket_path (fun t ->
      let seeds = String.split_on_char ',' seeds_csv in
      match Neodymem_api.Client.call t
              ~method_:"neodymem.v1.expand_conflicts"
              ~params:(`Assoc [
                "seeds", `List (List.map (fun s -> `String s) seeds);
                "budget", `Int budget ])
      with
      | Error e -> print_error_and_exit e
      | Ok r ->
          print_endline (Yojson.Safe.pretty_to_string r);
          0)
  in
  let info = Cmd.info "expand-conflicts"
    ~doc:"BFS-expand conflicts from seed mids up to a visit budget." in
  Cmd.v info Term.(const run $ socket_arg $ seeds_arg $ budget_arg)

let main_cmd =
  let info = Cmd.info "neodymem"
    ~version:"0.1.0-m10"
    ~doc:"Neuro-symbolic memory substrate."
  in
  Cmd.group info
    [init_cmd; daemon_cmd; inspect_cmd; extend_tbox_cmd; recall_cmd;
     holds_now_cmd; valid_range_cmd; recall_rpc_cmd;
     remember_cmd; forget_cmd; retract_cmd;
     begin_episode_cmd; end_episode_cmd;
     assume_cmd; holds_in_cmd; would_conflict_cmd; commit_cmd;
     commit_with_recheck_cmd; invoke_skill_cmd;
     conflicts_with_cmd; expand_conflicts_cmd;
     diff_cmd; why_cmd]

let () = exit (Cmd.eval' main_cmd)
