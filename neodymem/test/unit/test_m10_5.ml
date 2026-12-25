(* M10.5: Configuration surface (§16.7) tests.

   Covers: defaults, parsing, validation, runtime mutability
   enforcement (Startup-only flags reject set_runtime; Compile_time
   not in setters table). *)

open Neodymem_config

let test_defaults_match_spec () =
  let t = Config.default in
  Alcotest.(check int)   "workers"             8 (Config.workers t);
  Alcotest.(check int64) "lmdb_map_size_gib"   64L (Config.lmdb_map_size_gib t);
  Alcotest.(check int)   "audit_retention_days" 30 (Config.audit_retention_days t);
  Alcotest.(check int)   "writer_queue_hard_cap" 32_768
    (Config.writer_queue_hard_cap t);
  Alcotest.(check string) "metrics_listen" ":9090" (Config.metrics_listen t);
  Alcotest.(check int)   "tracing_sample_pct" 1 (Config.tracing_sample_pct t)

(* §16.7 footnote: bytes columns parse [M] = MiB, [G] = GiB. *)
let test_bytes_parser_iec_suffixes () =
  match Config.of_args
          [ "--rpc-max-message-bytes"; "16M";
            "--rpc-response-buffer-bytes"; "1G" ] with
  | Error e -> Alcotest.failf "of_args: %s" e
  | Ok t ->
      Alcotest.(check int) "16M ⇒ 16 MiB"
        (16 * 1024 * 1024) (Config.rpc_max_message_bytes t);
      Alcotest.(check int) "1G ⇒ 1 GiB"
        (1 * 1024 * 1024 * 1024) (Config.rpc_response_buffer_bytes t)

let test_parse_equals_form () =
  match Config.of_args [ "--workers=16" ] with
  | Error e -> Alcotest.failf "equals form: %s" e
  | Ok t ->
      Alcotest.(check int) "workers=16" 16 (Config.workers t)

let test_unknown_key_rejected () =
  match Config.of_args [ "--no-such-flag"; "x" ] with
  | Ok _ -> Alcotest.fail "expected unknown-key error"
  | Error e ->
      Alcotest.(check bool) "unknown reported"
        true (String.length e > 0)

(* Pct must be in [0,100]. *)
let test_pct_validation () =
  match Config.of_args [ "--tracing-sample-pct"; "150" ] with
  | Ok _ -> Alcotest.fail "expected pct out-of-range"
  | Error _ -> ()

(* §16.7 mutability enforcement: workers is Startup, refuses set_runtime. *)
let test_set_runtime_rejects_startup () =
  let t = Config.default in
  match Config.set_runtime t ~key:"workers" ~value:"16" with
  | Ok _ -> Alcotest.fail "expected startup-only rejection"
  | Error _ -> ()

(* §16.7 runtime mutability: audit-retention-days IS Runtime, accepts. *)
let test_set_runtime_accepts_runtime () =
  let t = Config.default in
  match Config.set_runtime t ~key:"audit-retention-days" ~value:"7" with
  | Error e -> Alcotest.failf "expected runtime accept: %s" e
  | Ok t' ->
      Alcotest.(check int) "audit_retention_days = 7"
        7 (Config.audit_retention_days t')

(* show returns the full table. *)
let test_show_lists_all_keys () =
  let rows = Config.show Config.default in
  let names = List.map (fun (k, _, _) -> k) rows in
  Alcotest.(check bool) "workers in show"
    true (List.mem "workers" names);
  Alcotest.(check bool) "metrics-listen in show"
    true (List.mem "metrics-listen" names);
  Alcotest.(check bool) "tracing-sample-pct in show"
    true (List.mem "tracing-sample-pct" names)

(* §16.7 batch: atms / hnsw / forget knobs round-trip. *)
let test_atms_knobs_parsed () =
  match Config.of_args
          [ "--atms-candidate-cap"; "8192";
            "--atms-inner-set-cap"; "32";
            "--atms-mem-warn-bytes"; "2G";
            "--atms-context-belief-cap"; "500000" ] with
  | Error e -> Alcotest.failf "of_args atms: %s" e
  | Ok t ->
      Alcotest.(check int) "candidate-cap" 8192 (Config.atms_candidate_cap t);
      Alcotest.(check int) "inner-set-cap"   32  (Config.atms_inner_set_cap t);
      Alcotest.(check int) "mem-warn 2G"
        (2 * 1024 * 1024 * 1024) (Config.atms_mem_warn_bytes t);
      Alcotest.(check int) "context-belief-cap"
        500000 (Config.atms_context_belief_cap t)

let test_hnsw_knobs_parsed () =
  match Config.of_args
          [ "--hnsw-m"; "32";
            "--hnsw-ef-construction"; "400";
            "--hnsw-ef-search"; "128" ] with
  | Error e -> Alcotest.failf "of_args hnsw: %s" e
  | Ok t ->
      Alcotest.(check int) "M"               32  (Config.hnsw_m t);
      Alcotest.(check int) "ef-construction" 400 (Config.hnsw_ef_construction t);
      Alcotest.(check int) "ef-search"       128 (Config.hnsw_ef_search t)

(* Duration parser: s/min/h/d suffixes per §16.7 footnote. *)
let test_duration_suffixes () =
  match Config.of_args
          [ "--forget-cron-period"; "5min";
            "--audit-prune-interval"; "2h";
            "--atms-consequents-decay-period"; "30s" ] with
  | Error e -> Alcotest.failf "of_args duration: %s" e
  | Ok t ->
      Alcotest.(check int) "5min ⇒ 300s"  300  (Config.forget_cron_period_sec t);
      Alcotest.(check int) "2h ⇒ 7200s"   7200 (Config.audit_prune_interval_sec t);
      Alcotest.(check int) "30s ⇒ 30s"    30
        (Config.atms_consequents_decay_period_sec t)

let test_bool_parser () =
  match Config.of_args
          [ "--strict-classify-consistency"; "false";
            "--no-forget-sweep"; "true";
            "--ignore-hardware-checks"; "yes" ] with
  | Error e -> Alcotest.failf "of_args bool: %s" e
  | Ok t ->
      Alcotest.(check bool) "strict=false"
        false (Config.strict_classify_consistency t);
      Alcotest.(check bool) "no-forget-sweep=true"
        true  (Config.no_forget_sweep t);
      Alcotest.(check bool) "ignore-hardware-checks=yes"
        true  (Config.ignore_hardware_checks t)

(* §16.7 entry count: ~50 per spec; show should list ≥ 40. *)
let test_show_count_grew () =
  let rows = Config.show Config.default in
  Alcotest.(check bool) "≥ 40 tunables exposed"
    true (List.length rows >= 40)

(* §20.2 AMR sidecar knobs round-trip with mixed time suffixes. *)
let test_amr_knobs () =
  match Config.of_args
          [ "--amr-parse-timeout"; "30s";
            "--amr-oom-window"; "10min";
            "--amr-batch-size"; "16";
            "--amr-max-output-bytes"; "128K";
            "--amr-skip-boot-check"; "true" ] with
  | Error e -> Alcotest.failf "of_args amr: %s" e
  | Ok t ->
      Alcotest.(check int) "parse-timeout 30s"
        30 (Config.amr_parse_timeout_sec t);
      Alcotest.(check int) "oom-window 10min"
        600 (Config.amr_oom_window_sec t);
      Alcotest.(check int) "batch-size 16"
        16 (Config.amr_batch_size t);
      Alcotest.(check int) "max-output-bytes 128K"
        (128 * 1024) (Config.amr_max_output_bytes t);
      Alcotest.(check bool) "skip-boot-check true"
        true (Config.amr_skip_boot_check t)

(* §5.3 [--sync] enum: rejects unknown values, accepts the three
   spec-pinned tokens. *)
let test_sync_enum () =
  (match Config.of_args [ "--sync"; "always" ] with
   | Error e -> Alcotest.failf "sync=always: %s" e
   | Ok t ->
       Alcotest.(check string) "sync=always" "always" (Config.sync_mode t));
  (match Config.of_args [ "--sync"; "never" ] with
   | Error e -> Alcotest.failf "sync=never: %s" e
   | Ok _ -> ());
  (match Config.of_args [ "--sync"; "monthly" ] with
   | Error _ -> ()  (* expected: rejection *)
   | Ok _ -> Alcotest.fail "sync=monthly should not parse")

(* {1 §21.5 metrics surface tests.} *)

module M = Neodymem_metrics.Metrics

let contains s sub =
  let nlen = String.length s in
  let slen = String.length sub in
  let rec scan i =
    if i + slen > nlen then false
    else if String.sub s i slen = sub then true
    else scan (i + 1)
  in
  scan 0

let test_counter_basic () =
  let r = M.create () in
  let c = M.counter r ~name:"neodymem_test_counter"
            ~help:"test counter" in
  M.inc c ~by:1.0 [ "method", "remember" ];
  M.inc c ~by:2.0 [ "method", "remember" ];
  M.inc c ~by:5.0 [ "method", "forget" ];
  let text = M.encode_text r in
  Alcotest.(check bool) "TYPE line present"
    true (contains text "# TYPE neodymem_test_counter counter");
  Alcotest.(check bool) "remember total = 3"
    true (contains text {|neodymem_test_counter{method="remember"} 3|});
  Alcotest.(check bool) "forget total = 5"
    true (contains text {|neodymem_test_counter{method="forget"} 5|})

let test_gauge_set_overwrites () =
  let r = M.create () in
  let g = M.gauge r ~name:"neodymem_test_gauge" ~help:"test gauge" in
  M.set g 100. [];
  M.set g 42. [];
  let text = M.encode_text r in
  Alcotest.(check bool) "gauge shows last set value"
    true (contains text "neodymem_test_gauge 42")

let test_histogram_buckets () =
  let r = M.create () in
  let h = M.histogram r ~name:"neodymem_test_h" ~help:"test hist"
            ~buckets:[ 0.005; 0.01; 0.05; 0.1; 1.0 ] in
  M.observe h 0.003 [];
  M.observe h 0.02 [];
  M.observe h 2.0 [];
  let text = M.encode_text r in
  Alcotest.(check bool) "TYPE histogram"
    true (contains text "# TYPE neodymem_test_h histogram");
  (* 0.003 falls in le=0.005 bucket → counts 1 in {0.005,0.01,0.05,0.1,1.0,+Inf}.
     0.02 falls in le=0.05 → counts 1 in {0.05,0.1,1.0,+Inf}.
     2.0 falls only in le=+Inf → counts 1 there. *)
  Alcotest.(check bool) "le=0.005 bucket has 1"
    true (contains text {|neodymem_test_h_bucket{le="0.005"} 1|});
  Alcotest.(check bool) "le=+Inf bucket has 3 (count)"
    true (contains text {|neodymem_test_h_bucket{le="+Inf"} 3|});
  Alcotest.(check bool) "_count = 3"
    true (contains text "neodymem_test_h_count 3")

(* §21.5: label cardinality cap.  Set cap=3, push 5 distinct values
   on the same label, observe that values past the cap fold to
   "_other" and the audit_sink fires. *)
let test_label_cardinality_cap () =
  let r = M.create ~cap:3 () in
  let captured = ref [] in
  let sink ~family ~label ~cardinality =
    captured := (family, label, cardinality) :: !captured
  in
  M.attach_audit_sink r sink;
  let c = M.counter r ~name:"neodymem_test_card"
            ~help:"cardinality test" in
  List.iter (fun v -> M.inc c [ "user", v ])
    [ "alice"; "bob"; "carol"; "dan"; "eve" ];
  let text = M.encode_text r in
  Alcotest.(check bool) "alice retained" true
    (contains text {|neodymem_test_card{user="alice"} 1|});
  Alcotest.(check bool) "bob retained" true
    (contains text {|neodymem_test_card{user="bob"} 1|});
  Alcotest.(check bool) "carol retained" true
    (contains text {|neodymem_test_card{user="carol"} 1|});
  Alcotest.(check bool) "dan + eve folded to _other (count = 2)" true
    (contains text {|neodymem_test_card{user="_other"} 2|});
  (* audit_sink fired at least once *)
  Alcotest.(check bool) "audit sink fired"
    true (List.length !captured >= 1);
  (match !captured with
   | (family, label, _) :: _ ->
       Alcotest.(check string) "family" "neodymem_test_card" family;
       Alcotest.(check string) "label" "user" label
   | [] -> Alcotest.fail "audit not captured")

(* Encoder ordering: families in lex order so diffs across scrapes
   are stable. *)
let test_encoder_deterministic_order () =
  let r = M.create () in
  let _ = M.counter r ~name:"neodymem_z" ~help:"" in
  let _ = M.counter r ~name:"neodymem_a" ~help:"" in
  let _ = M.counter r ~name:"neodymem_m" ~help:"" in
  let text = M.encode_text r in
  let pos_of name =
    let rec scan i =
      if i + String.length name > String.length text then -1
      else if String.sub text i (String.length name) = name then i
      else scan (i + 1)
    in scan 0
  in
  let pa = pos_of "neodymem_a" in
  let pm = pos_of "neodymem_m" in
  let pz = pos_of "neodymem_z" in
  Alcotest.(check bool) "a comes before m" true (pa < pm);
  Alcotest.(check bool) "m comes before z" true (pm < pz)

let () =
  Alcotest.run "neodymem-m10_5"
    [
      "config", [
        Alcotest.test_case "defaults match §16.7" `Quick test_defaults_match_spec;
        Alcotest.test_case "bytes parser: M/G suffixes" `Quick
          test_bytes_parser_iec_suffixes;
        Alcotest.test_case "--key=value form" `Quick test_parse_equals_form;
        Alcotest.test_case "unknown key rejected" `Quick test_unknown_key_rejected;
        Alcotest.test_case "pct validation [0,100]" `Quick test_pct_validation;
        Alcotest.test_case "set_runtime rejects Startup-only" `Quick
          test_set_runtime_rejects_startup;
        Alcotest.test_case "set_runtime accepts Runtime" `Quick
          test_set_runtime_accepts_runtime;
        Alcotest.test_case "show lists all keys" `Quick test_show_lists_all_keys;
        Alcotest.test_case "§16.7 ATMS knobs parsed" `Quick test_atms_knobs_parsed;
        Alcotest.test_case "§16.7 HNSW knobs parsed" `Quick test_hnsw_knobs_parsed;
        Alcotest.test_case "§16.7 duration s/min/h/d" `Quick test_duration_suffixes;
        Alcotest.test_case "§16.7 bool parser" `Quick test_bool_parser;
        Alcotest.test_case "§16.7 show grew to ≥ 40" `Quick test_show_count_grew;
        Alcotest.test_case "§20.2 AMR sidecar knobs"   `Quick test_amr_knobs;
        Alcotest.test_case "§5.3 --sync enum"          `Quick test_sync_enum;
      ];
      "metrics", [
        Alcotest.test_case "counter inc + label" `Quick test_counter_basic;
        Alcotest.test_case "gauge set overwrites" `Quick test_gauge_set_overwrites;
        Alcotest.test_case "histogram buckets accumulate"
          `Quick test_histogram_buckets;
        Alcotest.test_case "label cardinality cap → _other"
          `Quick test_label_cardinality_cap;
        Alcotest.test_case "encoder deterministic family order"
          `Quick test_encoder_deterministic_order;
      ];
    ]
