(* I-RET-1 falsifier (NEODYMEM.md:2397, §12.6).

   Adversarial input: same graph topology, two runs:
   - short-path graph: seed [A] → [X] in one Role hop.
   - long-path graph:  seed [A] → [B] → [C] → [D] → [X] (four Role hops).
   Both use the same per-edge Role weight (default 0.7).  The
   spreading-activation algorithm must satisfy
       long_path_activation(X) ≤ short_path_activation(X) × w^3
   where w is the per-edge weight (3 = number of *additional* edges
   in the long path beyond the short one).

   Detection signal: long_path_activation(X) > short × w^3 + ε.
   A broken implementation that adds activation across paths instead
   of taking the max, or that under-decays long paths, would trigger
   this. *)

open Neodymem_retrieve

let role_weight = 0.7
let weights : Spread.edge_weights = { Spread.default_weights with role = role_weight }

let activation_of (xs : (string * float) list) (target : string) : float =
  match List.assoc_opt target xs with
  | Some s -> s
  | None -> 0.0

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let neighbours_short : Spread.neighbour_enum = function
      | "A" -> [ Spread.Role, "X" ]
      | _   -> []
    in
    let neighbours_long : Spread.neighbour_enum = function
      | "A" -> [ Spread.Role, "B" ]
      | "B" -> [ Spread.Role, "C" ]
      | "C" -> [ Spread.Role, "D" ]
      | "D" -> [ Spread.Role, "X" ]
      | _   -> []
    in
    let short =
      Spread.activate
        ~seeds:[ "A", 1.0 ]
        ~budget:100
        ~threshold:0.001
        ~weights
        ~neighbours:neighbours_short
        ()
    in
    let long =
      Spread.activate
        ~seeds:[ "A", 1.0 ]
        ~budget:100
        ~threshold:0.001
        ~weights
        ~neighbours:neighbours_long
        ()
    in
    let s = activation_of short "X" in
    let l = activation_of long "X" in
    let bound = s *. (role_weight ** 3.0) +. 1e-9 in
    if l > bound then
      Alcotest.failf
        "I-RET-1 violated: long-path act(X)=%.6f > bound (short=%.6f × w^3 = %.6f)"
        l s bound;
    if s <= 0.0 || l <= 0.0 then
      Alcotest.failf
        "I-RET-1: target unreachable (short=%.6f, long=%.6f)" s l)
