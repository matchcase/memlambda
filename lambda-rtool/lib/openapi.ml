(** OpenAPI 3.x → λ-RTool translator (SPEC §7.2). *)

type warning = {
  path : string;
  message : string;
}

type sink_stub = {
  tool_name : string;
  parameter_path : string;
  reason : string;
}

type translated = {
  source : string;
  warnings : warning list;
  sink_stubs : sink_stub list;
}

(* === Translation state ===
   Accumulated as we walk the spec. Functions return [(value, state)]
   pairs so warnings/stubs flow through without threading globals. *)

type state = {
  warnings : warning list;
  sink_stubs : sink_stub list;
}

let empty_state = { warnings = []; sink_stubs = [] }

let push_warning st path message =
  { st with warnings = { path; message } :: st.warnings }

let push_sink_stub st tool_name parameter_path reason =
  { st with sink_stubs = { tool_name; parameter_path; reason } :: st.sink_stubs }

(* === JSON helpers === *)

let assoc_opt key = function
  | `Assoc fields -> List.assoc_opt key fields
  | _ -> None

let as_string = function `String s -> Some s | _ -> None
let as_int = function `Int n -> Some n | _ -> None

let bind_opt o f = match o with None -> None | Some x -> f x

(* === Pattern library: regex string → named pattern ===
   The named library is the SPEC §4.2.4 anti-chain. We map common
   OpenAPI [pattern:] regexes (Stripe / GitHub / Slack etc.) to the
   nearest named entry. Unmatched patterns warn and fall through to
   unrefined String. *)

let normalize_regex s =
  (* Strip leading [^] and trailing [$] anchors and surrounding whitespace
     for matching purposes. Most OpenAPI patterns are anchor-only-or-not
     variants; the underlying intent is the same. *)
  let s = String.trim s in
  let s =
    if String.length s > 0 && s.[0] = '^'
    then String.sub s 1 (String.length s - 1)
    else s
  in
  let s =
    let n = String.length s in
    if n > 0 && s.[n - 1] = '$' then String.sub s 0 (n - 1)
    else s
  in
  s

(* Curated set of common patterns. Each entry: (canonical-form -> name).
   Matched literally after [normalize_regex]. The library is intentionally
   small; adding entries is the deployer's job once a pattern recurs. *)
let pattern_lookup_table = [
  (* UUID v4 (canonical Stripe / FHIR form). *)
  "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", "UUID";
  "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", "UUID";
  (* ISO 8601 date-time (RFC 3339 form). *)
  "\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d+)?(Z|[+-]\\d{2}:\\d{2})", "ISO8601";
  (* Email (very loose: most APIs use a trivial form). *)
  "[^@\\s]+@[^@\\s]+\\.[^@\\s]+", "Email";
  "[^@]+@[^@]+", "Email";
  (* URL. *)
  "https?://[^\\s]+", "URL";
  (* Slug. *)
  "[a-z0-9]+(?:-[a-z0-9]+)*", "Slug";
  (* Identifier. *)
  "[A-Za-z_][A-Za-z0-9_]*", "Identifier";
  (* Hex string. *)
  "[0-9a-fA-F]+", "Hex";
  (* Base64 (standard alphabet). *)
  "[A-Za-z0-9+/]+=*", "Base64";
  (* Country / currency codes. *)
  "[A-Z]{2}", "CountryCode";
  "[A-Z]{3}", "CurrencyCode";
]

let lookup_pattern regex =
  let canonical = normalize_regex regex in
  List.assoc_opt canonical pattern_lookup_table

(* === λ-RTool reserved keywords (lib/lexer.mll keyword_table) ===
   Identifier slots in the surface grammar (tool names, record field
   names, parameter names) accept IDENT only; a reserved keyword used
   as an identifier would lex as the keyword token and produce a parse
   error. The translator must reject or escape such names. *)

let reserved_keywords = [
  "let"; "in"; "fn"; "tool"; "exec"; "match"; "Ok"; "Err";
  "map"; "filter"; "fold"; "traverse"; "use"; "if"; "then"; "else";
  "true"; "false"; "Unit"; "Bool"; "Int"; "String"; "List"; "Result";
  "Linear"; "Pure"; "Read"; "Write"; "Network"; "len"; "length"; "pat";
  "brand"; "coercion"; "sanitizer"; "trusted"; "trusted_source";
  "from"; "env"; "file"; "via"; "sink"; "raw"; "plaintext";
  "Fragment"; "SqlFragment"; "sql_lit_frag"; "sql_ident_frag";
  "sql_keyword_frag"; "sql_numlit_frag"; "sql_like_frag";
  "template_sql"; "dangerously_assert_sink";
]

let is_valid_ident s =
  String.length s > 0
  && not (List.mem s reserved_keywords)
  && (let c = s.[0] in
      (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_')
  && String.for_all (fun c ->
       (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
       || (c >= '0' && c <= '9') || c = '_') s

(* Why is [s] not a valid λ-RTool identifier? Distinguishes between the
   two failure modes (reserved keyword vs invalid characters) so warning
   text isn't conflated. Returns [None] for valid names. *)
let ident_rejection_reason s =
  if String.length s = 0 then Some "empty name"
  else if List.mem s reserved_keywords then
    Some (Printf.sprintf "%S is a reserved keyword in λ-RTool" s)
  else
    let bad_first =
      let c = s.[0] in
      not ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_')
    in
    if bad_first then
      Some (Printf.sprintf "%S does not start with a letter or underscore" s)
    else
      let bad_char = String.exists (fun c ->
        not ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
             || (c >= '0' && c <= '9') || c = '_')) s
      in
      if bad_char then
        Some (Printf.sprintf "%S contains characters outside [A-Za-z0-9_]" s)
      else None

(* === HTTP method → effect set === *)

let method_to_effect = function
  | "get" | "head" | "options" -> "Read, Network"
  | "post" | "put" | "patch" | "delete" -> "Write, Network"
  | _ -> "Read, Network"

(* === Schema → λ-RTool type ===
   Returns [(type_string, state)] where [type_string] is surface-syntax
   ready for splicing into a tool declaration. The [for_input] flag
   gates sink-stub emission: only String parameters in an INPUT
   position need [<sink=S>]/[<raw>]/[<plaintext>] annotation, since
   that's where untrusted data enters the program. Output strings
   (response fields) are produced by tools and don't take taint. *)

let rec schema_to_ty ~for_input path tool_name st
    (schema : Yojson.Basic.t) : string * state =
  (* SPEC §7.2: nullable/oneOf/anyOf/$ref are not directly representable in
     λ-RTool's type lattice. Warn explicitly so the deployer knows what
     was lost rather than silently falling through to Unit. *)
  let st =
    match assoc_opt "nullable" schema with
    | Some (`Bool true) ->
      push_warning st path
        "schema is nullable: true; λ-RTool has no nullable types; \
         consider Result<T, ...> or a sentinel value at the deployer \
         boundary; emitting non-nullable type"
    | _ -> st
  in
  match assoc_opt "type" schema with
  | Some (`String "string") -> string_schema ~for_input path tool_name st schema
  | Some (`String "integer") -> integer_schema path st schema
  | Some (`String "number") -> integer_schema path st schema  (* approximate *)
  | Some (`String "boolean") -> ("Bool", st)
  | Some (`String "array") -> array_schema ~for_input path tool_name st schema
  | Some (`String "object") -> object_schema ~for_input path tool_name st schema
  | Some (`String t) ->
    let st = push_warning st path
      (Printf.sprintf "unsupported schema type %S; falling through to Unit" t)
    in ("Unit", st)
  | _ ->
    (* Distinguish between $ref / oneOf / anyOf / allOf / no-type so the
       deployer can target the right fix. *)
    let composer =
      List.find_opt (fun k -> assoc_opt k schema <> None)
        ["$ref"; "oneOf"; "anyOf"; "allOf"]
    in
    let st = match composer with
      | Some "$ref" ->
        push_warning st path
          "schema uses $ref: translator does not resolve external \
           references in v1; falling through to Unit"
      | Some "oneOf" ->
        push_warning st path
          "schema uses oneOf: λ-RTool has no sum types beyond Result; \
           falling through to Unit (consider hand-writing a Result-shaped \
           wrapper with a Brand discriminator)"
      | Some "anyOf" ->
        push_warning st path
          "schema uses anyOf: λ-RTool has no union types; \
           falling through to Unit (consider hand-writing a Result-shaped \
           wrapper or picking the most permissive arm)"
      | Some "allOf" ->
        push_warning st path
          "schema uses allOf: translator does not flatten composed \
           schemas in v1; falling through to Unit (manually merge the \
           field sets)"
      | Some _ | None ->
        push_warning st path
          "schema lacks 'type'; falling through to Unit"
    in ("Unit", st)

and string_schema ~for_input path tool_name st schema =
  let enum_opt = assoc_opt "enum" schema in
  let pattern_opt = bind_opt (assoc_opt "pattern" schema) as_string in
  let min_len = bind_opt (assoc_opt "minLength" schema) as_int in
  let max_len = bind_opt (assoc_opt "maxLength" schema) as_int in
  let st =
    if for_input then
      push_sink_stub st tool_name path
        "String parameter lacks <sink=S>/<raw>/<plaintext> annotation"
    else st
  in
  match enum_opt with
  | Some (`List members) ->
    let lits =
      List.filter_map (function `String s -> Some (Printf.sprintf "%S" s) | _ -> None)
        members
    in
    if lits = [] then ("String", st)
    else
      (Printf.sprintf "String<{%s}>" (String.concat ", " lits), st)
  | _ ->
    (* Surface-syntax (parser.mly:619/613): String accepts a single
       refinement form per occurrence; either [String<len R>] or
       [String<pat=NAME>], not a combined [String<len R, pat=NAME>].
       When both apply we prefer Pattern (typically more specific; e.g.
       UUID's pattern subsumes its length) and warn about the lost
       length. Brand syntax [String<:NAME>] is reserved for brand decls,
       not patterns; patterns must use [pat=NAME]. *)
    let length_part = match min_len, max_len with
      | Some lo, Some hi -> Some (Printf.sprintf "len %d..%d" lo hi)
      | Some lo, None -> Some (Printf.sprintf "len %d.." lo)
      | None, Some hi -> Some (Printf.sprintf "len ..%d" hi)
      | None, None -> None
    in
    let pattern_part, st = match pattern_opt with
      | None -> None, st
      | Some regex ->
        match lookup_pattern regex with
        | Some name -> Some (Printf.sprintf "pat=%s" name), st
        | None ->
          let st = push_warning st path
            (Printf.sprintf "pattern %S not in named library; falling through \
                             to unrefined String" regex)
          in None, st
    in
    let chosen, st = match pattern_part, length_part with
      | Some p, Some _ ->
        let st = push_warning st path
          "both pattern and minLength/maxLength present; emitting pattern \
           only (λ-RTool surface syntax does not combine refinements)"
        in Some p, st
      | Some p, None -> Some p, st
      | None, Some l -> Some l, st
      | None, None -> None, st
    in
    match chosen with
    | None -> ("String", st)
    | Some r -> (Printf.sprintf "String<%s>" r, st)

and integer_schema path st schema =
  let lo = bind_opt (assoc_opt "minimum" schema) as_int in
  let hi = bind_opt (assoc_opt "maximum" schema) as_int in
  let _ = path in
  (* Surface-syntax range forms (parser.mly:667-673):
     [Int<lo..hi>], [Int<lo..>] (lower only), [Int<..hi>] (upper only).
     There is no [max]/[min] keyword. *)
  match lo, hi with
  | Some l, Some h -> (Printf.sprintf "Int<%d..%d>" l h, st)
  | Some l, None -> (Printf.sprintf "Int<%d..>" l, st)
  | None, Some h -> (Printf.sprintf "Int<..%d>" h, st)
  | None, None -> ("Int", st)

and array_schema ~for_input path tool_name st schema =
  let items = match assoc_opt "items" schema with
    | Some s -> s
    | None -> `Assoc []
  in
  let elem_path = path ^ "/items" in
  let elem_ty, st = schema_to_ty ~for_input elem_path tool_name st items in
  let lo = bind_opt (assoc_opt "minItems" schema) as_int in
  let hi = bind_opt (assoc_opt "maxItems" schema) as_int in
  (* Surface-syntax (parser.mly:631 vs 542):
     - Unrefined: [List T] (no angle brackets, atom_ty in element).
     - Length-refined: [List<len R, T>].
     The earlier [List<T>] form was invalid grammar. *)
  match lo, hi with
  | Some l, Some h ->
    (Printf.sprintf "List<len %d..%d, %s>" l h elem_ty, st)
  | Some l, None ->
    (Printf.sprintf "List<len %d.., %s>" l elem_ty, st)
  | None, Some h ->
    (Printf.sprintf "List<len ..%d, %s>" h elem_ty, st)
  | None, None ->
    (* Unrefined element types must be [atom_ty]; if [elem_ty] is itself a
       refined / parenthesized form we wrap it to make it a single token. *)
    let needs_paren =
      String.contains elem_ty ' ' || String.contains elem_ty '<' in
    let wrapped = if needs_paren then "(" ^ elem_ty ^ ")" else elem_ty in
    (Printf.sprintf "List %s" wrapped, st)

and object_schema ~for_input path tool_name st schema =
  let props = match assoc_opt "properties" schema with
    | Some (`Assoc fields) -> fields
    | _ -> []
  in
  (* OpenAPI 3.x: [required] is an array of property names that must be
     present. λ-RTool row types treat every declared field as required;
     we have no [optional T] type. If the spec marks any property as
     optional (i.e. is in [properties] but not in [required]), warn so
     the deployer knows the optional shape was lost. *)
  let required_set =
    match assoc_opt "required" schema with
    | Some (`List items) ->
      List.filter_map (function `String s -> Some s | _ -> None) items
    | _ -> []
  in
  let st =
    if required_set = [] then st
    else
      let optional_props = List.filter (fun (n, _) ->
        not (List.mem n required_set)) props in
      if optional_props = [] then st
      else
        push_warning st path
          (Printf.sprintf "schema has 'required' array; %d property/ies \
                           (%s) are optional but λ-RTool row types treat \
                           every field as required; emitted as required"
             (List.length optional_props)
             (String.concat ", "
                (List.map (fun (n, _) -> Printf.sprintf "%S" n)
                   optional_props)))
  in
  if props = [] then ("Unit", st)
  else
    let field_strs, st =
      List.fold_left (fun (acc, st) (name, sub) ->
        let sub_path = path ^ "/properties/" ^ name in
        if not (is_valid_ident name) then
          let reason = match ident_rejection_reason name with
            | Some r -> r
            | None -> "(unknown)"
          in
          let st = push_warning st sub_path
            (Printf.sprintf "field name not a valid λ-RTool \
                             identifier (%s); dropping field" reason)
          in (acc, st)
        else
          let ty, st = schema_to_ty ~for_input sub_path tool_name st sub in
          ((Printf.sprintf "%s: %s" name ty) :: acc, st))
        ([], st) props
    in
    (Printf.sprintf "{%s}" (String.concat ", " (List.rev field_strs)), st)

(* === Operation → tool declaration === *)

let collect_parameters path st parameters =
  (* OpenAPI parameters are a list of {name, in, schema, required}.
     We synthesize a record type from non-body parameters. Body
     parameters (in: body) are 2.0 only; 3.x uses [requestBody].

     Per SPEC §7.2 we only model parameters whose values are part of
     the data contract the LLM controls; that is, [in: path] and
     [in: query]. Header and cookie parameters are infrastructure
     concerns the deployer manages out-of-band (auth tokens, session
     IDs, content-type negotiation); inlining them into the tool input
     would force the LLM to reason about transport-layer state that
     isn't safety-typeable. We warn and drop them. *)
  match parameters with
  | None -> ("", st, [])
  | Some (`List ps) ->
    let entries, st =
      List.fold_left (fun (acc, st) p ->
        let name_opt = bind_opt (assoc_opt "name" p) as_string in
        let schema_opt = assoc_opt "schema" p in
        let in_opt = bind_opt (assoc_opt "in" p) as_string in
        match name_opt, schema_opt with
        | Some name, Some schema ->
          (match in_opt with
           | Some ("header" | "cookie") ->
             let st = push_warning st
               (path ^ "/parameters/" ^ name)
               (Printf.sprintf "%s parameter %S dropped: deployer manages \
                                transport-layer values out-of-band"
                  (Option.value in_opt ~default:"<unspecified>") name)
             in (acc, st)
           | Some _ | None ->
             ((name, schema) :: acc, st))
        | _ -> (acc, st))
        ([], st) ps
    in
    let entries = List.rev entries in
    if entries = [] then ("", st, [])
    else
      let dummy_tool = "<unnamed>" in
      let fields, st =
        List.fold_left (fun (acc, st) (name, schema) ->
          let p = path ^ "/parameters/" ^ name in
          if not (is_valid_ident name) then
            let reason = match ident_rejection_reason name with
              | Some r -> r
              | None -> "(unknown)"
            in
            let st = push_warning st p
              (Printf.sprintf "parameter name not a valid λ-RTool \
                               identifier (%s); dropping parameter" reason)
            in (acc, st)
          else
            let ty, st = schema_to_ty ~for_input:true p dummy_tool st schema in
            ((Printf.sprintf "%s: %s" name ty) :: acc, st))
          ([], st) entries
      in
      if fields = [] then ("", st, entries)
      else
        let rec_ty = Printf.sprintf "{%s}" (String.concat ", " (List.rev fields)) in
        (rec_ty, st, entries)
  | Some _ -> ("", st, [])

let extract_request_body path st op =
  match assoc_opt "requestBody" op with
  | None -> (None, st)
  | Some rb ->
    match assoc_opt "content" rb with
    | Some (`Assoc contents) ->
      (match List.assoc_opt "application/json" contents with
       | Some json_content ->
         (match assoc_opt "schema" json_content with
          | Some schema ->
            let dummy_tool = "<unnamed>" in
            let ty, st = schema_to_ty ~for_input:true
              (path ^ "/requestBody") dummy_tool st schema
            in (Some ty, st)
          | None -> (None, st))
       | None ->
         let st = push_warning st path
           "requestBody.content has no application/json entry; skipping"
         in (None, st))
    | _ -> (None, st)

let extract_response path st op =
  match assoc_opt "responses" op with
  | None -> (None, st)
  | Some (`Assoc codes) ->
    (* Find the first 2xx response. *)
    let twoxx = List.filter (fun (code, _) ->
      String.length code = 3 && code.[0] = '2')
      codes
    in
    (match twoxx with
     | (code, resp) :: _ ->
       (match assoc_opt "content" resp with
        | Some (`Assoc contents) ->
          (match List.assoc_opt "application/json" contents with
           | Some json_content ->
             (match assoc_opt "schema" json_content with
              | Some schema ->
                let dummy_tool = "<unnamed>" in
                let ty, st = schema_to_ty ~for_input:false
                  (path ^ "/responses/" ^ code) dummy_tool st schema
                in (Some ty, st)
              | None -> (None, st))
           | None -> (None, st))
        | _ -> (Some "Unit", st))
     | [] -> (None, st))
  | Some _ -> (None, st)

let extract_error_codes op =
  (* Collect non-2xx response codes for the error enum. *)
  match assoc_opt "responses" op with
  | Some (`Assoc codes) ->
    List.filter_map (fun (code, _) ->
      if String.length code = 3 && code.[0] <> '2' then Some code
      else None)
      codes
  | _ -> []

let make_error_enum codes =
  if codes = [] then "String"  (* fallback *)
  else
    let lits = List.map (Printf.sprintf "%S") codes in
    Printf.sprintf "String<{%s}>" (String.concat ", " lits)

let translate_operation ~http_path path http_method st op =
  let op_id = match assoc_opt "operationId" op with
    | Some (`String s) -> Some s
    | _ -> None
  in
  match op_id with
  | None ->
    let st = push_warning st path
      (Printf.sprintf "%s lacks operationId; skipping operation" http_method)
    in (None, st)
  | Some name when not (is_valid_ident name) ->
    let reason = match ident_rejection_reason name with
      | Some r -> r
      | None -> "(unknown)"
    in
    let st = push_warning st path
      (Printf.sprintf "operationId not a valid λ-RTool identifier (%s); \
                       skipping operation" reason)
    in (None, st)
  | Some name ->
    let parameters = assoc_opt "parameters" op in
    let param_record, st, _ = collect_parameters path st parameters in
    let body_ty, st = extract_request_body path st op in
    let response_ty, st = extract_response path st op in
    let error_codes = extract_error_codes op in
    (* Combine path/query parameters with request body into the input
       record. If both present, we union the fields; if only one, use
       it directly; if neither, use Unit. *)
    let is_record_form s =
      let n = String.length s in
      n >= 2 && s.[0] = '{' && s.[n-1] = '}'
    in
    let strip_braces s = String.sub s 1 (String.length s - 2) in
    (* Pick a body-field name that doesn't collide with any existing
       parameter name. The row-type system silently accepts duplicate
       field names (RExtend chains coalesce to the first), so a naive
       [body:] would silently overwrite a parameter named [body]. We
       scan the record source for [, name:] / [{name:] tokens (cheap
       prefix match; the param_record is well-formed surface syntax). *)
    let record_has_field rec_ty fname =
      let needle1 = "{" ^ fname ^ ":" in
      let needle2 = ", " ^ fname ^ ":" in
      let contains s sub =
        let sl = String.length sub and tl = String.length s in
        let rec loop i =
          if i + sl > tl then false
          else if String.sub s i sl = sub then true
          else loop (i + 1)
        in loop 0
      in
      contains rec_ty needle1 || contains rec_ty needle2
    in
    let pick_body_name rec_ty =
      let candidates = ["body"; "_body"; "_request_body"; "_request_body_2"] in
      try List.find (fun n -> not (record_has_field rec_ty n)) candidates
      with Not_found -> "_request_body_x"
    in
    (* Merge parameters and request body into a single input record.
       OpenAPI request bodies can be records (typical), arrays, or
       scalars; only record bodies can be flat-merged with the
       parameter fields. Non-record bodies go under a synthetic field
       whose name is collision-checked against the parameters. *)
    let input_ty = match param_record, body_ty with
      | "", None -> "Unit"
      | "", Some body -> body
      | rec_ty, None -> rec_ty
      | rec_ty, Some body when is_record_form rec_ty && is_record_form body ->
        Printf.sprintf "{%s, %s}" (strip_braces rec_ty) (strip_braces body)
      | rec_ty, Some body when is_record_form rec_ty ->
        let body_name = pick_body_name rec_ty in
        Printf.sprintf "{%s, %s: %s}" (strip_braces rec_ty) body_name body
      | rec_ty, Some body ->
        Printf.sprintf "{params: %s, body: %s}" rec_ty body
    in
    let output_ty = match response_ty with
      | Some t -> t
      | None -> "Unit"
    in
    let error_ty = make_error_enum error_codes in
    let eff = method_to_effect http_method in
    (* Re-tag sink stubs with the actual tool name. *)
    let st =
      let renamed = List.map (fun (s : sink_stub) ->
        if s.tool_name = "<unnamed>"
        then { s with tool_name = name }
        else s)
        st.sink_stubs
      in { st with sink_stubs = renamed }
    in
    (* Source-comment header for each tool; preserves the HTTP
       method/path so the deployer can wire the tool to its endpoint
       without re-reading the OpenAPI doc. SPEC §7.2 P1: previously
       the path/method were dropped after dispatch. *)
    let decl =
      Printf.sprintf "// %s %s\ntool %s:\n  %s\n  -{%s}->\n  Result<%s, %s>;"
        (String.uppercase_ascii http_method) http_path
        name input_ty eff output_ty error_ty
    in
    (Some decl, st)

(* === Walk the spec === *)

let translate (spec : Yojson.Basic.t) : (translated, string) result =
  match assoc_opt "paths" spec with
  | None -> Error "OpenAPI document has no 'paths' object"
  | Some (`Assoc paths) ->
    let st = empty_state in
    let methods = ["get"; "post"; "put"; "patch"; "delete"; "head"; "options"] in
    let decls, st =
      List.fold_left (fun (decl_acc, st) (path_str, path_item) ->
        List.fold_left (fun (decl_acc, st) m ->
          match assoc_opt m path_item with
          | Some op ->
            let p = "paths." ^ path_str ^ "." ^ m in
            let decl, st = translate_operation ~http_path:path_str p m st op in
            (match decl with
             | Some d -> (d :: decl_acc, st)
             | None -> (decl_acc, st))
          | None -> (decl_acc, st))
          (decl_acc, st) methods)
        ([], st) paths
    in
    let header = "// Generated from OpenAPI spec by lambda_rtool import-openapi.\n\
                  // Review tool declarations and add brand/sink annotations\n\
                  // to String parameters before deployment.\n" in
    let body = String.concat "\n\n" (List.rev decls) in
    (* The λ-RTool grammar requires a body term after tool declarations.
       We emit a [0] placeholder and a comment instructing the user to
       replace it with their application body. The deployer either
       splices these declarations into an existing program (deleting the
       placeholder) or fills in the body in-place. *)
    let stub_body = "\n// === Replace [0] below with your application body ===\n0\n" in
    let source =
      if body = "" then header ^ stub_body
      else header ^ "\n" ^ body ^ stub_body
    in
    Ok {
      source;
      warnings = List.rev st.warnings;
      sink_stubs = List.rev st.sink_stubs;
    }
  | Some _ -> Error "'paths' is not a JSON object"
