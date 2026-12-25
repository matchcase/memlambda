(* I-HYP-3 falsifier (NEODYMEM.md:2841, §15.6).

   Adversarial probe: assume a proposition with [confidence < 0.8]
   (the §15.3 STRONG_THRESHOLD floor) under an [utterance] so the
   assumption's [original_source] is [Extraction { parser_confidence
   = 0.5 }].  Per the spec the would-be-source on commit reads
   [original_source] (post-rewrite is irrelevant), so commit
   ~on_conflict:`Retract MUST refuse with [Failed { detail =
   CFD_below_strong_threshold _ }].

   The closed-laundering channel I-HYP-3 closes: if commit read the
   *current* [Hypothetical _] tag instead of [original_source], a
   weak extraction sitting inside a hypothetical fork would
   silently promote.  This falsifier verifies the post-rewrite
   semantics of clause (a).

   Detection signal: commit returns [Promoted _] (the assumption
   reached Real focus) instead of [Failed { CFD_below_strong_threshold _ }]. *)

open Neodymem_core
open Neodymem_api

let with_temp_api ~f =
  let tmp = Filename.temp_file "neodymem-falsifier-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  match Api.create ~dir:tmp ~map_size_gib:1L with
  | Error e ->
      failwith (Printf.sprintf "Api.create: %s"
                  (Neodymem_error.to_string e))
  | Ok api ->
      let cleanup () =
        (match Api.close api with Ok _ -> () | Error _ -> ());
        let rec rm_rf p =
          if Sys.is_directory p then begin
            Array.iter (fun n -> rm_rf (Filename.concat p n))
              (Sys.readdir p);
            Unix.rmdir p
          end else Sys.remove p
        in
        try rm_rf tmp with _ -> ()
      in
      (match f api with
       | x -> cleanup (); x
       | exception e -> cleanup (); raise e)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    with_temp_api ~f:(fun api ->
      let prop = Neo_d.P_holds {
        Neo_d.fid = Id.fresh ();
        predicate = "p_weak";
        args = [];
      } in
      let ctx =
        match
          Api.assume api ~confidence:0.5
            ~utterance:"weak extraction under hypothetical fork"
            prop
        with
        | Ok c -> c
        | Error e ->
            Alcotest.failf "I-HYP-3: assume failed: %s"
              (Neodymem_error.to_string e)
      in
      match Api.commit api ctx ~on_conflict:`Retract with
      | Ok report ->
          (match report.outcome with
           | Neodymem_hypo.Hypo.Failed
               { detail = Neodymem_hypo.Hypo.CFD_below_strong_threshold _; _ } ->
               ()  (* Healthy: commit refused. *)
           | Neodymem_hypo.Hypo.Failed { detail; _ } ->
               let label = match detail with
                 | Neodymem_hypo.Hypo.CFD_would_conflict -> "would_conflict"
                 | Neodymem_hypo.Hypo.CFD_below_strong_threshold _ -> "below_threshold"
                 | _ -> "other"
               in
               Alcotest.failf
                 "I-HYP-3 violated: commit failed with %s, expected CFD_below_strong_threshold"
                 label
           | Neodymem_hypo.Hypo.Promoted _ ->
               Alcotest.fail
                 "I-HYP-3 violated: commit promoted weak extraction (confidence=0.5 < 0.8)"
           | Neodymem_hypo.Hypo.Deferred _ ->
               Alcotest.fail
                 "I-HYP-3 violated: commit returned Deferred for weak extraction; expected Failed")
      | Error e ->
          Alcotest.failf "I-HYP-3: commit returned Error: %s"
            (Neodymem_error.to_string e)))
