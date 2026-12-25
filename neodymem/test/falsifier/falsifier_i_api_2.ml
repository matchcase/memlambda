(* I-API-2 falsifier (NEODYMEM.md:3327, §16.6).

   Adversarial probe: roundtrip representative payloads through
   [@@deriving sexp] (the substrate's serializable form) and assert
   the post-roundtrip value equals the pre-roundtrip value.

   Coverage:
     (c) [outcome_kind] polymorphic variant; every variant
         ({Success, Failure, Partial, Aborted, Unknown}) round-trips
     (d) [Time.t] with non-zero [seq]; preserves both [ns] and [seq]

   The full I-API-2 representative payload set covers JSON wire
   roundtrip on the §16.2 dispatcher; sexp roundtrip is the
   substrate-side determinism gate that the wire layer reduces to.

   Detection signal: any pre/post pair disagrees. *)

open Neodymem_core
open Neodymem_procedural

let outcome_kind_str (k : Procedural.outcome_kind) : string =
  match k with
  | `Success -> "Success" | `Failure -> "Failure"
  | `Partial -> "Partial" | `Aborted -> "Aborted"
  | `Unknown -> "Unknown"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    (* (d) Time.t with non-zero seq. *)
    let t_pre : Time.t = { ns = 1_234_567_890L; seq = 7 } in
    let s = Time.sexp_of_t t_pre in
    let t_post = Time.t_of_sexp s in
    if t_pre.ns <> t_post.ns then
      Alcotest.failf
        "I-API-2 violated: Time.t ns roundtrip drift %Ld → %Ld"
        t_pre.ns t_post.ns;
    if t_pre.seq <> t_post.seq then
      Alcotest.failf
        "I-API-2 violated: Time.t seq roundtrip drift %d → %d"
        t_pre.seq t_post.seq;

    (* (c) outcome_kind polymorphic variant. *)
    List.iter (fun k ->
      let oc_pre : Procedural.outcome = { kind = k; reason = None } in
      let s = Procedural.sexp_of_outcome oc_pre in
      let oc_post = Procedural.outcome_of_sexp s in
      if oc_post.kind <> k then
        Alcotest.failf
          "I-API-2 violated: outcome.kind=%s roundtripped to %s"
          (outcome_kind_str k) (outcome_kind_str oc_post.kind))
      [ `Success; `Failure; `Partial; `Aborted; `Unknown ];

    (* Outcome with reason field roundtrips too. *)
    let oc_pre : Procedural.outcome =
      { kind = `Failure; reason = Some "hand-built reason" }
    in
    let s = Procedural.sexp_of_outcome oc_pre in
    let oc_post = Procedural.outcome_of_sexp s in
    if oc_post.kind <> oc_pre.kind || oc_post.reason <> oc_pre.reason then
      Alcotest.fail "I-API-2 violated: outcome with reason field did not roundtrip")
