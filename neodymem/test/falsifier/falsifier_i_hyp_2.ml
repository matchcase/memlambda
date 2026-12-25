(* I-HYP-2 falsifier (NEODYMEM.md:2838, §15.6).

   Adversarial probe: replicate the [commit_with_conflicts] bench
   setup at small scale; pre-stage 3 parent assumptions in Real
   with their belief_label inner-sets, fork a hypothetical context
   with one child assumption, register {parent_aid, child_aid}
   nogoods to manufacture 3 conflicts.  Run [Api.commit
   ~on_conflict:`Retract]; assert that no surviving belief in
   [atms.belief_label] has any inner-set containing any of the
   three retracted parent_aids.

   The "no surviving dependency" is what I-HYP-2 pins: after the
   atomic retract loop, every belief whose label depended on
   [parent_aid] either lost its sole inner-set (label becomes
   empty) or had its parent_aid scrubbed.

   Detection signal: any retracted aid still appears in a live
   belief_label inner-set after commit. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_hypo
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
      let n_conflicts = 3 in
      (* Pre-stage parent assumptions + belief_labels. *)
      let parent_aids = Array.init n_conflicts (fun i ->
        let prop = Neo_d.P_holds {
          Neo_d.fid = Printf.sprintf "fid_parent_%d" i;
          predicate = Printf.sprintf "p_parent_%d" i;
          args = [];
        } in
        match Api.remember_proposition api prop with
        | Ok mid ->
            (match Hashtbl.find_opt api.Api.memory_table mid with
             | Some r -> r.Api.aid
             | None -> Alcotest.fail "memory_table missing parent mid")
        | Error e ->
            Alcotest.failf "remember failed: %s"
              (Neodymem_error.to_string e))
      in
      Array.iteri (fun i aid ->
        let bid = Printf.sprintf "bench_pbid_%d" i in
        Atms.set_label api.Api.atms bid
          [ Assumption_set.of_list [aid] ]) parent_aids;

      (* Fork a hypothetical context with a single child assumption. *)
      let child_prop = Neo_d.P_holds {
        Neo_d.fid = "fid_child";
        predicate = "p_child";
        args = [];
      } in
      let ctx =
        match Api.assume api ~confidence:1.0 child_prop with
        | Ok c -> c
        | Error e ->
            Alcotest.failf "assume failed: %s" (Neodymem_error.to_string e)
      in
      let child_aid =
        match Hypo.added_in_child ~atms:api.Api.atms ctx with
        | aid :: _ -> aid
        | [] -> Alcotest.fail "no aid added by assume"
      in

      (* Register {parent_aid, child_aid} nogoods. *)
      Array.iter (fun pa ->
        let ng : Atms_nogood.t = {
          assumptions = Assumption_set.of_list [pa; child_aid];
          reason = Atms_nogood.External_constraint
                     Atms_nogood.EC_user_constraint;
          at = Time.now ();
        } in
        Atms_nogood.record api.Api.atms.Atms.nogoods ng) parent_aids;

      (* Commit ~on_conflict:`Retract. *)
      (match Api.commit api ctx ~on_conflict:`Retract with
       | Ok _ -> ()
       | Error e ->
           Alcotest.failf "commit returned Error: %s"
             (Neodymem_error.to_string e));

      (* Walk live belief_labels; assert no retracted parent_aid
         appears in any inner-set. *)
      let retracted = Array.to_list parent_aids in
      Hashtbl.iter (fun bid lab ->
        List.iter (fun (s : Assumption_set.t) ->
          List.iter (fun raid ->
            if Assumption_set.mem raid s then
              Alcotest.failf
                "I-HYP-2 violated: retracted parent_aid=%d still appears \
                 in live label inner-set of bid=%s" raid bid)
            retracted) lab)
        api.Api.atms.Atms.belief_label))
