(* Side-by-side comparison of bench result JSONs.

   Consumes N result JSON files (each produced by [bench_cli.exe
   --out PATH]) and emits a comparison table over op + (p50, p99).
   Designed for cross-system comparisons: each input file represents
   one substrate (e.g., [neodymem.json], [mem0.json], [letta.json])
   on the same workload, so a row pivots a single op and lays out
   each system's percentiles next to one another.

   The expected JSON shape per result follows [Runner.result_to_json]:
     { "scenario": <string>; "op": <string>;
       "query": { "p50_ms": <float>; "p99_ms": <float>; ... }; ... }

   Inputs from external systems must respect this shape (or an
   adapter in their language emits it).  The shape is documented
   here as the canonical comparison schema. *)

type entry = {
  label   : string;        (* system name, derived from filename or override *)
  op      : string;
  scenario: string;
  p50_ms  : float option;
  p99_ms  : float option;
  source  : string;        (* file path, for diagnostics *)
}

let label_default (path : string) : string =
  let base = Filename.basename path in
  try Filename.chop_extension base with Invalid_argument _ -> base

let float_of_node (n : Yojson.Basic.t) : float option =
  match n with
  | `Float f -> Some f
  | `Int i   -> Some (float_of_int i)
  | _ -> None

let string_of_node (n : Yojson.Basic.t) : string option =
  match n with `String s -> Some s | _ -> None

let load_entry ?(label : string option) (file : string) : entry =
  let j = Yojson.Basic.from_file file in
  let q = Yojson.Basic.Util.member "query" j in
  {
    label    = (match label with
                | Some l -> l
                | None -> label_default file);
    op       = (string_of_node (Yojson.Basic.Util.member "op" j)
                |> Option.value ~default:"<unknown_op>");
    scenario = (string_of_node (Yojson.Basic.Util.member "scenario" j)
                |> Option.value ~default:"<unknown>");
    p50_ms   = float_of_node (Yojson.Basic.Util.member "p50_ms" q);
    p99_ms   = float_of_node (Yojson.Basic.Util.member "p99_ms" q);
    source   = file;
  }

(* Produces a per-(op, scenario) row whose [Hashtbl] of [label →
   (p50, p99)] holds one entry per loaded system. *)
type row = {
  op       : string;
  scenario : string;
  systems  : (string * entry) list;   (* label, entry *)
}

let group (entries : entry list) : row list =
  let tbl : ((string * string), (string * entry) list) Hashtbl.t =
    Hashtbl.create 16
  in
  List.iter (fun (e : entry) ->
    let key = e.op, e.scenario in
    let prev = try Hashtbl.find tbl key with Not_found -> [] in
    Hashtbl.replace tbl key ((e.label, e) :: prev))
    entries;
  Hashtbl.fold (fun (op, scenario) systems acc ->
    { op; scenario; systems = List.rev systems } :: acc) tbl []
  |> List.sort (fun a b ->
       let c = compare a.scenario b.scenario in
       if c <> 0 then c else compare a.op b.op)

(* Markdown-shaped textual comparison.  The first column is the op,
   then per-system (p50, p99) columns.  Sorted by (scenario, op). *)
let render_human (rows : row list) : string =
  let buf = Buffer.create 1024 in
  List.iter (fun r ->
    Buffer.add_string buf (Printf.sprintf "## %s / %s\n" r.scenario r.op);
    Buffer.add_string buf "| system | p50 (ms) | p99 (ms) |\n";
    Buffer.add_string buf "|---|---|---|\n";
    List.iter (fun (label, (e : entry)) ->
      let fmt = function
        | None -> "-"
        | Some v -> Printf.sprintf "%.3f" v
      in
      Buffer.add_string buf
        (Printf.sprintf "| %s | %s | %s |\n"
           label (fmt e.p50_ms) (fmt e.p99_ms)))
      r.systems;
    Buffer.add_char buf '\n')
    rows;
  Buffer.contents buf

let render_json (rows : row list) : Yojson.Basic.t =
  let row_to_json r =
    `Assoc [
      "op", `String r.op;
      "scenario", `String r.scenario;
      "systems", `List (List.map (fun (label, (e : entry)) ->
        `Assoc [
          "label",   `String label;
          "p50_ms",  (match e.p50_ms with
                     | None -> `Null | Some f -> `Float f);
          "p99_ms",  (match e.p99_ms with
                     | None -> `Null | Some f -> `Float f);
          "source",  `String e.source;
        ]) r.systems);
    ]
  in
  `List (List.map row_to_json rows)
