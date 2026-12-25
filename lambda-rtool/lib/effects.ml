(** Effect system for λ-Tool *)

type eff =
  | Read
  | Write
  | Network
  | Audit
      (** Emitted by [dangerously_assert_sink] (SPEC §4.2.6).
          Tracks deployer-asserted sink-tag introductions through the
          effect system; pure functions cannot transitively call
          [dangerously_assert_sink]. By T11 (erasure), the audit log is
          the only observable difference between λ-RTool and its λ-Tool
          erasure (modulo static checks). *)
[@@deriving show, eq, ord]

module EffectSet = Set.Make(struct
  type t = eff
  let compare = compare_eff
end)

type t = EffectSet.t

let show es =
  let effs = EffectSet.elements es in
  "{" ^ String.concat ", " (List.map show_eff effs) ^ "}"

let pp fmt es = Format.fprintf fmt "%s" (show es)

let equal = EffectSet.equal

let empty = EffectSet.empty

let singleton = EffectSet.singleton

let of_list = EffectSet.of_list

let union = EffectSet.union

let inter = EffectSet.inter

let subset = EffectSet.subset

let mem = EffectSet.mem

let to_list = EffectSet.elements
