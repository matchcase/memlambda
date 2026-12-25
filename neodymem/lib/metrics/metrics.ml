(* §21.5 Metrics surface: see metrics.mli for module rationale. *)

type audit_sink =
  family:string -> label:string -> cardinality:int -> unit

let nop_audit_sink : audit_sink =
  fun ~family:_ ~label:_ ~cardinality:_ -> ()

(* {1 Sample storage.}  Per family, a hashtable from label-value-tuple
   to running value.  Histograms additionally hold per-bucket counters
   and a running sum. *)

type metric_kind =
  | K_counter
  | K_gauge
  | K_histogram of {
      buckets : float array;     (* upper bounds; +inf appended *)
      counts  : (string, int array) Hashtbl.t;  (* one per label-tuple *)
      sums    : (string, float ref) Hashtbl.t;
      total   : (string, int ref) Hashtbl.t;
    }

type family = {
  name    : string;
  help    : string;
  kind    : metric_kind;
  values  : (string, float ref) Hashtbl.t;  (* labels-key → value *)
  labels_seen : (string, (string, unit) Hashtbl.t) Hashtbl.t;
    (* per label-name: distinct label-values observed; cardinality cap *)
}

type registry = {
  families     : (string, family) Hashtbl.t;
  cap          : int;
  mutable sink : audit_sink;
  cap_emitted  : (string * string, float) Hashtbl.t;  (* (family,label) → last_emit_t *)
}

let default_cap = 1024

let create ?(cap = default_cap) () : registry = {
  families    = Hashtbl.create 32;
  cap;
  sink        = nop_audit_sink;
  cap_emitted = Hashtbl.create 16;
}

let attach_audit_sink r s = r.sink <- s

(* Encode the labels list into a deterministic key and a string
   suitable for Prometheus exposition. *)

let labels_key (lbls : (string * string) list) : string =
  let sorted = List.sort (fun (a, _) (b, _) -> compare a b) lbls in
  String.concat "\x01"
    (List.map (fun (k, v) -> k ^ "=" ^ v) sorted)

let labels_render (lbls : (string * string) list) : string =
  if lbls = [] then ""
  else
    let sorted = List.sort (fun (a, _) (b, _) -> compare a b) lbls in
    "{" ^ String.concat ","
      (List.map (fun (k, v) ->
        (* Prometheus escape: backslash, double-quote, newline. *)
        let buf = Buffer.create (String.length v + 2) in
        String.iter (fun c -> match c with
          | '\\' -> Buffer.add_string buf "\\\\"
          | '"'  -> Buffer.add_string buf "\\\""
          | '\n' -> Buffer.add_string buf "\\n"
          | _    -> Buffer.add_char buf c) v;
        k ^ "=\"" ^ Buffer.contents buf ^ "\""
      ) sorted) ^ "}"

(* Cardinality cap: track distinct values per (family, label_name).
   When inserting a value would exceed the cap, fold to "_other" and
   emit one audit row per (family, label_name) per hour.

   Returns the (possibly substituted) labels list. *)

let one_hour_ns : float = 3_600_000_000_000.

let now_ns_float () : float =
  let t = Neodymem_core.Time.now () in
  Int64.to_float t.Neodymem_core.Time.ns

let apply_cap (r : registry) (f : family) (lbls : (string * string) list)
  : (string * string) list =
  List.map (fun (lname, lvalue) ->
    let bucket =
      match Hashtbl.find_opt f.labels_seen lname with
      | Some h -> h
      | None ->
          let h = Hashtbl.create 16 in
          Hashtbl.add f.labels_seen lname h;
          h
    in
    if Hashtbl.mem bucket lvalue then (lname, lvalue)
    else if Hashtbl.length bucket < r.cap then begin
      Hashtbl.add bucket lvalue ();
      (lname, lvalue)
    end else begin
      let key = (f.name, lname) in
      let now = now_ns_float () in
      let last_t = try Hashtbl.find r.cap_emitted key with Not_found -> -.infinity in
      if now -. last_t >= one_hour_ns then begin
        Hashtbl.replace r.cap_emitted key now;
        r.sink ~family:f.name ~label:lname
          ~cardinality:(Hashtbl.length bucket)
      end;
      (lname, "_other")
    end) lbls

(* {1 Family registration.}

   counter/gauge/histogram are intern'd by name; re-declarations
   return the same handle.  Type / help mismatches on re-decl
   silently keep the first-seen values (Prometheus convention). *)

type handle = { reg : registry; fam : family }
type counter = handle
type gauge = handle
type histogram = handle

let intern_family (r : registry) ~name ~help ~kind : family =
  match Hashtbl.find_opt r.families name with
  | Some f -> f
  | None ->
      let f = {
        name; help; kind;
        values = Hashtbl.create 4;
        labels_seen = Hashtbl.create 4;
      } in
      Hashtbl.add r.families name f;
      f

let counter (r : registry) ~name ~help : counter =
  { reg = r; fam = intern_family r ~name ~help ~kind:K_counter }

let gauge (r : registry) ~name ~help : gauge =
  { reg = r; fam = intern_family r ~name ~help ~kind:K_gauge }

let histogram (r : registry) ~name ~help ~buckets : histogram =
  let arr = Array.of_list (buckets @ [infinity]) in
  let kind = K_histogram {
    buckets = arr;
    counts  = Hashtbl.create 4;
    sums    = Hashtbl.create 4;
    total   = Hashtbl.create 4;
  } in
  { reg = r; fam = intern_family r ~name ~help ~kind }

(* {1 Update operations.} *)

let inc_with_registry r f ~by lbls =
  let lbls' = apply_cap r f lbls in
  let key = labels_key lbls' in
  let cell =
    match Hashtbl.find_opt f.values key with
    | Some c -> c
    | None ->
        let c = ref 0. in
        Hashtbl.add f.values key c;
        c
  in
  cell := !cell +. by

let set_with_registry r f v lbls =
  let lbls' = apply_cap r f lbls in
  let key = labels_key lbls' in
  Hashtbl.replace f.values key (ref v)

let observe_with_registry r f v lbls =
  let lbls' = apply_cap r f lbls in
  let key = labels_key lbls' in
  match f.kind with
  | K_histogram h ->
      let counts =
        match Hashtbl.find_opt h.counts key with
        | Some c -> c
        | None ->
            let c = Array.make (Array.length h.buckets) 0 in
            Hashtbl.add h.counts key c;
            c
      in
      Array.iteri (fun i ub ->
        if v <= ub then counts.(i) <- counts.(i) + 1) h.buckets;
      let s = match Hashtbl.find_opt h.sums key with
        | Some r -> r | None -> let r = ref 0. in Hashtbl.add h.sums key r; r in
      s := !s +. v;
      let n = match Hashtbl.find_opt h.total key with
        | Some r -> r | None -> let r = ref 0 in Hashtbl.add h.total key r; r in
      n := !n + 1
  | _ -> ()  (* observe on a non-histogram is a no-op (caller bug) *)

let inc h ?(by = 1.) lbls =
  inc_with_registry h.reg h.fam ~by lbls
let set h v lbls =
  set_with_registry h.reg h.fam v lbls
let observe h v lbls =
  observe_with_registry h.reg h.fam v lbls

(* {1 Exposition.} *)

let type_string = function
  | K_counter -> "counter"
  | K_gauge -> "gauge"
  | K_histogram _ -> "histogram"

let format_float f =
  if f = infinity then "+Inf"
  else if f = neg_infinity then "-Inf"
  else if Float.is_integer f && abs_float f < 1e15
  then Printf.sprintf "%.0f" f
  else Printf.sprintf "%g" f

let labels_of_key (key : string) : (string * string) list =
  if key = "" then []
  else
    String.split_on_char '\x01' key
    |> List.map (fun pair ->
        match String.index_opt pair '=' with
        | Some i ->
            String.sub pair 0 i,
            String.sub pair (i + 1) (String.length pair - i - 1)
        | None -> pair, "")

let encode_text (r : registry) : string =
  let buf = Buffer.create 4096 in
  let names = Hashtbl.fold (fun n _ acc -> n :: acc) r.families [] in
  let names_sorted = List.sort compare names in
  List.iter (fun name ->
    let f = Hashtbl.find r.families name in
    Buffer.add_string buf (Printf.sprintf "# HELP %s %s\n" f.name f.help);
    Buffer.add_string buf
      (Printf.sprintf "# TYPE %s %s\n" f.name (type_string f.kind));
    match f.kind with
    | K_counter | K_gauge ->
        let keys = Hashtbl.fold (fun k _ acc -> k :: acc) f.values [] in
        let keys_sorted = List.sort compare keys in
        List.iter (fun key ->
          let cell = Hashtbl.find f.values key in
          let lbls = labels_of_key key in
          Buffer.add_string buf
            (Printf.sprintf "%s%s %s\n"
              f.name (labels_render lbls) (format_float !cell))
        ) keys_sorted
    | K_histogram h ->
        let keys = Hashtbl.fold (fun k _ acc -> k :: acc) h.counts [] in
        let keys_sorted = List.sort compare keys in
        List.iter (fun key ->
          let counts = Hashtbl.find h.counts key in
          let base_lbls = labels_of_key key in
          Array.iteri (fun i ub ->
            let bucket_lbls = ("le", format_float ub) :: base_lbls in
            Buffer.add_string buf
              (Printf.sprintf "%s_bucket%s %d\n"
                f.name (labels_render bucket_lbls) counts.(i))
          ) h.buckets;
          let s = match Hashtbl.find_opt h.sums key with
            | Some r -> !r | None -> 0. in
          let n = match Hashtbl.find_opt h.total key with
            | Some r -> !r | None -> 0 in
          Buffer.add_string buf
            (Printf.sprintf "%s_sum%s %s\n"
              f.name (labels_render base_lbls) (format_float s));
          Buffer.add_string buf
            (Printf.sprintf "%s_count%s %d\n"
              f.name (labels_render base_lbls) n)
        ) keys_sorted
  ) names_sorted;
  Buffer.contents buf
