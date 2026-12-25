(* §19.5: regression test.  Compares the latest run's p99 against a
   baseline result JSON (typically [bench/results/<release>.json] for
   the matching scenario+op) and reports a verdict.  CI gates on
   [Fail], where ratio = current_p99 / baseline_p99 > 1.20.

   The threshold (1.20) comes from the spec line at NEODYMEM.md:3788:
   "> 20% slowdown on any p99 fails CI". *)

let regression_threshold = 1.20

type op_check = {
  op            : string;
  scenario      : string;
  baseline_p99  : float;
  current_p99   : float;
  ratio         : float;
  status        : [`Pass | `Slowdown | `Improved];
}

type verdict =
  | Pass of op_check
  | Fail of op_check
  | Mismatch of string  (* op or scenario disagrees *)
  | Missing_field of string

let p99_of_json (j : Yojson.Basic.t) : float option =
  let open Yojson.Basic.Util in
  try
    let q = j |> member "query" in
    let p99 = q |> member "p99_ms" in
    match p99 with
    | `Float f -> Some f
    | `Int i   -> Some (float_of_int i)
    | _ -> None
  with _ -> None

let string_field (j : Yojson.Basic.t) (k : string) : string option =
  let open Yojson.Basic.Util in
  try
    match j |> member k with
    | `String s -> Some s
    | _ -> None
  with _ -> None

let check_against ~(current : Yojson.Basic.t)
                  ~(baseline : Yojson.Basic.t) : verdict =
  match string_field current "op", string_field baseline "op" with
  | None, _ -> Missing_field "[op] absent on current"
  | _, None -> Missing_field "[op] absent on baseline"
  | Some op_c, Some op_b when op_c <> op_b ->
      Mismatch (Printf.sprintf "op: current=%s baseline=%s" op_c op_b)
  | Some op, _ ->
      match string_field current "scenario", string_field baseline "scenario" with
      | None, _ -> Missing_field "[scenario] absent on current"
      | _, None -> Missing_field "[scenario] absent on baseline"
      | Some sc_c, Some sc_b when sc_c <> sc_b ->
          Mismatch (Printf.sprintf "scenario: current=%s baseline=%s" sc_c sc_b)
      | Some sc, _ ->
          match p99_of_json current, p99_of_json baseline with
          | None, _ -> Missing_field "query.p99_ms absent on current"
          | _, None -> Missing_field "query.p99_ms absent on baseline"
          | Some cur_p99, Some base_p99 ->
              if base_p99 <= 0.0 then
                Missing_field "baseline p99 ≤ 0"
              else
                let ratio = cur_p99 /. base_p99 in
                let status : [`Pass | `Slowdown | `Improved] =
                  if ratio > regression_threshold then `Slowdown
                  else if ratio < (1.0 /. regression_threshold) then `Improved
                  else `Pass
                in
                let oc = {
                  op; scenario = sc;
                  baseline_p99 = base_p99;
                  current_p99  = cur_p99;
                  ratio; status;
                } in
                if status = `Slowdown then Fail oc else Pass oc

let verdict_to_json : verdict -> Yojson.Basic.t = function
  | Pass oc | Fail oc ->
      let status_str = match oc.status with
        | `Pass     -> "PASS"
        | `Slowdown -> "FAIL_SLOWDOWN"
        | `Improved -> "PASS_IMPROVED"
      in
      `Assoc [
        "verdict",      `String status_str;
        "op",           `String oc.op;
        "scenario",     `String oc.scenario;
        "current_p99",  `Float oc.current_p99;
        "baseline_p99", `Float oc.baseline_p99;
        "ratio",        `Float oc.ratio;
        "threshold",    `Float regression_threshold;
      ]
  | Mismatch msg ->
      `Assoc [ "verdict", `String "MISMATCH"; "detail", `String msg ]
  | Missing_field msg ->
      `Assoc [ "verdict", `String "MISSING_FIELD"; "detail", `String msg ]

let verdict_human : verdict -> string = function
  | Pass oc ->
      let tag = match oc.status with
        | `Improved -> "PASS (improved)"
        | _ -> "PASS"
      in
      Printf.sprintf
        "%s (%s/%s): p99=%.3f ms vs baseline=%.3f ms (ratio %.2fx ≤ %.2fx)"
        tag oc.op oc.scenario oc.current_p99 oc.baseline_p99
        oc.ratio regression_threshold
  | Fail oc ->
      Printf.sprintf
        "FAIL (%s/%s): p99=%.3f ms vs baseline=%.3f ms (ratio %.2fx > %.2fx; regression)"
        oc.op oc.scenario oc.current_p99 oc.baseline_p99
        oc.ratio regression_threshold
  | Mismatch msg     -> Printf.sprintf "MISMATCH: %s" msg
  | Missing_field msg -> Printf.sprintf "MISSING_FIELD: %s" msg
