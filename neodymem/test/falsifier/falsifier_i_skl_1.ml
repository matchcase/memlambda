(* I-SKL-1 falsifier (NEODYMEM.md:2615, §17.4).

   Adversarial probe: construct a [Skill.t] with a known [sig_],
   register it via [Skill_registry.register], then call
   [Skill_registry.lookup_by_sig] on the same [sig_] and assert
   the registered [sid] appears in the returned list.

   Defence-in-depth:
     - register two distinct sids under the same [sig_] and assert
       both come back from [lookup_by_sig];
     - register one sid under signature S1 and one under S2; assert
       lookup_by_sig S1 contains only the first sid (no
       cross-signature contamination via canonical-hash collision).

   Detection signal: registration round-trip drops a sid; or a
   sid registered under one signature appears under a different
   signature's lookup. *)

open Neodymem_core
open Neodymem_skill

let mk_skill ~sid ~sig_ : Skill.t =
  let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
  {
    sid;
    name = sid ^ "-falsifier";
    sig_;
    body = Lambda_rtool.Syntax.String (dummy_loc, "ok");
    pre = [];
    post = [];
    metadata = Metadata.make ~author:"falsifier_i_skl_1" ();
  }

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let r = Skill_registry.create () in
    let sid_1 = "01H000000000000000000SKL1A" in
    let sid_2 = "01H000000000000000000SKL1B" in
    let sid_3 = "01H000000000000000000SKL1C" in
    let s1 = mk_skill ~sid:sid_1 ~sig_:Lambda_rtool.Syntax.TString in
    let s2 = mk_skill ~sid:sid_2 ~sig_:Lambda_rtool.Syntax.TString in
    let s3 = mk_skill ~sid:sid_3 ~sig_:Lambda_rtool.Syntax.TInt in
    let _ = Skill_registry.register r s1 in
    let _ = Skill_registry.register r s2 in
    let _ = Skill_registry.register r s3 in
    let hits_str = Skill_registry.lookup_by_sig r Lambda_rtool.Syntax.TString in
    if not (List.mem sid_1 hits_str) then
      Alcotest.fail
        "I-SKL-1 violated: sid_1 missing from lookup_by_sig TString";
    if not (List.mem sid_2 hits_str) then
      Alcotest.fail
        "I-SKL-1 violated: sid_2 missing from lookup_by_sig TString";
    let hits_int = Skill_registry.lookup_by_sig r Lambda_rtool.Syntax.TInt in
    if not (List.mem sid_3 hits_int) then
      Alcotest.fail
        "I-SKL-1 violated: sid_3 missing from lookup_by_sig TInt";
    if List.mem sid_3 hits_str then
      Alcotest.fail
        "I-SKL-1 violated: sid_3 (TInt) leaked into TString lookup";
    if List.mem sid_1 hits_int then
      Alcotest.fail
        "I-SKL-1 violated: sid_1 (TString) leaked into TInt lookup")
