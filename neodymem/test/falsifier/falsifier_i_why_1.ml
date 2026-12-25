(* I-WHY-1 falsifier (NEODYMEM.md:2850, §16.6).

   Adversarial probe: assume a proposition in a hypothetical context
   (so the resulting assumption's source is [Hypothetical _]); call
   [Api.why] with [caller_ctx_kind = Real] on the resulting mid;
   assert the [J_assumption] node is rewritten to [J_redacted_hypo]
   with reason [Context_confined].

   The only path Api.why offers a mid for a Hypothetical-sourced
   assumption is to first commit it (would change source) or
   directly remember a pre-tagged Hypothetical assumption.  Since
   API.assume returns a Context.t (not a mid), we use a workaround:
   register a Hypothetical-tagged assumption directly via
   [Atms.add_assumption] and an explicit memory_table insert, then
   query why under Real and assert redaction.

   Detection signal: the root node of the why tree is [J_assumption]
   under a Real caller; i.e., the redaction filter failed. *)

open Neodymem_core
open Neodymem_atms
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
      let hyp_cid : Id.context_id = "ctx_falsifier_why1" in
      let aid =
        Atms.add_assumption api.Api.atms {
          aid = -1;
          source = Atms_types.Hypothetical hyp_cid;
          original_source = Atms_types.User_assertion;
          confidence = 0.9;
          introduced_at = Time.now ();
        }
      in
      let mid : Id.memory_id = Id.fresh () in
      Hashtbl.replace api.Api.memory_table mid {
        Api.aid; introduced_at = Time.now ();
      };
      match Api.why api mid ~caller_ctx_kind:Api.Context.Real () with
      | Error e ->
          Alcotest.failf "I-WHY-1: why failed: %s"
            (Neodymem_error.to_string e)
      | Ok tree ->
          (match Justification.root_node tree with
           | Justification.J_redacted_hypo { reason; _ } ->
               (match reason with
                | Justification.Context_confined -> ()
                | _ ->
                    Alcotest.fail
                      "I-WHY-1 violated: redacted_hypo had wrong reason variant")
           | Justification.J_assumption a ->
               Alcotest.failf
                 "I-WHY-1 violated: Real caller saw J_assumption with \
                  source=Hypothetical (aid=%d)" a.aid
           | _ ->
               Alcotest.fail
                 "I-WHY-1 violated: unexpected root node variant")))
