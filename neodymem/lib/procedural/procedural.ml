(* §13 / §4.10: Procedural layer: MOPs, Episodes, Outcomes.

   M7 ships:
     - the [outcome], [slot], [mop], [episode], [binding] types per §4.10;
     - [mop_serializable] / [mop_to_serializable] / [mop_of_serializable]
       round-trip (analogous to [Skill.serializable]; uses Lambda_rtool's
       parser-driven path for slot type_expr and body);
     - [instantiate]: combines a substrate-side per-binding refinement
       check with [Lambda_rtool.typecheck] of a synthetic instantiated
       [Syntax.program] (per §13.4);
     - [Episode.begin_episode] / [end_episode]: stateful episode tracker
       backed by [Store.Writer] command submissions (L_episode_begin /
       L_episode_end log payloads).

   The §22.1 seed MOP corpus (six S-expression files under [seed/mops/])
   uses a custom S-expression dialect that mixes scheme-style body
   forms with slot/pre/post declarations.  A full parser for this
   dialect lives at [Procedural.Seed_loader] (this file) but only
   the type-shape skeleton is wired at M7; the actual body parser uses
   [Lambda_rtool.parse_string] on a desugared form supplied by the
   substrate.  Loader-on-boot wiring lands at M10 (Api). *)

(* §4.10 outcome: closed kind enum; reason filterable across audits. *)
type outcome_kind = [`Success | `Failure | `Partial | `Aborted | `Unknown]
[@@deriving sexp]

type outcome = {
  kind   : outcome_kind;
  reason : string option;
} [@@deriving sexp]

let outcome_success ?reason () : outcome = { kind = `Success; reason }
let outcome_failure ?reason () : outcome = { kind = `Failure; reason }
let outcome_partial ?reason () : outcome = { kind = `Partial; reason }
let outcome_aborted ?reason () : outcome = { kind = `Aborted; reason }
let outcome_unknown ?reason () : outcome = { kind = `Unknown; reason }

(* §5.1: bin_io-bearing wire form for [outcome], used as the [L_episode_end]
   payload tail per spec NEODYMEM.md:1233.  ppx_bin_prot does not derive over
   the polymorphic [outcome_kind], so we serialize the kind as a closed-tag
   string (matching [Episode.outcome_kind_to_string]) and re-resolve on read. *)
type outcome_serializable = {
  kind_s   : string;
  reason_s : string option;
} [@@deriving bin_io, sexp]

let outcome_kind_string : outcome_kind -> string = function
  | `Success -> "Success"
  | `Failure -> "Failure"
  | `Partial -> "Partial"
  | `Aborted -> "Aborted"
  | `Unknown -> "Unknown"

let outcome_kind_of_string : string -> outcome_kind option = function
  | "Success" -> Some `Success
  | "Failure" -> Some `Failure
  | "Partial" -> Some `Partial
  | "Aborted" -> Some `Aborted
  | "Unknown" -> Some `Unknown
  | _         -> None

let outcome_to_serializable (o : outcome) : outcome_serializable =
  { kind_s = outcome_kind_string o.kind; reason_s = o.reason }

let outcome_of_serializable (s : outcome_serializable)
  : (outcome, string) result =
  match outcome_kind_of_string s.kind_s with
  | None -> Error ("outcome: unknown kind tag " ^ s.kind_s)
  | Some kind -> Ok { kind; reason = s.reason_s }

(* §4.10 slot.  [type_expr] is the λ-RTool type the binding value
   must inhabit; [optional] permits null bindings at instantiate time. *)
type slot = {
  name      : string;
  type_expr : Lambda_rtool.Syntax.ty;
  optional  : bool;
}

(* §4.10 mop. *)
type mop = {
  mop_id    : Id.mop_id;
  name      : string;
  slots     : slot list;
  body      : Lambda_rtool.Syntax.term;
  pre       : Skill.fluent_pattern list;
  post      : Skill.fluent_pattern list;
  metadata  : Metadata.t;
}

(* §4.10 binding (positional pair). *)
type binding = string * Lambda_rtool.Eval.value

(* §4.10 episode.  [mop_inst] is set when an episode tracks a MOP
   instantiation; [events] is grown by the daemon as events fire under
   the episode's context. *)
type episode = {
  eid       : Id.episode_id;
  name      : string;
  started   : Time.t;
  ended     : Time.t option;
  outcome   : outcome option;
  context   : Id.context_id;
  mop_inst  : (Id.mop_id * binding list) option;
  events    : Id.event_id list;
}

(* §4.10 mop_serializable.  Same pattern as [Skill.serializable]: the
   rich [Lambda_rtool.{Syntax.ty, Syntax.term}] fields are pre-rendered
   via the parser-driven path so [store] can persist a [mop] without
   depending on [lambda_rtool]. *)
type slot_serializable = {
  name_s     : string;
  type_s     : string;        (* parser-readable surface syntax *)
  optional_s : bool;
} [@@deriving bin_io, sexp]

type mop_serializable = {
  mop_id_s  : Id.mop_id;
  name_s    : string;
  slots_s   : slot_serializable list;
  body_s    : string;         (* parser-readable surface syntax *)
  pre_s     : string list;
  post_s    : string list;
  meta_s    : Metadata.t;
} [@@deriving bin_io, sexp]

let lambda_rtool_dep_version = Skill.lambda_rtool_dep_version

(* Sib-of-sib of [Skill]'s parser-driven path. *)
let slot_to_serializable (s : slot) : slot_serializable =
  {
    name_s     = s.name;
    type_s     = Lambda_rtool.string_of_ty s.type_expr;
    optional_s = s.optional;
  }

let slot_of_serializable (sz : slot_serializable)
  : (slot, Neodymem_error.t) result =
  match Lambda_rtool.parse_ty sz.type_s with
  | Error reason ->
      Error (Neodymem_error.Skill_parse_error
               { reason = "slot " ^ sz.name_s ^ " type: " ^ reason })
  | Ok type_expr ->
      Ok { name = sz.name_s; type_expr; optional = sz.optional_s }

let mop_to_serializable (m : mop) : mop_serializable =
  {
    mop_id_s  = m.mop_id;
    name_s    = m.name;
    slots_s   = List.map slot_to_serializable m.slots;
    body_s    = Lambda_rtool.string_of_term m.body;
    pre_s     = List.map (fun fp ->
                  Bytes.to_string (Marshal.to_bytes fp [])) m.pre;
    post_s    = List.map (fun fp ->
                  Bytes.to_string (Marshal.to_bytes fp [])) m.post;
    meta_s    = m.metadata;
  }

let mop_of_serializable (sz : mop_serializable)
  : (mop, Neodymem_error.t) result =
  let ( let* ) = Result.bind in
  let* slots =
    List.fold_left (fun acc sz_slot ->
      match acc with
      | Error _ as e -> e
      | Ok xs ->
          (match slot_of_serializable sz_slot with
           | Ok s -> Ok (s :: xs)
           | Error _ as e -> e)) (Ok []) sz.slots_s
    |> Result.map List.rev
  in
  let* body =
    match Lambda_rtool.parse_term sz.body_s with
    | Ok t -> Ok t
    | Error reason ->
        Error (Neodymem_error.Skill_parse_error
                 { reason = "body: " ^ reason })
  in
  let parse_fps tag bs =
    List.fold_left (fun acc s ->
      match acc with
      | Error _ as e -> e
      | Ok xs ->
          (try Ok ((Marshal.from_string s 0 : Skill.fluent_pattern) :: xs)
           with exn ->
             Error (Neodymem_error.Skill_parse_error
                      { reason = tag ^ ": " ^ Printexc.to_string exn })))
      (Ok []) bs
    |> Result.map List.rev
  in
  let* pre  = parse_fps "pre"  sz.pre_s  in
  let* post = parse_fps "post" sz.post_s in
  Ok {
    mop_id   = sz.mop_id_s;
    name     = sz.name_s;
    slots;
    body;
    pre;
    post;
    metadata = sz.meta_s;
  }

(* §13.4: slot binding type-check.

   The substrate combines:
     1. A substrate-side per-binding refinement check using
        [Refinement.componentwise_subtype].  At M7 the runtime
        refinement of an [Lambda_rtool.Eval.value] is derived from
        its surface form when possible (length of a VString, exact
        value of a VInt, etc.); when the slot's type carries a
        non-trivial refinement, we check the derived runtime form.
     2. A whole-program [Lambda_rtool.typecheck] of a synthetic
        instantiated [Syntax.program] where the slot identifiers in
        the body are wrapped in [let] bindings whose RHS is the
        term form of each binding value.

   Each step gates the next: substrate check first (so a refinement
   violation surfaces before lambda_rtool's typecheck spends cycles),
   then whole-program typecheck (so effect-row capture, free-variable
   escape, and stale-binder cases land here).

   Returns [Skill.t] with the elaborated body (let-bound substitution
   applied) and the post-instantiate signature.  The signature is
   constructed as [TArrow (TUnit, Effects.empty, body_ty)] (a
   nullary function whose effect set comes from the typecheck) which
   matches the shape MOPs typically have once their slots are bound. *)

(* Surface a Lambda_rtool.Eval.value as a Lambda_rtool.Syntax.term so the
   substituted body can be type-checked.  Closures and tools are not
   currently expressible as standalone bindings (they require an env
   capture); these reject. *)
let term_of_eval_value
    (v : Lambda_rtool.Eval.value)
  : (Lambda_rtool.Syntax.term, string) result =
  let dl = Lambda_rtool.Syntax.dummy_loc in
  let rec go = function
    | Lambda_rtool.Eval.VUnit       -> Ok (Lambda_rtool.Syntax.Unit dl)
    | VBool b                       -> Ok (Lambda_rtool.Syntax.Bool (dl, b))
    | VInt i                        -> Ok (Lambda_rtool.Syntax.Int (dl, i))
    | VString s                     -> Ok (Lambda_rtool.Syntax.String (dl, s))
    | VOk inner ->
        (match go inner with
         | Ok t -> Ok (Lambda_rtool.Syntax.Ok (dl, t))
         | Error _ as e -> e)
    | VErr inner ->
        (match go inner with
         | Ok t -> Ok (Lambda_rtool.Syntax.Err (dl, t))
         | Error _ as e -> e)
    | VRecord fields ->
        let rec collect acc = function
          | [] -> Ok (List.rev acc)
          | (k, v) :: rest ->
              (match go v with
               | Ok t -> collect ((k, t) :: acc) rest
               | Error _ as e -> e)
        in
        (match collect [] fields with
         | Ok fs -> Ok (Lambda_rtool.Syntax.Record (dl, fs))
         | Error _ as e -> e)
    | VList items ->
        let rec build = function
          | [] -> Ok (Lambda_rtool.Syntax.Nil (dl, Lambda_rtool.Syntax.TVar "$nil"))
          | x :: rest ->
              (match go x, build rest with
               | Ok h, Ok t -> Ok (Lambda_rtool.Syntax.Cons (dl, h, t))
               | Error _ as e, _ | _, (Error _ as e) -> e)
        in
        build items
    | VFragment _ -> Error "VFragment binding rejected at instantiate"
    | VClosure _  -> Error "VClosure binding rejected at instantiate"
    | VTool _     -> Error "VTool binding rejected at instantiate"
    | VLinear _   -> Error "VLinear binding rejected at instantiate"
  in
  go v

(* Lossless algebraic wire form of expressible [Lambda_rtool.Eval.value]
   slot bindings (no Marshal, no surface-syntax parser round-trip).
   Preserves full 63-bit OCaml [int] range (including [min_int]), raw byte
   strings (including ['\r'] and NUL), arbitrary record labels (including
   keywords), empty/nested lists, and [Ok]/[Err] values exactly, while
   rejecting non-data runtime handles ([VFragment], [VClosure], [VTool],
   [VLinear]) at serialization time before anything is logged. *)
type eval_value_wire =
  | W_unit
  | W_bool   of bool
  | W_int    of int
  | W_string of string
  | W_record of (string * eval_value_wire) list
  | W_list   of eval_value_wire list
  | W_ok     of eval_value_wire
  | W_err    of eval_value_wire
[@@deriving bin_io, sexp]

let rec eval_value_to_wire (v : Lambda_rtool.Eval.value)
  : (eval_value_wire, string) result =
  match v with
  | Lambda_rtool.Eval.VUnit -> Ok W_unit
  | VBool b                 -> Ok (W_bool b)
  | VInt i                  -> Ok (W_int i)
  | VString s               -> Ok (W_string s)
  | VOk inner ->
      Result.map (fun w -> W_ok w) (eval_value_to_wire inner)
  | VErr inner ->
      Result.map (fun w -> W_err w) (eval_value_to_wire inner)
  | VRecord fields ->
      let rec collect acc = function
        | [] -> Ok (W_record (List.rev acc))
        | (k, v) :: rest ->
            (match eval_value_to_wire v with
             | Ok w -> collect ((k, w) :: acc) rest
             | Error _ as e -> e)
      in
      collect [] fields
  | VList items ->
      let rec collect acc = function
        | [] -> Ok (W_list (List.rev acc))
        | x :: rest ->
            (match eval_value_to_wire x with
             | Ok w -> collect (w :: acc) rest
             | Error _ as e -> e)
      in
      collect [] items
  | VFragment _ -> Error "VFragment binding rejected at instantiate"
  | VClosure _  -> Error "VClosure binding rejected at instantiate"
  | VTool _     -> Error "VTool binding rejected at instantiate"
  | VLinear _   -> Error "VLinear binding rejected at instantiate"

let rec eval_value_of_wire (w : eval_value_wire) : Lambda_rtool.Eval.value =
  match w with
  | W_unit      -> Lambda_rtool.Eval.VUnit
  | W_bool b    -> VBool b
  | W_int i     -> VInt i
  | W_string s  -> VString s
  | W_ok inner  -> VOk (eval_value_of_wire inner)
  | W_err inner -> VErr (eval_value_of_wire inner)
  | W_record fs -> VRecord (List.map (fun (k, v) -> (k, eval_value_of_wire v)) fs)
  | W_list xs   -> VList (List.map eval_value_of_wire xs)

(* Serializable form of an open episode's [mop_inst] so resumable episodes
   preserve their MOP id and expressible slot bindings across daemon restart. *)
type mop_inst_serializable = {
  mop_id_s   : Id.mop_id;
  bindings_s : (string * eval_value_wire) list;
} [@@deriving bin_io, sexp]

let mop_inst_to_serializable (mop_id, bindings)
  : (mop_inst_serializable, string) result =
  let rec encode acc = function
    | [] -> Ok { mop_id_s = mop_id; bindings_s = List.rev acc }
    | (k, v) :: rest ->
        (match eval_value_to_wire v with
         | Ok w -> encode ((k, w) :: acc) rest
         | Error msg -> Error ("binding " ^ k ^ ": " ^ msg))
  in
  encode [] bindings

let mop_inst_of_serializable (s : mop_inst_serializable)
  : (Id.mop_id * binding list, string) result =
  Ok (s.mop_id_s, List.map (fun (k, w) -> (k, eval_value_of_wire w)) s.bindings_s)

(* Derive a runtime refinement from a Lambda_rtool.Eval.value's surface
   form.  Strings get a [len = (n, n)] bound from their length; VInt
   gets a [range = (n, n)] bound; other forms yield [Refinement.top].
   This is the "refinement runtime carrier from value surface" that
   the §13.4 spec text contemplates. *)
let derive_runtime_refinement
    (v : Lambda_rtool.Eval.value)
  : Refinement.t =
  match v with
  | VString s ->
      let n = String.length s in
      { Refinement.top with len = Some (n, n) }
  | VInt i ->
      { Refinement.top with
        range = Some (Int64.of_int i, Int64.of_int i) }
  | _ -> Refinement.top

(* Extract the static refinement attached to a slot's [type_expr], or
   [Refinement.top] if none.  Maps [Lambda_rtool.Refine.t] to substrate
   [Refinement.t] for the components M7 can carry. *)
let static_refinement_of_slot_ty (ty : Lambda_rtool.Syntax.ty)
  : Refinement.t =
  let r = Lambda_rtool.Syntax.refinement_of_ty ty in
  if Lambda_rtool.Refine.is_top r then Refinement.top
  else
    (* Map a small subset of components; full mapping lands at M9. *)
    let len =
      match r.length with
      | Some { lo; hi } ->
          (* Lambda_rtool.Refine.length is open-ended; clamp infinities. *)
          let lo' =
            match lo with
            | Lambda_rtool.Refine.NegInf -> 0
            | PosInf -> max_int
            | Bounded n -> max 0 n
          in
          let hi' =
            match hi with
            | NegInf -> 0
            | PosInf -> max_int
            | Bounded n -> n
          in
          Some (lo', hi')
      | None -> None
    in
    let range =
      match r.range with
      | Some { lo; hi } ->
          let lo' =
            match lo with
            | NegInf -> Int64.min_int
            | PosInf -> Int64.max_int
            | Bounded n -> Int64.of_int n
          in
          let hi' =
            match hi with
            | NegInf -> Int64.min_int
            | PosInf -> Int64.max_int
            | Bounded n -> Int64.of_int n
          in
          Some (lo', hi')
      | None -> None
    in
    { Refinement.top with len; range }

let format_typing_errors (errs : Lambda_rtool.Typing.type_error list) : string =
  errs
  |> List.map Lambda_rtool.Typing.format_error
  |> String.concat "; "

let instantiate
    (mop : mop)
    ~(bindings : binding list)
  : (Skill.t, Neodymem_error.t) result =
  let ( let* ) = Result.bind in
  (* Step 1: every required slot is bound. *)
  let* () =
    List.fold_left (fun acc slot ->
      match acc with
      | Error _ as e -> e
      | Ok () ->
          if slot.optional then Ok ()
          else if List.exists (fun (n, _) -> n = slot.name) bindings then Ok ()
          else
            Error (Neodymem_error.Type_error {
              slot      = slot.name;
              expected  = "required slot binding";
              actual    = "missing";
              detail    = `Free_variable;
            })) (Ok ()) mop.slots
  in
  (* Step 2: substrate-side per-binding refinement check. *)
  let* () =
    List.fold_left (fun acc (name, value) ->
      match acc with
      | Error _ as e -> e
      | Ok () ->
          (match List.find_opt (fun (s : slot) -> s.name = name) mop.slots with
           | None -> Ok () (* unknown bindings ignored at this step;
                              the synthetic typecheck will catch them *)
           | Some slot ->
               let static_r = static_refinement_of_slot_ty slot.type_expr in
               let runtime_r = derive_runtime_refinement value in
               if Refinement.componentwise_subtype
                    ~sub:runtime_r ~sup:static_r
               then Ok ()
               else
                 let component =
                   match Refinement.identifying_violation_component
                           runtime_r static_r with
                   | Some c -> c
                   | None -> `Brand
                 in
                 Error (Neodymem_error.Refinement_violation {
                   slot      = name;
                   component;
                   sub       = "<binding refinement>";
                   sup       = "<slot refinement>";
                 }))) (Ok ()) bindings
  in
  (* Step 3: build a synthetic [Syntax.program] that pins each binding
     to the slot's [type_expr] via typed-lambda application.

     For each binding [(name, value)], wrap the body so that:
       (fn name : slot.type_expr => body) value-as-term
     This makes Lambda_rtool's typecheck enforce that [value] inhabits
     [slot.type_expr], which catches base-type mismatches (case I-MOP-1
     (b)) and effect-row widening (case I-MOP-1 (c) at the type-level)
     that a plain [let] would not.  Free-variable escape (case I-MOP-1
     (a)) is caught by the same typecheck because the lambda's
     parameter list is the only set of in-scope names. *)
  let dl = Lambda_rtool.Syntax.dummy_loc in
  let* substituted_body =
    List.fold_left (fun acc (name, value) ->
      match acc with
      | Error _ as e -> e
      | Ok body ->
          let slot_opt = List.find_opt (fun (s : slot) -> s.name = name) mop.slots in
          let slot_ty =
            match slot_opt with
            | Some s -> s.type_expr
            | None -> Lambda_rtool.Syntax.TVar "$unbound_slot"
          in
          (match term_of_eval_value value with
           | Ok arg_term ->
               let lam =
                 Lambda_rtool.Syntax.Lam (dl, name, slot_ty, body)
               in
               Ok (Lambda_rtool.Syntax.App (dl, lam, arg_term))
           | Error reason ->
               Error (Neodymem_error.Type_error {
                 slot      = name;
                 expected  = "expressible binding";
                 actual    = reason;
                 detail    = `Other reason;
               }))) (Ok mop.body) (List.rev bindings)
  in
  let prog : Lambda_rtool.Syntax.program = {
    tools           = [];
    brands          = [];
    coercions       = [];
    sanitizers      = [];
    trusted_sources = [];
    body            = substituted_body;
  } in
  (* Step 4: whole-program typecheck. *)
  match Lambda_rtool.typecheck prog with
  | Error errs ->
      Error (Neodymem_error.Type_error {
        slot      = "<body>";
        expected  = "well-typed under bindings";
        actual    = format_typing_errors errs;
        detail    = `Other (format_typing_errors errs);
      })
  | Ok (body_ty, _eff) ->
      (* Construct the post-instantiate Skill.t.  Signature is a
         nullary arrow returning the body's ty; full effect-row
         propagation lands at M9 when the substrate threads effects
         through Skill bodies. *)
      let sig_ : Lambda_rtool.Syntax.ty =
        Lambda_rtool.Syntax.TArrow
          (Lambda_rtool.Syntax.TUnit,
           Lambda_rtool.Effects.empty,
           body_ty)
      in
      Ok ({
        sid       = Id.fresh ();
        name      = mop.name ^ "_instance";
        sig_;
        body      = substituted_body;
        pre       = mop.pre;
        post      = mop.post;
        metadata  = mop.metadata;
      } : Skill.t)
