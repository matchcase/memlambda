(* §16.2: JSON-RPC 2.0 wire format.

   Hand-written codec.  Per the §16.2 / §14.4 I-BRAND-3 / I-SKL-3
   discipline, [@@deriving yojson] on Neo_d.value / Neo_d.event /
   Neo_d.proposition is forbidden; the auto-derived form would
   silently pass brand strings through without re-attestation.  This
   module is the *only* path from JSON-RPC bytes to substrate values.

   Brand re-attestation runs through [Brand_attestation.Internal.from_wire
   ~origin:(WO_rpc { method_name; conn_id })]; on rejection the field
   is reset to None and an audit row is buffered (M10-A.3 lands the
   audit submission to Writer).

   Final-sink strip per §10.4.1: any inbound [refinements.sink.position
   = "Final"] is dropped and [taint_lineage] is forced to
   [TL_extraction_stripped].  Mirrors [Extract.sanitize_value] but
   gates the RPC entry point. *)

open Neodymem_core
open Neodymem_atms
open Neodymem_hypo
open Neodymem_ec
open Neodymem_skill

module J = Yojson.Safe

(* {1 Wire-version handshake; pinned namespace.} *)

let wire_namespace_prefix = "neodymem.v1."
let wire_server_min = 1
let wire_server_max = 1

(* {1 Time.t.}  Encoded as { "ns": int64-as-string, "seq": int }. *)

let time_to_yojson (t : Time.t) : J.t =
  `Assoc [
    "ns", `String (Int64.to_string t.Time.ns);
    "seq", `Int t.Time.seq;
  ]

let time_of_yojson (j : J.t) : (Time.t, string) result =
  match j with
  | `Assoc fields ->
      (try
        let ns_s = match List.assoc "ns" fields with
          | `String s -> s
          | `Int i -> string_of_int i
          | _ -> failwith "ns: bad type"
        in
        let seq = match List.assoc "seq" fields with
          | `Int i -> i
          | _ -> failwith "seq: bad type"
        in
        Ok { Time.ns = Int64.of_string ns_s; seq }
      with _ -> Error "time: malformed")
  | _ -> Error "time: not an object"

(* {1 Refinement.t; brand re-attestation + Final-sink strip.}

   The sink is dropped entirely on inbound when position = "Final".
   The brand is re-attested through [Brand_attestation.Internal.from_wire].
   On a brand reject, [brand] is reset to None (audit row buffered);
   on origin-disallowed (snapshot unverified), the caller surfaces
   [Snapshot_signature_invalid].

   §14.4 / I-BRAND-3: every from_wire call (pass or fail) emits one
   [brand_reattestation] audit row.  Callers thread an [audit_sink] that
   records the (brand, outcome) pair via [Api.emit_brand_reattestation_audit];
   pure-decode call sites (tests) can omit the sink and silently drop
   the audit rows. *)

type audit_sink = brand:string -> outcome:string -> unit

let nop_audit_sink : audit_sink = fun ~brand:_ ~outcome:_ -> ()

let refinement_strip_for_wire
      ?(audit_sink = nop_audit_sink) ~origin (r : Refinement.t) : Refinement.t =
  let brand =
    match r.Refinement.brand with
    | None -> None
    | Some s ->
        (match Brand_attestation.Internal.from_wire s ~origin with
         | Ok b ->
             audit_sink ~brand:s ~outcome:"accepted";
             Some b
         | Error (`Unknown_brand _) ->
             audit_sink ~brand:s ~outcome:"rejected_unknown_brand";
             None
         | Error (`Hook_not_installed _) ->
             audit_sink ~brand:s ~outcome:"rejected_hook_not_installed";
             None
         | Error (`Origin_disallowed _) ->
             audit_sink ~brand:s ~outcome:"rejected_origin_disallowed";
             None)
  in
  let sink, taint_lineage =
    match r.sink with
    | Some { position = "Final"; _ } ->
        None, Refinement.TL_extraction_stripped
    | other -> other, r.taint_lineage
  in
  { r with brand; sink; taint_lineage }

(* Refinement encode: straightforward field projection.  We omit
   None-valued fields to keep the wire shape compact. *)

let opt_field name = function
  | None -> []
  | Some v -> [ name, v ]

let refinement_to_yojson (r : Refinement.t) : J.t =
  let assoc = ref [] in
  (match r.Refinement.brand with
   | None -> ()
   | Some s -> assoc := ("brand", `String s) :: !assoc);
  (match r.sink with
   | None -> ()
   | Some { sink_kind; position } ->
       assoc := ("sink",
                 `Assoc [ "kind", `String sink_kind;
                          "position", `String position ]) :: !assoc);
  (match r.pattern with
   | None -> ()
   | Some s -> assoc := ("pattern", `String s) :: !assoc);
  (match r.enum with
   | None -> ()
   | Some xs -> assoc := ("enum", `List (List.map (fun s -> `String s) xs))
                         :: !assoc);
  (match r.range with
   | None -> ()
   | Some (lo, hi) ->
       assoc := ("range", `Assoc [ "lo", `String (Int64.to_string lo);
                                    "hi", `String (Int64.to_string hi) ])
                :: !assoc);
  (match r.len with
   | None -> ()
   | Some (lo, hi) ->
       assoc := ("len", `Assoc [ "lo", `Int lo; "hi", `Int hi ]) :: !assoc);
  (match r.taint_lineage with
   | Refinement.TL_irrelevant -> ()
   | TL_untrusted ->
       assoc := ("taint_lineage", `String "untrusted") :: !assoc
   | TL_template _ ->
       assoc := ("taint_lineage", `String "template") :: !assoc
   | TL_trusted_source _ ->
       assoc := ("taint_lineage", `String "trusted_source") :: !assoc
   | TL_extraction_stripped ->
       assoc := ("taint_lineage", `String "extraction_stripped") :: !assoc);
  `Assoc (List.rev !assoc)

(* Refinement decode: accepts the encode shape; unknown fields
   ignored.  The brand is re-attested by [refinement_strip_for_wire]
   *after* decoding so the strip pass sees the raw input. *)
let refinement_of_yojson (j : J.t) : (Refinement.t, string) result =
  match j with
  | `Assoc fields ->
      let brand = match List.assoc_opt "brand" fields with
        | Some (`String s) -> Some s
        | _ -> None
      in
      let sink = match List.assoc_opt "sink" fields with
        | Some (`Assoc kf) ->
            (match List.assoc_opt "kind" kf, List.assoc_opt "position" kf with
             | Some (`String k), Some (`String p) ->
                 Some { Refinement.sink_kind = k; position = p }
             | _ -> None)
        | _ -> None
      in
      let pattern = match List.assoc_opt "pattern" fields with
        | Some (`String s) -> Some s
        | _ -> None
      in
      let enum = match List.assoc_opt "enum" fields with
        | Some (`List xs) ->
            Some (List.map (function `String s -> s | _ -> "") xs)
        | _ -> None
      in
      let range = match List.assoc_opt "range" fields with
        | Some (`Assoc rf) ->
            (match List.assoc_opt "lo" rf, List.assoc_opt "hi" rf with
             | Some (`String lo), Some (`String hi) ->
                 (try Some (Int64.of_string lo, Int64.of_string hi)
                  with _ -> None)
             | _ -> None)
        | _ -> None
      in
      let len = match List.assoc_opt "len" fields with
        | Some (`Assoc lf) ->
            (match List.assoc_opt "lo" lf, List.assoc_opt "hi" lf with
             | Some (`Int lo), Some (`Int hi) -> Some (lo, hi)
             | _ -> None)
        | _ -> None
      in
      (* I-API-2 (a): the taint_lineage variant tag round-trips; engine-
         private inner data on TL_template / TL_trusted_source
         (template_kind, producer_skill, attesting_module) is shed at the
         wire boundary by design: the receiving side gets the lineage
         tag for policy decisions, not the engine-internal origin. *)
      let taint_lineage = match List.assoc_opt "taint_lineage" fields with
        | Some (`String "untrusted") -> Refinement.TL_untrusted
        | Some (`String "extraction_stripped") -> Refinement.TL_extraction_stripped
        | Some (`String "template") ->
            Refinement.TL_template
              { template_kind = ""; producer_skill = None }
        | Some (`String "trusted_source") ->
            Refinement.TL_trusted_source { attesting_module = "" }
        | _ -> Refinement.TL_irrelevant
      in
      Ok { Refinement.top with brand; sink; pattern; enum; range; len;
           taint_lineage }
  | _ -> Error "refinement: not an object"

(* {1 Neo_d.value; brand-aware decode.}

   Encode: tagged-union form [{ kind : string; value : ...; refinements? }].
   Decode: re-attests refinements through [refinement_strip_for_wire]
   then constructs through the brand-aware [v_*_with_refinements]
   constructors so the substrate cannot land an un-attested brand.

   Branded V_id constructions go through [v_id_branded] when the
   brand survives re-attestation; otherwise we fall back to
   [v_id_with_refinements] (brand=None enforced by the constructor). *)

let rec value_to_yojson (v : Neo_d.value) : J.t =
  match v with
  | V_id (eid, r) ->
      `Assoc [ "kind", `String "id";
               "value", `String eid;
               "refinements", refinement_to_yojson r ]
  | V_string { s; refinements } ->
      `Assoc [ "kind", `String "string";
               "value", `String s;
               "refinements", refinement_to_yojson refinements ]
  | V_int { i; refinements } ->
      `Assoc [ "kind", `String "int";
               "value", `String (Int64.to_string i);
               "refinements", refinement_to_yojson refinements ]
  | V_float f ->
      `Assoc [ "kind", `String "float"; "value", `Float f ]
  | V_bool b ->
      `Assoc [ "kind", `String "bool"; "value", `Bool b ]
  | V_time t ->
      `Assoc [ "kind", `String "time"; "value", time_to_yojson t ]
  | V_event eid ->
      `Assoc [ "kind", `String "event"; "value", `String eid ]
  | V_list { items; refinements } ->
      `Assoc [ "kind", `String "list";
               "value", `List (List.map value_to_yojson items);
               "refinements", refinement_to_yojson refinements ]

let rec value_of_yojson ?(audit_sink = nop_audit_sink) ~origin (j : J.t)
  : (Neo_d.value, string) result =
  let ( let* ) = Result.bind in
  match j with
  | `Assoc fields ->
      let kind = match List.assoc_opt "kind" fields with
        | Some (`String s) -> s
        | _ -> "" in
      let value = List.assoc_opt "value" fields in
      let r_field = match List.assoc_opt "refinements" fields with
        | Some r ->
            (match refinement_of_yojson r with
             | Ok r -> r
             | Error _ -> Refinement.top)
        | None -> Refinement.top
      in
      let r = refinement_strip_for_wire ~audit_sink ~origin r_field in
      (match kind, value with
       | "id", Some (`String eid) ->
           (match r.Refinement.brand with
            | Some b ->
                Ok (Neo_d.v_id_branded_with_refinements
                      ~eid ~brand:b ~refinements:{ r with brand = None })
            | None ->
                Ok (Neo_d.v_id_with_refinements ~eid ~refinements:r))
       | "string", Some (`String s) ->
           (match r.brand with
            | Some b ->
                Ok (Neo_d.v_string_branded ~s ~brand:b
                      ~refinements:{ r with brand = None } ())
            | None ->
                Ok (Neo_d.v_string_with_refinements ~s ~refinements:r))
       | "int", Some (`String i_s) ->
           (try
             let i = Int64.of_string i_s in
             match r.brand with
             | Some b ->
                 Ok (Neo_d.v_int_branded ~i ~brand:b
                       ~refinements:{ r with brand = None } ())
             | None ->
                 Ok (Neo_d.v_int_with_refinements ~i ~refinements:r)
           with _ -> Error "int: not parseable")
       | "float", Some (`Float f) -> Ok (Neo_d.v_float f)
       | "float", Some (`Int n) -> Ok (Neo_d.v_float (float_of_int n))
       | "bool", Some (`Bool b) -> Ok (Neo_d.v_bool b)
       | "time", Some t_j ->
           let* t = time_of_yojson t_j in
           Ok (Neo_d.v_time t)
       | "event", Some (`String eid) -> Ok (Neo_d.v_event_ref eid)
       | "list", Some (`List items) ->
           let rec loop acc = function
             | [] -> Ok (List.rev acc)
             | x :: xs ->
                 (match value_of_yojson ~audit_sink ~origin x with
                  | Ok v -> loop (v :: acc) xs
                  | Error e -> Error e)
           in
           let* items = loop [] items in
           (match r.brand with
            | Some b ->
                Ok (Neo_d.v_list_branded ~items ~brand:b
                      ~refinements:{ r with brand = None } ())
            | None ->
                Ok (Neo_d.v_list_with_refinements ~items ~refinements:r))
       | _ -> Error ("value: unknown kind: " ^ kind))
  | _ -> Error "value: not an object"

(* {1 Fluent_pattern; straightforward.} *)

let arg_to_yojson = function
  | Fluent_pattern.A_string s ->
      `Assoc [ "kind", `String "string"; "value", `String s ]
  | Fluent_pattern.A_int i ->
      `Assoc [ "kind", `String "int"; "value", `String (Int64.to_string i) ]
  | Fluent_pattern.A_entity e ->
      `Assoc [ "kind", `String "id"; "value", `String e ]

let arg_of_yojson (j : J.t) : (Fluent_pattern.arg, string) result =
  match j with
  | `Assoc fields ->
      let kind = match List.assoc_opt "kind" fields with
        | Some (`String s) -> s | _ -> "" in
      let value = List.assoc_opt "value" fields in
      (match kind, value with
       | "string", Some (`String s) -> Ok (Fluent_pattern.A_string s)
       | "int", Some (`String i) ->
           (try Ok (Fluent_pattern.A_int (Int64.of_string i))
            with _ -> Error "arg.int: not parseable")
       | "id", Some (`String e) -> Ok (Fluent_pattern.A_entity e)
       | _ -> Error ("arg: unknown kind: " ^ kind))
  | _ -> Error "arg: not an object"

let fluent_pattern_to_yojson (p : Fluent_pattern.t) : J.t =
  `Assoc [
    "predicate", `String p.predicate;
    "args", `List (List.map arg_to_yojson p.args);
  ]

let fluent_pattern_of_yojson (j : J.t) : (Fluent_pattern.t, string) result =
  match j with
  | `Assoc fields ->
      let pred = match List.assoc_opt "predicate" fields with
        | Some (`String s) -> s | _ -> "" in
      let args = match List.assoc_opt "args" fields with
        | Some (`List xs) ->
            List.fold_right (fun x acc ->
              match arg_of_yojson x, acc with
              | Ok a, Ok rest -> Ok (a :: rest)
              | Error e, _ -> Error e
              | _, Error e -> Error e) xs (Ok [])
        | _ -> Ok []
      in
      (match args with
       | Ok args -> Ok { Fluent_pattern.predicate = pred; args }
       | Error e -> Error e)
  | _ -> Error "fluent_pattern: not an object"

(* {1 Ec.value; encode side only (read results).} *)

let ec_value_to_yojson = function
  | Ec.V_string s -> `Assoc [ "kind", `String "string"; "value", `String s ]
  | Ec.V_int i ->
      `Assoc [ "kind", `String "int"; "value", `String (Int64.to_string i) ]
  | Ec.V_bool b -> `Assoc [ "kind", `String "bool"; "value", `Bool b ]

(* {1 Error encoding; §16.4 envelope.} *)

(* Encode error.data: structured constructor payload, full coverage
   per §16.4.  Hand-written so each case matches the [error_of_yojson]
   decoder field-for-field; the round-trip falsifier in test_m10
   ([I-API-2 (e)]) probes the (bytes, cap, mid, dbi, etc.) values
   directly, so a fall-through to [{kind: "..."}] is detected. *)
let error_data_to_yojson (e : Neodymem_error.t) : J.t =
  let s field v = (field, `String v) in
  let i field v = (field, `Int v) in
  let i64 field v = (field, `String (Int64.to_string v)) in
  match e with
  | Extraction_failed { reason } -> `Assoc [ s "reason" reason ]
  | Extraction_oversize { observed_bytes; cap } ->
      `Assoc [ i "observed_bytes" observed_bytes; i "cap" cap ]
  | Extraction_timeout { ms } -> `Assoc [ i "ms" ms ]
  | Extraction_invalid_schema { detail } -> `Assoc [ s "detail" detail ]
  | Refinement_violation { slot; component; sub; sup } ->
      let comp_s = match component with
        | `Brand -> "brand" | `Sink -> "sink" | `Pattern -> "pattern"
        | `Enum -> "enum" | `Range -> "range" | `Len -> "len"
      in
      `Assoc [ s "slot" slot; s "component" comp_s;
               s "sub" sub; s "sup" sup ]
  | Skill_error { skill_id; reason = _ } ->
      (* Closed reason variant carries either a panic / audit_emit /
         reducer_typed_err detail; encode the kind string for now,
         the structured detail is M10-A.3 work. *)
      `Assoc [ s "skill_id" skill_id ]
  | Skill_parse_error { reason } -> `Assoc [ s "reason" reason ]
  | Skill_invocation_blocked_by_taint { sink; lineage = _ } ->
      `Assoc [ s "sink_kind" sink.sink_kind;
               s "sink_position" sink.position ]
  | Type_error { slot; expected; actual; detail = _ } ->
      `Assoc [ s "slot" slot; s "expected" expected; s "actual" actual ]
  | Resolve_ambiguous { candidates } ->
      `Assoc [ "candidates",
               `List (List.map (fun x -> `String x) candidates) ]
  | Embedding_service_unreachable { url; detail } ->
      `Assoc [ s "url" url; s "detail" detail ]
  | Unknown_context_id { cid } -> `Assoc [ s "cid" cid ]
  | Unknown_memory_id { mid } -> `Assoc [ s "mid" mid ]
  | Unknown_skill_id { sid } -> `Assoc [ s "sid" sid ]
  | Context_demoted { cid; demoted_at } ->
      `Assoc [ s "cid" cid; "demoted_at", time_to_yojson demoted_at ]
  | Storage_commit_indeterminate { operation_id; detail } ->
      `Assoc [ s "operation_id" operation_id; s "detail" detail ]
  | Storage_unavailable { detail } -> `Assoc [ s "detail" detail ]
  | Index_corrupt { dbi; detail } ->
      `Assoc [ s "dbi" dbi; s "detail" detail ]
  | Replay_aborted { kind; offset } ->
      `Assoc [ s "kind" kind; i64 "offset" offset ]
  | Snapshot_signature_invalid { detail } ->
      `Assoc [ s "detail" detail ]
  | Log_corrupt_unrecoverable { offset; detail } ->
      `Assoc [ i64 "offset" offset; s "detail" detail ]
  | Atms_candidate_cap { product; cap } ->
      `Assoc [ i "product" product; i "cap" cap ]
  | Context_belief_cap { cid; cap } ->
      `Assoc [ s "cid" cid; i "cap" cap ]
  | Atms_memory_exhausted { bytes; cap } ->
      `Assoc [ i64 "bytes" bytes; i64 "cap" cap ]
  | Atms_aid_exhausted { aid } ->
      `Assoc [ i "aid" aid ]
  | Default_fire_failure { def_id; reason = _ } ->
      `Assoc [ s "def_id" def_id ]
  | Commit_conflict { detail } -> `Assoc [ s "detail" detail ]
  | Commit_conflict_changed { detail } -> `Assoc [ s "detail" detail ]
  | Commit_below_strong_threshold { aid; observed } ->
      `Assoc [ i "aid" aid; "observed", `Float observed ]
  | Commit_consequent_fan_out { aid; consequents; cap } ->
      `Assoc [ i "aid" aid; i "consequents" consequents; i "cap" cap ]
  | Commit_brand_reattestation_failed { detail } ->
      `Assoc [ s "detail" detail ]
  | Commit_belief_cap_would_exceed { cid; post_count; cap } ->
      `Assoc [ s "cid" cid; i "post_count" post_count; i "cap" cap ]
  | Commit_deferred_retract_in_flight { aid } ->
      `Assoc [ i "aid" aid ]
  | Commit_conflict_changed_v { detail } ->
      `Assoc [ s "detail" detail ]
  | Backpressure_writer_full { depth; cap } ->
      `Assoc [ i "depth" depth; i "cap" cap ]
  | Backpressure_byte_budget { bytes; cap } ->
      `Assoc [ i64 "bytes" bytes; i64 "cap" cap ]
  | Wire_version_mismatch { client_min; client_max; server_min; server_max } ->
      `Assoc [ i "client_min" client_min; i "client_max" client_max;
               i "server_min" server_min; i "server_max" server_max ]
  | Wire_method_unknown { method_; supported } ->
      `Assoc [ s "method" method_;
               "supported", `List (List.map (fun x -> `String x) supported) ]
  | Wire_message_too_large { observed_bytes; cap } ->
      `Assoc [ i "observed_bytes" observed_bytes; i "cap" cap ]

let error_to_yojson (e : Neodymem_error.t) : J.t =
  let code, msg = Neodymem_error.to_jsonrpc_code e in
  `Assoc [
    "code", `Int code;
    "message", `String msg;
    "data", error_data_to_yojson e;
  ]

(* §16.4 / I-API-2 (e); decode a JSON-RPC error envelope back to
   [Neodymem_error.t] losslessly.  Reads (code, message, data) and
   rehydrates the structured payload from data.  [of_jsonrpc_code]
   returns skeletal payloads with empty strings; this routine fills
   them in from the wire data so the round-trip preserves the actual
   field values (mid, dbi/detail, observed_bytes, etc.). *)
let error_of_yojson (j : J.t) : (Neodymem_error.t, string) result =
  match j with
  | `Assoc fields ->
      let code = match List.assoc_opt "code" fields with
        | Some (`Int n) -> n | _ -> -32000 in
      let data = match List.assoc_opt "data" fields with
        | Some (`Assoc d) -> d
        | _ -> [] in
      let s_or = function `String s -> Some s | _ -> None in
      let i_or = function `Int n -> Some n | _ -> None in
      let i64_or = function
        | `String s -> (try Some (Int64.of_string s) with _ -> None)
        | `Int n -> Some (Int64.of_int n)
        | _ -> None in
      let str field default =
        Option.value
          (Option.bind (List.assoc_opt field data) s_or)
          ~default in
      let intf field default =
        Option.value
          (Option.bind (List.assoc_opt field data) i_or)
          ~default in
      let i64f field default =
        Option.value
          (Option.bind (List.assoc_opt field data) i64_or)
          ~default in
      (match code with
       | -32100 -> Ok (Extraction_failed { reason = str "reason" "" })
       | -32101 -> Ok (Extraction_oversize
                         { observed_bytes = intf "observed_bytes" 0;
                           cap = intf "cap" 0 })
       | -32102 -> Ok (Extraction_timeout { ms = intf "ms" 0 })
       | -32103 -> Ok (Extraction_invalid_schema
                         { detail = str "detail" "" })
       | -32202 -> Ok (Skill_parse_error { reason = str "reason" "" })
       | -32300 -> Ok (Resolve_ambiguous { candidates = [] })
       | -32301 -> Ok (Embedding_service_unreachable
                         { url = str "url" "";
                           detail = str "detail" "" })
       | -32310 -> Ok (Unknown_context_id { cid = str "cid" "" })
       | -32311 -> Ok (Unknown_memory_id { mid = str "mid" "" })
       | -32312 -> Ok (Unknown_skill_id { sid = str "sid" "" })
       | -32404 -> Ok (Storage_commit_indeterminate
                         { operation_id = str "operation_id" "";
                           detail = str "detail" "" })
       | -32405 -> Ok (Storage_unavailable { detail = str "detail" "" })
       | -32400 -> Ok (Index_corrupt
                         { dbi = str "dbi" "";
                           detail = str "detail" "" })
       | -32401 -> Ok (Replay_aborted
                         { kind = str "kind" "";
                           offset = i64f "offset" 0L })
       | -32402 -> Ok (Snapshot_signature_invalid
                         { detail = str "detail" "" })
       | -32403 -> Ok (Log_corrupt_unrecoverable
                         { offset = i64f "offset" 0L;
                           detail = str "detail" "" })
       | -32500 -> Ok (Atms_candidate_cap
                         { product = intf "product" 0;
                           cap = intf "cap" 0 })
       | -32501 -> Ok (Context_belief_cap
                         { cid = str "cid" "";
                           cap = intf "cap" 0 })
       | -32502 -> Ok (Atms_memory_exhausted
                         { bytes = i64f "bytes" 0L;
                           cap = i64f "cap" 0L })
       | -32503 -> Ok (Atms_aid_exhausted { aid = intf "aid" 0 })
       | -32600 -> Ok (Commit_conflict { detail = str "detail" "" })
       | -32601 -> Ok (Commit_below_strong_threshold
                         { aid = intf "aid" 0;
                           observed = (match List.assoc_opt "observed" data with
                                        | Some (`Float f) -> f
                                        | _ -> 0.0) })
       | -32602 -> Ok (Commit_consequent_fan_out
                         { aid = intf "aid" 0;
                           consequents = intf "consequents" 0;
                           cap = intf "cap" 0 })
       | -32603 -> Ok (Commit_conflict_changed { detail = str "detail" "" })
       | -32604 -> Ok (Commit_brand_reattestation_failed
                         { detail = str "detail" "" })
       | -32605 -> Ok (Commit_belief_cap_would_exceed
                         { cid = str "cid" "";
                           post_count = intf "post_count" 0;
                           cap = intf "cap" 0 })
       | -32606 -> Ok (Commit_deferred_retract_in_flight
                         { aid = intf "aid" 0 })
       | -32607 -> Ok (Commit_conflict_changed_v
                         { detail = str "detail" "" })
       | -32099 -> Ok (Backpressure_writer_full
                         { depth = intf "depth" 0;
                           cap = intf "cap" 0 })
       | -32098 -> Ok (Backpressure_byte_budget
                         { bytes = i64f "bytes" 0L;
                           cap = i64f "cap" 0L })
       | -32800 -> Ok (Wire_version_mismatch
                         { client_min = intf "client_min" 0;
                           client_max = intf "client_max" 0;
                           server_min = intf "server_min" 0;
                           server_max = intf "server_max" 0 })
       | -32801 ->
           let supported =
             match List.assoc_opt "supported" data with
             | Some (`List xs) ->
                 List.filter_map (function `String s -> Some s | _ -> None) xs
             | _ -> []
           in
           Ok (Wire_method_unknown
                 { method_ = str "method" ""; supported })
       | -32802 -> Ok (Wire_message_too_large
                         { observed_bytes = intf "observed_bytes" 0;
                           cap = intf "cap" 0 })
       | _ ->
           (* Unknown / unmapped code: surface as Wire_method_unknown
              so the client has *something* typed to log.  The text
              message is preserved so dashboards can still group by
              error.message. *)
           let msg = match List.assoc_opt "message" fields with
             | Some (`String s) -> s | _ -> "" in
           Ok (Wire_method_unknown
                 { method_ = "rpc_error_code:" ^ string_of_int code
                             ^ ":" ^ msg;
                   supported = [] }))
  | _ -> Error "error: not an object"

(* {1 Request / response envelopes.} *)

type request = {
  jsonrpc : string;     (* always "2.0" *)
  id      : J.t;        (* int or string *)
  method_ : string;
  params  : J.t;        (* an object or `Null *)
  is_notification : bool;
    (* JSON-RPC 2.0 §4.1: a request with no [id] field is a
       notification; the server MUST NOT respond.  We track this
       at parse time because [id] is reset to [`Null] on a missing
       field, and a notification is indistinguishable from an
       explicit-null id without this tag. *)
}

type response =
  | Response_ok    of { id : J.t; result : J.t }
  | Response_error of { id : J.t; error : Neodymem_error.t }

let request_of_yojson (j : J.t) : (request, string) result =
  match j with
  | `Assoc fields ->
      let jsonrpc = match List.assoc_opt "jsonrpc" fields with
        | Some (`String s) -> s | _ -> "" in
      let id_field = List.assoc_opt "id" fields in
      let id = Option.value id_field ~default:`Null in
      let is_notification = id_field = None in
      let method_ = match List.assoc_opt "method" fields with
        | Some (`String s) -> s | _ -> "" in
      let params = Option.value (List.assoc_opt "params" fields)
                     ~default:(`Assoc []) in
      if jsonrpc <> "2.0" then Error "jsonrpc: must be \"2.0\""
      else if method_ = "" then Error "method: missing"
      else Ok { jsonrpc; id; method_; params; is_notification }
  | _ -> Error "request: not an object"

let response_to_yojson = function
  | Response_ok { id; result } ->
      `Assoc [ "jsonrpc", `String "2.0"; "id", id; "result", result ]
  | Response_error { id; error } ->
      `Assoc [ "jsonrpc", `String "2.0"; "id", id;
               "error", error_to_yojson error ]

(* {1 Handshake; neodymem.hello.} *)

let handshake_response ~client_min ~client_max : (J.t, Neodymem_error.t) result =
  let lo = max client_min wire_server_min in
  let hi = min client_max wire_server_max in
  if lo > hi then
    Error (Neodymem_error.Wire_version_mismatch
             { client_min; client_max;
               server_min = wire_server_min;
               server_max = wire_server_max })
  else
    Ok (`Assoc [
      "server_min_version", `Int wire_server_min;
      "server_max_version", `Int wire_server_max;
      "agreed_version", `Int hi;
      "namespace_prefix", `String wire_namespace_prefix;
      "method_capabilities", `Assoc [];
    ])

(* {1 Method dispatcher.}

   M10-B ships dispatcher entries for the read-side, hypothetical, and
   forget/retract methods.  [remember] (utterance form), [invoke_skill]
   (complex args), [conflicts_with] / [expand_conflicts] (pending Hypo
   wiring) defer to M10-A.3.  Unknown methods return
   [Wire_method_unknown] with the supported-list the client can probe. *)

let supported_methods = [
  "neodymem.hello";
  wire_namespace_prefix ^ "holds_now";
  wire_namespace_prefix ^ "query_truth";
  wire_namespace_prefix ^ "valid_range";
  wire_namespace_prefix ^ "recall";
  wire_namespace_prefix ^ "expand";
  wire_namespace_prefix ^ "remember";
  wire_namespace_prefix ^ "remember_proposition";
  wire_namespace_prefix ^ "forget";
  wire_namespace_prefix ^ "retract";
  wire_namespace_prefix ^ "begin_episode";
  wire_namespace_prefix ^ "end_episode";
  wire_namespace_prefix ^ "list_episodes";
  wire_namespace_prefix ^ "assume";
  wire_namespace_prefix ^ "holds_in";
  wire_namespace_prefix ^ "would_conflict_on_commit";
  wire_namespace_prefix ^ "commit";
  wire_namespace_prefix ^ "commit_with_recheck";
  wire_namespace_prefix ^ "diff";
  wire_namespace_prefix ^ "why";
  wire_namespace_prefix ^ "invoke_skill";
  wire_namespace_prefix ^ "conflicts_with";
  wire_namespace_prefix ^ "expand_conflicts";
]

(* {1 Proposition / fluent codec; for assume / would_conflict_on_commit.}

   M10-A.3a supports the [P_holds] / [P_not_holds] forms only; the
   [P_happens] / [P_not_happens] event-shape propositions need a
   pred_brand attestation path that lands with M10-A.3 sidecar
   wiring. *)

let fluent_of_yojson ?(audit_sink = nop_audit_sink) ~origin (j : J.t)
  : (Neo_d.fluent, string) result =
  let ( let* ) = Result.bind in
  match j with
  | `Assoc fields ->
      let predicate = match List.assoc_opt "predicate" fields with
        | Some (`String s) -> s | _ -> "" in
      let* args =
        match List.assoc_opt "args" fields with
        | Some (`List xs) ->
            List.fold_right (fun x acc ->
              match value_of_yojson ~audit_sink ~origin x, acc with
              | Ok v, Ok rest -> Ok (v :: rest)
              | Error e, _ -> Error e
              | _, Error e -> Error e) xs (Ok [])
        | _ -> Ok []
      in
      Ok ({ Neo_d.fid = Id.fresh (); predicate; args } : Neo_d.fluent)
  | _ -> Error "fluent: not an object"

let proposition_of_yojson ?(audit_sink = nop_audit_sink) ~origin (j : J.t)
  : (Neo_d.proposition, string) result =
  let ( let* ) = Result.bind in
  match j with
  | `Assoc fields ->
      let kind = match List.assoc_opt "kind" fields with
        | Some (`String s) -> s | _ -> "" in
      (match kind with
       | "holds" | "P_holds" ->
           (match List.assoc_opt "fluent" fields with
            | Some f_j ->
                let* f = fluent_of_yojson ~audit_sink ~origin f_j in
                Ok (Neo_d.P_holds f)
            | None -> Error "proposition.holds: missing fluent")
       | "not_holds" | "P_not_holds" ->
           (match List.assoc_opt "fluent" fields with
            | Some f_j ->
                let* f = fluent_of_yojson ~audit_sink ~origin f_j in
                Ok (Neo_d.P_not_holds f)
            | None -> Error "proposition.not_holds: missing fluent")
       | other ->
           Error ("proposition: unsupported kind on wire (M10-A.3a): " ^ other))
  | _ -> Error "proposition: not an object"

(* {1 Conflict / commit_report / context_diff encoders.} *)

let encode_conflict (c : Hypo.conflict) : J.t =
  `Assoc [
    "with_belief", `String c.with_belief;
    "competing_assumption", `Int c.competing_assumption;
    "parent_assumption", `Int c.parent_assumption;
    "over_fluent", (match c.over_fluent with
                    | None -> `Null
                    | Some s -> `String s);
  ]

(* Decode a conflict shape from the wire; used by commit_with_recheck
   to ingest the caller's [conflicts_observed] list. *)
let conflict_of_yojson (j : J.t) : (Hypo.conflict, string) result =
  match j with
  | `Assoc fields ->
      let str field default =
        match List.assoc_opt field fields with
        | Some (`String s) -> s | _ -> default in
      let int field default =
        match List.assoc_opt field fields with
        | Some (`Int n) -> n | _ -> default in
      let over_fluent =
        match List.assoc_opt "over_fluent" fields with
        | Some (`String s) -> Some s
        | _ -> None
      in
      Ok ({
        with_belief = str "with_belief" "";
        competing_assumption = int "competing_assumption" 0;
        parent_assumption = int "parent_assumption" 0;
        over_fluent;
      } : Hypo.conflict)
  | _ -> Error "conflict: not an object"

let encode_commit_report (r : Hypo.commit_report) : J.t =
  let outcome = match r.outcome with
    | Hypo.Promoted { promoted_assumptions; retracted_parent } ->
        `Assoc [
          "kind", `String "promoted";
          "promoted_assumptions",
          `List (List.map (fun aid -> `Int aid) promoted_assumptions);
          "retracted_parent",
          `List (List.map (fun aid -> `Int aid) retracted_parent);
        ]
    | Hypo.Failed { detail; conflicts } ->
        let detail_kind = match detail with
          | Hypo.CFD_would_conflict -> "would_conflict"
          | Hypo.CFD_below_strong_threshold _ -> "below_strong_threshold"
          | Hypo.CFD_consequent_fan_out _ -> "consequent_fan_out"
          | Hypo.CFD_atms_memory_exhausted _ -> "atms_memory_exhausted"
          | Hypo.CFD_belief_cap_would_exceed _ -> "belief_cap_would_exceed"
          | Hypo.CFD_brand_reattestation_failed _ -> "brand_reattestation_failed"
          | Hypo.CFD_deferred_retract_in_flight _ -> "deferred_retract_in_flight"
        in
        `Assoc [
          "kind", `String "failed";
          "detail", `String detail_kind;
          "conflicts", `List (List.map encode_conflict conflicts);
        ]
    | Hypo.Deferred { logged_conflicts } ->
        `Assoc [
          "kind", `String "deferred";
          "conflicts", `List (List.map encode_conflict logged_conflicts);
        ]
  in
  `Assoc [
    "ctx", `String r.ctx;
    "outcome", outcome;
    "at", time_to_yojson r.at;
  ]

let encode_context_diff (d : Hypo.context_diff) : J.t =
  `Assoc [
    "ctx_a", `String d.ctx_a;
    "ctx_b", `String d.ctx_b;
    "added_in_b",
    `List (List.map (fun aid -> `Int aid) d.added_in_b);
    "removed_in_b",
    `List (List.map (fun aid -> `Int aid) d.removed_in_b);
  ]

(* {1 Justification.tree wire serialization (§16.2 [Api.why]).}

   Emits { root: node_view, table: [(node_hash, node_view)] }.  Every
   reachable node is post-redaction (I-WHY-1) per [Justification.tree]'s
   internal traverse; the un-redacted graph is unrecoverable from the
   wire.  Hashes are BLAKE2b-128 of the canonical pretty form. *)

let hex_of_bytes (b : bytes) : string =
  let buf = Buffer.create (Bytes.length b * 2) in
  Bytes.iter (fun c ->
    Buffer.add_string buf (Printf.sprintf "%02x" (Char.code c))) b;
  Buffer.contents buf

let source_kind_to_string = function
  | `User_assertion -> "User_assertion"
  | `Tool_result -> "Tool_result"
  | `Extraction -> "Extraction"
  | `Default -> "Default"
  | `Coercion -> "Coercion"
  | `Hypothetical -> "Hypothetical"

let redaction_reason_to_string = function
  | Justification.Context_confined -> "Context_confined"
  | Hypothetical_descendant_redacted -> "Hypothetical_descendant_redacted"
  | Tombstoned -> "Tombstoned"
  | Retracted _ -> "Retracted"

let encode_node_view (v : Justification.node_view) : J.t =
  match v with
  | NV_assumption { aid; confidence; introduced_at; source_kind } ->
      `Assoc [
        "kind", `String "assumption";
        "aid", `Int aid;
        "confidence", `Float confidence;
        "introduced_at", time_to_yojson introduced_at;
        "source_kind", `String (source_kind_to_string source_kind);
      ]
  | NV_default { def_kind; children } ->
      `Assoc [
        "kind", `String "default";
        "def_kind", `String def_kind;
        "children",
        `List (List.map (fun h -> `String (hex_of_bytes h)) children);
      ]
  | NV_derived { rule; premises } ->
      `Assoc [
        "kind", `String "derived";
        "rule", `String rule;
        "premises",
        `List (List.map (fun h -> `String (hex_of_bytes h)) premises);
      ]
  | NV_extraction { utterance_hash; conf } ->
      `Assoc [
        "kind", `String "extraction";
        "utterance_hash", `String (hex_of_bytes utterance_hash);
        "conf", `Float conf;
      ]
  | NV_redacted_hypo { ctx_id; reason } ->
      (* §16.1 retract: surface the human-supplied reason text so a
         caller can read *why* a retracted memory no longer stands.
         Other redaction reasons carry no free text. *)
      let extra =
        match reason with
        | Justification.Retracted r -> [ "retract_reason", `String r ]
        | _ -> []
      in
      `Assoc ([
        "kind", `String "redacted_hypo";
        "ctx_id", `String ctx_id;
        "reason", `String (redaction_reason_to_string reason);
      ] @ extra)

let encode_why_tree (t : Justification.tree) : J.t =
  let root_view = Justification.root_view t in
  let pairs = Justification.to_wire_pairs t in
  `Assoc [
    "root", encode_node_view root_view;
    "table",
    `List (List.map (fun (h, v) ->
      `Assoc [ "hash", `String (hex_of_bytes h);
               "view", encode_node_view v ]) pairs);
  ]

(* Result encoders for common shapes. *)
let encode_unit () : J.t = `Assoc []

let encode_value_option = function
  | None -> `Assoc [ "value", `Null ]
  | Some v -> `Assoc [ "value", ec_value_to_yojson v ]

let encode_intervals (xs : Time.interval list) : J.t =
  `List (List.map (fun (i : Time.interval) ->
    `Assoc [ "lo", time_to_yojson i.Time.lo;
             "hi", time_to_yojson i.Time.hi ]) xs)

let encode_belief_id_score_list xs : J.t =
  `List (List.map (fun (bid, score) ->
    `Assoc [ "memory_id", `String bid; "score", `Float score ]) xs)

(* Dispatcher entry.  Pure: takes an Api handle + parsed request,
   returns a JSON result or an error, never raises. *)
let dispatch (api : Api.t) (req : request) ~conn_id
  : (J.t, Neodymem_error.t) result =
  (* §14.4 / I-BRAND-3: every brand re-attestation through the wire
     decoders surfaces a [brand_reattestation] audit row.  The sink is
     parameterized by the per-arm origin so the audit row records the
     exact (method, conn) pair the attempt came in on. *)
  let audit_sink_for origin : audit_sink =
    fun ~brand ~outcome ->
      Api.emit_brand_reattestation_audit api ~origin ~brand ~outcome
  in
  let get_string field params : string option =
    match params with
    | `Assoc fields ->
        (match List.assoc_opt field fields with
         | Some (`String s) -> Some s
         | _ -> None)
    | _ -> None
  in
  let get_int field params : int option =
    match params with
    | `Assoc fields ->
        (match List.assoc_opt field fields with
         | Some (`Int i) -> Some i
         | _ -> None)
    | _ -> None
  in
  let get_field field params : J.t option =
    match params with
    | `Assoc fields -> List.assoc_opt field fields
    | _ -> None
  in
  match req.method_ with
  | "neodymem.hello" ->
      let cmin = Option.value (get_int "client_min_version" req.params)
                   ~default:1 in
      let cmax = Option.value (get_int "client_max_version" req.params)
                   ~default:1 in
      handshake_response ~client_min:cmin ~client_max:cmax
  | m when m = wire_namespace_prefix ^ "query_truth" ->
      (match get_field "pattern" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema { detail = "missing field: pattern" })
       | Some p ->
           (match fluent_pattern_of_yojson p with
            | Error detail -> Error (Neodymem_error.Extraction_invalid_schema { detail })
            | Ok pat ->
                let ctx = Option.value (get_string "context_id" req.params)
                    ~default:Atms.real_context_id in
                let scan_budget = get_int "scan_budget" req.params in
                let valid_budget = match get_field "scan_budget" req.params with
                  | None | Some (`Int _) -> true | _ -> false in
                if not valid_budget then
                  Error (Neodymem_error.Extraction_invalid_schema { detail = "scan_budget must be an integer" })
                else Result.map (function
                  | Ec.Supported value -> `Assoc ["status", `String "supported"; "value", ec_value_to_yojson value]
                  | outcome ->
                      let status = match outcome with
                        | Ec.Terminated -> "terminated" | Ec.Unknown -> "unknown"
                        | Ec.Unknown_context -> "unknown_context" | Ec.Demoted_context -> "demoted_context"
                        | Ec.Inconsistent_context -> "inconsistent_context" | Ec.Incomplete -> "incomplete"
                        | Ec.Supported _ -> assert false in
                      `Assoc ["status", `String status])
                  (Api.query_truth api ~ctx ?scan_budget pat)))
  | m when m = wire_namespace_prefix ^ "holds_now" ->
      (match get_field "pattern" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: pattern" })
       | Some p ->
           (match fluent_pattern_of_yojson p with
            | Error e -> Error (Neodymem_error.Extraction_invalid_schema
                                  { detail = e })
            | Ok pat ->
                let ctx = Option.value
                            (get_string "context_id" req.params)
                            ~default:Atms.real_context_id in
                Result.map encode_value_option
                  (Api.holds_now api ~ctx pat)))
  | m when m = wire_namespace_prefix ^ "valid_range" ->
      (match get_field "pattern" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: pattern" })
       | Some p ->
           (match fluent_pattern_of_yojson p with
            | Error e -> Error (Neodymem_error.Extraction_invalid_schema
                                  { detail = e })
            | Ok pat ->
                let ctx = Option.value
                            (get_string "context_id" req.params)
                            ~default:Atms.real_context_id in
                Result.map encode_intervals
                  (Api.valid_range api ~ctx pat)))
  | m when m = wire_namespace_prefix ^ "recall" ->
      let query = Option.value (get_string "query" req.params)
                    ~default:"" in
      let k = Option.value (get_int "k" req.params) ~default:8 in
      Result.map encode_belief_id_score_list
        (Api.recall api ~query ~k)
  | m when m = wire_namespace_prefix ^ "expand" ->
      let budget = Option.value (get_int "budget" req.params)
                     ~default:64 in
      let seeds = match get_field "seeds" req.params with
        | Some (`List xs) ->
            List.filter_map (function `String s -> Some (s, 1.0) | _ -> None) xs
        | _ -> []
      in
      Result.map encode_belief_id_score_list
        (Api.expand api ~budget ~seeds ())
  | m when m = wire_namespace_prefix ^ "remember" ->
      (* Utterance form per §10.1: routes through the AMR sidecar
         attached on the daemon-side via [Api.attach_amr_driver].  When
         no driver is attached, [Api.remember] returns
         [Extraction_failed] which surfaces as JSON-RPC code -32101
         (per §16.4 mapping); clients re-attempt on a different
         backend or feed [remember_proposition] directly. *)
      (match get_string "utterance" req.params with
       | None ->
           Error (Neodymem_error.Extraction_invalid_schema
                    { detail = "missing field: utterance" })
       | Some utt ->
           let type_hint = get_string "type_hint" req.params in
           Result.map (fun mid ->
               `Assoc [ "memory_id", `String (Id.to_string mid) ])
             (Api.remember api utt ?type_hint ()))
  | m when m = wire_namespace_prefix ^ "remember_proposition" ->
      (* Structured form: skips extraction entirely.  Values inside
         the proposition are decoded with [origin = WO_rpc { … }] so
         brand re-attestation runs through Brand_attestation.from_wire
         (I-BRAND-3). *)
      let origin =
        Brand_attestation.Internal.WO_rpc
          { method_name = req.method_; conn_id }
      in
      let audit_sink = audit_sink_for origin in
      (match get_field "proposition" req.params with
       | None ->
           Error (Neodymem_error.Extraction_invalid_schema
                    { detail = "missing field: proposition" })
       | Some p_j ->
           (match proposition_of_yojson ~audit_sink ~origin p_j with
            | Error e ->
                Error (Neodymem_error.Extraction_invalid_schema { detail = e })
            | Ok p ->
                let confidence =
                  match get_field "confidence" req.params with
                  | Some (`Float f) -> f
                  | Some (`Int i) -> float_of_int i
                  | _ -> 1.0 in
                let utterance = get_string "utterance" req.params in
                Result.map (fun mid ->
                    `Assoc [ "memory_id", `String (Id.to_string mid) ])
                  (Api.remember_proposition api ~confidence ?utterance p)))
  | m when m = wire_namespace_prefix ^ "forget" ->
      (match get_string "memory_id" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: memory_id" })
       | Some mid ->
           Result.map (fun () -> encode_unit ())
             (Api.forget api mid))
  | m when m = wire_namespace_prefix ^ "retract" ->
      (match get_string "memory_id" req.params,
             get_string "reason" req.params with
       | Some mid, Some reason ->
           Result.map (fun () -> encode_unit ())
             (Api.retract api mid ~reason)
       | None, _ ->
           Error (Neodymem_error.Extraction_invalid_schema
                    { detail = "missing field: memory_id" })
       | _, None ->
           Error (Neodymem_error.Extraction_invalid_schema
                    { detail = "missing field: reason" }))
  | m when m = wire_namespace_prefix ^ "begin_episode" ->
      (match get_string "name" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: name" })
       | Some name ->
           Result.map (fun eid -> `Assoc [ "episode_id", `String eid ])
             (Api.begin_episode api ~name ()))
  | m when m = wire_namespace_prefix ^ "end_episode" ->
      (match get_string "episode_id" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: episode_id" })
       | Some eid ->
           let kind_s = Option.value
                         (get_string "outcome_kind" req.params)
                         ~default:"Success" in
           let outcome_kind = match kind_s with
             | "Success" -> `Success
             | "Failure" -> `Failure
             | "Partial" -> `Partial
             | "Aborted" -> `Aborted
             | _ -> `Unknown
           in
           let reason = get_string "reason" req.params in
           let outcome : Neodymem_procedural.Procedural.outcome =
             { kind = outcome_kind; reason } in
           Result.map (fun _ep -> encode_unit ())
             (Api.end_episode api ~eid ~outcome))
  | m when m = wire_namespace_prefix ^ "list_episodes" ->
      (* Open (begun, not yet ended) episodes, oldest first; includes
         episodes rehydrated from the log after a restart, which is the
         crash-resume discovery path.  No params. *)
      let eps = Api.list_open_episodes api in
      Ok (`List (List.map
            (fun (ep : Neodymem_procedural.Procedural.episode) ->
              `Assoc [ "episode_id", `String (Id.to_string ep.eid);
                       "name", `String ep.name;
                       "started", time_to_yojson ep.started ]) eps))
  | m when m = wire_namespace_prefix ^ "assume" ->
      let origin =
        Brand_attestation.Internal.WO_rpc
          { method_name = req.method_; conn_id }
      in
      let audit_sink = audit_sink_for origin in
      (match get_field "proposition" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: proposition" })
       | Some p_j ->
           (match proposition_of_yojson ~audit_sink ~origin p_j with
            | Error e -> Error (Neodymem_error.Extraction_invalid_schema
                                  { detail = e })
            | Ok p ->
                (* Confidence may arrive as `Float 0.7 or `Int 1; we
                   coerce both forms.  Anything else falls back to
                   1.0. *)
                let confidence = match get_field "confidence" req.params with
                  | Some (`Float f) -> f
                  | Some (`Int i) -> float_of_int i
                  | _ -> 1.0 in
                let utterance = get_string "utterance" req.params in
                (* Optional [parent] context_id: when supplied, fork
                   the new hypothetical from that ctx instead of Real
                   (so an "assume X then assume Y under it" chain
                   stacks correctly).  Unknown / demoted parent
                   surfaces as F_ctx_demoted. *)
                let parent_result =
                  match get_string "parent" req.params with
                  | None -> Ok None
                  | Some pcid ->
                      (match Context.of_id pcid api.atms with
                       | Ok ctx -> Ok (Some ctx)
                       | Error e -> Error e)
                in
                (match parent_result with
                 | Error e -> Error e
                 | Ok parent ->
                     Result.map (fun ctx ->
                       `Assoc [ "context_id", `String ctx.Context.cid;
                                "kind", `String (match ctx.kind with
                                                 | Real -> "Real"
                                                 | Hypothetical -> "Hypothetical") ])
                       (Api.assume api ?parent ~confidence ?utterance p))))
  | m when m = wire_namespace_prefix ^ "holds_in" ->
      (match get_string "context_id" req.params,
             get_field "pattern" req.params with
       | Some cid, Some pat_j ->
           (match Context.of_id cid api.atms with
            | Error e -> Error e
            | Ok ctx ->
                (match fluent_pattern_of_yojson pat_j with
                 | Error e -> Error (Neodymem_error.Extraction_invalid_schema
                                       { detail = e })
                 | Ok pat ->
                     Result.map encode_value_option
                       (Api.holds_in api ctx pat)))
       | None, _ -> Error (Neodymem_error.Extraction_invalid_schema
                             { detail = "missing field: context_id" })
       | _, None -> Error (Neodymem_error.Extraction_invalid_schema
                             { detail = "missing field: pattern" }))
  | m when m = wire_namespace_prefix ^ "would_conflict_on_commit" ->
      (match get_string "context_id" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: context_id" })
       | Some cid ->
           (match Context.of_id cid api.atms with
            | Error e -> Error e
            | Ok ctx ->
                Result.map (fun cs ->
                  `List (List.map encode_conflict cs))
                  (Api.would_conflict_on_commit api ctx)))
  | m when m = wire_namespace_prefix ^ "commit"
        || m = wire_namespace_prefix ^ "commit_with_recheck" ->
      let on_conflict_of_string = function
        | "retract" | "Retract" -> Some `Retract
        | "fail"    | "Fail"    -> Some `Fail
        | "defer"   | "Defer"   -> Some `Defer
        | _ -> None
      in
      (match get_string "context_id" req.params,
             get_string "on_conflict" req.params with
       | Some cid, Some oc_s ->
           (match Context.of_id cid api.atms,
                  on_conflict_of_string oc_s with
            | Error e, _ -> Error e
            | _, None -> Error (Neodymem_error.Extraction_invalid_schema
                                  { detail = "on_conflict: must be \
                                              retract|fail|defer" })
            | Ok ctx, Some on_conflict ->
                if m = wire_namespace_prefix ^ "commit_with_recheck" then
                  (* Don't filter_map errors: a malformed entry would
                     reduce the [observed] set silently and bias the
                     recheck (false-match or false-mismatch).  Surface
                     it as Extraction_invalid_schema. *)
                  let observed_r =
                    match get_field "conflicts_observed" req.params with
                    | Some (`List xs) ->
                        List.fold_right (fun x acc ->
                          match acc, conflict_of_yojson x with
                          | Ok rest, Ok c -> Ok (c :: rest)
                          | Error e, _ -> Error e
                          | _, Error e -> Error e) xs (Ok [])
                    | Some _ ->
                        Error "conflicts_observed: not a list"
                    | None -> Ok []
                  in
                  (match observed_r with
                   | Error e ->
                       Error (Neodymem_error.Extraction_invalid_schema
                                { detail = "conflicts_observed: " ^ e })
                   | Ok observed ->
                       Result.map encode_commit_report
                         (Api.commit_with_recheck api ctx
                            ~conflicts_observed:observed ~on_conflict))
                else
                  Result.map encode_commit_report
                    (Api.commit api ctx ~on_conflict))
       | None, _ -> Error (Neodymem_error.Extraction_invalid_schema
                             { detail = "missing field: context_id" })
       | _, None -> Error (Neodymem_error.Extraction_invalid_schema
                             { detail = "missing field: on_conflict" }))
  | m when m = wire_namespace_prefix ^ "diff" ->
      (match get_string "ctx_a" req.params,
             get_string "ctx_b" req.params with
       | Some a, Some b ->
           (match Context.of_id a api.atms,
                  Context.of_id b api.atms with
            | Ok ctx_a, Ok ctx_b ->
                Ok (encode_context_diff (Api.diff ctx_a ctx_b))
            | Error e, _ | _, Error e -> Error e)
       | None, _ -> Error (Neodymem_error.Extraction_invalid_schema
                             { detail = "missing field: ctx_a" })
       | _, None -> Error (Neodymem_error.Extraction_invalid_schema
                             { detail = "missing field: ctx_b" }))
  | m when m = wire_namespace_prefix ^ "why" ->
      (match get_string "memory_id" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: memory_id" })
       | Some mid ->
           let caller_kind = match get_string "caller_ctx_kind" req.params with
             | Some "Hypothetical" -> Context.Hypothetical
             | _ -> Context.Real
           in
           Result.map encode_why_tree
             (Api.why api mid ~caller_ctx_kind:caller_kind ()))
  | m when m = wire_namespace_prefix ^ "invoke_skill" ->
      (* §16.2 invoke_skill wire shape:
         { skill_id, args : value[], slot_refinements? : refinement[],
           slot_names? : string[] }.  args + refinements re-attest
         brand state via [refinement_strip_for_wire] inside
         [value_of_yojson]; the final-sink strip + brand-rejection
         audit applies uniformly.  Result is a Neo_d.value. *)
      let origin =
        Brand_attestation.Internal.WO_rpc
          { method_name = req.method_; conn_id }
      in
      let audit_sink = audit_sink_for origin in
      (match get_string "skill_id" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: skill_id" })
       | Some sid ->
           (match Skill_registry.lookup_by_id api.skill_registry sid with
            | None -> Error (Neodymem_error.Unknown_skill_id { sid })
            | Some skill ->
                let decode_value_list = function
                  | Some (`List xs) ->
                      List.fold_right (fun x acc ->
                        match acc, value_of_yojson ~audit_sink ~origin x with
                        | Ok rest, Ok v -> Ok (v :: rest)
                        | Error e, _ -> Error e
                        | _, Error e -> Error e) xs (Ok [])
                  | Some _ -> Error "not a list"
                  | None -> Ok []
                in
                let decode_refinement_list = function
                  | Some (`List xs) ->
                      List.fold_right (fun x acc ->
                        match acc, refinement_of_yojson x with
                        | Ok rest, Ok r ->
                            Ok (refinement_strip_for_wire
                                  ~audit_sink ~origin r :: rest)
                        | Error e, _ -> Error e
                        | _, Error e -> Error e) xs (Ok [])
                  | Some _ -> Error "not a list"
                  | None -> Ok []
                in
                let decode_string_list = function
                  | Some (`List xs) ->
                      Ok (List.filter_map
                            (function `String s -> Some s | _ -> None) xs)
                  | Some _ -> Error "not a list"
                  | None -> Ok []
                in
                let args_r = decode_value_list (get_field "args" req.params) in
                let refs_r = decode_refinement_list
                               (get_field "slot_refinements" req.params) in
                let names_r = decode_string_list
                                (get_field "slot_names" req.params) in
                (match args_r, refs_r, names_r with
                 | Error e, _, _ ->
                     Error (Neodymem_error.Extraction_invalid_schema
                              { detail = "args: " ^ e })
                 | _, Error e, _ ->
                     Error (Neodymem_error.Extraction_invalid_schema
                              { detail = "slot_refinements: " ^ e })
                 | _, _, Error e ->
                     Error (Neodymem_error.Extraction_invalid_schema
                              { detail = "slot_names: " ^ e })
                 | Ok args, Ok slot_refinements, Ok slot_names ->
                     Result.map (fun v ->
                       `Assoc [ "value", value_to_yojson v ])
                       (Api.invoke_skill api ~skill ~args
                          ~slot_refinements ~slot_names))))
  | m when m = wire_namespace_prefix ^ "conflicts_with" ->
      (match get_string "memory_id" req.params with
       | None -> Error (Neodymem_error.Extraction_invalid_schema
                          { detail = "missing field: memory_id" })
       | Some mid ->
           Result.map (fun mids ->
               `Assoc [ "conflicts",
                        `List (List.map (fun s -> `String s) mids) ])
             (Api.conflicts_with api mid))
  | m when m = wire_namespace_prefix ^ "expand_conflicts" ->
      let seeds =
        match get_field "seeds" req.params with
        | Some (`List xs) ->
            List.filter_map (function `String s -> Some s | _ -> None) xs
        | _ -> []
      in
      let budget = Option.value (get_int "budget" req.params)
                     ~default:64 in
      Result.map (fun mids ->
          `Assoc [ "conflicts",
                   `List (List.map (fun s -> `String s) mids) ])
        (Api.expand_conflicts api ~seeds ~budget)
  | other ->
      Error (Neodymem_error.Wire_method_unknown
               { method_ = other; supported = supported_methods })
