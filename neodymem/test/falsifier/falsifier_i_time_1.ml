(* I-TIME-1 falsifier (NEODYMEM.md:319).

   Adversarial input: hammer [Time.now ()] in a tight loop and assert
   the substrate-global allocator's monotonicity invariant; every
   t_i+1 must compare strictly greater than t_i.

   Detection signal: any pair where [Time.compare t_i+1 t_i <= 0].
   On a healthy substrate the per-ns lock + seq counter guarantee
   strict monotonicity even under contention; the substrate-global
   mutex serializes the read-and-bump.  A broken substrate that drops
   the mutex (or reseeds [_last_ns] without bumping seq) would let two
   calls return the same [(ns, seq)] pair, which the falsifier catches. *)

open Neodymem_core

let iterations = 10_000

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let prev = ref (Time.now ()) in
    for _ = 1 to iterations - 1 do
      let cur = Time.now () in
      if Time.compare cur !prev <= 0 then
        Alcotest.failf
          "I-TIME-1 violated: Time.now non-monotonic; prev=%s cur=%s"
          (Time.to_string !prev) (Time.to_string cur);
      prev := cur
    done)
