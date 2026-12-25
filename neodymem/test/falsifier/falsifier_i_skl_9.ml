(* I-SKL-9 falsifier (NEODYMEM.md:2659, §14.4).

   Adversarial probe: hand [Invoke.invoke] an [on_tool_call] callback
   that raises an OCaml exception of each [skill_panic_kind].  The
   I-SKL-9 envelope must catch every variant and return
   [Error (Skill_error { reason = SE_panic { kind = <expected>; _ } })]
   without letting the exception escape the call.

   The [on_tool_call] hook is invoked inside [Invoke.invoke]'s
   [try ... with exn -> ...] envelope (lib/skill/invoke.ml:215, 303);
   raising from it directly probes the substrate's "no exception
   escapes" discipline.

   Per §14.4 + the I-SKL-9 spec line: covered phases are (1) refinement
   subtype check, (2) brand re-attestation, (3) λ-RTool reducer call,
   (4) effect handlers, (5) panic-conversion path itself.  This
   falsifier exercises phase (4); handlers invoked from inside the
   envelope.

   Detection signal: the call returns Ok, OR returns a different
   error variant, OR (catastrophic) lets the exception escape. *)

open Neodymem_core
open Neodymem_skill

let make_skill () : Skill.t =
  let dl = Lambda_rtool.Syntax.dummy_loc in
  {
    sid      = "01H000000000000000000SKL9A";
    name     = "falsifier_i_skl_9_skill";
    sig_     = Lambda_rtool.Syntax.TString;
    body     = Lambda_rtool.Syntax.String (dl, "ok");
    pre      = []; post = [];
    metadata = Metadata.make ~author:"falsifier_i_skl_9" ();
  }

(* Each case: a name (for failure reporting), a callback that raises
   a specific OCaml exception, and the panic_kind we expect to see in
   the resulting [Skill_error.reason = SE_panic].  We deliberately use
   the substrate's closed [skill_panic_kind] enum (§16.4) directly. *)
let cases : (string * (unit -> unit) * Neodymem_error.skill_panic_kind) list =
  [
    "Failwith",
    (fun () -> failwith "i-skl-9 falsifier panic"),
    `Failwith;

    "Assert_failure",
    (fun () -> assert false),
    `Assert_failure;

    "Match_failure",
    (fun () ->
       (* Constructing a real Match_failure from outside is awkward;
          we [raise] one with a synthetic location so the kind is
          dispatched correctly by [panic_kind_of_exn]. *)
       raise (Match_failure ("falsifier_i_skl_9", 0, 0))),
    `Match_failure;

    "Division_by_zero",
    (fun () -> raise Division_by_zero),
    `Division_by_zero;

    "Other (Not_found)",
    (fun () -> raise Not_found),
    `Other;
  ]

let kind_to_string : Neodymem_error.skill_panic_kind -> string = function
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
    let skill = make_skill () in
    let _sid : Id.skill_id = Skill_registry.register registry skill in
    List.iter (fun (case_name, raise_fn, expected_kind) ->
      let on_tool_call : Neo_d.event -> unit =
        fun _ev -> raise_fn ()
      in
      let result =
        Invoke.invoke
          ~on_tool_call
          ~registry
          ~skill
          ~args:[]
          ~slot_refinements:[]
          ~slot_names:[]
          ()
      in
      match result with
      | Ok _ ->
          Alcotest.failf
            "I-SKL-9 violated [%s]: invoke returned Ok despite \
             handler raising; envelope did not engage" case_name
      | Error (Neodymem_error.Skill_error {
                 reason = SE_panic { kind; _ }; _ })
        when kind = expected_kind ->
          ()  (* healthy: envelope caught + classified correctly *)
      | Error (Neodymem_error.Skill_error {
                 reason = SE_panic { kind; detail }; _ }) ->
          Alcotest.failf
            "I-SKL-9 violated [%s]: panic kind=%s detail=%S; \
             expected kind=%s"
            case_name (kind_to_string kind) detail
            (kind_to_string expected_kind)
      | Error other ->
          Alcotest.failf
            "I-SKL-9 violated [%s]: expected SE_panic, got %s"
            case_name (Neodymem_error.to_string other)) cases)
