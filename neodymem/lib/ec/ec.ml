(* §6: Event Calculus engine (in-memory M1).

   Implements the discrete-time form (§6.1):
     Initiates(e, f, t)  - event e initiates fluent f at time t
     Terminates(e, f, t); event e terminates fluent f at time t
     HoldsAt(f, t)       - fluent f holds at time t (frame default §6.1)

   M1 keeps the event log in-memory; the LMDB-backed [fluent_idx] DBI
   per §5.2 lands in M2.  [canonical_dump] emits a deterministic byte
   form for I-EC-2 replay equivalence. *)

open Neodymem_core

type predicate_kind = Init | Term

type value = V_string of string | V_int of int64 | V_bool of bool
[@@deriving bin_io, sexp]

type event = {
  event_id  : Id.event_id;
  kind      : predicate_kind;
  fluent    : Fluent_pattern.t;
  value     : value option;       (* Init may carry a value; Term carries None *)
  at        : Time.t;
  ctx       : Id.context_id;      (* the context this event is associated with *)
  label     : Atms.label;         (* the assumption label under which this event was asserted *)
}

type t = {
  mutable events : event list;
  (* Worlds belong to the ATMS engine; [Ec.t] holds a back-reference
     to the engine so [holds_now] can consult focused worlds for the
     label-filter check. *)
  atms : Atms.t;
}

(** Additive query result for context-aware callers.  [holds_now] remains the
    compatibility API and intentionally collapses all non-supported states to
    [None].  This result keeps termination, missing evidence, context
    lifecycle, inconsistency, and bounded incompleteness distinguishable. *)
type query_result =
  | Supported of value
  | Terminated
  | Unknown
  | Unknown_context
  | Demoted_context
  | Inconsistent_context
  | Incomplete

let create atms = { events = []; atms }

let predicate_to_string = function
  | Init -> "Init"
  | Term -> "Term"

(* Append an event.  We do NOT sort on insert; sorting happens in
   [holds_at] / [valid_range] / [canonical_dump]. *)
let append t (e : event) = t.events <- e :: t.events

(* Filter events relevant to a fluent under a context's focus.

   The ctx-focus filter implements the §7.1 [label_filter_for] check:
   an event is visible from [ctx] iff at least one inner set of its
   label is a subset of [ctx]'s focus (i.e., the event's justification
   set is contained in the world's assumption set).

   §7.4 / §16.1 retract clipping.  Focus membership alone is not enough:
   the Real world is exempt from demotion on retract (§7.3), so a
   retracted memory's assumption stays in Real's focus and its Ec event
   would still pass [label_filter_for].  We additionally require the
   event's label to retain *live support*; at least one inner set that
   is not subsumed by a recorded nogood.  [retract] records a singleton
   nogood {[aid]} for the dropped assumption, so the Init event it
   installed is no longer visible to [holds_at] / [valid_range], which
   clips the fluent's timeline contribution natively.  Multi-support is
   respected for free: a fluent initiated by two memories has two
   independent Init events (distinct aids); retracting one leaves the
   other's Init live, so [holds_now] stays true until *both* are
   retracted.  Because the nogood is persisted and re-recorded on replay
   (the §5.3 [L_retract] payload drives [retract_assumption_at]), the
   clipping survives a daemon restart. *)
let visible_in_ctx atms ctx (e : event) : bool =
  let filter = Atms.label_filter_for atms ctx in
  filter e.label && Atms.label_has_live_support atms e.label

(* §6.3 holds_at: walk events of matching fluent, filter by ctx,
   return Init-value if the most recent (Init|Term) was Init.  Tie-
   break by Time.compare's lex on (ns, seq). *)
let holds_at t (p : Fluent_pattern.t) ~at ~ctx : value option =
  let h = Fluent_pattern.canonical_hash p in
  let candidates =
    List.filter
      (fun e ->
         Fluent_pattern.canonical_hash e.fluent = h
         && Time.compare e.at at <= 0
         && visible_in_ctx t.atms ctx e)
      t.events
  in
  let sorted =
    List.sort (fun a b -> Time.compare b.at a.at) candidates  (* newest first *)
  in
  match sorted with
  | [] -> None
  | latest :: _ ->
      (match latest.kind with
       | Init -> latest.value
       | Term -> None)

let holds_now t p ~ctx =
  holds_at t p ~at:(Time.now ()) ~ctx

(** Context-aware current truth query.  Candidate filtering, including context
    and live-support filtering, happens before [scan_budget] is applied.  Thus
    unrelated hypothetical events cannot turn a completed Real query into an
    incomplete one.  A budget counts matching visible events, not all events
    in the log. *)
let query_now ?scan_budget t (p : Fluent_pattern.t) ~ctx : query_result =
  let context_status =
    match Atms.world_of_cid t.atms ctx with
    | None -> `Unknown
    | Some w when not w.live -> `Demoted
    | Some w ->
        (* Real retains revoked aids for historical bookkeeping.  Those aids
           must be excluded by [visible_in_ctx], rather than turning the Real
           query into a context-level inconsistency. *)
        let active_focus =
          Hashtbl.fold (fun aid () focus -> Assumption_set.remove aid focus)
            t.atms.retracted_aids w.focus
        in
        if Atms_nogood.is_inconsistent t.atms.nogoods active_focus
        then `Inconsistent
        else `Live
  in
  match context_status with
  | `Unknown -> Unknown_context
  | `Demoted -> Demoted_context
  | `Inconsistent -> Inconsistent_context
  | `Live ->
      let at = Time.now () in
      let h = Fluent_pattern.canonical_hash p in
      let candidates =
        List.filter
          (fun e ->
             Fluent_pattern.canonical_hash e.fluent = h
             && Time.compare e.at at <= 0
             (* Real events are inherited by focused hypothetical worlds;
                events authored in another hypothetical world are isolated
                for this additive context-aware API. *)
             && (e.ctx = ctx || e.ctx = Atms.real_context_id)
             && visible_in_ctx t.atms ctx e)
          t.events
      in
      (match scan_budget with
       | Some n when n < 0 -> Incomplete
       | Some n when List.length candidates > n -> Incomplete
       | _ ->
           match List.sort (fun a b -> Time.compare b.at a.at) candidates with
           | [] -> Unknown
           | latest :: _ ->
               match latest.kind, latest.value with
               | Init, Some value -> Supported value
               | Init, None -> Unknown
               | Term, _ -> Terminated)

(* §6.3 valid_range: maximal intervals where the pattern was
   continuously holding under [ctx]'s focus.  Walks events oldest-to-
   newest; opens an interval at each Init, closes at next Term, emits
   on close.  Open interval at end uses Time.now as upper bound. *)
let valid_range t (p : Fluent_pattern.t) ~ctx : Time.interval list =
  let h = Fluent_pattern.canonical_hash p in
  let candidates =
    List.filter
      (fun e ->
         Fluent_pattern.canonical_hash e.fluent = h
         && visible_in_ctx t.atms ctx e)
      t.events
  in
  let sorted =
    List.sort (fun a b -> Time.compare a.at b.at) candidates  (* oldest first *)
  in
  let now = Time.now () in
  let intervals, open_at =
    List.fold_left
      (fun (acc, open_at) e ->
         match e.kind, open_at with
         | Init, None -> (acc, Some e.at)
         | Init, Some _ -> (acc, open_at)   (* still open; ignore re-init *)
         | Term, Some lo ->
             ({ Time.lo; hi = e.at } :: acc, None)
         | Term, None -> (acc, None))
      ([], None) sorted
  in
  let intervals =
    match open_at with
    | Some lo -> { Time.lo; hi = now } :: intervals
    | None -> intervals
  in
  List.rev intervals

(* §6.5 / I-EC-2 canonical_dump: deterministic byte form for replay
   equivalence checks.  Sorts events by (canonical_hash, ctx, Time.compare),
   then emits a fixed layout per event.  [ctx] is part of the per-event
   sort key and the per-event bytes so two events differing only in [ctx]
   produce distinct canonical bytes (semantic isolation across worlds). *)
let canonical_dump t : Bytes.t =
  let sorted =
    List.sort
      (fun a b ->
         let h_a = Fluent_pattern.canonical_hash a.fluent in
         let h_b = Fluent_pattern.canonical_hash b.fluent in
         let c = compare h_a h_b in
         if c <> 0 then c
         else
           let c = compare a.ctx b.ctx in
           if c <> 0 then c else Time.compare a.at b.at)
      t.events
  in
  let buf = Buffer.create 1024 in
  Buffer.add_string buf "EC-DUMP\x02";
  let n_events = List.length sorted in
  let nbuf = Bytes.create 8 in
  Bytes.set_int64_le nbuf 0 (Int64.of_int n_events);
  Buffer.add_bytes buf nbuf;
  List.iter (fun (e : event) ->
    Buffer.add_string buf (Fluent_pattern.canonical_hash e.fluent);
    Buffer.add_char buf (match e.kind with Init -> 'I' | Term -> 'T');
    let tbuf = Bytes.create 12 in
    Bytes.set_int64_le tbuf 0 e.at.ns;
    Bytes.set_int32_le tbuf 8 (Int32.of_int e.at.seq);
    Buffer.add_bytes buf tbuf;
    (* ctx as length-prefixed bytes so two ctxs of distinct lengths
       cannot coincide on the byte stream. *)
    let ctxlen = Bytes.create 4 in
    Bytes.set_int32_le ctxlen 0 (Int32.of_int (String.length e.ctx));
    Buffer.add_bytes buf ctxlen;
    Buffer.add_string buf e.ctx;
    let vbuf =
      match e.value with
      | None -> Bytes.of_string "\x00"
      | Some (V_string s) ->
          let b = Bytes.create (5 + String.length s) in
          Bytes.set b 0 '\x01';
          Bytes.set_int32_le b 1 (Int32.of_int (String.length s));
          Bytes.blit_string s 0 b 5 (String.length s);
          b
      | Some (V_int i) ->
          let b = Bytes.create 9 in
          Bytes.set b 0 '\x02';
          Bytes.set_int64_le b 1 i;
          b
      | Some (V_bool b') ->
          let b = Bytes.create 2 in
          Bytes.set b 0 '\x03';
          Bytes.set b 1 (if b' then '\x01' else '\x00');
          b
    in
    Buffer.add_bytes buf vbuf;
    (* Label canonical bytes: we use Atms_label.canonicalize then
       per-inner-set canonical_hash to keep the dump independent of
       aid-allocation order. *)
    let canon = Atms_label.canonicalize e.label in
    let n_inner = List.length canon in
    let n = Bytes.create 4 in
    Bytes.set_int32_le n 0 (Int32.of_int n_inner);
    Buffer.add_bytes buf n;
    List.iter (fun s ->
      Buffer.add_string buf (Assumption_set.canonical_hash s)
    ) canon
  ) sorted;
  Buffer.to_bytes buf

let event_count t = List.length t.events
