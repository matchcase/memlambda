(** Unit tests for the [--serve-tools] host bridge codec ([Bridge]).

    The Python integration test (agent/test_real_exec.py) drives the full
    binary over stdio; these tests pin the wire format and the reply-decoding
    rules (request shape, ok/error/protocol classification, and id
    correlation), so a protocol regression fails here, in-process. *)

open Lambda_rtool

let json_eq = Alcotest.testable
  (fun fmt j -> Format.pp_print_string fmt (Yojson.Basic.to_string j))
  (fun a b -> Yojson.Basic.to_string a = Yojson.Basic.to_string b)

(* --- request encoding --- *)

let test_encode_request () =
  let req = Bridge.encode_request ~id:7 ~tool:"run_query"
      ~arg_json:(`Assoc [("sql", `String "SELECT 1")]) in
  let expected : Yojson.Basic.t = `Assoc [
    ("type", `String "tool_call");
    ("id", `Int 7);
    ("tool", `String "run_query");
    ("args", `List [`Assoc [("sql", `String "SELECT 1")]]);
  ] in
  Alcotest.check json_eq "request matches the documented wire shape"
    expected req

let test_encode_request_arg_wrapped_in_array () =
  (* The single λ-RTool argument is always the sole element of [args]. *)
  let req = Bridge.encode_request ~id:0 ~tool:"add" ~arg_json:(`Int 42) in
  match req with
  | `Assoc fields ->
    (match List.assoc_opt "args" fields with
     | Some (`List [`Int 42]) -> ()
     | other -> Alcotest.failf "args not a one-element array: %s"
                  (Yojson.Basic.to_string
                     (Option.value other ~default:`Null)))
  | _ -> Alcotest.fail "request must be a JSON object"

(* --- reply decoding --- *)

let parse = Yojson.Basic.from_string

let test_decode_ok () =
  match Bridge.decode_reply ~expected_id:0 (parse {|{"id":0,"ok":{"sum":7}}|}) with
  | Bridge.Reply_ok (`Assoc [("sum", `Int 7)]) -> ()
  | _ -> Alcotest.fail "expected Reply_ok carrying the payload"

let test_decode_ok_without_id () =
  (* An [id]-less reply is accepted (the loop reads one reply per request). *)
  match Bridge.decode_reply ~expected_id:3 (parse {|{"ok":true}|}) with
  | Bridge.Reply_ok (`Bool true) -> ()
  | _ -> Alcotest.fail "expected Reply_ok for id-less reply"

let test_decode_error_string () =
  match Bridge.decode_reply ~expected_id:1 (parse {|{"id":1,"error":"boom"}|}) with
  | Bridge.Reply_error "boom" -> ()
  | _ -> Alcotest.fail "expected Reply_error \"boom\""

let test_decode_error_nonstring () =
  (* A non-string error payload is stringified rather than dropped. *)
  match Bridge.decode_reply ~expected_id:1 (parse {|{"id":1,"error":{"code":42}}|}) with
  | Bridge.Reply_error s ->
    Alcotest.(check bool) "carries the json error payload" true
      (s = {|{"code":42}|})
  | _ -> Alcotest.fail "expected Reply_error for non-string error"

let test_decode_id_mismatch_is_protocol () =
  match Bridge.decode_reply ~expected_id:0 (parse {|{"id":9,"ok":1}|}) with
  | Bridge.Reply_protocol msg ->
    Alcotest.(check bool) "names the id desync" true
      (try ignore (Str.search_forward (Str.regexp "desync") msg 0); true
       with Not_found -> false)
  | _ -> Alcotest.fail "id mismatch must be a protocol violation"

let test_decode_missing_keys_is_protocol () =
  match Bridge.decode_reply ~expected_id:0 (parse {|{"id":0}|}) with
  | Bridge.Reply_protocol _ -> ()
  | _ -> Alcotest.fail "reply with neither ok nor error must be a protocol error"

let test_decode_nonobject_is_protocol () =
  match Bridge.decode_reply ~expected_id:0 (parse {|[1,2,3]|}) with
  | Bridge.Reply_protocol _ -> ()
  | _ -> Alcotest.fail "non-object reply must be a protocol error"

let test_roundtrip_id_correlation () =
  (* Encode a request, then a reply echoing its id decodes cleanly. *)
  let id = 5 in
  let req = Bridge.encode_request ~id ~tool:"t" ~arg_json:`Null in
  let reply_id =
    match req with
    | `Assoc fields ->
      (match List.assoc_opt "id" fields with Some (`Int n) -> n | _ -> -1)
    | _ -> -1
  in
  let reply = Printf.sprintf {|{"id":%d,"ok":"done"}|} reply_id in
  match Bridge.decode_reply ~expected_id:id (parse reply) with
  | Bridge.Reply_ok (`String "done") -> ()
  | _ -> Alcotest.fail "round-trip id correlation failed"

let () =
  Alcotest.run "bridge" [
    "encode", [
      Alcotest.test_case "request wire shape" `Quick test_encode_request;
      Alcotest.test_case "arg wrapped in one-element array" `Quick
        test_encode_request_arg_wrapped_in_array;
    ];
    "decode", [
      Alcotest.test_case "ok payload" `Quick test_decode_ok;
      Alcotest.test_case "ok without id" `Quick test_decode_ok_without_id;
      Alcotest.test_case "error string" `Quick test_decode_error_string;
      Alcotest.test_case "error non-string stringified" `Quick
        test_decode_error_nonstring;
      Alcotest.test_case "id mismatch -> protocol" `Quick
        test_decode_id_mismatch_is_protocol;
      Alcotest.test_case "missing ok/error -> protocol" `Quick
        test_decode_missing_keys_is_protocol;
      Alcotest.test_case "non-object -> protocol" `Quick
        test_decode_nonobject_is_protocol;
    ];
    "roundtrip", [
      Alcotest.test_case "id correlation" `Quick test_roundtrip_id_correlation;
    ];
  ]
