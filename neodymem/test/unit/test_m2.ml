(* M2: DL classifier tests.
   Pins I-DL-1 (soundness), I-DL-2 (latency), I-DL-3 (role-keyed
   cache stability), I-DL-4 (extend-tbox runtime semantics). *)

open Neodymem_core
open Neodymem_atms
open Neodymem_dl.Dl_types
module Dl = Neodymem_dl.Dl

(* ---------- helpers ---------- *)

let load_top_dl () : tbox =
  Dl.load_tbox_string {|
    (tbox
      (subsumes Episode (some has_outcome Outcome))
      (subsumes Belief  (some has_label AssumptionLabel))
      (subsumes Event   (some happens_at Time))
      (subsumes Agent   (and Top (not Object)))
      (subsumes Object  (and Top (not Agent)))
      (disjoint Agent Object)
      (disjoint RealContext HypotheticalContext))
  |}

(* ---------- I-DL-1: classification soundness ---------- *)

let test_subsumes_reflexive () =
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  Alcotest.(check bool) "C ⊑ C" true
    (Dl.subsumes ~tbox ~sub:(C_atom "Episode") ~sup:(C_atom "Episode"));
  Alcotest.(check bool) "Top ⊑ Top" true
    (Dl.subsumes ~tbox ~sub:C_top ~sup:C_top);
  Alcotest.(check bool) "Bot ⊑ anything" true
    (Dl.subsumes ~tbox ~sub:C_bot ~sup:(C_atom "Episode"))

let test_subsumes_axiom_following () =
  (* Episode ⊑ ∃has_outcome.Outcome: direct axiom *)
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  Alcotest.(check bool) "Episode ⊑ ∃has_outcome.Outcome" true
    (Dl.subsumes ~tbox
       ~sub:(C_atom "Episode")
       ~sup:(C_some ("has_outcome", C_atom "Outcome")))

let test_subsumes_disjointness () =
  (* Agent and Object are declared disjoint *)
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  Alcotest.(check bool) "Agent ⊑ ¬Object" true
    (Dl.subsumes ~tbox
       ~sub:(C_atom "Agent")
       ~sup:(C_neg (C_atom "Object")));
  Alcotest.(check bool) "Agent NOT ⊑ Object" false
    (Dl.subsumes ~tbox
       ~sub:(C_atom "Agent")
       ~sup:(C_atom "Object"))

let test_subsumes_negative () =
  (* Foo is unrelated; no axiom forces Foo ⊑ Episode *)
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  Alcotest.(check bool) "Foo NOT ⊑ Episode" false
    (Dl.subsumes ~tbox ~sub:(C_atom "Foo") ~sup:(C_atom "Episode"));
  Alcotest.(check bool) "Foo NOT ⊑ Bot" false
    (Dl.subsumes ~tbox ~sub:(C_atom "Foo") ~sup:C_bot)

let test_classify_episode () =
  (* x : Episode + role-fact has_outcome → success; classify must
     return at least Episode in its output. *)
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  let x  = Id.fresh () in
  let oc = Id.fresh () in
  let abox : abox = {
    instances = [ (x, C_atom "Episode") ];
    role_facts = [ (x, "has_outcome", V_entity oc) ];
  } in
  let cs = Dl.classify ~tbox ~abox x in
  let names = List.filter_map (function C_atom n -> Some n | _ -> None) cs in
  Alcotest.(check bool) "classify returns Episode" true
    (List.mem "Episode" names)

let test_consistent_simple () =
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  let x = Id.fresh () in
  let abox = {
    instances = [ (x, C_atom "Agent") ];
    role_facts = [];
  } in
  Alcotest.(check bool) "consistent (Agent only)" true
    (Dl.consistent ~tbox ~abox);
  let abox_bad = {
    instances = [ (x, C_atom "Agent"); (x, C_atom "Object") ];
    role_facts = [];
  } in
  Alcotest.(check bool) "inconsistent (Agent ⊓ Object; disjoint)" false
    (Dl.consistent ~tbox ~abox:abox_bad)

(* ---------- I-DL-2: latency under |ABox| ≤ 100 ---------- *)

let test_dl_classify_latency_corpus () =
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  (* Build a 100-instance ABox: 50 Episodes (each with a has_outcome
     fact) + 50 Agents.  classify each one. *)
  let n = 100 in
  let entities = Array.init n (fun _ -> Id.fresh ()) in
  let outcomes = Array.init 50 (fun _ -> Id.fresh ()) in
  let instances =
    let acc = ref [] in
    for i = 0 to 49 do
      acc := (entities.(i), C_atom "Episode") :: !acc
    done;
    for i = 50 to 99 do
      acc := (entities.(i), C_atom "Agent") :: !acc
    done;
    !acc
  in
  let role_facts =
    let acc = ref [] in
    for i = 0 to 49 do
      acc := (entities.(i), "has_outcome", V_entity outcomes.(i)) :: !acc
    done;
    !acc
  in
  let abox = { instances; role_facts } in
  let t0 = Unix.gettimeofday () in
  for i = 0 to n - 1 do
    let _ = Dl.classify ~tbox ~abox entities.(i) in
    ()
  done;
  let elapsed_ms = (Unix.gettimeofday () -. t0) *. 1000.0 in
  Alcotest.(check bool)
    (Printf.sprintf "classify-100 ≤ 50ms (got %.1fms)" elapsed_ms)
    true (elapsed_ms <= 50.0)

(* B1 from M2 review: cache must not alias across distinct TBoxes,
   even when their version counters happen to match.  Two tboxes
   built from different axiom lists must produce different cache
   keys; without the content hash, both would key on version=1. *)
let test_cache_no_alias_across_tboxes () =
  Dl.cache_clear ();
  let t1 = Dl.load_tbox_string {|
    (tbox (subsumes A B) (subsumes B C))
  |} in
  let t2 = Dl.load_tbox_string {|
    (tbox (subsumes A C))   ;; B not present at all
  |} in
  Alcotest.(check int) "both tboxes built fresh, version=1"
    t1.version t2.version;
  Alcotest.(check bool) "tbox hashes differ"
    true (t1.hash <> t2.hash);
  (* Under t1: A ⊑ B holds (axiom).  Under t2: A ⊑ B does NOT hold. *)
  Alcotest.(check bool) "t1: A ⊑ B (via axiom)" true
    (Dl.subsumes ~tbox:t1 ~sub:(C_atom "A") ~sup:(C_atom "B"));
  Alcotest.(check bool) "t2: A NOT ⊑ B (no axiom)" false
    (Dl.subsumes ~tbox:t2 ~sub:(C_atom "A") ~sup:(C_atom "B"));
  (* And in the other order; confirms the second call is not
     reading the first's cache entry. *)
  Dl.cache_clear ();
  Alcotest.(check bool) "t2 first: A NOT ⊑ B" false
    (Dl.subsumes ~tbox:t2 ~sub:(C_atom "A") ~sup:(C_atom "B"));
  Alcotest.(check bool) "t1 second: A ⊑ B" true
    (Dl.subsumes ~tbox:t1 ~sub:(C_atom "A") ~sup:(C_atom "B"))

(* ---------- I-DL-3: role-keyed cache stability ---------- *)

let test_dl_classify_stable_role_disjoint () =
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  let x = Id.fresh () in
  let oc = Id.fresh () in
  let abox = {
    instances = [ (x, C_atom "Episode") ];
    role_facts = [ (x, "has_outcome", V_entity oc) ];
  } in
  let cs1 = Dl.classify ~tbox ~abox x in
  (* Adding a role-disjoint fact (role "irrelevant" doesn't appear
     in any axiom) must NOT invalidate Episode-related cache entries. *)
  let n_cached_before = Hashtbl.length Dl.cache in
  Dl.cache_invalidate_role "irrelevant";
  let n_cached_after = Hashtbl.length Dl.cache in
  Alcotest.(check int) "irrelevant-role invalidate is a no-op"
    n_cached_before n_cached_after;
  (* Classify again: same answer expected. *)
  let cs2 = Dl.classify ~tbox ~abox x in
  let names1 = List.sort compare
    (List.filter_map (function C_atom n -> Some n | _ -> None) cs1) in
  let names2 = List.sort compare
    (List.filter_map (function C_atom n -> Some n | _ -> None) cs2) in
  Alcotest.(check (list string)) "classify stable under role-disjoint add"
    names1 names2

let test_dl_classify_invalidates_on_role_touch () =
  let tbox = load_top_dl () in
  Dl.cache_clear ();
  let x = Id.fresh () in
  let oc = Id.fresh () in
  let abox = {
    instances = [ (x, C_atom "Episode") ];
    role_facts = [ (x, "has_outcome", V_entity oc) ];
  } in
  let _ = Dl.classify ~tbox ~abox x in
  (* The classify above should have populated cache entries that
     consulted has_outcome (because Episode ⊑ ∃has_outcome.Outcome). *)
  let n_cached_before = Hashtbl.length Dl.cache in
  Alcotest.(check bool) "cache populated by classify"
    true (n_cached_before > 0);
  Dl.cache_invalidate_role "has_outcome";
  let n_cached_after = Hashtbl.length Dl.cache in
  Alcotest.(check bool) "has_outcome invalidate evicts ≥1 entry"
    true (n_cached_after < n_cached_before)

(* ---------- I-DL-4: extend-tbox runtime semantics ---------- *)

let test_dl_extend_tbox_persisted_load () =
  (* Simulate substrate restart: write extension to a temp dir, call
     load_full_tbox, verify Top_ontology.all_extensions sees the
     atoms.  Pins I-DL-4's "post-restart enumeration is stable". *)
  let dir = Filename.temp_file "neo_m2_load" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o700;
  let onto_dir = Filename.concat dir "ontology" in
  Unix.mkdir onto_dir 0o700;
  let ext_dir = Filename.concat onto_dir "extensions" in
  Unix.mkdir ext_dir 0o700;
  let oc = open_out (Filename.concat onto_dir "top.dl") in
  output_string oc "(tbox (subsumes A Top))";
  close_out oc;
  let unique_a = Printf.sprintf "Plant_%d" (Random.bits ()) in
  let unique_b = Printf.sprintf "Tree_%d"  (Random.bits ()) in
  let oc = open_out (Filename.concat ext_dir "0001.dl") in
  Printf.fprintf oc "(subsumes %s %s)\n" unique_b unique_a;
  close_out oc;
  let _tbox = Dl.load_full_tbox ~dir:onto_dir in
  Alcotest.(check bool) "extension atom A registered post-load" true
    (match Top_ontology.of_string unique_a with Some _ -> true | _ -> false);
  Alcotest.(check bool) "extension atom B registered post-load" true
    (match Top_ontology.of_string unique_b with Some _ -> true | _ -> false)

let test_dl_extend_tbox_runtime () =
  (* Register an extension concept, look it up via Top_ontology.of_string. *)
  let unique = Printf.sprintf "MyConcept_%d" (Random.bits ()) in
  (match Top_ontology.add unique with
   | Ok _ -> ()
   | Error _ -> Alcotest.fail "first add should succeed");
  Alcotest.(check bool) "of_string finds extension"
    true
    (match Top_ontology.of_string unique with
     | Some _ -> true | None -> false);
  Alcotest.(check bool) "of_string finds Episode (closed v1 name)"
    true
    (match Top_ontology.of_string "Episode" with
     | Some _ -> true | None -> false);
  Alcotest.(check bool) "duplicate extension rejected"
    true
    (match Top_ontology.add unique with
     | Error `Already_registered -> true | _ -> false);
  Alcotest.(check bool) "v1 closed name rejected"
    true
    (match Top_ontology.add "Episode" with
     | Error `Reserved_name -> true | _ -> false)

(* ---------- TBox parser ---------- *)

let test_parser_roundtrip () =
  let tbox = Dl.load_tbox_string {|
    (tbox
      (subsumes A (some r B))
      (subsumes B C)
      (disjoint X Y))
  |} in
  Alcotest.(check int) "5 axioms (1 + 1 + 2 from disjoint + 1 from disjoint)"
    4 (List.length tbox.axioms)

let test_parser_rejects_bad_form () =
  Alcotest.check_raises "expects (tbox ...)"
    (Dl_error "expected (tbox ...) at toplevel, got: foo")
    (fun () -> let _ = Dl.load_tbox_string "foo" in ());
  Alcotest.check_raises "rejects unknown decl"
    (Dl_error "unrecognized declaration: (frobnicate A)")
    (fun () -> let _ = Dl.load_tbox_string "(tbox (frobnicate A))" in ())

(* H1 from M2 review: concept_instances DBI is opened and round-trips. *)
let test_concept_instances_roundtrip () =
  let dir = Filename.temp_file "neo_m2_dbi" "" in
  Sys.remove dir;
  Neodymem_store.Store.init_dir ~dir;
  let store = Neodymem_store.Store.open_existing ~dir ~map_size_gib:1L in
  let dbi = store.concept_instances in
  Neodymem_store.Concept_instances.put dbi
    ~concept:"Episode" ~entity_id:"ulid_42";
  Neodymem_store.Concept_instances.put dbi
    ~concept:"Episode" ~entity_id:"ulid_43";
  Neodymem_store.Concept_instances.put dbi
    ~concept:"Belief"  ~entity_id:"ulid_99";
  let eps = Neodymem_store.Concept_instances.entities_of_concept
    dbi "Episode" in
  let bes = Neodymem_store.Concept_instances.entities_of_concept
    dbi "Belief" in
  let mis = Neodymem_store.Concept_instances.entities_of_concept
    dbi "NoSuch" in
  Alcotest.(check (list string)) "Episode entities"
    ["ulid_42"; "ulid_43"] (List.sort String.compare eps);
  Alcotest.(check (list string)) "Belief entities"
    ["ulid_99"] bes;
  Alcotest.(check (list string)) "NoSuch entities" [] mis;
  Neodymem_store.Store.close store

(* §7.5 / Slice 9: LMDB-backed cold backend for [Atms_consequents].
   Round-trips evicted [aid -> bid list] rows through the
   [assumption_consequents_cold] DBI and exercises promotion-on-read
   so the I-ATMS-7 invariant (find_opt independent of tier) still
   holds when cold is a real LMDB DBI rather than the test Hashtbl. *)
let test_atms_consequents_cold_lmdb () =
  let dir = Filename.temp_file "neo_m2_consequents_cold" "" in
  Sys.remove dir;
  Neodymem_store.Store.init_dir ~dir;
  let store = Neodymem_store.Store.open_existing ~dir ~map_size_gib:1L in
  let cold = Neodymem_store.Atms_consequents_lmdb.open_existing store.env in
  let backend = Neodymem_store.Atms_consequents_lmdb.make_backend cold in
  let ac = Neodymem_atms.Atms_consequents.create ~max_bytes:1 () in
  Neodymem_atms.Atms_consequents.set_cold_backend ac backend;
  let bids_1 = [ "bid_aaa"; "bid_bbb"; "bid_ccc" ] in
  let bids_2 = [ "bid_xxx" ] in
  Neodymem_atms.Atms_consequents.replace ac 1 bids_1;
  Neodymem_atms.Atms_consequents.replace ac 2 bids_2;
  (* max_bytes=1 forces eviction on every write; at least one of the
     two rows is now in LMDB.  Both must still be readable via the
     promote-on-read path. *)
  Alcotest.(check (option (list string))) "aid=1 readable post-evict"
    (Some bids_1) (Neodymem_atms.Atms_consequents.find_opt ac 1);
  Alcotest.(check (option (list string))) "aid=2 readable post-evict"
    (Some bids_2) (Neodymem_atms.Atms_consequents.find_opt ac 2);
  let _, cold_hits, evictions = Neodymem_atms.Atms_consequents.stats ac in
  if cold_hits = 0 then
    Alcotest.fail
      "expected at least one cold_hit through LMDB backend; got 0";
  if evictions = 0 then
    Alcotest.fail
      "expected at least one eviction at max_bytes=1; got 0";
  (* Direct backend probe: after both rows have been read back, the
     promote_from_cold path called [delete] on the cold copy.  A third
     write evicts one again. *)
  Neodymem_atms.Atms_consequents.replace ac 3 [ "bid_zzz" ];
  Alcotest.(check (option (list string))) "aid=1 still readable after 3rd write"
    (Some bids_1) (Neodymem_atms.Atms_consequents.find_opt ac 1);
  Neodymem_store.Store.close store

(* §7.4 / Slice 10: LMDB-backed cold backend for [Atms_deferred].
   Enqueues two rows into queue D1, opens a fresh queue D2 against the
   same LMDB DBI (simulating daemon restart), and verifies that
   [resume_from_cold D2] reconstructs both rows byte-equal, including
   each row's [deadline], [consequents_remaining], and [batch_cursor].
   This pins the I-ATMS-8 crash-recovery half of slice 8 against a
   real LMDB DBI rather than the test Hashtbl shim. *)
let test_atms_deferred_cold_lmdb_resume () =
  let dir = Filename.temp_file "neo_m2_deferred_cold" "" in
  Sys.remove dir;
  Neodymem_store.Store.init_dir ~dir;
  let store = Neodymem_store.Store.open_existing ~dir ~map_size_gib:1L in
  let cold = Neodymem_store.Atms_deferred_lmdb.open_existing store.env in
  let backend = Neodymem_store.Atms_deferred_lmdb.make_backend cold in
  let d1 = Neodymem_atms.Atms_deferred.create () in
  Neodymem_atms.Atms_deferred.set_cold_backend d1 backend;
  let t0 = Neodymem_core.Time.now () in
  let t1 = Neodymem_core.Time.now () in
  let r_a : Neodymem_core.Atms_types.pending_deferred_row =
    { deadline = t0;
      consequents_remaining = 500;
      batch_cursor = None } in
  let r_b : Neodymem_core.Atms_types.pending_deferred_row =
    { deadline = t1;
      consequents_remaining = 250;
      batch_cursor = Some "bid_cursor_xyz" } in
  Neodymem_atms.Atms_deferred.enqueue d1 11 r_a;
  Neodymem_atms.Atms_deferred.enqueue d1 22 r_b;
  (* Simulated crash: D2 is a fresh in-RAM queue with no knowledge of
     D1's enqueues except via the durable cold backend. *)
  let d2 = Neodymem_atms.Atms_deferred.create () in
  Neodymem_atms.Atms_deferred.set_cold_backend d2 backend;
  Neodymem_atms.Atms_deferred.resume_from_cold d2;
  Alcotest.(check int) "post-resume pending_count" 2
    (Neodymem_atms.Atms_deferred.pending_count d2);
  (match Neodymem_atms.Atms_deferred.find d2 11 with
   | None -> Alcotest.fail "aid=11 missing post-resume"
   | Some r ->
       Alcotest.(check int) "aid=11 consequents_remaining"
         500 r.consequents_remaining;
       Alcotest.(check (option string)) "aid=11 batch_cursor"
         None r.batch_cursor;
       if Neodymem_core.Time.compare r.deadline t0 <> 0 then
         Alcotest.fail "aid=11 deadline diverged from pre-crash value");
  (match Neodymem_atms.Atms_deferred.find d2 22 with
   | None -> Alcotest.fail "aid=22 missing post-resume"
   | Some r ->
       Alcotest.(check int) "aid=22 consequents_remaining"
         250 r.consequents_remaining;
       Alcotest.(check (option string)) "aid=22 batch_cursor"
         (Some "bid_cursor_xyz") r.batch_cursor;
       if Neodymem_core.Time.compare r.deadline t1 <> 0 then
         Alcotest.fail "aid=22 deadline diverged from pre-crash value");
  (* Removal propagates through to cold: a second resume into D3 must
     not see the deleted aid. *)
  Neodymem_atms.Atms_deferred.remove d2 11;
  let d3 = Neodymem_atms.Atms_deferred.create () in
  Neodymem_atms.Atms_deferred.set_cold_backend d3 backend;
  Neodymem_atms.Atms_deferred.resume_from_cold d3;
  if Neodymem_atms.Atms_deferred.mem d3 11 then
    Alcotest.fail "aid=11 must be absent after remove";
  if not (Neodymem_atms.Atms_deferred.mem d3 22) then
    Alcotest.fail "aid=22 must survive aid=11's removal";
  Neodymem_store.Store.close store

(* N3 recovery: the durable retract record remains authoritative after the
   deferred queue has drained and the store is reopened.  Replay must
   restore the singleton nogood even though no pending queue row remains. *)
let test_deferred_retract_replay_after_cleanup () =
  let dir = Filename.temp_file "neo_m2_deferred_replay" "" in
  Sys.remove dir;
  Neodymem_store.Store.init_dir ~dir;
  let store = Neodymem_store.Store.open_existing ~dir ~map_size_gib:1L in
  let cold = Neodymem_store.Atms_deferred_lmdb.open_existing store.env in
  let backend = Neodymem_store.Atms_deferred_lmdb.make_backend cold in
  let atms = Neodymem_atms.Atms.create ~max_consequents_per_forget:0 () in
  Neodymem_atms.Atms.set_deferred_cold_backend atms backend;
  let aid = Neodymem_atms.Atms.add_assumption atms {
    Neodymem_core.Atms_types.aid = -1;
    source = User_assertion;
    original_source = User_assertion;
    confidence = 1.0;
    introduced_at = Neodymem_core.Time.now ();
  } in
  Neodymem_atms.Atms.set_label atms "B-recovery"
    [Assumption_set.of_list [aid]];
  let at = Neodymem_core.Time.now () in
  let payload = Neodymem_store.Log.L_retract {
    aid; reason = "recovery-test"; at } in
  let report = Neodymem_atms.Atms.retract_assumption_at atms aid
    ~reason:"recovery-test" ~at in
  Alcotest.(check bool) "retract takes deferred path" true report.deferred;
  Alcotest.(check bool) "queue row exists before drain" true
    (Neodymem_store.Atms_deferred_lmdb.get cold aid <> None);
  ignore (Neodymem_store.Log.append store.log payload);
  (match Neodymem_atms.Atms.drain_deferred_batch atms aid ~batch_size:10 with
   | Neodymem_atms.Atms.Drain_done -> ()
   | _ -> Alcotest.fail "deferred cleanup did not finish");
  Alcotest.(check bool) "cleanup removes durable queue row" true
    (Neodymem_store.Atms_deferred_lmdb.get cold aid = None);
  Neodymem_store.Store.close store;
  let reopened = Neodymem_store.Store.open_existing ~dir ~map_size_gib:1L in
  let cold2 = Neodymem_store.Atms_deferred_lmdb.open_existing reopened.env in
  Alcotest.(check bool) "removed queue row stays absent after reopen" true
    (Neodymem_store.Atms_deferred_lmdb.get cold2 aid = None);
  let atms2 = Neodymem_atms.Atms.create () in
  Neodymem_store.Store.replay reopened (fun p ->
    Neodymem_store.Store.apply_payload atms2 p);
  Alcotest.(check bool) "replayed retract restores nogood" true
    (Neodymem_atms.Atms_nogood.is_inconsistent atms2.nogoods
       (Assumption_set.of_list [aid]));
  (match Neodymem_atms.Atms_nogood.all atms2.nogoods with
   | [ng] -> Alcotest.(check bool) "replay preserves retract timestamp" true
               (Time.compare ng.at at = 0)
   | _ -> Alcotest.fail "expected one restored nogood");
  Neodymem_store.Store.close reopened

(* ---------- registration ---------- *)

let () =
  Alcotest.run "neodymem-m2" [
    "I-DL-1 soundness", [
      Alcotest.test_case "subsumes reflexive" `Quick test_subsumes_reflexive;
      Alcotest.test_case "subsumes via axiom" `Quick test_subsumes_axiom_following;
      Alcotest.test_case "subsumes disjointness" `Quick test_subsumes_disjointness;
      Alcotest.test_case "subsumes negative" `Quick test_subsumes_negative;
      Alcotest.test_case "classify episode" `Quick test_classify_episode;
      Alcotest.test_case "consistent / inconsistent" `Quick test_consistent_simple;
    ];
    "I-DL-2 latency", [
      Alcotest.test_case "classify ≤ 50ms for |ABox|=100"
        `Quick test_dl_classify_latency_corpus;
    ];
    "I-DL-3 cache role-keyed", [
      Alcotest.test_case "stable under role-disjoint add"
        `Quick test_dl_classify_stable_role_disjoint;
      Alcotest.test_case "invalidates on role touch"
        `Quick test_dl_classify_invalidates_on_role_touch;
      Alcotest.test_case "no alias across distinct TBoxes (B1)"
        `Quick test_cache_no_alias_across_tboxes;
    ];
    "I-DL-4 extend-tbox", [
      Alcotest.test_case "runtime semantics" `Quick test_dl_extend_tbox_runtime;
      Alcotest.test_case "persisted load registers atoms"
        `Quick test_dl_extend_tbox_persisted_load;
    ];
    "parser", [
      Alcotest.test_case "roundtrip" `Quick test_parser_roundtrip;
      Alcotest.test_case "rejects bad form" `Quick test_parser_rejects_bad_form;
    ];
    "concept_instances DBI", [
      Alcotest.test_case "round-trip put/get (H1)"
        `Quick test_concept_instances_roundtrip;
    ];
    "Slice 9: Atms_consequents cold backend (LMDB)", [
      Alcotest.test_case "evicted rows round-trip via promote-on-read"
        `Quick test_atms_consequents_cold_lmdb;
    ];
    "Slice 10: Atms_deferred cold backend (LMDB)", [
      Alcotest.test_case "rows survive simulated crash + resume"
        `Quick test_atms_deferred_cold_lmdb_resume;
      Alcotest.test_case "retract replay after queue cleanup"
        `Quick test_deferred_retract_replay_after_cleanup;
    ];
  ]
