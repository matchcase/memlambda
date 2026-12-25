(* I-TIME-2 falsifier (NEODYMEM.md:3531).

   Adversarial input: call [Time_testing.mint ~ns ~seq] twice
   with the same (ns, seq).  The For_testing path tracks issued pairs
   in a per-test Hashtbl and is required to raise [Time.Test_collision]
   on any duplicate.

   Detection signal: the second call must raise; if it returns
   successfully, the I-TIME-2 invariant is violated. *)

open Neodymem_core

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let _ = Time_testing.mint ~ns:42L ~seq:7 in
    (* Healthy substrate: the second mint raises Test_collision; we
       catch it here so the body completes cleanly (Missed = no
       failure mode triggered).  A broken substrate that accepts the
       duplicate would fall through to [Alcotest.fail] (Detected). *)
    match Time_testing.mint ~ns:42L ~seq:7 with
    | exception Time_testing.Test_collision -> ()
    | _ -> Alcotest.fail "I-TIME-2 violated: duplicate (ns, seq) accepted")
