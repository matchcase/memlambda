(* §5.2: concept_instances LMDB DBI.
     key   : concept_name           (string)
     value : entity_id              (string; multiple per key via Dup)

   Reverse index: given a classified concept, enumerate the entities
   classified under it.  Primary readers: §8 ABox queries, §12.3
   spread retrieval edge enumeration.  Primary writer at M9 is
   `Entity.classify_and_store`; M2 ships only the open + minimal
   put/get surface so the named DBI is "live" per §20.3.

   Cursor enumeration order is implementation-defined; per §12.3
   "LMDB iteration determinism" the caller is responsible for
   re-sorting before any score-based truncation. *)

open Lmdb

type t = {
  map : (string, string, [`Dup | `Uni]) Map.t;
}

let open_existing (env : Lmdb_env.t) : t =
  let map = Map.create Map.Dup
    ~key:Conv.string
    ~value:Conv.string
    ~name:"concept_instances"
    (Lmdb_env.env env)
  in
  { map }

let put (t : t) ~(concept : string) ~(entity_id : string) : unit =
  Map.add t.map concept entity_id

let entities_of_concept
    ?(txn : [> `Read ] Lmdb.Txn.t option)
    (t : t) (concept : string) : string list =
  Cursor.go ?txn Ro t.map (fun cursor ->
    try
      let _, vs = Cursor.seek_all cursor concept in
      Array.to_list vs
    with Not_found -> [])
