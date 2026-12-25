(* I-EXT-1 falsifier (NEODYMEM.md:2154, §10.6).

   Adversarial probe: drive [extract_from_amr_node] twice with the
   *same* input.  Determinism on the AMR → neo-D normalizer means
   both calls produce byte-identical [event_or_fluent] terms.

   Detection signal: the two runs differ on any field of the result
   record other than the identity-of-the-Result wrapper.  We compare
   via [Marshal.to_string] roundtrip so we don't have to write a
   structural-equality function over [Neo_d.event_or_fluent]. *)

open Neodymem_core
open Neodymem_extract

let amr : Extract.amr_node = {
  variable = "x1";
  concept  = "want-01";
  args     = [
    ":ARG0", Extract.AA_string "alice";
    ":ARG1", Extract.AA_int 42L;
  ];
}

let input : Extract.input = { utterance = "alice wants forty-two"; hint = None }

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let at = Time.now () in
    let one =
      match
        Extract.extract_from_amr_node ~input ~amr
          ~parser_confidence:0.9
          ~at ~llm_score:None ~spans:[ (0, 5); (6, 11) ]
      with
      | Ok r -> r
      | Error e ->
          Alcotest.failf "I-EXT-1: extract failed: %s"
            (Neodymem_error.to_string e)
    in
    let two =
      match
        Extract.extract_from_amr_node ~input ~amr
          ~parser_confidence:0.9
          ~at ~llm_score:None ~spans:[ (0, 5); (6, 11) ]
      with
      | Ok r -> r
      | Error e ->
          Alcotest.failf "I-EXT-1: extract failed (run 2): %s"
            (Neodymem_error.to_string e)
    in
    let bytes_equal a b =
      Marshal.to_string a [Marshal.No_sharing]
      = Marshal.to_string b [Marshal.No_sharing]
    in
    if not (bytes_equal one.term two.term) then
      Alcotest.fail
        "I-EXT-1 violated: same AMR input produced different terms";
    if one.confidence <> two.confidence then
      Alcotest.fail
        "I-EXT-1 violated: same AMR input produced different confidence")
