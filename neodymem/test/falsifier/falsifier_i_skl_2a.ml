(* I-SKL-2a falsifier (NEODYMEM.md:2618, §17.4).

   Adversarial probe: build a [Neo_d.value] carrying a non-trivial
   [Refinement.t] (with a sink, a brand, a non-empty enum), encode
   via [bin_io] (the substrate's log persistence path), decode, and
   assert the read-back refinements are *bidirectionally* equal to
   the original under [Refinement.componentwise_subtype]; i.e.,
   sub:R ~sup:R' = true AND sub:R' ~sup:R = true.

   The spec is explicit that byte-equality of the encoded
   refinements field is necessary but not sufficient: a buggy
   normalization could re-derive identical bytes via
   canonicalization round-trip and pass byte-equality while
   failing bidirectional subtype.  This falsifier checks the
   stronger condition.

   Detection signal: post-roundtrip subtype check fails in either
   direction. *)

open Neodymem_core

let mk_refinement () : Refinement.t = {
  Refinement.top with
  enum = Some [ "alpha"; "beta" ];
  brand = Some "UserId";
}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let r_in = mk_refinement () in
    let v_pre : Neo_d.value =
      Neo_d.v_string_with_refinements ~s:"test_payload" ~refinements:r_in
    in
    (* The stored refinements may differ from the input (e.g.,
       v_string_with_refinements strips brand per §10.4.1).  The spec's
       I-SKL-2a refers to the *stored* refinements roundtripping
       bidirectionally, not the inputs. *)
    let r_pre = match v_pre with
      | Neo_d.V_string { refinements; _ } -> refinements
      | _ -> Alcotest.fail "I-SKL-2a: pre-roundtrip constructor mismatch"
    in
    (* Bin_prot roundtrip. *)
    let buf = Bin_prot.Common.create_buf 1024 in
    let n = Neo_d.bin_write_value buf ~pos:0 v_pre in
    let pos_ref = ref 0 in
    let v_post = Neo_d.bin_read_value buf ~pos_ref in
    let _ = n in
    let r_post = match v_post with
      | Neo_d.V_string { refinements; _ } -> refinements
      | _ -> Alcotest.fail "I-SKL-2a: roundtrip altered constructor"
    in
    let fwd =
      Refinement.componentwise_subtype ~sub:r_pre ~sup:r_post
    in
    let bwd =
      Refinement.componentwise_subtype ~sub:r_post ~sup:r_pre
    in
    if not fwd then
      Alcotest.fail
        "I-SKL-2a violated: r_pre is NOT a subtype of r_post post-roundtrip";
    if not bwd then
      Alcotest.fail
        "I-SKL-2a violated: r_post is NOT a subtype of r_pre post-roundtrip";
    (* Defence-in-depth: enum field preserved across the roundtrip
       (brand may be stripped at construction time per §10.4.1, so
       we check parity rather than against the input). *)
    if r_post.enum <> r_pre.enum then
      Alcotest.fail "I-SKL-2a violated: enum field drift";
    if r_post.brand <> r_pre.brand then
      Alcotest.fail "I-SKL-2a violated: brand field drift across roundtrip")
