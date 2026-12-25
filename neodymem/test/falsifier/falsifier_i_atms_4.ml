(* I-ATMS-4 falsifier (NEODYMEM.md:1762, §7.3).

   Adversarial probe: mint a Hypothetical-tagged assumption directly
   via [Atms.add_assumption]; install a belief_label whose inner-set
   contains that aid; assert that walking [atms.belief_label] under
   [label_filter_for real_context_id] does NOT surface the belief
   (because no inner-set ⊆ Real.focus contains the Hypothetical aid).

   The spec's substantive claim: "no inner set of L(b) contains a"
   for Real-tagged contexts when [a] was minted Hypothetical.  In
   the current substrate, [add_assumption] places Hypothetical aids
   *outside* [real_world.focus] (atms.ml:155), so a singleton
   inner-set [{aid}] cannot pass the [s ⊆ Real.focus] subset check.
   This falsifier asserts that property directly.

   Detection signal: a Hypothetical-tagged aid's belief surfaces in
   the Real label-filter scan.  A regression that pushed Hypothetical
   aids into Real.focus would trip here. *)

open Neodymem_core
open Neodymem_atms

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let t = Atms.create () in
    let hyp_cid : Id.context_id = "ctx_falsifier_atms4" in
    (* Mint a Hypothetical-tagged aid via add_assumption. *)
    let hyp_aid =
      Atms.add_assumption t {
        aid = -1;
        source = Atms_types.Hypothetical hyp_cid;
        original_source = Atms_types.User_assertion;
        confidence = 0.9;
        introduced_at = Time.now ();
      }
    in
    (* Install a belief whose label contains only the Hypothetical aid. *)
    let bid : Id.belief_id = "bid_falsifier_atms4" in
    Atms.set_label t bid [ Assumption_set.of_list [hyp_aid] ];

    (* The Real label-filter must NOT accept this label.  A regression
       that put hyp_aid into Real.focus would let the singleton inner-set
       {hyp_aid} pass the [⊆ Real.focus] subset check. *)
    let real_filter = Atms.label_filter_for t Atms.real_context_id in
    let lab =
      try Hashtbl.find t.belief_label bid
      with Not_found ->
        Alcotest.fail "I-ATMS-4: belief_label setup failed"
    in
    if real_filter lab then
      Alcotest.failf
        "I-ATMS-4 violated: Real label-filter accepted a label whose only \
         inner-set is the singleton {hyp_aid=%d} of a Hypothetical-tagged \
         assumption" hyp_aid;

    (* Defence-in-depth: a User-tagged aid with the same setup MUST be
       accepted by the Real filter.  Without this, the negative result
       above could be vacuous (the filter rejects everything). *)
    let real_aid =
      Atms.add_assumption t {
        aid = -1;
        source = Atms_types.User_assertion;
        original_source = Atms_types.User_assertion;
        confidence = 1.0;
        introduced_at = Time.now ();
      }
    in
    let bid2 : Id.belief_id = "bid_falsifier_atms4_real" in
    Atms.set_label t bid2 [ Assumption_set.of_list [real_aid] ];
    let lab2 =
      try Hashtbl.find t.belief_label bid2
      with Not_found ->
        Alcotest.fail "I-ATMS-4: defence belief_label setup failed"
    in
    if not (real_filter lab2) then
      Alcotest.fail
        "I-ATMS-4 violated: Real label-filter rejected a User-tagged singleton \
         (defence-in-depth; the rejection of hyp_aid above must not be vacuous)")
