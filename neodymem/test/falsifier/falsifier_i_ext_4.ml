(* I-EXT-4 falsifier (NEODYMEM.md:2163, §10.6).

   Adversarial probe: drive [extract_from_amr_node] with
   parser_confidence < 0.6 (below the AMR weak threshold) so the
   §10.4 routing kicks the call onto the LLM-fallback path.  The
   stored result must satisfy result.confidence < 0.8; i.e. it
   tags as `Weak or `Very_weak per §10.5, never `Strong.

   We try a few llm_score values to make sure the discount discipline
   (× 0.7) holds across the range:
     - llm_score = 1.0  ⇒ discounted 0.7  (Weak)
     - llm_score = 0.95 ⇒ discounted 0.665 (Weak)
     - llm_score = 0.5  ⇒ discounted 0.35  (Very_weak)

   Detection signal: any LLM-routed path produces a Strong tag
   (confidence ≥ 0.8). *)

open Neodymem_core
open Neodymem_extract

let amr : Extract.amr_node = {
  variable = "x1";
  concept  = "buy-01";
  args     = [ ":ARG0", Extract.AA_string "alice" ];
}

let input : Extract.input = { utterance = "alice buys"; hint = None }

let probe ~parser_confidence ~llm_score : float =
  match
    Extract.extract_from_amr_node ~input ~amr
      ~parser_confidence ~at:(Time.now ())
      ~llm_score:(Some llm_score) ~spans:[]
  with
  | Ok r -> r.confidence
  | Error e ->
      Alcotest.failf "I-EXT-4: extract failed: %s"
        (Neodymem_error.to_string e)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let cases = [ 1.0; 0.95; 0.5 ] in
    List.iter (fun score ->
      let c = probe ~parser_confidence:0.3 ~llm_score:score in
      let expected = score *. 0.7 in
      if abs_float (c -. expected) > 1e-9 then
        Alcotest.failf
          "I-EXT-4 violated: discount arithmetic broke; \
           llm_score=%.2f expected confidence=%.4f got %.4f"
          score expected c;
      if Extract.confidence_tag c = `Strong then
        Alcotest.failf
          "I-EXT-4 violated: LLM-fallback (score=%.2f) tagged Strong \
           (confidence %.4f ≥ 0.8)" score c)
      cases)
