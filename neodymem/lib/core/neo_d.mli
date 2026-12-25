(* §4.3: Neo_d.  Substrate runtime values with [Refinement.t] held as
   data; brand discipline enforced through constructor capability.

   The variant is [private] so callers cannot forge a branded value
   through record-update; the only path to [refinements.brand = Some _]
   is through one of the [_branded] constructors, which take a
   [Brand_attestation.t].  [v_string_with_refinements] accepts arbitrary
   non-brand refinements but forces [brand = None] internally.

   Bin_prot encoding writes [Brand_attestation.t] as its underlying
   string; production deserializers (e.g. [Store.apply_payload],
   [Api.wire_shims]) MUST re-attest the field via
   [Brand_attestation.Internal.from_wire] before treating it as a
   live attestation; see I-BRAND-3 (§14.4). *)

type role =
  | Actor
  | Patient
  | Instrument
  | Recipient
  | Theme
  | Source
  | Goal
  | Time_role
  | Location_role
  | User_defined of string
[@@deriving bin_io, sexp]

type refined_string = private {
  s           : string;
  refinements : Refinement.t;
} [@@deriving bin_io, sexp]

type refined_int = private {
  i           : int64;
  refinements : Refinement.t;
} [@@deriving bin_io, sexp]

type value = private
  | V_id      of Id.entity_id * Refinement.t
  | V_string  of refined_string
  | V_int     of refined_int
  | V_float   of float
  | V_bool    of bool
  | V_time    of Time.t
  | V_event   of Id.event_id
  | V_list    of { items : value list; refinements : Refinement.t }
[@@deriving bin_io, sexp]

type role_assignment = role * value [@@deriving bin_io, sexp]

type event = private {
  eid        : Id.event_id;
  predicate  : string;
  pred_brand : Brand_attestation.t option;
  roles      : role_assignment list;
  happens_at : Time.t;
} [@@deriving bin_io, sexp]

type fluent = {
  fid       : Id.fluent_id;
  predicate : string;
  args      : value list;
} [@@deriving bin_io, sexp]

type event_or_fluent =
  | EF_event  of event
  | EF_fluent of { fluent : fluent; polarity : [`Init | `Term]; at : Time.t }
[@@deriving bin_io, sexp]

type proposition =
  | P_holds       of fluent
  | P_not_holds   of fluent
  | P_happens     of { predicate : string; roles : role_assignment list; at : Time.t }
  | P_not_happens of { predicate : string; roles : role_assignment list; at : Time.t }
[@@deriving bin_io, sexp]

(* {2 Brand-free constructors.}  Anyone may call. *)

val v_string_plain : string -> value
val v_id_unbranded : Id.entity_id -> value

(* Permits sink/pattern/enum/range/len/taint_lineage on the carrier
   refinement; forces [brand = None] regardless of input. *)
val v_string_with_refinements : s:string -> refinements:Refinement.t -> value
val v_id_with_refinements   :
  eid:Id.entity_id -> refinements:Refinement.t -> value
val v_int_with_refinements  : i:int64 -> refinements:Refinement.t -> value
val v_list_with_refinements :
  items:value list -> refinements:Refinement.t -> value

(* {2 Brand-bearing constructors.}  Require a [Brand_attestation.t]. *)

val v_string_branded :
  s:string -> brand:Brand_attestation.t ->
  ?refinements:Refinement.t -> unit -> value

val v_id_branded : eid:Id.entity_id -> brand:Brand_attestation.t -> value

(* Branded V_id preserving non-brand refinements (sink/pattern/enum/
   range/len/taint_lineage).  Brand on input refinements is ignored;
   the [brand] argument always wins. *)
val v_id_branded_with_refinements :
  eid:Id.entity_id -> brand:Brand_attestation.t ->
  refinements:Refinement.t -> value

val v_int_branded :
  i:int64 -> brand:Brand_attestation.t ->
  ?refinements:Refinement.t -> unit -> value

val v_list_branded :
  items:value list -> brand:Brand_attestation.t ->
  ?refinements:Refinement.t -> unit -> value

(* Plain non-branded list constructor for the common case where items
   carry their own refinements but the list-level refinement is top. *)
val v_list_plain : value list -> value

(* Plain int / float / bool / time / event-ref *)
val v_int_plain   : int64 -> value
val v_float       : float -> value
val v_bool        : bool -> value
val v_time        : Time.t -> value
val v_event_ref   : Id.event_id -> value

(* Read-only accessors (the variant is private; library code outside
   [Neo_d] needs these to inspect values). *)

val refinements_of_value : value -> Refinement.t

(* {2 Event constructors.}  Per §4.3 the [pred_brand] field is private;
   only these two constructors may set it. *)

val event_of_tool_call :
  eid:Id.event_id -> predicate:string ->
  pred_brand:Brand_attestation.t ->
  roles:role_assignment list -> happens_at:Time.t -> event

val event_of_extraction :
  eid:Id.event_id -> predicate:string ->
  roles:role_assignment list -> happens_at:Time.t -> event

(* {2 Canonical-form helpers for structural hashing.} *)

val canonical_form              : event -> Bytes.t
val canonical_form_fluent       : fluent -> Bytes.t
val canonical_form_proposition  : proposition -> Bytes.t

(* {2 §17.5 testing surface}: the previously-embedded [For_testing]
   constructors now live in [Neodymem_core_testing.Neo_d_testing]
   (lib neodymem.core_testing).  Excluded from release builds. *)
