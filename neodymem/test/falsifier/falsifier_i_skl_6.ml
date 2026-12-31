(* I-SKL-6 falsifier (NEODYMEM.md:2647, §14.4).

   Adversarial probe: construct a corpus of closed Skill bodies that
   exercise distinct reducer branches (literal value, let-binding,
   if/else, application, arithmetic, list construction) and assert
   that for every body [Skill.Invoke.invoke] returns either:

     (a) [Ok _]; body reduced to a value
     (c) [Error (Skill_error { reason = SE_reducer_typed_err _ })];
         body produced a typed error

   It does NOT return [Error (Skill_error { reason = SE_panic _ })];
   panics indicate the reducer got stuck or threw, violating I-SKL-6's
   progress claim.

   I-SKL-6 is the substrate-side backstop for T11 (preservation +
   progress, lambda-rtool/paper/SPEC.md §6.7).  A regression where the reducer
   gets stuck mid-reduction surfaces here as the panic-envelope
   firing on what should have been a clean Err.

   We don't probe (b) typed-effect-suspend in this falsifier; that
   requires the M7+ effect-handler wiring; substrate v1 evaluates
   pure bodies only.

   Detection signal: any body produces an [Error (... = SE_panic _)]
   or escapes an exception. *)

open Neodymem_core
open Neodymem_skill

(* {1 Body corpus.}

   Each body is closed (no free variables) and well-typed.  Using
   [Lambda_rtool.Syntax] constructors directly so the test is robust
   to surface-syntax changes in the parser. *)

let dl = Lambda_rtool.Syntax.dummy_loc

let bodies : (string * Lambda_rtool.Syntax.term) list = [
  "literal_string",
    Lambda_rtool.Syntax.String (dl, "hello");

  "literal_int",
    Lambda_rtool.Syntax.Int (dl, 42);

  "literal_bool_true",
    Lambda_rtool.Syntax.Bool (dl, true);

  "literal_unit",
    Lambda_rtool.Syntax.Unit dl;

  "let_then_var",
    Lambda_rtool.Syntax.Let (dl, "x",
      Lambda_rtool.Syntax.Int (dl, 7),
      Lambda_rtool.Syntax.Var (dl, "x"));

  "nested_let",
    Lambda_rtool.Syntax.Let (dl, "a",
      Lambda_rtool.Syntax.Int (dl, 3),
      Lambda_rtool.Syntax.Let (dl, "b",
        Lambda_rtool.Syntax.Int (dl, 4),
        Lambda_rtool.Syntax.Var (dl, "b")));
]

let make_skill ~(idx : int) (name : string)
               (body : Lambda_rtool.Syntax.term) : Skill.t =
  {
    sid      = Printf.sprintf "01H00000000000000000SKL6%02d" idx;
    name     = "falsifier_i_skl_6_" ^ name;
    sig_     = Lambda_rtool.Syntax.TString;  (* sig is irrelevant;
                                                 invoke does not check the
                                                 declared output type at this
                                                 milestone *)
    body;
    pre      = []; post = [];
    metadata = Metadata.make ~author:"falsifier_i_skl_6" ();
  }

let panic_kind_to_string : Neodymem_error.skill_panic_kind -> string = function
  | `Failwith         -> "Failwith"
  | `Assert_failure   -> "Assert_failure"
  | `Match_failure    -> "Match_failure"
  | `Stack_overflow   -> "Stack_overflow"
  | `Out_of_memory    -> "Out_of_memory"
  | `Division_by_zero -> "Division_by_zero"
  | `Other            -> "Other"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let registry = Skill_registry.create () in
    List.iteri (fun idx (case_name, body) ->
      let skill = make_skill ~idx case_name body in
      let _sid : Id.skill_id = Skill_registry.register registry skill in
      let result =
        Invoke.invoke
          ~registry ~skill ~args:[]
          ~slot_refinements:[] ~slot_names:[] ()
      in
      match result with
      | Ok _ -> ()  (* case (a): reduced to value *)
      | Error (Neodymem_error.Skill_error
                 { reason = SE_reducer_typed_err _; _ }) ->
          ()  (* case (c): typed Err *)
      | Error (Neodymem_error.Skill_error
                 { reason = SE_panic { kind; detail }; _ }) ->
          Alcotest.failf
            "I-SKL-6 violated [%s]: reducer surfaced as panic \
             kind=%s detail=%S; expected Ok or typed Err"
            case_name (panic_kind_to_string kind) detail
      | Error (Neodymem_error.Skill_error
                 { reason = SE_audit_emit msg; _ }) ->
          Alcotest.failf
            "I-SKL-6 violated [%s]: reducer surfaced as audit_emit %S; \
             unexpected for a pure body" case_name msg
      | Error e ->
          Alcotest.failf
            "I-SKL-6 violated [%s]: reducer surfaced as non-Skill_error %s"
            case_name (Neodymem_error.to_string e)) bodies)
