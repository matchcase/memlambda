(* I-EC-1 falsifier (NEODYMEM.md:1430, §6.6).

   Adversarial probe: hand-encode a §6.1 frame-default scenario and
   assert [Ec.holds_at] returns the value the rule prescribes.  We
   build three cases:

     (1) Init f at t0 (value = true) → holds_at f t > t0  ⇒ Some true
     (2) Init f at t0; Term f at t1 → holds_at f t > t1  ⇒ None
     (3) Init f at t0; Term f at t1; Init f at t2
                                  → holds_at f t > t2 ⇒ Some true

   These are the canonical frame-default outcomes per §6.1.  A
   substrate that returned the *first* event seen rather than the
   most recent (Init|Term) ≤ t would fail (1)→(3); one that swapped
   the value at Term-after-Init would fail (2).

   Detection signal: any case returns a result inconsistent with the
   frame default. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

let pat (p : string) : Fluent_pattern.t =
  { Fluent_pattern.predicate = p; args = [] }

let mk_event ~kind ~at ~value : Ec.event = {
  event_id = Id.fresh ();
  kind;
  fluent = pat "ec1_pred";
  value;
  at;
  ctx = Atms.real_context_id;
  label = [];   (* empty label ⇒ visible by default since label_filter
                   on label=[] is "exists s in []" = false; we need a
                   non-empty label whose inner-set is in Real focus.
                   Use a singleton aid label below. *)
}

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let atms = Atms.create () in
    let ec = Ec.create atms in
    (* Mint one Real-focused aid so events with label [{aid}] are
       visible from Real. *)
    let aid =
      Atms.add_assumption atms {
        aid = -1;
        source = Atms_types.User_assertion;
        original_source = Atms_types.User_assertion;
        confidence = 1.0;
        introduced_at = Time.now ();
      }
    in
    let label = [ Assumption_set.of_list [aid] ] in
    let mk ~kind ~at ~value : Ec.event =
      { (mk_event ~kind ~at ~value) with label }
    in
    let mk_t (ns : int64) : Time.t =
      { ns; seq = 0 }
    in
    let t0 = mk_t 1_000L in
    let t1 = mk_t 2_000L in
    let t2 = mk_t 3_000L in
    let after t : Time.t = { ns = Int64.add t.Time.ns 1L; seq = 0 } in
    (* Case 1: Init only. *)
    Ec.append ec (mk ~kind:Ec.Init ~at:t0 ~value:(Some (Ec.V_bool true)));
    (match Ec.holds_at ec (pat "ec1_pred") ~at:(after t0)
             ~ctx:Atms.real_context_id with
     | Some (Ec.V_bool true) -> ()
     | other ->
         Alcotest.failf
           "I-EC-1 violated: case 1 (Init only) returned %s; expected Some true"
           (match other with
            | None -> "None"
            | Some (Ec.V_bool b) -> Printf.sprintf "Some bool=%b" b
            | Some _ -> "Some <other>"));
    (* Case 2: Init then Term. *)
    Ec.append ec (mk ~kind:Ec.Term ~at:t1 ~value:None);
    (match Ec.holds_at ec (pat "ec1_pred") ~at:(after t1)
             ~ctx:Atms.real_context_id with
     | None -> ()
     | Some _ ->
         Alcotest.fail
           "I-EC-1 violated: case 2 (Init→Term) returned Some _; expected None");
    (* Case 3: Init→Term→Init re-asserts. *)
    Ec.append ec (mk ~kind:Ec.Init ~at:t2 ~value:(Some (Ec.V_bool true)));
    (match Ec.holds_at ec (pat "ec1_pred") ~at:(after t2)
             ~ctx:Atms.real_context_id with
     | Some (Ec.V_bool true) -> ()
     | other ->
         Alcotest.failf
           "I-EC-1 violated: case 3 (Init→Term→Init) returned %s; \
            expected Some true"
           (match other with
            | None -> "None"
            | Some _ -> "Some <other>")))
