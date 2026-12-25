(* §14.3 Skill.Bridge: substrate ↔ λ-RTool value conversion.

   λ-RTool's [Eval.value] does not carry refinements at runtime
   (refinement is on types only; the only runtime carrier is
   [VFragment]'s sink_position).  The substrate's [Neo_d.value] does.
   This bridge is where:
     - I-SKL-2b-out / I-SKL-2b-in fire (refinement-runtime checks
       against the Skill's static signature); initiated from
       [Skill.invoke] using the per-arg parameter type;
     - I-SKL-3 entry point #8 (λ-RTool wrap/unwrap) fires (Final-sink
       requires TL_template lineage);
     - I-BRAND-3 boundary re-attestation fires (a brand string crossing
       wrap/unwrap is re-validated through
       [Brand_attestation.Internal.from_wire]).

   The mapping at M6:
     V_id eid _      → VString eid             (entity_id is ULID)
     V_string r      → VString r.s
     V_int r         → VInt (Int64.to_int r.i)
     V_bool b        → VBool b
     V_time t        → VString (Time.to_string t)
     V_event e       → VString e
     V_float f       → VString (string_of_float f)   (* λ-RTool has no
                                                        Float type at 0.2.0 *)
     V_list r        → VList (map ...)

   Reverse:
     VUnit           → V_string_plain ""
     VBool b         → V_bool b
     VInt i          → V_int_plain (Int64.of_int i)
     VString s       → V_string_plain s
     VFragment (p,s) → V_string_with_refinements with sink=p, lineage=TL_template
     VList xs        → V_list_plain (map ...)
     VOk v / VErr v  → wrapper-stripped (caller handles Result shape)
     VRecord _       → rejected (Skills returning records need explicit
                                  encoding; lands at M7+ Procedural)
     VClosure / VTool / VLinear → rejected (closures and linear values
                                  do not cross the substrate boundary;
                                  attempting to bridge them is a Skill
                                  body bug). *)

type bridge_error =
  | BR_final_sink_without_template_lineage of {
      sink_kind : string;
      lineage   : Refinement.taint_lineage;
    }
  | BR_unsupported_forward of string
  | BR_unsupported_reverse of string
  | BR_brand_reattestation_failed of {
      brand  : string;
      detail : string;
    }
  | BR_output_refinement_violation of {
      (* §14.4 I-SKL-4 / I-SKL-2b-out: the runtime value emitted by the
         Skill body, after [to_neo_d_value], does not satisfy the
         declared output refinement.  The substrate refuses the
         output rather than letting an under-tagged value flow into a
         sink consumer. *)
      component : string;          (* "sink" / "brand" / "range" / ... *)
      detail    : string;
      actual    : Refinement.t;
      expected  : Refinement.t;
    }

let error_to_string = function
  | BR_final_sink_without_template_lineage { sink_kind; _ } ->
      Printf.sprintf
        "bridge: V_string with sink=%s[Final] must have taint_lineage \
         TL_template; rejected at λ-RTool boundary (I-SKL-3 #8)"
        sink_kind
  | BR_unsupported_forward s ->
      Printf.sprintf "bridge: unsupported forward conversion: %s" s
  | BR_unsupported_reverse s ->
      Printf.sprintf "bridge: unsupported reverse conversion: %s" s
  | BR_brand_reattestation_failed { brand; detail } ->
      Printf.sprintf "bridge: brand re-attestation failed (%s): %s"
        brand detail
  | BR_output_refinement_violation { component; detail; _ } ->
      Printf.sprintf
        "bridge: Skill output refinement violates declared signature \
         on component %s: %s"
        component detail

let is_final_sink (r : Refinement.t) : (string * Refinement.taint_lineage) option =
  match r.sink with
  | Some { sink_kind; position } when position = "Final" ->
      Some (sink_kind, r.taint_lineage)
  | _ -> None

(* Final-sink + non-template lineage check at the boundary, per
   I-SKL-3 entry point #8. *)
let check_final_sink_lineage (r : Refinement.t) : (unit, bridge_error) result =
  match is_final_sink r with
  | None -> Ok ()
  | Some (sink_kind, lineage) ->
      (match lineage with
       | TL_template _ -> Ok ()
       | _ ->
           Error (BR_final_sink_without_template_lineage
                    { sink_kind; lineage }))

(* Brand re-attestation at the boundary, per I-BRAND-3.  λ-RTool wrap/
   unwrap is one of the ten I-SKL-3 entry points.  Origin is set to a
   synthetic [WO_rpc] with [method_name = "lambda_rtool_bridge"];
   semantically the bridge is an in-process boundary, not an RPC, but
   the wire_origin enum doesn't have a dedicated bridge case yet
   (filed as a follow-up against Brand_attestation.wire_origin). *)
let bridge_origin : Brand_attestation.Internal.wire_origin =
  Brand_attestation.Internal.WO_rpc {
    method_name = "lambda_rtool_bridge";
    conn_id     = "library";
  }

let reattest_brand_string (s : string) : (Brand_attestation.t option, bridge_error) result =
  match Brand_attestation.Internal.from_wire s ~origin:bridge_origin with
  | Ok attested -> Ok (Some attested)
  | Error (`Unknown_brand _) ->
      (* Silently reset to None per I-BRAND-3's "silently reset" rule
         for unknown-allowlist brands.  Re-attestation failure here
         is NOT an error; the brand just doesn't survive the boundary. *)
      Ok None
  | Error (`Hook_not_installed _) ->
      (* Same boundary-strip behavior as Unknown_brand: the brand does
         not survive the wire→runtime boundary.  The deployer-
         misconfiguration signal is preserved at the from_wire layer
         (callers that want to audit boot-time misconfig probe
         from_wire directly; bridge.ml's job is only to keep
         unattested brand strings from leaking through). *)
      Ok None
  | Error (`Origin_disallowed detail) ->
      Error (BR_brand_reattestation_failed { brand = s; detail })

let reattest_refinement_brand (r : Refinement.t) : (Refinement.t, bridge_error) result =
  match r.brand with
  | None -> Ok r
  | Some s ->
      (match reattest_brand_string s with
       | Ok (Some attested) ->
           Ok { r with brand = Some (Brand_attestation.to_string attested) }
       | Ok None ->
           Ok { r with brand = None }
       | Error e -> Error e)

(* Reverse map for the small subset that the M6 forward path emits.
   Defined here (before [of_neo_d_value]) so the forward path can call it. *)
let neo_d_sink_to_lrt (sp : Refinement.sink_position)
    : Lambda_rtool.Refine.sink_position =
  let open Lambda_rtool.Refine in
  match sp.sink_kind, sp.position with
  | "SQL", "Final" -> SqlFinal
  | "SQL", "Template" -> SqlTemplate
  | "SQL", "Fragment(Literal)" -> SqlFragmentLiteral
  | "SQL", "Fragment(Identifier)" -> SqlFragmentIdentifier
  | "Shell", "DoubleQuoted" -> ShellDoubleQuoted
  | "Shell", "SingleQuoted" -> ShellSingleQuoted
  | "Shell", "Unquoted" -> ShellUnquoted
  | "HTML", "Body" -> HtmlBody
  | "HTML", "AttrDoubleQuoted" -> HtmlAttrDoubleQuoted
  | "URL", "Path" -> UrlPath
  | "URL", "Query" -> UrlQuery
  | "Path", "Component" -> PathComponent
  | _, _ -> UserPosition (sp.sink_kind ^ "[" ^ sp.position ^ "]")

(* Forward: substrate → λ-RTool. *)
let rec of_neo_d_value (v : Neo_d.value)
    : (Lambda_rtool.Eval.value, bridge_error) result =
  let ( let* ) = Result.bind in
  match v with
  | V_id (eid, r) ->
      let* _r = reattest_refinement_brand r in
      let* () = check_final_sink_lineage r in
      Ok (Lambda_rtool.Eval.VString eid)
  | V_string { s; refinements } ->
      let* _r = reattest_refinement_brand refinements in
      let* () = check_final_sink_lineage refinements in
      (* Preserve the Final-sink-as-VFragment introduction form when
         lineage is TL_template (the only legitimate path for Final). *)
      (match is_final_sink refinements, refinements.sink with
       | Some (_, TL_template _), Some sp ->
           Ok (Lambda_rtool.Eval.VFragment (neo_d_sink_to_lrt sp, s))
       | _ -> Ok (Lambda_rtool.Eval.VString s))
  | V_int { i; refinements } ->
      let* _r = reattest_refinement_brand refinements in
      let* () = check_final_sink_lineage refinements in
      Ok (Lambda_rtool.Eval.VInt (Int64.to_int i))
  | V_float f ->
      Ok (Lambda_rtool.Eval.VString (string_of_float f))
  | V_bool b ->
      Ok (Lambda_rtool.Eval.VBool b)
  | V_time t ->
      Ok (Lambda_rtool.Eval.VString (Time.to_string t))
  | V_event eid ->
      Ok (Lambda_rtool.Eval.VString eid)
  | V_list { items; refinements } ->
      let* _r = reattest_refinement_brand refinements in
      let* () = check_final_sink_lineage refinements in
      let rec go acc = function
        | [] -> Ok (List.rev acc)
        | v :: rest ->
            (match of_neo_d_value v with
             | Ok lv -> go (lv :: acc) rest
             | Error _ as e -> e)
      in
      let* lvs = go [] items in
      Ok (Lambda_rtool.Eval.VList lvs)

(* Lambda_rtool's [Refine.sink_position] is a flat enum (per
   [refine.mli]), not a (kind, pos) record.  We map it to the
   substrate's (sink_kind, position) pair for storage in [Refinement.t].
   Mapping is deliberately conservative; when the lambda_rtool enum
   has no direct (kind, position) decomposition (e.g., for the rich SQL
   fragment family), we map to the generic position string the
   substrate uses in its sink-policy table. *)
let lrt_sink_to_neo_d (sp : Lambda_rtool.Refine.sink_position)
    : Refinement.sink_position =
  let open Lambda_rtool.Refine in
  match sp with
  | SqlFinal              -> { sink_kind = "SQL"; position = "Final" }
  | SqlTemplate           -> { sink_kind = "SQL"; position = "Template" }
  | SqlFragmentLiteral    -> { sink_kind = "SQL"; position = "Fragment(Literal)" }
  | SqlFragmentIdentifier -> { sink_kind = "SQL"; position = "Fragment(Identifier)" }
  | SqlFragmentKeyword    -> { sink_kind = "SQL"; position = "Fragment(Keyword)" }
  | SqlFragmentOrderDirection ->
      { sink_kind = "SQL"; position = "Fragment(OrderDirection)" }
  | SqlFragmentNumericLiteral ->
      { sink_kind = "SQL"; position = "Fragment(NumericLiteral)" }
  | SqlFragmentLikePattern ->
      { sink_kind = "SQL"; position = "Fragment(LikePattern)" }
  | ShellDoubleQuoted     -> { sink_kind = "Shell"; position = "DoubleQuoted" }
  | ShellSingleQuoted     -> { sink_kind = "Shell"; position = "SingleQuoted" }
  | ShellUnquoted         -> { sink_kind = "Shell"; position = "Unquoted" }
  | HtmlBody              -> { sink_kind = "HTML"; position = "Body" }
  | HtmlAttrDoubleQuoted  -> { sink_kind = "HTML"; position = "AttrDoubleQuoted" }
  | HtmlAttrSingleQuoted  -> { sink_kind = "HTML"; position = "AttrSingleQuoted" }
  | HtmlAttrUnquoted      -> { sink_kind = "HTML"; position = "AttrUnquoted" }
  | HtmlEventHandler      -> { sink_kind = "HTML"; position = "EventHandler" }
  | HtmlURL               -> { sink_kind = "HTML"; position = "URL" }
  | HtmlScript            -> { sink_kind = "HTML"; position = "Script" }
  | HtmlScriptJSON        -> { sink_kind = "HTML"; position = "ScriptJSON" }
  | HtmlStyle             -> { sink_kind = "HTML"; position = "Style" }
  | HtmlComment           -> { sink_kind = "HTML"; position = "Comment" }
  | HtmlIframeSrcdoc      -> { sink_kind = "HTML"; position = "IframeSrcdoc" }
  | UrlScheme             -> { sink_kind = "URL"; position = "Scheme" }
  | UrlAuthority          -> { sink_kind = "URL"; position = "Authority" }
  | UrlUserInfo           -> { sink_kind = "URL"; position = "UserInfo" }
  | UrlPath               -> { sink_kind = "URL"; position = "Path" }
  | UrlQuery              -> { sink_kind = "URL"; position = "Query" }
  | UrlFragment           -> { sink_kind = "URL"; position = "Fragment" }
  | PathComponent         -> { sink_kind = "Path"; position = "Component" }
  | NoPosition            -> { sink_kind = "ArgV"; position = "Unpositioned" }
  | UserPosition s        -> { sink_kind = "User"; position = s }

(* Reverse: λ-RTool → substrate.  Producer Skill is unknown at this
   layer; the [TL_template] tag is set with [producer_skill = None]
   and the caller (Skill.invoke) refines it. *)
let rec to_neo_d_value (v : Lambda_rtool.Eval.value)
    : (Neo_d.value, bridge_error) result =
  let ( let* ) = Result.bind in
  match v with
  | VUnit ->
      Ok (Neo_d.v_string_plain "")
  | VBool b ->
      Ok (Neo_d.v_bool b)
  | VInt i ->
      Ok (Neo_d.v_int_plain (Int64.of_int i))
  | VString s ->
      Ok (Neo_d.v_string_plain s)
  | VFragment (sp, s) ->
      let neo_sp = lrt_sink_to_neo_d sp in
      let r =
        { Refinement.top with
          sink = Some neo_sp;
          taint_lineage = TL_template {
            template_kind  = neo_sp.sink_kind;
            producer_skill = None;
          };
        }
      in
      Ok (Neo_d.v_string_with_refinements ~s ~refinements:r)
  | VList xs ->
      let rec go acc = function
        | [] -> Ok (List.rev acc)
        | v :: rest ->
            (match to_neo_d_value v with
             | Ok nv -> go (nv :: acc) rest
             | Error _ as e -> e)
      in
      let* nvs = go [] xs in
      Ok (Neo_d.v_list_plain nvs)
  | VOk inner | VErr inner ->
      (* Result-wrapper stripped at the boundary; caller is expected to
         observe the Ok/Err discrimination via Lambda_rtool.Eval.is_ok /
         is_error before bridging. *)
      to_neo_d_value inner
  | VRecord _ ->
      Error (BR_unsupported_reverse "VRecord (M7+ Procedural slot bindings)")
  | VClosure _ ->
      Error (BR_unsupported_reverse "VClosure")
  | VTool _ ->
      Error (BR_unsupported_reverse "VTool")
  | VLinear _ ->
      Error (BR_unsupported_reverse "VLinear")

(* §14.4 I-SKL-4 / I-SKL-2b-out: output refinement boundary check.

   The Skill's static signature declares an output refinement; the
   λ-RTool type checker has already proven the body produces a value
   satisfying that refinement at the type level.  But [to_neo_d_value]
   maps every λ-RTool runtime carrier that is not [VFragment] back to
   a substrate value with [Refinement.top].  If the declared output is
   non-trivial (e.g., [<sink=SQL[Final]>]), the bridged value's
   substrate-side refinement may NOT satisfy [expected]; the substrate
   must refuse rather than let the under-tagged value reach a sink.

   This is the load-bearing check.  A regression that, e.g., elided
   the comparison under an "optimization", or compared the wrong
   direction of subtyping, would let an under-refined value escape the
   bridge; exactly what I-SKL-4 pins.

   Components are checked in the same order the lattice prints in
   [Refinement.componentwise_subtype], with the FIRST failure
   reported (so test diagnostics are deterministic).  The whole-
   record check still runs at the end so the [is_bottom] handling
   stays exactly compatible with the rest of the substrate's
   refinement algebra. *)

let component_violation_detail
    ~(actual : Refinement.t) ~(expected : Refinement.t)
  : (string * string) option =
  let printf = Printf.sprintf in
  if not (Refinement.opt_subtype_eq actual.brand expected.brand) then
    Some ("brand",
          printf "actual brand %s, expected %s"
            (match actual.brand with None -> "None" | Some b -> "Some "^b)
            (match expected.brand with None -> "None" | Some b -> "Some "^b))
  else if not (Refinement.opt_subtype_eq actual.sink expected.sink) then
    let pp = function
      | None -> "None"
      | Some sp ->
          let s : Refinement.sink_position = sp in
          printf "Some %s[%s]" s.sink_kind s.position
    in
    Some ("sink",
          printf "actual %s, expected %s" (pp actual.sink) (pp expected.sink))
  else if not (Refinement.opt_subtype_eq actual.pattern expected.pattern) then
    Some ("pattern",
          printf "actual %s, expected %s"
            (match actual.pattern with None -> "None" | Some p -> "Some "^p)
            (match expected.pattern with None -> "None" | Some p -> "Some "^p))
  else if not (Refinement.enum_subtype actual.enum expected.enum) then
    Some ("enum", "actual enum is not a subset of expected")
  else if not (Refinement.range_subtype actual.range expected.range) then
    Some ("range", "actual range is not a sub-interval of expected")
  else if not (Refinement.len_subtype actual.len expected.len) then
    Some ("len", "actual length range is not a sub-interval of expected")
  else
    None

let enforce_output_refinement
    ~(expected : Refinement.t) (v : Neo_d.value)
  : (Neo_d.value, bridge_error) result =
  let actual = Neo_d.refinements_of_value v in
  if Refinement.componentwise_subtype ~sub:actual ~sup:expected then
    Ok v
  else
    let component, detail =
      match component_violation_detail ~actual ~expected with
      | Some pair -> pair
      | None ->
          (* componentwise_subtype said NO but every per-component
             check said YES: the only way this triggers is the
             [is_bottom] short-circuit in [componentwise_subtype].
             Surface that explicitly. *)
          ("is_bottom",
           Printf.sprintf
             "actual.is_bottom=%b expected.is_bottom=%b"
             actual.is_bottom expected.is_bottom)
    in
    Error (BR_output_refinement_violation
             { component; detail; actual; expected })

(* §14.3 / §4.3: Lambda_rtool [Refine.t] → substrate [Refinement.t]
   translator.

   λ-RTool carries refinement on types via a six-kind composite
   (Enum/Range/Length/Pattern/Brand/Taint).  The substrate's runtime
   refinement (carried on values) is shape-aligned but has different
   encodings in three places:

   1. Lambda_rtool ranges use endpoints with explicit infinities
      ([NegInf]/[PosInf]).  Substrate ranges are [(int64 * int64)] with
      no infinities; we saturate at [Int64.min_int / Int64.max_int]
      (semantically: "no lower bound"/"no upper bound" become widest-
      possible bounds, which gives the same subtyping behavior for
      [range_subtype]).
   2. Lambda_rtool integer enums ([EnumInt _]) carry [int set] but the
      substrate's [enum] field is [string list option].  We stringify
      via [string_of_int] so the lattice relations still work for
      string-rendered comparisons.  This is loss-tolerant: integer-
      typed values flow through [V_int]'s [range] field at runtime, not
      [enum]; the stringified enum is for completeness when an integer
      enum is declared as the codomain refinement.
   3. Lambda_rtool sink positions are a flat enum; the substrate
      stores [{sink_kind; position}] pairs.  We use [lrt_sink_to_neo_d]
      to keep the mapping in lockstep with the reverse path (which is
      what produces VFragment-derived runtime values), so the expected/
      actual comparison naturally matches.

   Bottom propagation: any bot per-kind component (EnumBot, range with
   lo > hi, PatBot, BrandBot, TaintBot) makes the resulting composite
   [Refinement.t]'s [is_bottom] true, matching [Refine.has_bottom_component]'s
   ex-falso behavior. *)

let int64_of_endpoint_lo : Lambda_rtool.Refine.range_endpoint -> int64 =
  function
  | NegInf     -> Int64.min_int
  | PosInf     -> Int64.max_int
  | Bounded n  -> Int64.of_int n

let int64_of_endpoint_hi : Lambda_rtool.Refine.range_endpoint -> int64 =
  function
  | NegInf     -> Int64.min_int
  | PosInf     -> Int64.max_int
  | Bounded n  -> Int64.of_int n

let int_of_endpoint_lo : Lambda_rtool.Refine.range_endpoint -> int =
  function
  | NegInf     -> min_int
  | PosInf     -> max_int
  | Bounded n  -> n

let int_of_endpoint_hi : Lambda_rtool.Refine.range_endpoint -> int =
  function
  | NegInf     -> min_int
  | PosInf     -> max_int
  | Bounded n  -> n

let refinement_of_lrt (r : Lambda_rtool.Refine.t) : Refinement.t =
  let module L = Lambda_rtool.Refine in
  let bot = ref false in
  let enum_field =
    match r.enum with
    | None -> None
    | Some L.EnumBot ->
        bot := true; Some []
    | Some (L.EnumStr ss) ->
        Some (L.StringSet.elements ss)
    | Some (L.EnumInt is) ->
        Some (List.map string_of_int (L.IntSet.elements is))
  in
  let range_field =
    match r.range with
    | None -> None
    | Some rr when L.is_range_bot rr ->
        bot := true;
        (* Synthesize an empty interval; meet with anything is empty. *)
        Some (1L, 0L)
    | Some rr ->
        Some (int64_of_endpoint_lo rr.lo, int64_of_endpoint_hi rr.hi)
  in
  let len_field =
    match r.length with
    | None -> None
    | Some rr when L.is_range_bot rr ->
        bot := true; Some (1, 0)
    | Some rr ->
        Some (int_of_endpoint_lo rr.lo, int_of_endpoint_hi rr.hi)
  in
  let pattern_field =
    match r.pattern with
    | None -> None
    | Some L.PatBot ->
        bot := true; None
    | Some n -> Some (L.pattern_to_name n)
  in
  let brand_field =
    match r.brand with
    | None -> None
    | Some L.BrandBot ->
        bot := true; None
    | Some (L.Brand s) -> Some s
  in
  let sink_field, lineage_field =
    match r.taint with
    | None ->
        (None, Refinement.TL_irrelevant)
    | Some L.Raw ->
        (None, Refinement.TL_untrusted)
    | Some L.Plaintext ->
        (None, Refinement.TL_irrelevant)
    | Some L.TaintBot ->
        bot := true; (None, Refinement.TL_irrelevant)
    | Some (L.Sink (s, p)) ->
        let sp = lrt_sink_to_neo_d p in
        (* Final positions require [TL_template] at the value level
           (enforced separately by [check_final_sink_lineage]).  Setting
           the expected [taint_lineage] to [TL_template] here is
           cosmetic; [componentwise_subtype] doesn't compare lineage. *)
        let lineage : Refinement.taint_lineage =
          if L.is_final_position p then
            TL_template { template_kind = s; producer_skill = None }
          else TL_irrelevant
        in
        (Some sp, lineage)
  in
  {
    Refinement.brand = brand_field;
    sink = sink_field;
    pattern = pattern_field;
    enum = enum_field;
    range = range_field;
    len = len_field;
    taint_lineage = lineage_field;
    is_bottom = !bot;
  }

(* Peel TArrow / TResult / TLinear layers off a Skill signature to
   reach the value-bearing return type.

   - [TArrow (_, _, t2)] : return is the codomain.
   - [TResult (ok, _)]   : substrate strips the Result wrapper at
     [to_neo_d_value]; the value-side refinement is on [ok].
   - [TLinear t]         : linear types don't cross the substrate
     boundary, but the refinement on [t] is what the value would
     carry if it did.
   - Other forms        : that ty is the codomain. *)
let rec codomain_ty (ty : Lambda_rtool.Syntax.ty) : Lambda_rtool.Syntax.ty =
  match ty with
  | TArrow (_, _, t2) -> codomain_ty t2
  | TResult (ok, _)   -> codomain_ty ok
  | TLinear t         -> codomain_ty t
  | _ -> ty

(* Output refinement extracted from a Skill signature's codomain.
   Returns [Refinement.top] when the codomain has no refinement
   annotation (= no constraint, production-neutral). *)
let output_refinement_of_sig (ty : Lambda_rtool.Syntax.ty) : Refinement.t =
  match codomain_ty ty with
  | TRefined (_, r) -> refinement_of_lrt r
  | _ -> Refinement.top
