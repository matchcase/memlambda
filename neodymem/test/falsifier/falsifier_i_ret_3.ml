(* I-RET-3 falsifier (NEODYMEM.md:2403, §12.6).

   Adversarial probe: composition associativity.  The spec defines
   [▷] as [(|>)] lifted to [Result.t] with score-list shape, where
   each stage takes a [(belief_id * float) list] and returns a
   [(belief_id * float) list], and pins

       (recall ▷ expand) ▷ filter = recall ▷ (expand ▷ filter)

   modulo ε = 1e-9 score-equality.  We construct three stages, run
   the two bracketings on the same input, and verify the resulting
   lists agree pointwise within ε.

   In OCaml the two bracketings are extensionally equal *for pure
   stages*, so the substantive failure mode this probes is a stage
   that leaks hidden state across calls; for example, [Hashtbl]
   iteration order surfaced in [Spread.activate]'s result without
   the documented final-sort would diverge here because
   [bracket_left] and [bracket_right] each invoke [expand] in a
   different position relative to surrounding work.

   Detection signal: the two bracketings disagree in length, in any
   belief_id, or in any score beyond ε. *)

open Neodymem_retrieve

let neighbours : Spread.neighbour_enum = function
  | "A" -> [ Spread.Role, "B"; Spread.Role, "C" ]
  | "B" -> [ Spread.Role, "D" ]
  | "C" -> [ Spread.Role, "D"; Spread.Role, "E" ]
  | _   -> []

(* Stage [recall]: produce initial seeds. *)
let recall (xs : (string * float) list) : (string * float) list = xs

(* Stage [expand]: spread activation from the supplied (bid, score)
   list, treating each entry as a seed. *)
let expand (xs : (string * float) list) : (string * float) list =
  Spread.activate
    ~seeds:xs
    ~budget:64
    ~threshold:0.001
    ~weights:Spread.default_weights
    ~neighbour_cap:8
    ~neighbours
    ()

(* Stage [filter]: pure score-preserving subset.  Drop items with
   score below 0.5; preserve relative order. *)
let filter (xs : (string * float) list) : (string * float) list =
  List.filter (fun (_, s) -> s >= 0.5) xs

let result_eq xs ys =
  if List.length xs <> List.length ys then false
  else
    List.for_all2 (fun (b1, s1) (b2, s2) ->
      String.equal b1 b2 && abs_float (s1 -. s2) <= 1e-9)
      xs ys

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let input = [ "A", 1.0 ] in
    (* (recall ▷ expand) ▷ filter *)
    let bracket_left =
      let recall_then_expand x = expand (recall x) in
      filter (recall_then_expand input)
    in
    (* recall ▷ (expand ▷ filter) *)
    let bracket_right =
      let expand_then_filter x = filter (expand x) in
      expand_then_filter (recall input)
    in
    if not (result_eq bracket_left bracket_right) then
      Alcotest.fail
        "I-RET-3 violated: (recall ▷ expand) ▷ filter ≠ \
         recall ▷ (expand ▷ filter) under ε = 1e-9")
