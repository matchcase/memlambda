(* §4.3: Neo_d implementation.  See neo_d.mli for the type contract. *)

type role =
  | Actor
  | Patient
  | Instrument
  | Recipient
  | Theme
  | Source
  | Goal
  | Time_role
  | Location_role
  | User_defined of string
[@@deriving bin_io, sexp]

type refined_string = {
  s           : string;
  refinements : Refinement.t;
} [@@deriving bin_io, sexp]

type refined_int = {
  i           : int64;
  refinements : Refinement.t;
} [@@deriving bin_io, sexp]

type value =
  | V_id      of Id.entity_id * Refinement.t
  | V_string  of refined_string
  | V_int     of refined_int
  | V_float   of float
  | V_bool    of bool
  | V_time    of Time.t
  | V_event   of Id.event_id
  | V_list    of { items : value list; refinements : Refinement.t }
[@@deriving bin_io, sexp]

type role_assignment = role * value [@@deriving bin_io, sexp]

type event = {
  eid        : Id.event_id;
  predicate  : string;
  pred_brand : Brand_attestation.t option;
  roles      : role_assignment list;
  happens_at : Time.t;
} [@@deriving bin_io, sexp]

type fluent = {
  fid       : Id.fluent_id;
  predicate : string;
  args      : value list;
} [@@deriving bin_io, sexp]

type event_or_fluent =
  | EF_event  of event
  | EF_fluent of { fluent : fluent; polarity : [`Init | `Term]; at : Time.t }
[@@deriving bin_io, sexp]

type proposition =
  | P_holds       of fluent
  | P_not_holds   of fluent
  | P_happens     of { predicate : string; roles : role_assignment list; at : Time.t }
  | P_not_happens of { predicate : string; roles : role_assignment list; at : Time.t }
[@@deriving bin_io, sexp]

let strip_brand (r : Refinement.t) : Refinement.t =
  { r with brand = None }

let v_string_plain (s : string) : value =
  V_string { s; refinements = Refinement.top }

let v_id_unbranded (eid : Id.entity_id) : value =
  V_id (eid, Refinement.top)

let v_string_with_refinements ~s ~refinements : value =
  V_string { s; refinements = strip_brand refinements }

(* Sister helpers for V_id / V_int / V_list; preserve non-brand
   refinements (sink/pattern/enum/range/len/taint_lineage) and force
   [brand = None].  Used by [Extract.sanitize_value] (§10.4.1) so the
   extraction pipeline can keep legitimate refinement data while
   stripping any brand the AMR/LLM might have emitted. *)
let v_id_with_refinements ~eid ~refinements : value =
  V_id (eid, strip_brand refinements)

let v_int_with_refinements ~i ~refinements : value =
  V_int { i; refinements = strip_brand refinements }

let v_list_with_refinements ~items ~refinements : value =
  V_list { items; refinements = strip_brand refinements }

let v_string_branded ~s ~brand ?(refinements = Refinement.top) () : value =
  let r =
    { (strip_brand refinements) with
      brand = Some (Brand_attestation.to_string brand) }
  in
  V_string { s; refinements = r }

let v_id_branded ~eid ~brand : value =
  let r =
    { Refinement.top with
      brand = Some (Brand_attestation.to_string brand) }
  in
  V_id (eid, r)

(* Branded V_id that also preserves a pre-existing non-brand refinement
   record (sink/pattern/enum/range/len/taint_lineage).  Used by
   [Entity.resolve_in_value] (§11.1) so that rewriting V_string → V_id
   does not drop refinements that were attached to the surface form
   (e.g., taint_lineage = TL_extraction_stripped after §10.4.1
   sanitization).  The brand always overrides any [refinements.brand]
   the caller supplied. *)
let v_id_branded_with_refinements ~eid ~brand ~refinements : value =
  let r =
    { (strip_brand refinements) with
      brand = Some (Brand_attestation.to_string brand) }
  in
  V_id (eid, r)

let v_int_branded ~i ~brand ?(refinements = Refinement.top) () : value =
  let r =
    { (strip_brand refinements) with
      brand = Some (Brand_attestation.to_string brand) }
  in
  V_int { i; refinements = r }

let v_list_branded ~items ~brand ?(refinements = Refinement.top) () : value =
  let r =
    { (strip_brand refinements) with
      brand = Some (Brand_attestation.to_string brand) }
  in
  V_list { items; refinements = r }

let v_list_plain items : value =
  V_list { items; refinements = Refinement.top }

let v_int_plain i : value = V_int { i; refinements = Refinement.top }
let v_float f : value = V_float f
let v_bool b : value = V_bool b
let v_time t : value = V_time t
let v_event_ref e : value = V_event e

let refinements_of_value = function
  | V_id (_, r)         -> r
  | V_string { refinements; _ } -> refinements
  | V_int    { refinements; _ } -> refinements
  | V_list   { refinements; _ } -> refinements
  | V_float _ | V_bool _ | V_time _ | V_event _ -> Refinement.top

let event_of_tool_call ~eid ~predicate ~pred_brand ~roles ~happens_at : event =
  { eid; predicate; pred_brand = Some pred_brand; roles; happens_at }

let event_of_extraction ~eid ~predicate ~roles ~happens_at : event =
  { eid; predicate; pred_brand = None; roles; happens_at }

(* Canonical-form encoders.  Each producer is order-deterministic on
   its inputs so two structurally-equal inputs round-trip to identical
   bytes; the encoding is not designed to be human-readable. *)

let refinement_canonical_buf (b : Buffer.t) (r : Refinement.t) : unit =
  let opt sep f = function
    | None -> Buffer.add_char b '-'; Buffer.add_char b sep
    | Some x -> Buffer.add_char b '+'; f x; Buffer.add_char b sep
  in
  opt '|' (Buffer.add_string b) r.brand;
  opt '|' (fun (sp : Refinement.sink_position) ->
    Buffer.add_string b sp.sink_kind;
    Buffer.add_char b ':';
    Buffer.add_string b sp.position) r.sink;
  opt '|' (Buffer.add_string b) r.pattern;
  opt '|' (fun xs ->
    let sorted = List.sort compare xs in
    List.iter (fun s -> Buffer.add_string b s; Buffer.add_char b ',') sorted)
    r.enum;
  opt '|' (fun (lo, hi) ->
    Buffer.add_string b (Int64.to_string lo);
    Buffer.add_char b '.';
    Buffer.add_string b (Int64.to_string hi)) r.range;
  opt '|' (fun (lo, hi) ->
    Buffer.add_string b (string_of_int lo);
    Buffer.add_char b '.';
    Buffer.add_string b (string_of_int hi)) r.len;
  Buffer.add_char b (if r.is_bottom then 'B' else 'T')

let rec value_canonical_buf (b : Buffer.t) (v : value) : unit =
  match v with
  | V_id (e, r) ->
      Buffer.add_char b 'I';
      Buffer.add_string b e;
      Buffer.add_char b '|';
      refinement_canonical_buf b r
  | V_string { s; refinements } ->
      Buffer.add_char b 'S';
      Buffer.add_string b (string_of_int (String.length s));
      Buffer.add_char b ':';
      Buffer.add_string b s;
      Buffer.add_char b '|';
      refinement_canonical_buf b refinements
  | V_int { i; refinements } ->
      Buffer.add_char b 'N';
      Buffer.add_string b (Int64.to_string i);
      Buffer.add_char b '|';
      refinement_canonical_buf b refinements
  | V_float f ->
      Buffer.add_char b 'F';
      Buffer.add_string b (Printf.sprintf "%h" f)
  | V_bool b' ->
      Buffer.add_char b 'B';
      Buffer.add_char b (if b' then '1' else '0')
  | V_time t ->
      Buffer.add_char b 'T';
      Buffer.add_string b (Time.to_string t)
  | V_event e ->
      Buffer.add_char b 'E';
      Buffer.add_string b e
  | V_list { items; refinements } ->
      Buffer.add_char b 'L';
      Buffer.add_string b (string_of_int (List.length items));
      Buffer.add_char b '|';
      List.iter (fun v ->
        value_canonical_buf b v;
        Buffer.add_char b ',') items;
      refinement_canonical_buf b refinements

let role_canonical_buf (b : Buffer.t) (r : role) : unit =
  match r with
  | Actor -> Buffer.add_string b "A"
  | Patient -> Buffer.add_string b "P"
  | Instrument -> Buffer.add_string b "I"
  | Recipient -> Buffer.add_string b "R"
  | Theme -> Buffer.add_string b "Th"
  | Source -> Buffer.add_string b "Sr"
  | Goal -> Buffer.add_string b "G"
  | Time_role -> Buffer.add_string b "Tm"
  | Location_role -> Buffer.add_string b "Lo"
  | User_defined s ->
      Buffer.add_string b "U:";
      Buffer.add_string b s

let canonical_form (e : event) : Bytes.t =
  let b = Buffer.create 256 in
  Buffer.add_string b e.predicate;
  Buffer.add_char b '\x00';
  Buffer.add_string b e.eid;
  Buffer.add_char b '\x00';
  (match e.pred_brand with
   | None -> Buffer.add_char b '-'
   | Some br ->
       Buffer.add_char b '+';
       Buffer.add_string b (Brand_attestation.to_string br));
  Buffer.add_char b '\x00';
  List.iter (fun (role, v) ->
    role_canonical_buf b role;
    Buffer.add_char b ':';
    value_canonical_buf b v;
    Buffer.add_char b ',') e.roles;
  Buffer.add_char b '\x00';
  Buffer.add_string b (Time.to_string e.happens_at);
  Buffer.to_bytes b

let canonical_form_fluent (f : fluent) : Bytes.t =
  let b = Buffer.create 128 in
  Buffer.add_string b f.predicate;
  Buffer.add_char b '\x00';
  Buffer.add_string b f.fid;
  Buffer.add_char b '\x00';
  List.iter (fun v ->
    value_canonical_buf b v;
    Buffer.add_char b ',') f.args;
  Buffer.to_bytes b

let canonical_form_proposition (p : proposition) : Bytes.t =
  let b = Buffer.create 128 in
  (match p with
   | P_holds f ->
       Buffer.add_string b "PH:";
       Buffer.add_bytes b (canonical_form_fluent f)
   | P_not_holds f ->
       Buffer.add_string b "PNH:";
       Buffer.add_bytes b (canonical_form_fluent f)
   | P_happens { predicate; roles; at } ->
       Buffer.add_string b "PHA:";
       Buffer.add_string b predicate;
       Buffer.add_char b '|';
       List.iter (fun (role, v) ->
         role_canonical_buf b role;
         Buffer.add_char b ':';
         value_canonical_buf b v;
         Buffer.add_char b ',') roles;
       Buffer.add_string b (Time.to_string at)
   | P_not_happens { predicate; roles; at } ->
       Buffer.add_string b "PNHA:";
       Buffer.add_string b predicate;
       Buffer.add_char b '|';
       List.iter (fun (role, v) ->
         role_canonical_buf b role;
         Buffer.add_char b ':';
         value_canonical_buf b v;
         Buffer.add_char b ',') roles;
       Buffer.add_string b (Time.to_string at));
  Buffer.to_bytes b

(* §17.5: test-only constructors extracted to [Neo_d_testing] in
   neodymem.core_testing (M11.7 slice 2). *)
