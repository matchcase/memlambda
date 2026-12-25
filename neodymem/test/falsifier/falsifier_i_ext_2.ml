(* I-EXT-2 falsifier (NEODYMEM.md:2157, §10.6).

   Adversarial input: drive [extract_from_amr_node] with
   parser_confidence = 0.3 (well below the §10.4 weak threshold of
   0.6) and llm_score = Some 0.95.  The §10.3 LLM-fallback path
   discounts the LLM score by 0.7 (= 0.665); the result's confidence
   must satisfy [result.confidence ≤ source.parser_confidence], i.e.
   the substrate must not inflate the stored parser_confidence above
   the routed (discounted) score.

   Detection signal: extracted [result.confidence > stored_pc] where
   stored_pc is the [parser_confidence] field carried back on the
   [Extraction _] source.  A broken implementation that records the
   *raw* parser_confidence (0.3) on source while reporting the
   discounted-LLM confidence (0.665) on result.confidence would
   trigger this. *)

open Neodymem_core
open Neodymem_extract

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let amr : Extract.amr_node = {
      variable = "x1";
      concept  = "buy-01";
      args     = [
        ":ARG0", Extract.AA_string "alice";
        ":ARG1", Extract.AA_string "bread";
      ];
    } in
    let input : Extract.input = { utterance = "alice buys bread"; hint = None } in
    let res =
      Extract.extract_from_amr_node
        ~input ~amr
        ~parser_confidence:0.3
        ~at:(Time.now ())
        ~llm_score:(Some 0.95)
        ~spans:[]
    in
    match res with
    | Error e ->
        Alcotest.failf "I-EXT-2: extract_from_amr_node failed: %s"
          (Neodymem_error.to_string e)
    | Ok r ->
        let stored_pc =
          match r.source with
          | Atms_types.Extraction { parser_confidence; _ } -> parser_confidence
          | _ -> Alcotest.fail "I-EXT-2: source not Extraction _"
        in
        if r.confidence > stored_pc then
          Alcotest.failf
            "I-EXT-2 violated: result.confidence=%.4f > source.parser_confidence=%.4f"
            r.confidence stored_pc)
