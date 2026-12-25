(* §19.2 / §19.4: per-op hot-p99 latency budgets.

   The §19.4 acceptance gate uses the *hot* column (the p99 (cold)
   column is informational only; cold-budget violations emit
   [L_audit { kind = "cold_budget_exceeded" }] but do not fail the
   gate).  Budgets here are quoted in milliseconds per the §19.2
   table at NEODYMEM.md:3643.

   Each entry pins both p50 and p99 hot ceilings; [check_against]
   compares the bench [Timing.series] summary against both.

   Note: §19.4 tiered acceptance:
     1. Small + Medium green on every op.
     2. Large green for [holds_now / recall / assume+holds_in /
        commit (no conflicts) / why / forget].
     3. Large within 2× target for [expand] and the composed
        [recall ▷ expand ▷ filter] pipeline.

   This module pins the *Large* hot column.  The bench gate runs
   the same op under any scenario size and uses the same numbers
   as a ceiling; smaller scenarios always-pass since their
   workload is strictly lighter.  When a Small/Medium-only target
   diverges from Large, this table grows a per-scenario column. *)

type t = {
  op       : string;
  p50_ms   : float;  (* hot p50 ceiling *)
  p99_ms   : float;  (* hot p99 ceiling *)
  acceptance_factor : float;
    (* §19.4 row 3: [expand] and composed pipelines accept a 2× ceiling
       on Large; everything else is 1.0. *)
}

(* Mapping NEODYMEM.md:3643; hot column.

   Conservative re-statement: when the spec's hot-p99 entry is a
   plain numeric ceiling (e.g., [holds_now] ≤ 12 ms hot p99), we
   pin that.  Composed-pipeline budgets (recall ▷ expand ▷ filter)
   land when the bench harness can run them. *)
let table : t list = [
  { op = "holds_now";           p50_ms = 3.0;  p99_ms = 12.0;  acceptance_factor = 1.0 };
  { op = "recall";              p50_ms = 8.0;  p99_ms = 25.0;  acceptance_factor = 1.0 };
  { op = "expand";              p50_ms = 30.0; p99_ms = 200.0; acceptance_factor = 2.0 };
  { op = "why";                 p50_ms = 10.0; p99_ms = 50.0;  acceptance_factor = 1.0 };
  { op = "forget";              p50_ms = 20.0; p99_ms = 100.0; acceptance_factor = 1.0 };
  { op = "assume_holds_in";     p50_ms = 5.0;  p99_ms = 15.0;  acceptance_factor = 1.0 };
  { op = "commit_no_conflicts"; p50_ms = 10.0; p99_ms = 30.0;  acceptance_factor = 1.0 };
  { op = "commit_with_conflicts"; p50_ms = 80.0; p99_ms = 600.0; acceptance_factor = 1.0 };
  { op = "recall_expand_filter";  p50_ms = 40.0; p99_ms = 350.0; acceptance_factor = 2.0 };
]

let lookup (op : string) : t option =
  List.find_opt (fun b -> b.op = op) table

type verdict =
  | Pass of { p50_ms : float; p99_ms : float;
              p50_ceiling : float; p99_ceiling : float }
  | Fail of { p50_ms : float; p99_ms : float;
              p50_ceiling : float; p99_ceiling : float;
              over : [`P50 | `P99 | `Both] }
  | No_budget of string

let ns_to_ms (ns : int64) : float =
  Int64.to_float ns /. 1e6

let check_against ~(op : string) ~(series : Timing.series) : verdict =
  match lookup op with
  | None -> No_budget op
  | Some b ->
      let kv = Timing.summary series in
      let p50 = ns_to_ms (List.assoc "p50" kv) in
      let p99 = ns_to_ms (List.assoc "p99" kv) in
      let p50_ceiling = b.p50_ms *. b.acceptance_factor in
      let p99_ceiling = b.p99_ms *. b.acceptance_factor in
      let p50_over = p50 > p50_ceiling in
      let p99_over = p99 > p99_ceiling in
      if p50_over || p99_over then
        let over =
          match p50_over, p99_over with
          | true, true   -> `Both
          | true, false  -> `P50
          | false, true  -> `P99
          | false, false -> `P99  (* unreachable; satisfies compiler *)
        in
        Fail { p50_ms = p50; p99_ms = p99;
               p50_ceiling; p99_ceiling; over }
      else
        Pass { p50_ms = p50; p99_ms = p99;
               p50_ceiling; p99_ceiling }

let verdict_to_json : verdict -> Yojson.Basic.t = function
  | Pass { p50_ms; p99_ms; p50_ceiling; p99_ceiling } ->
      `Assoc [
        "verdict",      `String "PASS";
        "p50_ms",       `Float p50_ms;
        "p99_ms",       `Float p99_ms;
        "p50_ceiling",  `Float p50_ceiling;
        "p99_ceiling",  `Float p99_ceiling;
      ]
  | Fail { p50_ms; p99_ms; p50_ceiling; p99_ceiling; over } ->
      let over_str =
        match over with
        | `P50  -> "p50"
        | `P99  -> "p99"
        | `Both -> "p50+p99"
      in
      `Assoc [
        "verdict",      `String "FAIL";
        "over",         `String over_str;
        "p50_ms",       `Float p50_ms;
        "p99_ms",       `Float p99_ms;
        "p50_ceiling",  `Float p50_ceiling;
        "p99_ceiling",  `Float p99_ceiling;
      ]
  | No_budget op ->
      `Assoc [
        "verdict", `String "NO_BUDGET";
        "op",      `String op;
      ]

let verdict_human : verdict -> string = function
  | Pass { p50_ms; p99_ms; p50_ceiling; p99_ceiling } ->
      Printf.sprintf
        "PASS: p50=%.3f ms (≤%.1f), p99=%.3f ms (≤%.1f)"
        p50_ms p50_ceiling p99_ms p99_ceiling
  | Fail { p50_ms; p99_ms; p50_ceiling; p99_ceiling; over } ->
      let over_str =
        match over with
        | `P50  -> "p50"
        | `P99  -> "p99"
        | `Both -> "p50+p99"
      in
      Printf.sprintf
        "FAIL (%s): p50=%.3f ms (≤%.1f), p99=%.3f ms (≤%.1f)"
        over_str p50_ms p50_ceiling p99_ms p99_ceiling
  | No_budget op ->
      Printf.sprintf "NO_BUDGET for op=%s" op
