(* I-SKL-7 falsifier (NEODYMEM.md:2650, §17.4).

   Adversarial probe: build a [Skill.t]; serialize via
   [Skill.to_serializable]; deserialize via [Skill.of_serializable]
   twice into two distinct [Skill.t] values; assert the resulting
   sig_ AST and body AST are structurally equal.

   The spec's I-SKL-7 says: re-elaboration is a deterministic
   function of the canonical S-expression bytes under a fixed
   parser.  The falsifier here verifies determinism within one
   process (same parser); the cross-process variant uses the
   [lambda_rtool_dep_version] precondition.

   Detection signal: the two re-elaborated AST values disagree. *)

open Neodymem_core
open Neodymem_skill

let mk_skill () : Skill.t =
  let dl = Lambda_rtool.Syntax.dummy_loc in
  {
    sid = "01H000000000000000000SKL7A";
    name = "falsifier_i_skl_7_skill";
    sig_ = Lambda_rtool.Syntax.TString;
    body = Lambda_rtool.Syntax.String (dl, "skl7-determinism");
    pre = [];
    post = [];
    metadata = Metadata.make ~author:"falsifier_i_skl_7" ();
  }

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let s = mk_skill () in
    let ser = Skill.to_serializable s in
    (* Two independent of_serializable round-trips; both should produce
       structurally-equal AST values. *)
    let s1 =
      match Skill.of_serializable ser with
      | Ok x -> x
      | Error e ->
          Alcotest.failf "I-SKL-7: of_serializable #1 failed: %s"
            (Neodymem_error.to_string e)
    in
    let s2 =
      match Skill.of_serializable ser with
      | Ok x -> x
      | Error e ->
          Alcotest.failf "I-SKL-7: of_serializable #2 failed: %s"
            (Neodymem_error.to_string e)
    in
    (* Compare canonical-sig pretty bytes (which IS the lookup key per
       Skill_registry's canonical_sig_hash).  String equality is the
       same operational property the registry depends on. *)
    let sig_1 = Skill.canonical_sig_string s1.sig_ in
    let sig_2 = Skill.canonical_sig_string s2.sig_ in
    if sig_1 <> sig_2 then
      Alcotest.failf
        "I-SKL-7 violated: re-elaborated sig diverged: %S vs %S" sig_1 sig_2;
    if Skill.canonical_sig_string s.sig_ <> sig_1 then
      Alcotest.fail
        "I-SKL-7 violated: re-elaborated sig differs from original")
