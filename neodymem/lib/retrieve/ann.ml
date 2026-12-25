(* §12.1: ANN over embeddings.

   M3 ships a *linear-scan placeholder* behind the spec'd Ann.recall
   surface, not the ocaml-hnswlib FFI.  Rationale:

   - §20.2 / §20.3 budget the FFI work at 4–6 weeks (C++ stub
     authoring + Ctypes finalizer hygiene + double-free guards +
     reproducible build under multiple toolchains).  M3 alone is
     budgeted at 4w; FFI dominates.
   - §23.1 falsifier "ANN library" already documents the fallback:
     when M3 trips on FFI, drop hnswlib for FAISS via gRPC sidecar
     (mirror of the AMRBART pattern).  We're taking the opposite
     direction of the same escape hatch; pure-OCaml linear scan
     keeps the substrate self-contained at the cost of latency.

   Migration path:
   1. (preferred) Vendor ocaml-hnswlib under vendor/, swap [recall]
      to call into hnswlib.knn_query.  The Ann.recall signature is
      unchanged.
   2. (§23.1 fallback) Replace [recall] with a gRPC client to a
      FAISS sidecar.

   At small scale (≤ ~10k vectors) linear scan is fine; the §23.1
   p95-recall-latency falsifier triggers exactly when that
   stops being true.

   No persistence here: the in-memory Hashtbl is rebuilt at
   process start by callers re-embedding seeds; the embedding
   LMDB DBI for crash-local rebuild lands in M9 per §20.3. *)

open Neodymem_core

type entry = {
  bid    : Id.belief_id;
  vector : float array;
}

exception Dim_mismatch of { expected : int; got : int }

(* {1 Per-instance index.}

   The substrate owns one index per [Api.t] so two open substrates in
   the same process never share retrieval state.  The module-level
   global below is a thin wrapper over a default instance, kept for the
   offline CLI runnable and the M3/M4 test fixtures that pre-date the
   instance surface. *)
type index = {
  entries : (Id.belief_id, entry) Hashtbl.t;
  (* Index dim is fixed by the first vector seen and enforced for every
     subsequent add/recall.  Mixing dims would silently corrupt cosine
     scores, so we reject mismatches loudly.  [None] = empty index. *)
  mutable index_dim : int option;
}

let create () : index =
  { entries = Hashtbl.create 1024; index_dim = None }

let add_to (idx : index) ~(bid : Id.belief_id) ~(vector : float array) : unit =
  let d = Array.length vector in
  (match idx.index_dim with
   | None     -> idx.index_dim <- Some d
   | Some d0  -> if d <> d0 then raise (Dim_mismatch { expected = d0; got = d }));
  Hashtbl.replace idx.entries bid { bid; vector }

let remove_from (idx : index) (bid : Id.belief_id) : unit =
  Hashtbl.remove idx.entries bid

let clear_index (idx : index) : unit =
  Hashtbl.clear idx.entries;
  idx.index_dim <- None

let count_of (idx : index) : int = Hashtbl.length idx.entries

let dim_of (idx : index) : int option = idx.index_dim

(* {1 Module-level default index (legacy global surface).} *)

let default : index = create ()

let add ~(bid : Id.belief_id) ~(vector : float array) : unit =
  add_to default ~bid ~vector

let remove (bid : Id.belief_id) : unit = remove_from default bid

let clear () : unit = clear_index default

let count () : int = count_of default

let dim () : int option = dim_of default

(* Cosine similarity = dot(a,b) / (|a|·|b|).
   Returns 0.0 if either vector is the zero vector.
   Raises [Dim_mismatch] on length mismatch (H1 of M3 review). *)
let cosine (a : float array) (b : float array) : float =
  let na_len = Array.length a in
  let nb_len = Array.length b in
  if na_len <> nb_len then
    raise (Dim_mismatch { expected = na_len; got = nb_len });
  let dot = ref 0.0 in
  let na  = ref 0.0 in
  let nb  = ref 0.0 in
  for i = 0 to na_len - 1 do
    dot := !dot +. a.(i) *. b.(i);
    na  := !na  +. a.(i) *. a.(i);
    nb  := !nb  +. b.(i) *. b.(i)
  done;
  if !na = 0.0 || !nb = 0.0 then 0.0
  else !dot /. (sqrt !na *. sqrt !nb)

(* Stable top-k by score (desc), tie-break by belief_id (asc) so
   that callers running `recall` twice on the same index get
   byte-identical results.  Pinned for I-RET-3 / I-RET-5. *)
let top_k k scored =
  let sorted = List.sort (fun (b1, s1) (b2, s2) ->
    if s2 < s1 then -1
    else if s2 > s1 then 1
    else String.compare b1 b2
  ) scored in
  let rec take n = function
    | [] -> []
    | _  when n = 0 -> []
    | x :: xs -> x :: take (n - 1) xs
  in
  take k sorted

let recall_in (idx : index) ~(query : string) ~(k : int)
    ?(filter = fun _ -> true) () : (Id.belief_id * float) list =
  let q = !Embedding.embed query in
  let scored = Hashtbl.fold (fun _ { bid; vector } acc ->
    if filter bid then (bid, cosine q vector) :: acc else acc
  ) idx.entries [] in
  top_k k scored

let recall ~(query : string) ~(k : int) ?(filter = fun _ -> true) () :
    (Id.belief_id * float) list =
  recall_in default ~query ~k ~filter ()
