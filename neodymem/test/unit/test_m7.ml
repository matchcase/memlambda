(* M7: Procedural layer (§13).  Pinned: I-MOP-1, I-EP-1.

   I-MOP-1 (instantiation type-check covers stale binders).  A MOP
   instantiation that succeeds produces a Skill.t whose body type-checks
   closed under the bound substitution.  Adversarial corpus exercises:
     (a) free-variable escape after substitution;
     (b) base-type mismatch (binding type ≠ slot type_expr);
     (c) refinement violation (binding's runtime refinement does not
         satisfy slot's static refinement).

   I-EP-1 (episode well-formed).  Every closed episode has a matching
   L_episode_begin/L_episode_end pair; outcome is one of the closed
   variants. *)

open Neodymem_core
open Neodymem_skill
open Neodymem_store
open Neodymem_procedural

let dummy_loc = Lambda_rtool.Syntax.dummy_loc

(* {1 Test fixtures.} *)

let trivial_metadata = Metadata.make ~author:"test" ()

(* A minimal valid MOP: one slot [x : Int], body returns [x]. *)
let make_minimal_mop () : Procedural.mop =
  let body : Lambda_rtool.Syntax.term =
    Lambda_rtool.Syntax.Var (dummy_loc, "x")
  in
  let slots : Procedural.slot list = [
    {
      name      = "x";
      type_expr = Lambda_rtool.Syntax.TInt;
      optional  = false;
    };
  ] in
  {
    mop_id    = Id.fresh ();
    name      = "ReturnX";
    slots;
    body;
    pre       = [];
    post      = [];
    metadata  = trivial_metadata;
  }

(* A MOP whose body has a free variable not in the slot list.
   Used as the I-MOP-1 (a) adversarial corpus member. *)
let make_mop_with_free_variable () : Procedural.mop =
  let body : Lambda_rtool.Syntax.term =
    (* body uses [unbound] which is not declared in slots *)
    Lambda_rtool.Syntax.Var (dummy_loc, "unbound")
  in
  { (make_minimal_mop ()) with body }

(* A MOP with a length-refined slot. *)
let make_mop_with_len_refined_slot () : Procedural.mop =
  let body : Lambda_rtool.Syntax.term =
    Lambda_rtool.Syntax.Var (dummy_loc, "name")
  in
  let len_refinement : Lambda_rtool.Refine.t =
    let open Lambda_rtool.Refine in
    { top with length = Some { lo = Bounded 1; hi = Bounded 10 } }
  in
  let refined_string =
    Lambda_rtool.Syntax.with_refinement
      Lambda_rtool.Syntax.TString len_refinement
  in
  let slots : Procedural.slot list = [
    {
      name      = "name";
      type_expr = refined_string;
      optional  = false;
    };
  ] in
  { (make_minimal_mop ()) with slots; body }

(* {1 I-MOP-1; positive instantiation.} *)

let test_mop1_positive_instantiation () =
  let mop = make_minimal_mop () in
  let bindings : Procedural.binding list = [
    ("x", Lambda_rtool.Eval.VInt 42);
  ] in
  match Procedural.instantiate mop ~bindings with
  | Ok skill ->
      Alcotest.(check string) "skill.name suffixed" "ReturnX_instance" skill.name;
      (* The body should be substituted to [let x = 42 in x]. *)
      let pretty = Lambda_rtool.string_of_term skill.body in
      let contains_substring (haystack : string) (needle : string) : bool =
        let nlen = String.length needle in
        let hlen = String.length haystack in
        if nlen > hlen then false
        else
          let rec scan i =
            if i + nlen > hlen then false
            else if String.sub haystack i nlen = needle then true
            else scan (i + 1)
          in
          scan 0
      in
      (* The substituted body is [(fn x : Int => body) 42]; a typed-
         lambda application that pins the slot's type. *)
      Alcotest.(check bool)
        "substituted body uses typed lambda for slot"
        true (contains_substring pretty "fn x : Int");
      Alcotest.(check bool)
        "substituted body applies the binding value"
        true (contains_substring pretty "42")
  | Error e ->
      Alcotest.failf "instantiate failed: %s" (Neodymem_error.to_string e)

(* {1 I-MOP-1 (a); free-variable escape.} *)

let test_mop1a_free_variable_escape () =
  let mop = make_mop_with_free_variable () in
  let bindings : Procedural.binding list = [
    ("x", Lambda_rtool.Eval.VInt 42);
  ] in
  match Procedural.instantiate mop ~bindings with
  | Error (Type_error _) -> ()
  | Error other ->
      Alcotest.failf "expected Type_error, got %s"
        (Neodymem_error.to_string other)
  | Ok _ ->
      Alcotest.fail "free-variable mop should not type-check"

(* {1 I-MOP-1 (b); base-type mismatch.} *)

let test_mop1b_base_type_mismatch () =
  let mop = make_minimal_mop () in
  (* Slot type is TInt; binding is a VString. *)
  let bindings : Procedural.binding list = [
    ("x", Lambda_rtool.Eval.VString "not-an-int");
  ] in
  match Procedural.instantiate mop ~bindings with
  | Error (Type_error _) -> ()
  | Error other ->
      Alcotest.failf "expected Type_error, got %s"
        (Neodymem_error.to_string other)
  | Ok _ ->
      Alcotest.fail "base-type mismatch should not type-check"

(* {1 I-MOP-1 (c); refinement violation.} *)

let test_mop1c_refinement_violation () =
  let mop = make_mop_with_len_refined_slot () in
  (* Slot requires length in [1..10]; binding is a 100-char string. *)
  let bindings : Procedural.binding list = [
    ("name", Lambda_rtool.Eval.VString (String.make 100 'x'));
  ] in
  match Procedural.instantiate mop ~bindings with
  | Error (Refinement_violation { component = `Len; _ }) -> ()
  | Error (Refinement_violation { component; _ }) ->
      Alcotest.failf "refinement violation in unexpected component: %s"
        (match component with
         | `Brand -> "Brand" | `Sink -> "Sink" | `Pattern -> "Pattern"
         | `Enum -> "Enum"  | `Range -> "Range" | `Len -> "Len")
  | Error other ->
      Alcotest.failf "expected Refinement_violation, got %s"
        (Neodymem_error.to_string other)
  | Ok _ ->
      Alcotest.fail "refinement violation should not type-check"

(* {1 I-MOP-1; required slot missing.} *)

let test_mop1_required_slot_missing () =
  let mop = make_minimal_mop () in
  let bindings : Procedural.binding list = [] in
  match Procedural.instantiate mop ~bindings with
  | Error (Type_error { slot = "x"; _ }) -> ()
  | Error other ->
      Alcotest.failf "expected Type_error on slot x, got %s"
        (Neodymem_error.to_string other)
  | Ok _ ->
      Alcotest.fail "missing required slot should not type-check"

(* {1 mop_to_serializable / mop_of_serializable round-trip.} *)

let test_mop_serializable_roundtrip () =
  let mop = make_minimal_mop () in
  let sz = Procedural.mop_to_serializable mop in
  match Procedural.mop_of_serializable sz with
  | Error e ->
      Alcotest.failf "mop_of_serializable failed: %s"
        (Neodymem_error.to_string e)
  | Ok mop' ->
      Alcotest.(check string) "mop_id preserved" mop.mop_id mop'.mop_id;
      Alcotest.(check string) "name preserved" mop.name mop'.name;
      Alcotest.(check int) "slot count preserved"
        (List.length mop.slots) (List.length mop'.slots);
      let slot1 = List.hd mop.slots in
      let slot2 = List.hd mop'.slots in
      Alcotest.(check string) "slot name preserved" slot1.name slot2.name;
      Alcotest.(check string) "slot type surface-form preserved"
        (Lambda_rtool.string_of_ty slot1.type_expr)
        (Lambda_rtool.string_of_ty slot2.type_expr);
      Alcotest.(check string) "body surface-form preserved"
        (Lambda_rtool.string_of_term mop.body)
        (Lambda_rtool.string_of_term mop'.body)

(* {1 I-EP-1; episode well-formed.} *)

let with_writer f =
  let writer = Writer.create () in
  Fun.protect ~finally:(fun () -> Writer.stop writer) (fun () -> f writer)

let drain_writer writer =
  let cmds = ref [] in
  let rec loop () =
    if Writer.depth writer = 0 then ()
    else
      match Writer.pop_blocking writer with
      | None -> ()
      | Some c -> cmds := c :: !cmds; loop ()
  in
  loop ();
  List.rev !cmds

let test_ep1_begin_end_pair () =
  with_writer (fun writer ->
    let tracker = Episode.create ~writer in
    let ctx = Id.fresh () in
    let eid = Episode.begin_episode tracker ~name:"test_episode" ~ctx () in
    Alcotest.(check bool) "is_open after begin" true (Episode.is_open tracker eid);
    Alcotest.(check int) "open_count = 1" 1 (Episode.open_count tracker);
    let outcome = Procedural.outcome_success () in
    (match Episode.end_episode tracker ~eid ~outcome with
     | Ok ep ->
         Alcotest.(check bool) "ended is Some" true (Option.is_some ep.ended);
         Alcotest.(check bool) "outcome is Some" true (Option.is_some ep.outcome)
     | Error _ -> Alcotest.fail "end_episode failed");
    Alcotest.(check bool) "is_open after end" false (Episode.is_open tracker eid);
    Alcotest.(check int) "open_count = 0" 0 (Episode.open_count tracker);
    let cmds = drain_writer writer in
    let count_kind kind cmds =
      List.fold_left (fun acc c ->
        match c, kind with
        | (Writer.C_episode_begin _ | Writer.C_episode_begin_v2 _), `Begin -> acc + 1
        | Writer.C_episode_end _, `End -> acc + 1
        | _ -> acc) 0 cmds
    in
    Alcotest.(check int) "exactly one L_episode_begin"
      1 (count_kind `Begin cmds);
    Alcotest.(check int) "exactly one L_episode_end"
      1 (count_kind `End cmds))

let test_ep1_outcome_round_trip () =
  let outcome : Procedural.outcome = {
    kind = `Failure;
    reason = Some "rate-limit";
  } in
  let bytes = Episode.outcome_to_bytes outcome in
  match Episode.outcome_of_bytes bytes with
  | Ok o' ->
      Alcotest.(check bool) "kind preserved"
        true (o'.kind = outcome.kind);
      Alcotest.(check (option string)) "reason preserved"
        outcome.reason o'.reason
  | Error e -> Alcotest.failf "outcome roundtrip failed: %s" e

let test_ep1_attach_event () =
  with_writer (fun writer ->
    let tracker = Episode.create ~writer in
    let ctx = Id.fresh () in
    let eid = Episode.begin_episode tracker ~name:"with_events" ~ctx () in
    let event_id = Id.fresh () in
    Episode.attach_event tracker ~eid ~event_id;
    match Episode.lookup tracker eid with
    | None -> Alcotest.fail "tracker lost the open episode"
    | Some ep ->
        Alcotest.(check int) "events length" 1 (List.length ep.events);
        Alcotest.(check string) "event_id matches"
          event_id (List.hd ep.events))

(* {1 Suite.} *)

let () =
  let open Alcotest in
  run "neodymem M7" [
    "i_mop_1_positive", [
      test_case "I-MOP-1 positive instantiation" `Quick
        test_mop1_positive_instantiation;
      test_case "mop_to/of_serializable round-trip" `Quick
        test_mop_serializable_roundtrip;
    ];
    "i_mop_1_adversarial", [
      test_case "I-MOP-1 (a) free-variable escape" `Quick
        test_mop1a_free_variable_escape;
      test_case "I-MOP-1 (b) base-type mismatch" `Quick
        test_mop1b_base_type_mismatch;
      test_case "I-MOP-1 (c) refinement violation" `Quick
        test_mop1c_refinement_violation;
      test_case "I-MOP-1 required slot missing" `Quick
        test_mop1_required_slot_missing;
    ];
    "i_ep_1_episode", [
      test_case "I-EP-1 begin/end pair" `Quick
        test_ep1_begin_end_pair;
      test_case "I-EP-1 outcome bytes round-trip" `Quick
        test_ep1_outcome_round_trip;
      test_case "I-EP-1 attach_event grows events list" `Quick
        test_ep1_attach_event;
    ];
  ]
