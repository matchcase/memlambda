(* Side-by-side comparison harness.  Reads N bench result JSONs
   (each conforming to [Bench.Runner.result_to_json]) and emits a
   per-(scenario, op) markdown table that lays out each system's
   p50/p99 next to one another.

   Use when comparing neodymem's results against external memory
   systems (mem0, Letta, Zep, etc.) on the same workload; the
   external system's harness must dump JSON in the same shape.

   Usage:
     neodymem-bench-compare [--label SYS=PATH ...] file1.json file2.json ...
     neodymem-bench-compare --json file1.json file2.json > compare.json *)

open Cmdliner
module Bench = Neodymem_bench

let labels_arg =
  let doc =
    "Override the system label for a result file (otherwise derived \
     from the filename without extension).  Repeatable.  Format: \
     [LABEL=PATH], e.g. [--label neodymem=bench/results/holds_now-small.json]."
  in
  Arg.(value & opt_all string [] & info ["label"] ~docv:"LABEL=PATH" ~doc)

let json_arg =
  let doc = "Emit a JSON array per (scenario, op) row instead of \
             markdown.  Useful for piping into a downstream summarizer." in
  Arg.(value & flag & info ["json"] ~doc)

let files_arg =
  let doc = "One or more bench result JSON paths to compare." in
  Arg.(value & pos_all string [] & info [] ~docv:"FILE..." ~doc)

let parse_label_assoc (specs : string list) : (string * string) list =
  List.map (fun s ->
    match String.index_opt s '=' with
    | None ->
        Printf.eprintf "neodymem-bench-compare: --label requires LABEL=PATH; got %s\n%!" s;
        exit 2
    | Some i ->
        let lab = String.sub s 0 i in
        let path = String.sub s (i + 1) (String.length s - i - 1) in
        (path, lab)) specs

let run labels json_mode files =
  if files = [] then begin
    Printf.eprintf "neodymem-bench-compare: at least one input file required\n%!";
    exit 2
  end;
  let label_lookup = parse_label_assoc labels in
  let entries =
    List.map (fun path ->
      let label = List.assoc_opt path label_lookup in
      Bench.Comparison.load_entry ?label path) files
  in
  let rows = Bench.Comparison.group entries in
  if json_mode then
    print_endline (Yojson.Basic.pretty_to_string
                     (Bench.Comparison.render_json rows))
  else
    print_string (Bench.Comparison.render_human rows)

let cmd =
  let info = Cmd.info "neodymem-bench-compare"
    ~doc:"Side-by-side bench-result comparison." in
  let term =
    Term.(const run $ labels_arg $ json_arg $ files_arg)
  in
  Cmd.v info term

let () = exit (Cmd.eval cmd)
