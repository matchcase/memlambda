(* §4.4 / §7.2: labels are minimal sets of assumption sets:
   conjunction within an inner set, disjunction across inner sets.

   This module owns the canonical-form / subsumption / join algebra. *)

type t = Assumption_set.t list

let empty : t = []

let canonicalize (l : t) : t =
  let normalized = List.map Assumption_set.of_list l in
  let dedup = List.sort_uniq compare normalized in
  dedup

(* Drop inner sets that are strict supersets of any other inner set
   in the label.  This is the §7.2 "drop strict supersets" pass. *)
let drop_strict_supersets (l : t) : t =
  List.filter
    (fun s ->
       not (List.exists
              (fun s' -> Assumption_set.strict_superset s s')
              l))
    l

let normalize (l : t) : t =
  l |> drop_strict_supersets |> canonicalize

(* label_subsumes a b:  a ≤ b means every model of [a] is a model of
   [b], i.e. every inner set of [a] has some inner set of [b] that is
   a subset of it.  In disjunctive normal form: a ⇒ b iff
   ∀ s_a ∈ a. ∃ s_b ∈ b. s_b ⊆ s_a. *)
let subsumes a b =
  List.for_all
    (fun s_a ->
       List.exists
         (fun s_b -> Assumption_set.subset s_b s_a)
         b)
    a

(* Join: union of inner sets, then drop strict supersets, then
   canonicalize.  Equivalent to disjunction. *)
let join a b = normalize (a @ b)

(* Conjunction of two labels: cross-product of inner sets, unioned
   element-wise, then strict-superset pruned, then canonicalized. *)
let conjoin a b =
  let cross = ref [] in
  List.iter (fun s_a ->
    List.iter (fun s_b ->
      cross := Assumption_set.union s_a s_b :: !cross
    ) b
  ) a;
  normalize !cross

let cardinal_inner_sets (l : t) = List.length l
