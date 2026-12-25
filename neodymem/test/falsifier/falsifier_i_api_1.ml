(* I-API-1 falsifier (NEODYMEM.md:3324).

   Adversarial input: hammer [Api.forget mid] for an unknown [mid] in
   a tight loop and observe the audit-row growth rate.  Per the I-API-1
   contract, [forget] on absent [mid] must:

   (a) return Ok (idempotent on absent; no Unknown_memory_id);
   (b) emit at most one audit row per (mid, hour) bucket; subsequent
       calls increment a counter that the bucket-sweep summarizes.

   Detection signal:
   - (a): [forget] returns [Error _] on a fresh unknown mid.
   - (b): N calls to forget for the same mid produce >1 audit rows
     of [kind = "forget_noop"] within the same hour bucket.

   On a healthy substrate both checks pass: the rate-limited audit
   surface caps growth at one row per (mid, hour).  A buggy substrate
   that emits one audit row per call would let a 10K-call loop fill
   the audit log with 10K rows. *)

open Neodymem_core
open Neodymem_api

let with_temp_api ~f =
  Random.self_init ();
  let tmp = Filename.temp_file "neodymem-falsifier-" "" in
  Sys.remove tmp;
  Neodymem_store.Store.init_dir ~dir:tmp;
  match Api.create ~dir:tmp ~map_size_gib:1L with
  | Error e ->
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

let unknown_mid = "01H000000000000000000NOTHR"
let attempts = 50

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    with_temp_api ~f:(fun api ->
      let _ignore = Time.now () in
      (* (a) idempotent on absent: every call returns Ok. *)
      for i = 1 to attempts do
        match Api.forget api unknown_mid with
        | Ok () -> ()
        | Error e ->
            Alcotest.failf
              "I-API-1(a) violated: forget(unknown) call #%d returned %s"
              i (Neodymem_error.to_string e)
      done;
      (* (b) audit-bounded: count [kind = "forget_noop"] rows whose
         mid field matches the unknown mid; must be ≤ 1 within the
         hour bucket. *)
      let entries = Api.audit_log_for_testing api in
      let noop_rows =
        List.filter (fun (e : Api.audit_entry) ->
          e.kind = "forget_noop"
          && List.assoc_opt "mid" e.fields = Some unknown_mid)
          entries
      in
      let n = List.length noop_rows in
      if n > 1 then
        Alcotest.failf
          "I-API-1(b) violated: %d forget_noop rows for one (mid, hour) \
           bucket after %d calls (rate-limit broken)"
          n attempts))
