(* §7.2.1: nogood records.  A nogood is a set of assumptions whose
   conjunction has been refuted.  M1 keeps the registry in-memory; the
   LMDB-backed persistence (the [nogood] DBI per §5.2) lands when the
   store layer's append/replay paths are wired in M2.

   Hash bucketing (§7.2.1) is implemented but the in-RAM table maps
   the canonical 16-byte BLAKE2b-128 hash to a *list* of records so
   that any deliberate hash collision would surface multiple records
   at the same hash key; [is_inconsistent] then verifies value-equality
   on the canonical-list form (I-ATMS-5-COLL). *)

open Neodymem_core

type external_constraint_kind =
  | EC_user_constraint
  | EC_schema_constraint
  | EC_defaults_constraint
[@@deriving sexp]

type nogood_reason =
  | User_retract of Id.belief_id
  | Frame_contradiction of {
      fluent : string;
      init   : Id.event_id;
      term   : Id.event_id;
    }
  | External_constraint of external_constraint_kind
[@@deriving sexp]

type t = {
  assumptions : Assumption_set.t;
  reason      : nogood_reason;
  at          : Time.t;
}

(* Hash → list of records.  is_inconsistent verifies value-equality
   on the canonical bitset form to defeat hash aliasing. *)
type registry = {
  by_hash : (string, t list) Hashtbl.t;
  mutable all_recs : t list;  (* in insertion order; queried by replay/debug *)
}

let create () = {
  by_hash = Hashtbl.create 64;
  all_recs = [];
}

let record reg (rec_ : t) =
  let h = Assumption_set.canonical_hash rec_.assumptions in
  let prev = try Hashtbl.find reg.by_hash h with Not_found -> [] in
  (* Idempotent on canonical-equal recordings. *)
  let already_present =
    List.exists (fun r -> Assumption_set.equal r.assumptions rec_.assumptions) prev
  in
  if not already_present then begin
    Hashtbl.replace reg.by_hash h (rec_ :: prev);
    reg.all_recs <- rec_ :: reg.all_recs
  end

(* Is the candidate set [s] a superset of any recorded nogood?

   M1 implementation: linear scan over [all_recs] with subset check.
   The §7.2.1 hash bucketing is structurally present (records are
   indexed by canonical hash), but the consistency check must scan
   every recorded nogood because [s] can be a superset of a nogood
   whose hash bucket is keyed differently; hash equality is required
   only for nogood *equality*, not for superset checks.  This is O(|all|);
   M2 will add a more efficient containment index. *)
let is_inconsistent reg (s : Assumption_set.t) : bool =
  List.exists
    (fun r -> Assumption_set.subset r.assumptions s)
    reg.all_recs

(* Earliest matching nogood by Time.compare (ascending); the
   canonical match per §7.2.1 when multiple supersets are recorded. *)
let earliest_match reg (s : Assumption_set.t) : t option =
  List.fold_left
    (fun acc r ->
       if Assumption_set.subset r.assumptions s then
         match acc with
         | None -> Some r
         | Some prev when Time.compare r.at prev.at < 0 -> Some r
         | _ -> acc
       else acc)
    None reg.all_recs

let all reg = List.rev reg.all_recs   (* return in insertion order *)
