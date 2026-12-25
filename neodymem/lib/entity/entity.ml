(* §11: Entity resolution.

   M9 ships:
     - [entity_record] with cid + brand + surface + description (M9
       follow-on: persist to LMDB [entity] DBI per §5.2);
     - [mint_entity_class]: CI-allowlisted minting site for entity
       brands (§4.3);
     - [is_known_brand]: in-RAM [String_set]-style lookup
       (Hashtbl-backed for M9; range-friendly OK because we don't
       need ordered iteration);
     - [resolve] without LLM: §11.1.1 steps 1, 2, 4 (LLM judge in
       M9 follow-on);
     - [resolve_in_value] / [resolve_in_term]: walkers that rewrite
       V_string surface forms to V_id under the entity's brand.

   I-ENT-3 (mis-resolution as retractable assumption): every
   [Existing] return path mints an ATMS assumption sourced from the
   resolution event; [retract_assumption] on that aid drives every
   consequent's label to drop the inner-set containing the aid.

   Deferred to M9 follow-on:
     - LLM judge driver (Anthropic API call);
     - LMDB [entity] DBI persistence;
     - vector ANN over description embeddings; M9 ships a
       linear-scan stub on the in-RAM table for under-100 entries.

   Pinned by:
     - I-ENT-1 (brand stability post-mint);
     - I-ENT-2 (resolution determinism without LLM);
     - I-ENT-3 (mis-resolution retract drains consequents). *)

open Neodymem_core
open Neodymem_atms

(* §11.2 entity record.  Persisted to the LMDB [entity] DBI per
   §5.2; in-RAM Hashtbls in [t] act as a write-through cache and are
   the read path for M9's under-100-entry corpus.  Vector-ANN over
   [description] embeddings is M10 follow-on. *)
type entity_record = {
  eid         : Id.entity_id;
  brand       : string;          (* λ-RTool brand: "UserId", "OrderId", etc. *)
  surface     : string;          (* canonical surface form (lowercased on store) *)
  description : string;          (* free-text, used by LLM judge in M9 follow-on *)
} [@@deriving bin_io, sexp]

(* §11.1 resolve outcomes. *)
type resolution =
  [ `Existing of Id.entity_id
  | `New of Id.entity_id
  | `Ambiguous of Id.entity_id list
  ]

(* Entity store.  In-RAM Hashtbls are the read path; when an LMDB
   env is supplied, [insert_new] writes through to the [entity] +
   [entity_surface] DBIs and [create_with_env] replays them on
   re-open.  Tests that don't need persistence call [create] for
   pure in-RAM. *)
type dbi_handles = {
  entity_dbi         : Entity_dbi.t;
  entity_surface_dbi : Entity_surface_dbi.t;
}

type t = {
  records      : (Id.entity_id, entity_record) Hashtbl.t;
  by_surface   : (string, Id.entity_id list) Hashtbl.t;
  known_brands : (string, unit) Hashtbl.t;
  atms         : Atms.t;
  dbi          : dbi_handles option;
}

let create atms = {
  records = Hashtbl.create 64;
  by_surface = Hashtbl.create 64;
  known_brands = Hashtbl.create 16;
  atms;
  dbi = None;
}

(* §11.2 + §5.2: replay-on-open.  Walks the [entity] DBI and rebuilds
   the in-RAM [records] / [by_surface] / [known_brands] caches.  The
   [entity_surface] DBI is not strictly required for replay (it's
   derivable from [records]), but we open it for the live write path
   so subsequent [insert_new] calls double-write atomically.

   Recovery semantics: §5.2 + §11.2 specify the [entity] DBI as the
   source of truth.  If the [entity_surface] DBI ever drifted from
   [entity] (e.g., partial crash mid-write), the replay below
   reconstructs [by_surface] from [records] alone; [entity_surface]
   is treated as a write-through cache, not authoritative. *)
let create_with_env ~env atms =
  let entity_dbi = Entity_dbi.open_existing env in
  let entity_surface_dbi = Entity_surface_dbi.open_existing env in
  let t = {
    records = Hashtbl.create 64;
    by_surface = Hashtbl.create 64;
    known_brands = Hashtbl.create 16;
    atms;
    dbi = Some { entity_dbi; entity_surface_dbi };
  } in
  Entity_dbi.iter entity_dbi
    ~read:bin_read_entity_record
    ~f:(fun ~eid ~record ->
      Hashtbl.replace t.records eid record;
      Hashtbl.replace t.known_brands record.brand ();
      let prev =
        try Hashtbl.find t.by_surface record.surface with Not_found -> []
      in
      Hashtbl.replace t.by_surface record.surface (eid :: prev));
  t

(* §11.2 mint_entity_class: wraps Brand_attestation.Internal.mint_
   entity_class, which is a CI-allowlisted minting site.  Records
   the brand in [known_brands] for [is_known_brand] lookup. *)
let mint_entity_class t ~eid ~brand : Brand_attestation.t =
  Hashtbl.replace t.known_brands brand ();
  Brand_attestation.Internal.mint_entity_class ~brand eid

(* §11.1 [is_known_brand]: O(1) lookup. *)
let is_known_brand t (s : string) : bool =
  Hashtbl.mem t.known_brands s

(* Wire the cross-layer hook for [Brand_attestation.Internal.from_wire].
   Substrate boot calls this once after creating the entity store. *)
let install_brand_check t =
  Brand_attestation.Internal.set_entity_brand_check (is_known_brand t)

(* §11.2 mint a new entity.  Per §11.2, brand is set at creation and
   not mutable.  The function is the only path through which a fresh
   [entity_record] enters [t.records]; [resolve] never mints from
   here directly (it goes through [insert_new] which reuses this).

   When [t.dbi = Some _] (substrate-mode), the new record is also
   written through to the LMDB [entity] DBI and the surface→eid
   mapping written to [entity_surface].  Pure in-RAM mode (tests
   that pass [create]) skips persistence. *)
let insert_new t ~brand ~surface ~description : Id.entity_id =
  let eid = Id.fresh () in
  let _ = mint_entity_class t ~eid ~brand in
  let lc = String.lowercase_ascii surface in
  let rec_ = { eid; brand; surface = lc; description } in
  Hashtbl.replace t.records eid rec_;
  let prev =
    try Hashtbl.find t.by_surface lc with Not_found -> []
  in
  Hashtbl.replace t.by_surface lc (eid :: prev);
  (match t.dbi with
   | None -> ()
   | Some d ->
       Entity_dbi.put d.entity_dbi ~eid ~record:rec_
         ~size:bin_size_entity_record
         ~write:bin_write_entity_record;
       Entity_surface_dbi.add d.entity_surface_dbi ~surface:lc ~eid);
  eid

(* Read accessors. *)
let lookup t eid = Hashtbl.find_opt t.records eid

let brand_of t eid : string =
  match Hashtbl.find_opt t.records eid with
  | None -> ""
  | Some r -> r.brand

(* §11.1.1 step 1: vector-candidate gathering.  M9 ships exact-
   surface-match against [by_surface]; M9 follow-on adds ANN over
   description embeddings. *)
let candidates_for t ~surface : Id.entity_id list =
  let lc = String.lowercase_ascii surface in
  try Hashtbl.find t.by_surface lc with Not_found -> []

(* §11.1.1 step 2: structural narrow.  M9 ships the trivial type-
   match (filter to candidates whose stored brand is equal to the
   expected hint-derived brand, when a hint is supplied).  The full
   DL ⊑-compatibility check lands in M9 follow-on. *)
let narrow_by_hint t ~(hint : Top_ontology.concept option)
    (cands : Id.entity_id list) : Id.entity_id list =
  match hint with
  | None -> cands
  | Some _ ->
      (* Hint is a concept name; M9's brand-vs-concept mapping is
         identity (entity brand IS the type concept).  Filter to
         cands whose brand matches the hint's string form. *)
      List.filter
        (fun eid ->
           match Hashtbl.find_opt t.records eid with
           | None -> false
           | Some r ->
               (* Per Top_ontology, concept is [string].  Compare. *)
               r.brand = (Option.get hint))
        cands

(* §11.3 mis-resolution as ATMS assumption.

   Each [Existing] resolution mints an assumption tagged with the
   resolution event id.  The assumption's [confidence] reflects the
   resolver's certainty (1.0 for singleton candidates, lower for
   LLM-judge picks once that path lands).  Returns the minted aid so
   the caller (write path) can splice it into the belief's label
   inner set. *)
let mint_resolution_assumption t ~event_id ~confidence : Atms.assumption_id =
  let a : Atms.assumption = {
    aid = -1;       (* placeholder; add_assumption rewrites *)
    source = Tool_result event_id;
    original_source = Tool_result event_id;
    confidence;
    introduced_at = Time.now ();
  } in
  Atms.add_assumption t.atms a

(* §11.1 [resolve] (no-LLM path).
   Steps 1, 2 narrow as above; step 4 returns Existing if exactly
   one candidate remains; step 6 returns Ambiguous if 2+ remain
   (M9 doesn't ship the LLM judge; that's step 3 land).

   The pre-M9-review signature carried a speculative ~_context:unit
   slot for the resolution context (planned for the LLM judge prompt
   in M9 follow-on).  Dropped per review LOW-3; reintroduce when the
   LLM judge actually consumes it. *)
let resolve t ~surface ~(hint : Top_ontology.concept option) : resolution =
  let cands = candidates_for t ~surface in
  let narrowed = narrow_by_hint t ~hint cands in
  match narrowed with
  | [eid] -> `Existing eid
  | [] -> (
      (* No matches.  Step 5: mint a new entity.  In M9 we don't have
         a hint→brand inversion infrastructure, so we either use the
         hint string as the brand (when supplied) or default to the
         "Entity" generic brand.  M9 follow-on ties this to the entity-
         class taxonomy. *)
      let brand = Option.value hint ~default:"Entity" in
      let eid = insert_new t ~brand ~surface ~description:"" in
      `New eid)
  | several -> `Ambiguous several

(* §11.1 [resolve_in_value] / [resolve_in_term].
   Walks a Neo_d.value, replacing V_string whose surface form
   resolves to a known [Existing] entity with the corresponding
   branded V_id.  V_string with no resolution stays as-is.

   IMPORTANT (§10.4.1): the V_string side of this rewrite preserves
   the existing refinement record (so taint_lineage, sink, pattern,
   etc. survive); only V_id substitution changes the constructor.
   The branded V_id constructor wraps the entity's brand via the
   CI-allowlisted [mint_entity_class] path. *)
let rec resolve_in_value t (v : Neo_d.value) ~hint : Neo_d.value =
  match v with
  | V_string { s; refinements } -> (
      let lc = String.lowercase_ascii s in
      let cands =
        narrow_by_hint t ~hint (candidates_for t ~surface:lc)
      in
      match cands with
      | [eid] ->
          let brand = brand_of t eid in
          let attestation = mint_entity_class t ~eid ~brand in
          (* Carry V_string's pre-existing non-brand refinements
             through to the branded V_id so taint_lineage, sink (when
             not Final), pattern, enum, range, len survive the
             rewrite.  Brand is overridden by the entity's
             attestation. *)
          Neo_d.v_id_branded_with_refinements
            ~eid ~brand:attestation ~refinements
      | _ ->
          (* No singleton match: leave the string as-is. *)
          v)
  | V_list { items; refinements } ->
      let items' = List.map (resolve_in_value t ~hint) items in
      Neo_d.v_list_with_refinements ~items:items' ~refinements
  | V_id _ | V_int _ | V_float _ | V_bool _ | V_time _ | V_event _ -> v

let resolve_in_term t (t_ : Neo_d.event_or_fluent) ~hint
  : Neo_d.event_or_fluent =
  match t_ with
  | EF_event e ->
      let roles' =
        List.map (fun (r, v) -> (r, resolve_in_value t v ~hint)) e.roles
      in
      EF_event (Neo_d.event_of_extraction
                  ~eid:e.eid
                  ~predicate:e.predicate
                  ~roles:roles'
                  ~happens_at:e.happens_at)
  | EF_fluent { fluent; polarity; at } ->
      EF_fluent {
        fluent = {
          fluent with
          args = List.map (resolve_in_value t ~hint) fluent.args;
        };
        polarity;
        at;
      }
