(* §8: DL classifier.  Public surface.

   Wraps Dl_tableau with a role-keyed cache (I-DL-3) and adds
   classify / consistent over an ABox by treating each instance
   assertion as a hint and each role-fact as an outgoing edge from
   the subject node. *)

open Neodymem_core

include Dl_types
module Sexp = Dl_sexp
module Parse = Dl_parse

(* ----- Role-keyed cache for [subsumes] -----

   Key is (sub, sup, tbox.hash) so two distinct TBoxes that happen
   to share a [version] counter never alias on cached results
   (B1 from M2 review). *)
type cache_entry = {
  result    : bool;
  consulted : Dl_tableau.String_set.t;
}

let cache : (concept * concept * string, cache_entry) Hashtbl.t = Hashtbl.create 64

let cache_clear () = Hashtbl.clear cache

let cache_invalidate_role (r : role) =
  let to_remove = Hashtbl.fold (fun k v acc ->
    if Dl_tableau.String_set.mem r v.consulted then k :: acc else acc
  ) cache [] in
  List.iter (Hashtbl.remove cache) to_remove

(* ----- subsumes ----- *)

let subsumes ~(tbox : tbox) ~sub ~sup : bool =
  let key = (sub, sup, tbox.hash) in
  match Hashtbl.find_opt cache key with
  | Some { result; _ } -> result
  | None ->
      let result, consulted =
        Dl_tableau.subsumes_with_roles ~tbox:tbox.axioms ~sub ~sup
      in
      Hashtbl.replace cache key { result; consulted };
      result

(* §17.5: test-only [subsumes_uncached] extracted to [Dl_testing]
   in neodymem.dl_testing (M11.7 slice 2b). *)

(* ----- consistent (ABox satisfiability) ----- *)

(* Build a tableau seeded with every instance assertion + every
   role fact, plus the TBox internalized at every node.  Returns
   true iff the resulting structure is satisfiable. *)
let consistent ~(tbox : tbox) ~(abox : abox) : bool =
  let st = Dl_tableau.new_state ~tbox:tbox.axioms () in
  let id_to_ind : (Id.entity_id, Dl_tableau.ind) Hashtbl.t = Hashtbl.create 16 in
  let ind_for eid =
    match Hashtbl.find_opt id_to_ind eid with
    | Some i -> i
    | None ->
        let i = Dl_tableau.new_node st in
        Hashtbl.add id_to_ind eid i;
        Dl_tableau.internalize_at st i;
        i
  in
  List.iter (fun (eid, c) ->
    let i = ind_for eid in
    Dl_tableau.add_concept st i (Dl_tableau.nnf c)
  ) abox.instances;
  List.iter (fun (eid, role, value) ->
    let i = ind_for eid in
    let n = Dl_tableau.node_of st i in
    let target =
      match value with
      | V_entity tgt -> ind_for tgt
      | V_string _ | V_int _ | V_bool _ ->
          let j = Dl_tableau.new_node st in
          Dl_tableau.internalize_at st j;
          j
    in
    n.Dl_tableau.edges <- (role, target) :: n.Dl_tableau.edges;
    st.Dl_tableau.consulted <- Dl_tableau.String_set.add role st.Dl_tableau.consulted
  ) abox.role_facts;
  Dl_tableau.satisfiable_loop st

(* ----- classify -----

   classify x returns the set of concepts C such that tbox ⊨ C(x),
   i.e., entailment holds.  v1 enumerates the candidate set as the
   atomic concept names appearing in the TBox + Top_ontology + the
   instance-asserted concepts on x; for each candidate C we check
   subsumes(most_specific_for(x), C). *)

(* Compute "most specific for x": the conjunction of every concept
   asserted on x in the ABox (including derived role-existentials). *)
let most_specific_for ~(abox : abox) (x : Id.entity_id) : concept =
  let direct =
    List.filter_map (fun (e, c) ->
      if e = x then Some c else None) abox.instances
  in
  let role_existentials =
    List.filter_map (fun (e, r, _v) ->
      if e = x then Some (C_some (r, C_top)) else None) abox.role_facts
  in
  let cs = direct @ role_existentials in
  match cs with
  | [] -> C_top
  | [c] -> c
  | c :: rest -> List.fold_left (fun acc d -> C_and (acc, d)) c rest

let candidate_atoms ~(tbox : tbox) ~(abox : abox) (x : Id.entity_id) : concept list =
  let acc : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  let add_atom s = Hashtbl.replace acc s () in
  let rec walk = function
    | C_atom a -> add_atom a
    | C_top | C_bot -> ()
    | C_neg c -> walk c
    | C_and (a, b) | C_or (a, b) -> walk a; walk b
    | C_some (_, c) | C_all (_, c) -> walk c
  in
  List.iter (fun (sub, sup) -> walk sub; walk sup) tbox.axioms;
  List.iter (fun (e, c) -> if e = x then walk c) abox.instances;
  List.iter (fun n -> add_atom n) (Top_ontology.all);
  List.iter (fun n -> add_atom n) (Top_ontology.all_extensions ());
  Hashtbl.fold (fun k () acc -> C_atom k :: acc) acc []

let classify ~(tbox : tbox) ~(abox : abox) (x : Id.entity_id) : concept list =
  let ms = most_specific_for ~abox x in
  let candidates = candidate_atoms ~tbox ~abox x in
  List.filter (fun c -> subsumes ~tbox ~sub:ms ~sup:c) candidates

(* ----- TBox bootstrap ----- *)

let read_file (path : string) : string =
  let ic = open_in path in
  let len = in_channel_length ic in
  let s = really_input_string ic len in
  close_in ic;
  s

let load_tbox_file (path : string) : tbox =
  Parse.parse_top_dl (read_file path)

let load_tbox_string (s : string) : tbox =
  Parse.parse_top_dl s

let load_abox_file (path : string) : abox =
  Parse.parse_abox (read_file path)

let extend_tbox_string (current : tbox) (s : string) : tbox =
  let new_axs = Parse.parse_axiom_decls s in
  cache_clear ();
  let axioms = current.axioms @ new_axs in
  { axioms;
    version = current.version + 1;
    hash = canonical_hash axioms }

(* Walk a concept's atoms.  Used at extension load to keep
   Top_ontology.all_extensions() in sync with what's on disk. *)
let rec atoms_of acc = function
  | C_atom n -> n :: acc
  | C_top | C_bot -> acc
  | C_neg c -> atoms_of acc c
  | C_and (a, b) | C_or (a, b) -> atoms_of (atoms_of acc a) b
  | C_some (_, c) | C_all (_, c) -> atoms_of acc c

let register_axiom_atoms (axs : axiom list) : unit =
  let names =
    List.fold_left (fun acc (sub, sup) ->
      atoms_of (atoms_of acc sub) sup) [] axs
  in
  List.iter (fun name ->
    if Top_ontology.of_string name = None then
      let _ = Top_ontology.add name in ()
  ) names

(* Load top.dl + every ontology/extensions/*.dl deterministically by
   filename order.  Per I-DL-4 the post-restart enumeration is
   stable, so the same filename order on every boot is required;
   atoms appearing in extension axioms are registered with
   [Top_ontology] so [all_extensions ()] reflects on-disk state. *)
let load_full_tbox ~(dir : string) : tbox =
  let top_path = Filename.concat dir "top.dl" in
  let base = load_tbox_file top_path in
  let ext_dir = Filename.concat dir "extensions" in
  if not (Sys.file_exists ext_dir) then base
  else begin
    let files = Sys.readdir ext_dir in
    Array.sort String.compare files;
    Array.fold_left (fun acc fname ->
      if Filename.check_suffix fname ".dl" then begin
        let s = read_file (Filename.concat ext_dir fname) in
        let new_axs = Parse.parse_axiom_decls s in
        register_axiom_atoms new_axs;
        cache_clear ();
        let axioms = acc.axioms @ new_axs in
        { axioms;
          version = acc.version + 1;
          hash = canonical_hash axioms }
      end else acc
    ) base files
  end
