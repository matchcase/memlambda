(* §5.1: Append-only log. *)

open Neodymem_core

let magic = "NEODYMEM\x00\x01"  (* 10 bytes *)

type header = {
  epoch_ns   : int64;
  created_at : int64;
  compat_min : int;   (* u8 in serialized form *)
  compat_max : int;   (* u8 *)
  reserved   : int;   (* u16; zero-filled *)
} [@@deriving bin_io, sexp]

(* §14.4 / I-BRAND-2: belief-context tag carried on [L_label_update].

   Spec NEODYMEM.md:1336 gates the Real-context-cleanliness check on
   [Belief.context_of bid].  Beliefs themselves carry no structural
   context tag ([Id.belief_id] is an opaque ULID string), so the
   replay path cannot derive context from the bid alone.  Mirroring
   the [Atms_types.assumption_source] precedent (a Hypothetical
   assumption carries [Hypothetical of context_id] inline), the log
   entry that installs a label carries the belief's context explicitly:
   [Bc_real] for Real-context labels, [Bc_hypothetical c] for what-if
   rollouts in context [c].  The live writer captures this at emit
   time; the replay path reads it from the payload, so no global
   [bid → context] registry is needed. *)
type belief_ctx =
  | Bc_real
  | Bc_hypothetical of Id.context_id
[@@deriving bin_io]

(* Log entry payload constructors per §5.1.

   Layering note: [Log] lives in the [store] library, which depends only
   on [core] + [atms].  Spec NEODYMEM.md:1223 names typed wrappers from
   higher layers ([Skill.serializable], [Procedural.mop_serializable],
   [Defaults.def_serializable]) for the *_register payloads; those are
   not reachable from [store] without an upward dependency, so this
   module ships them as [bytes] whose contract is "bin_prot-encoded
   form of the spec-named serializable, produced by the emitting layer
   and decoded on read by the same".  Each emitter must use the named
   serializer ([Skill.bin_writer_serializable], etc.), and replay-time
   schema check happens at the call site that decodes the bytes.

   In-core types ([Neo_d.event], [Neo_d.fluent], [Audit.event_serializable])
   are typed inline per spec; those carriers don't cross the layer
   boundary. *)
type payload =
  | L_event           of Neo_d.event
  | L_fluent_init     of { fluent: Neo_d.fluent;
                           by:     Id.event_id;
                           at:     Time.t }
  | L_fluent_term     of { fluent: Neo_d.fluent;
                           by:     Id.event_id;
                           at:     Time.t }
  | L_assumption      of Atms_types.assumption
  | L_label_update    of { bid: Id.belief_id;
                           lab: Atms_types.label;
                           ctx: belief_ctx  (* §14.4 / I-BRAND-2; see above. *) }
  | L_retract         of { aid: Atms_types.assumption_id;
                           reason: string;
                           at: Time.t  (* §14.4 / I-SKL-7': logged clock value used
                                          for both nogood.at and deferred_row.deadline
                                          on replay so the live and replay paths
                                          produce byte-equal persisted state. *) }
  | L_episode_begin   of Id.episode_id * string * Id.context_id
  | L_episode_end     of Id.episode_id * bytes
                         (* bytes = bin_prot of [Procedural.outcome_serializable];
                            see layering note above; the encode path is
                            [Episode.outcome_to_bytes]. *)
  | L_skill_register  of bytes
                         (* bytes = bin_prot of [Skill.serializable] *)
  | L_mop_register    of bytes
                         (* bytes = bin_prot of [Procedural.mop_serializable] *)
  | L_default_register of bytes
                         (* bytes = bin_prot of [Defaults.def_serializable] *)
  | L_classification  of { instance: Id.entity_id; concept: string }
  | L_mid_bind        of { mid: Id.memory_id; bid: Id.belief_id }
  | L_audit           of Audit.event_serializable
  | L_api_remember    of bytes
                         (* bytes = bin_prot of the [api] layer's
                            [Api_remember_payload.t]: carries the
                            memory_id, its minted assumption (aid +
                            source + confidence + introduced_at), the
                            Ec event content (event_id, fluent pattern,
                            kind, value, ctx), and the verbatim content
                            text used to re-embed for ANN re-indexing.
                            Layering note (mirrors L_skill_register etc.,
                            §5.1): [store] depends only on [core] + [atms]
                            and cannot reference [Fluent_pattern]/[Ec],
                            so the API-owned record is shipped as bytes
                            produced + decoded by the [api] layer. *)
  | L_episode_begin_v2 of { eid      : Id.episode_id;
                            name     : string;
                            ctx      : Id.context_id;
                            started  : Time.t;
                            mop_inst : bytes option }
                         (* Additive v2 episode begin record: preserves
                            full [started] (ns + seq) and serialized
                            [mop_inst] across daemon restart without
                            changing existing constructor tags (0..14). *)
  | L_episode_attach_event of { eid      : Id.episode_id;
                                event_id : Id.event_id }
                         (* Additive episode event-attachment record so
                            open episodes retain their attached events
                            across reopen. *)
[@@deriving bin_io]

(* Log handle.  Owns the file descriptor and current offset.  Single-
   writer per substrate per the §19.3 concurrency model. *)
type t = {
  mutable fd   : Unix.file_descr;
  mutable size : int64;
  path         : string;
}

(* CRC-32 (IEEE 802.3 / zlib polynomial 0xEDB88320), table-driven.

   §5.1 entry framing: the on-wire CRC covers the bin_prot-encoded
   payload bytes (NOT the [len] field).  Reader recomputes and aborts
   replay on mismatch (I-LOG-1).  Failing loudly here matters because
   the previous M0 stub used XOR; that masks single-bit corruption
   the way no real checksum should. *)

let crc32_table : int32 array =
  let t = Array.make 256 0l in
  for i = 0 to 255 do
    let c = ref (Int32.of_int i) in
    for _ = 0 to 7 do
      if Int32.logand !c 1l <> 0l then
        c := Int32.logxor (Int32.shift_right_logical !c 1) 0xEDB88320l
      else
        c := Int32.shift_right_logical !c 1
    done;
    t.(i) <- !c
  done;
  t

let crc32_bytes b =
  let crc = ref 0xFFFFFFFFl in
  Bytes.iter (fun c ->
    let idx =
      Int32.to_int
        (Int32.logand
           (Int32.logxor !crc (Int32.of_int (Char.code c)))
           0xFFl)
    in
    crc := Int32.logxor (Int32.shift_right_logical !crc 8) crc32_table.(idx)
  ) b;
  Int32.logxor !crc 0xFFFFFFFFl

let header_size = 8 + 8 + 1 + 1 + 2  (* epoch_ns + created_at + compat_min + compat_max + reserved *)

(* {1 Short-write-safe write helpers.}

   POSIX [write(2)] on a regular file is permitted to return a partial
   count (signal interruption, near-full disk, cgroup throttling).  A
   silent short write would split a frame across the recovery boundary
   the next CRC check would never recompute, so we loop until every
   requested byte has landed, treating EINTR as transparent retry. *)

let rec write_all_bytes fd b pos len =
  if len = 0 then ()
  else
    match Unix.write fd b pos len with
    | exception Unix.Unix_error (Unix.EINTR, _, _) ->
        write_all_bytes fd b pos len
    | 0 ->
        (* zero-byte writes on a regular fd are a "no progress" signal;
           bail rather than spin. *)
        raise (Unix.Unix_error (Unix.EIO, "Log.write_all_bytes", ""))
    | n -> write_all_bytes fd b (pos + n) (len - n)

let rec write_all_substring fd s pos len =
  if len = 0 then ()
  else
    match Unix.write_substring fd s pos len with
    | exception Unix.Unix_error (Unix.EINTR, _, _) ->
        write_all_substring fd s pos len
    | 0 ->
        raise (Unix.Unix_error (Unix.EIO, "Log.write_all_substring", ""))
    | n -> write_all_substring fd s (pos + n) (len - n)

let write_header fd ~epoch_ns ~created_at =
  write_all_substring fd magic 0 (String.length magic);
  let buf = Bytes.create header_size in
  Bytes.set_int64_be buf 0 epoch_ns;
  Bytes.set_int64_be buf 8 created_at;
  Bytes.set_uint8 buf 16 1;  (* compat_min *)
  Bytes.set_uint8 buf 17 1;  (* compat_max *)
  Bytes.set_uint16_be buf 18 0;
  write_all_bytes fd buf 0 (Bytes.length buf)

let create ~path =
  let fd = Unix.openfile path
    [Unix.O_RDWR; Unix.O_CREAT; Unix.O_EXCL] 0o600 in
  let now_ns = Int64.of_float (Unix.gettimeofday () *. 1e9) in
  write_header fd ~epoch_ns:now_ns ~created_at:now_ns;
  (* Flush the header durably so a crash right after [init] leaves a
     well-formed (replayable) log rather than a zero-length file. *)
  (try Unix.fsync fd with Unix.Unix_error (Unix.EINVAL, _, _) -> ());
  let size = Unix.LargeFile.lseek fd 0L Unix.SEEK_END in
  { fd; size; path }

(* §5.1: magic / compat-header validation.

   Spec NEODYMEM.md:1210/1221: the 10-byte magic "NEODYMEM\0\1" carries
   the MAJOR format version in its last byte; old readers MUST reject a
   log whose MAJOR differs (a hard break, Bin_prot would otherwise
   mis-decode silently).  This helper reads the magic + header block
   back and validates it.  [write_header] (used by [create]) never
   read it back before; a corrupt or wrong-version header would only
   surface as a CRC failure on the first frame, never as the precise
   "wrong magic" diagnostic an operator needs. *)
exception Bad_magic of { expected : string; got : string }
exception Bad_compat of { compat_min : int; compat_max : int; reader : int }

(* The minor version this reader writes / can decode (compat_max in
   [write_header]).  Bumping a new constructor on [payload] is additive;
   old readers reject on an unknown bin_prot tag rather than mis-decode. *)
let reader_minor = 1

let validate_header (fd : Unix.file_descr) : unit =
  let _ = Unix.LargeFile.lseek fd 0L Unix.SEEK_SET in
  let mlen = String.length magic in
  let mbuf = Bytes.create mlen in
  let rec fill at =
    if at >= mlen then ()
    else
      let r = Unix.read fd mbuf at (mlen - at) in
      if r <= 0 then raise (Bad_magic { expected = magic; got = "" })
      else fill (at + r)
  in
  fill 0;
  let got = Bytes.to_string mbuf in
  if not (String.equal got magic) then
    raise (Bad_magic { expected = magic; got });
  (* Read the fixed header block and check the minor-version window: a
     log written by a newer minor (compat_min > reader) is rejected. *)
  let hbuf = Bytes.create header_size in
  let rec fillh at =
    if at >= header_size then ()
    else
      let r = Unix.read fd hbuf at (header_size - at) in
      if r <= 0 then raise (Bad_compat
        { compat_min = -1; compat_max = -1; reader = reader_minor })
      else fillh (at + r)
  in
  fillh 0;
  let compat_min = Bytes.get_uint8 hbuf 16 in
  let compat_max = Bytes.get_uint8 hbuf 17 in
  if compat_min > reader_minor then
    raise (Bad_compat { compat_min; compat_max; reader = reader_minor })

let open_existing ~path =
  let fd = Unix.openfile path [Unix.O_RDWR] 0o600 in
  (validate_header fd);
  let size = Unix.LargeFile.lseek fd 0L Unix.SEEK_END in
  { fd; size; path }

let close t = Unix.close t.fd

(* §5.3: flush durably.  Acknowledged writes must survive a crash, so
   the writer thread calls [fsync] after an append batch (and [create]
   after the header) per the [--sync] policy.  Prefer [fdatasync] (no
   metadata flush) where available; OCaml's Unix exposes only [fsync],
   which is the conservative choice. *)
let fsync t =
  (try Unix.fsync t.fd
   with Unix.Unix_error (Unix.EINVAL, _, _) -> ()
      (* some filesystems / pipes reject fsync; treat as best-effort *))

(* {1 Bin_prot encode helpers.}

   [bin_dump] produces a [Bigstring]; we materialize to [Bytes] so the
   crc32 + Unix.write paths can use plain byte buffers without
   pulling in [bigstring-unix]. *)

let payload_to_bytes (p : payload) : Bytes.t =
  let buf = Bin_prot.Utils.bin_dump bin_writer_payload p in
  let n = Bin_prot.Common.buf_len buf in
  let b = Bytes.create n in
  Bin_prot.Common.blit_buf_bytes buf b ~len:n;
  b

let payload_of_bytes (b : Bytes.t) : payload =
  let n = Bytes.length b in
  let buf = Bin_prot.Common.create_buf n in
  Bin_prot.Common.blit_bytes_buf b buf ~len:n;
  let pos_ref = ref 0 in
  bin_read_payload buf ~pos_ref

(* {1 Append.}

   Frame layout per spec at top of this module:
     [u32 BE len][u32 BE crc32][bin_prot payload]

   Returns the offset of the appended frame's start (header offset, so
   callers / [last_indexed_offset] consumers see a stable address). *)

let frame_header_size = 4 + 4   (* len + crc32 *)

let append (t : t) (p : payload) : int64 =
  let payload_bytes = payload_to_bytes p in
  let n = Bytes.length payload_bytes in
  let crc = crc32_bytes payload_bytes in
  let header = Bytes.create frame_header_size in
  Bytes.set_int32_be header 0 (Int32.of_int n);
  Bytes.set_int32_be header 4 crc;
  let off = t.size in
  let _ = Unix.LargeFile.lseek t.fd off Unix.SEEK_SET in
  write_all_bytes t.fd header 0 frame_header_size;
  write_all_bytes t.fd payload_bytes 0 n;
  t.size <- Int64.add t.size
              (Int64.of_int (frame_header_size + n));
  off

(* {1 Read helpers.}

   Read exactly [n] bytes at offset [off]; returns [None] if EOF
   short-circuits or any read fails (treated as "log ends here"). *)

let read_at (fd : Unix.file_descr) (off : int64) (n : int) : Bytes.t option =
  try
    let _ = Unix.LargeFile.lseek fd off Unix.SEEK_SET in
    let b = Bytes.create n in
    let rec fill at =
      if at >= n then ()
      else
        let r = Unix.read fd b at (n - at) in
        if r <= 0 then raise Exit
        else fill (at + r)
    in
    fill 0;
    Some b
  with _ -> None

(* Header magic + epoch_ns block consumed by [create]. *)
let body_start_offset =
  Int64.of_int (String.length magic + header_size)

(* Try to read one frame at [off]; returns [Some (next_off, payload)]
   if the frame is fully present + CRC-valid; [None] otherwise. *)
let read_frame (fd : Unix.file_descr) ~(file_size : int64) (off : int64)
    : (int64 * payload) option =
  if Int64.compare off file_size >= 0 then None
  else
    let header_off = off in
    match read_at fd header_off frame_header_size with
    | None -> None
    | Some hdr ->
        let len  = Int32.to_int (Bytes.get_int32_be hdr 0) in
        let crc  = Bytes.get_int32_be hdr 4 in
        if len < 0 || len > 1 lsl 28 then None  (* sanity *)
        else
          let payload_off =
            Int64.add header_off (Int64.of_int frame_header_size)
          in
          let frame_end =
            Int64.add payload_off (Int64.of_int len)
          in
          if Int64.compare frame_end file_size > 0 then None
          else match read_at fd payload_off len with
            | None -> None
            | Some payload_bytes ->
                if Int32.compare (crc32_bytes payload_bytes) crc <> 0 then
                  None
                else
                  (try Some (frame_end, payload_of_bytes payload_bytes)
                   with _ -> None)

(* {1 Replay.}

   Forward scan from header end; calls [f] for every valid frame.
   Stops at the first invalid/short frame.  The amount of trailing
   garbage (if any) is what [recover] truncates. *)

let replay (t : t) (f : payload -> unit) : unit =
  let rec loop off =
    match read_frame t.fd ~file_size:t.size off with
    | None -> ()
    | Some (next_off, p) ->
        f p;
        loop next_off
  in
  loop body_start_offset

(* {1 Recovery.}

   Forward scan from [body_start_offset], tracking the offset just
   past the last valid frame.  Any trailing bytes past that point are
   truncated.  The §5.4 bound ("at most [--log-recovery-scan-bytes]
   from end-of-file") is honoured by aborting if the trailing-tail
   distance exceeds [scan_bytes].

   Returns the number of bytes truncated (0 on a clean log). *)

exception Log_corrupt_unrecoverable of int64

let recover ?(scan_bytes : int = 64 * 1024 * 1024) (t : t) : int =
  let last_good_end = ref body_start_offset in
  let rec loop off =
    match read_frame t.fd ~file_size:t.size off with
    | None -> ()
    | Some (next_off, _) ->
        last_good_end := next_off;
        loop next_off
  in
  loop body_start_offset;
  let trailing64 = Int64.sub t.size !last_good_end in
  if Int64.compare trailing64 (Int64.of_int scan_bytes) > 0 then
    raise (Log_corrupt_unrecoverable t.size);
  let trailing = Int64.to_int trailing64 in
  if trailing > 0 then begin
    Unix.LargeFile.ftruncate t.fd !last_good_end;
    t.size <- !last_good_end
  end;
  trailing
