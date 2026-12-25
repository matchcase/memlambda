(* I-HYP-1 falsifier (NEODYMEM.md:2835, §15.5).

   Adversarial probe: install a Real-context proposition p, snapshot
   [holds_now p] (= Some _).  Open a hypothetical context c via
   [Api.assume p2] (a *different* proposition).  Run a long sequence
   of read-only and observation-only ops on c ([holds_in], [assume]
   of more children, [would_conflict_on_commit]), and assert that
   [holds_now p] (queried under Real) is byte-equal to its pre-fork
   snapshot at every step.  Only [commit] is permitted to change
   parent state per the spec.

   Detection signal: at any point during the sequence, [holds_now p]
   under Real returns a different result from the initial snapshot. *)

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

let mk_prop pred fid = Neo_d.P_holds {
  Neo_d.fid; predicate = pred; args = [];
}

let pat_of_prop = function
  | Neo_d.P_holds f ->
      { Neodymem_ec.Fluent_pattern.predicate = f.predicate; args = [] }
  | _ -> assert false

let snap_eq a b =
  match a, b with
  | None, None -> true
  | Some (Neodymem_ec.Ec.V_bool x), Some (Neodymem_ec.Ec.V_bool y) -> x = y
  | _ -> false

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    with_temp_api ~f:(fun api ->
      let p1 = mk_prop "p1_real" (Id.fresh ()) in
      let pat1 = pat_of_prop p1 in
      (match Api.remember_proposition api p1 with
       | Ok _ -> ()
       | Error e ->
           Alcotest.failf "I-HYP-1: remember failed: %s"
             (Neodymem_error.to_string e));
      let baseline =
        match Api.holds_now api pat1 with
        | Ok v -> v
        | Error _ -> None
      in
      let assert_unchanged ~at_step =
        let cur =
          match Api.holds_now api pat1 with
          | Ok v -> v
          | Error _ -> None
        in
        if not (snap_eq baseline cur) then
          Alcotest.failf
            "I-HYP-1 violated: holds_now changed after step %s" at_step
      in
      let p2 = mk_prop "p2_hypo" (Id.fresh ()) in
      let pat2 = pat_of_prop p2 in
      let ctx =
        match Api.assume api ~confidence:1.0 p2 with
        | Ok c -> c
        | Error e ->
            Alcotest.failf "I-HYP-1: assume failed: %s"
              (Neodymem_error.to_string e)
      in
      assert_unchanged ~at_step:"after-assume";
      let _ = Api.holds_in api ctx pat2 in
      assert_unchanged ~at_step:"after-holds_in-pat2";
      let _ = Api.holds_in api ctx pat1 in
      assert_unchanged ~at_step:"after-holds_in-pat1";
      let p3 = mk_prop "p3_hypo" (Id.fresh ()) in
      let _ = Api.assume api ~parent:ctx ~confidence:1.0 p3 in
      assert_unchanged ~at_step:"after-nested-assume";
      let _ = Api.would_conflict_on_commit api ctx in
      assert_unchanged ~at_step:"after-would_conflict_on_commit"))
