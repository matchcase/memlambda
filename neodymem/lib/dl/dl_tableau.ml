(* §8.3: ALC tableau, lazy-unfolding form.

   subsumes(C, D) ≡ unsat( C ⊓ ¬D under TBox )

   Algorithm:
   1. NNF the test concept.
   2. Pre-process the TBox once:
      - Atomic-LHS axioms `A ⊑ C` go into [atomic_inclusions[A]].
      - ⊤-LHS axioms (always-fire) go into [top_inclusions].
      - Anything else (non-atomic LHS) is internalized as `(¬lhs ⊔ rhs)`
        at every node; fallback for general GCIs.  The v1 top ontology
        has no such axioms; lazy unfolding alone suffices.
   3. Tableau expansion with subset-blocking (§8.3 Baader 2003 ch. 3):
      ⊓-rule splits eagerly in [add_concept]; ⊔ branches via clone-
      and-recurse; ∃ mints fresh successors and propagates ∀-restrictions;
      ∀ propagates to existing successors.
   4. consulted-roles set is recorded for cache keys (I-DL-3). *)

open Dl_types

module String_set = Set.Make(String)

(* ----- NNF rewrite (push negation in) ----- *)

let rec nnf : concept -> concept = function
  | C_top | C_bot | C_atom _ as c -> c
  | C_neg c -> push_neg c
  | C_and (a, b) -> C_and (nnf a, nnf b)
  | C_or  (a, b) -> C_or  (nnf a, nnf b)
  | C_some (r, c) -> C_some (r, nnf c)
  | C_all  (r, c) -> C_all  (r, nnf c)

and push_neg : concept -> concept = function
  | C_top -> C_bot
  | C_bot -> C_top
  | C_atom _ as c -> C_neg c
  | C_neg c -> nnf c
  | C_and (a, b) -> C_or  (push_neg a, push_neg b)
  | C_or  (a, b) -> C_and (push_neg a, push_neg b)
  | C_some (r, c) -> C_all  (r, push_neg c)
  | C_all  (r, c) -> C_some (r, push_neg c)

let rec compare_concept a b =
  match a, b with
  | C_top, C_top | C_bot, C_bot -> 0
  | C_top, _ -> -1 | _, C_top -> 1
  | C_bot, _ -> -1 | _, C_bot -> 1
  | C_atom x, C_atom y -> String.compare x y
  | C_atom _, _ -> -1 | _, C_atom _ -> 1
  | C_neg x, C_neg y -> compare_concept x y
  | C_neg _, _ -> -1 | _, C_neg _ -> 1
  | C_and (x1, x2), C_and (y1, y2) ->
      let c = compare_concept x1 y1 in
      if c <> 0 then c else compare_concept x2 y2
  | C_and _, _ -> -1 | _, C_and _ -> 1
  | C_or (x1, x2), C_or (y1, y2) ->
      let c = compare_concept x1 y1 in
      if c <> 0 then c else compare_concept x2 y2
  | C_or _, _ -> -1 | _, C_or _ -> 1
  | C_some (r1, x), C_some (r2, y) ->
      let c = String.compare r1 r2 in
      if c <> 0 then c else compare_concept x y
  | C_some _, _ -> -1 | _, C_some _ -> 1
  | C_all (r1, x), C_all (r2, y) ->
      let c = String.compare r1 r2 in
      if c <> 0 then c else compare_concept x y

module Concept_set = Set.Make(struct
  type t = concept
  let compare = compare_concept
end)

(* ----- TBox preprocessing ----- *)

type tbox_index = {
  atomic_inclusions   : (string, concept list) Hashtbl.t;  (* A → list of nnf(rhs) *)
  top_inclusions      : concept list;                      (* ⊤ ⊑ C, fire on every node *)
  internalized        : concept list;                      (* (¬sub ⊔ sup) for non-atomic LHS *)
}

let preprocess_tbox (axioms : axiom list) : tbox_index =
  let atomic = Hashtbl.create 16 in
  let tops = ref [] in
  let internal = ref [] in
  List.iter (fun (sub, sup) ->
    let sub_nnf = nnf sub in
    let sup_nnf = nnf sup in
    match sub_nnf with
    | C_atom a ->
        let prev = try Hashtbl.find atomic a with Not_found -> [] in
        Hashtbl.replace atomic a (sup_nnf :: prev)
    | C_top -> tops := sup_nnf :: !tops
    | C_bot -> ()  (* ⊥ ⊑ X is trivially true, no obligation *)
    | _ ->
        (* Non-atomic LHS: fall back to internalization. *)
        internal := C_or (push_neg sub_nnf, sup_nnf) :: !internal
  ) axioms;
  { atomic_inclusions = atomic;
    top_inclusions = !tops;
    internalized = !internal }

(* ----- Tableau state ----- *)

type ind = int

type node = {
  mutable concepts : Concept_set.t;
  mutable edges    : (role * ind) list;
}

type state = {
  nodes               : (ind, node) Hashtbl.t;
  mutable next_id     : ind;
  mutable clash       : bool;
  mutable consulted   : String_set.t;
  mutable steps       : int;             (* termination guard *)
  index               : tbox_index;
}

let max_steps = 200_000

let new_state ?(tbox = []) () = {
  nodes = Hashtbl.create 16;
  next_id = 0;
  clash = false;
  consulted = String_set.empty;
  steps = 0;
  index = preprocess_tbox tbox;
}

let new_node st : ind =
  let id = st.next_id in
  st.next_id <- id + 1;
  Hashtbl.add st.nodes id { concepts = Concept_set.empty; edges = [] };
  id

let node_of st i = Hashtbl.find st.nodes i

(* Add a concept, splitting C_and eagerly (⊓-rule) and triggering
   atomic-inclusion expansion when atoms are added (lazy unfolding). *)
let rec add_concept st i (c : concept) =
  if st.clash then ()
  else
    let n = node_of st i in
    match c with
    | C_and (a, b) ->
        add_concept st i a;
        add_concept st i b
    | _ ->
        if Concept_set.mem c n.concepts then ()
        else begin
          n.concepts <- Concept_set.add c n.concepts;
          (match c with
           | C_bot -> st.clash <- true
           | C_atom name ->
               if Concept_set.mem (C_neg c) n.concepts then st.clash <- true
               else begin
                 (* Lazy unfold: fire every "name ⊑ rhs" axiom. *)
                 match Hashtbl.find_opt st.index.atomic_inclusions name with
                 | None -> ()
                 | Some rhss ->
                     List.iter (fun rhs -> add_concept st i rhs) rhss
               end
           | C_neg (C_atom _ as a) ->
               if Concept_set.mem a n.concepts then st.clash <- true
           | _ -> ())
        end

(* Internalize the always-fire axioms (top_inclusions + the
   non-atomic-LHS GCI fallback) at a fresh node. *)
let internalize_at st i =
  List.iter (fun c -> add_concept st i c) st.index.top_inclusions;
  List.iter (fun c -> add_concept st i c) st.index.internalized

(* ----- Subset blocking -----
   x is blocked if some y with y_id < x has x.concepts ⊆ y.concepts.
   Sound for ALC (Baader 2003 ch. 3). *)
let is_blocked st x =
  let xn = node_of st x in
  Hashtbl.fold (fun y_id y_node acc ->
    acc || (y_id < x && Concept_set.subset xn.concepts y_node.concepts)
  ) st.nodes false

(* ----- Pending obligations ----- *)

type obligation =
  | O_or   of ind * concept * concept
  | O_some of ind * role * concept
  | O_all  of ind * role * concept

let pending_at st i n : obligation option =
  Concept_set.fold (fun c acc ->
    match acc with
    | Some _ -> acc
    | None ->
        match c with
        | C_or (a, b) ->
            if Concept_set.mem a n.concepts || Concept_set.mem b n.concepts
            then None
            else Some (O_or (i, a, b))
        | C_some (r, d) ->
            let satisfied = List.exists (fun (r', y) ->
              r' = r && Concept_set.mem d (node_of st y).concepts
            ) n.edges in
            if satisfied then None else Some (O_some (i, r, d))
        | C_all (r, d) ->
            let unsatisfied = List.exists (fun (r', y) ->
              r' = r && not (Concept_set.mem d (node_of st y).concepts)
            ) n.edges in
            if unsatisfied then Some (O_all (i, r, d))
            else None
        | _ -> None
  ) n.concepts None

let pick_pending st : obligation option =
  let result = ref None in
  Hashtbl.iter (fun i n ->
    if !result = None && not (is_blocked st i) then
      result := pending_at st i n
  ) st.nodes;
  !result

(* ----- Tableau driver ----- *)

let rec satisfiable_loop st =
  st.steps <- st.steps + 1;
  if st.clash then false
  else if st.steps > max_steps then false  (* fail-closed; should not occur for v1 TBox *)
  else
    match pick_pending st with
    | None -> true
    | Some (O_or (i, a, b)) ->
        try_branch st i a || try_branch st i b
    | Some (O_some (i, r, d)) ->
        st.consulted <- String_set.add r st.consulted;
        let y = new_node st in
        let n = node_of st i in
        n.edges <- (r, y) :: n.edges;
        internalize_at st y;
        add_concept st y d;
        Concept_set.iter (fun c ->
          match c with
          | C_all (r', e) when r' = r -> add_concept st y e
          | _ -> ()
        ) n.concepts;
        satisfiable_loop st
    | Some (O_all (i, r, d)) ->
        st.consulted <- String_set.add r st.consulted;
        let n = node_of st i in
        List.iter (fun (r', y) ->
          if r' = r then add_concept st y d
        ) n.edges;
        satisfiable_loop st

and try_branch parent i c =
  let st = clone_state parent in
  add_concept st i c;
  let r = satisfiable_loop st in
  (* Merge consulted roles back so caller's cache entry is conservative. *)
  parent.consulted <- String_set.union parent.consulted st.consulted;
  r

and clone_state src = {
  nodes =
    (let dst = Hashtbl.create (Hashtbl.length src.nodes) in
     Hashtbl.iter (fun i n ->
       Hashtbl.add dst i {
         concepts = n.concepts;
         edges = n.edges;
       }
     ) src.nodes;
     dst);
  next_id = src.next_id;
  clash = src.clash;
  consulted = src.consulted;
  steps = src.steps;
  index = src.index;
}

let collect_consulted st =
  let acc = ref st.consulted in
  Hashtbl.iter (fun _ n ->
    List.iter (fun (r, _) -> acc := String_set.add r !acc) n.edges
  ) st.nodes;
  !acc

let subsumes_with_roles ~tbox ~sub ~sup : bool * String_set.t =
  let test_concept = nnf (C_and (sub, push_neg sup)) in
  let st = new_state ~tbox () in
  let x = new_node st in
  internalize_at st x;
  add_concept st x test_concept;
  let sat = satisfiable_loop st in
  let consulted = collect_consulted st in
  (not sat, consulted)

let subsumes ~tbox ~sub ~sup : bool =
  let r, _ = subsumes_with_roles ~tbox ~sub ~sup in
  r
