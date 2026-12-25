(* §5.2 + §11.2: entity_surface LMDB DBI.

     key   : surface (string; lowercased before insert per §11.2)
     value : entity_id (string; multiple per key via [Map.Dup])

   Secondary surface→entity_id index.  M9's [Entity.candidates_for]
   does an exact-surface lookup; the Dup'd value list represents the
   set of entities sharing that surface form.  M10 follow-on adds an
   ANN over description embeddings (§11.1.1 step 1 vector channel);
   this DBI remains the deterministic exact-match channel.

   Ordering note (§12.3): LMDB's internal value order under Dup is
   implementation-defined.  Callers that rely on a specific order
   (e.g., score-based truncation) re-sort downstream. *)

open Lmdb

type t = {
  map : (string, string, [`Dup | `Uni]) Map.t;
}

let open_existing (env : Neodymem_store.Lmdb_env.t) : t =
  let map = Map.create Map.Dup
    ~key:Conv.string
    ~value:Conv.string
    ~name:"entity_surface"
    (Neodymem_store.Lmdb_env.env env)
  in
  { map }

let add (t : t) ~surface ~eid =
  Map.add t.map surface eid

let entities_of_surface
    ?(txn : [> `Read ] Lmdb.Txn.t option)
    (t : t) (surface : string) : string list =
  Cursor.go ?txn Ro t.map (fun cursor ->
    try
      let _, vs = Cursor.seek_all cursor surface in
      Array.to_list vs
    with Not_found -> [])
