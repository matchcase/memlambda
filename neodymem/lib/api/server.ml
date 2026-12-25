(* §16.2: daemon-side connection handler.

   M10-C ships the synchronous-blocking serial dispatcher: per
   connection, read a newline-delimited JSON-RPC frame (bounded by
   [cap]), parse, dispatch through [Wire.dispatch] (under [api_mutex]
   so concurrent connections don't trample shared state), write the
   response, repeat until EOF / error / oversize frame.

   Pipelining (multiple requests on one connection before reading any
   response) works because the daemon serves them in submission order
   from a single read loop; the client reads responses in the order
   they were issued.  Inter-connection concurrency is enabled by the
   shared [api_mutex]; substrate state stays consistent.

   Slow-client back-pressure (§16.2's ring-buffer + 5 s block window)
   lands in M10-C.2 once the io path moves to non-blocking sockets;
   M10-C relies on SIGPIPE-ignored + flush-per-response so a slow but
   responsive client can keep up. *)

(* Reads up to and including '\n', or until EOF.  When the cap is
   exceeded, keep reading (without buffering) so we report the
   *true* frame size rather than [cap]; the diagnostic is the
   thing operators use to tune [--frame-cap], so under-reporting
   the actual observed length defeats the purpose.  We also bound
   the over-cap drain at [cap] additional bytes so a malicious
   client streaming gigabytes can't keep us in the read loop
   indefinitely; the reported [observed_bytes] saturates at
   [cap + drain_cap] in that case (caller can read the saturation
   into "≥" semantics from the [cap] field in the error). *)
let read_bounded_line ic ~cap =
  let drain_cap = cap in
  let buf = Buffer.create 1024 in
  let rec loop_buffered n =
    match input_char ic with
    | exception End_of_file ->
        if n = 0 then None else Some (`Frame (Buffer.contents buf))
    | '\n' -> Some (`Frame (Buffer.contents buf))
    | c ->
        if n >= cap then loop_drain n 0
        else begin
          Buffer.add_char buf c;
          loop_buffered (n + 1)
        end
  and loop_drain n drained =
    match input_char ic with
    | exception End_of_file -> Some (`Too_large n)
    | '\n' -> Some (`Too_large n)
    | _ ->
        let n' = n + 1 in
        if drained >= drain_cap then Some (`Too_large n')
        else loop_drain n' (drained + 1)
  in
  loop_buffered 0

let serve_connection ~api ~conn_id ~cap ~mutex ic oc =
  let handshake_done = ref false in
  let write_response (resp : Wire.response) =
    let json = Wire.response_to_yojson resp in
    output_string oc (Yojson.Safe.to_string json);
    output_char oc '\n';
    (try flush oc with Sys_error _ -> raise Exit)
  in
  let dispatch_one frame =
    match Yojson.Safe.from_string frame with
    | exception Yojson.Json_error e ->
        write_response (Response_error
          { id = `Null;
            error = Neodymem_core.Neodymem_error.Extraction_invalid_schema
                      { detail = "json parse: " ^ e } })
    | j ->
        match Wire.request_of_yojson j with
        | Error msg ->
            write_response (Response_error
              { id = `Null;
                error = Neodymem_core.Neodymem_error.Extraction_invalid_schema
                          { detail = msg } })
        | Ok req ->
            (* JSON-RPC 2.0 §4.1: a notification (no [id] field) gets
               no response, even on error.  We still execute the
               method for its side effects. *)
            let respond resp =
              if not req.is_notification then write_response resp
            in
            let method_ok =
              !handshake_done || req.method_ = "neodymem.hello"
            in
            if not method_ok then
              respond (Response_error
                { id = req.id;
                  error = Neodymem_core.Neodymem_error.Wire_method_unknown
                            { method_ = req.method_;
                              supported = [ "neodymem.hello" ] } })
            else begin
              (* §21.5: wrap each RPC in a Tracing span.  By default
                 the registered exporter is a no-op (zero overhead); a
                 deployer that flips on tracing via [set_exporter] (or
                 a future HTTP transport reading
                 [Config.tracing_otlp_endpoint]) gets one span per RPC
                 carrying [rpc.method] + [rpc.conn_id] attributes.
                 [sample_pct] reads from [Tracing.current_sample_pct];
                 the daemon writes [Config.tracing_sample_pct] there
                 at boot; tests and in-process callers leave the
                 default 100.

                 §16.2: with one OS thread per connection (see
                 [bin/neodymem.ml]), the [api_mutex] serializes
                 substrate access across connections.  [Fun.protect]
                 guarantees the unlock even if [with_span]'s teardown or
                 the dispatch path raises, so a single faulting RPC can
                 never wedge every other connection on a held lock. *)
              Mutex.lock mutex;
              let result =
                Fun.protect ~finally:(fun () -> Mutex.unlock mutex)
                  (fun () ->
                    Neodymem_tracing.Tracing.with_span
                      ~name:req.method_
                      ~kind:K_server
                      ~attributes:[
                        "rpc.method",  V_str req.method_;
                        "rpc.conn_id", V_str conn_id;
                      ]
                      ~sample_pct:(Neodymem_tracing.Tracing.current_sample_pct ())
                      (fun _span_ctx ->
                        try Api.with_live api (fun () -> Wire.dispatch api req ~conn_id)
                        with exn ->
                          Error (Neodymem_core.Neodymem_error.Index_corrupt
                                   { dbi = "dispatch";
                                     detail = Printexc.to_string exn })))
              in
              (* Only flip the gate on a successful hello.  A failed
                 hello (e.g. Wire_version_mismatch) leaves the
                 connection ungated so the client can either re-hello
                 with a compatible range or be rejected on every
                 subsequent call. *)
              (match req.method_, result with
               | "neodymem.hello", Ok _ -> handshake_done := true
               | _ -> ());
              match result with
              | Ok r -> respond (Response_ok { id = req.id; result = r })
              | Error e -> respond (Response_error
                                      { id = req.id; error = e })
            end
  in
  let rec loop () =
    match read_bounded_line ic ~cap with
    | None -> ()
    | Some (`Too_large n) ->
        write_response (Response_error
          { id = `Null;
            error = Neodymem_core.Neodymem_error.Wire_message_too_large
                      { observed_bytes = n; cap } });
        ()  (* drop connection per §16.2 *)
    | Some (`Frame f) ->
        if String.length f = 0 then loop ()
        else begin
          dispatch_one f;
          loop ()
        end
  in
  try loop () with Exit -> ()
