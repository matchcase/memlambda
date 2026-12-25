(* §19 per-op runners.

   Slice 1 shipped a single end-to-end runner for [holds_now].  Slice
   2 adds [recall] / [expand] / [why] / [forget] under the same
   shared shape:

     1. [with_temp_api] spins up a throwaway substrate.
     2. [ingest_with_ids] writes [Scenario.generate_propositions] via
        [Api.remember_proposition], returning the mid list (so
        why/forget can address known mids) and ingest-wall-time.
     3. The op-specific [time_many] body runs [iterations] of the
        target call; random pattern (recall/holds_now), random
        seed-set (expand), random mid (why/forget).
     4. The first [warmup_ratio] samples are dropped to keep cold
        page-fault noise out of percentile reports.

   Output: the same [result] record as slice 1; per-op ingest_ms +
   timing series.  CLI dispatch is in [bin/bench_cli.ml]. *)

open Neodymem_core
open Neodymem_api
open Neodymem_atms
open Neodymem_hypo

(* §19 measurement hygiene.

   Two independent guards against cold-start contamination of the
   latency percentiles:

   - [warmup_ratio]: dedicated *untimed* warmup iterations run before
     the measured loop (count = ceil(warmup_ratio × iterations), capped
     at [warmup_cap]).  These pay first-touch page faults, I-cache /
     branch-predictor warming, and LMDB read-txn priming OUTSIDE the
     timed region.  Threaded into [Timing.time_many ~warmup].

   - [trim_ratio]: a residual post-hoc trim of the first few *timed*
     samples, as a belt-and-braces measure for any cold cost that
     survives warmup.  Kept small now that real warmup carries the bulk.

   Setup that is NOT the operation under test (RNG draws to pick a
   query pattern / seed / mid) is hoisted OUT of the timed body: each
   runner pre-materializes an input array of length [iterations +
   warmup] before calling [time_many], so [time_one] brackets only the
   [Api.*] call itself.  Previously the per-iteration [pick_*] RNG cost
   was billed to the op's latency; a real "setup in the timed region"
   defect this removes. *)
let warmup_ratio = 0.10
let warmup_cap   = 200
let trim_ratio   = 0.02  (* residual trim of the first 2% of timed samples *)

let warmup_of (iterations : int) : int =
  min warmup_cap (int_of_float (Float.ceil (float_of_int iterations *. warmup_ratio)))

type result = {
  scenario    : Scenario.t;
  op          : string;
  ingest_ms   : float;
  warmup      : int;  (* dedicated untimed warmup iterations actually run *)
  query       : Timing.series;
}

let trim_warmup (samples : Timing.sample array) : Timing.sample array =
  let n = Array.length samples in
  let drop = int_of_float (float_of_int n *. trim_ratio) in
  let keep = max 1 (n - drop) in
  Array.sub samples drop keep

(* Pre-materialize [n] per-iteration inputs from [gen] so the RNG /
   selection cost is paid before the timed loop, not inside it. *)
let precompute (n : int) (gen : unit -> 'a) : 'a array =
  Array.init n (fun _ -> gen ())

let with_temp_api ~f =
  let tmp = Filename.temp_file "neodymem-bench-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  match Api.create ~dir:tmp ~map_size_gib:1L with
  | Error e ->
      failwith
        (Printf.sprintf "Api.create: %s" (Neodymem_error.to_string e))
  | Ok api ->
      let cleanup () =
        (match Api.close api with Ok _ -> () | Error _ -> ());
        let rec rm_rf path =
          if Sys.is_directory path then begin
            Array.iter (fun n -> rm_rf (Filename.concat path n))
              (Sys.readdir path);
            Unix.rmdir path
          end else
            Sys.remove path
        in
        try rm_rf tmp with _ -> ()
      in
      (match f api with
       | x -> cleanup (); x
       | exception e -> cleanup (); raise e)

(* §19.1 ingest: returns ingest_ms + the mid list in submission
   order.  why/forget runners need known mids; holds_now/recall
   discard them. *)
let ingest_with_ids (api : Api.t)
    (props : Neodymem_core.Neo_d.proposition list)
  : float * Id.memory_id list
  =
  let mids = ref [] in
  let _, ns = Timing.time_one (fun () ->
    List.iter (fun p ->
      match Api.remember_proposition api p with
      | Ok mid -> mids := mid :: !mids
      | Error e ->
          failwith (Printf.sprintf "ingest: %s"
                      (Neodymem_error.to_string e)))
      props)
  in
  Int64.to_float ns /. 1e6, List.rev !mids

let ingest (api : Api.t) (props : Neodymem_core.Neo_d.proposition list) : float =
  fst (ingest_with_ids api props)

(* Pick a random fluent_pattern from the ingested set.  We re-derive
   from the scenario seed so the query-side rng is independent of the
   iteration order. *)
let pick_pattern (s : Scenario.t) (rng : Random.State.t)
  : Neodymem_ec.Fluent_pattern.t
  =
  let p_idx = Random.State.int rng s.n_predicates in
  let e_idx = Random.State.int rng s.n_entities in
  let predicate = Scenario.predicate_name p_idx in
  let arg : Neodymem_ec.Fluent_pattern.arg =
    Neodymem_ec.Fluent_pattern.A_entity (Scenario.entity_id_str e_idx)
  in
  { Neodymem_ec.Fluent_pattern. predicate; args = [ arg ] }

let pick_recall_query (s : Scenario.t) (rng : Random.State.t) : string =
  let p_idx = Random.State.int rng s.n_predicates in
  let e_idx = Random.State.int rng s.n_entities in
  Printf.sprintf "%s %s"
    (Scenario.predicate_name p_idx)
    (Scenario.entity_id_str e_idx)

let pick_seed_belief (mids : Id.memory_id array) (rng : Random.State.t)
  : Id.belief_id
  =
  let n = Array.length mids in
  if n = 0 then "no_seed"
  else Id.to_string mids.(Random.State.int rng n)

let pick_mid (mids : Id.memory_id array) (rng : Random.State.t)
  : Id.memory_id
  =
  let n = Array.length mids in
  mids.(Random.State.int rng (max 1 n))

(* {1 holds_now} *)

let run_holds_now ~(scenario : Scenario.t) ~(iterations : int) : result =
  with_temp_api ~f:(fun api ->
    let props = Scenario.generate_propositions scenario in
    let ingest_ms = ingest api props in
    let warmup = warmup_of iterations in
    let qrng = Random.State.make [| scenario.seed lxor 0x71519517 |] in
    (* Hoist pattern selection out of the timed region. *)
    let pats = precompute (warmup + iterations)
                 (fun () -> pick_pattern scenario qrng) in
    let cursor = ref 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let pat = pats.(!cursor) in incr cursor;
        match Api.holds_now api pat with
        | Ok _ -> ()
        | Error _ -> ())
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "holds_now";
      ingest_ms;
      warmup;
      query    = Timing.make_series ~label:"holds_now" trimmed;
    })

(* {1 recall}; query goes through the mock embedder + Ann shim;
   measures shim cost, not real ANN.  Real hnswlib path lands when
   §12.2 follow-on wires it. *)

let run_recall ~(scenario : Scenario.t) ~(iterations : int)
              ?(k = 16) () : result
  =
  with_temp_api ~f:(fun api ->
    let props = Scenario.generate_propositions scenario in
    let ingest_ms = ingest api props in
    let warmup = warmup_of iterations in
    let qrng = Random.State.make [| scenario.seed lxor 0x517E5A11 |] in
    let queries = precompute (warmup + iterations)
                    (fun () -> pick_recall_query scenario qrng) in
    let cursor = ref 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let q = queries.(!cursor) in incr cursor;
        match Api.recall api ~query:q ~k with
        | Ok _ -> ()
        | Error _ -> ())
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "recall";
      ingest_ms;
      warmup;
      query    = Timing.make_series ~label:"recall" trimmed;
    })

(* {1 expand}; spreading-activation graph walk seeded from a single
   known belief_id.  The mid-as-belief_id duality holds in M11 because
   [remember_proposition] uses the same [Id.fresh] for both. *)

let run_expand ~(scenario : Scenario.t) ~(iterations : int)
              ?(budget = 64) () : result
  =
  with_temp_api ~f:(fun api ->
    let props = Scenario.generate_propositions scenario in
    let ingest_ms, mids = ingest_with_ids api props in
    let mids_a = Array.of_list mids in
    let warmup = warmup_of iterations in
    let qrng = Random.State.make [| scenario.seed lxor 0xE9A4D104 |] in
    let seeds_arr = precompute (warmup + iterations)
                      (fun () -> [ (pick_seed_belief mids_a qrng, 1.0) ]) in
    let cursor = ref 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let seeds = seeds_arr.(!cursor) in incr cursor;
        match Api.expand api ~budget ~seeds () with
        | Ok _ -> ()
        | Error _ -> ())
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "expand";
      ingest_ms;
      warmup;
      query    = Timing.make_series ~label:"expand" trimmed;
    })

(* {1 why}; random-mid justification tree fetch.  At M11 every mid's
   why-tree is a single [J_assumption] node (no derived rules wired
   yet), so this measures the table-lookup + Real-context redaction
   cost.  Worth tracking as a regression baseline. *)

let run_why ~(scenario : Scenario.t) ~(iterations : int) () : result =
  with_temp_api ~f:(fun api ->
    let props = Scenario.generate_propositions scenario in
    let ingest_ms, mids = ingest_with_ids api props in
    let mids_a = Array.of_list mids in
    let warmup = warmup_of iterations in
    let qrng = Random.State.make [| scenario.seed lxor 0x4DEAD7E0 |] in
    let pick_mids = precompute (warmup + iterations)
                      (fun () -> pick_mid mids_a qrng) in
    let cursor = ref 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let mid = pick_mids.(!cursor) in incr cursor;
        match Api.why api mid () with
        | Ok _ -> ()
        | Error _ -> ())
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "why";
      ingest_ms;
      warmup;
      query    = Timing.make_series ~label:"why" trimmed;
    })

(* {1 forget}; destructive op.  We pre-ingest enough props to cover
   [iterations] mids and then forget them in submission order; once
   the cursor exceeds the ingest set the body is a no-op for the
   remainder of the run, but in practice scenario.n_events ≫ default
   iterations.  The §22.5 deferred-retract path is exercised
   separately via the I-ATMS-8 path. *)

(* {1 assume + holds_in}; §15.2 hypothetical-context flow.  Per
   iteration: open a fresh hypothetical context via [Api.assume]
   over a unique proposition, then immediately query it via
   [Api.holds_in].  Times the pair as one operation per the §19.2
   row "[assume + holds_in] ≤ 5 / 15 ms hot p50/p99".

   The proposition stream comes from [Scenario.generate_propositions]
   so each iteration assumes a different fluent (no I-CTX reuse). *)

let run_assume_holds_in ~(scenario : Scenario.t) ~(iterations : int) ()
  : result
  =
  with_temp_api ~f:(fun api ->
    let n_to_gen = max iterations scenario.n_events in
    let scn = { scenario with n_events = n_to_gen } in
    let props = Array.of_list (Scenario.generate_propositions scn) in
    let cursor = ref 0 in
    let qrng = Random.State.make [| scenario.seed lxor 0xA55E0BAD |] in
    (* Hoist the holds_in pattern selection out of the timed body. *)
    let pats = precompute iterations (fun () -> pick_pattern scenario qrng) in
    (* Stateful: every iteration forks a fresh hypothetical context that
       lingers in the engine, so untimed warmup would bias later samples
       by inflating the world table.  warmup = 0; residual trim only. *)
    let warmup = 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let i = !cursor in
        incr cursor;
        let p =
          if i < Array.length props then props.(i)
          else props.(Random.State.int qrng (Array.length props))
        in
        match Api.assume api ~confidence:1.0 p with
        | Error _ -> ()
        | Ok ctx ->
            let pat = pats.(i mod Array.length pats) in
            (match Api.holds_in api ctx pat with
             | Ok _ | Error _ -> ()))
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "assume_holds_in";
      ingest_ms = 0.0;
      warmup;
      query    = Timing.make_series ~label:"assume_holds_in" trimmed;
    })

(* {1 commit (~10 conflicts)}; §15.3 retract path.  §19.2 row:
   "[commit (~10 conflicts)] ≤ 80 / 600 ms hot p50/p99".

   Setup (untimed): for each of [iterations] iterations, pre-allocate
   [conflicts_per_iter] parent assumptions in Real (each anchored to
   its own [belief_label] inner-set so [would_conflict_on_commit] can
   find it), assume a fresh child proposition to fork a hypothetical
   context, and record nogoods linking the child_aid to each of its
   ten parent_aids.

   Timed body: [Api.commit ctx ~on_conflict:`Retract] for the i-th
   pre-staged context.  The commit detects 10 conflicts, retracts the
   ten parent_aids, and promotes the child to Real.

   Note: each iteration's parent_aids are unique, so retraction in
   iteration i does not perturb iteration i+1's conflict set. *)

let conflicts_per_iter = 10

let run_commit_with_conflicts ~(scenario : Scenario.t) ~(iterations : int) ()
  : result
  =
  with_temp_api ~f:(fun api ->
    let n_parent = iterations * conflicts_per_iter in
    let n_total  = n_parent + iterations in
    let scn = { scenario with n_events = max scenario.n_events n_total } in
    let props = Array.of_list (Scenario.generate_propositions scn) in
    if Array.length props < n_total then
      failwith
        (Printf.sprintf
           "commit_with_conflicts: scenario yielded %d props; need %d"
           (Array.length props) n_total);

    let parent_props =
      Array.to_list (Array.sub props 0 n_parent)
    in
    let _ingest_ms, parent_mids = ingest_with_ids api parent_props in
    let parent_mids_a = Array.of_list parent_mids in
    let parent_aids = Array.map (fun mid ->
      match Hashtbl.find_opt api.Api.memory_table mid with
      | Some r -> r.Api.aid
      | None -> failwith "commit_with_conflicts: parent mid lookup failed")
        parent_mids_a
    in
    Array.iteri (fun i aid ->
      let bid = Printf.sprintf "bench_pbid_%d" i in
      Atms.set_label api.Api.atms bid
        [ Assumption_set.of_list [aid] ]) parent_aids;

    (* Pre-stage all hypothetical contexts + their nogoods. *)
    let ctxs = Array.init iterations (fun i ->
      let child_prop = props.(n_parent + i) in
      match Api.assume api ~confidence:1.0 child_prop with
      | Error e ->
          failwith (Printf.sprintf "assume failed: %s"
                      (Neodymem_error.to_string e))
      | Ok ctx ->
          let added = Hypo.added_in_child ~atms:api.Api.atms ctx in
          (match added with
           | [] -> failwith "assume produced no added aid"
           | child_aid :: _ ->
               for j = 0 to conflicts_per_iter - 1 do
                 let pa = parent_aids.(i * conflicts_per_iter + j) in
                 let ng : Atms_nogood.t = {
                   assumptions = Assumption_set.of_list [pa; child_aid];
                   reason = Atms_nogood.External_constraint
                              Atms_nogood.EC_user_constraint;
                   at = Time.now ();
                 } in
                 Atms_nogood.record api.Api.atms.Atms.nogoods ng
               done;
               ctx))
    in

    (* Timed: only the commit calls.  Each pre-staged context commits
       exactly once (destructive), so warmup = 0; the residual trim
       absorbs the first samples. *)
    let warmup = 0 in
    let cursor = ref 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let i = !cursor in
        incr cursor;
        if i < iterations then begin
          match Api.commit api ctxs.(i) ~on_conflict:`Retract with
          | Ok _ | Error _ -> ()
        end)
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "commit_with_conflicts";
      ingest_ms = 0.0;
      warmup;
      query    = Timing.make_series ~label:"commit_with_conflicts" trimmed;
    })

(* {1 commit (no conflicts)}; §15.3 promotion path.  Per iteration:
   assume a unique proposition (so the parent's belief set never
   contains a conflict for it), then [Api.commit ~on_conflict:`Fail]
   against the resulting hypothetical context.  Each iteration's
   proposition has a fresh [fid], so [would_conflict_on_commit]
   returns [] and the commit promotes cleanly.  §19.2 row:
   "[commit (no conflicts)] ≤ 10 / 30 ms hot p50/p99". *)

let run_commit_no_conflicts ~(scenario : Scenario.t) ~(iterations : int) ()
  : result
  =
  with_temp_api ~f:(fun api ->
    let n_to_gen = max iterations scenario.n_events in
    let scn = { scenario with n_events = n_to_gen } in
    let props = Array.of_list (Scenario.generate_propositions scn) in
    let cursor = ref 0 in
    (* Stateful: each iteration promotes a fresh proposition into Real,
       so untimed warmup would grow Real and bias later samples.
       warmup = 0; residual trim only. *)
    let warmup = 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let i = !cursor in
        incr cursor;
        if i < Array.length props then begin
          let p = props.(i) in
          match Api.assume api ~confidence:1.0 p with
          | Error _ -> ()
          | Ok ctx ->
              (match Api.commit api ctx ~on_conflict:`Fail with
               | Ok _ | Error _ -> ())
        end)
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "commit_no_conflicts";
      ingest_ms = 0.0;
      warmup;
      query    = Timing.make_series ~label:"commit_no_conflicts" trimmed;
    })

(* {1 recall ▷ expand ▷ filter}; §19.4 row 3 composed pipeline.
   Spec budget at NEODYMEM.md:3651: ≤ 40 / 350 ms hot p50/p99,
   acceptance factor 2× on Large.

   Per iteration: random-query [Api.recall] → take its belief_ids as
   seeds for [Api.expand] → filter to a top-k by score.  All three
   stages timed as one operation. *)

let run_recall_expand_filter
    ~(scenario : Scenario.t) ~(iterations : int)
    ?(k_recall = 16) ?(budget = 64) ?(k_filter = 32) () : result
  =
  with_temp_api ~f:(fun api ->
    let props = Scenario.generate_propositions scenario in
    let ingest_ms, _ = ingest_with_ids api props in
    let warmup = warmup_of iterations in
    let qrng = Random.State.make [| scenario.seed lxor 0xC0FFEE17 |] in
    let queries = precompute (warmup + iterations)
                    (fun () -> pick_recall_query scenario qrng) in
    let cursor = ref 0 in
    let take_k k xs =
      let sorted =
        List.sort (fun (_, a) (_, b) -> compare b a) xs
      in
      let rec take n = function
        | [] -> []
        | _ when n = 0 -> []
        | x :: rest -> x :: take (n - 1) rest
      in
      take k sorted
    in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let q = queries.(!cursor) in incr cursor;
        let r1 =
          match Api.recall api ~query:q ~k:k_recall with
          | Ok xs -> xs
          | Error _ -> []
        in
        let seeds =
          List.map (fun (bid, _) -> (bid, 1.0)) r1
        in
        let r2 =
          match Api.expand api ~budget ~seeds () with
          | Ok xs -> xs
          | Error _ -> []
        in
        let _ = take_k k_filter r2 in
        ())
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "recall_expand_filter";
      ingest_ms;
      warmup;
      query    = Timing.make_series ~label:"recall_expand_filter" trimmed;
    })

let run_forget ~(scenario : Scenario.t) ~(iterations : int) () : result =
  with_temp_api ~f:(fun api ->
    let n_to_ingest = max iterations scenario.n_events in
    let props =
      let scn = { scenario with n_events = n_to_ingest } in
      Scenario.generate_propositions scn
    in
    let ingest_ms, mids = ingest_with_ids api props in
    let mids_a = Array.of_list mids in
    let cursor = ref 0 in
    (* forget is destructive: each mid can be forgotten exactly once, so
       untimed warmup would consume the very mids we mean to measure.
       warmup = 0 here; the residual trim still drops the first samples. *)
    let warmup = 0 in
    let samples =
      Timing.time_many ~warmup ~iterations (fun () ->
        let i = !cursor in
        incr cursor;
        if i < Array.length mids_a then
          (match Api.forget api mids_a.(i) with
           | Ok () -> ()
           | Error _ -> ())
        else ())
    in
    let trimmed = trim_warmup samples in
    {
      scenario;
      op       = "forget";
      ingest_ms;
      warmup;
      query    = Timing.make_series ~label:"forget" trimmed;
    })

let result_to_json (r : result) : Yojson.Basic.t =
  let fp = Fingerprint.collect () in
  `Assoc [
    "scenario",        `String r.scenario.name;
    "op",              `String r.op;
    "n_events",        `Int r.scenario.n_events;
    (* Number of *timed* samples that reached the percentile report
       (post residual-trim).  Distinct from [warmup_iterations], which
       were run but never timed. *)
    "iterations",      `Int (Array.length r.query.samples);
    "warmup_iterations", `Int r.warmup;
    "ingest_ms",       `Float r.ingest_ms;
    "seed",            `Int r.scenario.seed;
    "fingerprint",     Fingerprint.to_json fp;
    "query",           Timing.summary_json r.query;
  ]
