(* §12: top-level Retrieve surface.

   Composition pipeline per §12.4:
     recall(q, k) → expand(budget, ...) → Struct.filter (~pattern: ...)

   M3 ships ANN + Struct only; Spread (§12.3) lands in M4.  expand
   here is the "preliminary expand over struct only" of §20.3 M3:
   for each seed event, find sibling events under the same predicate
   and add them with a decay factor (§12.5 role weight = 0.7 by
   default).  Pinned by I-RET-2 (budget honoured) and I-RET-3
   (composition associativity).

   Each pipeline stage is a pure function from [(belief_id × float) list]
   to [(belief_id × float) list].  Composition is [|>] / function
   composition; associativity is therefore trivially the |>-meaning,
   and I-RET-3 the spec phrasing pinned exactly that. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

module Ann       = Ann
module Embedding = Embedding
module Struct    = Struct_
module Spread    = Spread

(* §12.5: default decay constant for the role edge.  Kept for
   expand_struct (M3 legacy); Spread.default_weights carries the full
   set used by [expand]. *)
let default_role_decay = 0.7

let recall ~(query : string) ~(k : int) ?filter () :
    (Id.belief_id * float) list =
  Ann.recall ~query ~k ?filter ()

(* Instance-scoped recall: queries a specific [Ann.index] (one per
   open substrate) rather than the process-global default. *)
let recall_in (idx : Ann.index) ~(query : string) ~(k : int) ?filter () :
    (Id.belief_id * float) list =
  Ann.recall_in idx ~query ~k ?filter ()

(* M3 expand: for each seed, look up the event under that belief_id,
   then find sibling events under the same predicate (visible under
   ctx focus), and add them at score = seed_score × role_decay.
   Truncated at [budget] visited nodes.

   The output preserves seed scores when seeds are kept.  Visit
   order is deterministic on (seed.score desc, belief_id asc) so
   I-RET-3 sees byte-stable composition results.

   Budget accounting: each [bump] call (seed or sibling) charges one
   unit, including re-bumps of an already-seen bid.  This means the
   visited-count is not the cardinality of the result set; it's
   the work counter.  Document this contract for M4's Spread author.

   Performance: we precompute a per-predicate sibling cache once
   (one pass over ec.events) and consult it per seed, so the cost
   is O(|events| + |seeds|·|siblings_for_seed_pred|) rather than
   the previous O(|seeds|·|events|).  H4 fix from M3 review. *)
let expand_struct ~(ec : Ec.t) ~(ctx : Id.context_id)
                  ~(budget : int) ?(role_decay = default_role_decay)
                  (seeds : (Id.belief_id * float) list) :
    (Id.belief_id * float) list =
  let bid_to_event : (Id.belief_id, Ec.event) Hashtbl.t = Hashtbl.create 64 in
  List.iter (fun e ->
    Hashtbl.replace bid_to_event e.Ec.event_id e
  ) ec.Ec.events;
  (* Precompute predicate → visible-siblings cache, sorted by event_id
     ASC for deterministic expand order.  Computed lazily per
     predicate so we never scan ec.events for predicates the seeds
     don't reach. *)
  let sibling_cache : (string, Ec.event list) Hashtbl.t = Hashtbl.create 16 in
  let siblings_for_pred pred =
    match Hashtbl.find_opt sibling_cache pred with
    | Some xs -> xs
    | None ->
        let xs = Struct.with_predicate ~ec ~predicate:pred ~ctx in
        let xs = List.sort (fun a b ->
          String.compare a.Ec.event_id b.Ec.event_id) xs in
        Hashtbl.replace sibling_cache pred xs;
        xs
  in
  let scores : (Id.belief_id, float) Hashtbl.t = Hashtbl.create 64 in
  let bump bid s =
    let cur = try Hashtbl.find scores bid with Not_found -> neg_infinity in
    if s > cur then Hashtbl.replace scores bid s
  in
  let sorted_seeds =
    List.sort (fun (b1, s1) (b2, s2) ->
      if s2 < s1 then -1
      else if s2 > s1 then 1
      else String.compare b1 b2
    ) seeds
  in
  let visited = ref 0 in
  let stop_visit () = !visited >= budget in
  List.iter (fun (bid, score) ->
    if stop_visit () then ()
    else begin
      bump bid score;
      incr visited;
      if stop_visit () then ()
      else
        match Hashtbl.find_opt bid_to_event bid with
        | None -> ()
        | Some seed_event ->
            let pred = seed_event.Ec.fluent.predicate in
            let siblings = siblings_for_pred pred in
            List.iter (fun (sib : Ec.event) ->
              if stop_visit () then ()
              else if sib.event_id = bid then ()
              else begin
                bump sib.event_id (score *. role_decay);
                incr visited
              end
            ) siblings
    end
  ) sorted_seeds;
  Hashtbl.fold (fun bid s acc -> (bid, s) :: acc) scores []
  |> List.sort (fun (b1, s1) (b2, s2) ->
       if s2 < s1 then -1
       else if s2 > s1 then 1
       else String.compare b1 b2)

(* §12.4 expand stage: spreading-activation expansion of seeds via
   Spread.activate.  This is the canonical M4+ middle stage; the M3
   [expand_struct] variant above remains for callers that explicitly
   want struct-only expansion (no justification chain following).

   [?neighbours] lets a deployer plug in a custom enumerator (e.g.,
   Role-only for §12.6 falsifier reproduction, or a future
   subsumption-aware enumerator once the M9 entity↔concept linkage
   lands).  The default builds [Spread.default_enum] from
   [atms]+[ec]+[ctx]. *)
let expand
    ~(atms : Atms.t)
    ~(ec : Ec.t)
    ~(ctx : Id.context_id)
    ~(budget : int)
    ?(threshold = Spread.default_threshold)
    ?(weights = Spread.default_weights)
    ?(neighbour_cap = Spread.default_neighbour_cap)
    ?neighbours
    (seeds : (Id.belief_id * float) list)
    : (Id.belief_id * float) list =
  let neighbours =
    match neighbours with
    | Some n -> n
    | None   -> Spread.default_enum ~atms ~ec ~ctx
  in
  Spread.activate ~seeds ~budget ~threshold ~weights ~neighbour_cap
    ~neighbours ()

(* Score-preserving filter: keep entries whose belief_id matches the
   predicate.  Used as the third stage in §12.4's pipeline. *)
let filter (pred : Id.belief_id -> bool)
           (xs : (Id.belief_id * float) list) :
    (Id.belief_id * float) list =
  List.filter (fun (b, _) -> pred b) xs
