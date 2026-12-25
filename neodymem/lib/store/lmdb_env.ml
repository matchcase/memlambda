(* §5.2: LMDB environment.

   M0 skeleton: opens the env with a sufficient max_maps quota to
   accommodate every named sub-DB from the §5.2 table.  Per-DBI
   opening (with typed key/value Conv) is deferred to consumers
   in lib/atms/, lib/ec/, etc. (M1+). *)

let dbi_names = [
  "events";
  "fluent_idx";
  "entity";
  "entity_surface";
  "belief_label";
  "bid_to_mid";
  "mid_to_bid";
  "mid_to_all_bids";
  "assumption_consequents";
  "assumption_consequents_cold";
  "pending_deferred_retracts";
  "embedding";
  "atomic_undo_scratch";
  "nogood";
  "ttl_index";
  "concept_instances";
  "skill_by_sig";
  "episode";
  "audit";
]

type t = {
  env  : Lmdb.Env.t;
  path : string;
}

let default_map_size_gib = 64L

let open_env ~path ~map_size_gib =
  if not (Sys.file_exists path) then Unix.mkdir path 0o700;
  let map_size_bytes =
    Int64.to_int (Int64.mul map_size_gib (Int64.of_int (1024 * 1024 * 1024)))
  in
  (* No `no_subdir` flag: pass a directory and let LMDB create
     `data.mdb`/`lock.mdb` inside.  This matches the §5.2 idx/ layout. *)
  let env = Lmdb.Env.create
    Lmdb.Rw
    ~map_size:map_size_bytes
    ~max_maps:(List.length dbi_names + 8)
    path in
  { env; path }

let env t = t.env
let path t = t.path

let close t = Lmdb.Env.close t.env

(* §19.3 persistent snapshot helper: opens a read-only [Txn.go Ro] for
   the closure's duration so all reads inside [f] see one MVCC version
   of the env regardless of concurrent writes.  The OCaml [lmdb]
   binding does not expose [renew]/[reset] for slot reuse (the
   spec's per-RPC optimization is an LMDB C-API affordance only); we
   pay one fresh-txn cost per [with_read_txn] call.

   Returns [None] iff [Lmdb.Txn.go] returned [None], which only
   happens when the closure called [Txn.abort] (we don't, in practice). *)
let with_read_txn t (f : [`Read] Lmdb.Txn.t -> 'a) : 'a =
  match Lmdb.Txn.go Lmdb.Ro t.env f with
  | Some x -> x
  | None -> failwith "Lmdb_env.with_read_txn: txn aborted"
