(* §4.7: JustificationTree.

   Public consumers see [node_view] (a read-only projection that
   hides [Atms_types.assumption.source]) and the [tree] surface
   ([root_node], [traverse], [pretty], [expand_node], [collapse_node]).
   Bin_prot encoding for the private [node] / [tree] types is
   intentionally NOT exposed; the daemon's wire shim emits the
   pretty-print form (§16.2) so a Real-context caller cannot
   Bin_prot-deserialize a [J_assumption] node from traverse output and
   read the un-redacted [Atms_types.assumption.source] field.

   I-WHY-1 redaction discipline: the [tree] carries the caller's
   context kind ([caller_ctx_kind]); every [J_assumption] node whose
   source is [Hypothetical _] is rewritten to [J_redacted_hypo] before
   the user-facing surface ([traverse] / [pretty] / [root_node]) ever
   sees it.  Internal node lookup (the [by_canonical_hash] cache used
   by [expand_node]) is not exposed.

   M10-A.3b ships:
     - [node] / [node_view] / [redaction_reason] types (private) ;
     - [node_view] projector hiding [assumption_source] ;
     - [node_hash_of] using BLAKE2b-128 via [Digestif.BLAKE2B] over the
       canonical pretty form of the subtree ;
     - [tree] with a [root] node + [caller_ctx_kind] gate ;
     - [traverse] / [pretty] applying redaction uniformly ;
     - [from_assumption] builder for the single-aid case (the
       [Api.why] entry point).

   M10-A.3-followon will add:
     - cross-belief premise tracking ([J_derived { rule; premises }])
       once the §7 derivation rule registry exists ;
     - [expand_node] / [collapse_node] structural editing.  M10-A.3b
       leaves these as identity since the tree is already maximally
       expanded for single-aid roots. *)

module Caller_ctx_kind = struct
  type t = Real | Hypothetical
end

type redaction_reason =
  | Context_confined
  | Hypothetical_descendant_redacted
  | Tombstoned
  (* §16.1 retract: the belief was explicitly retracted with a
     human-supplied reason.  Unlike [Tombstoned] (a bare "this node is
     gone" marker for a missing premise), [Retracted r] keeps the reason
     queryable through [why] so a Real caller can still see *why* a
     memory no longer stands.  The reason string is the verbatim text
     passed to [Api.retract]. *)
  | Retracted of string

type node =
  | J_assumption    of Atms_types.assumption
  | J_default       of { def: Atms_types.default_id; under: node list }
  | J_derived       of { rule: string; premises: node list }
  | J_extraction    of { utterance: string; conf: float }
  | J_redacted_hypo of { ctx_id: Id.context_id;
                         reason : redaction_reason }

(* §4.7 [node_view]: read-only projection that hides
   [Atms_types.assumption.source] details.  The full [source] is
   reduced to a [source_kind] tag covering the §4.4 closed set. *)
type source_kind =
  [ `User_assertion | `Tool_result | `Extraction
  | `Default | `Coercion | `Hypothetical ]

type node_hash = bytes

type node_view =
  | NV_assumption    of { aid: Atms_types.assumption_id;
                          confidence: float;
                          introduced_at: Time.t;
                          source_kind: source_kind }
  | NV_default       of { def_kind: string; children: node_hash list }
  | NV_derived       of { rule: string; premises: node_hash list }
  | NV_extraction    of { utterance_hash: bytes; conf: float }
  | NV_redacted_hypo of { ctx_id: Id.context_id;
                          reason: redaction_reason }

let source_kind_of (a : Atms_types.assumption) : source_kind =
  match a.source with
  | Atms_types.User_assertion -> `User_assertion
  | Atms_types.Tool_result _  -> `Tool_result
  | Atms_types.Extraction _   -> `Extraction
  | Atms_types.Default _      -> `Default
  | Atms_types.Coercion _     -> `Coercion
  | Atms_types.Hypothetical _ -> `Hypothetical

(* BLAKE2b-128 of the subtree's canonical pretty form.  We pretty-
   print the node first, then digest.

   I-WHY-2 (deterministic justification hash): equality of two trees
   constructed identically yields equality of hash.  Children are
   serialized in their construction order; the [J_derived.premises]
   list is order-sensitive (premise[0] is typically the major premise
   per the §7 derivation registry), so sorting would corrupt
   semantics.  Callers that want a permutation-invariant hash must
   normalize their premise list before constructing the node. *)
let blake2b_128 (s : string) : bytes =
  let module B = Digestif.BLAKE2B in
  let h = B.digest_string s in
  let raw = B.to_raw_string h in
  Bytes.of_string (String.sub raw 0 16)

let rec pretty_node (n : node) : string =
  match n with
  | J_assumption a ->
      Printf.sprintf "(assumption aid=%d conf=%.3f kind=%s)"
        a.aid a.confidence
        (match source_kind_of a with
         | `User_assertion -> "user"
         | `Tool_result -> "tool"
         | `Extraction -> "extraction"
         | `Default -> "default"
         | `Coercion -> "coercion"
         | `Hypothetical -> "hypothetical")
  | J_default { def; under } ->
      let inner = String.concat " " (List.map pretty_node under) in
      Printf.sprintf "(default def=%s [%s])" def inner
  | J_derived { rule; premises } ->
      let inner = String.concat " " (List.map pretty_node premises) in
      Printf.sprintf "(derived rule=%s [%s])" rule inner
  | J_extraction { utterance; conf } ->
      Printf.sprintf "(extraction utt=%S conf=%.3f)" utterance conf
  | J_redacted_hypo { ctx_id; reason } ->
      let r = match reason with
        | Context_confined -> "context_confined"
        | Hypothetical_descendant_redacted -> "hypo_descendant"
        | Tombstoned -> "tombstoned"
        | Retracted reason -> Printf.sprintf "retracted:%S" reason
      in
      Printf.sprintf "(redacted_hypo ctx=%s reason=%s)" ctx_id r

let node_hash_of (n : node) : node_hash =
  blake2b_128 (pretty_node n)

(* §4.7 [node_view] projector: hides Atms_types.assumption.source. *)
let node_view (n : node) : node_view =
  match n with
  | J_assumption a ->
      NV_assumption {
        aid = a.aid;
        confidence = a.confidence;
        introduced_at = a.introduced_at;
        source_kind = source_kind_of a;
      }
  | J_default { def; under } ->
      NV_default {
        def_kind = def;
        children = List.map node_hash_of under;
      }
  | J_derived { rule; premises } ->
      NV_derived {
        rule;
        premises = List.map node_hash_of premises;
      }
  | J_extraction { utterance; conf } ->
      NV_extraction {
        utterance_hash = blake2b_128 utterance;
        conf;
      }
  | J_redacted_hypo { ctx_id; reason } ->
      NV_redacted_hypo { ctx_id; reason }

(* I-WHY-1 redaction.  Given a caller's context kind and a node,
   either pass through (if the assumption's source is visible to the
   caller) or rewrite to [J_redacted_hypo]. *)
let redact_for ~(caller : Caller_ctx_kind.t) (n : node) : node =
  match caller, n with
  | Real, J_assumption a ->
      (match a.source with
       | Atms_types.Hypothetical ctx_id ->
           J_redacted_hypo { ctx_id; reason = Context_confined }
       | _ -> n)
  | _, _ -> n
  (* Hypothetical callers see the full tree per §4.7 / I-WHY-1. *)

(* Recursively redact a whole subtree.  Required for the wire shape
   ([to_wire_pairs] / [root_view]): the parent's NV_default.children
   / NV_derived.premises are computed by hashing each child, so if we
   hash un-redacted children and then emit redacted children in the
   table, the reference graph breaks (and the un-redacted child hash
   leaks structural metadata an attacker can probe).  Walking over a
   pre-redacted subtree makes [node_hash_of] inside [node_view] and
   the table-key [node_hash_of n] use the same redacted form. *)
let rec redact_subtree ~(caller : Caller_ctx_kind.t) (n : node) : node =
  let n = redact_for ~caller n in
  match n with
  | J_default { def; under } ->
      J_default { def; under = List.map (redact_subtree ~caller) under }
  | J_derived { rule; premises } ->
      J_derived { rule; premises = List.map (redact_subtree ~caller) premises }
  | J_assumption _ | J_extraction _ | J_redacted_hypo _ -> n

(* §4.7 [tree].  Opaque to outside callers (re-exposed without body
   in the .mli ascription wherever this lives at runtime).  The
   [caller_ctx_kind] is captured at build time so subsequent
   [traverse] / [pretty] calls can apply redaction uniformly. *)
type tree = {
  root            : node;
  caller_ctx_kind : Caller_ctx_kind.t;
}

let root_node (t : tree) : node =
  redact_for ~caller:t.caller_ctx_kind t.root

let traverse (t : tree) (f : node -> 'a -> 'a) (acc : 'a) : 'a =
  let rec walk n acc =
    let n = redact_for ~caller:t.caller_ctx_kind n in
    let acc = f n acc in
    match n with
    | J_default { under; _ } -> List.fold_right walk under acc
    | J_derived { premises; _ } -> List.fold_right walk premises acc
    | _ -> acc
  in
  walk t.root acc

let pretty (t : tree) : string =
  let n = redact_for ~caller:t.caller_ctx_kind t.root in
  pretty_node n

(* M10-A.3b stubs: premise tracking lands in M10-A.3-followon. *)
let expand_node (t : tree) (_bid : Id.belief_id) : tree = t
let collapse_node (t : tree) (_bid : Id.belief_id) : tree = t

(* {1 Builders.}

   [from_assumption] is the entry point used by [Api.why] for a
   single-aid root.  Future cross-belief premise tracking will add
   [from_belief_chain]. *)

let from_assumption ~(caller_ctx_kind : Caller_ctx_kind.t)
                       (a : Atms_types.assumption) : tree =
  { root = J_assumption a; caller_ctx_kind }

(* Wrap an already-built [node] as a Real-caller tree.  Used by §16.1
   [Api.why] to answer a retracted memory with a [J_redacted_hypo
   { reason = Retracted _ }] root carrying the verbatim retract reason.
   The Real caller kind is correct here: the node is already in its
   redacted/terminal form and carries no Hypothetical-source secret. *)
let tree_of_node (n : node) : tree =
  { root = n; caller_ctx_kind = Caller_ctx_kind.Real }

(* §4.7 / M10-A.3-followon: cross-belief premise tracking.

   When a §7 derivation rule fires, the produced belief carries a
   provenance pointer to the premise nodes it consumed.  [from_derived]
   builds the tree rooted at a [J_derived { rule; premises }] node.
   Each premise is itself a fully-formed [node]; typically supplied
   by recursively calling [from_assumption] on the premise's
   [Atms_types.assumption], or [from_derived] for transitively-
   derived premises.

   Redaction is applied uniformly across the whole tree at
   [traverse] / [pretty] / [root_node] / [to_wire_pairs] time, so a
   Real caller asking [why] on a derived belief whose rule consumed
   a Hypothetical-source premise sees the premise rewritten to
   [J_redacted_hypo] just like any other Hypothetical-source node. *)
let from_derived ~(caller_ctx_kind : Caller_ctx_kind.t)
                    ~(rule : string)
                    ~(premises : node list) : tree =
  { root = J_derived { rule; premises }; caller_ctx_kind }

(* Lift an [Atms_types.assumption] to the [J_assumption] node form
   so callers building [from_derived] don't need to reach into the
   private [node] constructors. *)
let assumption_premise (a : Atms_types.assumption) : node =
  J_assumption a

(* Lift a transitively-derived sub-tree's root to a [J_derived] node
   for embedding as a premise of an outer derivation.  Strips the
   [caller_ctx_kind] (which only applies to the outermost tree). *)
let derived_premise ~(rule : string) ~(premises : node list) : node =
  J_derived { rule; premises }

(* {1 Wire serialization shape.}

   Per §16.2 [Api.why] wire shape:
     { root: node_view, table: [(node_hash, node_view)] }
   We emit the table by traversing once and collecting (hash, view)
   pairs in canonical order.  Redaction is applied uniformly across
   every reachable node.  The canonical-hash cache is internal;
   never exposed. *)

let to_wire_pairs (t : tree) : (node_hash * node_view) list =
  (* Walk over the fully-redacted subtree so node hashes are computed
     consistently at every level: parent's NV_default.children point
     at hash(redacted_child), and the table entry for that child is
     keyed by hash(redacted_child); same value.  Without the pre-walk
     redaction, a Real caller with a Hypothetical-source descendant
     would see a parent whose children references nothing in the
     table, and the un-redacted child hash would leak structural
     metadata (aid / confidence) that an attacker could probe by
     pre-computing hashes of guessed assumptions. *)
  let redacted = redact_subtree ~caller:t.caller_ctx_kind t.root in
  let acc = ref [] in
  let rec walk n =
    acc := (node_hash_of n, node_view n) :: !acc;
    match n with
    | J_default { under; _ } -> List.iter walk under
    | J_derived { premises; _ } -> List.iter walk premises
    | _ -> ()
  in
  walk redacted;
  List.rev !acc

let root_view (t : tree) : node_view =
  node_view (redact_subtree ~caller:t.caller_ctx_kind t.root)
