(* §3.4 / §5.3: Snapshot file format with HMAC integrity.

   See snapshot.mli for the on-wire layout and design rationale.

   The HMAC primitive is HMAC-SHA256 via [Digestif.SHA256.hmac_*].
   We deliberately use SHA256 (not BLAKE2b's hmac variant) because
   the snapshot.key file is documented as "32 bytes of random" and
   HMAC-SHA256 with a 32-byte key is the standard choice; deployers
   integrating with key-management systems (Vault, KMS) get a
   familiar primitive. *)

type read_error =
  | Snapshot_too_short        of { observed_bytes: int; min_required: int }
  | Snapshot_signature_invalid of { detail: string }
  | Snapshot_io_error          of { detail: string }

let key_bytes_required = 32
let hmac_bytes         = 32   (* SHA256 output size *)
let header_bytes       = 4    (* u32 BE body_len *)

let min_file_bytes = header_bytes + hmac_bytes

(* Sanity ceiling on the [u32 BE body_len] header.  Without a cap, an
   attacker who can write a snapshot file could declare body_len near
   2^31 and force a multi-GiB [Bytes.create] before the HMAC check
   ever runs; a pre-MAC DoS vector.  1 GiB is comfortably above the
   §5.3 "snapshot of substrate state" working set; deployments that
   legitimately need larger snapshots can override at substrate
   construction.  Always also clamped against [Sys.max_string_length]
   so we never raise [Invalid_argument] from [Bytes.create]. *)
let default_max_body_bytes = 1 lsl 30   (* 1 GiB *)

let load_key ~path : (string, read_error) result =
  try
    let ic = open_in_bin path in
    let n = in_channel_length ic in
    if n <> key_bytes_required then begin
      close_in ic;
      Error (Snapshot_signature_invalid {
        detail = Printf.sprintf
          "key at %s has %d bytes; expected %d" path n key_bytes_required })
    end else begin
      let b = really_input_string ic n in
      close_in ic;
      Ok b
    end
  with Sys_error msg | Failure msg ->
    Error (Snapshot_io_error { detail = msg })

let hmac_of_body ~key (body : Bytes.t) : string =
  let st = Digestif.SHA256.hmac_init ~key in
  let st = Digestif.SHA256.hmac_feed_bytes st body in
  Digestif.SHA256.hmac_get st
  |> Digestif.SHA256.to_raw_string

(* {1 Write.}

   Build the body's HMAC, write [body_len][hmac][body].  We
   write atomically by going through a temp file + rename so a
   crash mid-write doesn't leave a half-written snapshot at [path]. *)

let write_signed ~path ~key ~body =
  let tmp = path ^ ".tmp" in
  (try Sys.remove tmp with _ -> ());
  let mac = hmac_of_body ~key body in
  let body_len = Bytes.length body in
  let oc = open_out_gen [Open_wronly; Open_creat; Open_excl; Open_binary]
             0o600 tmp in
  let header = Bytes.create header_bytes in
  Bytes.set_int32_be header 0 (Int32.of_int body_len);
  output_bytes oc header;
  output_string oc mac;
  output_bytes oc body;
  close_out oc;
  Sys.rename tmp path

(* {1 Read.}

   Constant-time-ish HMAC compare: the standard [String.equal] is OK
   here because (a) we're not in a network protocol where attackers
   probe digit-by-digit timing, and (b) digestif's HMAC output goes
   through an intermediate hash that destroys timing channels.  If
   future requirements demand a constant-time compare, swap in
   [Eqaf.equal]. *)

let read_signed ?(max_body_bytes = default_max_body_bytes)
    ~path ~key () : (Bytes.t, read_error) result =
  let body_cap =
    min max_body_bytes Sys.max_string_length
  in
  match
    try
      let ic = open_in_bin path in
      let total = in_channel_length ic in
      Ok (ic, total)
    with Sys_error msg ->
      Error (Snapshot_io_error { detail = msg })
  with
  | Error _ as e -> e
  | Ok (ic, total) ->
      if total < min_file_bytes then begin
        close_in ic;
        Error (Snapshot_too_short {
          observed_bytes = total;
          min_required   = min_file_bytes })
      end else
        let read_or_fail () =
          try
            let header = really_input_string ic header_bytes in
            let mac    = really_input_string ic hmac_bytes in
            let body_len_bytes =
              Bytes.unsafe_of_string header
            in
            let body_len =
              Int32.to_int (Bytes.get_int32_be body_len_bytes 0)
            in
            if body_len < 0 then
              Error (Snapshot_signature_invalid {
                detail = "negative body_len in header" })
            else if body_len > body_cap then
              (* Pre-MAC DoS guard: reject before [Bytes.create]
                 allocates an attacker-chosen quantity. *)
              Error (Snapshot_signature_invalid {
                detail = Printf.sprintf
                  "header body_len=%d exceeds cap of %d bytes \
                   (pre-MAC sanity check)"
                  body_len body_cap })
            else if body_len + hmac_bytes + header_bytes <> total then
              Error (Snapshot_signature_invalid {
                detail = Printf.sprintf
                  "header body_len=%d but file has %d bytes after header+mac"
                  body_len (total - header_bytes - hmac_bytes) })
            else begin
              let body = Bytes.create body_len in
              really_input ic body 0 body_len;
              let computed = hmac_of_body ~key body in
              if String.equal computed mac then Ok body
              else
                Error (Snapshot_signature_invalid {
                  detail = "HMAC mismatch" })
            end
          with End_of_file ->
            Error (Snapshot_signature_invalid {
              detail = "unexpected EOF before body fully read" })
        in
        let r = read_or_fail () in
        close_in ic;
        r
