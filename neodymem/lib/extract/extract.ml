(* §10: Extraction pipeline.

   M9 ships the substrate-side foundation:
     - input/result types (§10.1);
     - AMR → neo-D normalizer with the §10.2 role mapping;
     - §10.4.1 sanitizer (force pred_brand=None, refinement.brand=None,
       Final-sink rejection on extraction-produced values);
     - §10.4 routing decision (AMR threshold = 0.8, weak threshold = 0.6,
       LLM × 0.7 self-score discount);
     - §10.5 weak-assumption tag classification.

   Deferred to follow-on M9 work (per §20.2, §20.3):
     - the AMRBART Python sidecar process supervisor and the JSON wire
       protocol to it;
     - the Anthropic Messages API LLM-fallback driver;
     - the 50-verb-frame labeled corpus authoring (§17.4 reserved
       under [test/corpus/extract/roles/] in M9 follow-on).

   Pinned by:
     - I-EXT-1 (canonical normalization deterministic);
     - I-EXT-2 (confidence floor: result.confidence ≤ parser_confidence);
     - I-EXT-3 (role mapping fidelity on the corpus);
     - I-EXT-4 (LLM-fallback weak tagging: confidence < 0.8). *)

open Neodymem_core

(* §10.1 input/result. *)

type input = {
  utterance : string;
  hint      : Top_ontology.concept option;
}

type result = {
  term          : Neo_d.event_or_fluent;
  confidence    : float;
  source        : Atms_types.assumption_source;   (* always Extraction _ *)
  surface_spans : (int * int) list;
}

(* §10.4 routing constants. *)
let amr_strong_threshold = 0.8
let amr_weak_threshold   = 0.6
let llm_self_score_discount = 0.7

(* §10.2: internal AMR representation now lives in [Amr_types] so
   the sidecar driver can name it without a [Extract → Amr_driver →
   Extract] cycle.  Re-exported here to preserve [Extract.amr_node /
   Extract.AA_string / …] for existing callers. *)
include Amr_types

(* §10.2 role mapping.  AMR arc labels → Neo_d.role.

   :ARG0 → Actor;     :ARG1 → Patient;    :ARG2 → Recipient;
   :time → Time_role; :location → Location_role.

   Verb-specific PropBank roleset overrides take precedence over the
   default table.  M9 ships the default table; the per-frame override
   table lives alongside the corpus in [test/corpus/extract/roles/]
   (M9 follow-on). *)
let default_role_of_arc : string -> Neo_d.role option = function
  | ":ARG0" -> Some Neo_d.Actor
  | ":ARG1" -> Some Neo_d.Patient
  | ":ARG2" -> Some Neo_d.Recipient
  | ":time" -> Some Neo_d.Time_role
  | ":location" -> Some Neo_d.Location_role
  | _ -> None

(* §10.2 PropBank roleset overrides.  The default :ARG-N table is
   verb-frame-independent, but PropBank rolesets reassign per-verb
   semantics; e.g., motion verbs map :ARG2 to Source rather than
   Recipient, "want-01"'s :ARG1 is a Theme (desideratum) not a
   Patient, "cut-01" uses :ARG2 for the instrument.

   The lookup is two-step: per-frame override first, then default
   table.  This honors §10.2's "verb-frame-dependent; we use PropBank
   rolesets if present" caveat.

   The shipped table covers the canonical divergences from the
   default :ARG-N → Actor/Patient/Recipient mapping.  Deployer-level
   PropBank-derived expansion remains a follow-on (M10 PropBank
   importer); for the M9 in-tree corpus, these five frames
   demonstrate the lookup wiring across each non-default role
   (Theme, Instrument, Source, Goal). *)
let frame_overrides : (string * (string * Neo_d.role) list) list = [
  (* want-01: :ARG1 is the desideratum (Theme), not a Patient. *)
  "want-01", [
    ":ARG0", Neo_d.Actor;
    ":ARG1", Neo_d.Theme;
  ];
  (* rise-01: intransitive change-of-state; :ARG1 is the rising thing
     (Theme), no Actor. *)
  "rise-01", [
    ":ARG1", Neo_d.Theme;
  ];
  (* cut-01: PropBank :ARG2 is the instrument (knife, scissors, …),
     not a Recipient. *)
  "cut-01", [
    ":ARG0", Neo_d.Actor;
    ":ARG1", Neo_d.Patient;
    ":ARG2", Neo_d.Instrument;
  ];
  (* go-02: PropBank motion frame; :ARG2 = start point (Source),
     :ARG4 = end point (Goal). *)
  "go-02", [
    ":ARG0", Neo_d.Actor;
    ":ARG2", Neo_d.Source;
    ":ARG4", Neo_d.Goal;
  ];
  (* move-01: motion variant; :ARG2 = start (Source),
     :ARG3 = end (Goal). *)
  "move-01", [
    ":ARG0", Neo_d.Actor;
    ":ARG1", Neo_d.Patient;
    ":ARG2", Neo_d.Source;
    ":ARG3", Neo_d.Goal;
  ];
]

let role_of_arc ~frame_concept arc : Neo_d.role option =
  match List.assoc_opt frame_concept frame_overrides with
  | Some overrides ->
      (match List.assoc_opt arc overrides with
       | Some r -> Some r
       | None -> default_role_of_arc arc)
  | None -> default_role_of_arc arc

(* AMR concept normalization.  PropBank-style "-NN" suffix is stripped
   for the predicate; "-01" / "-02" frame numerals are retained as
   part of the predicate to preserve sense disambiguation (e.g.,
   "buy-01" is distinct from "buy-02"). *)
let predicate_of_concept (concept : string) : string =
  let lc = String.lowercase_ascii concept in
  let len = String.length lc in
  if len > 3 && String.sub lc (len - 3) 3 = "-nn"
  then String.sub lc 0 (len - 3)
  else lc

(* §10.4.1 sanitizer.  Every Neo_d.value produced inside the
   extraction pipeline is reduced to attestation-free form: brand
   stripped, Final-sink stripped, taint_lineage downgraded to
   TL_extraction_stripped. *)
let sanitize_refinement (r : Refinement.t) : Refinement.t =
  let sink_ok =
    match r.sink with
    | Some s when s.position = "Final" -> None     (* §10.4.1: Final stripped *)
    | other -> other
  in
  {
    Refinement.top with
    sink          = sink_ok;
    pattern       = r.pattern;
    enum          = r.enum;
    range         = r.range;
    len           = r.len;
    taint_lineage = Refinement.TL_extraction_stripped;
    (* brand and is_bottom are reset to top values per §10.4.1. *)
  }

let rec sanitize_value (v : Neo_d.value) : Neo_d.value =
  match v with
  | V_id (eid, r) ->
      Neo_d.v_id_with_refinements ~eid ~refinements:(sanitize_refinement r)
  | V_string { s; refinements } ->
      Neo_d.v_string_with_refinements ~s
        ~refinements:(sanitize_refinement refinements)
  | V_int { i; refinements } ->
      Neo_d.v_int_with_refinements ~i
        ~refinements:(sanitize_refinement refinements)
  | V_list { items; refinements } ->
      Neo_d.v_list_with_refinements
        ~items:(List.map sanitize_value items)
        ~refinements:(sanitize_refinement refinements)
  | V_float _ | V_bool _ | V_time _ | V_event _ as v -> v

(* AMR-arg → Neo_d.value, with sanitizer applied.

   Pre-resolution placeholders for [AA_var_ref] / [AA_node] use NUL-
   prefixed sentinels ("\x00amr:var:" / "\x00amr:node:") that cannot
   collide with real AMR concept strings (which never carry NUL bytes
   in PropBank/AMRBART output).  Entity.resolve_in_value treats these
   as opaque surfaces, so the choice of prefix is internal; the
   guarantee is just that no legitimate concept maps to the same
   placeholder. *)
let amr_var_placeholder name = "\x00amr:var:" ^ name
let amr_node_placeholder concept = "\x00amr:node:" ^ concept

let value_of_amr_arg (arg : amr_arg) : Neo_d.value =
  match arg with
  | AA_string s -> sanitize_value (Neo_d.v_string_plain s)
  | AA_int i ->
      sanitize_value (Neo_d.v_int_plain i)
  | AA_var_ref name ->
      (* Re-entrancies become entity_id refs after entity resolution
         (§10.2).  Pre-resolution, we render the variable name under
         a NUL-prefixed sentinel; Entity.resolve_in_value rewrites
         downstream. *)
      sanitize_value (Neo_d.v_string_plain (amr_var_placeholder name))
  | AA_node n ->
      (* Nested node → entity-id reference (post-resolution).  Pre-
         resolution emit the concept under the node sentinel. *)
      sanitize_value (Neo_d.v_string_plain (amr_node_placeholder n.concept))

(* §10.2 AMR → neo-D normalizer.  Deterministic: same [amr_node]
   produces byte-identical [event_or_fluent] (I-EXT-1).

   The normalizer treats the root concept as the predicate; every
   :ARG-N / :time / :location arc with a default-or-frame-mapped
   role becomes a [role_assignment].  Unrecognized arcs are dropped
   (logged as audit kind [extraction_unknown_arc] in M9 follow-on). *)
let amr_to_event_or_fluent (n : amr_node) ~at : Neo_d.event_or_fluent =
  let predicate = predicate_of_concept n.concept in
  let frame_concept = String.lowercase_ascii n.concept in
  let roles =
    List.filter_map
      (fun (arc, arg) ->
         match role_of_arc ~frame_concept arc with
         | None -> None
         | Some role ->
             Some (role, value_of_amr_arg arg))
      n.args
  in
  let eid : Id.event_id =
    (* Deterministic eid: BLAKE2b of canonical-bytes of (predicate,
       role list, time).  This avoids time-keyed Id.fresh which
       would break I-EXT-1's "byte-identical" claim. *)
    let buf = Buffer.create 64 in
    Buffer.add_string buf predicate;
    List.iter (fun (r, v) ->
      Buffer.add_string buf (Sexplib0.Sexp.to_string (Neo_d.sexp_of_role r));
      Buffer.add_string buf (Sexplib0.Sexp.to_string (Neo_d.sexp_of_value v))
    ) roles;
    Buffer.add_string buf (Int64.to_string at.Time.ns);
    Buffer.add_string buf (string_of_int at.seq);
    let raw =
      Digestif.BLAKE2B.digest_string (Buffer.contents buf)
      |> Digestif.BLAKE2B.to_raw_string
    in
    "E" ^ String.sub (Digestif.SHA256.to_hex
                        (Digestif.SHA256.digest_string raw)) 0 25
  in
  (* §10.4.1: [event_of_extraction] is the constructor with no
     [pred_brand] argument; the brand is forced to [None]. *)
  EF_event (Neo_d.event_of_extraction
              ~eid ~predicate ~roles ~happens_at:at)

(* §10.4 routing.  Returns the (term, confidence, weak-tag) triple
   based on parser_confidence.

   Pre-flight invariant per §10.4: if amr_conf ≥ 0.8 we return the
   AMR term directly (no LLM call). *)
type routing_decision = {
  routed_confidence : float;
  weak_tag          : [`Strong | `Weak | `Very_weak];
}

let route ~parser_confidence
          ~(llm_score : float option) : routing_decision =
  if parser_confidence >= amr_strong_threshold then
    { routed_confidence = parser_confidence; weak_tag = `Strong }
  else if parser_confidence >= amr_weak_threshold then
    { routed_confidence = parser_confidence; weak_tag = `Weak }
  else
    (* AMR below weak threshold → LLM fallback. *)
    match llm_score with
    | None -> { routed_confidence = parser_confidence; weak_tag = `Very_weak }
    | Some s ->
        let discounted = s *. llm_self_score_discount in
        if discounted >= 0.7 then
          { routed_confidence = discounted; weak_tag = `Weak }
        else
          { routed_confidence = discounted; weak_tag = `Very_weak }

(* §10.5 confidence → weak-tag classifier (the §10.5 floor; the
   §10.4 routing already populates weak_tag, but [confidence_tag] is
   the standalone classifier callers use when they have a bare
   confidence score). *)
let confidence_tag (c : float) : [`Strong | `Weak | `Very_weak] =
  if c >= 0.8 then `Strong
  else if c >= 0.6 then `Weak
  else `Very_weak

(* §10.1 [classify_payload]: deterministic write-path step.  Trivial
   in M9; re-applies the sanitizer to every value-bearing slot in
   the term, ensuring no brand-bearing slots survive. *)
let classify_payload (t : Neo_d.event_or_fluent) : Neo_d.event_or_fluent =
  match t with
  | EF_event e ->
      let roles' =
        List.map (fun (r, v) -> (r, sanitize_value v)) e.roles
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
          args = List.map sanitize_value fluent.args;
        };
        polarity;
        at;
      }

(* §10.1 [extract].  M9 ships the in-process variant: the caller
   supplies a parsed [amr_node] via [extract_from_amr_node].  The
   network-bound variant calling out to AMRBART is M9 follow-on.
   This decoupling means I-EXT-1/2/3/4 are testable without a live
   sidecar. *)
let extract_from_amr_node
    ~(input : input)
    ~(amr : amr_node)
    ~(parser_confidence : float)
    ~(at : Time.t)
    ~(llm_score : float option)
    ~(spans : (int * int) list)
  : (result, Neodymem_error.t) Result.t =
  if parser_confidence < 0.0 || parser_confidence > 1.0 then
    Error (Extraction_invalid_schema {
      detail = Printf.sprintf "parser_confidence out of range: %f"
                  parser_confidence
    })
  else begin
    let routing = route ~parser_confidence ~llm_score in
    (* I-EXT-2 confidence floor (§10.6): [result.confidence] must not
       exceed [source.parser_confidence].  When the LLM path fires
       (parser_confidence < amr_weak_threshold), the result is no
       longer an AMR result; it is an LLM result whose confidence is
       the discounted llm_score.  Per §10.3 ("LLM-extracted terms are
       tagged confidence := llm_self_score × 0.7"), the source's
       reported parser_confidence on that branch is the LLM's
       discounted score, not the AMR pre-fallback score.  This keeps
       I-EXT-2 honest: every result satisfies confidence ≤
       source.parser_confidence by construction. *)
    let stored_pc =
      if parser_confidence < amr_weak_threshold && Option.is_some llm_score
      then routing.routed_confidence
      else parser_confidence
    in
    let term = classify_payload (amr_to_event_or_fluent amr ~at) in
    let source : Atms_types.assumption_source =
      Extraction {
        utterance = input.utterance;
        parser_confidence = stored_pc;
      }
    in
    Ok {
      term;
      confidence    = routing.routed_confidence;
      source;
      surface_spans = spans;
    }
  end

(* §10.1 [extract]: AMRBART-sidecar-driven entry point.

   The caller supplies a live [Amr_driver.t] handle; the daemon
   supervises one such handle for the lifetime of the substrate (M11
   wires this).  Each call sends one [parse] request, awaits one
   response, and feeds the parsed [amr_node] + reported confidence
   into [extract_from_amr_node] under the same routing / sanitizer
   discipline used by the in-process tests.

   [llm_score] is None at this layer; the §10.3 LLM fallback is
   driven by a separate Anthropic Messages API client (M9 follow-on,
   pending API-key wiring per the user's M9 plan).  When that lands,
   the call site routes parser_confidence < 0.6 results through the
   LLM and threads the resulting score in. *)
let extract_via_sidecar
    ~(driver : Amr_driver.t)
    ~(input : input)
    ~(at : Time.t)
  : (result, Neodymem_error.t) Result.t =
  match Amr_driver.parse driver ~text:input.utterance ~hint:input.hint with
  | Error e ->
      Error (Extraction_failed {
        reason = Printf.sprintf "AMR sidecar: %s"
                   (Amr_driver.spawn_error_to_string e)
      })
  | Ok parsed ->
      extract_from_amr_node
        ~input
        ~amr:parsed.amr
        ~parser_confidence:parsed.confidence
        ~at
        ~llm_score:None
        ~spans:parsed.spans

(* The bare in-memory [extract] retained as a stub for callers
   without a driver handle.  Returns a structured error so the daemon
   boot path can detect "extraction requested but sidecar not
   supervised" rather than a panic. *)
let extract (_input : input) : (result, Neodymem_error.t) Result.t =
  Error (Extraction_failed {
    reason = "Extract.extract: no AMR sidecar handle supplied; \
              use [extract_via_sidecar ~driver] or \
              [extract_from_amr_node] (in-process tests)";
  })
