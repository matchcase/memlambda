(* §4.3: Refinement.t.  Carried as data on values so substrate values
   round-trip through Bin_prot with their refinements intact (I-SKL-2a). *)

type sink_position = {
  sink_kind : string;   (* "SQL", "HTML", "Shell", "URL", "Path", "ArgV" *)
  position  : string;   (* "Final", "Fragment(Literal)", etc. *)
} [@@deriving bin_io, sexp]

type taint_lineage =
  | TL_irrelevant
  | TL_template of {
      template_kind  : string;
      producer_skill : Id.skill_id option;
    }
  | TL_trusted_source of { attesting_module : string }
  | TL_extraction_stripped
  | TL_untrusted
[@@deriving bin_io, sexp]

type refinement_component =
  [ `Brand | `Sink | `Pattern | `Enum | `Range | `Len ]
[@@deriving bin_io, sexp]

(* The brand field carries the brand string for serialization; the
   deserialization paths re-validate via [Brand_attestation.Internal.from_wire]
   per I-BRAND-3.  Here we keep the underlying string so Bin_prot
   round-trips work; production code MUST re-attest on read. *)

type t = {
  brand         : string option;        (* attested via Brand_attestation *)
  sink          : sink_position option;
  pattern       : string option;
  enum          : string list option;
  range         : (int64 * int64) option;
  len           : (int * int) option;
  taint_lineage : taint_lineage;
  is_bottom     : bool;
} [@@deriving bin_io, sexp]

let top : t = {
  brand = None;
  sink = None;
  pattern = None;
  enum = None;
  range = None;
  len = None;
  taint_lineage = TL_irrelevant;
  is_bottom = false;
}

let bottom : t = { top with is_bottom = true }

let is_bottom r = r.is_bottom

(* §14.4 I-REFINE-1 lattice algebra.

   Per-component subtype rules (sub ≤ sup means: a value satisfying [sub]
   also satisfies [sup]):

   - Brand:   None ≤ Some _ FALSE; Some b ≤ None TRUE; Some a ≤ Some b iff a=b.
   - Sink:    None ≤ Some _ FALSE; Some s ≤ None TRUE; Some a ≤ Some b iff a=b.
   - Pattern: stricter pattern ≤ looser; equality only check at this layer.
              Some p ≤ None TRUE; None ≤ Some _ FALSE.
   - Enum:    Some xs ≤ Some ys iff xs ⊆ ys; Some _ ≤ None TRUE; None ≤ Some _ FALSE.
   - Range:   Some (a,b) ≤ Some (c,d) iff c ≤ a ∧ b ≤ d; Some _ ≤ None TRUE.
   - Len:     same as Range.

   Bottom is universally below; nothing (other than itself) is below bottom. *)

let list_subset xs ys =
  List.for_all (fun x -> List.mem x ys) xs

let opt_subtype_eq a b =
  match a, b with
  | _, None -> true
  | None, Some _ -> false
  | Some x, Some y -> x = y

let enum_subtype a b =
  match a, b with
  | _, None -> true
  | None, Some _ -> false
  | Some xs, Some ys -> list_subset xs ys

let range_subtype a b =
  match a, b with
  | _, None -> true
  | None, Some _ -> false
  | Some (lo1, hi1), Some (lo2, hi2) ->
      Int64.compare lo2 lo1 <= 0 && Int64.compare hi1 hi2 <= 0

let len_subtype a b =
  match a, b with
  | _, None -> true
  | None, Some _ -> false
  | Some (lo1, hi1), Some (lo2, hi2) ->
      lo2 <= lo1 && hi1 <= hi2

let componentwise_subtype ~sub ~sup =
  if sub.is_bottom then true
  else if sup.is_bottom then false
  else
    opt_subtype_eq sub.brand sup.brand
    && opt_subtype_eq sub.sink sup.sink
    && opt_subtype_eq sub.pattern sup.pattern
    && enum_subtype sub.enum sup.enum
    && range_subtype sub.range sup.range
    && len_subtype sub.len sup.len

(* Meet (greatest lower bound).  Per-component:
   - Brand/Sink/Pattern: equal → that; one None → the other; conflict → bottom.
   - Enum: intersection; empty intersection → bottom.
   - Range/Len: max of lows, min of highs; lo > hi → bottom.

   Implementation uses an inner exception to short-circuit out of the
   record-construction without unwinding the call stack.  The exception
   is allocated once and is private to this function. *)

exception Refinement_conflict

let opt_meet_eq a b =
  match a, b with
  | None, x | x, None -> x
  | Some x, Some y when x = y -> Some x
  | Some _, Some _ -> raise Refinement_conflict

let enum_meet a b =
  match a, b with
  | None, x | x, None -> x
  | Some xs, Some ys ->
      let z = List.filter (fun v -> List.mem v ys) xs in
      if z = [] then raise Refinement_conflict else Some z

let range_meet a b =
  match a, b with
  | None, x | x, None -> x
  | Some (lo1, hi1), Some (lo2, hi2) ->
      let lo = if Int64.compare lo1 lo2 >= 0 then lo1 else lo2 in
      let hi = if Int64.compare hi1 hi2 <= 0 then hi1 else hi2 in
      if Int64.compare lo hi > 0 then raise Refinement_conflict
      else Some (lo, hi)

let len_meet a b =
  match a, b with
  | None, x | x, None -> x
  | Some (lo1, hi1), Some (lo2, hi2) ->
      let lo = max lo1 lo2 in
      let hi = min hi1 hi2 in
      if lo > hi then raise Refinement_conflict
      else Some (lo, hi)

(* taint_lineage meet: most-restrictive wins.  TL_untrusted is the most
   restrictive; TL_irrelevant is the least.  Distinct non-irrelevant
   tags conflict. *)
let taint_meet a b =
  match a, b with
  | TL_irrelevant, x | x, TL_irrelevant -> x
  | TL_untrusted, _ | _, TL_untrusted -> TL_untrusted
  | x, y when x = y -> x
  | _ -> raise Refinement_conflict

let meet a b =
  if a.is_bottom || b.is_bottom then bottom
  else
    try
      {
        brand         = opt_meet_eq a.brand b.brand;
        sink          = opt_meet_eq a.sink b.sink;
        pattern       = opt_meet_eq a.pattern b.pattern;
        enum          = enum_meet a.enum b.enum;
        range         = range_meet a.range b.range;
        len           = len_meet a.len b.len;
        taint_lineage = taint_meet a.taint_lineage b.taint_lineage;
        is_bottom     = false;
      }
    with Refinement_conflict -> bottom

(* Join (least upper bound): per-component widening.
   - Brand/Sink/Pattern: equal → that; otherwise None (drop).
   - Enum: union.
   - Range/Len: min of lows, max of highs.
   - taint_lineage: least restrictive; if either is TL_irrelevant → TL_irrelevant. *)

let opt_join_eq a b =
  match a, b with
  | None, _ | _, None -> None
  | Some x, Some y when x = y -> Some x
  | _ -> None

let enum_join a b =
  match a, b with
  | None, _ | _, None -> None
  | Some xs, Some ys ->
      let merged =
        List.fold_left
          (fun acc v -> if List.mem v acc then acc else v :: acc)
          xs ys
      in
      Some merged

let range_join a b =
  match a, b with
  | None, _ | _, None -> None
  | Some (lo1, hi1), Some (lo2, hi2) ->
      let lo = if Int64.compare lo1 lo2 <= 0 then lo1 else lo2 in
      let hi = if Int64.compare hi1 hi2 >= 0 then hi1 else hi2 in
      Some (lo, hi)

let len_join a b =
  match a, b with
  | None, _ | _, None -> None
  | Some (lo1, hi1), Some (lo2, hi2) ->
      Some (min lo1 lo2, max hi1 hi2)

let taint_join a b =
  match a, b with
  | TL_irrelevant, _ | _, TL_irrelevant -> TL_irrelevant
  | x, y when x = y -> x
  | _ -> TL_irrelevant

let join a b =
  if a.is_bottom then b
  else if b.is_bottom then a
  else {
    brand         = opt_join_eq a.brand b.brand;
    sink          = opt_join_eq a.sink b.sink;
    pattern       = opt_join_eq a.pattern b.pattern;
    enum          = enum_join a.enum b.enum;
    range         = range_join a.range b.range;
    len           = len_join a.len b.len;
    taint_lineage = taint_join a.taint_lineage b.taint_lineage;
    is_bottom     = false;
  }

(* Identifying the *first* component that fails a subtype check.
   Used by the type-error reporter to point at the most actionable
   refinement violation (§14.4 / I-REFINE-1 e). *)
let identifying_violation_component sub sup =
  if sub.is_bottom || sup.is_bottom then None
  else if not (opt_subtype_eq sub.brand sup.brand) then Some `Brand
  else if not (opt_subtype_eq sub.sink sup.sink) then Some `Sink
  else if not (opt_subtype_eq sub.pattern sup.pattern) then Some `Pattern
  else if not (enum_subtype sub.enum sup.enum) then Some `Enum
  else if not (range_subtype sub.range sup.range) then Some `Range
  else if not (len_subtype sub.len sup.len) then Some `Len
  else None
