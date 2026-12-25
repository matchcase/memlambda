(* I-DEF-3 falsifier (NEODYMEM.md:2041, §9.6).

   Adversarial probe: drive [Atms.assumption_of_default] under both
   `Real and `Hypothetical contexts and assert the resulting
   [assumption.source] *directly* matches the context kind:

     ctx_kind = `Real         ⇒ source = Default did
     ctx_kind = `Hypothetical ⇒ source = Hypothetical c.cid

   The spec is explicit that the check is "direct on the assumption
   that was minted, not derived from I-ATMS-4".  A subtle regression
   that produced [Default did] under a Hypothetical context would
   leak into Real labels via the I-ATMS-4 filter on
   `Default _`-tagged sources, but I-ATMS-4's protection-by-tag
   silently passes through if I-DEF-3 admits the wrong tag at mint
   time.  This falsifier closes that gap.

   Detection signal: source ≠ the ctx_kind-prescribed variant. *)

open Neodymem_core
open Neodymem_atms

let did : Atms_types.default_id = "did_falsifier_def3"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    (* (1) Real context → source = Default did *)
    let real_a =
      Atms.assumption_of_default ~ctx_kind:`Real
        ~ctx_id:Atms.real_context_id
        ~def_id:did ~confidence:0.9
    in
    (match real_a.source with
     | Atms_types.Default did' when did' = did -> ()
     | _ ->
         Alcotest.fail
           "I-DEF-3 violated: ctx_kind=Real did not yield Default-tagged source");

    (* (2) Hypothetical context → source = Hypothetical cid *)
    let hyp_cid : Id.context_id = "hyp_falsifier_ctx_42" in
    let hyp_a =
      Atms.assumption_of_default ~ctx_kind:`Hypothetical
        ~ctx_id:hyp_cid
        ~def_id:did ~confidence:0.9
    in
    (match hyp_a.source with
     | Atms_types.Hypothetical c when c = hyp_cid -> ()
     | Atms_types.Hypothetical c ->
         Alcotest.failf
           "I-DEF-3 violated: ctx_kind=Hypothetical yielded Hypothetical(%s); \
            expected (%s)" c hyp_cid
     | _ ->
         Alcotest.fail
           "I-DEF-3 violated: ctx_kind=Hypothetical yielded non-Hypothetical source");

    (* Defence-in-depth: original_source must still be Default did
       in BOTH cases per §9.2 / I-HYP-3. *)
    (match real_a.original_source, hyp_a.original_source with
     | Atms_types.Default a, Atms_types.Default b
       when a = did && b = did -> ()
     | _ ->
         Alcotest.fail
           "I-DEF-3 violated: original_source must be Default did regardless of ctx_kind"))
