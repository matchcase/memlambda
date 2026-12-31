(* §4.4: ATMS labels, contexts (types only).  The runtime engine in
   lib/atms/ does `include module type of Atms_types` so downstream code
   can write `Atms.assumption`, `Atms.label`, etc. interchangeably. *)

type assumption_id = int [@@deriving bin_io, sexp]
(* Dense int for set ops; monotone, never reused (see §4.4 + I-ATMS-9
   aid lifecycle).  Cap at 2^48; aid space exhaustion emits
   atms_aid_space_low audit at 2^46. *)

type default_id = string [@@deriving bin_io, sexp]

type assumption_source =
  | User_assertion
  | Tool_result of Id.event_id
  | Extraction of { utterance: string; parser_confidence: float }
  | Default of default_id
  | Coercion of { from_brand: string; to_brand: string; site: string }
  | Hypothetical of Id.context_id
[@@deriving bin_io, sexp]

type assumption = {
  aid             : assumption_id;
  source          : assumption_source;
  original_source : assumption_source;
  confidence      : float;
  introduced_at   : Time.t;
} [@@deriving bin_io, sexp]

(* Assumption set as a sorted int list; production version uses a
   Bigarray-backed bitset for O(|set|/64) operations.  The canonical
   form (sorted-deduplicated int list) is what nogood value-confirmation
   uses per I-ATMS-5-COLL. *)

type assumption_set = int list [@@deriving bin_io, sexp]

type label = assumption_set list [@@deriving bin_io, sexp]
(* Minimal sets; conjunction within, disjunction across. *)

(* Label algebra (subsumption, join, conjunction, normalization) lives in
   [Neodymem_atms.Atms_label]. These core-module stubs are not called by
   the runtime engine and are kept only for module compatibility. *)
let label_subsumes (_a : label) (_b : label) : bool =
  failwith "Atms_types.label_subsumes: use Neodymem_atms.Atms_label.subsumes"

let label_join (_a : label) (_b : label) : label =
  failwith "Atms_types.label_join: use Neodymem_atms.Atms_label.join"

let label_canonicalize (l : label) : label =
  List.sort compare (List.map (fun s -> List.sort_uniq compare s) l)

(* §7.1 / I-HYP-4: undo-log entries for the atomic envelope. *)
type pending_deferred_row = {
  deadline              : Time.t;
  consequents_remaining : int;
  batch_cursor          : Id.belief_id option;
} [@@deriving bin_io, sexp]

type undo_entry =
  | UE_consequents_insert of { aid: assumption_id; bid: Id.belief_id }
  | UE_consequents_remove of { aid: assumption_id; bid: Id.belief_id }
  | UE_label_set          of { bid: Id.belief_id; prev: label }
  | UE_focus_set          of { wid: int; prev: assumption_set }
  | UE_pending_deferred_set of {
      aid: assumption_id;
      prev: pending_deferred_row option;
    }
  | UE_lmdb_put           of {
      dbi: string;
      key: bytes;
      prev_value: bytes option;
    }
[@@deriving bin_io, sexp]

(* The single exception raised by ATMS engine paths whose Result-lift
   would be excessively viral (notably Atms.derive's inner loop).
   Closed string set; production code translates to Neodymem.Error.t at
   the public API boundary. *)
exception Atms_error of Id.belief_id option * string
