(* §17.4 falsifier runner: adversarial-test convention.

   A falsifier "succeeds" by exposing a failure mode.  The adapter
   inverts the usual exception-means-failure semantics:

   - Body throws (Alcotest.fail / Failure / Assert_failure / ...) ⇒
     [`Detected]: the failure mode WAS triggered, the falsifier
     successfully exposed it.
   - Body completes cleanly ⇒ [`Missed]; the failure mode was NOT
     triggered, which means the substrate's invariant is *currently*
     intact OR the falsifier is too weak.  CI flags this as a
     potential regression worth investigating.

   The §17.4 contract for individual falsifier files: each exposes a
   [run : unit -> [`Detected | `Missed]] returning the outcome.  This
   runner is the primitive they share. *)

let run_one (body : unit -> unit) : [`Detected | `Missed] =
  match body () with
  | () -> `Missed
  | exception _ -> `Detected
