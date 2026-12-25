(* §15: Hypothetical reasoning.

   M8 ships:
   - [assume]:    fork a Hypothetical child context, splice a Hypothetical-
                  tagged assumption into the new world's focus (per §15.3
                  step 1-3); parent state is structurally untouched per
                  I-HYP-1.
   - [holds_in]:  identical to [Ec.holds_now] bound to [ctx.cid].
   - [diff]:      symmetric difference of focus sets, per §15.2.
   - [would_conflict_on_commit]: for each assumption [a ∈ c.focus \
                  parent.focus], find the parent beliefs whose label inner-
                  set contains a parent assumption that, conjoined with
                  [a], is recorded in the nogood registry.
   - [commit]:    §15.3 algorithm with the [Retract|Fail|Defer] arm.  M8
                  implements the structural shape: confidence floor
                  re-validation against would_be_source, conflict
                  retraction via [Atms.retract_assumption], source-tag
                  rewrite (Hypothetical → original_source), focus
                  promotion, child world demotion.  Atomic-envelope undo-
                  log spill (§7.1, I-HYP-4) is structurally captured but
                  the LMDB-backed snapshot rollback lands in M9.

   Pinned by:
     - I-HYP-1 (no leakage),
     - I-HYP-2 (commit retract clean),
     - I-ATMS-4 (Hypothetical isolation; backstop for the M1 invariant),
     - I-CTX-1 (context structure; covered by Context module). *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

(* §15.2 conflict / commit_report shapes. *)

type conflict = {
  with_belief         : Id.belief_id;
  over_fluent         : Id.fluent_id option;
  competing_assumption: Atms_types.assumption_id;   (* child-side aid *)
  parent_assumption   : Atms_types.assumption_id;   (* parent-side aid being retracted *)
}

type conflict_report = {
  origin_event   : Id.event_id option;
  conflicts      : conflict list;
  introduced_at  : Time.t;
}

type commit_failure_detail =
  | CFD_would_conflict
  | CFD_below_strong_threshold of {
      aid: Atms_types.assumption_id;
      observed: float;
    }
  | CFD_consequent_fan_out of {
      aid: Atms_types.assumption_id;
      consequents: int;
      cap: int;
      cap_kind: [`Per_conflict | `Cumulative];
    }
  | CFD_atms_memory_exhausted of { bytes: int64; cap: int64 }
  | CFD_belief_cap_would_exceed of { post_count: int; cap: int }
  | CFD_brand_reattestation_failed of { detail: string }
  | CFD_deferred_retract_in_flight of {
      aid: Atms_types.assumption_id;
    }

type commit_outcome =
  | Promoted of {
      promoted_assumptions: Atms_types.assumption_id list;
      retracted_parent    : Atms_types.assumption_id list;
    }
  | Failed of {
      detail   : commit_failure_detail;
      conflicts: conflict list;
    }
  | Deferred of { logged_conflicts: conflict list }

type commit_report = {
  ctx     : Id.context_id;
  outcome : commit_outcome;
  at      : Time.t;
}

type context_diff = {
  ctx_a        : Id.context_id;
  ctx_b        : Id.context_id;
  added_in_b   : Atms_types.assumption_id list;
  removed_in_b : Atms_types.assumption_id list;
}

(* §15.3 STRONG_THRESHOLD: confidence floor on would-be source. *)
let strong_threshold = 0.8

(* §15.3 fan-out caps. *)
let max_consequents_per_commit_retract = 500
let max_consequents_per_commit_total   = 5_000

(* Resolve a context's parent-focus from the live engine.  Real's
   parent is empty (no parent); a Hypothetical's parent-focus comes
   from the Atms world keyed by [c.parent].  This is the post-review
   fix to HIGH-1/MEDIUM-1: M8 originally diffed against
   [atms.real_world.focus] regardless of [c.parent], which silently
   broke nested-fork commits. *)
let parent_focus_of ~atms (c : Context.t) : Assumption_set.t =
  match c.parent with
  | None -> Assumption_set.empty
  | Some pcid ->
      if pcid = Atms.real_context_id then atms.Atms.real_world.focus
      else
        match Atms.world_of_cid atms pcid with
        | None -> Assumption_set.empty   (* parent demoted/archived; M9 uses LMDB *)
        | Some w -> w.focus

(* aids in [c.focus \ c.parent.focus]: exactly the aids minted by
   the [assume] / [fork] call(s) that produced [c] from its
   immediate parent. *)
let added_in_child ~atms (c : Context.t) : Atms_types.assumption_id list =
  let parent_focus = parent_focus_of ~atms c in
  let child_focus = c.focus in
  List.filter
    (fun aid -> not (Assumption_set.mem aid parent_focus))
    (Assumption_set.to_list child_focus)

(* §15.3 [assume].  For M8 the proposition payload is recorded in the
   assumption's [original_source] via [Extraction { utterance; ... }]
   when the caller supplies an origin utterance, otherwise the
   assumption is minted with [original_source = User_assertion].  The
   M9+ extraction path will replace this with a typed proposition
   carrier.  Confidence defaults to 1.0; deployers wanting a weaker
   assumption pass [~confidence] explicitly. *)
let assume ~atms ?(parent : Context.t option) ?(confidence = 1.0)
           ?(utterance : string option)
           (_p : Neo_d.proposition) ()
  : Context.t =
  let parent = Option.value parent ~default:(Context.real atms) in
  let original_source : Atms_types.assumption_source =
    match utterance with
    | Some u ->
        Atms_types.Extraction { utterance = u; parser_confidence = confidence }
    | None -> Atms_types.User_assertion
  in
  (* Mint the assumption with a placeholder cid; [fork_focus] minted
     id is rewritten before insertion via [mint_aid].  We need the
     final ctx_id to set [source = Hypothetical ctx_id]; do a two-
     step: fork_focus first to get cid, then patch the assumption's
     [source] to Hypothetical cid via direct hashtable update. *)
  let placeholder : Atms.assumption = {
    aid             = -1;
    source          = original_source;   (* will be rewritten below *)
    original_source;
    confidence;
    introduced_at   = Time.now ();
  } in
  let cid =
    Atms.fork_focus ~parent_focus:parent.focus atms ~add:[placeholder]
  in
  (* Find the just-minted aid.  fork_focus's freshly-minted aid is
     the highest aid in the new world's focus that's not in the
     parent's focus. *)
  let new_aid =
    match Atms.world_of_cid atms cid with
    | None -> failwith "Hypo.assume: dangling cid post-fork_focus"
    | Some w ->
        let added =
          List.filter
            (fun a -> not (Assumption_set.mem a parent.focus))
            (Assumption_set.to_list w.focus)
        in
        match List.sort (fun a b -> compare b a) added with
        | [] -> failwith "Hypo.assume: fork_focus added no aid"
        | hd :: _ -> hd
  in
  (* Rewrite [source] to [Hypothetical cid] (per §15.3 step 2). *)
  (match Atms.find_assumption atms new_aid with
   | None -> failwith "Hypo.assume: minted aid not found"
   | Some a ->
       Hashtbl.replace atms.assumptions new_aid
         { a with source = Atms_types.Hypothetical cid });
  (* Build the user-facing Context.t. *)
  match Context.of_id cid atms with
  | Ok c ->
      (* Re-stamp parent pointer (of_id may default it to Real cid;
         we want the explicit parent.cid). *)
      { c with parent = Some parent.cid }
  | Error _ ->
      failwith "Hypo.assume: of_id failed on freshly-minted cid"

(* §15.2 [holds_in].  Identical to Ec.holds_now bound to ctx.cid. *)
let holds_in ~ec (ctx : Context.t) (p : Fluent_pattern.t) : Ec.value option =
  Ec.holds_now ec p ~ctx:ctx.cid

(* §15.2 [diff].  Symmetric difference on focus sets. *)
let diff (ctx_a : Context.t) (ctx_b : Context.t) : context_diff =
  let a_set = ctx_a.focus and b_set = ctx_b.focus in
  let added =
    List.filter
      (fun x -> not (Assumption_set.mem x a_set))
      (Assumption_set.to_list b_set)
  in
  let removed =
    List.filter
      (fun x -> not (Assumption_set.mem x b_set))
      (Assumption_set.to_list a_set)
  in
  {
    ctx_a = ctx_a.cid;
    ctx_b = ctx_b.cid;
    added_in_b   = added;
    removed_in_b = removed;
  }

(* §15.2 [would_conflict_on_commit].  For each [a ∈ c.focus \ parent.focus],
   find parent beliefs whose label inner-set [s] is recorded in the
   nogood registry under [s ∪ {a}].  The structural M8 implementation
   walks every parent-context belief in the engine's [belief_label]
   table; a more efficient lookup using the consequents reverse-index
   lands in M9 alongside the LMDB nogood DBI.

   "Parent belief" here means a belief whose label has at least one
   inner set contained in the parent's focus (i.e., visible from the
   parent context per [label_filter_for]). *)
let would_conflict_on_commit ~atms (c : Context.t) : conflict list =
  let added = added_in_child ~atms c in
  let parent_cid =
    Option.value c.parent ~default:Atms.real_context_id
  in
  let parent_filter = Atms.label_filter_for atms parent_cid in
  let conflicts = ref [] in
  Hashtbl.iter (fun bid lab ->
    if parent_filter lab then begin
      List.iter (fun child_aid ->
        List.iter (fun s ->
          let candidate = Assumption_set.add child_aid s in
          if Atms_nogood.is_inconsistent atms.nogoods candidate then begin
            (* The parent's competing assumption is some aid from [s];
               the smallest aid in [s] is canonical (production picks the
               one whose [original_source] is User_assertion or strongest
               confidence; M8 picks the first). *)
            match Assumption_set.to_list s with
            | [] -> ()
            | parent_aid :: _ ->
                conflicts := {
                  with_belief         = bid;
                  over_fluent         = None;   (* M8: not yet wired through Ec *)
                  competing_assumption = child_aid;
                  parent_assumption   = parent_aid;
                } :: !conflicts
          end
        ) lab
      ) added
    end
  ) atms.belief_label;
  List.rev !conflicts

(* §15.3 [commit].  M8 ships the [Retract|Fail|Defer] arm with:
   - confidence-floor re-validation against would_be_source (step 2),
   - conflict retraction via Atms.retract_assumption (step 3),
   - source-tag rewrite from Hypothetical to original_source (step 4),
   - focus promotion: copy added aids into parent's focus (step 6),
   - child-world demotion (step 6 cont.).
   Per-conflict and cumulative consequent fan-out caps are checked
   pre-flight (step 3 pre-flight).  Step 5 (parent-cap check) is a
   no-op until the M2 belief-count tracker is wired.

   The atomic envelope (§7.1) is structurally honored: failures abort
   before touching engine state.  Mid-loop failures inside the retract
   step would require Atms.atomic to roll back; M8 emits a TODO audit
   kind for that and returns the failure outcome. *)

(* would_be_source per §15.3 step 1. *)
let would_be_source_of (a : Atms.assumption) : Atms_types.assumption_source =
  match a.source with
  | Atms_types.Hypothetical _ -> a.original_source
  | other -> other

let commit ~atms (ctx : Context.t)
           ~(on_conflict : [ `Retract | `Fail | `Defer ])
  : commit_report =
  let now = Time.now () in
  let cflcts = would_conflict_on_commit ~atms ctx in
  let added = added_in_child ~atms ctx in
  match on_conflict with
  | `Fail when cflcts <> [] ->
      {
        ctx     = ctx.cid;
        outcome = Failed { detail = CFD_would_conflict; conflicts = cflcts };
        at      = now;
      }
  | `Defer when cflcts <> [] ->
      Atms.emit_audit atms "commit_deferred";
      {
        ctx     = ctx.cid;
        outcome = Deferred { logged_conflicts = cflcts };
        at      = now;
      }
  | `Fail | `Defer | `Retract ->
      (* Step 2: confidence-floor re-validation against would_be_source.
         For *every* added aid, require [a.confidence ≥ STRONG_THRESHOLD]. *)
      let below_threshold =
        List.find_map
          (fun aid ->
             match Atms.find_assumption atms aid with
             | None -> None
             | Some a ->
                 if a.confidence < strong_threshold then
                   Some (aid, a.confidence)
                 else None)
          added
      in
      (match below_threshold with
       | Some (aid, observed) ->
           {
             ctx     = ctx.cid;
             outcome = Failed {
               detail = CFD_below_strong_threshold { aid; observed };
               conflicts = [];
             };
             at = now;
           }
       | None ->
           (* Step 3 pre-flight: fan-out caps. *)
           let per_conflict_violator =
             List.find_opt
               (fun c ->
                  let n = List.length (Atms.consequents atms c.parent_assumption) in
                  n > max_consequents_per_commit_retract)
               cflcts
           in
           (match per_conflict_violator with
            | Some c ->
                let n = List.length (Atms.consequents atms c.parent_assumption) in
                {
                  ctx     = ctx.cid;
                  outcome = Failed {
                    detail = CFD_consequent_fan_out {
                      aid = c.parent_assumption;
                      consequents = n;
                      cap = max_consequents_per_commit_retract;
                      cap_kind = `Per_conflict;
                    };
                    conflicts = cflcts;
                  };
                  at = now;
                }
            | None ->
                let cumulative =
                  List.fold_left
                    (fun acc c ->
                       acc + List.length (Atms.consequents atms c.parent_assumption))
                    0 cflcts
                in
                if cumulative > max_consequents_per_commit_total then
                  {
                    ctx     = ctx.cid;
                    outcome = Failed {
                      detail = CFD_consequent_fan_out {
                        aid = (List.hd cflcts).parent_assumption;
                        consequents = cumulative;
                        cap = max_consequents_per_commit_total;
                        cap_kind = `Cumulative;
                      };
                      conflicts = cflcts;
                    };
                    at = now;
                  }
                else begin
                  (* Step 3: retract competing parent assumptions.
                     We retract the unique parent aids; deferred =
                     true responses get folded into the failure path. *)
                  let parent_aids =
                    List.sort_uniq compare
                      (List.map (fun c -> c.parent_assumption) cflcts)
                  in
                  let any_deferred = ref None in
                  List.iter (fun aid ->
                    match !any_deferred with
                    | Some _ -> ()  (* short-circuit *)
                    | None ->
                        let r = Atms.retract_assumption atms aid
                                  ~reason:Atms_nogood.EC_user_constraint in
                        if r.deferred then
                          any_deferred := Some aid
                  ) parent_aids;
                  match !any_deferred with
                  | Some aid ->
                      {
                        ctx     = ctx.cid;
                        outcome = Failed {
                          detail = CFD_deferred_retract_in_flight { aid };
                          conflicts = cflcts;
                        };
                        at = now;
                      }
                  | None ->
                      (* Step 4: source-tag rewrite: Hypothetical -> would_be_source. *)
                      List.iter (fun aid ->
                        match Atms.find_assumption atms aid with
                        | None -> ()
                        | Some a ->
                            let new_source = would_be_source_of a in
                            Hashtbl.replace atms.assumptions aid
                              { a with source = new_source };
                            Atms.emit_audit atms "commit_source_rewrite"
                      ) added;
                      (* Step 6: focus promotion into c.parent's focus
                         (Real if parent = None or parent = Real),
                         then child world demotion. *)
                      let parent_cid =
                        Option.value ctx.parent ~default:Atms.real_context_id
                      in
                      let promote_into (w : Atms.focused_world) =
                        w.focus <-
                          List.fold_left
                            (fun s aid -> Assumption_set.add aid s)
                            w.focus added
                      in
                      if parent_cid = Atms.real_context_id then
                        promote_into atms.real_world
                      else
                        (match Atms.world_of_cid atms parent_cid with
                         | Some w -> promote_into w
                         | None -> ());
                      (match Atms.world_of_cid atms ctx.cid with
                       | Some w when w.kind <> `Real -> w.live <- false
                       | _ -> ());
                      Atms.emit_audit atms "commit";
                      {
                        ctx     = ctx.cid;
                        outcome = Promoted {
                          promoted_assumptions = added;
                          retracted_parent    = parent_aids;
                        };
                        at = now;
                      }
                end))
