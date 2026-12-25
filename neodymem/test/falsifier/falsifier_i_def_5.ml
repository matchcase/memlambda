(* I-DEF-5 falsifier (NEODYMEM.md:2044, §9.6).

   Adversarial probe: register a default; fork a hypothetical world
   then demote it manually (set its [live] flag false); attempt to
   fire the default in the demoted ctx; expect [Error F_ctx_demoted]
   AND assert atms state byte-equal pre/post (no aid minted, no
   belief_label entry added, no Ec event appended).

   M5's [fire] body is structurally atomic at the demoted-ctx
   pre-flight: it must short-circuit before any of [add_assumption],
   [set_label], [Ec.append] runs.  A regression that minted the aid
   first (then noticed the demoted ctx) would orphan an aid in the
   table; exactly the silent-leak failure mode the spec warns
   about.

   Detection signal: fire returns Ok / a wrong error, OR atms's
   next_aid / belief_label / ec.events advance past their pre-fire
   counts. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_defaults

let pat (p : string) : Fluent_pattern.t = {
  Fluent_pattern.predicate = p; args = [];
}

let mk_def () : Defaults.def = {
  def_id        = "did_falsifier_def5";
  name          = "falsifier-def5";
  prereq        = Defaults.Q_holds (pat "p_pre");
  justification = Defaults.Q_holds (pat "p_just");
  consequent    = { fluent = pat "p_csq";
                    kind = Defaults.K_init;
                    value = Some (Ec.V_bool true); };
  scope         = Defaults.S_global;
  parameters    = [];
}

let count_events (ec : Ec.t) : int = List.length ec.events
let count_belief_labels (atms : Atms.t) : int =
  Hashtbl.length atms.belief_label

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let atms = Atms.create () in
    let ec = Ec.create atms in
    let reg = Defaults.create () in
    let d = mk_def () in
    Defaults.register reg d;
    (* Fork a hypothetical world to get a non-Real ctx, then demote it. *)
    let cid = Atms.fork_focus atms ~add:[] in
    (match Atms.world_of_cid atms cid with
     | None -> Alcotest.fail "I-DEF-5: fork_focus produced dangling cid"
     | Some w -> w.live <- false);
    if Atms.world_is_live atms cid then
      Alcotest.fail "I-DEF-5 setup error: ctx still live after manual demotion";
    (* Snapshot pre-fire counters. *)
    let pre_aid = atms.next_aid in
    let pre_bls = count_belief_labels atms in
    let pre_evs = count_events ec in
    (* Attempt fire on demoted ctx. *)
    (match Defaults.fire reg d
             ~atms ~ec ~ctx_kind:`Hypothetical ~ctx_id:cid
     with
     | Error Defaults.F_ctx_demoted -> ()  (* healthy *)
     | Error other ->
         let label = match other with
           | Defaults.F_prereq_unmet -> "F_prereq_unmet"
           | Defaults.F_justification_inconsistent -> "F_justification_inconsistent"
           | Defaults.F_belief_cap -> "F_belief_cap"
           | Defaults.F_atms_memory_exhausted -> "F_atms_memory_exhausted"
           | Defaults.F_episode_not_open -> "F_episode_not_open"
           | Defaults.F_entity_brand_changed -> "F_entity_brand_changed"
           | Defaults.F_candidate_cap -> "F_candidate_cap"
           | Defaults.F_nogood -> "F_nogood"
           | Defaults.F_atomic_rollback _ -> "F_atomic_rollback"
           | Defaults.F_ctx_demoted -> "F_ctx_demoted"
         in
         Alcotest.failf
           "I-DEF-5 violated: fire on demoted ctx returned %s; expected F_ctx_demoted"
           label
     | Ok _ ->
         Alcotest.fail
           "I-DEF-5 violated: fire on demoted ctx returned Ok");
    (* Verify post-fire state byte-equal: no aid minted, no belief_label
       added, no Ec event appended. *)
    if atms.next_aid <> pre_aid then
      Alcotest.failf
        "I-DEF-5 violated: next_aid advanced %d → %d on demoted-ctx fire"
        pre_aid atms.next_aid;
    if count_belief_labels atms <> pre_bls then
      Alcotest.failf
        "I-DEF-5 violated: belief_label count grew %d → %d on demoted-ctx fire"
        pre_bls (count_belief_labels atms);
    if count_events ec <> pre_evs then
      Alcotest.failf
        "I-DEF-5 violated: ec.events grew %d → %d on demoted-ctx fire"
        pre_evs (count_events ec))
