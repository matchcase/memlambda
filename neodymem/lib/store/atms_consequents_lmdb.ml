(* §7.5 / I-ATMS-7: LMDB-backed cold backend for Atms_consequents.

   Plugs in via [Atms_consequents.set_cold_backend] and persists evicted
   [aid -> bid list] rows to the [assumption_consequents_cold] LMDB DBI.
   Hot remains an in-RAM Hashtbl; this backend only sees rows that the
   eviction policy has pushed out of the hot byte budget.  The hot/cold
   split shape (and the I-ATMS-7 invariant that [find_opt] returns the
   same answer regardless of which tier served it) are unchanged.

   Key layout: 8-byte little-endian encoding of [Atms_types.assumption_id]
   (= OCaml int).  Fixed width so LMDB byte-order on the key is stable
   and the txn-less cursor scans the substrate may add later see a
   deterministic order.

   Value layout: bin_prot of [bid_list] (= [Id.belief_id list]); the
   wrapping derived type is local to this module so the on-disk schema
   does not leak into the [atms] library. *)

open Neodymem_core
open Lmdb

type bid_list = Id.belief_id list [@@deriving bin_io]

type t = {
  map : (string, string, [`Uni]) Map.t;
}

let open_existing (env : Lmdb_env.t) : t =
  let map = Map.create Map.Nodup
    ~key:Conv.string
    ~value:Conv.string
    ~name:"assumption_consequents_cold"
    (Lmdb_env.env env)
  in
  { map }

let aid_to_key (aid : Atms_types.assumption_id) : string =
  let b = Bytes.create 8 in
  let n = ref aid in
  for i = 0 to 7 do
    Bytes.set_uint8 b i (!n land 0xff);
    n := !n asr 8
  done;
  Bytes.unsafe_to_string b

let bids_to_value (bids : bid_list) : string =
  let buf = Bin_prot.Utils.bin_dump bin_writer_bid_list bids in
  let n = Bin_prot.Common.buf_len buf in
  let b = Bytes.create n in
  Bin_prot.Common.blit_buf_bytes buf b ~len:n;
  Bytes.unsafe_to_string b

let value_to_bids (s : string) : bid_list =
  let n = String.length s in
  let buf = Bin_prot.Common.create_buf n in
  Bin_prot.Common.blit_string_buf s buf ~len:n;
  let pos_ref = ref 0 in
  bin_read_bid_list buf ~pos_ref

(* {1 Backend trait implementation.}

   Each call opens its own LMDB transaction; batching is a follow-up
   (M5+) once the drain worker exists and can hand us a txn explicitly.
   For now the eviction path is rare enough (once per
   [hot_bytes > max_bytes]) that the per-call txn cost is dominated by
   the eviction selection scan. *)

let put (t : t) (aid : Atms_types.assumption_id) (bids : bid_list) : unit =
  Map.set t.map (aid_to_key aid) (bids_to_value bids)

let get (t : t) (aid : Atms_types.assumption_id) : bid_list option =
  match Map.get t.map (aid_to_key aid) with
  | exception Not_found -> None
  | s -> Some (value_to_bids s)

let delete (t : t) (aid : Atms_types.assumption_id) : unit =
  try Map.remove t.map (aid_to_key aid)
  with Not_found -> ()

let make_backend (t : t) : Neodymem_atms.Atms_consequents.backend = {
  put    = put t;
  get    = get t;
  delete = delete t;
}
