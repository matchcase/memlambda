(* I-ATMS-3-REAL falsifier (NEODYMEM.md:1756, §7.3).

   Adversarial probe: create an Atms with [focus_cap = K] (small,
   say 4); burst-fork (K + N) hypothetical worlds.  After every
   fork, assert the Real world remains [live = true] and is never
   in the demotion target set.  K-cap eviction must always pick a
   Hypothetical victim, never Real, even when Real is the
   lowest-traffic candidate.

   Detection signal: at any point Real's [live] flag flips to
   false, or [select_demotion_target] returns the Real world. *)

open Neodymem_atms

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let atms = Atms.create ~focus_cap:4 () in
    if not atms.real_world.live then
      Alcotest.fail "I-ATMS-3-REAL setup error: Real not live at creation";
    if atms.real_world.kind <> `Real then
      Alcotest.fail "I-ATMS-3-REAL setup error: real_world.kind ≠ `Real";
    (* Burst-fork 12 hypothetical worlds to force multiple K-cap demotions. *)
    for i = 1 to 12 do
      let _ : _ = Atms.fork_focus atms ~add:[] in
      if not atms.real_world.live then
        Alcotest.failf
          "I-ATMS-3-REAL violated: Real demoted after fork iteration %d" i;
      (* Independently verify: select_demotion_target never returns Real. *)
      (match Atms.select_demotion_target atms with
       | None -> ()
       | Some w when w.kind = `Real ->
           Alcotest.failf
             "I-ATMS-3-REAL violated: demotion target picked Real after iteration %d" i
       | Some _ -> ())
    done)
