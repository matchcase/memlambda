(** Audit subcommand: enumerate trust-boundary sites in a λ-RTool program.
    See [audit.mli] for the user-facing description; this file is the
    walker + pretty-printer + attestation-comment matcher. *)

open Syntax

type kind =
  | KSanitizer
  | KCoercion
  | KTrustedSource
  | KTrustedLiteral
  | KSqlFragmentIntro
  | KTemplateCombinator
  | KAssertSink
  | KSinkLambdaBinder

let kind_label = function
  | KSanitizer -> "sanitizer"
  | KCoercion -> "coercion"
  | KTrustedSource -> "trusted_source"
  | KTrustedLiteral -> "trusted_literal"
  | KSqlFragmentIntro -> "sql_fragment_intro"
  | KTemplateCombinator -> "template_combinator"
  | KAssertSink -> "dangerously_assert_sink"
  | KSinkLambdaBinder -> "sink_lambda_binder"

type site = {
  kind : kind;
  loc : loc;
  name : string;
  detail : string;
  brand_to_brand : bool;
  attested : bool;
}

(* === Helpers ============================================================= *)

(* Extract the taint label from a type if it has one, peeling Linear/List
   wrappers because the "sink discipline" applies to the underlying String. *)
let rec taint_of_ty = function
  | TRefined (_, r) -> r.Refine.taint
  | TLinear t -> taint_of_ty t
  | _ -> None

(* Pretty-print the (sink, position) extracted from a taint label. *)
let pp_sink_taint = function
  | Some (Refine.Sink (s, p)) ->
    Printf.sprintf "%s[%s]" s (Refine.pretty_sink_position p)
  | Some Refine.Raw -> "<raw>"
  | Some Refine.Plaintext -> "<plaintext>"
  | _ -> "<none>"

(* True iff a type carries a non-bottom Brand refinement. *)
let has_brand_refinement t =
  match t with
  | TRefined (_, r) ->
    (match r.Refine.brand with
     | Some (Refine.Brand _) -> true
     | _ -> false)
  | _ -> false

(* True iff a type carries a sink taint (Sink (_, _)) anywhere reachable;
   at the top level, inside Linear/List/Result wrappers, inside record fields,
   or transitively. SPEC §5.4 condition 6 says "carries [<sink=S[P]>]" on
   the parameter type, which includes containers around a sink-tagged String.
   Arrows are NOT recursed into: a sink param of a higher-order parameter
   is a sink in the *callee*, not in the binder we're inspecting. *)
let rec has_sink_taint t =
  match taint_of_ty t with
  | Some (Refine.Sink _) -> true
  | _ ->
    match t with
    | TRefined (base, _) -> has_sink_taint base
    | TLinear inner -> has_sink_taint inner
    | TList inner -> has_sink_taint inner
    | TResult (a, b) -> has_sink_taint a || has_sink_taint b
    | TRecord row -> row_has_sink_taint row
    | _ -> false

and row_has_sink_taint = function
  | REmpty | RVar _ -> false
  | RExtend (_, ty, rest) ->
    has_sink_taint ty || row_has_sink_taint rest

(* === Walking the program ================================================= *)

(* Collect every Trusted/SqlFrag/TemplateSql/DangerouslyAssertSink/Lam-with-
   sink-binder site reachable from [t]. Mirrors the visitor pattern used by
   [collect_assert_sinks] in [typing.ml]. *)
let rec walk_term acc = function
  | Var _ | Tool _ | Unit _ | Bool _ | Int _ | String _ | Nil _ -> acc

  | Trusted (loc, lit, ty) ->
    let detail =
      Printf.sprintf "%S : %s" lit (Syntax.pretty_ty ty)
    in
    { kind = KTrustedLiteral; loc; name = "trusted"; detail;
      brand_to_brand = false; attested = true } :: acc

  | SqlFrag (loc, pos, inner) ->
    let detail = Printf.sprintf "SQL[%s]"
        (Refine.pretty_sink_position pos) in
    let acc =
      { kind = KSqlFragmentIntro; loc; name = "sql_*_frag"; detail;
        brand_to_brand = false; attested = true } :: acc
    in
    walk_term acc inner

  | TemplateSql (loc, tmpl, frags) ->
    let acc =
      { kind = KTemplateCombinator; loc; name = "template_sql";
        detail = "SQL[Template] + List<SqlFragment> -> SQL[Final]";
        brand_to_brand = false; attested = true } :: acc
    in
    walk_term (walk_term acc tmpl) frags

  | DangerouslyAssertSink {
      loc; value; sink_name; position; justification; reviewer
    } ->
    let detail =
      Printf.sprintf "%s[%s]  reviewer=%S  justification=%S"
        sink_name (Refine.pretty_sink_position position)
        reviewer justification
    in
    let acc =
      { kind = KAssertSink; loc; name = "dangerously_assert_sink"; detail;
        brand_to_brand = false; attested = false } :: acc
    in
    walk_term acc value

  | Lam (loc, name, ty, body) ->
    let acc =
      if has_sink_taint ty then
        let detail = Printf.sprintf "%s : %s" name (Syntax.pretty_ty ty) in
        { kind = KSinkLambdaBinder; loc; name; detail;
          brand_to_brand = false; attested = false } :: acc
      else acc
    in
    walk_term acc body

  | App (_, a, b) | Let (_, _, a, b) | Exec (_, a, b)
  | Use (_, a, b) | Cons (_, a, b) | BinOp (_, a, _, b) ->
    walk_term (walk_term acc a) b

  | Ok (_, t) | Err (_, t) | Proj (_, t, _) -> walk_term acc t

  | Match (_, sc, _, ok_b, _, err_b) ->
    walk_term (walk_term (walk_term acc sc) ok_b) err_b

  | Record (_, fields) ->
    List.fold_left (fun a (_, t) -> walk_term a t) acc fields

  | Map (_, f, l) | Filter (_, f, l) | Traverse (_, f, l) ->
    walk_term (walk_term acc f) l

  | Fold (_, f, z, l) ->
    walk_term (walk_term (walk_term acc f) z) l

  | If (_, c, t, e) ->
    walk_term (walk_term (walk_term acc c) t) e

  | Length (_, t) -> walk_term acc t

(* === Top-level decl harvesting =========================================== *)

let coercion_site (c : coercion_decl) =
  let b2b = has_brand_refinement c.coercion_input
            && has_brand_refinement c.coercion_output in
  let detail =
    Printf.sprintf "%s -> %s%s"
      (Syntax.pretty_ty c.coercion_input)
      (Syntax.pretty_ty c.coercion_output)
      (if b2b then "  [Brand->Brand: review required]" else "")
  in
  { kind = KCoercion; loc = c.coercion_loc; name = c.coercion_name;
    detail; brand_to_brand = b2b; attested = true }

let sanitizer_site (s : sanitizer_decl) =
  let detail =
    Printf.sprintf "%s -> %s"
      (Syntax.pretty_ty s.sanitizer_input)
      (Syntax.pretty_ty s.sanitizer_output)
  in
  { kind = KSanitizer; loc = s.sanitizer_loc; name = s.sanitizer_name;
    detail; brand_to_brand = false; attested = true }

let trusted_source_site (t : trusted_source_decl) =
  let origin = match t.trusted_source_origin with
    | EnvVar v -> Printf.sprintf "from env %S" v
    | FileSource p -> Printf.sprintf "from file %S" p
  in
  let via = match t.trusted_source_via with
    | None -> "  [direct]"
    | Some s -> Printf.sprintf "  via %s" s
  in
  let detail =
    Printf.sprintf "%s  %s%s  (taint=%s)"
      (Syntax.pretty_ty t.trusted_source_ty) origin via
      (pp_sink_taint (taint_of_ty t.trusted_source_ty))
  in
  { kind = KTrustedSource; loc = t.trusted_source_loc;
    name = t.trusted_source_name; detail;
    brand_to_brand = false; attested = true }

(* === Public API ========================================================== *)

let by_loc a b =
  let la = a.loc and lb = b.loc in
  match compare la.start_line lb.start_line with
  | 0 -> compare la.start_col lb.start_col
  | n -> n

let collect (prog : program) =
  let acc = [] in
  let acc = List.fold_left (fun a c -> coercion_site c :: a) acc prog.coercions in
  let acc = List.fold_left (fun a s -> sanitizer_site s :: a) acc prog.sanitizers in
  let acc = List.fold_left (fun a t -> trusted_source_site t :: a) acc prog.trusted_sources in
  let acc = walk_term acc prog.body in
  List.sort by_loc acc

let collect_coercions prog =
  List.filter (fun s -> s.kind = KCoercion) (collect prog)

let pretty sites =
  let buf = Buffer.create 1024 in
  Buffer.add_string buf
    (Printf.sprintf "%-25s %-8s %-32s %s\n"
       "kind" "line:col" "name" "detail");
  Buffer.add_string buf
    (String.make 100 '-' ^ "\n");
  List.iter (fun s ->
    Buffer.add_string buf
      (Printf.sprintf "%-25s %4d:%-3d %-32s %s\n"
         (kind_label s.kind)
         s.loc.start_line s.loc.start_col
         s.name s.detail))
    sites;
  Buffer.contents buf

let to_json sites : Yojson.Basic.t =
  `List (List.map (fun s ->
    `Assoc [
      ("kind", `String (kind_label s.kind));
      ("name", `String s.name);
      ("loc", `Assoc [
         ("start_line", `Int s.loc.start_line);
         ("start_col", `Int s.loc.start_col);
         ("end_line", `Int s.loc.end_line);
         ("end_col", `Int s.loc.end_col);
       ]);
      ("detail", `String s.detail);
      ("brand_to_brand", `Bool s.brand_to_brand);
      ("attested", `Bool s.attested);
    ]) sites)

(* === Attestation comment scanning ======================================== *)

(* Split source into a 1-indexed line array. *)
let source_lines (s : string) : string array =
  let lines = String.split_on_char '\n' s in
  let arr = Array.of_list lines in
  arr

(* Match a [// audited: <reviewer>, <date>, <ticket-id>] comment. The SPEC
   format is three comma-separated fields, so we require at least *two*
   commas after the [// audited:] prefix. Anything fewer (e.g. just a name
   or a single name+date pair) is rejected as malformed; the strict-mode
   typer validates the field substance separately. *)
let line_has_attestation line =
  let lc = String.lowercase_ascii line in
  let needle = "// audited:" in
  let n = String.length needle in
  let count_commas s =
    let c = ref 0 in
    String.iter (fun ch -> if ch = ',' then incr c) s;
    !c
  in
  let rec scan i =
    if i + n > String.length lc then false
    else if String.sub lc i n = needle then
      let tail = String.sub line (i + n) (String.length line - (i + n)) in
      count_commas tail >= 2
    else scan (i + 1)
  in
  scan 0

let missing_attestation ~source sites =
  let lines = source_lines source in
  let n = Array.length lines in
  let attested_at start_line =
    (* Look at the binder line and the line immediately above it. *)
    let candidates =
      [start_line; start_line - 1]
      |> List.filter (fun i -> i >= 1 && i <= n)
    in
    List.exists (fun i -> line_has_attestation lines.(i - 1)) candidates
  in
  List.filter (fun s ->
    if s.attested then false
    else not (attested_at s.loc.start_line))
    sites

(* === Diff filtering ====================================================== *)

let filter_changed_lines lines sites =
  let module S = Set.Make (Int) in
  let line_set = List.fold_left (fun s i -> S.add i s) S.empty lines in
  List.filter (fun s -> S.mem s.loc.start_line line_set) sites

(* Parse the [+c[,d]] half of a [@@ -a,b +c,d @@] hunk header, returning
   the inclusive line range [(c, c + max d 1 - 1)]. A header with [d=0]
   denotes a pure deletion in the new file and yields the empty range
   [(c, c-1)] (dropped by the caller). *)
let parse_added_range header =
  (* Locate the [+] segment. *)
  let plus_idx =
    try Some (String.index header '+') with Not_found -> None
  in
  match plus_idx with
  | None -> None
  | Some pi ->
    let rest = String.sub header (pi + 1)
                 (String.length header - (pi + 1)) in
    (* Stop at first space. *)
    let stop =
      try String.index rest ' '
      with Not_found -> String.length rest
    in
    let segment = String.sub rest 0 stop in
    (* Split on optional comma. *)
    let c_str, d_str =
      match String.index_opt segment ',' with
      | None -> segment, "1"
      | Some i ->
        String.sub segment 0 i,
        String.sub segment (i + 1) (String.length segment - (i + 1))
    in
    (try
       let c = int_of_string (String.trim c_str) in
       let d = int_of_string (String.trim d_str) in
       if d = 0 then Some (c, c - 1)
       else Some (c, c + d - 1)
     with Failure _ -> None)

let parse_unified_diff out =
  let lines = String.split_on_char '\n' out in
  let acc = ref [] in
  let starts_with prefix s =
    let pl = String.length prefix in
    String.length s >= pl && String.sub s 0 pl = prefix
  in
  List.iter (fun line ->
    if starts_with "@@ " line then
      match parse_added_range line with
      | Some (lo, hi) when lo <= hi ->
        for i = lo to hi do acc := i :: !acc done
      | _ -> ())
    lines;
  !acc
