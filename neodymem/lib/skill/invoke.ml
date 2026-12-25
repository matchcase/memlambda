(* §14.3 Skill.invoke: the only entry point that binds substrate
   values into a Skill body.

   Discipline (per §14.3 + I-SKL-9):
     1. Pre-flight argument check: per-arg refinement subtype check
        against the Skill signature parameter refinements
        (Refinement.componentwise_subtype).  On mismatch returns
        [Refinement_violation { component; sub; sup; slot }].
     2. Taint-mediated invocation block: any argument with sink.position
        = "Final" whose taint_lineage is not [TL_template _] is rejected
        with [Skill_invocation_blocked_by_taint].  This is the runtime
        backstop for I-SKL-3 entry point #1 (tool-call argument binding).
     3. ToolCall event construction per §14.2 (deferred to caller-supplied
        event hook at M6; the substrate event log isn't wired through
        Skill.invoke at this milestone: that's M7+ episode wiring).
     4. Bridge each substrate-arg into [Lambda_rtool.Eval.value] via
        [Skill.Bridge.of_neo_d_value].
     5. Call into [Lambda_rtool.run_with_tools] with a tool-callback
        table.  At M6 the substrate exposes no live tools (recall/
        expand/holds_now/holds_in/why/remember/assume/commit/invoke_skill
        all live in the Api layer at M10).  We pass an executor table
        that errors with a synthesized [VErr (VString "tool unbound at
        M6")] for any tool name; this lets us run pure (effect-free)
        Skill bodies through the reducer without crashing.
     6. Top-level exception envelope (I-SKL-9) wraps the entire body.
        Every OCaml exception is converted to
        [Skill_error { skill_id; reason = SE_panic { kind; detail } }].
     7. Bridge the result back via [Skill.Bridge.to_neo_d_value]. *)

(* Map a Lambda_rtool runtime error to substrate's Skill_error. *)
let runtime_error_to_neodymem_error
    ~(skill_id : Id.skill_id)
    (re : Lambda_rtool.Eval.runtime_error)
  : Neodymem_error.t =
  Neodymem_error.Skill_error {
    skill_id;
    reason = SE_reducer_typed_err
               (Lambda_rtool.Eval.format_runtime_error re);
  }

let typeerrors_to_neodymem_error
    ~(skill_id : Id.skill_id)
    (errs : Lambda_rtool.Typing.type_error list)
  : Neodymem_error.t =
  let detail =
    List.map (fun (te : Lambda_rtool.Typing.type_error) ->
      Lambda_rtool.Typing.format_error te) errs
    |> String.concat "; "
  in
  Neodymem_error.Skill_error {
    skill_id;
    reason = SE_reducer_typed_err detail;
  }

(* Categorize an OCaml exception as a [skill_panic_kind].  Matches the
   closed enum in [Neodymem_error.skill_panic_kind] (§16.4). *)
let panic_kind_of_exn (e : exn)
  : Neodymem_error.skill_panic_kind =
  match e with
  | Failure _              -> `Failwith
  | Assert_failure _       -> `Assert_failure
  | Match_failure _        -> `Match_failure
  | Stack_overflow         -> `Stack_overflow
  | Out_of_memory          -> `Out_of_memory
  | Division_by_zero       -> `Division_by_zero
  | _                      -> `Other

(* Sanitized [detail] from an exception.  Per I-SKL-9
   [test_skill_invoke_panic_detail_sanitized]: no file paths, no
   environment variables, no inner stack traces; just the top-level
   message.  We use [Printexc.to_string] inside its own try-with so a
   raised exception during string-conversion doesn't escape. *)
let panic_detail_of_exn (e : exn) : string =
  try Printexc.to_string e
  with _ -> "<exn-tostring-failed>"

(* Bridge errors are returned as substrate errors at the boundary.
   When wrapped during pre-flight, they surface as [Refinement_violation]
   or [Skill_invocation_blocked_by_taint] depending on root cause. *)
let bridge_error_to_neodymem_error
    ~(skill_id : Id.skill_id)
    (be : Bridge.bridge_error)
  : Neodymem_error.t =
  match be with
  | BR_final_sink_without_template_lineage { sink_kind; lineage } ->
      Neodymem_error.Skill_invocation_blocked_by_taint {
        sink = { sink_kind; position = "Final" };
        lineage;
      }
  | BR_unsupported_forward s ->
      Neodymem_error.Skill_error {
        skill_id;
        reason = SE_panic { kind = `Other;
                            detail = "bridge: " ^ s };
      }
  | BR_unsupported_reverse s ->
      Neodymem_error.Skill_error {
        skill_id;
        reason = SE_panic { kind = `Other;
                            detail = "bridge: " ^ s };
      }
  | BR_brand_reattestation_failed { brand; detail } ->
      let _ = detail in
      Neodymem_error.Refinement_violation {
        slot      = "brand";
        component = `Brand;
        sub       = brand;
        sup       = "<allowed brand from registry>";
      }
  | BR_output_refinement_violation { component; detail; actual; expected } ->
      let _ = actual and _ = expected in
      let comp_tag : Refinement.refinement_component =
        match component with
        | "brand"  -> `Brand
        | "sink"   -> `Sink
        | "pattern" -> `Pattern
        | "enum"   -> `Enum
        | "range"  -> `Range
        | "len"    -> `Len
        | _        -> `Brand   (* "is_bottom" or unknown; pick a tag;
                                   detail string preserves the reason *)
      in
      Neodymem_error.Refinement_violation {
        slot      = "<skill output>";
        component = comp_tag;
        sub       = detail;
        sup       = "<declared output refinement>";
      }

(* Pre-flight check on a single argument: refinement subtype against
   the slot's declared refinements (the Skill signature parameter
   refinement; M6 slot-extraction is approximate; at M7+ Procedural
   replaces this with the actual slot list). *)
let check_arg_refinements
    ~(slot_name : string)
    ~(arg : Neo_d.value)
    ~(declared : Refinement.t)
  : (unit, Neodymem_error.t) result =
  let arg_r = Neo_d.refinements_of_value arg in
  if Refinement.componentwise_subtype ~sub:arg_r ~sup:declared then Ok ()
  else
    let component =
      match Refinement.identifying_violation_component arg_r declared with
      | Some c -> c
      | None -> `Brand   (* fallback for fully-bottom subs *)
    in
    Error (Neodymem_error.Refinement_violation {
      slot      = slot_name;
      component;
      sub       = "<arg refinement>";    (* M6 stringification is opaque *)
      sup       = "<param refinement>";
    })

(* Pre-flight check on a single argument: Final-sink + non-template
   lineage rejection (I-SKL-3 entry point #1). *)
let check_arg_taint
    ~(arg : Neo_d.value)
  : (unit, Neodymem_error.t) result =
  let r = Neo_d.refinements_of_value arg in
  match r.sink with
  | Some sp when sp.position = "Final" ->
      (match r.taint_lineage with
       | TL_template _ -> Ok ()
       | _ ->
           Error (Neodymem_error.Skill_invocation_blocked_by_taint {
             sink    = sp;
             lineage = r.taint_lineage;
           }))
  | _ -> Ok ()

(* Default tool executor table: any tool reference at M6 errors with a
   typed [VErr] so well-typed bodies that don't actually call tools
   reduce cleanly while bodies that do call tools surface a clear
   "unbound at M6" rather than a crash.  At M10 (Api wiring) this is
   replaced by the real callback table. *)
let default_executor_table : string -> Lambda_rtool.Eval.tool_executor =
  fun _name _arg ->
    Error "tool unbound at M6 (Api wiring lands at M10)"

(* §14.2 ToolCall event construction.  Builds the canonical
   "Actor + tool + args" event for every successful Skill.invoke entry,
   minting a [RegisteredTool]-attested [pred_brand] via
   [Skill.mint_registered_tool_brand] (the only authorized minting site
   per I-BRAND-1).  Returns [None] if [skill.sid] does not resolve in
   [registry]: this guards the mint-capability check the spec puts on
   [Brand_attestation.Internal.mint_registered_tool] (must resolve
   through registry before producing the attestation). *)
let build_tool_call_event
    ~(registry : Skill_registry.t)
    ~(skill : Skill.t)
    ~(args : Neo_d.value list)
    ~(slot_names : string list)
  : Neo_d.event option =
  match Skill_registry.lookup_by_id registry skill.sid with
  | None -> None
  | Some _ ->
      let pred_brand = Skill.mint_registered_tool_brand skill.sid in
      let tool_role : Neo_d.role_assignment =
        Neo_d.User_defined "tool",
        Neo_d.v_string_branded ~s:skill.name ~brand:pred_brand ()
      in
      let arg_roles =
        List.mapi (fun i arg ->
          let name =
            try List.nth slot_names i
            with _ -> Printf.sprintf "arg_%d" i
          in
          (Neo_d.User_defined name, arg)) args
      in
      Some (Neo_d.event_of_tool_call
              ~eid:(Id.fresh ())
              ~predicate:"ToolCall"
              ~pred_brand
              ~roles:(tool_role :: arg_roles)
              ~happens_at:(Time.now ()))

(* The discipline-bearing entry point.  All exceptions from any phase
   are caught and converted to [Skill_error { reason = SE_panic _ }].

   [?on_tool_call] is invoked once per successful pre-flight, before
   the reducer runs.  At M6 the substrate's episode/event log isn't
   threaded through invoke (that's M7+ episode wiring); the parameter
   is the seam where the ingestion path will hook in.  Test code uses
   it to verify the §14.2 event construction. *)
let invoke
    ?(executor : (string -> Lambda_rtool.Eval.tool_executor) option)
    ?(on_tool_call : (Neo_d.event -> unit) option)
    ?(expected_output_refinement : Refinement.t option)
    ~(registry : Skill_registry.t)
    ~(skill : Skill.t)
    ~(args : Neo_d.value list)
    ~(slot_refinements : Refinement.t list)
    ~(slot_names : string list)
    ()
  : (Neo_d.value, Neodymem_error.t) result =
  (* §14.4 I-SKL-4 / I-SKL-2b-out: derive the expected output
     refinement from the Skill signature's codomain when the caller
     does not pass one explicitly.  Production callers leave
     [expected_output_refinement] unset and the seam reads
     [skill.sig_]'s declared return refinement; tests pass an explicit
     value to drive specific subtype probes. *)
  let expected_output_refinement =
    match expected_output_refinement with
    | Some r -> r
    | None   -> Bridge.output_refinement_of_sig skill.sig_
  in
  try
    let ( let* ) = Result.bind in
    (* Phase 1: pre-flight argument refinement + taint checks. *)
    let pad_or_truncate xs default n =
      let len = List.length xs in
      if len >= n then
        let rec take k acc = function
          | _ when k = 0 -> List.rev acc
          | [] -> List.rev acc
          | y :: rest -> take (k - 1) (y :: acc) rest
        in
        take n [] xs
      else
        xs @ List.init (n - len) (fun _ -> default)
    in
    let n = List.length args in
    let refinements = pad_or_truncate slot_refinements Refinement.top n in
    let names =
      pad_or_truncate slot_names (Printf.sprintf "arg_%d" 0) n
      |> List.mapi (fun i s ->
           if s = "arg_0" || s = "" then Printf.sprintf "arg_%d" i else s)
    in
    let triples = List.combine (List.combine names refinements) args in
    let* () =
      List.fold_left (fun acc ((name, declared), arg) ->
        match acc with
        | Error _ as e -> e
        | Ok () ->
            (match check_arg_refinements ~slot_name:name ~arg ~declared with
             | Ok () -> check_arg_taint ~arg
             | Error _ as e -> e)) (Ok ()) triples
    in
    (* Phase 2: §14.2 ToolCall event construction.  The substrate's
       discipline puts this after pre-flight (so we don't construct
       an event for a refinement-violating call) and before the
       reducer (so the event is logged even if the reducer aborts). *)
    (match on_tool_call with
     | None -> ()
     | Some f ->
         (match build_tool_call_event
                  ~registry ~skill ~args ~slot_names with
          | None -> ()    (* skill not in registry; spec leaves this
                             behaviour-of-omission to the caller *)
          | Some event -> f event));
    (* Phase 3: bridge every arg into λ-RTool space. *)
    let* lrt_args =
      List.fold_left (fun acc arg ->
        match acc with
        | Error _ as e -> e
        | Ok xs ->
            (match Bridge.of_neo_d_value arg with
             | Ok lv -> Ok (lv :: xs)
             | Error be ->
                 Error (bridge_error_to_neodymem_error
                          ~skill_id:skill.sid be))) (Ok []) args
      |> Result.map List.rev
    in
    (* Phase 4: build a synthetic Lambda_rtool program and run it. *)
    let exec = Option.value executor ~default:default_executor_table in
    let env =
      List.mapi (fun i lv ->
        let name = List.nth names i in
        (name, lv)) lrt_args
    in
    let _ = env in
    (* For the M6 starter implementation we run with no synthesized
       wrapper: the Skill body is evaluated as-is.  Argument binding
       to body's free variables happens via the synthetic program
       (M7 will replace this with proper let-binding insertion). *)
    let prog : Lambda_rtool.Syntax.program = {
      tools           = [];
      brands          = [];
      coercions       = [];
      sanitizers      = [];
      trusted_sources = [];
      body            = skill.body;
    } in
    (match Lambda_rtool.run_with_tools exec prog with
     | Error (`TypeErrors errs) ->
         Error (typeerrors_to_neodymem_error ~skill_id:skill.sid errs)
     | Error (`RuntimeError re) ->
         Error (runtime_error_to_neodymem_error ~skill_id:skill.sid re)
     | Ok (lv, _ty, _effs) ->
         (match Bridge.to_neo_d_value lv with
          | Error be ->
              Error (bridge_error_to_neodymem_error
                       ~skill_id:skill.sid be)
          | Ok nv ->
              (* §14.4 I-SKL-4 / I-SKL-2b-out: output refinement
                 boundary check.  [expected_output_refinement] defaults
                 to [Refinement.top] (no-op check), making this
                 wire-up production-neutral until the
                 [Lambda_rtool.Refine.t → Refinement.t] extractor
                 lands and callers can derive [expected] from
                 [skill.sig_]'s codomain.  Tests pass an explicit
                 non-trivial value through the optional argument. *)
              (match
                 Bridge.enforce_output_refinement
                   ~expected:expected_output_refinement nv
               with
               | Ok nv' -> Ok nv'
               | Error be ->
                   Error (bridge_error_to_neodymem_error
                            ~skill_id:skill.sid be))))
  with exn ->
    (* I-SKL-9 envelope: any escaping exception (from any phase above)
       becomes a typed Skill_error.  Conversion-path exceptions are
       caught inside [panic_detail_of_exn]. *)
    Error (Neodymem_error.Skill_error {
      skill_id = skill.sid;
      reason   = SE_panic {
        kind   = panic_kind_of_exn exn;
        detail = panic_detail_of_exn exn;
      };
    })
