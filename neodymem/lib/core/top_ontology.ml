(* §4.8: Top ontology concepts (the 13).  [private string] at the
   .mli boundary; runtime extension table per §4.8 / I-DL-4 backstop. *)

type concept = string [@@deriving bin_io, sexp]

let event        : concept = "Event"
let fluent       : concept = "Fluent"
let time         : concept = "Time"
let agent        : concept = "Agent"
let obj          : concept = "Object"
let role         : concept = "Role"
let belief       : concept = "Belief"
let proposition  : concept = "Proposition"
let justification: concept = "Justification"
let context      : concept = "Context"
let episode      : concept = "Episode"
let mop          : concept = "Mop"
let skill        : concept = "Skill"

let all : concept list =
  [ event; fluent; time; agent; obj; role; belief; proposition;
    justification; context; episode; mop; skill ]

let extension_table : (string, concept) Hashtbl.t = Hashtbl.create 16

let of_string s : concept option =
  if List.mem s all then Some s
  else Hashtbl.find_opt extension_table s

let to_string c = c

let add s : (concept, [`Already_registered | `Reserved_name]) result =
  if List.mem s all then Error `Reserved_name
  else if Hashtbl.mem extension_table s then Error `Already_registered
  else begin
    Hashtbl.add extension_table s s;
    Ok s
  end

let all_extensions () : concept list =
  Hashtbl.fold (fun _ v acc -> v :: acc) extension_table []
