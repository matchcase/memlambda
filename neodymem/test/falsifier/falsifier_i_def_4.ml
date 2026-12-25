(* I-DEF-4 falsifier (NEODYMEM.md:2047, §9.6).

   Adversarial probe: build two registries with the same three
   defaults registered in *opposite* order; assert
   [Defaults.active_for] returns them in identical lex order on
   both registries.

   I-DEF-4 pins that the firing order is a deterministic function
   of (a) world state and (b) [def_id]-sorted active list; the
   round driver does not let registration order, [Hashtbl]
   iteration order, or clock skew leak in.

   Detection signal: the two active lists differ in length, in
   def_id sequence, or in any field. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec
open Neodymem_defaults

let pat (p : string) : Fluent_pattern.t = {
  Fluent_pattern.predicate = p; args = [];
}

let mk_def did : Defaults.def = {
  def_id        = did;
  name          = did ^ "-name";
  prereq        = Defaults.Q_holds (pat "p_pre");
  justification = Defaults.Q_holds (pat "p_just");
  consequent    = { fluent = pat "p_csq";
                    kind = Defaults.K_init;
                    value = Some (Ec.V_bool true); };
  scope         = Defaults.S_global;
  parameters    = [];
}

let did_str (d : Defaults.def) : string = d.def_id

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let d_a = mk_def "did_aaa" in
    let d_b = mk_def "did_bbb" in
    let d_c = mk_def "did_ccc" in

    (* Registry 1: forward order (a → b → c). *)
    let r1 = Defaults.create () in
    Defaults.register r1 d_a;
    Defaults.register r1 d_b;
    Defaults.register r1 d_c;

    (* Registry 2: reverse order (c → b → a). *)
    let r2 = Defaults.create () in
    Defaults.register r2 d_c;
    Defaults.register r2 d_b;
    Defaults.register r2 d_a;

    let active_1 = Defaults.active_for r1
                     ~ctx_kind:`Real
                     ~ctx_id:Atms.real_context_id
                     ~at:(Time.now ()) in
    let active_2 = Defaults.active_for r2
                     ~ctx_kind:`Real
                     ~ctx_id:Atms.real_context_id
                     ~at:(Time.now ()) in
    if List.length active_1 <> List.length active_2 then
      Alcotest.failf
        "I-DEF-4 violated: active list lengths differ %d vs %d"
        (List.length active_1) (List.length active_2);
    List.iter2 (fun d1 d2 ->
      if did_str d1 <> did_str d2 then
        Alcotest.failf
          "I-DEF-4 violated: active sequence differs (%s vs %s)"
          (did_str d1) (did_str d2)) active_1 active_2;
    (* Defence-in-depth: the order is lex-sorted, not registration order. *)
    let dids_1 = List.map did_str active_1 in
    let lex_sorted = List.sort String.compare dids_1 in
    if dids_1 <> lex_sorted then
      Alcotest.failf
        "I-DEF-4 violated: active_for not lex-sorted (got %s)"
        (String.concat "," dids_1))
