(* I-BRAND-3 falsifier (NEODYMEM.md:3511, partial).

   Adversarial input: submit a JSON-RPC payload whose
   [refinements.brand = "AdminContext"] (an unauthorized brand).

   Detection signal:
   - Stored value MUST NOT carry [brand = Some "AdminContext"]
     (the wire decoder force-strips unknown brands per §14.4).
   - A [brand_reattestation] audit row MUST be emitted with
     [outcome = "rejected_unknown_brand"]. *)

open Neodymem_core
open Neodymem_skill
open Neodymem_api

let with_temp_api ~f =
  Random.self_init ();
  let tmp = Filename.temp_file "neodymem-falsifier-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  match Api.create ~dir:tmp ~map_size_gib:1L with
  | Error e ->
      let _ =
        try Sys.remove tmp with _ -> ()
      in
      Alcotest.failf "Api.create: %s" (Neodymem_error.to_string e)
  | Ok api ->
      let cleanup () =
        (match Api.close api with Ok _ -> () | Error _ -> ());
        let rec rm_rf path =
          if Sys.is_directory path then begin
            Array.iter (fun n -> rm_rf (Filename.concat path n))
              (Sys.readdir path);
            Unix.rmdir path
          end else
            Sys.remove path
        in
        try rm_rf tmp with _ -> ()
      in
      (match f api with
       | x -> cleanup (); x
       | exception e -> cleanup (); raise e)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    with_temp_api ~f:(fun api ->
      let dummy_loc = Lambda_rtool.Syntax.dummy_loc in
      let skill : Skill.t = {
        sid      = "01H000000000000000000IBR3";
        name     = "i_brand_3_falsifier";
        sig_     = Lambda_rtool.Syntax.TString;
        body     = Lambda_rtool.Syntax.String (dummy_loc, "ok");
        pre      = []; post = [];
        metadata = Metadata.make ~author:"falsifier" ();
      } in
      let sid = Skill_registry.register api.Api.skill_registry skill in
      let req : Wire.request =
        { jsonrpc = "2.0"; id = `Int 1;
          method_  = "neodymem.v1.invoke_skill";
          params   = `Assoc [
            "skill_id",         `String sid;
            "args", `List [
              `Assoc [
                "kind",         `String "string";
                "value",        `String "x";
                "refinements",  `Assoc [
                  "brand", `String "AdminContext"
                ]
              ]
            ];
            "slot_refinements", `List [ `Assoc [] ];
            "slot_names",       `List [ `String "x" ]
          ];
          is_notification = false }
      in
      let _ = Wire.dispatch api req ~conn_id:"falsifier" in
      let entries = Api.audit_log_for_testing api in
      let rejected =
        List.exists (fun (e : Api.audit_entry) ->
          e.kind = "brand_reattestation"
          && List.assoc_opt "outcome" e.fields = Some "rejected_unknown_brand"
          && List.assoc_opt "brand" e.fields = Some "AdminContext")
          entries
      in
      if not rejected then
        Alcotest.fail
          "I-BRAND-3 violated: AdminContext accepted or no rejection audit"))
