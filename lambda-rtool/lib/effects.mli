(** Effect system for λ-Tool

    Effects track what side effects a computation may perform.
    Pure is represented as the empty effect set, not as a variant.
    In syntax: [-{Pure}->] and [-{}->] both produce the empty set. *)

(** Individual effects *)
type eff =
  | Read     (** Read-only access to state *)
  | Write    (** May modify state *)
  | Network  (** May perform network I/O *)
  | Audit    (** Emitted by [dangerously_assert_sink] (SPEC §4.2.6);
                propagates so pure functions cannot transitively
                contain a sink assertion. *)
[@@deriving show, eq, ord]

(** A set of effects *)
type t
[@@deriving show, eq]

(** The empty effect set (pure computation) *)
val empty : t

(** Singleton effect set *)
val singleton : eff -> t

(** Effect set from list *)
val of_list : eff list -> t

(** Union of two effect sets (lattice join; least upper bound) *)
val union : t -> t -> t

(** Intersection of two effect sets (lattice meet; greatest lower bound).
    Used in [meet_types] over arrows: the GLB of two arrow types must
    require the *fewest* effects, since arrow effects are an upper bound
    on what may fire. *)
val inter : t -> t -> t

(** Check if first set is a subset of second *)
val subset : t -> t -> bool

(** Check if effect set contains a specific effect *)
val mem : eff -> t -> bool

(** Convert to list *)
val to_list : t -> eff list
