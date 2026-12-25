(* §9: Defaults engine (M5).

   Reiter defaults `prereq : justification / consequent` projected onto
   the substrate's ATMS+EC surfaces.  M5 ships:

     - the type shape (def, query, scope, fire_failure);
     - a per-substrate registry with [register] and [active_for];
     - [fire] returning a [Result] with a closed fire_failure enum;
     - assumption tagging by ctx kind per I-DEF-1 / I-DEF-3;
     - clean-retract semantics per I-DEF-2 (the override path: caller
       passes the returned [aid] to [Atms.retract_assumption]).

   M5 simplifications (documented; richer paths arrive in later
   milestones):

   - The [consequent] field is a substrate-level
     [{ fluent; kind; value }] record rather than the spec's
     [Neo_d.event_or_fluent] (§4.9), since Neo_d typed values land
     with the extraction pipeline (M9).  An [Init] consequent is the
     overwhelmingly common case for Reiter defaults and is what every
     §22.2 seed produces; [Term] is included for completeness.

   - Prereq + justification queries are [Q_holds | Q_exists | Q_neg
     | Q_and] over [Fluent_pattern.t] but their *evaluator* is not
     wired in M5.  The evaluator needs a richer "world view" surface
     (M9 ingestion + M10 wiring); for M5 [active_for] returns every
     registered default in def_id-lex order so the assumption-tagging
     and override paths can be exercised.  The §22.2 seed loader (M10)
     will consume these queries through a sexp parser; M5 just sketches
     the type shape.

   - Atomic envelope (§7.1, I-DEF-5) is *trivially* atomic at this
     milestone: [fire] does [add_assumption] + [set_label] + [Ec.append]
     none of which raise [Atms_error] for the singleton-aid label
     M5 produces (cross-product is empty, candidate-cap is 4096, both
     are unreachable).  When M9/M10 route fire through [Atms.derive]
     (so nogoods + INNER_SET_CAP + candidate_cap apply), the
     [F_atomic_rollback] cases below become reachable; the constructor
     is shipped now so callers don't see an enum bump later.

   - Defaults firing in [`Hypothetical] contexts splice the freshly-
     minted aid into the matching hypothetical world's focus via
     [Atms.add_to_world_focus] (§7.3).  Without that splice, queries
     from the hypothetical world would not see the consequent because
     [add_assumption] skips Real focus for Hypothetical-tagged aids per
     I-ATMS-4.

   - I-DEF-4 round-determinism (def_id-lex iteration with
     skip-on-inconsistency audits) is structurally honoured by
     [active_for]'s sort, but the round driver itself ("after each
     ingestion call active_for and fire all in lex order, re-checking
     justification before each call") lives in the §10 ingestion
     pipeline (M9+); M5 ships [active_for] + [fire] as the building
     blocks.  *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

type query =
  | Q_holds of Fluent_pattern.t
  | Q_exists of Fluent_pattern.t
  | Q_neg of query
  | Q_and of query * query

type scope =
  | S_global
  | S_episode
  | S_context
  | S_entity_class of string

type consequent_kind = K_init | K_term

type consequent = {
  fluent : Fluent_pattern.t;
  kind   : consequent_kind;
  value  : Ec.value option;
}

type def = {
  def_id        : Atms_types.default_id;
  name          : string;
  prereq        : query;
  justification : query;
  consequent    : consequent;
  scope         : scope;
  parameters    : (string * string) list;
  (* M5 simplification: parameters are stringly typed; the
     [Lambda_rtool.Eval.value] form per §9.1 lands with M6 (the substrate
     ↔ λ-RTool boundary, gated on M5.5 API absorption). *)
}

(* §5.1: bin_io-bearing wire form for [def], used as the [L_default_register]
   payload tail per spec NEODYMEM.md:1236.  The [query], [scope], and
   [consequent] fields embed [Fluent_pattern.t] and [Ec.value] which do not
   carry bin_io derivations; we use [Marshal] for those subterms (matching
   the existing [Skill.serializable] precedent for [fluent_pattern]).
   Marshal is sound here because the bytes never cross the substrate↔library
   boundary; they travel only between [to_serializable] and [of_serializable]
   inside one substrate process or one log file.  The [Audit.event.schema_version]
   bumps in lockstep with the substrate's runtime ABI per §20.3. *)
type def_serializable = {
  def_id_s         : Atms_types.default_id;
  name_s           : string;
  prereq_bytes     : string;     (* Marshal of [query] *)
  justification_bytes : string;  (* Marshal of [query] *)
  consequent_bytes : string;     (* Marshal of [consequent] *)
  scope_bytes      : string;     (* Marshal of [scope] *)
  parameters_s     : (string * string) list;
} [@@deriving bin_io, sexp]

let marshal_to_string (x : 'a) : string =
  Bytes.to_string (Marshal.to_bytes x [])

let unmarshal_from_string (s : string) : 'a =
  Marshal.from_string s 0

let def_to_serializable (d : def) : def_serializable = {
  def_id_s            = d.def_id;
  name_s              = d.name;
  prereq_bytes        = marshal_to_string d.prereq;
  justification_bytes = marshal_to_string d.justification;
  consequent_bytes    = marshal_to_string d.consequent;
  scope_bytes         = marshal_to_string d.scope;
  parameters_s        = d.parameters;
}

let def_of_serializable (s : def_serializable) : (def, string) result =
  try
    Ok {
      def_id        = s.def_id_s;
      name          = s.name_s;
      prereq        = (unmarshal_from_string s.prereq_bytes : query);
      justification = (unmarshal_from_string s.justification_bytes : query);
      consequent    = (unmarshal_from_string s.consequent_bytes : consequent);
      scope         = (unmarshal_from_string s.scope_bytes : scope);
      parameters    = s.parameters_s;
    }
  with exn ->
    Error ("def_of_serializable: " ^ Printexc.to_string exn)

type atomic_rollback_cause =
  | RC_candidate_cap_inner
  | RC_atms_memory_inner
  | RC_nogood_inner
  | RC_belief_cap_inner
  | RC_other

type fire_failure =
  | F_prereq_unmet
  | F_justification_inconsistent
  | F_ctx_demoted
  | F_belief_cap
  | F_atms_memory_exhausted
  | F_episode_not_open
  | F_entity_brand_changed
  | F_candidate_cap
  | F_nogood
  | F_atomic_rollback of atomic_rollback_cause

(* Per-substrate registry.  The §9.1 spec text uses [val register : def
   -> unit] (module-level state); we use an explicit handle so I-DEF-4
   tests (two substrates with defaults registered in opposite order)
   can construct each registry independently; with module-level
   mutable state the test would have to fork OS-level processes.
   Substrate boot wires a single registry and threads it through the
   Api.t handle (M10). *)
type registry = {
  defs : (Atms_types.default_id, def) Hashtbl.t;
}

let create () = {
  defs = Hashtbl.create 16;
}

exception Defaults_duplicate_id of Atms_types.default_id

let register r d =
  if Hashtbl.mem r.defs d.def_id then
    raise (Defaults_duplicate_id d.def_id);
  Hashtbl.add r.defs d.def_id d

let all r : def list =
  Hashtbl.fold (fun _ d acc -> d :: acc) r.defs []
  |> List.sort (fun a b -> String.compare a.def_id b.def_id)

(* §9.2: returns defaults sorted lexicographically by [def_id].  M5
   does not yet evaluate prereq/justification (the full query evaluator
   is M9+); the round driver in ingestion will fold this list and call
   [fire] in order, skipping defaults whose justification became
   inconsistent due to an earlier-in-the-round firing. *)
let active_for r ~ctx_kind:_ ~ctx_id:_ ~at:_ : def list =
  all r

(* §9.2 fire.

   Wire:
     0. Pre-flight: [ctx_id] must resolve to a *live* focused world
        (via [Atms.world_is_live]).  An unknown or demoted ctx returns
        [Error F_ctx_demoted] before any state mutates.  Without this,
        a default fired into a demoted world would mint an aid + bid
        whose consequent is invisible from any live world; a silent
        leak that costs §19.2 budget without benefit.
     1. Mint an assumption tagged by ctx kind via
        [Atms.assumption_of_default]: the constructor enforces:
          source = Hypothetical ctx_id  (if ctx_kind = `Hypothetical)
                 | Default d.def_id     (if ctx_kind = `Real)
          original_source = Default d.def_id   (always; preserves
                            lineage through commit per I-HYP-3, *and*
                            doubles as the §9.2 metadata.via_default
                            carrier; see assumption_of_default's
                            inline note).
     2. Call [Atms.add_assumption], which threads Real-tagged sources
        into Real focus and skips Hypothetical-tagged ones.
     3. For [`Hypothetical] firings, splice the new aid into the
        matching hypothetical world's focus so queries from that world
        see the consequent.
     4. Mint a fresh belief_id, set its label to {{aid}} via
        [Atms.set_label] (M9+ will route this through [Atms.derive] so
        nogoods/INNER_SET_CAP/candidate_cap apply uniformly), and
        append a corresponding Ec.event with that label.
     5. Return [Ok (bid, aid)].  The [aid] is what the caller passes to
        [Atms.retract_assumption] for I-DEF-2 (override clean retract).

   Atomic at M5 because none of steps 1-4 fail at this milestone (the
   singleton-aid label has zero cross-product width and trivially-empty
   nogood overlap).  When M9/M10 route fire through [Atms.derive], the
   [F_atomic_rollback] cases become reachable and the body grows a
   try/with envelope. *)
let fire _r d
    ~atms ~ec ~ctx_kind ~ctx_id
    : (Id.belief_id * Atms.assumption_id, fire_failure) Result.t =
  if not (Atms.world_is_live atms ctx_id) then
    Error F_ctx_demoted
  else begin
    let a =
      Atms.assumption_of_default ~ctx_kind ~ctx_id
        ~def_id:d.def_id ~confidence:1.0
    in
    let aid = Atms.add_assumption atms a in
    (match ctx_kind with
     | `Hypothetical -> Atms.add_to_world_focus atms ~ctx_id ~aid
     | `Real -> ());
    let bid = Id.fresh () in
    let label = [Assumption_set.of_list [aid]] in
    Atms.set_label atms bid label;
    let event : Ec.event = {
      event_id = bid;
      kind = (match d.consequent.kind with
              | K_init -> Ec.Init
              | K_term -> Ec.Term);
      fluent = d.consequent.fluent;
      value  = d.consequent.value;
      at     = Time.now ();
      ctx    = ctx_id;
      label;
    } in
    Ec.append ec event;
    Ok (bid, aid)
  end

(* §17.5: adversarial Defaults constructors extracted to
   [Defaults_testing] in neodymem.defaults_testing (M11.7 slice 2b). *)
