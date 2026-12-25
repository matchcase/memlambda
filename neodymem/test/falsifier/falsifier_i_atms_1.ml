(* I-ATMS-1 falsifier (NEODYMEM.md:1747).

   Adversarial input: install a label of the form [{aid}] on a
   belief, then retract [aid].  The substrate must remove [aid] from
   the live label; the belief's label cardinality drops to zero.

   Detection signal: post-retract, [Atms.label_of t bid] still
   contains an inner set that holds the retracted aid.  A broken
   substrate that forgets to walk [assumption_consequents] on retract
   would leave the label intact, which the falsifier catches. *)

open Neodymem_atms

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let t = Atms.create () in
    let a : Atms.assumption = {
      aid           = -1;  (* placeholder; add_assumption rewrites *)
      source        = User_assertion;
      original_source = User_assertion;
      confidence    = 0.95;
      introduced_at = Neodymem_core.Time.now ();
    } in
    let aid = Atms.add_assumption t a in
    let bid = "test_bid_i_atms_1" in
    let label : Atms.label = [ Assumption_set.of_list [ aid ] ] in
    Atms.set_label t bid label;
    (match Atms.retract_assumption t aid ~reason:"falsifier" with
     | _ -> ());
    let post = Atms.label_of t bid in
    let still_present =
      List.exists (fun inner -> Assumption_set.mem aid inner) post
    in
    if still_present then
      Alcotest.fail
        "I-ATMS-1 violated: retracted aid still in live belief label")
