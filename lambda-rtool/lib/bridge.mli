(** Codec for the [--serve-tools] host bridge; pure request/reply (de)coding,
    independent of the blocking stdio loop. See [bridge.ml] for the protocol. *)

(** Build the request line JSON for a tool call. [arg_json] is the already
    value-serialized single argument, placed as the sole element of [args]. *)
val encode_request :
  id:int -> tool:string -> arg_json:Yojson.Basic.t -> Yojson.Basic.t

(** The decoded outcome of a host reply line. *)
type reply =
  | Reply_ok of Yojson.Basic.t
  | Reply_error of string
  | Reply_protocol of string

(** Decode one host reply for the request with the given [expected_id]; a
    present-but-mismatched [id], a non-object, or a reply lacking both [ok]
    and [error] yields [Reply_protocol]. *)
val decode_reply : expected_id:int -> Yojson.Basic.t -> reply
