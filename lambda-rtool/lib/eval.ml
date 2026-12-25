(** Reference interpreter for λ-Tool *)

(* Result monad binding operator *)
let (let*) = Result.bind

type value =
  | VUnit
  | VBool of bool
  | VInt of int
  | VString of string
  | VRecord of (string * value) list
  | VList of value list
  | VOk of value
  | VErr of value
  | VClosure of string * Syntax.ty * Syntax.term * env
  | VTool of string
  | VLinear of value * bool ref
  | VFragment of Refine.sink_position * string
      (** SQL template fragment value (SPEC §4.2.7). The position tag is
          carried at runtime so [TemplateSql] can match it against the
          parsed template's slot vector. The string content is the
          already-sanitized byte sequence (the type system guarantees it
          flowed through a sanitizer or trusted form). *)

and env = (string * value) list
[@@deriving show]

type runtime_error =
  | UnboundVar of string
  | UnboundTool of string
  | TypeErrorAtRuntime of string
  | LinearAlreadyUsed of string
  | OutOfFuel
  | StartupError of string
      (** A top-level declaration could not be installed at startup;
          e.g., a [trusted_source] referencing an unset env var, or a
          [via SAN] sanitizer rejecting the env value. SPEC §6.5: these
          conditions panic at startup, not at first use. *)
  | PatternViolation of {
      tool : string;          (** the tool whose I/O boundary was crossed *)
      path : string;          (** parameter / field path, e.g. "id" or "rows[].email" *)
      pattern : string;       (** the named pattern that failed, e.g. "Email" *)
      value : string;         (** the offending string *)
      direction : string;     (** "input" or "output" *)
    }
      (** A string crossing a tool I/O boundary failed its declared Pattern
          refinement (SPEC §4.2.4 / §11, T11). This is the runtime
          enforcement of the Pattern kind: it is raised as a catchable
          [Result.Error] rather than an uncaught panic, naming the parameter
          and pattern so the host can surface the violation. *)
  | BoundaryViolation of {
      tool : string;          (** the tool whose I/O boundary was crossed *)
      path : string;          (** parameter / field path, e.g. "id" or "rows[].n" *)
      refinement : string;    (** the failed refinement, e.g. "Range<1..100>" *)
      value : string;         (** rendering of the offending value *)
      direction : string;     (** "input" or "output" *)
    }
      (** A value crossing a tool I/O boundary failed a declared VALUE
          refinement other than Pattern: Range over an Int, Length over a
          String/List, or Enum membership (PAPER W-b: boundary verification
          for all value-refinement kinds; a value-lying tool is caught
          before the program observes the value). Same catchable contract
          as [PatternViolation]. *)
[@@deriving show]

(** Whether a declared parameter type is linear, peeling through
    refinements. Used in [App], [Exec], and [apply_fuel] to decide whether
    to wrap the argument in [VLinear]. Refinements are erased at runtime;
    only the linear-ness needs to flow through. *)
let rec is_linear_ty = function
  | Syntax.TLinear _ -> true
  | Syntax.TRefined (b, _) -> is_linear_ty b
  | _ -> false

(* === SQL template parsing + substitution (SPEC §4.2.7) ===
   The scanner lives in [Sql_template] and is shared with [Typing]: the
   typer uses it for compile-time slot extraction (static sharpening +
   parse-error elaboration), and the evaluator uses the same parsed
   representation here for the dynamic case (template flowing through a
   let binding) and for fragment substitution. *)

type tool_executor = value -> (value, string) result

let default_executor name _arg =
  (* Default: tools succeed with a placeholder record *)
  Result.Ok (VRecord [("result", VString ("executed: " ^ name))])

(* Environment operations *)
let lookup_env name env =
  List.assoc_opt name env

let extend_env name value env =
  (name, value) :: env

(* === SPEC §4.4.1 overflow lifting (typer/eval agreement) ===
   The typer lifts a [BinOp] arithmetic node to
   [Result<Int<…>, String<{"Overflow"}>>] exactly when the static result hull
   does not fit machine [int]. The decision is made in *one* place
   ([Typing.infer]'s [Refine.HullOverflow] match) and recorded per physical
   AST node. The evaluator consults that decision via this predicate so that
   the two agree: a lifted site evaluates to [VOk n] (no runtime overflow,
   detected with [Int64] exactly like [Refine.endpoint_add]) or
   [VErr "Overflow"]; an unlifted site evaluates to a bare [VInt].

   We hold the predicate in a module-level ref set by the public entry points
   (mirroring the typer's module-level [subst]); the default (used by the
   reference-interpreter sanitizer/coercion pass and any caller that does not
   install a table) never lifts, which matches those pass-through terms.
   This is not a second copy of the lifting *policy*: the policy lives solely
   in the typer; eval only looks up the recorded decision. *)
let overflow_lifts : (Syntax.term -> bool) ref = ref (fun _ -> false)

(* Add two machine ints, returning [None] on overflow. Uses [Int64] exactly
   like [Refine.endpoint_add]'s bounded case so the runtime overflow test is
   the same arithmetic the type-level hull uses. *)
let checked_add a b =
  let r = Int64.add (Int64.of_int a) (Int64.of_int b) in
  if r < Int64.of_int min_int || r > Int64.of_int max_int then None
  else Some (Int64.to_int r)

let checked_sub a b =
  let r = Int64.sub (Int64.of_int a) (Int64.of_int b) in
  if r < Int64.of_int min_int || r > Int64.of_int max_int then None
  else Some (Int64.to_int r)

let checked_mul a b =
  (* Native OCaml ints are 63-bit; Int64.mul wraps 2^32 * 2^32 to 0L and would
     silently pass a min_int..max_int range check. Use the exact checked-multiply
     guard directly on native ints (matching Refine.endpoint_mul). *)
  if a = 0 || b = 0 then Some 0
  else if a = min_int then (if b = 1 then Some min_int else None)
  else if b = min_int then (if a = 1 then Some min_int else None)
  else
    let r = a * b in
    if r / a = b then Some r else None

(* === SPEC §4.2.4 / §11 (T11) + PAPER W-b: value boundary enforcement ===
   Every VALUE refinement kind is enforced at the tool I/O boundary: a value
   flowing INTO a tool parameter, or coming OUT of a tool result, whose
   declared type carries a Pattern / Range / Length / Enum refinement, is
   validated against it (Pattern via [Refine.pattern_matches]; Range over
   Ints; Length over String char counts and List element counts; Enum by
   membership). A mismatch is a catchable [Result.Error], [PatternViolation]
   for the Pattern kind (its historical shape), [BoundaryViolation] for the
   rest, naming the parameter/field path and the refinement, rather than an
   uncaught panic. Provenance refinements (Taint/Brand/Sink) are NOT checked
   here: no runtime can inspect a string and decide where it came from; they
   are the audited trust base (PAPER §2).

   The check walks the declared type and the runtime value in parallel:
   records descend into each field (path "field"), lists into elements
   (path "[]"), and Results into their Ok arm (the boundary is the tool
   payload; tool executors already wrap success in [VOk]). A type/value shape
   mismatch is left to the existing runtime-type machinery; we only fire on
   a genuine refinement over a value of the matching shape. Returns the first
   violation found (in declaration order), else [Ok ()]. *)
let int_in_range (r : Refine.range_refinement) n =
  (match r.Refine.lo with
   | Refine.NegInf -> true
   | Refine.PosInf -> false
   | Refine.Bounded a -> a <= n)
  && (match r.Refine.hi with
      | Refine.PosInf -> true
      | Refine.NegInf -> false
      | Refine.Bounded b -> n <= b)

let pretty_endpoint = function
  | Refine.NegInf -> "-inf"
  | Refine.PosInf -> "+inf"
  | Refine.Bounded n -> string_of_int n

let pretty_bound kind (r : Refine.range_refinement) =
  Printf.sprintf "%s<%s..%s>" kind
    (pretty_endpoint r.Refine.lo) (pretty_endpoint r.Refine.hi)

let pretty_enum_str set =
  "Enum{" ^ String.concat ", "
    (List.map (Printf.sprintf "%S") (Refine.StringSet.elements set)) ^ "}"

let pretty_enum_int set =
  "Enum{" ^ String.concat ", "
    (List.map string_of_int (Refine.IntSet.elements set)) ^ "}"

let check_value_boundary ~tool ~direction ty value =
  let rec walk path ty value acc =
    let ty = Syntax.strip_top ty in
    match ty with
    | Syntax.TRefined (base, r) ->
      let acc =
        match r.Refine.pattern, value with
        | Some pat, VString s when not (Refine.pattern_matches pat s) ->
          (path, `Pattern (Refine.pattern_to_name pat), s) :: acc
        | _ -> acc
      in
      let acc =
        match r.Refine.range, value with
        | Some rng, VInt n when not (int_in_range rng n) ->
          (path, `Refin (pretty_bound "Range" rng), string_of_int n) :: acc
        | _ -> acc
      in
      let acc =
        match r.Refine.length, value with
        | Some len, VString s when not (int_in_range len (String.length s)) ->
          (path, `Refin (pretty_bound "Length" len),
           Printf.sprintf "%S (length %d)" s (String.length s)) :: acc
        | Some len, VList vs when not (int_in_range len (List.length vs)) ->
          (path, `Refin (pretty_bound "Length" len),
           Printf.sprintf "list of %d elements" (List.length vs)) :: acc
        | _ -> acc
      in
      let acc =
        match r.Refine.enum, value with
        | Some (Refine.EnumStr set), VString s
          when not (Refine.StringSet.mem s set) ->
          (path, `Refin (pretty_enum_str set), Printf.sprintf "%S" s) :: acc
        | Some (Refine.EnumInt set), VInt n
          when not (Refine.IntSet.mem n set) ->
          (path, `Refin (pretty_enum_int set), string_of_int n) :: acc
        | Some Refine.EnumBot, VString s ->
          (path, `Refin "Enum<empty>", Printf.sprintf "%S" s) :: acc
        | Some Refine.EnumBot, VInt n ->
          (path, `Refin "Enum<empty>", string_of_int n) :: acc
        | _ -> acc
      in
      walk path base value acc
    | Syntax.TRecord row ->
      (match value with
       | VRecord fields -> walk_row path row fields acc
       | _ -> acc)
    | Syntax.TList elem ->
      (match value with
       | VList vs ->
         let child_path = if path = "" then "[]" else path ^ "[]" in
         List.fold_left (fun acc v -> walk child_path elem v acc) acc vs
       | _ -> acc)
    | Syntax.TResult (ok_ty, _) ->
      (match value with VOk v -> walk path ok_ty v acc | _ -> acc)
    | Syntax.TLinear inner ->
      let value = match value with VLinear (v, _) -> v | v -> v in
      walk path inner value acc
    | _ -> acc
  and walk_row path row fields acc =
    match row with
    | Syntax.REmpty | Syntax.RVar _ -> acc
    | Syntax.RExtend (fname, fty, rest) ->
      let acc =
        match List.assoc_opt fname fields with
        | Some fv ->
          let child_path = if path = "" then fname else path ^ "." ^ fname in
          walk child_path fty fv acc
        | None -> acc
      in
      walk_row path rest fields acc
  in
  match List.rev (walk "" ty value []) with
  | [] -> Result.Ok ()
  | (path, `Pattern pattern, value) :: _ ->
    Result.Error (PatternViolation { tool; path; pattern; value; direction })
  | (path, `Refin refinement, value) :: _ ->
    Result.Error (BoundaryViolation { tool; path; refinement; value; direction })

(* Validate a value flowing INTO tool [name] against the tool's declared
   [input_ty]. No-op when the tool is undeclared (the caller's [get_tool] /
   [UnboundTool] machinery handles that) or its input type carries no Pattern
   refinement. *)
let validate_tool_input tools name arg_v =
  match List.find_opt
          (fun (d : Syntax.tool_decl) -> d.tool_name = name) tools with
  | Some d -> check_value_boundary ~tool:name ~direction:"input" d.input_ty arg_v
  | None -> Result.Ok ()

(* Validate a value coming OUT of tool [name] (the Ok payload, before it is
   wrapped in [VOk]) against the tool's declared [output_ty]. *)
let validate_tool_output tools name v =
  match List.find_opt
          (fun (d : Syntax.tool_decl) -> d.tool_name = name) tools with
  | Some d -> check_value_boundary ~tool:name ~direction:"output" d.output_ty v
  | None -> Result.Ok ()

(* Safe structural equality that handles closures and linear refs *)
let rec value_equal a b =
  match a, b with
  | VUnit, VUnit -> true
  | VBool a, VBool b -> a = b
  | VInt a, VInt b -> a = b
  | VString a, VString b -> a = b
  | VRecord fs1, VRecord fs2 ->
    List.length fs1 = List.length fs2 &&
    let sort fs = List.sort (fun (a, _) (b, _) -> String.compare a b) fs in
    List.for_all2 (fun (n1, v1) (n2, v2) -> n1 = n2 && value_equal v1 v2)
      (sort fs1) (sort fs2)
  | VList vs1, VList vs2 ->
    List.length vs1 = List.length vs2 &&
    List.for_all2 value_equal vs1 vs2
  | VOk a, VOk b -> value_equal a b
  | VErr a, VErr b -> value_equal a b
  | VLinear (a, _), VLinear (b, _) -> value_equal a b
  | VClosure _, _ | _, VClosure _ -> false  (* closures are never equal *)
  | VTool a, VTool b -> a = b
  | VFragment (p1, s1), VFragment (p2, s2) ->
    Refine.equal_sink_position p1 p2 && String.equal s1 s2
  | _ -> false

(* Fuel-based evaluation *)
let rec eval_fuel fuel get_tool env tools term =
  if fuel <= 0 then Result.Error OutOfFuel
  else
    let fuel = fuel - 1 in
    match term with
    | Syntax.Unit _ -> Result.Ok (VUnit, fuel)
    | Syntax.Bool (_, b) -> Result.Ok (VBool b, fuel)
    | Syntax.Int (_, n) -> Result.Ok (VInt n, fuel)
    | Syntax.String (_, s) -> Result.Ok (VString s, fuel)
    (* Trusted literal: at runtime just the underlying string value. The
       sink-tag is purely static. *)
    | Syntax.Trusted (_, s, _) -> Result.Ok (VString s, fuel)

    | Syntax.Var (_, name) ->
      (match lookup_env name env with
       | None -> Result.Error (UnboundVar name)
       | Some (VLinear (v, used)) ->
         if !used then Result.Error (LinearAlreadyUsed name)
         else begin
           used := true;
           Result.Ok (v, fuel)
         end
       | Some v -> Result.Ok (v, fuel))

    | Syntax.Lam (_, param, param_ty, body) ->
      Result.Ok (VClosure (param, param_ty, body, env), fuel)

    | Syntax.App (_, func, arg) ->
      let* (func_v, fuel) = eval_fuel fuel get_tool env tools func in
      let* (arg_v, fuel) = eval_fuel fuel get_tool env tools arg in
      (match func_v with
       | VClosure (param, param_ty, body, closure_env) ->
         let arg_v = if is_linear_ty param_ty then VLinear (arg_v, ref false)
                     else arg_v
         in
         let env' = extend_env param arg_v closure_env in
         eval_fuel fuel get_tool env' tools body
       | VTool name ->
         let* () = validate_tool_input tools name arg_v in
         let executor = get_tool name in
         (match executor arg_v with
          | Result.Ok v ->
            let* () = validate_tool_output tools name v in
            Result.Ok (VOk v, fuel)
          | Result.Error msg -> Result.Ok (VErr (VString msg), fuel))
       | _ -> Result.Error (TypeErrorAtRuntime "expected function"))

    | Syntax.Let (_, name, bound, body) ->
      let* (bound_v, fuel) = eval_fuel fuel get_tool env tools bound in
      let env' = extend_env name bound_v env in
      eval_fuel fuel get_tool env' tools body

    | Syntax.Tool (_, name) ->
      if List.exists (fun (d : Syntax.tool_decl) -> d.tool_name = name) tools then
        Result.Ok (VTool name, fuel)
      else
        Result.Error (UnboundTool name)

    | Syntax.Exec (_, tool_term, arg) ->
      let* (tool_v, fuel) = eval_fuel fuel get_tool env tools tool_term in
      let* (arg_v, fuel) = eval_fuel fuel get_tool env tools arg in
      (match tool_v with
       | VTool name ->
         let* () = validate_tool_input tools name arg_v in
         let executor = get_tool name in
         (match executor arg_v with
          | Result.Ok v ->
            let* () = validate_tool_output tools name v in
            Result.Ok (VOk v, fuel)
          | Result.Error msg -> Result.Ok (VErr (VString msg), fuel))
       | VClosure (param, param_ty, body, closure_env) ->
         let arg_v = if is_linear_ty param_ty then VLinear (arg_v, ref false)
                     else arg_v
         in
         let env' = extend_env param arg_v closure_env in
         eval_fuel fuel get_tool env' tools body
       | _ -> Result.Error (TypeErrorAtRuntime "expected tool or function"))

    | Syntax.Ok (_, inner) ->
      let* (v, fuel) = eval_fuel fuel get_tool env tools inner in
      Result.Ok (VOk v, fuel)

    | Syntax.Err (_, inner) ->
      let* (v, fuel) = eval_fuel fuel get_tool env tools inner in
      Result.Ok (VErr v, fuel)

    | Syntax.Match (_, scrutinee, ok_var, ok_branch, err_var, err_branch) ->
      let* (scrut_v, fuel) = eval_fuel fuel get_tool env tools scrutinee in
      (match scrut_v with
       | VOk v ->
         let env' = extend_env ok_var v env in
         eval_fuel fuel get_tool env' tools ok_branch
       | VErr v ->
         let env' = extend_env err_var v env in
         eval_fuel fuel get_tool env' tools err_branch
       | _ -> Result.Error (TypeErrorAtRuntime "expected Result"))

    | Syntax.Record (_, fields) ->
      let rec eval_fields fuel acc = function
        | [] -> Result.Ok (VRecord (List.rev acc), fuel)
        | (name, term) :: rest ->
          let* (v, fuel) = eval_fuel fuel get_tool env tools term in
          eval_fields fuel ((name, v) :: acc) rest
      in
      eval_fields fuel [] fields

    | Syntax.Proj (_, record, field) ->
      let* (record_v, fuel) = eval_fuel fuel get_tool env tools record in
      (match record_v with
       | VRecord fields ->
         (match List.assoc_opt field fields with
          | Some v -> Result.Ok (v, fuel)
          | None -> Result.Error (TypeErrorAtRuntime ("missing field: " ^ field)))
       | _ -> Result.Error (TypeErrorAtRuntime "expected record"))

    | Syntax.Nil _ -> Result.Ok (VList [], fuel)

    | Syntax.Cons (_, head, tail) ->
      let* (head_v, fuel) = eval_fuel fuel get_tool env tools head in
      let* (tail_v, fuel) = eval_fuel fuel get_tool env tools tail in
      (match tail_v with
       | VList vs -> Result.Ok (VList (head_v :: vs), fuel)
       | _ -> Result.Error (TypeErrorAtRuntime "expected list"))

    | Syntax.Map (_, func, list) ->
      let* (func_v, fuel) = eval_fuel fuel get_tool env tools func in
      let* (list_v, fuel) = eval_fuel fuel get_tool env tools list in
      (match list_v with
       | VList vs ->
         let rec map_values fuel acc = function
           | [] -> Result.Ok (VList (List.rev acc), fuel)
           | v :: rest ->
             let* (result, fuel) = apply_fuel fuel get_tool tools func_v v in
             map_values fuel (result :: acc) rest
         in
         map_values fuel [] vs
       | _ -> Result.Error (TypeErrorAtRuntime "expected list"))

    | Syntax.Filter (_, pred, list) ->
      let* (pred_v, fuel) = eval_fuel fuel get_tool env tools pred in
      let* (list_v, fuel) = eval_fuel fuel get_tool env tools list in
      (match list_v with
       | VList vs ->
         let rec filter_values fuel acc = function
           | [] -> Result.Ok (VList (List.rev acc), fuel)
           | v :: rest ->
             let* (result, fuel) = apply_fuel fuel get_tool tools pred_v v in
             (match result with
              | VBool true -> filter_values fuel (v :: acc) rest
              | VBool false -> filter_values fuel acc rest
              | _ -> Result.Error (TypeErrorAtRuntime "predicate must return bool"))
         in
         filter_values fuel [] vs
       | _ -> Result.Error (TypeErrorAtRuntime "expected list"))

    | Syntax.Fold (_, func, init, list) ->
      let* (func_v, fuel) = eval_fuel fuel get_tool env tools func in
      let* (init_v, fuel) = eval_fuel fuel get_tool env tools init in
      let* (list_v, fuel) = eval_fuel fuel get_tool env tools list in
      (match list_v with
       | VList vs ->
         let rec fold_values fuel acc = function
           | [] -> Result.Ok (acc, fuel)
           | v :: rest ->
             let* (f_acc, fuel) = apply_fuel fuel get_tool tools func_v acc in
             let* (new_acc, fuel) = apply_fuel fuel get_tool tools f_acc v in
             fold_values fuel new_acc rest
         in
         fold_values fuel init_v vs
       | _ -> Result.Error (TypeErrorAtRuntime "expected list"))

    | Syntax.Traverse (_, func, list) ->
      let* (func_v, fuel) = eval_fuel fuel get_tool env tools func in
      let* (list_v, fuel) = eval_fuel fuel get_tool env tools list in
      (match list_v with
       | VList vs ->
         let rec traverse_values fuel acc = function
           | [] -> Result.Ok (VOk (VList (List.rev acc)), fuel)
           | v :: rest ->
             let* (result, fuel) = apply_fuel fuel get_tool tools func_v v in
             (match result with
              | VOk v' -> traverse_values fuel (v' :: acc) rest
              | VErr e -> Result.Ok (VErr e, fuel)
              | _ -> Result.Error (TypeErrorAtRuntime "traverse function must return Result"))
         in
         traverse_values fuel [] vs
       | _ -> Result.Error (TypeErrorAtRuntime "expected list"))

    | Syntax.Use (_, resource, body) ->
      (* Evaluate resource for effects, discard value, then evaluate body *)
      let* (_res_v, fuel) = eval_fuel fuel get_tool env tools resource in
      eval_fuel fuel get_tool env tools body

    | Syntax.BinOp (_, left, op, right) ->
      (* Short-circuit And/Or: only evaluate right operand when needed *)
      (match op with
       | Syntax.And ->
         let* (left_v, fuel) = eval_fuel fuel get_tool env tools left in
         (match left_v with
          | VBool false -> Result.Ok (VBool false, fuel)
          | VBool true ->
            let* (right_v, fuel) = eval_fuel fuel get_tool env tools right in
            (match right_v with
             | VBool b -> Result.Ok (VBool b, fuel)
             | _ -> Result.Error (TypeErrorAtRuntime "type error in binary operation"))
          | _ -> Result.Error (TypeErrorAtRuntime "type error in binary operation"))
       | Syntax.Or ->
         let* (left_v, fuel) = eval_fuel fuel get_tool env tools left in
         (match left_v with
          | VBool true -> Result.Ok (VBool true, fuel)
          | VBool false ->
            let* (right_v, fuel) = eval_fuel fuel get_tool env tools right in
            (match right_v with
             | VBool b -> Result.Ok (VBool b, fuel)
             | _ -> Result.Error (TypeErrorAtRuntime "type error in binary operation"))
          | _ -> Result.Error (TypeErrorAtRuntime "type error in binary operation"))
       | _ ->
         let* (left_v, fuel) = eval_fuel fuel get_tool env tools left in
         let* (right_v, fuel) = eval_fuel fuel get_tool env tools right in
         (* SPEC §4.4.1: if the typer lifted THIS arithmetic node to a
            Result (overflow possible in the static hull), the evaluator
            must return a Result value too; [VOk n] when the concrete
            operands don't actually overflow, [VErr "Overflow"] when they
            do. Otherwise (hull fit in machine int) return a bare [VInt].
            Division never lifts (|x/y| ≤ |x|), so it always returns [VInt]. *)
         let lifted = !overflow_lifts term in
         let arith_result f wrap =
           match f with
           | Some n -> Result.Ok (wrap (VInt n), fuel)
           | None -> Result.Ok (VErr (VString "Overflow"), fuel)
         in
         (match op, left_v, right_v with
          (* Arithmetic *)
          | Syntax.Add, VInt a, VInt b ->
            if lifted then arith_result (checked_add a b) (fun v -> VOk v)
            else Result.Ok (VInt (a + b), fuel)
          | Syntax.Sub, VInt a, VInt b ->
            if lifted then arith_result (checked_sub a b) (fun v -> VOk v)
            else Result.Ok (VInt (a - b), fuel)
          | Syntax.Mul, VInt a, VInt b ->
            if lifted then arith_result (checked_mul a b) (fun v -> VOk v)
            else Result.Ok (VInt (a * b), fuel)
          | Syntax.Div, VInt a, VInt b ->
            Result.Ok (VInt (if b = 0 then 0 else a / b), fuel)
          (* Comparison *)
          | Syntax.Lt, VInt a, VInt b -> Result.Ok (VBool (a < b), fuel)
          | Syntax.Gt, VInt a, VInt b -> Result.Ok (VBool (a > b), fuel)
          | Syntax.Le, VInt a, VInt b -> Result.Ok (VBool (a <= b), fuel)
          | Syntax.Ge, VInt a, VInt b -> Result.Ok (VBool (a >= b), fuel)
          (* Equality - structural, safe for all value types *)
          | Syntax.Eq, a, b -> Result.Ok (VBool (value_equal a b), fuel)
          | Syntax.Neq, a, b -> Result.Ok (VBool (not (value_equal a b)), fuel)
          | _ -> Result.Error (TypeErrorAtRuntime "type error in binary operation")))

    | Syntax.If (_, cond, then_branch, else_branch) ->
      let* (cond_v, fuel) = eval_fuel fuel get_tool env tools cond in
      (match cond_v with
       | VBool true -> eval_fuel fuel get_tool env tools then_branch
       | VBool false -> eval_fuel fuel get_tool env tools else_branch
       | _ -> Result.Error (TypeErrorAtRuntime "condition must be boolean"))

    | Syntax.SqlFrag (_, pos, arg) ->
      (* SPEC §4.2.7: each fragment intro form wraps the argument string
         in a [VFragment] tagged with its static [pos]. The argument was
         type-checked to be [String<sink=SQL[Fragment(pos)]>]; refinements
         are erased at runtime so we just unwrap to a [VString]. *)
      let* (arg_v, fuel) = eval_fuel fuel get_tool env tools arg in
      (match arg_v with
       | VString s -> Result.Ok (VFragment (pos, s), fuel)
       | _ -> Result.Error
                (TypeErrorAtRuntime "SQL fragment expects a string argument"))

    | Syntax.TemplateSql (_, tmpl, frags) ->
      (* SPEC §4.2.7 dynamic check: parse the template body's slot vector,
         walk the fragment list, verify arity + per-position match.
         Static-sharpening detection here MUST mirror [Typing]'s rule:
         literal trusted template + literal Cons-Nil chain of [SqlFrag]
         intro forms with positions matching the parsed slot vector.
         When sharpened, the typing-time result is a bare
         [String<sink=SQL[Final]>] (no Result wrap), so the runtime must
         return [VString] directly. Otherwise the result type is a
         Result and we wrap success in [VOk] / errors in [VErr]. *)
      let sharpened =
        match tmpl, frags with
        | Syntax.Trusted (_, body, _), _ ->
          (match Sql_template.parse body with
           | Result.Ok pieces ->
             let slots = Sql_template.slots pieces in
             let rec frag_positions = function
               | Syntax.Nil _ -> Some []
               | Syntax.Cons (_, head, tail) ->
                 (match head with
                  | Syntax.SqlFrag (_, p, _) ->
                    (match frag_positions tail with
                     | Some rest -> Some (p :: rest)
                     | None -> None)
                  | _ -> None)
               | _ -> None
             in
             (match frag_positions frags with
              | Some ps when List.length ps = List.length slots
                          && List.for_all2 ( = ) ps slots -> true
              | _ -> false)
           | Result.Error _ -> false)
        | _ -> false
      in
      let* (tmpl_v, fuel) = eval_fuel fuel get_tool env tools tmpl in
      let* (frags_v, fuel) = eval_fuel fuel get_tool env tools frags in
      let body, frag_list =
        match tmpl_v, frags_v with
        | VString b, VList fs -> b, fs
        | _ -> "", []  (* unreachable: type-checker rejects *)
      in
      let wrap_ok s = if sharpened then VString s else VOk (VString s) in
      let wrap_err msg =
        if sharpened then
          (* Statically-sharpened path proved the error case dead, so
             reaching it is a runtime invariant violation. *)
          Error (TypeErrorAtRuntime
            (Printf.sprintf "static-sharpened template_sql failed at \
              runtime: %s" msg))
        else Result.Ok (VErr (VString msg), fuel)
      in
      (match Sql_template.parse body with
       | Result.Error msg ->
         (* Defensive: a literal-template body would have been rejected
            at compile time, but a let-bound trusted literal could reach
            here. Surface as a runtime [VErr] (or unsharpened error). *)
         wrap_err (Printf.sprintf "TemplateParseError: %s" msg)
       | Result.Ok pieces ->
         let slots = Sql_template.slots pieces in
         let n_slots = List.length slots in
         let n_frags = List.length frag_list in
         if n_slots <> n_frags then
           wrap_err "TemplateArityMismatch"
         else
           let frag_pairs =
             List.map (function
               | VFragment (p, s) -> Result.Ok (p, s)
               | _ -> Result.Error
                        (TypeErrorAtRuntime
                           "TemplateSql expects a List<SqlFragment>"))
               frag_list
           in
           let rec collect = function
             | [] -> Result.Ok []
             | Result.Ok x :: rest ->
               let* xs = collect rest in
               Result.Ok (x :: xs)
             | Result.Error e :: _ -> Result.Error e
           in
           let* paired = collect frag_pairs in
           let position_match =
             List.for_all2 (fun slot (frag_pos, _) ->
               Refine.equal_sink_position slot frag_pos) slots paired
           in
           if not position_match then
             wrap_err "TemplatePositionMismatch"
           else
             Result.Ok (wrap_ok
               (Sql_template.substitute pieces paired), fuel))

    | Syntax.Length (_, t) ->
      (* SPEC §4.5.5: [length(s)] = String.length s for s : String;
         [length(xs)] = List.length xs for xs : List _. The result is
         a non-negative Int. *)
      let* (v, fuel) = eval_fuel fuel get_tool env tools t in
      let rec peel_linear = function
        | VLinear (inner, _) -> peel_linear inner
        | other -> other
      in
      (match peel_linear v with
       | VString s -> Result.Ok (VInt (String.length s), fuel)
       | VList xs -> Result.Ok (VInt (List.length xs), fuel)
       | _ -> Result.Error
                (TypeErrorAtRuntime
                   "length expects a String or List argument"))

    | Syntax.DangerouslyAssertSink { value; _ } ->
      (* SPEC §4.2.6 per-call escape hatch. Refinements (including the
         asserted sink tag) are erased at runtime; the value flows
         through unchanged. The audit-log emission lives outside the
         pure evaluator (an audit-log sink is the deployer's
         responsibility); the type-system [Audit] effect tracks
         compile-time visibility of the assertion. *)
      eval_fuel fuel get_tool env tools value

and apply_fuel fuel get_tool tools func_v arg_v =
  match func_v with
  | VClosure (param, param_ty, body, closure_env) ->
    let arg_v = if is_linear_ty param_ty then VLinear (arg_v, ref false)
                else arg_v
    in
    let env' = extend_env param arg_v closure_env in
    eval_fuel fuel get_tool env' tools body
  | VTool name ->
    let* () = validate_tool_input tools name arg_v in
    let executor = get_tool name in
    (match executor arg_v with
     | Result.Ok v ->
       let* () = validate_tool_output tools name v in
       Result.Ok (VOk v, fuel)
     | Result.Error msg -> Result.Ok (VErr (VString msg), fuel))
  | _ -> Result.Error (TypeErrorAtRuntime "expected function")

(* Public API *)

(* Compute the SPEC §4.4.1 overflow-lifting decision for the program being
   evaluated and install it as [overflow_lifts] for the duration of [f].
   The decision is produced by the typer ([Typing.check_program_with_overflow])
   (the single source of truth), so eval never re-encodes the policy. We
   synthesize a one-shot program from the live [tools] + [term] so the
   recorded nodes are physically the ones the evaluator walks. A type error
   (or absent declarations) yields the default never-lift table, which is the
   conservative pre-existing behavior. *)
let with_overflow_table tools term f =
  let prog = {
    Syntax.tools; brands = []; coercions = []; sanitizers = [];
    trusted_sources = []; body = term;
  } in
  let _result, table = Typing.check_program_with_overflow prog in
  let saved = !overflow_lifts in
  overflow_lifts := table;
  Fun.protect ~finally:(fun () -> overflow_lifts := saved) f

let eval_with_tools get_tool env tools term =
  with_overflow_table tools term (fun () ->
    match eval_fuel max_int get_tool env tools term with
    | Result.Ok (v, _) -> Result.Ok v
    | Result.Error e -> Result.Error e)

let eval env tools term =
  eval_with_tools default_executor env tools term

let eval_with_fuel fuel env tools term =
  with_overflow_table tools term (fun () ->
    match eval_fuel fuel default_executor env tools term with
    | Result.Ok (v, _) -> Result.Ok v
    | Result.Error e -> Result.Error e)

(* Like [eval_with_tools] but bounded by [fuel]; lets a custom executor
   (e.g. the [--serve-tools] host bridge) run under fuel accounting through
   the one shared [eval_fuel] path, so refinement enforcement at tool
   boundaries is identical to the unbounded case. *)
let eval_with_tools_fuel fuel get_tool env tools term =
  with_overflow_table tools term (fun () ->
    match eval_fuel fuel get_tool env tools term with
    | Result.Ok (v, _) -> Result.Ok v
    | Result.Error e -> Result.Error e)

let eval_counted fuel env tools term =
  with_overflow_table tools term (fun () ->
    eval_fuel fuel default_executor env tools term)

let rec string_of_value = function
  | VUnit -> "()"
  | VBool b -> string_of_bool b
  | VInt n -> string_of_int n
  | VString s -> "\"" ^ String.escaped s ^ "\""
  | VRecord fields ->
    let field_strs = List.map
      (fun (name, v) -> name ^ " = " ^ string_of_value v)
      fields
    in
    "{" ^ String.concat ", " field_strs ^ "}"
  | VList vs ->
    "[" ^ String.concat ", " (List.map string_of_value vs) ^ "]"
  | VOk v -> "Ok(" ^ string_of_value v ^ ")"
  | VErr v -> "Err(" ^ string_of_value v ^ ")"
  | VClosure _ -> "<closure>"
  | VTool name -> "<tool:" ^ name ^ ">"
  | VLinear (v, _) -> "!" ^ string_of_value v
  | VFragment (pos, s) ->
    "<sql_frag " ^ Refine.pretty_sink_position pos ^ " \""
    ^ String.escaped s ^ "\">"

let pretty_runtime_error = function
  | UnboundVar name -> "Unbound variable '" ^ name ^ "'"
  | UnboundTool name -> "Unknown tool '" ^ name ^ "'"
  | TypeErrorAtRuntime msg -> "Runtime type error: " ^ msg
  | LinearAlreadyUsed name -> "Linear variable '" ^ name ^ "' already used"
  | OutOfFuel -> "Evaluation exceeded fuel limit"
  | StartupError msg -> "Startup error: " ^ msg
  | PatternViolation { tool; path; pattern; value; direction } ->
    Printf.sprintf
      "Pattern violation at tool '%s' (%s '%s'): value %S does not match pattern '%s'"
      tool direction path value pattern
  | BoundaryViolation { tool; path; refinement; value; direction } ->
    Printf.sprintf
      "Boundary violation at tool '%s' (%s '%s'): value %s does not satisfy declared %s"
      tool direction path value refinement

let format_runtime_error = pretty_runtime_error

(** Build the runtime environment for a typed program: install coercions,
    sanitizers, and trusted_source bindings. Returns [Error (StartupError ...)]
    if any [trusted_source] cannot be initialized (missing env var, missing
    file, or [via] sanitizer rejecting the value).

    SPEC §6.5: trusted_source initialization happens at startup; failures
    here surface as a clear startup error rather than a deferred
    [Unbound variable] at first use. *)
let build_program_env prog : (env, runtime_error) result =
  let coercion_env = List.map (fun (c : Syntax.coercion_decl) ->
    (* Coercions evaluate as the identity at runtime; only the static
       brand tag changes. *)
    let body = Syntax.Var (Syntax.dummy_loc, "_arg") in
    (c.coercion_name,
     VClosure ("_arg", c.coercion_input, body, [])))
    prog.Syntax.coercions
  in
  let sanitizer_env = List.map (fun (s : Syntax.sanitizer_decl) ->
    (* Reference-interpreter sanitizer body: Ok(_arg); wraps the input in
       Ok for the Result return type. The actual sanitization logic is
       the deployer's responsibility; production runtimes splice in
       regex/escape routines here. *)
    let body = Syntax.Ok (Syntax.dummy_loc,
                          Syntax.Var (Syntax.dummy_loc, "_arg")) in
    (s.sanitizer_name,
     VClosure ("_arg", s.sanitizer_input, body, [])))
    prog.Syntax.sanitizers
  in
  let read_origin (t : Syntax.trusted_source_decl) =
    match t.trusted_source_origin with
    | Syntax.EnvVar var ->
      (match Sys.getenv_opt var with
       | Some v -> Result.Ok v
       | None ->
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s' requires env var '%s', which is not set"
           t.trusted_source_name var)))
    | Syntax.FileSource path ->
      (* Catch the full family of I/O exceptions the runtime can raise on
         a hostile or malformed path: [Sys_error] for permission/missing,
         [End_of_file] / [Invalid_argument] / [Failure] from special
         files (FIFOs, /proc/* virtual files where [in_channel_length]
         can return -1 or [really_input_string] can short-read). All
         must surface as a clean [StartupError], not an uncaught panic. *)
      (try
         let ic = open_in path in
         Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
           Result.Ok (really_input_string ic (in_channel_length ic)))
       with
       | Sys_error msg | Failure msg | Invalid_argument msg ->
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s' requires file '%s': %s"
           t.trusted_source_name path msg))
       | End_of_file ->
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s' requires file '%s': unexpected end of file"
           t.trusted_source_name path))
       | Fun.Finally_raised exn ->
         (* The body raised, then [close_in] in the [~finally] also raised:
            OCaml wraps the original as [Fun.Finally_raised]. Surface a clean
            startup error instead of leaking a raw panic. *)
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s' requires file '%s': %s"
           t.trusted_source_name path (Printexc.to_string exn))))
  in
  (* Apply the [via SAN] sanitizer at startup. SPEC §6.5 (b2): if the
     sanitizer returns [Err], the program panics at startup. The
     sanitizer is invoked through [apply_fuel] so the same execution
     path serves real (regex-checking) and reference (pass-through)
     sanitizer implementations.

     [max_int] fuel is safe here because λ-Tool sanitizers are typed
     [Pure] and the language has no recursion or unbounded iteration:
     fold/map/filter/traverse all terminate by structural induction on
     a finite list, and there is no fixpoint combinator. Termination is
     guaranteed by the type system, not by a fuel budget. *)
  let apply_via_sanitizer (t : Syntax.trusted_source_decl) san_name raw_value =
    match List.assoc_opt san_name sanitizer_env with
    | None ->
      (* Type-checker rejects unknown sanitizer names before reaching
         eval; this branch is defensive. *)
      Result.Error (StartupError (Printf.sprintf
        "trusted_source '%s' references undeclared sanitizer '%s'"
        t.trusted_source_name san_name))
    | Some closure ->
      (match apply_fuel max_int default_executor prog.Syntax.tools
               closure (VString raw_value) with
       | Result.Ok (VOk v, _) -> Result.Ok v
       | Result.Ok (VErr (VString msg), _) ->
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s': sanitizer '%s' rejected the value: %s"
           t.trusted_source_name san_name msg))
       | Result.Ok (VErr v, _) ->
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s': sanitizer '%s' rejected the value: %s"
           t.trusted_source_name san_name (string_of_value v)))
       | Result.Ok _ ->
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s': sanitizer '%s' did not return a Result"
           t.trusted_source_name san_name))
       | Result.Error e ->
         Result.Error (StartupError (Printf.sprintf
           "trusted_source '%s': sanitizer '%s' evaluation error: %s"
           t.trusted_source_name san_name (pretty_runtime_error e))))
  in
  let* trusted_source_env =
    List.fold_left (fun acc (t : Syntax.trusted_source_decl) ->
      let* env_acc = acc in
      let* raw_value = read_origin t in
      let* final_value = match t.trusted_source_via with
        | None -> Result.Ok (VString raw_value)
        | Some san_name -> apply_via_sanitizer t san_name raw_value
      in
      Result.Ok ((t.trusted_source_name, final_value) :: env_acc))
      (Result.Ok []) prog.Syntax.trusted_sources
  in
  Result.Ok (coercion_env @ sanitizer_env @ List.rev trusted_source_env)

let eval_program prog =
  match build_program_env prog with
  | Result.Error e -> Result.Error e
  | Result.Ok env -> eval env prog.Syntax.tools prog.Syntax.body

(* Value utilities *)

let is_error = function
  | VErr _ -> true
  | _ -> false

let is_ok = function
  | VOk _ -> true
  | _ -> false

let unwrap = function
  | VOk v | VErr v -> Some v
  | _ -> None
