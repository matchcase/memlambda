(* I-ENT-3 falsifier (NEODYMEM.md:2246, §11.6).

   Adversarial probe: mint a resolution-assumption via
   [Entity.mint_resolution_assumption]; install a belief whose
   label inner-set contains the minted aid (mirroring the §11.3
   "Existing resolution introduces an ATMS assumption" coupling);
   retract via [Atms.retract_assumption]; assert no live label in
   [atms.belief_label] contains the retracted aid.

   The spec's full "(b) on next holds_now/recall, surface as
   Ambiguous if the resolution had ≥ 2 candidates at resolution
   time" requires retrieval + entity wiring beyond what this
   falsifier exercises directly; the substrate-side load-bearing
   piece is "(a) lose their justification"; verified here. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_entity

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let atms = Atms.create () in
    let entity = Entity.create atms in
    (* Mint a resolution assumption against a mock event_id. *)
    let event_id : Id.event_id = "ev_falsifier_ent3" in
    let aid =
      Entity.mint_resolution_assumption entity ~event_id ~confidence:1.0
    in
    (* Install a belief whose label depends on the resolution aid. *)
    let bid : Id.belief_id = "bid_falsifier_ent3" in
    Atms.set_label atms bid [ Assumption_set.of_list [aid] ];
    let _ = Atms.retract_assumption atms aid
              ~reason:Atms_nogood.EC_user_constraint in
    (* Assert no live belief_label inner-set still contains the
       retracted resolution aid. *)
    Hashtbl.iter (fun bid lab ->
      List.iter (fun (s : Assumption_set.t) ->
        if Assumption_set.mem aid s then
          Alcotest.failf
            "I-ENT-3 violated: retracted resolution aid=%d still in \
             live label inner-set of bid=%s" aid bid) lab)
      atms.belief_label)
