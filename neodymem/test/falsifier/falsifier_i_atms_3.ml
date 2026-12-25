(* I-ATMS-3 falsifier (NEODYMEM.md:1759).

   Adversarial input: drive the substrate above [focus_cap] via the
   production fork path ([Atms.fork_focus]) cap+5 times, and verify
   [Atms.active_worlds t <= focus_cap] holds at every observation.

   Detection signal: [active_worlds] exceeds [focus_cap] after burst-
   add.  The production path's loop in [fork_focus] demotes a target
   world BEFORE minting whenever [count_live_worlds >= focus_cap], so
   on a healthy substrate the post-burst count never exceeds the cap.

   Why the production path: the §17.5 [Atms_testing.mint_world]
   constructor intentionally bypasses demotion (its purpose is to
   build adversarial test inputs), so probing it would always
   "Detect" trivially.  The load-bearing I-ATMS-3 claim is about the
   API surface clients actually call.

   Per I-ATMS-3-REAL the demotion target is selected from the
   Hypothetical worlds; we add an assumption per fork to keep mints
   non-trivial and avoid degenerate single-world reuse. *)

open Neodymem_atms

let cap = 4

let mk_assumption () : Atms.assumption =
  {
    aid           = -1;
    source        = Hypothetical Atms.real_context_id;
    original_source = User_assertion;
    confidence    = 0.9;
    introduced_at = Neodymem_core.Time.now ();
  }

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let t = Atms.create ~focus_cap:cap () in
    for _ = 1 to cap + 5 do
      let _cid = Atms.fork_focus t ~add:[ mk_assumption () ] in
      let live = Atms.active_worlds t in
      if live > cap then
        Alcotest.failf
          "I-ATMS-3 violated: active_worlds=%d > focus_cap=%d \
           (mid-burst observation)"
          live cap
    done)
