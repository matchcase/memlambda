(* §4.4 / §7.2.1: assumption_set is a sorted-deduped int list.

   The spec calls it a Bitset.t for O(|set|/64) operations; M1 uses the
   sorted-dedup int list because the canonical hash form (§7.2.1) is
   the *projection* of any underlying representation onto sorted-list
   form, and the in-memory engine never deals with sets large enough
   to make the Bitset speedup material at this milestone. *)

type t = int list [@@deriving bin_io, sexp]
(* always sorted ascending, deduplicated *)

let empty : t = []

let of_list xs = List.sort_uniq compare xs

let to_list (s : t) : int list = s

let is_empty (s : t) = s = []

let mem (a : int) (s : t) = List.mem a s

let cardinal (s : t) = List.length s

(* Subset check: every element of [s1] is in [s2].  Both are sorted. *)
let subset s1 s2 =
  let rec go a b =
    match a, b with
    | [], _ -> true
    | _, [] -> false
    | x :: xs, y :: ys ->
        if x = y then go xs ys
        else if x < y then false  (* x not in b *)
        else go a ys
  in
  go s1 s2

let equal s1 s2 = s1 = s2

(* Sorted-list union. *)
let union s1 s2 =
  let rec go a b =
    match a, b with
    | [], rest | rest, [] -> rest
    | x :: xs, y :: ys ->
        if x = y then x :: go xs ys
        else if x < y then x :: go xs b
        else y :: go a ys
  in
  go s1 s2

(* Strict superset: s1 properly contains s2. *)
let strict_superset s1 s2 = subset s2 s1 && not (equal s1 s2)

let add a s = of_list (a :: s)

let remove a s = List.filter (fun x -> x <> a) s

(* Canonical 16-byte BLAKE2b hash of the sorted-deduped int list, used
   as the [nogood] DBI key per §7.2.1.  Hash is for bucketing only;
   value-equality on canonical form is the primary key. *)
let canonical_hash (s : t) : string =
  let buf = Buffer.create 64 in
  List.iter (fun i ->
    let b = Bytes.create 8 in
    Bytes.set_int64_le b 0 (Int64.of_int i);
    Buffer.add_bytes buf b
  ) s;
  let raw =
    Digestif.BLAKE2B.digest_string (Buffer.contents buf)
    |> Digestif.BLAKE2B.to_raw_string
  in
  String.sub raw 0 16
