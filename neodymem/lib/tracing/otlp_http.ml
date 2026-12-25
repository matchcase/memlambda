(* §21.5 OTLP/HTTP transport: see otlp_http.mli for design notes.

   This is a hand-rolled HTTP/1.1 POST over a TCP socket; no
   cohttp dependency.  The wire format is the OTLP/HTTP "json"
   variant (Content-Type: application/json) which the OTel collector
   accepts on /v1/traces. *)

module Config  = Neodymem_config.Config

type stats = {
  spans_emitted   : int;
  batches_sent    : int;
  spans_dropped   : int;
  batches_failed  : int;
}

type t = {
  endpoint_host : string;
  endpoint_port : int;
  endpoint_path : string;
  batch_size    : int;
  queue_cap     : int;
  buffer        : Tracing.span Queue.t;
  mutex         : Mutex.t;
  mutable spans_emitted  : int;
  mutable batches_sent   : int;
  mutable spans_dropped  : int;
  mutable batches_failed : int;
}

(* {1 Endpoint parsing.}

   We accept two forms:
     http://host:port           ⇒ defaults path to /v1/traces
     http://host:port/path      ⇒ uses [path] verbatim
   No https; see header note. *)
let parse_endpoint (s : string) : (string * int * string) option =
  let prefix = "http://" in
  let plen = String.length prefix in
  let n = String.length s in
  if n <= plen || String.sub s 0 plen <> prefix then None
  else
    let rest = String.sub s plen (n - plen) in
    let host_port, path =
      match String.index_opt rest '/' with
      | Some i ->
          String.sub rest 0 i,
          String.sub rest i (String.length rest - i)
      | None -> rest, "/v1/traces"
    in
    match String.index_opt host_port ':' with
    | None -> None
    | Some i ->
        let host = String.sub host_port 0 i in
        let port_s = String.sub host_port (i + 1)
                       (String.length host_port - i - 1) in
        match int_of_string_opt port_s with
        | None -> None
        | Some port -> Some (host, port, path)

(* {1 Wire-format serialization.}

   We collect a list of spans and emit one OTLP/HTTP JSON object
   per batch.  [Tracing.to_otlp_json] already produces the spec
   shape; we just need framing. *)
let serialize_batch (spans : Tracing.span list) : string =
  Yojson.Basic.to_string (Tracing.to_otlp_json spans)

(* {1 Hand-rolled HTTP/1.1 POST.}

   Returns true iff a 2xx response was received.  All errors map to
   false (no exception escapes; the exporter must not crash the
   substrate). *)
let post_request t (body : string) : bool =
  try
    let addr =
      try
        let entry = Unix.gethostbyname t.endpoint_host in
        if Array.length entry.h_addr_list = 0 then None
        else Some entry.h_addr_list.(0)
      with Not_found -> None
    in
    match addr with
    | None -> false
    | Some inet ->
        let sock =
          Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0
        in
        let cleanup () =
          try Unix.close sock with _ -> ()
        in
        (try
           Unix.setsockopt_float sock Unix.SO_RCVTIMEO 2.0;
           Unix.setsockopt_float sock Unix.SO_SNDTIMEO 2.0;
           Unix.connect sock
             (Unix.ADDR_INET (inet, t.endpoint_port));
           let request =
             Printf.sprintf
               "POST %s HTTP/1.1\r\n\
                Host: %s:%d\r\n\
                Content-Type: application/json\r\n\
                Content-Length: %d\r\n\
                Connection: close\r\n\
                \r\n%s"
               t.endpoint_path
               t.endpoint_host
               t.endpoint_port
               (String.length body)
               body
           in
           let total = String.length request in
           let buf = Bytes.unsafe_of_string request in
           let rec send_all off =
             if off >= total then ()
             else
               let n = Unix.write sock buf off (total - off) in
               if n <= 0 then ()
               else send_all (off + n)
           in
           send_all 0;
           let resp_buf = Bytes.create 256 in
           let n_read = Unix.read sock resp_buf 0 256 in
           cleanup ();
           if n_read < 12 then false
           else begin
             (* "HTTP/1.1 2xx": check status digit at offset 9. *)
             let status_first = Bytes.get resp_buf 9 in
             status_first = '2'
           end
         with _ ->
           cleanup ();
           false)
  with _ -> false

(* {1 Buffer management.}

   Concurrency: the mutex protects the queue and counters, but is
   never held across network IO.  The drain-and-post pattern:

     1. lock + pop the entire buffer into an OCaml list
     2. unlock
     3. POST the body (no lock held)
     4. lock + bump the success/failure counter

   This way an emit on thread A that triggers a flush does not stall
   thread B's appends; only the actual queue append is serialized. *)

let drain_locked t : Tracing.span list =
  let acc = ref [] in
  while not (Queue.is_empty t.buffer) do
    acc := Queue.pop t.buffer :: !acc
  done;
  List.rev !acc

let post_unlocked t (batch : Tracing.span list) =
  if batch <> [] then begin
    let body = serialize_batch batch in
    let ok = post_request t body in
    Mutex.lock t.mutex;
    if ok then t.batches_sent   <- t.batches_sent   + 1
    else      t.batches_failed <- t.batches_failed + 1;
    Mutex.unlock t.mutex
  end

let flush t =
  Mutex.lock t.mutex;
  let batch = try drain_locked t with _ -> [] in
  Mutex.unlock t.mutex;
  post_unlocked t batch

let exporter_callback t (s : Tracing.span) : unit =
  let to_post = ref [] in
  Mutex.lock t.mutex;
  (try
     if Queue.length t.buffer >= t.queue_cap then begin
       (* Drop oldest to make room. *)
       let _ = Queue.pop t.buffer in
       t.spans_dropped <- t.spans_dropped + 1
     end;
     Queue.push s t.buffer;
     t.spans_emitted <- t.spans_emitted + 1;
     if Queue.length t.buffer >= t.batch_size then
       to_post := drain_locked t
   with _ -> ());
  Mutex.unlock t.mutex;
  post_unlocked t !to_post

let create ~endpoint ?(batch_size = 64) ?(queue_cap = 1024) () =
  match parse_endpoint endpoint with
  | None -> None
  | Some (host, port, path) ->
      let t = {
        endpoint_host = host;
        endpoint_port = port;
        endpoint_path = path;
        batch_size; queue_cap;
        buffer = Queue.create ();
        mutex = Mutex.create ();
        spans_emitted  = 0;
        batches_sent   = 0;
        spans_dropped  = 0;
        batches_failed = 0;
      } in
      Some (t, exporter_callback t, fun () -> flush t)

let stats t = {
  spans_emitted   = t.spans_emitted;
  batches_sent    = t.batches_sent;
  spans_dropped   = t.spans_dropped;
  batches_failed  = t.batches_failed;
}

(* {1 Daemon-side global registration.} *)

let _global : t option ref = ref None

let register (cfg : Config.t) : t option =
  let endpoint = Config.tracing_otlp_endpoint cfg in
  if endpoint = "" then None
  else
    match create ~endpoint () with
    | None -> None
    | Some (t, callback, _flush) ->
        Tracing.set_exporter callback;
        _global := Some t;
        Some t

let flush_global () =
  match !_global with
  | None -> ()
  | Some t -> flush t
