(* §19.1 scenario generator.  Three sizes per the §19.1 table
   (Small / Medium / Large) pinning (N_events, N_predicates,
   N_entities, N_episodes, N_defaults, N_hypo_ops).

   M11 slice 1 implements only [generate_propositions], which builds
   a deterministic stream of [Neo_d.proposition] values from a fixed
   seed.  Slice 2+ extends this with episode/default/hypo-op
   generation per the full §19.1 mix. *)

open Neodymem_core

type t = {
  name           : string;
  n_events       : int;
  n_predicates   : int;
  n_entities     : int;
  n_episodes     : int;
  n_defaults     : int;
  n_hypo_ops     : int;
  seed           : int;
}

let small = {
  name = "small";
  n_events = 10_000;
  n_predicates = 64;
  n_entities = 1_000;
  n_episodes = 200;
  n_defaults = 4;
  n_hypo_ops = 50;
  seed = 0xC0FFEE;
}

let medium = {
  name = "medium";
  n_events = 100_000;
  n_predicates = 256;
  n_entities = 10_000;
  n_episodes = 2_000;
  n_defaults = 4;
  n_hypo_ops = 500;
  seed = 0xC0FFEE;
}

let large = {
  name = "large";
  n_events = 1_000_000;
  n_predicates = 1_024;
  n_entities = 100_000;
  n_episodes = 20_000;
  n_defaults = 4;
  n_hypo_ops = 5_000;
  seed = 0xC0FFEE;
}

let by_name = function
  | "small"  -> Some small
  | "medium" -> Some medium
  | "large"  -> Some large
  | _ -> None

let predicate_name (i : int) : string =
  Printf.sprintf "p_%04d" i

let entity_id_str (i : int) : string =
  Printf.sprintf "e_%06d" i

(* M11 slice 1: generate [s.n_events] [P_holds] propositions cycling
   through the predicate and entity pools.  Each proposition has one
   [V_id] argument (Subject role); enough to exercise ingest +
   holds_now lookup paths.  Subsequent slices add Object roles, fluent
   diversity, and time-spread args. *)
let generate_propositions (s : t) : Neo_d.proposition list =
  let rng = Random.State.make [| s.seed |] in
  let mk_prop _i =
    let p_idx = Random.State.int rng s.n_predicates in
    let e_idx = Random.State.int rng s.n_entities in
    let predicate = predicate_name p_idx in
    let arg : Neo_d.value = Neo_d.v_id_unbranded (entity_id_str e_idx) in
    let f : Neo_d.fluent = {
      fid       = Printf.sprintf "%s/%d" predicate e_idx;
      predicate;
      args      = [ arg ];
    } in
    Neo_d.P_holds f
  in
  List.init s.n_events mk_prop
