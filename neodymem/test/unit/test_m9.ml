(* M9: Extraction (§10) + Entity resolution (§11).  Pinned: I-EXT-1,
   I-EXT-2, I-EXT-3, I-EXT-4, I-ENT-1, I-ENT-2, I-ENT-3.

   I-EXT-1 (canonical normalization).  Same AMR string → byte-
   identical Neo_d.event_or_fluent.

   I-EXT-2 (confidence floor).  No extraction result has
   confidence > parser_confidence (we never inflate from the AMR
   path).  M9 ships the AMR-side check; the LLM fallback's
   discounted score is independently floored at 0.7 by the × 0.7
   discount on any score ≤ 1.0.

   I-EXT-3 (role mapping fidelity).  AMR → neo-D role assignment
   matches the §10.2 table on a labeled fixture.  M9 ships a
   small in-tree corpus (8 entries covering Actor / Patient /
   Recipient / Time_role / Location_role); the full ≥50-verb-frame
   corpus authoring is M9 follow-on.

   I-EXT-4 (LLM-fallback weak tagging).  Every result whose source
   path was the LLM fallback carries confidence < 0.8.

   I-ENT-1 (brand stability).  brand_of e is constant for the
   lifetime of e.

   I-ENT-2 (resolution determinism mod LLM).  Given fixed inputs
   and disabled LLM, resolve is deterministic.

   I-ENT-3 (mis-resolution as retractable assumption).  Each
   Existing resolution introduces an assumption such that
   subsequent retract_assumption causes consequents to lose
   their justification. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_extract
open Neodymem_entity

(* {1 Test fixtures.} *)

let mk_input s : Extract.input = { utterance = s; hint = None }

(* AMR fixture: "John gave Alice a book at noon at Boston"; a
   ditransitive verb_frame exercising :ARG0/:ARG1/:ARG2 + :time +
   :location at once. *)
let fixture_give_amr : Extract.amr_node = {
  variable = "g";
  concept  = "give-01";
  args = [
    ":ARG0", AA_node {
      variable = "john"; concept = "John";
      args = [];
    };
    ":ARG1", AA_node {
      variable = "book"; concept = "book";
      args = [];
    };
    ":ARG2", AA_node {
      variable = "alice"; concept = "Alice";
      args = [];
    };
    ":time", AA_string "noon";
    ":location", AA_string "Boston";
  ];
}

let dummy_at = Time_testing.mint ~ns:1_000_000L ~seq:0

(* {1 I-EXT-1; canonical normalization.} *)

let test_ext1_deterministic () =
  let r1 =
    Extract.extract_from_amr_node
      ~input:(mk_input "John gave Alice a book at noon at Boston")
      ~amr:fixture_give_amr
      ~parser_confidence:0.9
      ~at:dummy_at
      ~llm_score:None
      ~spans:[]
  in
  let r2 =
    Extract.extract_from_amr_node
      ~input:(mk_input "John gave Alice a book at noon at Boston")
      ~amr:fixture_give_amr
      ~parser_confidence:0.9
      ~at:dummy_at
      ~llm_score:None
      ~spans:[]
  in
  match r1, r2 with
  | Ok a, Ok b ->
      let bytes_a =
        match a.term with
        | EF_event e -> Neo_d.canonical_form e
        | _ -> Bytes.empty
      in
      let bytes_b =
        match b.term with
        | EF_event e -> Neo_d.canonical_form e
        | _ -> Bytes.empty
      in
      Alcotest.(check bool) "byte-identical canonical form"
        true (Bytes.equal bytes_a bytes_b)
  | _ -> Alcotest.fail "extract_from_amr_node failed"

(* {1 I-EXT-2; no confidence inflation from AMR path.} *)

let test_ext2_no_inflation () =
  (* For amr_strong_threshold or above we return parser_confidence
     unchanged; below weak we go through the LLM path which has
     its own discount.  Probe at .81 and .65 (weak-band). *)
  let probe pc =
    let r =
      Extract.extract_from_amr_node
        ~input:(mk_input "x")
        ~amr:fixture_give_amr
        ~parser_confidence:pc
        ~at:dummy_at
        ~llm_score:None
        ~spans:[]
    in
    match r with
    | Ok rr -> rr.confidence
    | Error _ -> 1.1   (* sentinel: failure means >1.0 ⇒ test fails *)
  in
  Alcotest.(check (float 1e-6)) "0.81 unchanged" 0.81 (probe 0.81);
  Alcotest.(check (float 1e-6)) "0.65 unchanged" 0.65 (probe 0.65);
  (* Below weak threshold + no LLM ⇒ very_weak; routed_confidence =
     parser_confidence (no inflation). *)
  Alcotest.(check (float 1e-6)) "0.5 unchanged (no LLM)" 0.5 (probe 0.5)

(* I-EXT-2 canary (NEODYMEM.md:3488): pc=0.3, llm_self_score=0.95.
   Pre-fix: result.confidence = 0.665, source.parser_confidence = 0.3,
   inflated by 0.365 absolute.  Post-fix: result.confidence ≤
   source.parser_confidence by construction.  This pins the post-fix
   contract: when LLM fires, source.parser_confidence is rewritten to
   the routed (discounted) score so I-EXT-2 holds with equality. *)
let test_ext2_no_inflation_llm_path () =
  let r =
    Extract.extract_from_amr_node
      ~input:(mk_input "y")
      ~amr:fixture_give_amr
      ~parser_confidence:0.3
      ~at:dummy_at
      ~llm_score:(Some 0.95)
      ~spans:[]
  in
  match r with
  | Error _ -> Alcotest.fail "extract_from_amr_node failed in LLM path"
  | Ok rr ->
      let stored_pc =
        match rr.source with
        | Atms_types.Extraction { parser_confidence; _ } -> parser_confidence
        | _ -> Alcotest.fail "expected Extraction source"
      in
      Alcotest.(check bool) "I-EXT-2: confidence ≤ source.parser_confidence"
        true (rr.confidence <= stored_pc +. 1e-9);
      (* Belt-and-braces: confidence is exactly the discounted score. *)
      Alcotest.(check (float 1e-6)) "discount applied" (0.95 *. 0.7) rr.confidence;
      Alcotest.(check (float 1e-6)) "stored_pc tracks routed" rr.confidence stored_pc

(* {1 I-EXT-3; role mapping fidelity (out-of-tree corpus module).}

   M9 follow-on now ships a ≥50-entry corpus authored under
   [test/corpus/extract/roles/role_corpus.ml] per §17.4 + §20.3.
   The corpus exercises each of the five default-mapped roles
   (Actor / Patient / Recipient / Time_role / Location_role) at
   least 5× per NEODYMEM.md:2160, plus 5 PropBank-override
   fixtures that thread Theme / Instrument / Source / Goal through
   [Extract.role_of_arc]'s override branch. *)

let role_set_equal (a : Neo_d.role list) (b : Neo_d.role list) : bool =
  let s_a = List.sort compare a and s_b = List.sort compare b in
  s_a = s_b

let test_ext3_role_mapping () =
  List.iter (fun (f : Role_corpus.fixture) ->
    let r =
      Extract.extract_from_amr_node
        ~input:(mk_input f.name)
        ~amr:f.amr
        ~parser_confidence:0.9
        ~at:dummy_at
        ~llm_score:None
        ~spans:[]
    in
    match r with
    | Error _ -> Alcotest.failf "fixture %s failed" f.name
    | Ok rr ->
        match rr.term with
        | EF_event e ->
            let actual_roles = List.map fst e.roles in
            Alcotest.(check bool)
              (Printf.sprintf "roles match for %s" f.name)
              true
              (role_set_equal actual_roles f.expected_roles)
        | _ -> Alcotest.failf "fixture %s produced non-event term" f.name
  ) Role_corpus.corpus

(* §17.4 corpus health: corpus size ≥ 50 + each focus role covered
   ≥ 5×.  Locks the spec quota at NEODYMEM.md:2160. *)
let test_ext3_corpus_quota () =
  Alcotest.(check bool) "corpus size ≥ 50"
    true (List.length Role_corpus.corpus >= 50);
  let check_role role label min_count =
    Alcotest.(check bool)
      (Printf.sprintf "role %s covered ≥ %d×" label min_count)
      true
      (Role_corpus.count_role role >= min_count)
  in
  check_role Neo_d.Actor         "Actor"          5;
  check_role Neo_d.Patient       "Patient"        5;
  check_role Neo_d.Recipient     "Recipient"      5;
  check_role Neo_d.Time_role     "Time_role"      5;
  check_role Neo_d.Location_role "Location_role"  5

(* PropBank-override smoke: pin that the override branch in
   [Extract.role_of_arc] genuinely fires.  Locks the failure mode
   "frame_overrides registered but lookup never hits it"; if the
   override silently regressed, [want-01]'s :ARG1 would map to
   Patient (default table) instead of Theme. *)
let test_ext3_propbank_override_fires () =
  let amr : Extract.amr_node = {
    variable = "wa"; concept = "want-01";
    args = [
      ":ARG0", AA_string "Mia";
      ":ARG1", AA_string "promotion";
    ];
  } in
  let r =
    Extract.extract_from_amr_node
      ~input:(mk_input "want override")
      ~amr ~parser_confidence:0.9
      ~at:dummy_at ~llm_score:None ~spans:[]
  in
  match r with
  | Error _ -> Alcotest.fail "want-01 extract failed"
  | Ok rr ->
      match rr.term with
      | EF_event e ->
          let roles = List.map fst e.roles in
          let has_theme   = List.mem Neo_d.Theme   roles in
          let has_patient = List.mem Neo_d.Patient roles in
          Alcotest.(check bool) "want-01 :ARG1 mapped to Theme (override)"
            true has_theme;
          Alcotest.(check bool) "want-01 :ARG1 NOT mapped to Patient (default)"
            false has_patient
      | _ -> Alcotest.fail "want-01 produced non-event term"

(* {1 I-EXT-4; LLM-fallback weak tagging.} *)

let test_ext4_llm_path_weak_tag () =
  (* For parser_confidence < 0.6, the LLM path fires.  llm_score *
     0.7 must be < 0.8 for any llm_score ≤ 1.0.  Probe the upper
     bound. *)
  let probe llm_score =
    let r =
      Extract.extract_from_amr_node
        ~input:(mk_input "x")
        ~amr:fixture_give_amr
        ~parser_confidence:0.5     (* triggers LLM path *)
        ~at:dummy_at
        ~llm_score:(Some llm_score)
        ~spans:[]
    in
    match r with
    | Ok rr -> rr.confidence
    | Error _ ->
        Alcotest.fail "extract_from_amr_node failed";
  in
  Alcotest.(check bool) "llm_score=1.0 → confidence < 0.8 (= 0.7)"
    true (probe 1.0 < 0.8);
  Alcotest.(check bool) "llm_score=0.95 → confidence < 0.8"
    true (probe 0.95 < 0.8);
  Alcotest.(check bool) "llm_score=0.5 → confidence < 0.8"
    true (probe 0.5 < 0.8)

(* {1 §10.4.1 sanitizer: brand stripped, Final-sink removed.} *)

let test_sanitizer_strips_brand () =
  (* Construct a value bearing a brand via For_testing (the only
     way to mint an unattested branded value); the sanitizer must
     strip it. *)
  let dirty = Neo_d_testing.mint_unattested_branded_value
                ~kind:`V_string
                ~brand:"FakeBrand"
                ~payload:"x"
  in
  let clean = Extract.sanitize_value dirty in
  let r = Neo_d.refinements_of_value clean in
  Alcotest.(check (option string)) "brand stripped" None r.brand

let test_sanitizer_strips_final_sink () =
  let dirty = Neo_d_testing.mint_final_sink_no_lineage ~payload:"x" in
  let clean = Extract.sanitize_value dirty in
  let r = Neo_d.refinements_of_value clean in
  match r.sink with
  | None -> ()
  | Some s when s.position <> "Final" -> ()
  | _ -> Alcotest.fail "Final-sink not stripped by sanitize_value"

(* {1 I-ENT-1; brand stability.} *)

let test_ent1_brand_stable () =
  let atms = Atms.create () in
  let store = Entity.create atms in
  let eid = Entity.insert_new store ~brand:"UserId"
              ~surface:"alice" ~description:"" in
  let b1 = Entity.brand_of store eid in
  let _ = Entity.resolve store
            ~surface:"alice" ~hint:(Some "UserId") in
  let b2 = Entity.brand_of store eid in
  Alcotest.(check string) "brand_of constant" b1 b2;
  Alcotest.(check string) "brand = UserId" "UserId" b1

(* {1 I-ENT-2; resolution determinism without LLM.} *)

let test_ent2_resolve_deterministic () =
  let atms = Atms.create () in
  let store = Entity.create atms in
  let _ : Id.entity_id = Entity.insert_new store ~brand:"UserId"
              ~surface:"bob" ~description:"" in
  let r1 = Entity.resolve store ~surface:"bob" ~hint:(Some "UserId") in
  let r2 = Entity.resolve store ~surface:"bob" ~hint:(Some "UserId") in
  match r1, r2 with
  | `Existing e1, `Existing e2 ->
      Alcotest.(check string) "resolve deterministic" e1 e2
  | _ -> Alcotest.fail "expected Existing on both"

(* {1 I-ENT-3; mis-resolution retract drains consequents.} *)

let test_ent3_misresolution_retract () =
  let atms = Atms.create () in
  let store = Entity.create atms in
  let eid = Entity.insert_new store ~brand:"UserId"
              ~surface:"alice" ~description:"" in
  (* Resolve alice → mints an aid; assert that aid against a
     belief; retract; assert belief's label drained. *)
  let event_id : Id.event_id = "EV_resolve_alice" in
  let aid = Entity.mint_resolution_assumption store
              ~event_id ~confidence:1.0 in
  let bid : Id.belief_id = "B_alice_works_at_acme" in
  Atms.set_label atms bid [Assumption_set.of_list [aid]];
  Alcotest.(check int) "consequents pre-retract = 1"
    1 (List.length (Atms.consequents atms aid));
  let _ = eid in
  (* Now retract the resolution. *)
  let report = Atms.retract_assumption atms aid
                 ~reason:Atms_nogood.EC_user_constraint in
  Alcotest.(check bool) "retract not deferred" false report.deferred;
  Alcotest.(check int) "consequents post-retract = 0"
    0 (List.length (Atms.consequents atms aid));
  let lab_post = Atms.label_of atms bid in
  Alcotest.(check int) "belief label drained"
    0 (Atms_label.cardinal_inner_sets lab_post)

(* {1 §11.2 brand bridging via Brand_attestation.from_wire.} *)

let test_brand_attestation_from_wire_via_entity () =
  let atms = Atms.create () in
  let store = Entity.create atms in
  let _ : Id.entity_id = Entity.insert_new store ~brand:"OrderId"
              ~surface:"order_42" ~description:"" in
  Entity.install_brand_check store;
  (* Fresh-from-wire validation should now accept "OrderId". *)
  let origin =
    Brand_attestation.Internal.WO_rpc {
      method_name = "test"; conn_id = "c0";
    }
  in
  match Brand_attestation.Internal.from_wire "OrderId" ~origin with
  | Ok _ -> ()
  | Error _ ->
      Alcotest.fail "Brand_attestation.from_wire rejected an Entity-minted brand"

(* {1 resolve_in_value rewrites V_string -> branded V_id.} *)

let test_resolve_in_value () =
  let atms = Atms.create () in
  let store = Entity.create atms in
  let eid = Entity.insert_new store ~brand:"UserId"
              ~surface:"alice" ~description:"" in
  let v = Neo_d.v_string_plain "alice" in
  let v' = Entity.resolve_in_value store v ~hint:(Some "UserId") in
  match v' with
  | V_id (e, r) ->
      Alcotest.(check string) "rewritten to entity_id" eid e;
      Alcotest.(check (option string))
        "branded with UserId" (Some "UserId") r.brand
  | _ -> Alcotest.fail "expected V_id after resolve_in_value"

(* {1 MEDIUM-2; entity_brand_check init guard.}

   Pre-fix: when boot forgot to call [Entity.install_brand_check], the
   default entity_brand_check returned false for everything and
   from_wire returned [`Unknown_brand], indistinguishable from a true
   unknown brand.  Post-fix: from_wire returns [`Hook_not_installed]
   when called against a non-closed-allowlist brand without prior
   set_entity_brand_check, so deployers can audit boot-time
   misconfig. *)
let test_brand_attestation_hook_not_installed () =
  Brand_attestation.Internal.reset_entity_brand_check_for_testing ();
  let origin =
    Brand_attestation.Internal.WO_rpc {
      method_name = "test"; conn_id = "c0";
    }
  in
  (* Closed-allowlist brand still resolves Ok regardless of hook
     install state.  This locks the "boot not run" failure mode against
     also breaking system brands. *)
  (match Brand_attestation.Internal.from_wire "RegisteredTool" ~origin with
   | Ok _ -> ()
   | Error _ ->
       Alcotest.fail "closed-allowlist brand rejected when hook uninstalled");
  (* Non-closed brand → distinguishable error. *)
  (match Brand_attestation.Internal.from_wire "OrderId" ~origin with
   | Error (`Hook_not_installed s) ->
       Alcotest.(check string) "hook-not-installed surfaces brand" "OrderId" s
   | Error (`Unknown_brand _) ->
       Alcotest.fail "got Unknown_brand; expected Hook_not_installed (regression)"
   | Error (`Origin_disallowed _) ->
       Alcotest.fail "got Origin_disallowed; expected Hook_not_installed"
   | Ok _ ->
       Alcotest.fail "from_wire accepted unknown brand without hook")

let test_brand_attestation_hook_installed_returns_unknown () =
  (* After install + with the brand absent from the entity store,
     from_wire returns Unknown_brand (not Hook_not_installed); the
     hook is installed but rejected the brand for cause. *)
  Brand_attestation.Internal.reset_entity_brand_check_for_testing ();
  let atms = Atms.create () in
  let store = Entity.create atms in
  Entity.install_brand_check store;
  let origin =
    Brand_attestation.Internal.WO_rpc {
      method_name = "test"; conn_id = "c0";
    }
  in
  match Brand_attestation.Internal.from_wire "MissingBrand" ~origin with
  | Error (`Unknown_brand _) -> ()
  | Error (`Hook_not_installed _) ->
      Alcotest.fail "got Hook_not_installed after install; installed flag not flipped"
  | Error _ -> Alcotest.fail "expected Unknown_brand"
  | Ok _ -> Alcotest.fail "from_wire accepted brand absent from entity store"

(* {1 LOW-1; resolve_in_value preserves non-brand refinements.}

   Pre-fix: the V_string non-brand refinements were dropped on rewrite
   to V_id.  Post-fix: taint_lineage and sink (when not Final)
   survive; brand is still set to the entity's attestation. *)
let test_resolve_in_value_preserves_non_brand_refinements () =
  let atms = Atms.create () in
  let store = Entity.create atms in
  let eid = Entity.insert_new store ~brand:"UserId"
              ~surface:"alice" ~description:"" in
  let dirty_refinement : Refinement.t =
    { Refinement.top with
      taint_lineage = Refinement.TL_extraction_stripped;
      sink = Some { sink_kind = "log"; position = "Fragment" };
    }
  in
  let v = Neo_d.v_string_with_refinements ~s:"alice"
            ~refinements:dirty_refinement
  in
  let v' = Entity.resolve_in_value store v ~hint:(Some "UserId") in
  match v' with
  | V_id (e, r) ->
      Alcotest.(check string) "rewritten to entity_id" eid e;
      Alcotest.(check (option string)) "branded with UserId"
        (Some "UserId") r.brand;
      Alcotest.(check bool) "taint_lineage preserved" true
        (r.taint_lineage = Refinement.TL_extraction_stripped);
      (match r.sink with
       | Some s when s.position = "Fragment" -> ()
       | _ -> Alcotest.fail "non-Final sink dropped on rewrite")
  | _ -> Alcotest.fail "expected V_id after resolve_in_value"

(* {1 LOW-2; AMR placeholder strings cannot collide with concepts.}

   Pre-fix: AA_var_ref emitted the literal "<var>"; AA_node emitted
   the bare concept name.  A real AMR concept literally equal to
   "<var>" or to another node's concept would collide.  Post-fix:
   placeholders are NUL-prefixed sentinels, which never appear in
   PropBank/AMRBART output (concept strings are 7-bit ASCII without
   NULs). *)
let test_amr_placeholders_no_collision () =
  let amr_with_collidable_concept : Extract.amr_node = {
    variable = "x"; concept = "see-01";
    args = [
      (* :ARG0 is a node whose concept is literally "<var>"; pre-fix,
         this collided with AA_var_ref's placeholder. *)
      ":ARG0", AA_node {
        variable = "v"; concept = "<var>"; args = [];
      };
      ":ARG1", AA_var_ref "v";
    ];
  } in
  let r =
    Extract.extract_from_amr_node
      ~input:(mk_input "x")
      ~amr:amr_with_collidable_concept
      ~parser_confidence:0.9
      ~at:dummy_at
      ~llm_score:None
      ~spans:[]
  in
  match r with
  | Error _ -> Alcotest.fail "extract failed on collision fixture"
  | Ok rr -> (
      match rr.term with
      | EF_event e ->
          let arg0_str =
            match List.assoc Neo_d.Actor e.roles with
            | V_string { s; _ } -> s
            | _ -> Alcotest.fail "ARG0 not V_string"
          in
          let arg1_str =
            match List.assoc Neo_d.Patient e.roles with
            | V_string { s; _ } -> s
            | _ -> Alcotest.fail "ARG1 not V_string"
          in
          Alcotest.(check bool) "var-ref and node-concept emit distinct strings"
            true (arg0_str <> arg1_str);
          (* Also verify both contain the NUL prefix (sentinel
             discipline). *)
          Alcotest.(check bool) "node placeholder NUL-prefixed"
            true (String.length arg0_str > 0 && arg0_str.[0] = '\x00');
          Alcotest.(check bool) "var placeholder NUL-prefixed"
            true (String.length arg1_str > 0 && arg1_str.[0] = '\x00')
      | _ -> Alcotest.fail "expected event")

(* {1 §11.2 + §5.2: entity LMDB DBI persistence (M9 follow-on).}

   Recovery contract: insert N entities through a substrate-mode
   [Entity.create_with_env], close the env, reopen, and assert that
   every entity's record + brand + surface lookup survives the
   round-trip.  Locks the failure mode "Entity.t kept records only
   in RAM and the second daemon boot lost everything". *)

let with_tmp_lmdb_env ~f =
  let tmp = Filename.temp_file "neodymem-m9-recovery-" "" in
  Sys.remove tmp;            (* temp_file creates a regular file; we want a directory *)
  Unix.mkdir tmp 0o700;
  let cleanup () =
    let rec rm_rf path =
      if Sys.is_directory path then begin
        let entries = Sys.readdir path in
        Array.iter (fun e -> rm_rf (Filename.concat path e)) entries;
        Unix.rmdir path
      end else
        Sys.remove path
    in
    (try rm_rf tmp with _ -> ())
  in
  match f tmp with
  | result -> cleanup (); result
  | exception e -> cleanup (); raise e

let test_entity_lmdb_recovery () =
  with_tmp_lmdb_env ~f:(fun tmp_dir ->
    (* Phase 1: open env, insert 3 entities, close. *)
    let saved_eids =
      let env = Neodymem_store.Lmdb_env.open_env
        ~path:tmp_dir ~map_size_gib:1L
      in
      let atms = Atms.create () in
      let store = Entity.create_with_env ~env atms in
      let e1 = Entity.insert_new store ~brand:"UserId"
                 ~surface:"alice"
                 ~description:"Alice the analyst" in
      let e2 = Entity.insert_new store ~brand:"UserId"
                 ~surface:"bob"
                 ~description:"Bob the builder" in
      let e3 = Entity.insert_new store ~brand:"OrderId"
                 ~surface:"order_42"
                 ~description:"the test order" in
      Neodymem_store.Lmdb_env.close env;
      [e1; e2; e3]
    in
    (* Phase 2: reopen env in a fresh process-shaped scope.  Entity
       records, brands, and surface lookups should all replay. *)
    let env = Neodymem_store.Lmdb_env.open_env
      ~path:tmp_dir ~map_size_gib:1L
    in
    let atms = Atms.create () in
    let store = Entity.create_with_env ~env atms in
    (* Each eid round-trips with its brand intact. *)
    List.iter2 (fun expected_brand eid ->
      match Entity.lookup store eid with
      | None -> Alcotest.failf "eid %s lost on recovery" eid
      | Some r ->
          Alcotest.(check string)
            (Printf.sprintf "brand survives recovery (%s)" expected_brand)
            expected_brand r.brand
    ) ["UserId"; "UserId"; "OrderId"] saved_eids;
    (* Surface lookup still works (lowercased). *)
    let r1 = Entity.resolve store ~surface:"alice" ~hint:(Some "UserId") in
    (match r1 with
     | `Existing e ->
         Alcotest.(check string)
           "surface→eid lookup survives recovery"
           (List.nth saved_eids 0) e
     | _ ->
         Alcotest.fail "resolve alice did not return Existing post-recovery");
    (* Brand check is rebuilt and accepts each replayed brand. *)
    Entity.install_brand_check store;
    let origin =
      Brand_attestation.Internal.WO_rpc {
        method_name = "test"; conn_id = "c0";
      }
    in
    (match Brand_attestation.Internal.from_wire "OrderId" ~origin with
     | Ok _ -> ()
     | Error _ ->
         Alcotest.fail "OrderId not in known_brands post-recovery; replay missed it");
    Neodymem_store.Lmdb_env.close env)

(* {1 §10.2: AMRBART sidecar driver (M9 follow-on).}

   Pins the request/response wire format and the I/O envelope
   around a child process.  Tests substitute a tiny shell script
   for the AMRBART binary; the driver only knows about the wire.

   Failure-mode coverage: each error path in [Amr_driver.parse]
   has a corresponding fixture (sidecar that exits silently, sidecar
   that emits malformed JSON, sidecar that omits a required field). *)

let with_tmp_dir ~f =
  let tmp = Filename.temp_file "neodymem-m9-amr-" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o700;
  let cleanup () =
    let rec rm_rf path =
      if Sys.is_directory path then begin
        Array.iter (fun e -> rm_rf (Filename.concat path e))
          (Sys.readdir path);
        Unix.rmdir path
      end else Sys.remove path
    in
    (try rm_rf tmp with _ -> ())
  in
  match f tmp with
  | result -> cleanup (); result
  | exception e -> cleanup (); raise e

(* Write a shell script that consumes one request line and prints
   the supplied [response_json].  Returns the script path. *)
let write_mock_sidecar ~tmp_dir ~response_json : string =
  let path = Filename.concat tmp_dir "mock_sidecar.sh" in
  let oc = open_out path in
  output_string oc "#!/bin/sh\nread line\n";
  output_string oc "printf '%s\\n' '";
  (* Single-quote-safe: split single quotes if the response contains
     any.  Our test fixtures don't, so we keep it simple. *)
  output_string oc response_json;
  output_string oc "'\n";
  close_out oc;
  Unix.chmod path 0o755;
  path

(* Mock sidecar that exits immediately without responding.  Used to
   test [Sidecar_closed_unexpectedly]. *)
let write_silent_sidecar ~tmp_dir : string =
  let path = Filename.concat tmp_dir "silent_sidecar.sh" in
  let oc = open_out path in
  output_string oc "#!/bin/sh\nexit 0\n";
  close_out oc;
  Unix.chmod path 0o755;
  path

(* Mock sidecar that emits one malformed JSON line. *)
let write_malformed_sidecar ~tmp_dir : string =
  let path = Filename.concat tmp_dir "malformed_sidecar.sh" in
  let oc = open_out path in
  output_string oc "#!/bin/sh\nread line\necho 'not-valid-json{['\n";
  close_out oc;
  Unix.chmod path 0o755;
  path

let give_01_response_json =
  "{\"amr\":{\"variable\":\"g\",\"concept\":\"give-01\",\
    \"args\":[\
      [\":ARG0\",{\"kind\":\"string\",\"value\":\"John\"}],\
      [\":ARG1\",{\"kind\":\"string\",\"value\":\"book\"}],\
      [\":ARG2\",{\"kind\":\"string\",\"value\":\"Alice\"}]\
    ]},\
    \"confidence\":0.85,\
    \"spans\":[[0,4],[5,9]]}"

let test_amr_driver_round_trip () =
  with_tmp_dir ~f:(fun tmp_dir ->
    let cmd = write_mock_sidecar ~tmp_dir
                ~response_json:give_01_response_json in
    match Amr_driver.start { cmd; args = [||] } with
    | Error e ->
        Alcotest.failf "spawn failed: %s"
          (Amr_driver.spawn_error_to_string e)
    | Ok driver ->
        let r = Amr_driver.parse driver
                  ~text:"John gave Alice a book"
                  ~hint:None in
        Amr_driver.close driver;
        match r with
        | Error e ->
            Alcotest.failf "parse failed: %s"
              (Amr_driver.spawn_error_to_string e)
        | Ok parsed ->
            Alcotest.(check string) "concept round-trips"
              "give-01" parsed.amr.concept;
            Alcotest.(check (float 1e-6)) "confidence round-trips"
              0.85 parsed.confidence;
            Alcotest.(check int) "spans count" 2 (List.length parsed.spans);
            (match parsed.spans with
             | [(0, 4); (5, 9)] -> ()
             | _ -> Alcotest.fail "spans payload not preserved");
            Alcotest.(check int) "args count" 3 (List.length parsed.amr.args))

(* Pins the end-to-end flow: sidecar response feeds into
   [extract_via_sidecar] and the resulting [Extract.result] reports
   the same role mapping that the in-process [extract_from_amr_node]
   path produces.  Locks the failure mode "driver decoded the JSON
   but the normalizer dropped roles silently". *)
let test_extract_via_sidecar_roles () =
  with_tmp_dir ~f:(fun tmp_dir ->
    let cmd = write_mock_sidecar ~tmp_dir
                ~response_json:give_01_response_json in
    match Amr_driver.start { cmd; args = [||] } with
    | Error e ->
        Alcotest.failf "spawn failed: %s"
          (Amr_driver.spawn_error_to_string e)
    | Ok driver ->
        let r =
          Extract.extract_via_sidecar
            ~driver
            ~input:(mk_input "John gave Alice a book")
            ~at:dummy_at
        in
        Amr_driver.close driver;
        match r with
        | Error _ ->
            Alcotest.fail "extract_via_sidecar returned Error"
        | Ok rr ->
            Alcotest.(check (float 1e-6))
              "confidence preserved end-to-end" 0.85 rr.confidence;
            (match rr.term with
             | EF_event e ->
                 let roles = List.map fst e.roles in
                 let has r = List.mem r roles in
                 Alcotest.(check bool) "Actor present"     true (has Neo_d.Actor);
                 Alcotest.(check bool) "Patient present"   true (has Neo_d.Patient);
                 Alcotest.(check bool) "Recipient present" true (has Neo_d.Recipient)
             | _ -> Alcotest.fail "expected EF_event"))

let test_amr_driver_silent_close () =
  with_tmp_dir ~f:(fun tmp_dir ->
    let cmd = write_silent_sidecar ~tmp_dir in
    match Amr_driver.start { cmd; args = [||] } with
    | Error e ->
        Alcotest.failf "spawn failed: %s"
          (Amr_driver.spawn_error_to_string e)
    | Ok driver ->
        let r = Amr_driver.parse driver ~text:"x" ~hint:None in
        Amr_driver.close driver;
        match r with
        | Error Sidecar_closed_unexpectedly -> ()
        | Error e ->
            Alcotest.failf "expected Sidecar_closed_unexpectedly, got %s"
              (Amr_driver.spawn_error_to_string e)
        | Ok _ ->
            Alcotest.fail "parse returned Ok against silent sidecar")

let test_amr_driver_malformed_response () =
  with_tmp_dir ~f:(fun tmp_dir ->
    let cmd = write_malformed_sidecar ~tmp_dir in
    match Amr_driver.start { cmd; args = [||] } with
    | Error e ->
        Alcotest.failf "spawn failed: %s"
          (Amr_driver.spawn_error_to_string e)
    | Ok driver ->
        let r = Amr_driver.parse driver ~text:"x" ~hint:None in
        Amr_driver.close driver;
        match r with
        | Error (Sidecar_response_malformed _) -> ()
        | Error e ->
            Alcotest.failf
              "expected Sidecar_response_malformed, got %s"
              (Amr_driver.spawn_error_to_string e)
        | Ok _ ->
            Alcotest.fail "parse returned Ok against malformed sidecar")

(* M9-FOLLOWON-REVIEW LOW-1: round-trip JSON encoder/decoder symmetry.

   The encoders [amr_arg_to_json] / [amr_node_to_json] in [Amr_driver]
   are exposed for test fixtures but had no consumer in the live tests;
   only [AA_string] decoding was exercised end-to-end via
   [give_01_response_json].  This test feeds a deliberately mixed
   tree (recursive [AA_node], [AA_var_ref], [AA_int], [AA_string])
   through encode → decode and asserts structural equality, locking
   the recursive case symmetry. *)
let test_amr_driver_json_round_trip () =
  let inner : Extract.amr_node = {
    variable = "x"; concept = "person";
    args = [
      ":name", AA_string "Alice";
      ":age",  AA_int 42L;
    ];
  } in
  let root : Extract.amr_node = {
    variable = "g"; concept = "give-01";
    args = [
      ":ARG0", AA_node inner;
      ":ARG1", AA_string "book";
      ":ARG2", AA_var_ref "x";
      ":time", AA_int 1700000000L;
    ];
  } in
  let json = Amr_driver.amr_node_to_json root in
  let round = Amr_driver.amr_node_of_json json in
  Alcotest.(check string) "root concept round-trips"
    root.concept round.concept;
  Alcotest.(check string) "root variable round-trips"
    root.variable round.variable;
  Alcotest.(check int) "root arg count round-trips"
    (List.length root.args) (List.length round.args);
  (* Spot-check each arg variant. *)
  (match List.assoc ":ARG0" round.args with
   | AA_node n ->
       Alcotest.(check string) "nested concept survives"
         "person" n.concept;
       (match List.assoc ":age" n.args with
        | AA_int i ->
            Alcotest.(check string) "nested AA_int survives"
              "42" (Int64.to_string i)
        | _ -> Alcotest.fail "nested :age decoded as wrong arg variant")
   | _ -> Alcotest.fail ":ARG0 decoded as wrong arg variant");
  (match List.assoc ":ARG2" round.args with
   | AA_var_ref name ->
       Alcotest.(check string) "AA_var_ref payload round-trips"
         "x" name
   | _ -> Alcotest.fail ":ARG2 not decoded as AA_var_ref");
  (match List.assoc ":time" round.args with
   | AA_int i ->
       Alcotest.(check string) "AA_int (large int64) round-trips"
         "1700000000" (Int64.to_string i)
   | _ -> Alcotest.fail ":time not decoded as AA_int")

(* M9-FOLLOWON-REVIEW LOW-2: exercise the [entity_surface] DBI read
   path.  The live Entity API reads from the in-RAM [by_surface]
   Hashtbl (rebuilt from [entity_dbi] on open), so [entities_of_
   surface] would never fire under normal operation.  This test calls
   it directly to lock that the on-disk surface DBI carries the
   inserted (surface, eid) pairs; guarding against silent corruption
   of the cache that a future cross-process reader would depend on. *)
let test_entity_surface_dbi_read () =
  with_tmp_lmdb_env ~f:(fun tmp_dir ->
    let env = Neodymem_store.Lmdb_env.open_env
      ~path:tmp_dir ~map_size_gib:1L
    in
    let atms = Atms.create () in
    let store = Entity.create_with_env ~env atms in
    let _e1 = Entity.insert_new store ~brand:"UserId"
                ~surface:"alice" ~description:"" in
    let _e2 = Entity.insert_new store ~brand:"UserId"
                ~surface:"alice" ~description:"" in
    let _ = _e1 and _ = _e2 in
    let _e3 = Entity.insert_new store ~brand:"OrderId"
                ~surface:"order_1" ~description:"" in
    let _ = _e3 in
    (* Read the surface DBI directly. *)
    let surface_dbi = Entity_surface_dbi.open_existing env in
    let alice_eids =
      Entity_surface_dbi.entities_of_surface surface_dbi "alice"
    in
    Alcotest.(check int) "two eids share surface 'alice'"
      2 (List.length alice_eids);
    let order_eids =
      Entity_surface_dbi.entities_of_surface surface_dbi "order_1"
    in
    Alcotest.(check int) "one eid for surface 'order_1'"
      1 (List.length order_eids);
    let absent_eids =
      Entity_surface_dbi.entities_of_surface surface_dbi "missing"
    in
    Alcotest.(check int) "absent surface returns []"
      0 (List.length absent_eids);
    Neodymem_store.Lmdb_env.close env)

(* M9-FOLLOWON-REVIEW MEDIUM-1: poison-on-error regression.

   Pre-fix: a malformed sidecar response left the driver handle live,
   so a follow-up [parse] would write its request and then read
   whatever stale bytes were left in the pipe; silently decoding
   them as the new reply.  Post-fix: any error in [parse] flips
   [t.closed], so subsequent calls fail-fast with
   [Sidecar_closed_unexpectedly] and a supervisor can restart the
   sidecar cleanly. *)
let test_amr_driver_poisons_on_malformed () =
  with_tmp_dir ~f:(fun tmp_dir ->
    let cmd = write_malformed_sidecar ~tmp_dir in
    match Amr_driver.start { cmd; args = [||] } with
    | Error e ->
        Alcotest.failf "spawn failed: %s"
          (Amr_driver.spawn_error_to_string e)
    | Ok driver ->
        let r1 = Amr_driver.parse driver ~text:"x" ~hint:None in
        (match r1 with
         | Error (Sidecar_response_malformed _) -> ()
         | _ -> Alcotest.fail
                  "first parse against malformed sidecar should fail");
        (* Second call must fail-fast: the handle is poisoned. *)
        let r2 = Amr_driver.parse driver ~text:"y" ~hint:None in
        Amr_driver.close driver;
        match r2 with
        | Error Sidecar_closed_unexpectedly -> ()
        | Error e ->
            Alcotest.failf
              "expected Sidecar_closed_unexpectedly post-poison, got %s"
              (Amr_driver.spawn_error_to_string e)
        | Ok _ ->
            Alcotest.fail
              "second parse on poisoned handle returned Ok (regression)")

(* {1 Suite.} *)

let () =
  let open Alcotest in
  run "neodymem M9" [
    "i_ext_1", [
      test_case "I-EXT-1 deterministic normalization" `Quick
        test_ext1_deterministic;
    ];
    "i_ext_2", [
      test_case "I-EXT-2 no confidence inflation (AMR path)" `Quick
        test_ext2_no_inflation;
      test_case "I-EXT-2 canary (LLM path, pc=0.3, llm=0.95)" `Quick
        test_ext2_no_inflation_llm_path;
    ];
    "i_ext_3", [
      test_case "I-EXT-3 role mapping fidelity (corpus)" `Quick
        test_ext3_role_mapping;
      test_case "I-EXT-3 corpus quota (≥50 entries; each focus role ≥5×)"
        `Quick test_ext3_corpus_quota;
      test_case "I-EXT-3 PropBank override branch fires (want-01)"
        `Quick test_ext3_propbank_override_fires;
    ];
    "i_ext_4", [
      test_case "I-EXT-4 LLM fallback ⇒ confidence < 0.8" `Quick
        test_ext4_llm_path_weak_tag;
    ];
    "sanitizer", [
      test_case "§10.4.1 strips brand" `Quick
        test_sanitizer_strips_brand;
      test_case "§10.4.1 strips Final-sink" `Quick
        test_sanitizer_strips_final_sink;
    ];
    "i_ent_1", [
      test_case "I-ENT-1 brand stable post-mint" `Quick
        test_ent1_brand_stable;
    ];
    "i_ent_2", [
      test_case "I-ENT-2 resolve deterministic without LLM" `Quick
        test_ent2_resolve_deterministic;
    ];
    "i_ent_3", [
      test_case "I-ENT-3 mis-resolution retract drains consequents"
        `Quick test_ent3_misresolution_retract;
    ];
    "brand_attestation_bridge", [
      test_case "§11.2 from_wire accepts Entity-minted brand" `Quick
        test_brand_attestation_from_wire_via_entity;
      test_case "MEDIUM-2 from_wire signals Hook_not_installed before boot wiring"
        `Quick test_brand_attestation_hook_not_installed;
      test_case "MEDIUM-2 from_wire returns Unknown_brand once hook installed"
        `Quick test_brand_attestation_hook_installed_returns_unknown;
    ];
    "resolve_in_value", [
      test_case "resolve_in_value rewrites V_string → V_id" `Quick
        test_resolve_in_value;
      test_case "LOW-1 resolve_in_value preserves taint_lineage + sink"
        `Quick test_resolve_in_value_preserves_non_brand_refinements;
    ];
    "amr_placeholders", [
      test_case "LOW-2 AA_var_ref and AA_node placeholders cannot collide"
        `Quick test_amr_placeholders_no_collision;
    ];
    "entity_lmdb_recovery", [
      test_case "§5.2 + §11.2 entity DBI replays records on env reopen"
        `Quick test_entity_lmdb_recovery;
      test_case "M9-FOLLOWON-REVIEW LOW-2 entity_surface DBI read path"
        `Quick test_entity_surface_dbi_read;
    ];
    "amr_sidecar_driver", [
      test_case "§10.2 driver round-trips parse request through mock sidecar"
        `Quick test_amr_driver_round_trip;
      test_case "§10.2 extract_via_sidecar preserves role mapping end-to-end"
        `Quick test_extract_via_sidecar_roles;
      test_case "§10.2 driver surfaces Sidecar_closed_unexpectedly on silent exit"
        `Quick test_amr_driver_silent_close;
      test_case "§10.2 driver surfaces Sidecar_response_malformed on bad JSON"
        `Quick test_amr_driver_malformed_response;
      test_case "M9-FOLLOWON-REVIEW LOW-1 amr_node JSON encode/decode round-trip"
        `Quick test_amr_driver_json_round_trip;
      test_case "M9-FOLLOWON-REVIEW MEDIUM-1 driver poisons handle after malformed reply"
        `Quick test_amr_driver_poisons_on_malformed;
    ];
  ]
