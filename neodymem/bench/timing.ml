(* §19 timing primitives.  Wall-clock latency capture + p50/p99
   percentile extraction.  The harness needs to gate on hot p99 per
   §19.4, so percentile fidelity matters: we keep all samples
   in-memory (one int64 per sample, ns precision) and sort once at
   summary time. *)

type sample = int64  (* nanoseconds *)

type series = {
  label   : string;
  samples : sample array;
}

let now_ns () : int64 =
  Int64.of_float (Unix.gettimeofday () *. 1e9)

(* [time_one f] returns (result, ns_elapsed).  Caller decides whether
   to retain [result] or discard for warmup. *)
let time_one (f : unit -> 'a) : 'a * sample =
  let t0 = now_ns () in
  let r = f () in
  let t1 = now_ns () in
  (r, Int64.sub t1 t0)

(* [time_many ~iterations f] runs [f] [iterations] times, accumulates
   per-iteration latencies, and returns the array.  Caller is expected
   to discard the returned values from [f] (used purely for side-effect
   timing).

   [warmup] (default 0) runs [f] that many times BEFORE the timed loop
   *without* recording any samples.  Dedicated untimed warmup pays the
   cold-start cost (first-touch page faults, branch-predictor / I-cache
   warming, LMDB read-txn priming) outside the measured region, so the
   recorded samples reflect steady-state latency rather than a cold
   first iteration smeared across the percentile report.  This is
   stronger than post-hoc trimming (which still *measures* the cold
   iterations and then discards them): warmup iterations are never
   timed at all. *)
let time_many ?(warmup = 0) ~(iterations : int) (f : unit -> 'a) : sample array =
  for _ = 1 to warmup do
    ignore (f ())
  done;
  let arr = Array.make iterations 0L in
  for i = 0 to iterations - 1 do
    let _, ns = time_one f in
    arr.(i) <- ns
  done;
  arr

let make_series ~label samples = { label; samples }

(* [percentile p sorted] picks the [p]th percentile from a pre-sorted
   array.  Uses the "nearest rank" method: idx = ceil(p/100 × N) - 1
   clamped to [0, N-1]. *)
let percentile_sorted (p : float) (sorted : sample array) : sample =
  let n = Array.length sorted in
  if n = 0 then 0L
  else
    let idx = int_of_float (Float.ceil (p /. 100.0 *. float_of_int n)) - 1 in
    let idx = max 0 (min (n - 1) idx) in
    sorted.(idx)

let summary (s : series) : (string * int64) list =
  let sorted = Array.copy s.samples in
  Array.sort Int64.compare sorted;
  let n = Array.length sorted in
  let mean =
    if n = 0 then 0L
    else
      let total = Array.fold_left Int64.add 0L sorted in
      Int64.div total (Int64.of_int n)
  in
  (* Reported aggregates.  [p50]/[median] are the same value (the
     median is the 50th percentile); we surface both keys so callers
     can read whichever name they expect without ambiguity.  [p95] is
     the requested tail aggregate; [p99] stays for the §19.4 budget /
     §19.5 regression gates that already key off it.  [mean] is kept but
     is the least trustworthy aggregate for skewed latency
     distributions; prefer median + p95 + p99 when reasoning about
     this series.  All values are nanoseconds; [summary_json] converts
     to milliseconds and suffixes every key with [_ms] to label units. *)
  let p50 = percentile_sorted 50.0 sorted in
  [
    ("count",  Int64.of_int n);
    ("min",    if n = 0 then 0L else sorted.(0));
    ("median", p50);
    ("p50",    p50);
    ("p95",    percentile_sorted 95.0 sorted);
    ("p99",    percentile_sorted 99.0 sorted);
    ("max",    if n = 0 then 0L else sorted.(n - 1));
    ("mean",   mean);
  ]

let summary_json (s : series) : Yojson.Basic.t =
  let kv = summary s in
  let ms_field (name, ns) =
    let ms = Int64.to_float ns /. 1e6 in
    (name ^ "_ms", `Float ms)
  in
  `Assoc (
    ("label", `String s.label) ::
    ("count", `Int (Int64.to_int (List.assoc "count" kv))) ::
    List.map ms_field
      (List.filter (fun (k, _) -> k <> "count") kv))
