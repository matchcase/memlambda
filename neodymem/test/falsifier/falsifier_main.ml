(* §17.4 falsifier suite entrypoint.  Aggregates every
   [Falsifier_<inv>.run] and runs them sequentially.

   Convention: each falsifier body asserts (via [Alcotest.fail] in
   the negative branch) that the substrate's invariant holds against
   adversarial input.

   - On a healthy substrate, every falsifier body completes cleanly
     ⇒ [`Missed] (= no failure mode triggered).
   - On a broken substrate, the assertion in the body fails
     ⇒ exception ⇒ [`Detected] (= the falsifier successfully
     exposed the bug).

   CI gate: on the canonical healthy build, every falsifier must
   return [`Missed].  A [`Detected] on healthy CI is a regression
   alert (the substrate's invariant just broke). *)

let one_must_miss (name : string) (run : unit -> [`Detected | `Missed]) =
  Alcotest.test_case name `Quick (fun () ->
    match run () with
    | `Missed -> ()
    | `Detected ->
        Alcotest.failf
          "%s: Detected; substrate triggered failure mode (regression)"
          name)

let () =
  Alcotest.run "neodymem-falsifiers"
    [
      "i_time_1",  [ one_must_miss "I-TIME-1"  Falsifier_i_time_1.run  ];
      "i_time_2",  [ one_must_miss "I-TIME-2"  Falsifier_i_time_2.run  ];
      "i_atms_1",  [ one_must_miss "I-ATMS-1"  Falsifier_i_atms_1.run  ];
      "i_atms_3",  [ one_must_miss "I-ATMS-3"  Falsifier_i_atms_3.run  ];
      "i_atms_6",  [ one_must_miss "I-ATMS-6"  Falsifier_i_atms_6.run  ];
      "i_atms_7",  [ one_must_miss "I-ATMS-7"  Falsifier_i_atms_7.run  ];
      "i_atms_8",  [ one_must_miss "I-ATMS-8"  Falsifier_i_atms_8.run  ];
      "i_ctx_1",   [ one_must_miss "I-CTX-1"   Falsifier_i_ctx_1.run   ];
      "i_brand_1", [ one_must_miss "I-BRAND-1" Falsifier_i_brand_1.run ];
      "i_brand_2", [ one_must_miss "I-BRAND-2" Falsifier_i_brand_2.run ];
      "i_brand_3", [ one_must_miss "I-BRAND-3" Falsifier_i_brand_3.run ];
      "i_api_1",   [ one_must_miss "I-API-1"   Falsifier_i_api_1.run   ];
      "i_t10_1",   [ one_must_miss "I-T10-1"   Falsifier_i_t10_1.run   ];
      "i_dl_4",    [ one_must_miss "I-DL-4"    Falsifier_i_dl_4.run    ];
      "i_def_1",   [ one_must_miss "I-DEF-1"   Falsifier_i_def_1.run   ];
      "i_ext_1",   [ one_must_miss "I-EXT-1"   Falsifier_i_ext_1.run   ];
      "i_ext_2",   [ one_must_miss "I-EXT-2"   Falsifier_i_ext_2.run   ];
      "i_ext_4",   [ one_must_miss "I-EXT-4"   Falsifier_i_ext_4.run   ];
      "i_ret_1",   [ one_must_miss "I-RET-1"   Falsifier_i_ret_1.run   ];
      "i_ret_2",   [ one_must_miss "I-RET-2"   Falsifier_i_ret_2.run   ];
      "i_ret_3",   [ one_must_miss "I-RET-3"   Falsifier_i_ret_3.run   ];
      "i_atms_9",  [ one_must_miss "I-ATMS-9"  Falsifier_i_atms_9.run  ];
      "i_def_3",   [ one_must_miss "I-DEF-3"   Falsifier_i_def_3.run   ];
      "i_ec_1",    [ one_must_miss "I-EC-1"    Falsifier_i_ec_1.run    ];
      "i_ep_1",    [ one_must_miss "I-EP-1"    Falsifier_i_ep_1.run    ];
      "i_hyp_1",   [ one_must_miss "I-HYP-1"   Falsifier_i_hyp_1.run   ];
      "i_hyp_3",   [ one_must_miss "I-HYP-3"   Falsifier_i_hyp_3.run   ];
      "i_why_1",   [ one_must_miss "I-WHY-1"   Falsifier_i_why_1.run   ];
      "i_why_2",   [ one_must_miss "I-WHY-2"   Falsifier_i_why_2.run   ];
      "i_refine_1",[ one_must_miss "I-REFINE-1" Falsifier_i_refine_1.run ];
      "i_ec_2",    [ one_must_miss "I-EC-2"    Falsifier_i_ec_2.run    ];
      "i_skl_1",   [ one_must_miss "I-SKL-1"   Falsifier_i_skl_1.run   ];
      "i_atms_4",  [ one_must_miss "I-ATMS-4"  Falsifier_i_atms_4.run  ];
      "i_atms_5",  [ one_must_miss "I-ATMS-5"  Falsifier_i_atms_5.run  ];
      "i_atms_2",  [ one_must_miss "I-ATMS-2"  Falsifier_i_atms_2.run  ];
      "i_hyp_2",   [ one_must_miss "I-HYP-2"   Falsifier_i_hyp_2.run   ];
      "i_ent_1",   [ one_must_miss "I-ENT-1"   Falsifier_i_ent_1.run   ];
      "i_dl_1",    [ one_must_miss "I-DL-1"    Falsifier_i_dl_1.run    ];
      "i_dl_2",    [ one_must_miss "I-DL-2"    Falsifier_i_dl_2.run    ];
      "i_dl_3",    [ one_must_miss "I-DL-3"    Falsifier_i_dl_3.run    ];
      "i_def_2",   [ one_must_miss "I-DEF-2"   Falsifier_i_def_2.run   ];
      "i_def_5",   [ one_must_miss "I-DEF-5"   Falsifier_i_def_5.run   ];
      "i_atms_3_real", [ one_must_miss "I-ATMS-3-REAL" Falsifier_i_atms_3_real.run ];
      "i_atms_2_cand", [ one_must_miss "I-ATMS-2-CAND" Falsifier_i_atms_2_cand.run ];
      "i_def_4",   [ one_must_miss "I-DEF-4"   Falsifier_i_def_4.run   ];
      "i_ext_3",   [ one_must_miss "I-EXT-3"   Falsifier_i_ext_3.run   ];
      "i_ent_2",   [ one_must_miss "I-ENT-2"   Falsifier_i_ent_2.run   ];
      "i_api_2",   [ one_must_miss "I-API-2"   Falsifier_i_api_2.run   ];
      "i_skl_2a",  [ one_must_miss "I-SKL-2a"  Falsifier_i_skl_2a.run  ];
      "i_skl_2b_in", [ one_must_miss "I-SKL-2b-in" Falsifier_i_skl_2b_in.run ];
      "i_skl_2b_out", [ one_must_miss "I-SKL-2b-out" Falsifier_i_skl_2b_out.run ];
      "i_skl_7",   [ one_must_miss "I-SKL-7"   Falsifier_i_skl_7.run   ];
      "i_skl_7_prime", [ one_must_miss "I-SKL-7'" Falsifier_i_skl_7_prime.run ];
      "i_skl_3",   [ one_must_miss "I-SKL-3"   Falsifier_i_skl_3.run   ];
      "i_skl_4",   [ one_must_miss "I-SKL-4"   Falsifier_i_skl_4.run   ];
      "i_mop_1",   [ one_must_miss "I-MOP-1"   Falsifier_i_mop_1.run   ];
      "i_ent_3",   [ one_must_miss "I-ENT-3"   Falsifier_i_ent_3.run   ];
      "i_hyp_4",   [ one_must_miss "I-HYP-4"   Falsifier_i_hyp_4.run   ];
      "i_ret_4",   [ one_must_miss "I-RET-4"   Falsifier_i_ret_4.run   ];
      "i_ret_5",   [ one_must_miss "I-RET-5"   Falsifier_i_ret_5.run   ];
      "i_log_1",   [ one_must_miss "I-LOG-1"   Falsifier_i_log_1.run   ];
      "i_skl_5",   [ one_must_miss "I-SKL-5"   Falsifier_i_skl_5.run   ];
      "i_skl_6",   [ one_must_miss "I-SKL-6"   Falsifier_i_skl_6.run   ];
      "i_skl_9",   [ one_must_miss "I-SKL-9"   Falsifier_i_skl_9.run   ];
      "i_snap_1",  [ one_must_miss "I-SNAP-1"  Falsifier_i_snap_1.run  ];
      (* I-STORE-1 omitted: blocked on real concept_instances /
         belief_label LMDB DBIs landing; without a true index whose
         [last_indexed_offset] tracks separately from [Log.append], the
         only thing a falsifier can probe is Log API monotonicity,
         which I-LOG-1 [offsets-monotone] now covers. *)
    ]
