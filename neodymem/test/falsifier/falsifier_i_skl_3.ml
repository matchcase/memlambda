(* I-SKL-3 falsifier (NEODYMEM.md:2627, §17.4).

   Adversarial probe: build a [Neo_d.value] whose [refinements.sink]
   has [position = "Final"] but whose [taint_lineage] is NOT
   [TL_template _] (the only legal introduction form per §6.5).
   Pass it as an arg to [Api.invoke_skill]; assert the result is
   [Error (Skill_invocation_blocked_by_taint _)].

   The substrate must reject this at the §14.2 tool-call argument-
   binding entry point.  A regression that admitted a Final-sink
   value with non-template lineage would surface as either a
   silent acceptance or a wrong error variant.

   Detection signal: invoke_skill returns Ok, OR returns an error
   variant other than [Skill_invocation_blocked_by_taint]. *)

open Neodymem_core
open Neodymem_skill
open Neodymem_api

let with_temp_api ~f =
  let tmp = Filename.temp_file "neodymem-falsifier-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  match Api.create ~dir:tmp ~map_size_gib:1L with
  | Error e -> failwith (Neodymem_error.to_string e)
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
      let dl = Lambda_rtool.Syntax.dummy_loc in
      let skill : Skill.t = {
        sid = "01H000000000000000000SKL3A";
        name = "falsifier_i_skl_3_skill";
        sig_ = Lambda_rtool.Syntax.TString;
        body = Lambda_rtool.Syntax.String (dl, "ok");
        pre = []; post = [];
        metadata = Metadata.make ~author:"falsifier_i_skl_3" ();
      } in
      let _ : Id.skill_id =
        Skill_registry.register api.Api.skill_registry skill
      in
      let bad_arg =
        Neo_d_testing.mint_final_sink_no_lineage
          ~payload:"adversarial"
      in
      match Api.invoke_skill api ~skill ~args:[bad_arg]
              ~slot_refinements:[Refinement.top]
              ~slot_names:["arg0"]
      with
      | Error (Neodymem_error.Skill_invocation_blocked_by_taint _) ->
          ()  (* healthy: rejection fired *)
      | Error other ->
          Alcotest.failf
            "I-SKL-3 violated: invoke_skill returned wrong error: %s"
            (Neodymem_error.to_string other)
      | Ok _ ->
          Alcotest.fail
            "I-SKL-3 violated: invoke_skill admitted Final-sink + \
             TL_untrusted arg"))
