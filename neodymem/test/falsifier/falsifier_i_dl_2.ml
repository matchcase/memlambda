(* I-DL-2 falsifier (NEODYMEM.md:1871, §8.6).

   Adversarial probe: build an ABox with 100 entity instances under
   the v1 top ontology and time [Dl.classify] on each.  Per spec:
   "≤ 50 ms for |ABox| ≤ 100 instances against the v1 top ontology,
   on a modern laptop."  We probe with a 5× safety factor (250 ms)
   on ABoxes of size ≤ 100 to allow CI variance.

   Detection signal: any single classify call exceeds the 5× budget
   (250 ms total); captures runaway non-termination (e.g., infinite
   loop on a stuck tableau branch) far below where the 50 ms spec
   target fires.  CI machines may be slower than "modern laptop"; we
   widen the gate to avoid spurious failures while still catching
   non-termination. *)

open Neodymem_core
open Neodymem_dl.Dl_types
module Dl = Neodymem_dl.Dl

let budget_s : float = 0.250  (* 250 ms = 5× spec ceiling *)

let load_top_dl () : tbox =
  Dl.load_tbox_string {|
    (tbox
      (subsumes Episode (some has_outcome Outcome))
      (subsumes Belief  (some has_label AssumptionLabel))
      (subsumes Event   (some happens_at Time))
      (disjoint Agent Object))
  |}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    Dl.cache_clear ();
    let tbox = load_top_dl () in
    let entities = Array.init 100 (fun _ -> Id.fresh ()) in
    let abox : abox = {
      instances =
        Array.to_list entities
        |> List.mapi (fun i e ->
             let cls = match i mod 4 with
               | 0 -> "Episode"
               | 1 -> "Belief"
               | 2 -> "Event"
               | _ -> "Agent"
             in
             (e, C_atom cls));
      role_facts = [];
    } in
    Array.iter (fun e ->
      let t0 = Unix.gettimeofday () in
      let _ = Dl.classify ~tbox ~abox e in
      let elapsed = Unix.gettimeofday () -. t0 in
      if elapsed > budget_s then
        Alcotest.failf
          "I-DL-2 violated: classify took %.3f s (> %.3f s budget)"
          elapsed budget_s)
      entities)
