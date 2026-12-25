(* §7.5 / I-ATMS-7: assumption_consequents reverse-index, hot/cold split.

   The reverse index `aid -> bid list` grows unboundedly with substrate
   age regardless of label demotion, because retract is the only
   mechanism that removes entries and most aids are never retracted.
   The pre-M5-cold-tier design held the entire map in OCaml heap; one
   popular entity referenced by 100k beliefs makes one entry of ~1.6 MB,
   1000 such entities = 1.6 GiB of `bid list` values alone.

   This module wraps the index in a hot/cold split:

     - Hot:   in-RAM Hashtbl, authoritative for currently-loaded entries.
     - Cold:  pluggable backend (None in the no-cold-backend default).
              The substrate-side LMDB DBI lives behind this trait;
              tests install an in-memory shim.

   Eviction policy is byte-budget LRU: when [hot_bytes > max_bytes] and
   [max_bytes > 0], the entry with the lowest [lru_seq] is migrated to
   cold (via [backend.put]) and dropped from hot.  [max_bytes = 0]
   disables eviction entirely (the v0 / no-cold-backend mode).

   Read path: [find_opt] checks hot first; on miss, consults cold; on
   cold hit, promotes back into hot (and re-runs eviction if the
   promotion overflowed the budget).  Writes are hot-authoritative;
   [replace] overwrites the hot entry and invalidates any stale cold
   copy via [backend.delete] so cold can never lag and serve a wrong
   answer.

   Pinned by I-ATMS-7: [find_opt aid] returns the same value regardless
   of whether [aid] is hot or has been spilled to cold and re-read. *)

open Neodymem_core

type aid = Atms_types.assumption_id
type bid = Id.belief_id

(* The cold tier is plugged in via a thin function-record so the
   substrate can supply an LMDB-backed implementation without this
   module depending on lmdb, and tests can supply a Hashtbl shim. *)
type backend = {
  put    : aid -> bid list -> unit;
  get    : aid -> bid list option;
  delete : aid -> unit;
}

type entry = {
  mutable bids    : bid list;
  mutable bytes   : int;
  mutable lru_seq : int;
}

type t = {
  hot              : (aid, entry) Hashtbl.t;
  mutable cold     : backend option;
  mutable max_bytes: int;
  mutable hot_bytes: int;
  mutable lru_clock: int;

  (* Counters so a falsifier (and future metrics) can verify which
     branch served a query. *)
  mutable hot_hits : int;
  mutable cold_hits: int;
  mutable evictions: int;
}

(* {1 Sizing.}

   [bid] is [Id.t = string]; ULID strings are 26 chars + a 16-byte OCaml
   header, padded to 8 bytes = 48 bytes.  Each cons cell is 24 bytes
   (header + car + cdr).  [entry] record header + three fields ~= 32
   bytes.  These are intentionally over-estimates: false-positive
   eviction (over-counting) is harmless; false-negative eviction (under-
   counting) lets the cap drift past [max_bytes] under pressure, which
   is exactly the failure mode I-ATMS-7 must prevent. *)
let bid_bytes (b : bid) = 48 + ((String.length b + 7) / 8) * 8 - 24
let cons_bytes = 24
let entry_overhead = 32

let approx_bytes_of_bids bids =
  entry_overhead +
  List.fold_left (fun acc b -> acc + cons_bytes + bid_bytes b) 0 bids

(* {1 Construction & configuration.} *)

let create ?(max_bytes = 0) () : t =
  { hot       = Hashtbl.create 256;
    cold      = None;
    max_bytes;
    hot_bytes = 0;
    lru_clock = 0;
    hot_hits  = 0;
    cold_hits = 0;
    evictions = 0; }

let set_cold_backend t b = t.cold <- Some b
let clear_cold_backend t = t.cold <- None
let set_max_bytes t n = t.max_bytes <- n

let bump_clock t =
  t.lru_clock <- t.lru_clock + 1; t.lru_clock

(* {1 Eviction.}

   Linear scan of the hot table to find the lowest [lru_seq] entry.
   O(N) per eviction is fine for the M5 budget (typical cap of 256 MiB
   over 24 KiB entries = ~10 K hot entries); a heap-based LRU would
   reduce to O(log N) and is a M2.5 follow-up.

   Migration is push-on-evict: the evicted [bids] are written to cold
   via [backend.put] before the hot row is dropped, so [find_opt] can
   still serve the entry.  When no cold backend is installed, evicted
   entries are simply lost; callers running in that mode must either
   keep [max_bytes = 0] (no eviction) or accept the data loss; the
   substrate path always installs a backend before raising the cap. *)
let evict_one t =
  if Hashtbl.length t.hot = 0 then ()
  else begin
    let oldest = ref None in
    Hashtbl.iter (fun aid e ->
      match !oldest with
      | None -> oldest := Some (aid, e)
      | Some (_, eb) ->
          if e.lru_seq < eb.lru_seq then oldest := Some (aid, e)
    ) t.hot;
    match !oldest with
    | None -> ()
    | Some (aid, e) ->
        (match t.cold with
         | Some b -> b.put aid e.bids
         | None -> ());
        Hashtbl.remove t.hot aid;
        t.hot_bytes <- t.hot_bytes - e.bytes;
        t.evictions <- t.evictions + 1
  end

let rec maybe_evict t =
  if t.max_bytes > 0
     && t.hot_bytes > t.max_bytes
     && Hashtbl.length t.hot > 0
  then begin
    evict_one t;
    maybe_evict t
  end

(* {1 Cold-tier promotion on read.}

   On a hot miss + cold hit, the entry is promoted back to hot and the
   stale cold copy is removed: at most one tier holds a given aid at a
   time.  Promotion bumps [hot_bytes] and may re-trigger eviction if
   the promoted entry pushes us back over budget. *)
let promote_from_cold t aid : entry option =
  match t.cold with
  | None -> None
  | Some b ->
      match b.get aid with
      | None -> None
      | Some bids ->
          b.delete aid;
          let bytes = approx_bytes_of_bids bids in
          let e = { bids; bytes; lru_seq = bump_clock t } in
          Hashtbl.add t.hot aid e;
          t.hot_bytes <- t.hot_bytes + bytes;
          maybe_evict t;
          Some e

(* {1 Read API.} *)

let find_opt t aid : bid list option =
  match Hashtbl.find_opt t.hot aid with
  | Some e ->
      e.lru_seq <- bump_clock t;
      t.hot_hits <- t.hot_hits + 1;
      Some e.bids
  | None ->
      match promote_from_cold t aid with
      | None -> None
      | Some e ->
          t.cold_hits <- t.cold_hits + 1;
          Some e.bids

let mem t aid = find_opt t aid <> None

(* {1 Write API.}

   [replace] is the substrate-facing write: it overwrites the current
   value at [aid] (matching the prior [Hashtbl.replace] contract).
   Cold is invalidated unconditionally on write so it cannot serve a
   stale copy after the next eviction cycle. *)

let replace t aid bids =
  let new_bytes = approx_bytes_of_bids bids in
  (match Hashtbl.find_opt t.hot aid with
   | Some e -> t.hot_bytes <- t.hot_bytes - e.bytes
   | None -> ());
  let e = { bids; bytes = new_bytes; lru_seq = bump_clock t } in
  Hashtbl.replace t.hot aid e;
  t.hot_bytes <- t.hot_bytes + new_bytes;
  (match t.cold with
   | Some b -> b.delete aid
   | None -> ());
  maybe_evict t

let remove t aid =
  (match Hashtbl.find_opt t.hot aid with
   | Some e ->
       t.hot_bytes <- t.hot_bytes - e.bytes;
       Hashtbl.remove t.hot aid
   | None -> ());
  (match t.cold with
   | Some b -> b.delete aid
   | None -> ())

(* {1 Diagnostics.} *)

let hot_size t = Hashtbl.length t.hot
let hot_bytes t = t.hot_bytes
let stats t = (t.hot_hits, t.cold_hits, t.evictions)
