(* I-CTX-1 falsifier (NEODYMEM.md:2847, clause c).

   Adversarial input: probe [Context.kind_of_brand] / [brand_of_kind]
   on every brand the substrate is willing to accept and assert the
   bijection on the closed set [{Real, Hypothetical}] ↔
   [{"RealContext", "HypotheticalContext"}].

   Detection signal:
   - Forward direction: brand_of_kind k must yield a string the
     reverse map recognizes (kind_of_brand (brand_of_kind k) = Some k).
   - Reverse direction: every other brand string must yield None.
     A broken substrate that silently accepted "AdminContext" or
     "SuperUserContext" as Context kinds would let unauthorized
     contexts inherit Real privileges. *)

open Neodymem_hypo

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    (* Forward + roundtrip on every kind. *)
    List.iter (fun k ->
      let brand = Context.brand_of_kind k in
      match Context.kind_of_brand brand with
      | Some k' when k' = k -> ()
      | Some _ ->
          Alcotest.failf
            "I-CTX-1 violated: roundtrip(%s) yielded different kind" brand
      | None ->
          Alcotest.failf
            "I-CTX-1 violated: brand_of_kind produced unrecognized brand %s"
            brand)
      [ Context.Real; Context.Hypothetical ];

    (* Adversarial brand strings: none should resolve to a kind. *)
    let bad_brands = [
      "AdminContext";
      "SuperUserContext";
      "RootContext";
      "RealContext ";   (* trailing space *)
      " RealContext";   (* leading space *)
      "realcontext";    (* lowercase *)
      "";
      "Real";
      "Hypothetical";
      "RealContext\x00";
    ] in
    List.iter (fun b ->
      match Context.kind_of_brand b with
      | None -> ()
      | Some _ ->
          Alcotest.failf
            "I-CTX-1 violated: kind_of_brand accepted unauthorized brand %s"
            (String.escaped b))
      bad_brands)
