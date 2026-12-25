(* §5.2 + §11.2: entity LMDB DBI.

     key   : entity_id (string; 26-char Crockford ULID per §4.1)
     value : bin_io of [Entity.entity_record]

   The DBI stores the canonical entity record; [entity_surface_dbi]
   holds the secondary surface→entity_id index.  Recovery on env
   re-open replays both into the in-RAM Hashtbls held by [Entity.t]
   so all reads continue to be served from RAM (M9 has under-100
   entries; vector ANN over description lands in M10).

   The [entity_record] type and its bin_io derivation live in
   [Entity] (lib/entity/entity.ml).  We thread the bin_io class
   helpers through arguments rather than adding a circular module
   reference; see [open_existing] / [put] / [get_opt] below. *)

open Lmdb

(* {1 Bin_prot string codec.}  LMDB's [Conv.string] takes plain
   strings; we round-trip a bin_io-derived value through a string
   buffer and back.  The serializer / deserializer are passed in
   from the caller so this module stays type-agnostic. *)

let bin_to_string
    (type a)
    ~(size : a -> int)
    ~(write : Bin_prot.Common.buf -> pos:int -> a -> int)
    (v : a) : string =
  let n = size v in
  let buf = Bin_prot.Common.create_buf n in
  let _ : int = write buf ~pos:0 v in
  let bytes = Bytes.create n in
  Bin_prot.Common.blit_buf_bytes buf bytes ~len:n;
  Bytes.unsafe_to_string bytes

let bin_of_string
    (type a)
    ~(read : Bin_prot.Common.buf -> pos_ref:int ref -> a)
    (s : string) : a =
  let n = String.length s in
  let buf = Bin_prot.Common.create_buf n in
  Bin_prot.Common.blit_string_buf s buf ~len:n;
  let pos_ref = ref 0 in
  read buf ~pos_ref

(* {1 The DBI handle.}

   The map is parameterised by [entity_record] only as a phantom in
   the caller; here we just hold a [(string, string)] map and rely
   on the codec helpers above. *)

type t = {
  map : (string, string, [`Uni]) Map.t;
}

let open_existing (env : Neodymem_store.Lmdb_env.t) : t =
  let map = Map.create Map.Nodup
    ~key:Conv.string
    ~value:Conv.string
    ~name:"entity"
    (Neodymem_store.Lmdb_env.env env)
  in
  { map }

let put
    (type record)
    (t : t)
    ~(eid : string)
    ~(record : record)
    ~(size : record -> int)
    ~(write : Bin_prot.Common.buf -> pos:int -> record -> int)
  : unit =
  let s = bin_to_string ~size ~write record in
  Map.set t.map eid s

let get_opt
    (type record)
    ?(txn : [> `Read ] Lmdb.Txn.t option)
    (t : t)
    ~(eid : string)
    ~(read : Bin_prot.Common.buf -> pos_ref:int ref -> record)
  : record option =
  match Map.get ?txn t.map eid with
  | s -> Some (bin_of_string ~read s)
  | exception Not_found -> None

(* Cursor walk for recovery.  Yields each (eid, deserialised record)
   so [Entity.create_with_env] can rebuild the in-RAM caches.

   When a snapshot [?txn] is supplied, the cursor walks the same MVCC
   version across all entries (§19.3 snapshot consistency). *)
let iter
    (type record)
    ?(txn : [> `Read ] Lmdb.Txn.t option)
    (t : t)
    ~(read : Bin_prot.Common.buf -> pos_ref:int ref -> record)
    ~(f : eid:string -> record:record -> unit)
  : unit =
  Cursor.go ?txn Ro t.map (fun cursor ->
    let rec loop seen_first =
      let step =
        if not seen_first
        then (try Some (Cursor.first cursor) with Not_found -> None)
        else (try Some (Cursor.next cursor) with Not_found -> None)
      in
      match step with
      | None -> ()
      | Some (eid, s) ->
          let record = bin_of_string ~read s in
          f ~eid ~record;
          loop true
    in
    loop false)
