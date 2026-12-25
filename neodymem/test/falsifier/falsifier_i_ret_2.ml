(* I-RET-2 falsifier (NEODYMEM.md:2400, §12.6).

   Adversarial probe: build a high-fanout graph (every node has
   many neighbours via Role edges, all weight ≥ default threshold)
   so the spreading-activation worklist could blow past [budget];
   set budget = 32 and verify [Spread_testing.activate_with_stats]
   reports visited_count ≤ 32.

   Detection signal: visited_count > budget.  A broken
   implementation that forgets the budget check would visit
   strictly more than budget nodes given enough fanout. *)

open Neodymem_retrieve
(* [Spread_testing] is in the wrapped-false [neodymem.retrieve_testing]
   library so it is accessible as a top-level module without an
   [open Neodymem_retrieve_testing]. *)

let n_nodes = 256
let fanout = 32
let budget = 32

let neighbours : Spread.neighbour_enum = fun bid ->
  let i =
    try int_of_string (String.sub bid 1 (String.length bid - 1))
    with _ -> 0
  in
  let acc = ref [] in
  for k = 1 to fanout do
    let j = (i + k) mod n_nodes in
    acc := (Spread.Role, Printf.sprintf "n%d" j) :: !acc
  done;
  !acc

let weights : Spread.edge_weights = {
  Spread.default_weights with role = 0.95
}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let _, stats =
      Spread_testing.activate_with_stats
        ~seeds:[ "n0", 1.0 ]
        ~budget
        ~threshold:0.001
        ~weights
        ~neighbour_cap:fanout
        ~neighbours
        ()
    in
    if stats.visited_count > budget then
      Alcotest.failf
        "I-RET-2 violated: visited %d nodes (budget = %d)"
        stats.visited_count budget)
