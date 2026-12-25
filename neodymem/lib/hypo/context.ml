(* §4.5: Contexts (hypothetical / real).

   The runtime [Context.t] adds a [label_filter] closure that is rebuilt
   every time a [serializable] is loaded.  All in-memory engine code
   (§6.3, §7, §15) operates on [t]; the log/LMDB layer round-trips
   [serializable].  [label_filter] is a function value and is *not*
   Bin_prot-able by design; reconstructing it on load is cheap.

   Spec deviation (justified): the spec writes [val real : t], but a
   bare [Context.t] cannot carry a meaningful [label_filter] without an
   [Atms.t] handle.  This implementation takes [val real : Atms.t -> t]
   and [val fork_hypothetical : parent:t -> atms:Atms.t -> add:_ -> t]
   to thread the engine through builders, avoiding global mutable
   engine state.  The serializable shape is unaffected and Bin_prot
   round-trip continues to work per I-CTX-1.

   Pinned by I-CTX-1 (parent chain acyclic; kind immutable through
   Bin_prot; brand bijection on the closed set; label_filter rebuilt on
   of_serializable). *)

open Neodymem_core
open Neodymem_atms

type kind = Real | Hypothetical [@@deriving bin_io, sexp]

(* The serializable shape: Bin_prot-able, what gets written to LMDB
   and the log.  No closures, no Hashtbls, no functions. *)
type serializable = {
  cid    : Id.context_id;
  kind   : kind;
  parent : Id.context_id option;
  focus  : Assumption_set.t;
} [@@deriving bin_io, sexp]

(* The runtime shape.  Records carry a [label_filter] closure that
   captures an [Atms.t] reference; this closure is *never* serialized.
   The [private] modifier in the .mli prevents extension constructors
   from forging a [t] without going through [of_serializable] /
   [fork_hypothetical] / [real]. *)
type t = {
  cid          : Id.context_id;
  kind         : kind;
  parent       : Id.context_id option;
  focus        : Assumption_set.t;
  label_filter : Atms_label.t -> bool;
}

(* λ-RTool surface Brand mapping (§15.1).  Bijection on the closed
   set {Real, Hypothetical} ↔ {"RealContext", "HypotheticalContext"};
   neither direction is partial on its closed domain. *)
let brand_of_kind = function
  | Real -> "RealContext"
  | Hypothetical -> "HypotheticalContext"

let kind_of_brand = function
  | "RealContext" -> Some Real
  | "HypotheticalContext" -> Some Hypothetical
  | _ -> None

let to_serializable (c : t) : serializable =
  { cid = c.cid; kind = c.kind; parent = c.parent; focus = c.focus }

let of_serializable (s : serializable) (atms : Atms.t) : t =
  {
    cid    = s.cid;
    kind   = s.kind;
    parent = s.parent;
    focus  = s.focus;
    (* Rebuild the label_filter from the live engine.  This is the
       I-CTX-1 (label_filter rebuilt) path. *)
    label_filter = Atms.label_filter_for atms s.cid;
  }

let real (atms : Atms.t) : t =
  let cid = Atms.real_context_id in
  {
    cid;
    kind   = Real;
    parent = None;
    focus  = Assumption_set.empty;
    label_filter = Atms.label_filter_for atms cid;
  }

let id_of (c : t) : Id.context_id = c.cid

(* [of_id]: M8 ships the structural shape (resolves a cid against the
   live engine's worlds table).  In M9+ this also consults the LMDB
   contexts DBI for archived/demoted contexts.  Failure cases per spec:
   [Unknown_context_id] (no such cid in any live world or archive),
   [Context_demoted] (cid was demoted to flat archive form). *)
let of_id (cid : Id.context_id) (atms : Atms.t)
  : (t, Neodymem_error.t) Result.t =
  if cid = Atms.real_context_id then
    Ok (real atms)
  else
    match Atms.world_of_cid atms cid with
    | None -> Error (Unknown_context_id { cid })
    | Some w when not w.live ->
        Error (Context_demoted { cid; demoted_at = Time.now () })
    | Some w ->
        let kind = match w.kind with
          | `Real -> Real | `Hypothetical -> Hypothetical
        in
        (* Atms.world has no parent pointer, so M8 [of_id] cannot
           reconstruct multi-level parent chains.  For Real this is
           [None]; for any Hypothetical we default to Real (the
           parent is correct for single-level forks).  M9 wires the
           LMDB contexts DBI per §5.2 which persists the parent
           link; downstream callers needing nested-fork [of_id]
           should not rely on this M8 stub. *)
        let parent =
          if kind = Real then None else Some Atms.real_context_id
        in
        Ok {
          cid;
          kind;
          parent;
          focus = w.focus;
          label_filter = Atms.label_filter_for atms cid;
        }

(* [fork_hypothetical]: §4.5 / §15.3.  Calls [Atms.fork_focus] to
   produce a new context_id with [add]'s aids spliced into the parent
   focus, then constructs a fresh [t] with [kind = Hypothetical] and
   [parent = Some parent.cid]. *)
let fork_hypothetical ~(parent : t) ~(atms : Atms.t)
                      ~(add : Atms.assumption list) : t =
  let cid = Atms.fork_focus ~parent_focus:parent.focus atms ~add in
  match Atms.world_of_cid atms cid with
  | None ->
      (* Cannot happen: fork_focus just minted this world. *)
      failwith "Context.fork_hypothetical: fork_focus returned dangling cid"
  | Some w ->
      {
        cid;
        kind   = Hypothetical;
        parent = Some parent.cid;
        focus  = w.focus;
        label_filter = Atms.label_filter_for atms cid;
      }

(* §17.5: adversarial Context constructors extracted to
   [Context_testing] in neodymem.hypo_testing (M11.7 slice 2b). *)
