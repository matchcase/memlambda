(* §12.2: Structural projection.

   Subgraph match on the EC event store.  At M3 we work over
   Ec.event records (predicate + args + ctx + label) directly;
   richer Neo_d-typed patterns with A_var binding land at M9 with
   the extraction pipeline.

   "Matching" at M3 means:
   - matches:        exact predicate + args equality.
   - with_predicate: any event whose predicate equals the query.

   ctx focus filtering is delegated to Ec's [label_filter_for],
   matching the §6.3 semantics. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

let visible (atms : Atms.t) (ctx : Id.context_id) (e : Ec.event) : bool =
  let filter = Atms.label_filter_for atms ctx in
  filter e.label

(* Ec.t fields are public (no .mli); we read [events] and [atms]
   directly.  M5+ may swap to a getter when Ec gains an opaque .mli. *)
let all_events (ec : Ec.t) : Ec.event list = ec.Ec.events

let matches ~(ec : Ec.t) ~(pattern : Fluent_pattern.t)
            ~(ctx : Id.context_id) : Ec.event list =
  let h = Fluent_pattern.canonical_hash pattern in
  List.filter
    (fun (e : Ec.event) ->
       Fluent_pattern.canonical_hash e.fluent = h
       && visible ec.atms ctx e)
    (all_events ec)

(* Predicate match is case-folded per §6.2 [canonicalize] (lowercase
   predicate, sort args); the same convention [matches] inherits via
   [canonical_hash].  Keeping with_predicate aligned avoids the case
   where matches/with_predicate disagree on the same fluent. *)
let with_predicate ~(ec : Ec.t) ~(predicate : string)
                   ~(ctx : Id.context_id) : Ec.event list =
  let pred_lc = String.lowercase_ascii predicate in
  List.filter
    (fun (e : Ec.event) ->
       String.lowercase_ascii e.fluent.predicate = pred_lc
       && visible ec.atms ctx e)
    (all_events ec)

(* belief_id is event_id at M3 (M5+ formalizes Belief separately). *)
let supports_query ~(ec : Ec.t) ~(pattern : Fluent_pattern.t)
                   ~(ctx : Id.context_id) : Id.belief_id list =
  matches ~ec ~pattern ~ctx
  |> List.map (fun (e : Ec.event) -> e.event_id)
