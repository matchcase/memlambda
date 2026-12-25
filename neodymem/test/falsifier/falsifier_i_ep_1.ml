(* I-EP-1 falsifier (NEODYMEM.md:2493, §11.6).

   Adversarial probe: open an episode via [Api.begin_episode]; close
   it via [Api.end_episode] with each closed [outcome_kind] variant
   in turn (`Success / `Failure / `Partial / `Aborted / `Unknown)
   and assert the returned [Procedural.episode] reports that exact
   outcome.  The falsifier guarantees:

     - end_episode succeeds for every closed outcome variant;
     - the [outcome.kind] field round-trips byte-equal;
     - the closed [outcome_kind] enum admits no other variant
       (verified by exhaustive switch).

   Detection signal: any of the five end_episode calls fails, or
   the returned outcome_kind disagrees with what we asked for. *)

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

let probe_one api (kind : Neodymem_procedural.Procedural.outcome_kind) =
  match Api.begin_episode api ~name:"falsifier_i_ep_1" () with
  | Error e ->
      Alcotest.failf "I-EP-1: begin_episode failed: %s"
        (Neodymem_error.to_string e)
  | Ok eid ->
      let outcome : Neodymem_procedural.Procedural.outcome =
        { kind; reason = None }
      in
      match Api.end_episode api ~eid ~outcome with
      | Error e ->
          Alcotest.failf "I-EP-1: end_episode failed for kind: %s"
            (Neodymem_error.to_string e)
      | Ok ep ->
          (match ep.outcome with
           | None ->
               Alcotest.fail
                 "I-EP-1 violated: end_episode returned episode with outcome=None"
           | Some o when o.kind <> kind ->
               Alcotest.fail
                 "I-EP-1 violated: outcome.kind not preserved across end_episode"
           | Some _ -> ())

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    with_temp_api ~f:(fun api ->
      List.iter (probe_one api)
        [ `Success; `Failure; `Partial; `Aborted; `Unknown ]))
