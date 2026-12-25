(* §16.3: JSON-RPC 2.0 client for CLI subcommands.

   Synchronous request/response over a Unix domain socket.  Each
   [call] opens a fresh connection (M10-D simple form); future M10-D.2
   could pool connections, but the CLI's one-shot use case doesn't
   benefit from pooling.  Every connection runs the §16.5 handshake
   before its first method call. *)

module J = Yojson.Safe

type t = {
  ic : in_channel;
  oc : out_channel;
  fd : Unix.file_descr;
  mutable next_id : int;
  agreed_version  : int;
}

let send_request t ~method_ ~params : (J.t, Neodymem_core.Neodymem_error.t) result =
  let id = t.next_id in
  t.next_id <- id + 1;
  let req = `Assoc [
    "jsonrpc", `String "2.0";
    "id", `Int id;
    "method", `String method_;
    "params", params;
  ] in
  output_string t.oc (J.to_string req);
  output_char t.oc '\n';
  (try flush t.oc
   with Sys_error _ ->
     raise Exit  (* server disappeared mid-write *));
  match
    try `Line (input_line t.ic) with
    | End_of_file -> `Eof
    | Sys_error msg -> `Sys_err msg
  with
  | `Eof ->
      Error (Neodymem_core.Neodymem_error.Index_corrupt
               { dbi = "client_recv";
                 detail = "EOF before response" })
  | `Sys_err msg ->
      Error (Neodymem_core.Neodymem_error.Index_corrupt
               { dbi = "client_recv"; detail = msg })
  | `Line line ->
      match try `Ok (J.from_string line) with Yojson.Json_error e -> `Bad e with
      | `Bad e ->
          Error (Neodymem_core.Neodymem_error.Extraction_invalid_schema
                   { detail = "json parse: " ^ e })
      | `Ok j ->
          match j with
          | `Assoc fs ->
              (match List.assoc_opt "result" fs, List.assoc_opt "error" fs with
               | Some result, _ -> Ok result
               | None, Some err_obj ->
                   (* Lossless decode via wire.error_of_yojson; rehydrates
                      structured payload from data fields rather than the
                      lossy of_jsonrpc_code path that returned skeletons. *)
                   (match Wire.error_of_yojson err_obj with
                    | Ok e -> Error e
                    | Error msg ->
                        Error (Neodymem_core.Neodymem_error.Extraction_invalid_schema
                                 { detail = "error: " ^ msg }))
               | _ ->
                   Error (Neodymem_core.Neodymem_error.Extraction_invalid_schema
                            { detail = "response: missing result/error" }))
          | _ ->
              Error (Neodymem_core.Neodymem_error.Extraction_invalid_schema
                       { detail = "response: not an object" })

let connect ~socket_path : (t, Neodymem_core.Neodymem_error.t) result =
  let fd = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  (try
    Unix.connect fd (Unix.ADDR_UNIX socket_path);
    let ic = Unix.in_channel_of_descr fd in
    let oc = Unix.out_channel_of_descr fd in
    let t0 = { ic; oc; fd; next_id = 1; agreed_version = 0 } in
    match send_request t0
            ~method_:"neodymem.hello"
            ~params:(`Assoc [
              "client_min_version", `Int 1;
              "client_max_version", `Int 1;
            ])
    with
    | Error e ->
        (try Unix.close fd with _ -> ());
        Error e
    | Ok (`Assoc fs) ->
        let agreed = match List.assoc_opt "agreed_version" fs with
          | Some (`Int n) -> n | _ -> 1 in
        Ok { t0 with agreed_version = agreed }
    | Ok _ ->
        (try Unix.close fd with _ -> ());
        Error (Neodymem_core.Neodymem_error.Extraction_invalid_schema
                 { detail = "handshake: result not an object" })
   with
   | Unix.Unix_error (e, fn, arg) ->
       (try Unix.close fd with _ -> ());
       Error (Neodymem_core.Neodymem_error.Index_corrupt
                { dbi = "client_connect";
                  detail = Printf.sprintf "%s(%s): %s" fn arg
                             (Unix.error_message e) }))

let close t =
  (try Unix.close t.fd with _ -> ())

let call t ~method_ ~params =
  send_request t ~method_ ~params
