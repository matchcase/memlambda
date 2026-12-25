(* I-HYP-4 falsifier (NEODYMEM.md:2844, §15.6).

   Adversarial probe: pre-stage one parent_aid with > 500
   consequents (each its own bid in [belief_label]); fork a
   hypothetical context whose child_aid has a recorded
   {parent_aid, child_aid} nogood; commit ~on_conflict:`Retract;
   the §7.4 [MAX_CONSEQUENTS_PER_COMMIT_RETRACT] cap (= 500) is
   exceeded for the single conflict, so commit must return
   [Failed { CFD_consequent_fan_out { cap_kind = `Per_conflict } }]
   AND leave the substrate state byte-equal to its pre-commit
   state.

   The "byte-equal pre-commit state" is the load-bearing claim of
   I-HYP-4: even though the §15.3 retract loop iterates conflicts,
   the cap check fires *before* any retraction happens, so rollback
   is structurally trivial.  A regression that retracted partway
   before checking the cap would corrupt parent state.

   Detection signal: commit returns Ok / wrong outcome variant, OR
   the post-commit retracted_aids set / belief_label count differ
   from their pre-commit snapshot. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_hypo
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

let count_retracted (atms : Atms.t) : int =
  Hashtbl.length atms.retracted_aids

let count_belief_labels (atms : Atms.t) : int =
  Hashtbl.length atms.belief_label

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    with_temp_api ~f:(fun api ->
      let n_consequents = 501 in   (* > MAX_CONSEQUENTS_PER_COMMIT_RETRACT (500) *)
      let parent_prop = Neo_d.P_holds {
        Neo_d.fid = "fid_parent_hyp4";
        predicate = "p_parent";
        args = [];
      } in
      let parent_aid =
        match Api.remember_proposition api parent_prop with
        | Ok mid ->
            (match Hashtbl.find_opt api.Api.memory_table mid with
             | Some r -> r.Api.aid
             | None -> Alcotest.fail "memory_table missing parent")
        | Error e ->
            Alcotest.failf "remember_proposition: %s"
              (Neodymem_error.to_string e)
      in
      (* Install 501 belief_labels each depending on parent_aid + a fresh aid. *)
      for i = 0 to n_consequents - 1 do
        let fresh_aid =
          Atms.add_assumption api.Api.atms {
            aid = -1;
            source = Atms_types.User_assertion;
            original_source = Atms_types.User_assertion;
            confidence = 1.0;
            introduced_at = Time.now ();
          }
        in
        Atms.set_label api.Api.atms (Printf.sprintf "bid_csq_%d" i)
          [ Assumption_set.of_list [parent_aid; fresh_aid] ]
      done;
      (* Fork a hypothetical context. *)
      let child_prop = Neo_d.P_holds {
        Neo_d.fid = "fid_child_hyp4";
        predicate = "p_child";
        args = [];
      } in
      let ctx =
        match Api.assume api ~confidence:1.0 child_prop with
        | Ok c -> c
        | Error e ->
            Alcotest.failf "assume: %s" (Neodymem_error.to_string e)
      in
      let child_aid = match Hypo.added_in_child ~atms:api.Api.atms ctx with
        | aid :: _ -> aid
        | [] -> Alcotest.fail "no aid added by assume"
      in
      let ng : Atms_nogood.t = {
        assumptions = Assumption_set.of_list [parent_aid; child_aid];
        reason = Atms_nogood.External_constraint Atms_nogood.EC_user_constraint;
        at = Time.now ();
      } in
      Atms_nogood.record api.Api.atms.Atms.nogoods ng;
      (* Snapshot pre-commit state. *)
      let pre_retracted = count_retracted api.Api.atms in
      let pre_bls = count_belief_labels api.Api.atms in
      (* Commit must fail with CFD_consequent_fan_out + leave state
         byte-equal. *)
      (match Api.commit api ctx ~on_conflict:`Retract with
       | Ok report ->
           (match report.outcome with
            | Hypo.Failed { detail = Hypo.CFD_consequent_fan_out
                                       { cap_kind = `Per_conflict; _ }; _ } ->
                ()
            | other ->
                let label = match other with
                  | Hypo.Promoted _ -> "Promoted"
                  | Hypo.Failed { detail = Hypo.CFD_consequent_fan_out _; _ } ->
                      "Failed CFD_consequent_fan_out (wrong cap_kind)"
                  | Hypo.Failed _ -> "Failed (other)"
                  | Hypo.Deferred _ -> "Deferred"
                in
                Alcotest.failf
                  "I-HYP-4 violated: commit returned %s; expected \
                   Failed CFD_consequent_fan_out per_conflict" label)
       | Error e ->
           Alcotest.failf "commit returned Error: %s"
             (Neodymem_error.to_string e));
      (* Post-commit state must equal pre-commit. *)
      if count_retracted api.Api.atms <> pre_retracted then
        Alcotest.failf
          "I-HYP-4 violated: retracted_aids count %d → %d on cap-failure commit"
          pre_retracted (count_retracted api.Api.atms);
      if count_belief_labels api.Api.atms <> pre_bls then
        Alcotest.failf
          "I-HYP-4 violated: belief_label count %d → %d on cap-failure commit"
          pre_bls (count_belief_labels api.Api.atms)))
