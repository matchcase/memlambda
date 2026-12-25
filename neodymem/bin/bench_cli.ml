(* §19 benchmark CLI.  All eight §19.2 hot-budget ops covered:
   holds_now / recall / expand / why / forget / assume_holds_in /
   commit_no_conflicts / commit_with_conflicts under any of the
   small/medium/large scenarios.

   Output: JSON line written to stdout, optionally tee'd to a file
   when --out is supplied. *)

open Cmdliner
module Bench = Neodymem_bench

let scenario_arg =
  let doc =
    "Scenario size: small | medium | large.  All three are runnable; \
     medium/large take longer to ingest (proportional to n_events)."
  in
  Arg.(value & opt string "small" & info ["scenario"] ~docv:"NAME" ~doc)

let op_arg =
  let doc =
    "Op to bench: holds_now | recall | expand | why | forget | \
     assume_holds_in | commit_no_conflicts | commit_with_conflicts | \
     recall_expand_filter."
  in
  Arg.(value & opt string "holds_now" & info ["op"] ~docv:"OP" ~doc)

let iterations_arg =
  let doc = "Number of timed iterations after warmup." in
  Arg.(value & opt int 1_000 & info ["iterations"] ~docv:"N" ~doc)

let k_arg =
  let doc = "k for [recall].  Ignored by other ops." in
  Arg.(value & opt int 16 & info ["k"] ~docv:"K" ~doc)

let budget_arg =
  let doc = "budget for [expand].  Ignored by other ops." in
  Arg.(value & opt int 64 & info ["budget"] ~docv:"B" ~doc)

let out_arg =
  let doc = "Optional path to dump the JSON result.  Stdout is used \
             unconditionally; [--out] additionally writes to a file." in
  Arg.(value & opt (some string) None & info ["out"] ~docv:"PATH" ~doc)

let check_budget_arg =
  let doc = "§19.4 acceptance gate: compare the observed p50/p99 \
             against [Bench.Budget].  Exit 1 on a violation." in
  Arg.(value & flag & info ["check-budget"] ~doc)

let baseline_arg =
  let doc = "§19.5 regression gate: path to a baseline result JSON \
             (typically [bench/results/<release>.json]).  When set, \
             the run compares its p99 against the baseline; ratio \
             > 1.20 (i.e., 20% slowdown) exits 1." in
  Arg.(value & opt (some string) None & info ["baseline"] ~docv:"PATH" ~doc)

let run scenario_name op iterations k budget out_opt check_budget baseline_opt =
  match Bench.Scenario.by_name scenario_name with
  | None ->
      Printf.eprintf "neodymem-bench: unknown scenario %s\n%!" scenario_name;
      exit 2
  | Some s ->
      let r = match op with
        | "holds_now" ->
            Bench.Runner.run_holds_now ~scenario:s ~iterations
        | "recall" ->
            Bench.Runner.run_recall ~scenario:s ~iterations ~k ()
        | "expand" ->
            Bench.Runner.run_expand ~scenario:s ~iterations ~budget ()
        | "why" ->
            Bench.Runner.run_why ~scenario:s ~iterations ()
        | "forget" ->
            Bench.Runner.run_forget ~scenario:s ~iterations ()
        | "assume_holds_in" ->
            Bench.Runner.run_assume_holds_in ~scenario:s ~iterations ()
        | "commit_no_conflicts" ->
            Bench.Runner.run_commit_no_conflicts ~scenario:s ~iterations ()
        | "commit_with_conflicts" ->
            Bench.Runner.run_commit_with_conflicts ~scenario:s ~iterations ()
        | "recall_expand_filter" ->
            Bench.Runner.run_recall_expand_filter
              ~scenario:s ~iterations ~budget ()
        | other ->
            Printf.eprintf "neodymem-bench: unknown op %s\n%!" other;
            exit 2
      in
      let json = Bench.Runner.result_to_json r in
      let s = Yojson.Basic.pretty_to_string json in
      print_endline s;
      (match out_opt with
       | None -> ()
       | Some path ->
           let oc = open_out path in
           output_string oc s;
           output_char oc '\n';
           close_out oc;
           Printf.eprintf "neodymem-bench: wrote %s\n%!" path);
      if check_budget then begin
        let v = Bench.Budget.check_against ~op:r.op ~series:r.query in
        Printf.eprintf "neodymem-bench: %s: %s\n%!"
          r.op (Bench.Budget.verdict_human v);
        match v with
        | Bench.Budget.Fail _ -> exit 1
        | Bench.Budget.Pass _ | Bench.Budget.No_budget _ -> ()
      end;
      (match baseline_opt with
       | None -> ()
       | Some path ->
           if not (Sys.file_exists path) then begin
             Printf.eprintf "neodymem-bench: baseline %s not found\n%!" path;
             exit 2
           end;
           let baseline = Yojson.Basic.from_file path in
           let v = Bench.Regression.check_against ~current:json ~baseline in
           Printf.eprintf "neodymem-bench: regression: %s\n%!"
             (Bench.Regression.verdict_human v);
           match v with
           | Bench.Regression.Fail _ -> exit 1
           | _ -> ())

let cmd =
  let info = Cmd.info "neodymem-bench" ~doc:"§19 benchmark harness" in
  let term =
    Term.(const run $ scenario_arg $ op_arg $ iterations_arg
                  $ k_arg $ budget_arg $ out_arg
                  $ check_budget_arg $ baseline_arg)
  in
  Cmd.v info term

let () = exit (Cmd.eval cmd)
