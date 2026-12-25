(* I-EC-2 falsifier (NEODYMEM.md:1433, §6.6).

   Adversarial probe: build the same logical EC store via two
   different physical insertion orders and assert
   [Ec.canonical_dump] returns byte-identical output.

   The spec says replay into a fresh substrate must produce
   canonical bytes equal to the live store.  An in-process variant
   probes that [canonical_dump]'s sort discipline (by canonical_hash
   ▷ ctx ▷ Time.compare) cancels insertion-order non-determinism.
   A regression that reverted to insertion-order traversal would
   trip here because the two stores' raw event lists are reverses
   of one another.

   Detection signal: the two canonical dumps differ in any byte. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_ec

let pat (p : string) : Fluent_pattern.t =
  { Fluent_pattern.predicate = p; args = [] }

let mk_event atms ~kind ~at ~pred ~value : Ec.event =
  let aid =
    Atms.add_assumption atms {
      aid = -1;
      source = Atms_types.User_assertion;
      original_source = Atms_types.User_assertion;
      confidence = 1.0;
      introduced_at = Time.now ();
    }
  in
  {
    event_id = Id.fresh ();
    kind;
    fluent = pat pred;
    value;
    at;
    ctx = Atms.real_context_id;
    label = [ Assumption_set.of_list [aid] ];
  }

let mk_t (ns : int64) : Time.t = { ns; seq = 0 }

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let mk () =
      let atms = Atms.create () in
      let ec = Ec.create atms in
      let evs = [
        mk_event atms ~kind:Ec.Init ~at:(mk_t 1_000L)
          ~pred:"alpha" ~value:(Some (Ec.V_bool true));
        mk_event atms ~kind:Ec.Init ~at:(mk_t 2_000L)
          ~pred:"beta"  ~value:(Some (Ec.V_int 42L));
        mk_event atms ~kind:Ec.Term ~at:(mk_t 3_000L)
          ~pred:"alpha" ~value:None;
        mk_event atms ~kind:Ec.Init ~at:(mk_t 4_000L)
          ~pred:"gamma" ~value:(Some (Ec.V_string "hi"));
      ] in
      ec, evs
    in
    let ec_fwd, evs = mk () in
    let ec_rev, _ = mk () in
    List.iter (Ec.append ec_fwd) evs;
    List.iter (Ec.append ec_rev) (List.rev evs);
    let bytes_fwd = Ec.canonical_dump ec_fwd in
    let bytes_rev = Ec.canonical_dump ec_rev in
    if not (Bytes.equal bytes_fwd bytes_rev) then
      Alcotest.failf
        "I-EC-2 violated: canonical_dump differed under reversed insertion (\
         %d vs %d bytes; first-diff offset = %s)"
        (Bytes.length bytes_fwd) (Bytes.length bytes_rev)
        (let n = min (Bytes.length bytes_fwd) (Bytes.length bytes_rev) in
         let rec scan i =
           if i >= n then string_of_int n
           else if Bytes.get bytes_fwd i <> Bytes.get bytes_rev i
           then string_of_int i
           else scan (i + 1)
         in scan 0))
