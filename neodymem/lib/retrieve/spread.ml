(* §12.3: Spread.activate: spreading-activation graph walk.

   This is *not* a top-level retrieval mode (that role belongs to
   Api.expand); Spread.activate is the operator the composition
   pipeline calls between recall and filter.  Per §12.4:

     recall(q, k) ▷ Spread.activate ▷ Struct.filter

   Algorithm (§12.3, transcribed):

     activation := empty
     worklist := max-heap on activation
     visited  := empty
     for each seed s: heap_push (s, 1.0)
     while worklist not empty and visited.count < budget:
       (b, a) := heap_pop_max
       if a < threshold: continue
       if b in visited: continue
       visited.add b
       for each (e_kind, b') in neighbours(b) sorted, capped at neighbour_cap:
         a' := a × weight_of(e_kind)
         if a' >= threshold and activation[b'] < a':
           activation[b'] := a'
           heap_push (b', a')
     return activation as sorted list (score desc, bid asc)

   M4 deviations from the §12.3 implementation note (documented for
   M11.6 hardening):

   1. The §19.2-mandated Bigarray.Int_array max-heap is replaced
      here by a plain sorted-list priority queue.  At ≤1000 nodes
      the algorithmic shape is equivalent; the Bigarray form is a
      GC-pause floor, not a correctness invariant.  Migration path
      is a single-file swap of the [PQ] module below.

   2. Subsumption and temporal edges are stubbed in the default
      enumerator; subsumption needs the M9 entity↔concept linkage
      (§10.4.1) and temporal needs Δt scoring against a query-time
      anchor that the M4 substrate doesn't yet expose.  The
      [edge_kind] type carries them so I-RET-1's monotonicity proof
      generalises and so M9 can populate them without touching this
      file.

   The injectable [?neighbours] argument lets I-RET-1's test pass a
   synthetic graph independent of substrate state; the default
   enumerator queries the live ATMS + EC for justification + role
   edges. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

type edge_kind =
  | Subsumption
  | Justification
  | Temporal of float                  (* Δt in seconds *)
  | Role

type edge_weights = {
  subsumption   : float;
  justification : float;
  temporal      : float -> float;      (* Δt → exp(-λ·Δt) *)
  role          : float;
}

(* §12.5 default constants. *)
let default_weights : edge_weights = {
  subsumption   = 0.9;
  justification = 0.95;
  temporal      = (fun dt -> exp (-. dt /. (24.0 *. 3600.0)));
  role          = 0.7;
}

let weight_of (w : edge_weights) (k : edge_kind) : float =
  match k with
  | Subsumption    -> w.subsumption
  | Justification  -> w.justification
  | Temporal dt    -> w.temporal dt
  | Role           -> w.role

(* ---------- priority queue (max-heap shim) ----------

   A sorted list keyed on (score desc, bid asc).  push is O(n);
   pop_max is O(1).  This is the perf footgun the §19.2-mandated
   Bigarray.Int_array max-heap is meant to fix; until that lands,
   total Spread.activate work is O(N²·F) where N is the activation
   set size and F is per-node fanout.  At M4-scale Spread is
   targeting (N ≤ 256, F ≤ 64), this is sub-millisecond.  Beyond
   ~1k activated nodes (or once the §19.2 GC-pause floor matters)
   swap the [PQ] module for the Bigarray heap; the activate loop is
   PQ-agnostic. *)
module PQ : sig
  type t
  val empty : t
  val push  : t -> Id.belief_id -> float -> t
  val pop_max : t -> ((Id.belief_id * float) * t) option
  val size  : t -> int
end = struct
  type t = (Id.belief_id * float) list

  let empty = []

  let cmp (b1, s1) (b2, s2) =
    if s2 < s1 then -1
    else if s2 > s1 then 1
    else String.compare b1 b2

  let push (xs : t) bid score : t =
    let rec ins acc = function
      | []     -> List.rev_append acc [(bid, score)]
      | x :: r ->
          if cmp (bid, score) x <= 0
          then List.rev_append acc ((bid, score) :: x :: r)
          else ins (x :: acc) r
    in
    ins [] xs

  let pop_max = function
    | []     -> None
    | x :: r -> Some (x, r)

  let size = List.length
end

(* ---------- neighbour enumerators ---------- *)

type neighbour_enum = Id.belief_id -> (edge_kind * Id.belief_id) list

(* Default: justification edges from shared-aid co-derivation, role
   edges from shared-predicate.

   Justification source (B1 fix from M4 review):
     [Atms.label_of] reads from [Atms.belief_label], which in the
     M3/M4 substrate is only populated by [Atms.set_label] /
     [Atms.derive]; paths the current [Ec.append] doesn't go
     through.  So events in the EC carry their assumption label
     inline in [Ec.event.label] but it never lands in the ATMS-side
     belief_label table, and the previous default_enum's
     [Atms.label_of bid → consequents] path returned empty for every
     event.  We now build the inverted aid→event_id index off
     [Ec.event.label] directly.  When M9 wires belief promotion
     (Ec.append → Atms.set_label sync) this can collapse back to
     consulting the ATMS reverse-index.

   - Justification: for each aid in [bid]'s event label, every other
     event whose label also contains that aid is a justification-
     neighbour (symmetric; the spec algorithm doesn't require
     directionality).
   - Role: every other event sharing the same predicate under the
     query ctx is a role-neighbour.

   Output is sorted by (edge_kind_rank ASC, target_belief_id ASC)
   for I-RET-5 byte-stability before any neighbour_cap truncation;
   when the same target appears under multiple edge kinds we keep
   the lowest-rank (i.e., Subsumption < Justification < Temporal <
   Role precedence). *)
let edge_kind_rank = function
  | Subsumption    -> 0
  | Justification  -> 1
  | Temporal _     -> 2
  | Role           -> 3

let edge_cmp (k1, b1) (k2, b2) =
  let r = compare (edge_kind_rank k1) (edge_kind_rank k2) in
  if r <> 0 then r else String.compare b1 b2

(* Aids appearing in any inner set of [label]. *)
let aids_of_label (lab : Atms.label) : Atms.assumption_id list =
  List.fold_left (fun a s ->
    List.fold_left (fun a x -> x :: a) a (Assumption_set.to_list s)
  ) [] lab
  |> List.sort_uniq compare

let default_enum ~atms:_ ~(ec : Ec.t) ~(ctx : Id.context_id)
    : neighbour_enum =
  let bid_to_event : (Id.belief_id, Ec.event) Hashtbl.t = Hashtbl.create 64 in
  (* aid → bids whose Ec.event.label contains that aid in some inner set. *)
  let aid_to_bids : (Atms.assumption_id, Id.belief_id list) Hashtbl.t =
    Hashtbl.create 64
  in
  List.iter (fun (e : Ec.event) ->
    Hashtbl.replace bid_to_event e.event_id e;
    let aids = aids_of_label e.label in
    List.iter (fun aid ->
      let prev = try Hashtbl.find aid_to_bids aid with Not_found -> [] in
      Hashtbl.replace aid_to_bids aid (e.event_id :: prev)
    ) aids
  ) ec.Ec.events;
  fun bid ->
    (* Single-pass build: emit (kind, target) pairs, then dedup
       keeping the lowest-rank kind per target.  Self-loops filtered
       at insertion. *)
    let by_target : (Id.belief_id, edge_kind) Hashtbl.t = Hashtbl.create 16 in
    let add k b' =
      if b' <> bid then
        match Hashtbl.find_opt by_target b' with
        | None -> Hashtbl.add by_target b' k
        | Some k0 ->
            if edge_kind_rank k < edge_kind_rank k0
            then Hashtbl.replace by_target b' k
    in
    (match Hashtbl.find_opt bid_to_event bid with
     | None -> ()
     | Some e ->
         (* Justification edges: any other event sharing an aid. *)
         List.iter (fun aid ->
           let bids =
             try Hashtbl.find aid_to_bids aid with Not_found -> []
           in
           List.iter (fun b' -> add Justification b') bids
         ) (aids_of_label e.label);
         (* Role edges: same predicate, ctx-focus visible. *)
         let siblings =
           Struct_.with_predicate ~ec
             ~predicate:e.Ec.fluent.predicate
             ~ctx
         in
         List.iter (fun (s : Ec.event) -> add Role s.Ec.event_id) siblings);
    Hashtbl.fold (fun b' k acc -> (k, b') :: acc) by_target []
    |> List.sort edge_cmp

(* ---------- activate ---------- *)

let default_threshold = 0.1
let default_neighbour_cap = 64

(* Seed semantics: divergences from the §12.3 literal pseudocode,
   chosen for §12.4 composition (recall ▷ expand ▷ filter):

   1. Seeds carry their incoming scores (from recall) instead of the
      spec's flat 1.0.  This preserves recall's ranking through
      expansion, which I-RET-3 composition associativity depends on.

   2. Seeds always enter [activation] up front, so they appear in
      the result regardless of whether anything reaches them as a
      neighbour.  §12.3's literal algorithm only puts neighbours of
      expanded nodes into [activation]; we deviate because users
      invariably want their seeds back in the output.

   3. There is no seed pre-filter on threshold.  A seed with score
      below threshold is pushed onto the heap and bumped into
      [activation], but the loop's threshold-at-pop check prevents
      it from expanding (so it appears in the result with its low
      score, but doesn't propagate).  This keeps "what came in" and
      "what went out" auditable. *)
type stats = { visited_count : int }

let activate_internal
    ~(seeds : (Id.belief_id * float) list)
    ~(budget : int)
    ?(threshold = default_threshold)
    ?(weights = default_weights)
    ?(neighbour_cap = default_neighbour_cap)
    ~(neighbours : neighbour_enum)
    ()
    : (Id.belief_id * float) list * stats =
  let neighbour_cap = max 0 neighbour_cap in
  let budget = max 0 budget in
  let activation : (Id.belief_id, float) Hashtbl.t = Hashtbl.create 64 in
  let visited : (Id.belief_id, unit) Hashtbl.t = Hashtbl.create 64 in
  let worklist = ref PQ.empty in
  let bump_act bid s =
    let cur = try Hashtbl.find activation bid with Not_found -> neg_infinity in
    if s > cur then Hashtbl.replace activation bid s
  in
  (* Seed: bump into activation and push onto PQ.  No threshold
     pre-filter; the loop handles below-threshold pop-time skipping. *)
  List.iter (fun (bid, score) ->
    bump_act bid score;
    worklist := PQ.push !worklist bid score
  ) seeds;
  let rec loop () =
    if Hashtbl.length visited >= budget then ()
    else match PQ.pop_max !worklist with
    | None -> ()
    | Some ((b, a), rest) ->
        worklist := rest;
        if a < threshold then loop ()
        else if Hashtbl.mem visited b then loop ()
        else begin
          Hashtbl.add visited b ();
          let nbrs = neighbours b in
          let nbrs = List.sort edge_cmp nbrs in
          let nbrs =
            let rec take n = function
              | _ when n <= 0 -> []
              | [] -> []
              | x :: r -> x :: take (n - 1) r
            in
            take neighbour_cap nbrs
          in
          List.iter (fun (k, b') ->
            let a' = a *. weight_of weights k in
            if a' >= threshold then begin
              let cur =
                try Hashtbl.find activation b' with Not_found -> neg_infinity
              in
              if a' > cur then begin
                Hashtbl.replace activation b' a';
                worklist := PQ.push !worklist b' a'
              end
            end
          ) nbrs;
          loop ()
        end
  in
  loop ();
  let result =
    Hashtbl.fold (fun bid s acc -> (bid, s) :: acc) activation []
    |> List.sort (fun (b1, s1) (b2, s2) ->
         if s2 < s1 then -1
         else if s2 > s1 then 1
         else String.compare b1 b2)
  in
  result, { visited_count = Hashtbl.length visited }

let activate
    ~(seeds : (Id.belief_id * float) list)
    ~(budget : int)
    ?(threshold = default_threshold)
    ?(weights = default_weights)
    ?(neighbour_cap = default_neighbour_cap)
    ~(neighbours : neighbour_enum)
    ()
    : (Id.belief_id * float) list =
  let result, _stats =
    activate_internal ~seeds ~budget ~threshold ~weights
      ~neighbour_cap ~neighbours ()
  in
  result

(* §17.5: [activate_with_stats] (I-RET-2 falsifier accessor) extracted
   to [Spread_testing] in neodymem.retrieve_testing (M11.7 slice 2b). *)
