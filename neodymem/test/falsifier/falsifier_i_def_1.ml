(* I-DEF-1 falsifier (NEODYMEM.md:2035, §9.4 / §17.4 row 3480).

   Adversarial probe: fire a default in two contexts via the
   constructor [Atms.assumption_of_default] (the production minting
   site used by [Defaults.fire]):

     ctx_kind = `Real         ⇒ source = Default def_id
     ctx_kind = `Hypothetical ⇒ source = Hypothetical ctx_id

   In both cases [original_source = Default def_id] (provenance
   carrier per §9.2 / I-HYP-3).

   Detection signal: any constructor pair returns a source whose
   constructor doesn't match its [ctx_kind].  A broken implementation
   that mints a [Default _]-tagged assumption inside a hypothetical
   context would land aids in Real-context labels, violating I-ATMS-4. *)

open Neodymem_core
open Neodymem_atms

let def_id : Atms_types.default_id = "def_falsifier_i_def_1"
let real_ctx_id : Id.context_id = Atms.real_context_id
let hyp_ctx_id  : Id.context_id = "01H000000000000000000HYPCT"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let real_a =
      Atms.assumption_of_default ~ctx_kind:`Real
        ~ctx_id:real_ctx_id ~def_id ~confidence:1.0
    in
    (match real_a.source with
     | Atms_types.Default did ->
         if did <> def_id then
           Alcotest.failf
             "I-DEF-1: Real-ctx source.def_id mismatch: got %s, want %s"
             did def_id
     | _ ->
         Alcotest.fail
           "I-DEF-1 violated: Real-ctx default produced source ≠ Default _");
    let hyp_a =
      Atms.assumption_of_default ~ctx_kind:`Hypothetical
        ~ctx_id:hyp_ctx_id ~def_id ~confidence:1.0
    in
    (match hyp_a.source with
     | Atms_types.Hypothetical c ->
         if c <> hyp_ctx_id then
           Alcotest.failf
             "I-DEF-1: Hyp-ctx source.ctx_id mismatch: got %s, want %s"
             c hyp_ctx_id
     | _ ->
         Alcotest.fail
           "I-DEF-1 violated: Hypothetical-ctx default produced source ≠ Hypothetical _");
    (match real_a.original_source, hyp_a.original_source with
     | Atms_types.Default did_r, Atms_types.Default did_h
       when did_r = def_id && did_h = def_id -> ()
     | _ ->
         Alcotest.fail
           "I-DEF-1: original_source must always be Default def_id"))
