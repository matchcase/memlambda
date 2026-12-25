(* I-ATMS-2-CAND falsifier (NEODYMEM.md:1753, §7.2).

   Adversarial probe: install 4 premises, each with 9 incomparable
   inner sets in its label.  Cross-product width = 9⁴ = 6561 which
   exceeds the [CANDIDATE_CAP] of 4096.  Call [Atms.derive] on the
   four premises; assert it raises [Atms_error (_, "candidate-cap-
   exceeded")] (the spec's "fail-loud" requirement) AND that the
   consequent's stored label is empty (the §7.2 spec text:
   "the label is left empty" + "silent truncation of the cross-
   product is forbidden").

   Detection signal:
     - derive completes normally (silent truncation), OR
     - derive raises a different exception, OR
     - the consequent bid's label is non-empty after derivation. *)

open Neodymem_core
open Neodymem_atms

let mint_assumption t : Atms_types.assumption_id =
  Atms.add_assumption t {
    aid = -1;
    source = Atms_types.User_assertion;
    original_source = Atms_types.User_assertion;
    confidence = 1.0;
    introduced_at = Time.now ();
  }

let install_wide_label t bid k =
  let aids = Array.init k (fun _ -> mint_assumption t) in
  let label =
    Array.to_list aids
    |> List.map (fun a -> Assumption_set.of_list [a])
  in
  Atms.set_label t bid label

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let t = Atms.create () in
    let n_premises = 4 in
    let k = 9 in
    let premise_bids =
      Array.init n_premises (fun i ->
        let bid = Printf.sprintf "bid_premise_%d" i in
        install_wide_label t bid k;
        bid)
    in
    let csq_bid = "bid_csq" in
    (* Pre-check: cross-product width strictly exceeds CANDIDATE_CAP=4096. *)
    let width = int_of_float (float_of_int k ** float_of_int n_premises) in
    if width <= 4096 then
      Alcotest.failf
        "I-ATMS-2-CAND setup error: width %d ≤ 4096" width;
    let raised = ref false in
    (try
      let _ : Atms.label =
        Atms.derive t csq_bid
          ~from:(Array.to_list premise_bids)
          ~rule:"falsifier-explosive"
      in
      ()
    with Atms_types.Atms_error (Some bid, "candidate-cap-exceeded") ->
      if bid <> csq_bid then
        Alcotest.failf
          "I-ATMS-2-CAND violated: candidate-cap exception carried bid=%s; expected %s"
          bid csq_bid;
      raised := true);
    if not !raised then
      Alcotest.fail
        "I-ATMS-2-CAND violated: derive completed silently; \
         expected Atms_error candidate-cap-exceeded";
    (* Post-derivation, the consequent's label must be empty per spec. *)
    let stored = Atms.label_of t csq_bid in
    if stored <> Atms_label.empty then
      Alcotest.failf
        "I-ATMS-2-CAND violated: consequent label non-empty (%d inner sets) \
         after CANDIDATE_CAP failure"
        (Atms_label.cardinal_inner_sets stored))
