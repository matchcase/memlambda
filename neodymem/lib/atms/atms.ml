(* §7: ATMS engine (in-memory M1).

   This implements the operations called out for M1 per §20.3:
     - labels with INNER_SET_CAP (soft) + CANDIDATE_CAP (hard, fail-loud)
     - focused worlds with K-cap demotion (Real exempt)
     - retraction with reverse-index consequent cleanup
     - nogood registry (canonical-form + hash bucketing)

   Persistence (LMDB-backed nogood DBI, deferred-retract row, atomic
   undo log spill) is M2 work.  In-memory state is authoritative for
   M1 tests.  The engine is single-threaded; concurrent access would
   require the same Mutex protocol the Writer uses. *)

open Neodymem_core

(* Re-export the data shapes from Atms_types so callers can write
   [Atms.assumption], [Atms.label], etc. *)
type assumption_id = Atms_types.assumption_id
type assumption_source = Atms_types.assumption_source =
  | User_assertion
  | Tool_result of Id.event_id
  | Extraction of { utterance: string; parser_confidence: float }
  | Default of Atms_types.default_id
  | Coercion of { from_brand: string; to_brand: string; site: string }
  | Hypothetical of Id.context_id
type assumption = Atms_types.assumption

type label = Atms_label.t
type assumption_set = Assumption_set.t

(* Registered monotone rule applications.  [key] is caller-stable and makes
   replacement/removal deterministic; [rule] is explanatory metadata only. *)
type justification = {
  key        : string;
  premises   : Id.belief_id list;
  conclusion : Id.belief_id;
  rule       : string;
}

type justification_snapshot = justification list

(* Engine handle. *)
type world_id = int

type focused_world = {
  wid           : world_id;
  mutable focus : assumption_set;
  mutable kind  : [ `Real | `Hypothetical ];
  mutable live  : bool;
  mutable traffic : int;        (* incremented on derive into this world *)
  cid           : Id.context_id;
}

type retraction_report = {
  revoked_beliefs   : Id.belief_id list;
  demoted_worlds    : world_id list;
  new_unjustified   : Id.belief_id list;
  nogoods_recorded  : Atms_nogood.t list;
  deferred          : bool;
}

type t = {
  focus_cap            : int;
  candidate_cap        : int;
  inner_set_cap        : int;
  mutable max_consequents_per_forget : int;
  (* Hard bound on fixed-point rounds in [recompute_justifications].  A
     monotone rule graph over a finite assumption universe converges, but
     the bound makes work exhaustion an explicit, observable failure rather
     than an unbounded loop. *)
  max_propagation_rounds : int;
  (* Hard bound on total rule-evaluation work (one unit per rule visit
     plus the size of each rule's candidate cross-product) across all
     fixed-point rounds.  A round bound alone permits [rounds * |rules|]
     work; this bounds the product so a large rule registry cannot be
     exhausted by the round cap alone.  Exhaustion raises
     [propagation-total-work-limit] before publication. *)
  max_propagation_work : int;

  (* Assumption registry: aid -> assumption. *)
  assumptions          : (assumption_id, assumption) Hashtbl.t;
  mutable next_aid     : assumption_id;
  retracted_aids       : (assumption_id, unit) Hashtbl.t;
  pending_deferred     : Atms_deferred.t;

  (* Belief label cache. *)
  belief_label         : (Id.belief_id, label) Hashtbl.t;
  (* Direct labels are seeds.  Derived labels are recomputed from these seeds
     and the registered justification graph, so derivations do not silently
     become independent support. *)
  seed_label            : (Id.belief_id, label) Hashtbl.t;
  justifications        : (string, justification) Hashtbl.t;

  (* Reverse index: aid -> belief_ids whose label contains the aid.
     Wrapped in [Atms_consequents] for hot/cold split per I-ATMS-7;
     in the no-cold-backend default, behaves as a plain Hashtbl. *)
  assumption_consequents : Atms_consequents.t;

  (* Worlds. *)
  worlds               : (world_id, focused_world) Hashtbl.t;
  mutable next_wid     : world_id;
  real_world           : focused_world;

  (* Nogood registry. *)
  nogoods              : Atms_nogood.registry;

  (* Audit hook (M1: a list of audit kinds emitted for inspection;
     real wiring lives in lib/store/log.ml in M2). *)
  mutable emitted_audit_kinds : string list;

  (* Recovery fence.  Set when index publication mutated persistent
     state (labels and/or the cold reverse index) and then failed.  An
     arbitrary cold backend cannot be rolled back, so the engine refuses
     reads and all further mutation until an explicit recovery/reload.
     [None] means the engine is usable. *)
  mutable recovery_fence : string option;

  (* Diagnostics for the last successful fixed-point computation:
     how many rounds it ran and how many total work units it consumed. *)
  mutable last_propagation_rounds : int;
  mutable last_propagation_work : int;
}

let emit_audit t kind =
  t.emitted_audit_kinds <- kind :: t.emitted_audit_kinds

(* §7.4 default caps. *)
let default_focus_cap = 32
let default_candidate_cap = 4096
let default_inner_set_cap = 16
let default_max_consequents_per_forget = 5_000
let default_max_propagation_rounds = 10_000
let default_max_propagation_work = 10_000_000

(* Error raised on every subsequent read or mutation once publication has
   been fenced.  Callers must discard and reload the engine. *)
let recovery_required_error = "atms-recovery-required"

(* The Real world's context_id is fixed at substrate boot; for M1 we
   mint a constant string.  Real bookkeeping (parent chain etc.) lives
   in lib/core/context (M2+). *)
let real_context_id : Id.context_id = "00000000000000000000000000"

let create ?(focus_cap=default_focus_cap)
           ?(candidate_cap=default_candidate_cap)
           ?(inner_set_cap=default_inner_set_cap)
           ?(max_consequents_per_forget=default_max_consequents_per_forget)
           ?(max_propagation_rounds=default_max_propagation_rounds)
           ?(max_propagation_work=default_max_propagation_work)
           () =
  let real = {
    wid = 0;
    focus = Assumption_set.empty;
    kind = `Real;
    live = true;
    traffic = 0;
    cid = real_context_id;
  } in
  let worlds = Hashtbl.create 16 in
  Hashtbl.add worlds 0 real;
  {
    focus_cap;
    candidate_cap;
    inner_set_cap;
    max_consequents_per_forget;
    max_propagation_rounds;
    max_propagation_work;
    assumptions = Hashtbl.create 256;
    next_aid = 1;
    retracted_aids = Hashtbl.create 64;
    pending_deferred = Atms_deferred.create ();
    belief_label = Hashtbl.create 256;
    seed_label = Hashtbl.create 256;
    justifications = Hashtbl.create 256;
    assumption_consequents = Atms_consequents.create ();
    worlds;
    next_wid = 1;
    real_world = real;
    nogoods = Atms_nogood.create ();
    emitted_audit_kinds = [];
    recovery_fence = None;
    last_propagation_rounds = 0;
    last_propagation_work = 0;
  }

(* Guard consulted by every read and mutation that could observe or
   extend the published labels / reverse index.  A fenced engine may
   contain a half-published index that an arbitrary cold backend cannot
   roll back, so it must not silently serve partial answers or accept
   further writes. *)
let require_usable t =
  match t.recovery_fence with
  | None -> ()
  | Some _reason ->
      raise (Atms_types.Atms_error (None, recovery_required_error))

let recovery_required t = t.recovery_fence <> None

let fence t reason = t.recovery_fence <- Some reason

(* §4.4 / I-ATMS-9: aid is never re-mintable while live OR pending.
   Since [next_aid] is monotone-increasing and we never decrement, the
   "no reuse" property is structural; the [pending_deferred] table is
   consulted only as a defence-in-depth for future code paths. *)

(* Mint without touching any world's focus.  Used by [fork_focus] so the
   Hypothetical-tagged aids it creates land only in the new hypothetical
   world's focus, not Real's. *)
let mint_aid t a =
  if t.next_aid >= (1 lsl 48) then
    raise (Atms_types.Atms_error (None, "aid_exhausted"));
  if t.next_aid >= (1 lsl 46) then
    emit_audit t "atms_aid_space_low";
  let aid = t.next_aid in
  t.next_aid <- aid + 1;
  let a' = { a with Atms_types.aid } in
  Hashtbl.add t.assumptions aid a';
  aid

(* Public mint.  Real-applicable sources land in Real's focus by default;
   Hypothetical-tagged assumptions stay out of Real to preserve I-ATMS-4
   (no Hypothetical aid in any Real-context label).  Callers who want a
   Hypothetical aid placed inside a hypothetical world go through
   [fork_focus], which adds the aid to the new world's focus. *)
let add_assumption t (a : assumption) =
  require_usable t;
  let aid = mint_aid t a in
  (match a.source with
   | Hypothetical _ -> ()
   | _ ->
       t.real_world.focus <- Assumption_set.add aid t.real_world.focus);
  aid

(* §14.4 / I-SKL-7': replay-time assumption installer.

   On live execution [add_assumption] mints a fresh aid via [mint_aid]
   and uses the call-site's [Time.now ()] inside the assumption record
   the caller built.  On replay, [Store.apply_payload] reads the
   original [aid] and [introduced_at] off the [L_assumption] payload;
   we must not allocate fresh ones, or post-replay state diverges from
   the live state that produced the log.

   This installer:
     - Trusts the [aid] already present on [a] (rejects [aid < 1]).
     - Re-uses the [introduced_at] already on [a] without calling
       [Time.now].
     - Advances [t.next_aid] past [a.aid] so any *post-replay* live
       allocation does not collide with replayed values.
     - Mirrors [add_assumption]'s focus rule: non-Hypothetical sources
       land in Real's focus.

   Pinned by I-SKL-7' (§14.4): replay produces byte-identical aid /
   introduced_at values to live. *)
let install_assumption t (a : assumption) : unit =
  require_usable t;
  if a.aid < 1 then
    raise (Atms_types.Atms_error (None,
      Printf.sprintf "replay_install: aid must be >= 1, got %d" a.aid));
  Hashtbl.replace t.assumptions a.aid a;
  if t.next_aid <= a.aid then t.next_aid <- a.aid + 1;
  match a.source with
  | Hypothetical _ -> ()
  | _ ->
      t.real_world.focus <- Assumption_set.add a.aid t.real_world.focus

let assumption_of_default ~ctx_kind ~ctx_id ~def_id ~confidence : assumption =
  let source =
    match ctx_kind with
    | `Hypothetical -> Hypothetical ctx_id
    | `Real -> Default def_id
  in
  (* Provenance carrier note (§9.2 / I-HYP-3):
     [original_source = Default def_id] is *always* set, regardless of
     [ctx_kind].  Spec §9.2 separately mentions a [metadata.via_default]
     field carrying "introduced by default d" provenance for why-tree
     rendering; v1 consolidates that signal into [original_source]
     because the two carry identical information (a [Hypothetical
     ctx_id] source whose [original_source = Default did] is exactly
     what [metadata.via_default = did] would assert).  Adding a
     separate [metadata] field would invite drift between the two
     sources of truth.  The §11 entity-classification scope + future
     extensions to [assumption] metadata may revisit this. *)
  {
    Atms_types.aid = -1;   (* placeholder; add_assumption rewrites this *)
    source;
    original_source = Default def_id;
    confidence;
    introduced_at = Time.now ();
  }

(* Update the reverse index for a label being installed at [bid].  We
   do not remove old entries here; callers using set_label should
   invalidate via [unset_label] before re-installing. *)
let install_consequents t bid (l : label) =
  let aids =
    List.fold_left
      (fun acc s -> List.fold_left (fun a x -> x :: a) acc (Assumption_set.to_list s))
      [] l
    |> List.sort_uniq compare
  in
  List.iter (fun aid ->
    let prev = match Atms_consequents.find_opt t.assumption_consequents aid with
      | Some xs -> xs
      | None -> []
    in
    if not (List.mem bid prev) then
      Atms_consequents.replace t.assumption_consequents aid (bid :: prev)
  ) aids

let unset_label t bid =
  let prev_label =
    try Hashtbl.find t.belief_label bid with Not_found -> Atms_label.empty
  in
  let aids =
    List.fold_left
      (fun acc s -> List.fold_left (fun a x -> x :: a) acc (Assumption_set.to_list s))
      [] prev_label
    |> List.sort_uniq compare
  in
  List.iter (fun aid ->
    match Atms_consequents.find_opt t.assumption_consequents aid with
    | None -> ()
    | Some bids ->
        let pruned = List.filter (fun b -> b <> bid) bids in
        if pruned = [] then Atms_consequents.remove t.assumption_consequents aid
        else Atms_consequents.replace t.assumption_consequents aid pruned
  ) aids;
  Hashtbl.remove t.belief_label bid

let install_label t bid (l : label) =
  (* [install_label] publishes a label and mutates the reverse index,
     which may touch the cold backend.  A backend fault part-way through
     leaves the label and index tiers mutually inconsistent and cannot be
     rolled back in general, so fence the engine rather than expose a
     half-published state. *)
  require_usable t;
  try
    unset_label t bid;
    (* §7.2 / I-ATMS-2: minimality is a load-bearing invariant.  Drop
       strict supersets BEFORE dedup-and-sort; the prior code called
       [canonicalize] (sort+dedup only) which left non-minimal inner
       sets in [belief_label].  The falsifier i_atms_2 caught this. *)
    let canon = Atms_label.normalize l in
    Hashtbl.add t.belief_label bid canon;
    install_consequents t bid canon
  with exn ->
    fence t (Printexc.to_string exn);
    raise exn

(* Current label for [bid] (empty when the belief has no support). *)
let label_of t bid =
  require_usable t;
  try Hashtbl.find t.belief_label bid with Not_found -> Atms_label.empty

let labels_equal a b = Atms_label.normalize a = Atms_label.normalize b

(* Every assumption referenced by any inner set of [l]. *)
let aids_of_label (l : label) : assumption_id list =
  List.fold_left
    (fun acc s ->
       List.fold_left (fun a x -> x :: a) acc (Assumption_set.to_list s))
    [] l
  |> List.sort_uniq compare

let rule_candidates_with_work t (j : justification)
    (labels : (Id.belief_id, label) Hashtbl.t) : label * int =
  let premise_labels =
    List.map (fun p ->
      match Hashtbl.find_opt labels p with
      | Some l -> l | None -> Atms_label.empty) j.premises
  in
  let widths = List.map Atms_label.cardinal_inner_sets premise_labels in
  let product =
    if List.exists ((=) 0) widths then 0
    else List.fold_left
      (fun acc n ->
         if n = 0 then 0
         else if acc > max_int / max 1 n then max_int
         else acc * n) 1 widths
  in
  if product > t.candidate_cap then begin
    emit_audit t "atms_candidate_cap";
    raise (Atms_types.Atms_error (Some j.conclusion,
                                  "candidate-cap-exceeded"))
  end;
  let cross =
    List.fold_left
      (fun (acc : Assumption_set.t list) (lab : label) ->
         List.concat_map (fun s_acc ->
           List.map (Assumption_set.union s_acc) lab) acc)
      [Assumption_set.empty] premise_labels
  in
  let work = List.length cross in
  (Atms_label.normalize
     (List.filter
        (fun s -> not (Atms_nogood.is_inconsistent t.nogoods s)) cross),
   work)

let rule_candidates t (j : justification)
    (labels : (Id.belief_id, label) Hashtbl.t) : label =
  fst (rule_candidates_with_work t j labels)

(* Deterministic rule schedule.  [Hashtbl.iter] order depends on
   insertion history, which can change the intermediate products a rule
   observes and therefore the number of fixed-point rounds and total
   work.  Sorting by the caller-stable key makes the schedule (and the
   round/work accounting) a function of the rule set alone. *)
let ordered_justifications t : justification list =
  Hashtbl.fold (fun _ (j : justification) acc -> j :: acc) t.justifications []
  |> List.sort (fun (a : justification) (b : justification) ->
       String.compare a.key b.key)

(* Recompute derived state from the seed labels and the registered rule graph.

   Contract:
     - Seeds are the only independent sources.  Their labels are filtered
       through the nogood registry up front, so a revoked seed can never
       resurrect on refresh and a revival is impossible without re-seeding.
     - Rules are visited in a deterministic key order over the private
       fixed-point table, so the computed closure and the round/work
       accounting depend only on the rule set, not on hash insertion order.
     - The whole closure is computed and every candidate-cap and total-work
       check is run before any engine state is mutated, so a rejected
       derivation leaves the previous registry, seeds, labels, and reverse
       index intact.
     - The reverse index is reconciled by diffing the labels derived before
       and after.  Entries that did not change are left untouched, so a
       cold-tier rebuild neither disturbs unrelated persisted entries nor
       strands a half-rebuilt hot tier on error.
     - Publication is guarded: if a cold-backend [put]/[delete] faults after
       the labels or index have been mutated, the engine is fenced with
       [atms-recovery-required] rather than exposing a partial publication.
     - Work is bounded by [max_propagation_rounds] (rounds) and
       [max_propagation_work] (total rule work).  Exhaustion raises without
       publishing. *)
let recompute_justifications t : unit =
  require_usable t;
  (* 1. Fixed point into a private table.  Seeds are inserted in bid order
     so the private table layout is independent of seed insertion order. *)
  let labels = Hashtbl.create (Hashtbl.length t.seed_label + 16) in
  let seeds =
    Hashtbl.fold (fun bid l acc -> (bid, l) :: acc) t.seed_label []
    |> List.sort (fun (a, _) (b, _) -> String.compare a b)
  in
  List.iter (fun (bid, l) ->
    let filtered =
      List.filter (fun s -> not (Atms_nogood.is_inconsistent t.nogoods s))
        (Atms_label.normalize l)
      |> Atms_label.normalize
    in
    Hashtbl.replace labels bid filtered) seeds;
  (* Deterministic rule schedule: sorted by caller-stable key. *)
  let rules = ordered_justifications t in
  let rounds = ref 0 in
  let work = ref 0 in
  let rec loop () =
    incr rounds;
    if !rounds > t.max_propagation_rounds then
      raise (Atms_types.Atms_error (None, "propagation-work-limit"));
    let changed = ref false in
    List.iter (fun (j : justification) ->
      work := !work + 1;
      if !work > t.max_propagation_work then
        raise (Atms_types.Atms_error (None, "propagation-total-work-limit"));
      let old = match Hashtbl.find_opt labels j.conclusion with
        | Some l -> l | None -> Atms_label.empty
      in
      let cand, candidate_work = rule_candidates_with_work t j labels in
      work := !work + candidate_work;
      if !work > t.max_propagation_work then
        raise (Atms_types.Atms_error (None, "propagation-total-work-limit"));
      let next = Atms_label.normalize (old @ cand) in
      if not (labels_equal old next) then begin
        Hashtbl.replace labels j.conclusion next;
        changed := true
      end
    ) rules;
    if !changed then loop ()
  in
  loop ();
  t.last_propagation_rounds <- !rounds;
  t.last_propagation_work <- !work;
  (* 2. Derive the reverse index that each label table implies. *)
  let index_of tbl =
    let idx = Hashtbl.create (Hashtbl.length tbl + 16) in
    Hashtbl.iter (fun bid l ->
      List.iter (fun aid ->
        let prev = match Hashtbl.find_opt idx aid with
          | Some xs -> xs
          | None -> []
        in
        Hashtbl.replace idx aid (bid :: prev)
      ) (aids_of_label l)) tbl;
    let out = Hashtbl.create (Hashtbl.length idx) in
    Hashtbl.iter (fun aid bids ->
      Hashtbl.replace out aid (List.sort_uniq compare bids)) idx;
    out
  in
  let old_index = index_of t.belief_label in
  let new_index = index_of labels in
  (* 3. Publish labels, then reconcile the reverse index.  Both phases
     mutate persistent state; an arbitrary cold backend cannot be rolled
     back, so any fault leaves the engine fenced for explicit recovery. *)
  (try
     Hashtbl.clear t.belief_label;
     Hashtbl.iter (fun bid l ->
       if Atms_label.cardinal_inner_sets l > t.inner_set_cap then
         emit_audit t "atms_label_oversize";
       Hashtbl.replace t.belief_label bid l
     ) labels;
     Hashtbl.iter (fun aid _ ->
       if not (Hashtbl.mem new_index aid) then
         Atms_consequents.remove t.assumption_consequents aid
     ) old_index;
     Hashtbl.iter (fun aid bids ->
       match Hashtbl.find_opt old_index aid with
       | Some unchanged when unchanged = bids -> ()
       | _ -> Atms_consequents.replace t.assumption_consequents aid bids
     ) new_index
   with exn ->
     fence t (Printexc.to_string exn);
     raise exn)

let register_justification t ~(key : string) ~premises ~conclusion ~rule =
  require_usable t;
  let j = { key; premises; conclusion; rule } in
  let old = Hashtbl.find_opt t.justifications key in
  Hashtbl.replace t.justifications key j;
  try recompute_justifications t with exn ->
    (match old with None -> Hashtbl.remove t.justifications key
     | Some previous -> Hashtbl.replace t.justifications key previous);
    raise exn

let remove_justification t key =
  require_usable t;
  let old = Hashtbl.find_opt t.justifications key in
  match old with
  | None -> false
  | Some _ ->
      Hashtbl.remove t.justifications key;
      (try recompute_justifications t with exn ->
         (* Removing a rule can still increase the number of *minimal* inner
            sets of a downstream label: if a rule had produced a small
            environment that subsumed other surviving environments, dropping
            it can expose those as newly minimal.  Cap monotonicity therefore
            cannot be assumed, so roll back on any failure. *)
         Hashtbl.replace t.justifications key (Option.get old);
         raise exn);
      true

let export_justifications t : justification_snapshot =
  require_usable t;
  Hashtbl.fold (fun _ j acc -> j :: acc) t.justifications []
  |> List.sort (fun a b -> String.compare a.key b.key)

let import_justifications t (snapshot : justification_snapshot) : unit =
  require_usable t;
  let previous = Hashtbl.copy t.justifications in
  Hashtbl.clear t.justifications;
  List.iter (fun j -> Hashtbl.replace t.justifications j.key j) snapshot;
  try recompute_justifications t with exn ->
    Hashtbl.clear t.justifications;
    Hashtbl.iter (fun k j -> Hashtbl.replace t.justifications k j) previous;
    raise exn

(* Explicit refresh hook.  Registration, replacement, removal, import, and
   retraction already invoke the same fixed-point transaction automatically;
   this alias exists for callers that mutate seeds out of band. *)
let refresh_justifications = recompute_justifications

(* Public compatibility setter.  Labels supplied directly by existing callers
   are independent seeds.  When the rule graph is non-empty the fixed point is
   re-evaluated immediately so a later seed propagates without an explicit
   refresh.  A bounded-work or candidate-cap failure rolls the seed back and
   leaves the published labels and reverse index untouched. *)
let set_label t bid (l : label) =
  require_usable t;
  let previous_seed = Hashtbl.find_opt t.seed_label bid in
  Hashtbl.replace t.seed_label bid (Atms_label.normalize l);
  if Hashtbl.length t.justifications = 0 then
    (try install_label t bid l with exn ->
       (match previous_seed with
        | None -> Hashtbl.remove t.seed_label bid
        | Some previous -> Hashtbl.replace t.seed_label bid previous);
       raise exn)
  else
    try recompute_justifications t with exn ->
      (match previous_seed with
       | None -> Hashtbl.remove t.seed_label bid
       | Some previous -> Hashtbl.replace t.seed_label bid previous);
      raise exn

(* §7.2 derive: cross-product of premise labels, candidate-cap fail-loud,
   nogood filtering, strict-superset pruning, INNER_SET_CAP soft cap with
   audit.

   Each [derive] call is registered as a monotone rule so the accumulated
   alternatives survive later fixed-point recomputations (retraction, rule
   removal, import).  The rule key is deterministic in the conclusion,
   premise set, and rule name, so repeated identical derivations replace
   rather than duplicate, while different premise sets accumulate.  The
   conclusion's label is never promoted to an independent seed. *)
(* Unambiguous length-prefixed encoding.  The previous delimiter-joined
   form ("\x1f"-separated) collides whenever a belief id, rule name, or
   premise itself contains the delimiter, so two distinct applications
   could share one key and silently replace each other.  Prefixing every
   segment with its byte length makes the concatenation injective for
   arbitrary strings: a parser reads digits up to ':' then exactly that
   many bytes. *)
let encode_key_segments (segments : string list) : string =
  let buf = Buffer.create 64 in
  List.iter (fun s ->
    Buffer.add_string buf (string_of_int (String.length s));
    Buffer.add_char buf ':';
    Buffer.add_string buf s) segments;
  Buffer.contents buf

let derive_key (bid : Id.belief_id) ~from ~rule =
  let premises = List.sort_uniq String.compare from in
  encode_key_segments
    ("derive" :: bid :: rule :: string_of_int (List.length premises) :: premises)

let derive t bid ~from ~rule =
  let premises = List.sort_uniq String.compare from in
  register_justification t ~key:(derive_key bid ~from:premises ~rule)
    ~premises ~conclusion:bid ~rule;
  label_of t bid

(* Kept for callers that want the saturating product without the rule
   bookkeeping; [rule_candidates] performs the same computation inline. *)
let int_product xs =
  List.fold_left
    (fun acc n ->
       if n = 0 then 0
       else if acc > max_int / max 1 n then max_int   (* saturating *)
       else acc * n)
    1 xs

let consequents t aid =
  require_usable t;
  match Atms_consequents.find_opt t.assumption_consequents aid with
  | Some xs -> xs
  | None -> []

(* §7.4 retract.  In-memory M1 path:
   - Record the user-retract as a nogood under {[aid]} and mark the aid
     retracted, then recompute the fixed point.  The recompute filters
     every seed and rule-derived label through the nogood registry, so no
     consequent keeps an inner set containing the aid and no derived label
     is promoted to a seed.
   - For each focused world whose focus contains the aid, demote (Real
     exempt; demoted worlds are marked [live=false] but kept in the
     [worlds] table so [world_status] can still report them).
   - Idempotent: a second retract on the same aid returns an empty
     report (I-ATMS-6).

   Above the fan-out cap, enqueue physical cleanup and record the
   singleton nogood before returning. Queries and derive consult nogoods
   while the worker drains stored labels in batches. *)
(* §14.4 / I-SKL-7': replay-time variant taking an explicit timestamp.

   The retract path stamps two persisted records with [Time.t]: the
   deferred-retract row's [deadline] (when fan-out > cap) and the
   recorded [Atms_nogood.t]'s [at] (on both paths).  On the live path both
   must be sourced from [Time.now ()]; on replay both must be sourced
   from the [L_retract.at] field on the log payload, or post-replay
   state diverges from the live state that produced the log (the
   nogood DBI key is the canonical-hash + [at] tuple, so even one
   timestamp drift produces a different on-disk row).

   This helper accepts the timestamp explicitly so [Store.apply_payload]
   can pass the logged value verbatim.  The live wrapper below calls it
   with a freshly-minted [Time.now ()].  One [Time.t] is consumed per call and reused for both records,
   so replay uses the same record timestamps as the live operation. *)
let set_max_consequents_per_forget t n =
  t.max_consequents_per_forget <- max 1 n

let demote_worlds_for_aid t aid =
  let demoted = ref [] in
  Hashtbl.iter (fun wid w ->
    if w.live && Assumption_set.mem aid w.focus then begin
      if w.kind = `Real then ()  (* Real exempt per §7.3 *)
      else begin
        w.live <- false;
        demoted := wid :: !demoted;
        emit_audit t "world_demoted"
      end
    end
  ) t.worlds;
  !demoted

let retract_assumption_at t aid ~reason ~at =
  require_usable t;
  if Hashtbl.mem t.retracted_aids aid then begin
    (* I-ATMS-6 idempotence. *)
    {
      revoked_beliefs = [];
      demoted_worlds = [];
      new_unjustified = [];
      nogoods_recorded = [];
      deferred = false;
    }
  end else begin
    let csq = consequents t aid in
    if List.length csq > t.max_consequents_per_forget then begin
      (* Deferred path per I-ATMS-8.  Persist the queue row BEFORE
         mutating in-memory worlds/nogoods so a cold backend fault
         leaves state unchanged. *)
      let row : Atms_types.pending_deferred_row = {
        deadline              = at;
        consequents_remaining = List.length csq;
        batch_cursor          = None;
      } in
      Atms_deferred.enqueue t.pending_deferred aid row;
      (* Demote affected hypothetical worlds immediately (same semantics as
         the synchronous path) so [Ec.query_now] returns [Demoted_context]
         even under high fan-out before deferred label stripping runs. *)
      let demoted_worlds = demote_worlds_for_aid t aid in
      (* A deferred retract is already acknowledged to the caller.  Record
         the singleton nogood before returning so context visibility and
         subsequent derivations honor the revocation while label stripping
         is still waiting for the worker. *)
      let ng = {
        Atms_nogood.assumptions = Assumption_set.of_list [aid];
        reason = Atms_nogood.External_constraint Atms_nogood.EC_user_constraint;
        at;
      } in
      Atms_nogood.record t.nogoods ng;
      Hashtbl.replace t.retracted_aids aid ();
      (* The deferred path deliberately leaves the physical labels for the
         drain worker.  Revocation is already semantically effective because
         every read ([label_filter_for], [rule_candidates]) consults the
         nogood registry; recomputing here would strip the labels eagerly and
         defeat the incremental queue's progress accounting. *)
      {
        revoked_beliefs = [];
        demoted_worlds;
        new_unjustified = [];
        nogoods_recorded = [ng];
        deferred = true;
      }
    end else begin
      let demoted_worlds = demote_worlds_for_aid t aid in
      let _ = reason in
      let ng = {
        Atms_nogood.assumptions = Assumption_set.of_list [aid];
        reason = Atms_nogood.External_constraint Atms_nogood.EC_user_constraint;
        at;
      } in
      Atms_nogood.record t.nogoods ng;
      Hashtbl.replace t.retracted_aids aid ();
      (* The recompute filters {aid} out of every seed and rule-derived label.
         No consequent label is written through [set_label], so a derived
         label can never survive as an independent seed.  Retraction only
         removes inner sets (it cannot expose subsumed ones), so a state that
         passed the caps before retraction still passes them here. *)
      recompute_justifications t;
      let new_unjustified =
        List.filter
          (fun bid -> Atms_label.cardinal_inner_sets (label_of t bid) = 0)
          csq
      in
      {
        revoked_beliefs = csq;
        demoted_worlds;
        new_unjustified;
        nogoods_recorded = [ng];
        deferred = false;
      }
    end
  end

let retract_assumption t aid ~reason =
  retract_assumption_at t aid ~reason ~at:(Time.now ())

(* §7.4 / I-ATMS-8: deferred-retract drain.

   The deferred-retract worker (a single OS thread launched at
   [Store.open]) calls this for each pending aid until [`Done].  M1's
   in-memory engine doesn't spawn the thread; the falsifier drives this
   synchronously to probe the queue's crash-resume contract.

   Per spec, batches are processed in [(canonical_hash, time)]-sorted
   order over [Atms.consequents aid].  M1 uses lexicographic [bid]
   order as a deterministic stand-in: bids are ULIDs (time-monotone),
   so this is byte-equivalent for fresh derivations within a single
   substrate lifetime, and crash-resume idempotence depends only on
   the *deterministic* sort, not on which key the sort is on. *)

type drain_step =
  | Drain_done
  | Drain_progress of { batch_cursor: Id.belief_id option; remaining: int }
  | Drain_empty

let take_first n xs =
  let rec aux acc n xs =
    if n <= 0 then (List.rev acc, xs)
    else match xs with
      | [] -> (List.rev acc, [])
      | x :: rest -> aux (x :: acc) (n - 1) rest
  in
  aux [] n xs

let drain_deferred_batch t aid ~batch_size : drain_step =
  require_usable t;
  try
  match Atms_deferred.find t.pending_deferred aid with
  | None -> Drain_empty
  | Some row ->
      let csq = consequents t aid in
      let sorted = List.sort compare csq in
      let to_process =
        match row.batch_cursor with
        | None -> sorted
        | Some cursor -> List.filter (fun b -> compare b cursor > 0) sorted
      in
      if to_process = [] then begin
        (* The row claimed work remained but [consequents] is empty
           (or all already past cursor).  Either way the queue is
           done for this aid. *)
        Atms_consequents.remove t.assumption_consequents aid;
        Atms_deferred.remove t.pending_deferred aid;
        Drain_done
      end else begin
        let batch, rest = take_first batch_size to_process in
        let last_processed =
          match List.rev batch with hd :: _ -> Some hd | [] -> None
        in
        List.iter (fun bid ->
          match Hashtbl.find_opt t.belief_label bid with
          | None -> ()
          | Some lab ->
              let lab' =
                List.filter
                  (fun s -> not (Assumption_set.mem aid s))
                  lab
              in
              (* [install_label], not [set_label]: physical cleanup must not
                 turn a rule-derived label into an independent seed. *)
              install_label t bid lab'
        ) batch;
        let new_remaining = max 0 (List.length rest) in
        if new_remaining = 0 then begin
          Atms_consequents.remove t.assumption_consequents aid;
          Atms_deferred.remove t.pending_deferred aid;
          Drain_done
        end else begin
          Atms_deferred.advance t.pending_deferred aid
            ~batch_cursor:last_processed
            ~consequents_remaining:new_remaining;
          Drain_progress { batch_cursor = last_processed;
                           remaining = new_remaining }
        end
      end
  with exn ->
    fence t (Printexc.to_string exn);
    raise exn

(* Deferred-queue accessors used by the I-ATMS-8 falsifier and (later)
   by the [Forget.deferred_retract] worker.  These keep callers from
   reaching into the engine's [pending_deferred] field directly. *)
let pending_deferred_aids t = Atms_deferred.all_pending_aids t.pending_deferred
let pending_deferred_row t aid = Atms_deferred.find t.pending_deferred aid
let pending_deferred_count t = Atms_deferred.pending_count t.pending_deferred
let pending_deferred_mem t aid = Atms_deferred.mem t.pending_deferred aid
let set_deferred_cold_backend t b =
  Atms_deferred.set_cold_backend t.pending_deferred b

(* §7.5: install an LMDB-backed cold backend on the assumption_
   consequents reverse index.  Paired with [set_consequents_max_bytes]
   so the caller can configure the hot-tier byte budget at substrate
   open time.  Without an explicit max_bytes the hot tier is unbounded
   (max_bytes=0 disables eviction) which is fine for tests but unsafe
   in production for long-lived substrates per §7.5. *)
let set_consequents_cold_backend t b =
  Atms_consequents.set_cold_backend t.assumption_consequents b

let set_consequents_max_bytes t n =
  Atms_consequents.set_max_bytes t.assumption_consequents n
let resume_pending_deferred t =
  Atms_deferred.resume_from_cold t.pending_deferred;
  (* Pending rows are durable evidence of revocation, not merely work
     scheduling. Rebuild semantic invalidity before startup exposes reads.
     Reuse the recorded timestamp; recovery must not mint a new event. *)
  Atms_deferred.iter t.pending_deferred (fun aid row ->
    Atms_nogood.record t.nogoods {
      assumptions = Assumption_set.of_list [aid];
      reason = Atms_nogood.External_constraint Atms_nogood.EC_user_constraint;
      at = row.Atms_types.deadline;
    };
    Hashtbl.replace t.retracted_aids aid ())
let pending_deferred_stats t = Atms_deferred.stats t.pending_deferred

(* §7.3 fork_focus.  Adds [add] assumptions to a fresh focused world
   that branches from [parent_focus].  Honours focus_cap with K-cap
   demotion (Real exempt).  Returns the new world's context_id. *)
let select_demotion_target t : focused_world option =
  (* Pick the live, non-Real world with lowest traffic; ties by lowest wid. *)
  let cand = ref None in
  Hashtbl.iter (fun _ w ->
    if w.live && w.kind <> `Real then
      match !cand with
      | None -> cand := Some w
      | Some best ->
          if w.traffic < best.traffic
             || (w.traffic = best.traffic && w.wid < best.wid)
          then cand := Some w
  ) t.worlds;
  !cand

let count_live_worlds t =
  Hashtbl.fold (fun _ w n -> if w.live then n + 1 else n) t.worlds 0

let active_worlds t = count_live_worlds t

(* The world's context_id is derived deterministically from the world
   id; [Id.fresh] is too noisy for tests since it's monotone-but-time-
   based.  M1 uses a fixed-prefix encoding. *)
let cid_of_wid wid : Id.context_id =
  Printf.sprintf "C%025d" wid

let fork_focus ?parent_focus t ~add =
  require_usable t;
  (* Honour focus_cap BEFORE minting so a failed fork doesn't leave
     orphaned aids registered. *)
  while count_live_worlds t >= t.focus_cap do
    match select_demotion_target t with
    | None ->
        (* Only Real is live and we're at the cap: cannot fork. *)
        raise (Atms_types.Atms_error (None, "focus_cap_no_demote_target"))
    | Some w ->
        w.live <- false;
        emit_audit t "world_demoted"
  done;
  (* Mint via [mint_aid], not [add_assumption]: fork_focus introduces
     assumptions for a Hypothetical world only.  They must NOT touch
     Real's focus regardless of [a.source] (a caller passing a non-
     Hypothetical-tagged assumption through fork_focus still wants it
     scoped to the new hypothetical world).

     [parent_focus] selects the focus the new world inherits.  Default
     is Real's focus (single-level fork from Real).  Multi-level
     forks pass the immediate parent's focus explicitly. *)
  let parent_focus = Option.value parent_focus ~default:t.real_world.focus in
  let aids = List.map (fun a -> mint_aid t a) add in
  let new_focus =
    List.fold_left (fun s aid -> Assumption_set.add aid s) parent_focus aids
  in
  let wid = t.next_wid in
  t.next_wid <- wid + 1;
  let cid = cid_of_wid wid in
  let w = {
    wid;
    focus = new_focus;
    kind = `Hypothetical;
    live = true;
    traffic = 0;
    cid;
  } in
  Hashtbl.add t.worlds wid w;
  cid

let world_of_cid t cid =
  let found = ref None in
  Hashtbl.iter (fun _ w -> if w.cid = cid then found := Some w) t.worlds;
  !found

(* True iff [ctx_id] resolves to a live world.  Returns false for
   unknown ctx_ids (treated as demoted by callers) and for worlds whose
   [live] flag is false (the §7.3 K-cap demotion outcome).  Used by
   [Defaults.fire] for the F_ctx_demoted pre-flight per §9.1. *)
let world_is_live t ctx_id =
  match world_of_cid t ctx_id with
  | None -> false
  | Some w -> w.live

(* §7.3: splice an aid into a hypothetical world's focus.  Used by
   [Defaults.fire] when ctx is Hypothetical: the aid is minted with
   [Hypothetical ctx.cid] tag (so add_assumption skips Real focus per
   I-ATMS-4) and must then be threaded into the matching hypothetical
   world's focus so queries from that world see the consequent.

   No-op if no world has that ctx_id (caller should not have constructed
   a fire request for an unknown context). *)
let add_to_world_focus t ~ctx_id ~aid =
  match world_of_cid t ctx_id with
  | None -> ()
  | Some w -> w.focus <- Assumption_set.add aid w.focus

(* Read accessor so callers (Defaults, falsifier tests) can verify
   assumption.source / .original_source / .confidence directly without
   shimming through label_of.  Returns None on retracted-or-unknown aid. *)
let find_assumption t aid = Hashtbl.find_opt t.assumptions aid

(* world_status: a belief is `Live iff its label has at least one
   inner set [s] consistent with some live world's focus (i.e., focus
   ⊇ s).  Otherwise it's `Demoted (the wid of the most recent demoted
   world whose focus would have made it live). *)
let world_status t bid =
  let lab = label_of t bid in
  let live_match =
    Hashtbl.fold (fun _ w acc ->
      if not acc && w.live
         && List.exists (fun s -> Assumption_set.subset s w.focus) lab
      then true else acc) t.worlds false
  in
  if live_match then `Live
  else
    let demoted_match =
      Hashtbl.fold (fun _ w acc ->
        if not w.live
           && List.exists (fun s -> Assumption_set.subset s w.focus) lab
        then Some w.wid else acc) t.worlds None
    in
    match demoted_match with
    | Some wid -> `Demoted wid
    | None -> `Live   (* unjustified beliefs are reported as Live (no demotion) *)

let label_filter_for t cid =
  fun (lab : label) ->
    require_usable t;
    match world_of_cid t cid with
    | None -> false
    | Some w ->
        (* The same inner set must both fit this world's focus and remain
           consistent with acknowledged revocations. *)
        List.exists (fun s ->
          Assumption_set.subset s w.focus
          && not (Atms_nogood.is_inconsistent t.nogoods s)) lab

(* §7.4 / §16.1: does [lab] retain at least one inner set that is still
   *live*, i.e. not subsumed by a recorded nogood?

   This is a context-free consistency check. [label_filter_for] additionally
   requires the same supporting environment to fit the requested world's
   focus; separate existential tests must not stand in for that predicate.

   The empty label ([Atms_label.empty] = []) has no live inner set and
   returns [false]; the all-empty-inner-set label ([[∅]]) is vacuously
   live (∅ supersets no nogood), matching the "unconditional" Ec events
   the tests install with [label = [Assumption_set.empty]]. *)
let label_has_live_support t (lab : label) : bool =
  List.exists (fun s -> not (Atms_nogood.is_inconsistent t.nogoods s)) lab

(* Diagnostics: rounds and total work consumed by the last successful
   fixed-point recompute.  Deterministic for a fixed rule set. *)
let propagation_rounds t = t.last_propagation_rounds
let propagation_work t = t.last_propagation_work

(* §17.5: deterministic constructors per §7.1 extracted to
   [Atms_testing] in neodymem.atms_testing (M11.7 slice 2b).  Production
   builds no longer carry these test-only constructors. *)
