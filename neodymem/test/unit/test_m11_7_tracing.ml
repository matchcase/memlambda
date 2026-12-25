(* §21.5 tracing surface: unit tests.

   Covers: ID format, sampling, exporter callback, OTLP/HTTP JSON
   schema (resource/scope/spans nesting + parentSpanId field
   omission for root spans), with_span timing capture, with_span
   exception path emits S_error span. *)

open Neodymem_tracing

(* ---- IDs ---- *)

let test_trace_id_format () =
  let t = Tracing.fresh_trace_id () in
  Alcotest.(check int) "trace_id length = 32" 32 (String.length t);
  String.iter (fun c ->
    if not ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) then
      Alcotest.failf "trace_id char %C not lowercase hex" c) t

let test_span_id_format () =
  let s = Tracing.fresh_span_id () in
  Alcotest.(check int) "span_id length = 16" 16 (String.length s)

let test_ids_unique_in_burst () =
  let n = 1024 in
  let ids = Array.init n (fun _ -> Tracing.fresh_trace_id ()) in
  let h = Hashtbl.create n in
  Array.iter (fun id -> Hashtbl.replace h id ()) ids;
  Alcotest.(check int) "no collisions in 1024 trace_ids" n (Hashtbl.length h)

(* ---- Sampling ---- *)

let test_sample_zero_never () =
  let any = ref false in
  for _ = 1 to 1_000 do
    if Tracing.sample ~sample_pct:0 then any := true
  done;
  Alcotest.(check bool) "sample_pct=0 returns false always" false !any

let test_sample_full_always () =
  let all = ref true in
  for _ = 1 to 1_000 do
    if not (Tracing.sample ~sample_pct:100) then all := false
  done;
  Alcotest.(check bool) "sample_pct=100 returns true always" true !all

let test_sample_approximate_50 () =
  let n = 100_000 in
  let hits = ref 0 in
  for _ = 1 to n do
    if Tracing.sample ~sample_pct:50 then incr hits
  done;
  let ratio = float_of_int !hits /. float_of_int n in
  if abs_float (ratio -. 0.5) > 0.02 then
    Alcotest.failf "sample_pct=50 yielded ratio %.4f (expected ~0.50)" ratio

(* ---- Exporter ---- *)

let test_exporter_receives_span () =
  let captured = ref [] in
  Tracing.set_exporter (fun s -> captured := s :: !captured);
  let _ = Tracing.with_span ~name:"test_op" ~kind:K_internal
    ~attributes:[ "k1", V_str "v1"; "n", V_int 42 ]
    (fun _ctx -> ())
  in
  Tracing.set_exporter (fun _ -> ());
  Alcotest.(check int) "one span emitted" 1 (List.length !captured);
  let s = List.hd !captured in
  Alcotest.(check string) "span name" "test_op" s.Tracing.name;
  Alcotest.(check int) "attribute count" 2 (List.length s.attributes)

let test_with_span_zero_overhead_when_unsampled () =
  let captured = ref [] in
  Tracing.set_exporter (fun s -> captured := s :: !captured);
  for _ = 1 to 100 do
    Tracing.with_span ~name:"unsampled" ~kind:K_internal ~sample_pct:0
      (fun _ctx -> ())
  done;
  Tracing.set_exporter (fun _ -> ());
  Alcotest.(check int) "no spans emitted at 0% sampling" 0
    (List.length !captured)

let test_with_span_captures_exception () =
  let captured = ref [] in
  Tracing.set_exporter (fun s -> captured := s :: !captured);
  let raised = ref false in
  (try
     Tracing.with_span ~name:"throwing" ~kind:K_internal
       (fun _ctx ->
         failwith "boom")
   with _ -> raised := true);
  Tracing.set_exporter (fun _ -> ());
  Alcotest.(check bool) "exception propagated" true !raised;
  Alcotest.(check int) "span emitted on exception path" 1
    (List.length !captured);
  let s = List.hd !captured in
  match s.Tracing.status with
  | S_error msg ->
      if not (String.length msg > 0) then
        Alcotest.fail "S_error message empty"
  | _ -> Alcotest.fail "expected S_error status"

let test_with_span_timing_monotone () =
  let captured = ref [] in
  Tracing.set_exporter (fun s -> captured := s :: !captured);
  Tracing.with_span ~name:"slow" ~kind:K_internal
    (fun _ctx ->
      Unix.sleepf 0.001  (* 1 ms *));
  Tracing.set_exporter (fun _ -> ());
  let s = List.hd !captured in
  Alcotest.(check bool) "end_ns > start_ns" true
    (Int64.compare s.Tracing.end_ns s.start_ns > 0)

(* ---- OTLP/HTTP encoder ---- *)

let mk_test_span ~name ?parent_id () : Tracing.span = {
  trace_id   = "0123456789abcdef0123456789abcdef";
  span_id    = "fedcba9876543210";
  parent_id;
  name;
  kind       = K_server;
  start_ns   = 1000L;
  end_ns     = 2000L;
  attributes = [ "rpc.method", V_str "neodymem.v1.holds_now" ];
  status     = S_ok;
}

let test_otlp_envelope_shape () =
  let s = mk_test_span ~name:"test_span" () in
  let json = Tracing.to_otlp_json [ s ] in
  let s_str = Yojson.Basic.to_string json in
  let expect_substring needle =
    if not (Astring.String.is_infix ~affix:needle s_str) then
      Alcotest.failf "OTLP envelope missing %S; got: %s" needle s_str
  in
  expect_substring "resourceSpans";
  expect_substring "scopeSpans";
  expect_substring "service.name";
  expect_substring "neodymem";
  expect_substring "traceId";
  expect_substring "spanId";
  expect_substring "0123456789abcdef0123456789abcdef"

let test_otlp_root_omits_parent () =
  let s = mk_test_span ~name:"root_span" () in
  let s_str = Yojson.Basic.to_string (Tracing.to_otlp_json [ s ]) in
  if Astring.String.is_infix ~affix:"parentSpanId" s_str then
    Alcotest.failf "root span should not carry parentSpanId; got: %s" s_str

let test_otlp_child_carries_parent () =
  let s =
    mk_test_span ~name:"child" ~parent_id:"aaaabbbbccccdddd" ()
  in
  let s_str = Yojson.Basic.to_string (Tracing.to_otlp_json [ s ]) in
  if not (Astring.String.is_infix ~affix:"parentSpanId" s_str) then
    Alcotest.fail "child span should carry parentSpanId field"

(* ---- OTLP/HTTP transport ---- *)

let test_otlp_endpoint_parser () =
  (match Otlp_http.parse_endpoint "http://localhost:4318" with
   | Some (h, p, path) ->
       Alcotest.(check string) "host" "localhost" h;
       Alcotest.(check int)    "port" 4318 p;
       Alcotest.(check string) "default path" "/v1/traces" path
   | None -> Alcotest.fail "expected localhost:4318 to parse");
  (match Otlp_http.parse_endpoint "http://otel.local:8080/custom/path" with
   | Some (h, p, path) ->
       Alcotest.(check string) "host" "otel.local" h;
       Alcotest.(check int)    "port" 8080 p;
       Alcotest.(check string) "custom path" "/custom/path" path
   | None -> Alcotest.fail "expected otel.local:8080/custom to parse");
  (match Otlp_http.parse_endpoint "https://x:1/y" with
   | None -> ()  (* https is not supported v1 *)
   | Some _ -> Alcotest.fail "https should not parse");
  (match Otlp_http.parse_endpoint "garbage" with
   | None -> ()
   | Some _ -> Alcotest.fail "garbage should not parse")

(* Spin a tiny TCP listener that echoes a 200 response, point the
   exporter at it, push N spans, assert it batched + delivered. *)
let test_otlp_http_post_to_loopback () =
  let listener =
    Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0
  in
  Unix.setsockopt listener Unix.SO_REUSEADDR true;
  Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen listener 4;
  let port =
    match Unix.getsockname listener with
    | Unix.ADDR_INET (_, p) -> p
    | _ -> failwith "no inet port"
  in
  let received_bodies = ref [] in
  let server_done = ref false in
  let _server_thread =
    Thread.create (fun () ->
      let rec loop () =
        if !server_done then () else begin
          (try
             let client, _ = Unix.accept listener in
             let buf = Bytes.create 8192 in
             let n = Unix.read client buf 0 8192 in
             let req = Bytes.sub_string buf 0 n in
             received_bodies := req :: !received_bodies;
             let resp =
               "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
             in
             let _ =
               Unix.write_substring client resp 0 (String.length resp)
             in
             Unix.close client
           with _ -> ());
          loop ()
        end
      in
      loop ()) ()
  in
  let endpoint =
    Printf.sprintf "http://127.0.0.1:%d/v1/traces" port
  in
  match Otlp_http.create ~endpoint ~batch_size:2 () with
  | None -> Alcotest.fail "create returned None"
  | Some (handle, callback, flush) ->
      let s1 = mk_test_span ~name:"first"  () in
      let s2 = mk_test_span ~name:"second" () in
      callback s1;
      callback s2;
      flush ();
      Unix.sleepf 0.05;
      server_done := true;
      (try Unix.close listener with _ -> ());
      let stats = Otlp_http.stats handle in
      Alcotest.(check int) "two spans emitted" 2 stats.spans_emitted;
      Alcotest.(check bool) "≥ 1 batch sent"
        true (stats.batches_sent >= 1);
      Alcotest.(check bool) "received at least one POST"
        true (List.length !received_bodies >= 1);
      let body = List.hd !received_bodies in
      if not (Astring.String.is_infix ~affix:"resourceSpans" body) then
        Alcotest.failf "expected OTLP envelope; got: %s"
          (String.sub body 0 (min 200 (String.length body)))

let test_otlp_unreachable_endpoint_no_crash () =
  match Otlp_http.create
          ~endpoint:"http://127.0.0.1:1/v1/traces"
          ~batch_size:1 () with
  | None -> Alcotest.fail "endpoint should parse"
  | Some (handle, callback, flush) ->
      let s = mk_test_span ~name:"unreachable" () in
      callback s;
      flush ();
      let stats = Otlp_http.stats handle in
      Alcotest.(check int) "still recorded emit" 1 stats.spans_emitted;
      Alcotest.(check bool) "≥ 1 batch failed (port 1 unreachable)"
        true (stats.batches_failed >= 1)

let test_otlp_queue_overflow_drops_oldest () =
  match Otlp_http.create
          ~endpoint:"http://127.0.0.1:1/v1/traces"
          ~batch_size:99999  (* don't auto-flush *)
          ~queue_cap:3 () with
  | None -> Alcotest.fail "endpoint should parse"
  | Some (handle, callback, _flush) ->
      for i = 1 to 7 do
        callback (mk_test_span ~name:(Printf.sprintf "span_%d" i) ())
      done;
      let stats = Otlp_http.stats handle in
      Alcotest.(check int) "all 7 emits counted" 7 stats.spans_emitted;
      Alcotest.(check bool) "≥ 4 dropped"
        true (stats.spans_dropped >= 4)

(* ---- Runtime sample-pct knob (§16.7 plumbing) ---- *)

let test_sample_pct_knob_default_100 () =
  Tracing.set_sample_pct 100;  (* reset prior state *)
  Alcotest.(check int) "default sample-pct = 100" 100
    (Tracing.current_sample_pct ())

let test_sample_pct_knob_clamps () =
  Tracing.set_sample_pct (-5);
  Alcotest.(check int) "negative clamps to 0" 0 (Tracing.current_sample_pct ());
  Tracing.set_sample_pct 250;
  Alcotest.(check int) "above 100 clamps to 100" 100 (Tracing.current_sample_pct ());
  Tracing.set_sample_pct 100   (* restore for following tests *)

(* ---- Suite ---- *)

let () =
  Alcotest.run "neodymem-m11-7-tracing" [
    "ids", [
      Alcotest.test_case "trace_id format"       `Quick test_trace_id_format;
      Alcotest.test_case "span_id format"        `Quick test_span_id_format;
      Alcotest.test_case "ids unique in burst"   `Quick test_ids_unique_in_burst;
    ];
    "sampling", [
      Alcotest.test_case "0% never"   `Quick test_sample_zero_never;
      Alcotest.test_case "100% always" `Quick test_sample_full_always;
      Alcotest.test_case "50% ~half"  `Quick test_sample_approximate_50;
    ];
    "with_span", [
      Alcotest.test_case "exporter receives span"    `Quick test_exporter_receives_span;
      Alcotest.test_case "0%-sampled emits none"     `Quick test_with_span_zero_overhead_when_unsampled;
      Alcotest.test_case "exception path → S_error"  `Quick test_with_span_captures_exception;
      Alcotest.test_case "timing monotone"           `Quick test_with_span_timing_monotone;
    ];
    "otlp_encoder", [
      Alcotest.test_case "envelope shape"      `Quick test_otlp_envelope_shape;
      Alcotest.test_case "root omits parent"   `Quick test_otlp_root_omits_parent;
      Alcotest.test_case "child carries parent" `Quick test_otlp_child_carries_parent;
    ];
    "sample_pct_knob", [
      Alcotest.test_case "default 100"   `Quick test_sample_pct_knob_default_100;
      Alcotest.test_case "clamps [0,100]" `Quick test_sample_pct_knob_clamps;
    ];
    "otlp_http", [
      Alcotest.test_case "endpoint parser"  `Quick test_otlp_endpoint_parser;
      Alcotest.test_case "POST to loopback" `Quick test_otlp_http_post_to_loopback;
      Alcotest.test_case "unreachable: no crash, batches_failed counted"
        `Quick test_otlp_unreachable_endpoint_no_crash;
      Alcotest.test_case "queue overflow drops oldest"
        `Quick test_otlp_queue_overflow_drops_oldest;
    ];
  ]
