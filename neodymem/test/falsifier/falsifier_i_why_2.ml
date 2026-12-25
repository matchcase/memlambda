(* I-WHY-2 falsifier (NEODYMEM.md:2853, §16.6).

   Adversarial probe: build the same justification tree twice and
   assert [Justification.pretty] returns byte-identical strings.

   The spec's substantive claim is determinism *across substrates
   whose Hashtbl iteration order differs*.  Within a single OCaml
   process two trees built from the same call sequence reuse the
   same hashtable; the falsifier here is the in-process variant;
   any non-determinism within [pretty] (e.g., a random seed leaking
   in from blake2b state) would surface.  The cross-substrate
   variant requires a multi-process scenario that lands in
   integration testing.

   Detection signal: bytes differ. *)

open Neodymem_core
open Neodymem_atms

let mk_assumption () : Atms_types.assumption = {
  aid = 42;
  source = Atms_types.User_assertion;
  original_source = Atms_types.User_assertion;
  confidence = 0.91;
  introduced_at = { Time.ns = 12_345L; seq = 0 };
}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let a = mk_assumption () in
    let t1 = Justification.from_assumption
               ~caller_ctx_kind:Justification.Caller_ctx_kind.Real a in
    let t2 = Justification.from_assumption
               ~caller_ctx_kind:Justification.Caller_ctx_kind.Real a in
    let s1 = Justification.pretty t1 in
    let s2 = Justification.pretty t2 in
    if s1 <> s2 then
      Alcotest.failf
        "I-WHY-2 violated: pretty produced different bytes:\n%s\nvs\n%s"
        s1 s2;
    (* Defence-in-depth: derived tree with multiple premises. *)
    let derived_tree =
      Justification.from_derived
        ~caller_ctx_kind:Justification.Caller_ctx_kind.Real
        ~rule:"falsifier-rule"
        ~premises:[ Justification.J_assumption a;
                    Justification.J_assumption a ]
    in
    let d1 = Justification.pretty derived_tree in
    let d2 = Justification.pretty derived_tree in
    if d1 <> d2 then
      Alcotest.fail "I-WHY-2 violated: pretty non-deterministic on derived tree")
