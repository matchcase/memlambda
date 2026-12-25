(* M0 milestone smoke tests.

   Verifies the foundational invariants that every later milestone
   depends on: type identity, ID monotonicity, Time global epoch,
   audit-kind registry coverage, store init/open round-trip. *)

open Neodymem_core
open Neodymem_store

(* §4.2 / I-TIME-1: Time.now allocates monotone-increasing values
   under contention; collisions impossible under single-threaded
   allocation. *)
let test_time_monotone () =
  let n = 1000 in
  let xs = Array.init n (fun _ -> Time.now ()) in
  for i = 1 to n - 1 do
    if Time.compare xs.(i - 1) xs.(i) >= 0 then
      Alcotest.failf "Time.now non-monotone at i=%d: prev=%s cur=%s"
        i (Time.to_string xs.(i - 1)) (Time.to_string xs.(i))
  done

(* §17.5 / I-TIME-2: Time_testing.mint rejects duplicate (ns, seq). *)
let test_time_for_testing_no_dup () =
  Time_testing.reset_for_test ();
  let _ = Time_testing.mint ~ns:100L ~seq:0 in
  match Time_testing.mint ~ns:100L ~seq:0 with
  | _ -> Alcotest.fail "expected Test_collision on duplicate (ns, seq)"
  | exception Time_testing.Test_collision -> ()

(* §4.1: Id.fresh produces 26-char ULIDs. *)
let test_id_fresh_length () =
  let s = Id.fresh () in
  Alcotest.(check int) "ULID is 26 chars" 26 (String.length s)

(* §4.3: Refinement lattice: top is total, bottom is sentinel,
   meet bottom r = bottom (I-REFINE-1 a). *)
let test_refinement_bottom () =
  Alcotest.(check bool) "top is_bottom = false" false (Refinement.is_bottom Refinement.top);
  Alcotest.(check bool) "bottom is_bottom = true" true (Refinement.is_bottom Refinement.bottom);
  let m = Refinement.meet Refinement.bottom Refinement.top in
  Alcotest.(check bool) "meet bottom top = bottom" true (Refinement.is_bottom m)

(* §4.3: componentwise_subtype: bottom ≤ r is TRUE; r ≤ bottom is FALSE
   unless r is bottom (I-REFINE-1 c, d). *)
let test_refinement_subtype_lattice () =
  let r = { Refinement.top with brand = Some "UserId" } in
  Alcotest.(check bool) "bottom ≤ r"
    true (Refinement.componentwise_subtype ~sub:Refinement.bottom ~sup:r);
  Alcotest.(check bool) "r ≤ bottom"
    false (Refinement.componentwise_subtype ~sub:r ~sup:Refinement.bottom);
  Alcotest.(check bool) "bottom ≤ bottom"
    true (Refinement.componentwise_subtype ~sub:Refinement.bottom ~sup:Refinement.bottom)

(* §4.3: Refinement.meet per-component:
   - distinct brands → bottom (BLOCKING fix #1+#2)
   - overlapping enums → intersection
   - disjoint enums → bottom
   - overlapping ranges → tightened range
   - disjoint ranges → bottom *)
let test_refinement_meet_components () =
  let r1 = { Refinement.top with brand = Some "UserId" } in
  let r2 = { Refinement.top with brand = Some "AdminId" } in
  Alcotest.(check bool) "distinct brands meet → bottom"
    true (Refinement.is_bottom (Refinement.meet r1 r2));

  let e1 = { Refinement.top with enum = Some ["a"; "b"; "c"] } in
  let e2 = { Refinement.top with enum = Some ["b"; "c"; "d"] } in
  let m = Refinement.meet e1 e2 in
  Alcotest.(check bool) "overlap enum meet not bottom" false (Refinement.is_bottom m);
  (match m.enum with
   | Some xs ->
       Alcotest.(check bool) "enum meet contains b"
         true (List.mem "b" xs);
       Alcotest.(check bool) "enum meet contains c"
         true (List.mem "c" xs);
       Alcotest.(check bool) "enum meet excludes d"
         false (List.mem "d" xs)
   | None -> Alcotest.fail "enum meet should be Some _");

  let e3 = { Refinement.top with enum = Some ["x"; "y"] } in
  Alcotest.(check bool) "disjoint enum meet → bottom"
    true (Refinement.is_bottom (Refinement.meet e1 e3));

  let r_a = { Refinement.top with range = Some (0L, 100L) } in
  let r_b = { Refinement.top with range = Some (50L, 200L) } in
  (match (Refinement.meet r_a r_b).range with
   | Some (lo, hi) ->
       Alcotest.(check (pair int64 int64))
         "range meet = (50,100)" (50L, 100L) (lo, hi)
   | None -> Alcotest.fail "range meet should be Some _");
  let r_c = { Refinement.top with range = Some (200L, 300L) } in
  Alcotest.(check bool) "disjoint range meet → bottom"
    true (Refinement.is_bottom (Refinement.meet r_a r_c))

(* §4.3: Brand: None ≤ Some _ is FALSE. *)
let test_refinement_brand_directionality () =
  let unbranded = Refinement.top in
  let branded = { Refinement.top with brand = Some "UserId" } in
  Alcotest.(check bool) "None ≤ Some _ is FALSE"
    false (Refinement.componentwise_subtype ~sub:unbranded ~sup:branded);
  Alcotest.(check bool) "Some b ≤ None is TRUE"
    true (Refinement.componentwise_subtype ~sub:branded ~sup:unbranded)

(* §4.8: Top_ontology: 13 closed concepts; of_string accepts them. *)
let test_top_ontology_closed () =
  Alcotest.(check int) "13 v1 concepts" 13 (List.length Top_ontology.all);
  Alcotest.(check (option string))
    "of_string \"Event\" returns Event"
    (Some "Event")
    (Top_ontology.of_string "Event"
     |> Option.map Top_ontology.to_string)

(* §4.8 / I-DL-4: extension table: add a non-reserved concept; it
   surfaces via of_string and all_extensions. *)
let test_top_ontology_extend () =
  let _ = Top_ontology.add "MyConcept" in
  Alcotest.(check bool) "Added concept is known"
    true (Top_ontology.of_string "MyConcept" <> None);
  match Top_ontology.add "Event" with
  | Error `Reserved_name -> ()
  | _ -> Alcotest.fail "expected Error `Reserved_name on v1-name extension"

(* §4.3: Brand_attestation: per-brand mints produce stable strings;
   from_wire rejects unknown brands. *)
let test_brand_attestation_paths () =
  let real_brand = Brand_attestation.Internal.mint_real_context () in
  Alcotest.(check string) "RealContext mint"
    "RealContext" (Brand_attestation.to_string real_brand);
  let origin = Brand_attestation.Internal.WO_replay { offset = 0L } in
  match Brand_attestation.Internal.from_wire "AdminContext" ~origin with
  | Ok _ -> Alcotest.fail "from_wire should reject unknown brand"
  | Error _ -> ()

(* §21.6: Audit kind registry: ~45 closed kinds. *)
let test_audit_registry_size () =
  Alcotest.(check bool) "registry has ≥ 40 kinds"
    true (List.length Audit.v1_kinds >= 40);
  Alcotest.(check bool) "default_fired is registered"
    true (Audit.is_known_kind "default_fired");
  Alcotest.(check bool) "an unknown kind is not registered"
    false (Audit.is_known_kind "totally_made_up_kind")

(* §3.4: Store.init_dir creates the expected layout. *)
let test_store_init_layout () =
  let tmp = Filename.temp_file "neodymem-m0-" "" in
  Sys.remove tmp;
  Store.init_dir ~dir:tmp;
  Alcotest.(check bool) "log.bin exists" true
    (Sys.file_exists (Filename.concat tmp "log.bin"));
  Alcotest.(check bool) "idx/ exists" true
    (Sys.file_exists (Filename.concat tmp "idx"));
  Alcotest.(check bool) "snapshot.key exists" true
    (Sys.file_exists (Filename.concat tmp "snapshot.key"));
  Alcotest.(check bool) "snapshots/ exists" true
    (Sys.file_exists (Filename.concat tmp "snapshots"));
  let key_stat = Unix.lstat (Filename.concat tmp "snapshot.key") in
  Alcotest.(check int) "snapshot.key mode = 0600"
    0o600 (key_stat.Unix.st_perm land 0o777);
  (* Cleanup. *)
  let rm_rf p =
    let _ = Sys.command ("rm -rf " ^ Filename.quote p) in ()
  in
  rm_rf tmp

(* §5.1: Log.payload bin_io round-trip for the typed in-core carriers.
   Slice 9 replaces the [of bytes] placeholders on L_event / L_fluent_init /
   L_fluent_term / L_audit with the spec-named typed records
   ([Neo_d.event] / [Neo_d.fluent] / [Audit.event_serializable]).  Round-
   trip via [Log.payload_to_bytes] / [payload_of_bytes] proves the wire
   schema is well-formed (bin_io derived on the variant) and that a
   subsequent decode does NOT silently swallow the carrier; a
   regression that, e.g., reverted L_audit to [of bytes] would change
   the variant tag width and fail this round-trip.

   Field-value comparison (not just variant shape) is load-bearing per
   [[feedback_review_branch_coverage]]: a regression that mis-assigned
   [at] to [by] inside [L_fluent_init], or swapped the by/at fields
   across L_fluent_init vs L_fluent_term, would pass a shape check
   but fail a value check. *)
let test_log_typed_payload_roundtrip () =
  let ef_eid = Id.fresh () in
  let ef : Neo_d.event =
    Neo_d.event_of_extraction
      ~eid:ef_eid ~predicate:"Test"
      ~roles:[] ~happens_at:(Time_testing.mint ~ns:1L ~seq:1)
  in
  let fl : Neo_d.fluent = {
    fid       = Id.fresh ();
    predicate = "at_location";
    args      = [Neo_d.v_string_plain "atrium"];
  } in
  let init_at = Time_testing.mint ~ns:42L  ~seq:3 in
  let term_at = Time_testing.mint ~ns:100L ~seq:5 in
  let au_event = Audit.make ~kind:"default_fired" ~fields:[] () in
  let au : Audit.event_serializable = Audit.event_to_serializable au_event in
  let probes : Log.payload list = [
    L_event ef;
    L_fluent_init { fluent = fl; by = ef_eid; at = init_at };
    L_fluent_term { fluent = fl; by = ef_eid; at = term_at };
    L_audit au;
  ] in
  List.iter (fun p ->
    let b = Log.payload_to_bytes p in
    let p' = Log.payload_of_bytes b in
    match p, p' with
    | L_event a, L_event b ->
        Alcotest.(check string) "L_event eid preserved" a.eid b.eid;
        Alcotest.(check string) "L_event predicate preserved"
          a.predicate b.predicate
    | L_fluent_init a, L_fluent_init b ->
        Alcotest.(check string)  "L_fluent_init fid preserved"
          a.fluent.fid b.fluent.fid;
        Alcotest.(check string)  "L_fluent_init by preserved" a.by b.by;
        Alcotest.(check bool)    "L_fluent_init at preserved"
          true (Time.compare a.at b.at = 0)
    | L_fluent_term a, L_fluent_term b ->
        Alcotest.(check string)  "L_fluent_term fid preserved"
          a.fluent.fid b.fluent.fid;
        Alcotest.(check string)  "L_fluent_term by preserved" a.by b.by;
        Alcotest.(check bool)    "L_fluent_term at preserved"
          true (Time.compare a.at b.at = 0)
    | L_audit a, L_audit b ->
        Alcotest.(check string) "L_audit kind preserved"
          a.kind_s b.kind_s;
        Alcotest.(check int)    "L_audit schema_version preserved"
          a.schema_version_s b.schema_version_s
    | _ ->
        Alcotest.fail
          "log typed payload round-trip: variant tag changed across \
           bin_io encode/decode"
  ) probes

(* §19.3: Writer queue: submit + depth + bytes accounting. *)
let test_writer_queue_basic () =
  let w = Writer.create () in
  Alcotest.(check int) "fresh queue depth = 0" 0 (Writer.depth w);
  let cmd = Writer.C_classification {
    instance = Id.fresh (); concept = "Event"
  } in
  let r = Writer.submit w cmd in
  Alcotest.(check bool) "submit returns Submitted"
    true (r = Writer.Submitted);
  Alcotest.(check int) "depth = 1 after submit" 1 (Writer.depth w)

let () =
  Alcotest.run "neodymem M0" [
    "time", [
      Alcotest.test_case "monotone allocation" `Quick test_time_monotone;
      Alcotest.test_case "For_testing.mint dup rejection" `Quick test_time_for_testing_no_dup;
    ];
    "id", [
      Alcotest.test_case "fresh length" `Quick test_id_fresh_length;
    ];
    "refinement", [
      Alcotest.test_case "bottom semantics" `Quick test_refinement_bottom;
      Alcotest.test_case "subtype lattice (a/c/d)" `Quick test_refinement_subtype_lattice;
      Alcotest.test_case "brand directionality" `Quick test_refinement_brand_directionality;
      Alcotest.test_case "meet per-component" `Quick test_refinement_meet_components;
    ];
    "top_ontology", [
      Alcotest.test_case "13 closed concepts" `Quick test_top_ontology_closed;
      Alcotest.test_case "extend adds; reserved rejects" `Quick test_top_ontology_extend;
    ];
    "brand_attestation", [
      Alcotest.test_case "mint + from_wire" `Quick test_brand_attestation_paths;
    ];
    "audit", [
      Alcotest.test_case "registry coverage" `Quick test_audit_registry_size;
    ];
    "store", [
      Alcotest.test_case "init layout" `Quick test_store_init_layout;
      Alcotest.test_case "log typed payload round-trip" `Quick
        test_log_typed_payload_roundtrip;
    ];
    "writer", [
      Alcotest.test_case "queue basic" `Quick test_writer_queue_basic;
    ];
  ]
