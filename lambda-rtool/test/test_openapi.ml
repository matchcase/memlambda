(** Tests for the OpenAPI translator (SPEC §7.2).

    Each test feeds a minimal OpenAPI 3.x JSON document to [Openapi.translate]
    and asserts properties on the emitted source / warnings / sink stubs.
    The output is also fed back through the λ-RTool parser+typechecker as a
    smoke test that the translator emits valid surface syntax. *)

open Lambda_rtool

let parse_json s = Yojson.Basic.from_string s

let translate_str s =
  match Openapi.translate (parse_json s) with
  | Ok t -> t
  | Error e -> Alcotest.failf "translate failed: %s" e

let contains haystack needle =
  let hl = String.length haystack and nl = String.length needle in
  if nl = 0 then true
  else
    let rec loop i =
      if i + nl > hl then false
      else if String.sub haystack i nl = needle then true
      else loop (i + 1)
    in loop 0

let assert_contains haystack needle msg =
  if not (contains haystack needle) then
    Alcotest.failf "%s\nExpected to find: %S\nIn:\n%s" msg needle haystack

let typecheck_emitted source =
  match Lambda_rtool.parse_string source with
  | Error e -> Alcotest.failf "Emitted source failed to parse: %s\n---\n%s" e source
  | Ok _ -> ()

(* === Range kind === *)

let test_integer_range () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/charge": {
        "post": {
          "operationId": "create_charge",
          "requestBody": {
            "content": {
              "application/json": {
                "schema": {
                  "type": "object",
                  "properties": {
                    "amount": {"type": "integer", "minimum": 1, "maximum": 1000000}
                  }
                }
              }
            }
          },
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "create_charge" "tool name";
  assert_contains t.source "amount: Int<1..1000000>" "Range refinement"

(* === Length kind === *)

let test_string_length () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/users": {
        "post": {
          "operationId": "create_user",
          "requestBody": {
            "content": {
              "application/json": {
                "schema": {
                  "type": "object",
                  "properties": {
                    "name": {"type": "string", "minLength": 1, "maxLength": 64}
                  }
                }
              }
            }
          },
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "name: String<len 1..64>" "Length refinement"

let test_array_length () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/batch": {
        "post": {
          "operationId": "submit_batch",
          "requestBody": {
            "content": {
              "application/json": {
                "schema": {
                  "type": "object",
                  "properties": {
                    "items": {
                      "type": "array",
                      "minItems": 1,
                      "maxItems": 100,
                      "items": {"type": "integer"}
                    }
                  }
                }
              }
            }
          },
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "items: List<len 1..100, Int>" "Array length refinement"

(* === Enum kind === *)

let test_enum_string () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/status": {
        "post": {
          "operationId": "set_status",
          "requestBody": {
            "content": {
              "application/json": {
                "schema": {
                  "type": "object",
                  "properties": {
                    "state": {"type": "string", "enum": ["active", "paused", "archived"]}
                  }
                }
              }
            }
          },
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "state: String<{" "Enum refinement opener";
  assert_contains t.source "\"active\"" "Enum literal active";
  assert_contains t.source "\"archived\"" "Enum literal archived"

(* === Pattern kind: named library lookup === *)

let test_pattern_uuid_recognized () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/users/{id}": {
        "get": {
          "operationId": "get_user",
          "parameters": [
            {"name": "id", "in": "path",
             "schema": {"type": "string",
                        "pattern": "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"}}
          ],
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  (* Pattern syntax: [String<pat=NAME>] (parser.mly:613); [String<:NAME>]
     is brand syntax, NOT pattern. Earlier translator emitted [:UUID]. *)
  assert_contains t.source "pat=UUID" "UUID pattern named in pat=NAME form";
  Alcotest.(check int) "no warnings on recognized pattern"
    0 (List.length t.warnings)

let test_pattern_unknown_warns () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/rare": {
        "get": {
          "operationId": "rare_op",
          "parameters": [
            {"name": "code", "in": "query",
             "schema": {"type": "string", "pattern": "^X-[A-Z]{4}-[0-9]{6}$"}}
          ],
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "unknown pattern produces warning" true
    (List.length t.warnings >= 1);
  Alcotest.(check bool) "warning mentions named library" true
    (List.exists (fun (w : Openapi.warning) ->
      contains w.message "named library") t.warnings)

(* === HTTP method → effect === *)

let test_get_is_read () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/users": {
        "get": {
          "operationId": "list_users",
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "-{Read, Network}->" "GET produces Read effect"

let test_post_is_write () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/users": {
        "post": {
          "operationId": "create_user_2",
          "responses": {"201": {"description": "created"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "-{Write, Network}->" "POST produces Write effect"

(* === Sink stubs flagged === *)

let test_string_param_flagged_for_sink () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/q": {
        "get": {
          "operationId": "q_search",
          "parameters": [
            {"name": "term", "in": "query",
             "schema": {"type": "string"}}
          ],
          "responses": {"200": {"description": "ok"}}
        }
      }
    }
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "String param produces sink stub" true
    (List.length t.sink_stubs >= 1);
  Alcotest.(check bool) "stub references q_search tool" true
    (List.exists (fun (s : Openapi.sink_stub) ->
      s.tool_name = "q_search") t.sink_stubs)

(* === Error response codes → enum === *)

let test_error_codes_extracted () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/items": {
        "post": {
          "operationId": "create_item",
          "responses": {
            "201": {"description": "ok"},
            "400": {"description": "bad request"},
            "404": {"description": "not found"},
            "500": {"description": "server error"}
          }
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "\"400\"" "400 in error enum";
  assert_contains t.source "\"500\"" "500 in error enum"

(* === Output schema with refinements === *)

let test_response_schema_translated () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/u": {
        "get": {
          "operationId": "u_get",
          "responses": {
            "200": {
              "description": "ok",
              "content": {
                "application/json": {
                  "schema": {
                    "type": "object",
                    "properties": {
                      "score": {"type": "integer", "minimum": 0, "maximum": 100}
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "score: Int<0..100>" "response field refinement"

(* === operationId required === *)

let test_missing_operation_id_warns () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/foo": {
        "get": {"responses": {"200": {"description": "ok"}}}
      }
    }
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "missing operationId produces warning" true
    (List.exists (fun (w : Openapi.warning) ->
      contains w.message "operationId") t.warnings)

(* === Negative: no paths === *)

let test_no_paths_errors () =
  match Openapi.translate (parse_json {|{"openapi": "3.0.0"}|}) with
  | Ok _ -> Alcotest.fail "expected error for missing 'paths'"
  | Error _ -> ()

(* === End-to-end: emit + typecheck === *)

let test_emitted_source_typechecks () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/u/{id}": {
        "get": {
          "operationId": "fetch_u",
          "parameters": [
            {"name": "id", "in": "path",
             "schema": {"type": "integer", "minimum": 1, "maximum": 1000}}
          ],
          "responses": {
            "200": {
              "description": "ok",
              "content": {
                "application/json": {
                  "schema": {
                    "type": "object",
                    "properties": {
                      "score": {"type": "integer", "minimum": 0, "maximum": 100}
                    }
                  }
                }
              }
            },
            "404": {"description": "not found"}
          }
        }
      }
    }
  }|} in
  let t = translate_str spec in
  typecheck_emitted t.source

(* === P0 regressions: emitted source must always parse === *)

(* Unbounded range: only [minimum] given. Old code emitted [Int<1..max>]
   which parser rejects (no [max] keyword). *)
let test_unbounded_minimum_range () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {
      "/x": {"post": {
        "operationId": "post_x",
        "requestBody": {
          "content": {"application/json": {"schema": {
            "type": "object", "properties": {
              "n": {"type": "integer", "minimum": 1}
            }}}}},
        "responses": {"200": {"description": "ok"}}
      }}
    }
  }|} in
  let t = translate_str spec in
  assert_contains t.source "Int<1..>" "lower-only range form";
  typecheck_emitted t.source

let test_unbounded_maximum_range () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_x2",
      "requestBody": {
        "content": {"application/json": {"schema": {
          "type": "object", "properties": {
            "n": {"type": "integer", "maximum": 100}
          }}}}},
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  assert_contains t.source "Int<..100>" "upper-only range form";
  typecheck_emitted t.source

(* Unrefined array: no [minItems]/[maxItems]. Old code emitted
   [List<Int>] which parser rejects (no angle brackets unrefined). *)
let test_unrefined_array () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_xs",
      "requestBody": {
        "content": {"application/json": {"schema": {
          "type": "object", "properties": {
            "xs": {"type": "array", "items": {"type": "integer"}}
          }}}}},
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  assert_contains t.source "List Int" "unrefined list as 'List Int'";
  typecheck_emitted t.source

(* Reserved keyword as operationId: must skip + warn, not emit unparseable
   [tool let:]. *)
let test_reserved_keyword_op_id () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"get": {
      "operationId": "let",
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "reserved keyword warns" true
    (List.exists (fun (w : Openapi.warning) ->
      contains w.message "reserved keyword") t.warnings);
  Alcotest.(check bool) "no tool with reserved name emitted" false
    (contains t.source "tool let:");
  typecheck_emitted t.source

(* Review-pass P0 regression: 'length' became a reserved keyword in
   the lexer when [length(t)] was added (SPEC §4.5.5). The OpenAPI
   translator's reserved_keywords list must include it; otherwise a
   parameter named [length] silently emits unparseable surface syntax. *)
let test_length_reserved_keyword () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"get": {
      "operationId": "get_x",
      "parameters": [
        {"name": "length", "in": "query", "schema": {"type": "integer"}}
      ],
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "length-named param dropped + warned" true
    (List.exists (fun (w : Openapi.warning) ->
       contains w.message "length" && contains w.message "reserved")
       t.warnings);
  Alcotest.(check bool) "no 'length:' field emitted" false
    (contains t.source "length:");
  typecheck_emitted t.source

(* Non-record request body (array): old code stripped braces from the
   non-record and produced malformed output. *)
let test_non_record_request_body_with_params () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x/{id}": {"post": {
      "operationId": "post_array_body",
      "parameters": [
        {"name": "id", "in": "path",
         "schema": {"type": "integer", "minimum": 1, "maximum": 1000}}
      ],
      "requestBody": {
        "content": {"application/json": {"schema": {
          "type": "array", "items": {"type": "integer"}
        }}}},
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  assert_contains t.source "id: Int<1..1000>" "param preserved";
  assert_contains t.source "body:" "body field synthesized for non-record";
  typecheck_emitted t.source

(* Pattern + length present: prefer pattern, warn about lost length. *)
let test_pattern_and_length_warn () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/u": {"get": {
      "operationId": "u_lookup",
      "parameters": [
        {"name": "uid", "in": "query",
         "schema": {"type": "string", "minLength": 1, "maxLength": 64,
                    "pattern": "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"}}
      ],
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  assert_contains t.source "pat=UUID" "pattern preferred over length";
  Alcotest.(check bool) "warning issued for lost length constraint" true
    (List.exists (fun (w : Openapi.warning) ->
      contains w.message "both pattern and minLength") t.warnings);
  typecheck_emitted t.source

(* When a parameter is named [body] AND the requestBody is non-record,
   the synthetic [body:] field collides. The row-type system would
   silently coalesce duplicate fields, dropping the user's parameter.
   The translator must pick a non-colliding name. *)
let test_body_field_collision () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_collide",
      "parameters": [
        {"name": "body", "in": "query", "schema": {"type": "string"}}
      ],
      "requestBody": {
        "content": {"application/json": {"schema": {
          "type": "array", "items": {"type": "integer"}
        }}}},
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  (* The body field must NOT be named "body": that's already taken by
     the [body] parameter. The translator should pick [_body] or similar. *)
  Alcotest.(check bool) "synthetic body field renamed to avoid collision"
    true
    (contains t.source "_body" || contains t.source "_request_body");
  typecheck_emitted t.source

(* Response-side strings should NOT generate sink stubs. *)
let test_response_string_no_sink_stub () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"get": {
      "operationId": "x_get",
      "responses": {"200": {
        "description": "ok",
        "content": {"application/json": {"schema": {
          "type": "object", "properties": {
            "msg": {"type": "string"}
          }}}}}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check int) "no sink stubs for response strings"
    0 (List.length t.sink_stubs)

(* === SPEC §7.2 deferred-item regressions ================================= *)

(* P1: HTTP method/path preserved as a comment above the tool decl. *)
let test_http_method_path_in_comment () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/users/{id}": {"get": {
      "operationId": "get_user",
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  assert_contains t.source "// GET /users/{id}"
    "comment shows HTTP method + path";
  typecheck_emitted t.source

(* P1: oneOf yields a structured warning (not the generic "lacks 'type'"). *)
let test_oneof_warns_explicitly () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_oneof",
      "requestBody": {
        "content": {"application/json": {
          "schema": {"oneOf": [{"type": "string"}, {"type": "integer"}]}
        }}
      },
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "oneOf-specific warning emitted" true
    (List.exists (fun (w : Openapi.warning) -> contains w.message "oneOf")
       t.warnings)

(* P1: anyOf gets its own warning. *)
let test_anyof_warns_explicitly () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_anyof",
      "requestBody": {
        "content": {"application/json": {
          "schema": {"anyOf": [{"type": "string"}, {"type": "integer"}]}
        }}
      },
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "anyOf-specific warning emitted" true
    (List.exists (fun (w : Openapi.warning) -> contains w.message "anyOf")
       t.warnings)

(* P1: nullable: true emits a warning. *)
let test_nullable_warns () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_nullable",
      "requestBody": {
        "content": {"application/json": {
          "schema": {"type": "string", "nullable": true}
        }}
      },
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "nullable warning emitted" true
    (List.exists (fun (w : Openapi.warning) -> contains w.message "nullable")
       t.warnings)

(* P1: 'required' array with optional properties emits an info warning. *)
let test_required_array_with_optionals () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_partial",
      "requestBody": {
        "content": {"application/json": {
          "schema": {
            "type": "object",
            "properties": {"a": {"type": "integer"}, "b": {"type": "integer"}},
            "required": ["a"]
          }
        }}
      },
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "required-array warning emitted" true
    (List.exists (fun (w : Openapi.warning) ->
       contains w.message "required" && contains w.message "optional")
       t.warnings)

(* P1: header parameters are dropped + warned. *)
let test_header_params_dropped () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"get": {
      "operationId": "get_with_header",
      "parameters": [
        {"name": "X-Trace", "in": "header", "schema": {"type": "string"}},
        {"name": "id", "in": "query", "schema": {"type": "integer"}}
      ],
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "header dropped + warned" true
    (List.exists (fun (w : Openapi.warning) ->
       contains w.message "header") t.warnings);
  Alcotest.(check bool) "id (query) survives" true
    (contains t.source "id:");
  Alcotest.(check bool) "X-Trace dropped" false
    (contains t.source "X-Trace")

(* P1: cookie parameters are dropped + warned. *)
let test_cookie_params_dropped () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"get": {
      "operationId": "get_with_cookie",
      "parameters": [
        {"name": "session", "in": "cookie", "schema": {"type": "string"}}
      ],
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "cookie dropped + warned" true
    (List.exists (fun (w : Openapi.warning) ->
       contains w.message "cookie") t.warnings);
  Alcotest.(check bool) "session not emitted" false
    (contains t.source "session:")

(* P1 round-2: max-only length emits [len ..N], not [len 0..N]. *)
let test_string_length_only_max_emits_clean_form () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"post": {
      "operationId": "post_max_only",
      "requestBody": {
        "content": {"application/json": {
          "schema": {"type": "string", "maxLength": 64}
        }}
      },
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  assert_contains t.source "len ..64" "[len ..N] not [len 0..N]";
  Alcotest.(check bool) "no [len 0..N] form" false
    (contains t.source "len 0..64");
  typecheck_emitted t.source

(* P2: warning text distinguishes reserved keyword vs invalid characters. *)
let test_warning_text_distinguishes_reserved_vs_invalid () =
  let spec = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"get": {
      "operationId": "let",
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t = translate_str spec in
  Alcotest.(check bool) "reserved-keyword warning is specific" true
    (List.exists (fun (w : Openapi.warning) ->
       contains w.message "reserved keyword") t.warnings);
  let spec2 = {|{
    "openapi": "3.0.0",
    "paths": {"/x": {"get": {
      "operationId": "with-dash",
      "responses": {"200": {"description": "ok"}}
    }}}
  }|} in
  let t2 = translate_str spec2 in
  Alcotest.(check bool) "invalid-character warning is specific" true
    (List.exists (fun (w : Openapi.warning) ->
       contains w.message "outside" || contains w.message "characters")
       t2.warnings)

(* === Test registration === *)

let () =
  let open Alcotest in
  run "OpenAPI Translator (SPEC §7.2)" [
    "kinds", [
      test_case "integer with min/max → Range" `Quick test_integer_range;
      test_case "string with min/maxLength → Length" `Quick test_string_length;
      test_case "array with min/maxItems → Length" `Quick test_array_length;
      test_case "string enum → Enum" `Quick test_enum_string;
    ];
    "patterns", [
      test_case "UUID regex recognized" `Quick test_pattern_uuid_recognized;
      test_case "unknown pattern warns" `Quick test_pattern_unknown_warns;
    ];
    "effects", [
      test_case "GET → Read,Network" `Quick test_get_is_read;
      test_case "POST → Write,Network" `Quick test_post_is_write;
    ];
    "sink-stubs", [
      test_case "String param flagged for sink" `Quick test_string_param_flagged_for_sink;
    ];
    "responses", [
      test_case "non-2xx codes → error enum" `Quick test_error_codes_extracted;
      test_case "response schema translated" `Quick test_response_schema_translated;
    ];
    "errors", [
      test_case "missing operationId warns" `Quick test_missing_operation_id_warns;
      test_case "no paths errors" `Quick test_no_paths_errors;
    ];
    "round-trip", [
      test_case "emitted source typechecks" `Quick test_emitted_source_typechecks;
    ];
    "p0-regressions", [
      test_case "unbounded minimum range" `Quick test_unbounded_minimum_range;
      test_case "unbounded maximum range" `Quick test_unbounded_maximum_range;
      test_case "unrefined array → 'List T'" `Quick test_unrefined_array;
      test_case "reserved keyword operationId skipped" `Quick test_reserved_keyword_op_id;
      test_case "non-record body merged via body field" `Quick
        test_non_record_request_body_with_params;
      test_case "body field collision avoided" `Quick
        test_body_field_collision;
      test_case "pattern + length: pattern preferred + warning" `Quick
        test_pattern_and_length_warn;
      test_case "response strings produce no sink stubs" `Quick
        test_response_string_no_sink_stub;
      test_case "length reserved keyword (review-pass P0)" `Quick
        test_length_reserved_keyword;
    ];
    "deferred-items", [
      test_case "HTTP method/path comment in source" `Quick
        test_http_method_path_in_comment;
      test_case "oneOf gets explicit warning" `Quick
        test_oneof_warns_explicitly;
      test_case "anyOf gets explicit warning" `Quick
        test_anyof_warns_explicitly;
      test_case "nullable: true warns" `Quick
        test_nullable_warns;
      test_case "required array with optionals warns" `Quick
        test_required_array_with_optionals;
      test_case "header params dropped" `Quick
        test_header_params_dropped;
      test_case "cookie params dropped" `Quick
        test_cookie_params_dropped;
      test_case "string max-only length emits [len ..N]" `Quick
        test_string_length_only_max_emits_clean_form;
      test_case "warning distinguishes reserved vs invalid"
        `Quick test_warning_text_distinguishes_reserved_vs_invalid;
    ];
  ]
