(* §7.4 / I-ATMS-8: LMDB-backed cold backend for [Atms_deferred].

   Plugs in via [Atms_deferred.set_cold_backend] and persists the
   deferred-retract queue to the [pending_deferred_retracts] LMDB DBI.
   Per §7.4 every enqueue must hit cold *before* hot, so a crash between
   the two leaves cold authoritative and [resume_from_cold] rebuilds the
   in-RAM queue on next [Store.open].  This module provides the durable
   half of that contract; the [Atms_deferred] module orders the writes.

   Key layout: 8-byte LE int of [aid], matching the
   [Atms_consequents_lmdb] convention.  Value layout: bin_prot of the
   [pending_deferred_row] record; [deadline; consequents_remaining;
   batch_cursor].  The row already carries [@@deriving bin_io] in
   [Atms_types], so the on-disk schema versions cleanly with the
   substrate's [Audit.event.schema_version]. *)

open Neodymem_core
open Lmdb

type t = {
  map : (string, string, [`Uni]) Map.t;
}

let open_existing (env : Lmdb_env.t) : t =
  let map = Map.create Map.Nodup
    ~key:Conv.string
    ~value:Conv.string
    ~name:"pending_deferred_retracts"
    (Lmdb_env.env env)
  in
  { map }

let aid_to_key (aid : Atms_types.assumption_id) : string =
  let b = Bytes.create 8 in
  let n = ref aid in
  for i = 0 to 7 do
    Bytes.set_uint8 b i (!n land 0xff);
    n := !n asr 8
  done;
  Bytes.unsafe_to_string b

let key_to_aid (s : string) : Atms_types.assumption_id =
  (* OCaml's native int is 63 bits on 64-bit; [Atms_types.assumption_id]
     is always allocated positive by [mint_aid] (§7.1).  Reject any key
     whose top byte is non-zero loudly rather than silently truncating;
     a non-zero top byte would mean either a corrupted DBI row or an
     int >= 2^56, which exceeds the realistic aid range and is worth
     surfacing.  The earlier sign-extension idiom used [1 lsl 63] which
     is unspecified behaviour per [Sys.int_size = 63]; this avoids it. *)
  if Char.code s.[7] <> 0 then
    failwith (Printf.sprintf
                "Atms_deferred_lmdb.key_to_aid: aid >= 2^56 in DBI key");
  let n = ref 0 in
  for i = 6 downto 0 do
    n := (!n lsl 8) lor (Char.code s.[i])
  done;
  !n

let row_to_value (r : Atms_types.pending_deferred_row) : string =
  let buf = Bin_prot.Utils.bin_dump
    Atms_types.bin_writer_pending_deferred_row r in
  let n = Bin_prot.Common.buf_len buf in
  let b = Bytes.create n in
  Bin_prot.Common.blit_buf_bytes buf b ~len:n;
  Bytes.unsafe_to_string b

let value_to_row (s : string) : Atms_types.pending_deferred_row =
  let n = String.length s in
  let buf = Bin_prot.Common.create_buf n in
  Bin_prot.Common.blit_string_buf s buf ~len:n;
  let pos_ref = ref 0 in
  Atms_types.bin_read_pending_deferred_row buf ~pos_ref

(* {1 Backend trait implementation.}

   Each call opens its own LMDB transaction.  Batching across the
   drain loop is a follow-up once the worker thread owns a long-running
   txn; for slice 10 the enqueue/advance/remove rates are bounded by
   the deferred-retract threshold (MAX_CONSEQUENTS_PER_FORGET), so per-
   call txn cost dominates only at boot-time resume. *)

let put (t : t) (aid : Atms_types.assumption_id)
        (r : Atms_types.pending_deferred_row) : unit =
  Map.set t.map (aid_to_key aid) (row_to_value r)

let get (t : t) (aid : Atms_types.assumption_id)
    : Atms_types.pending_deferred_row option =
  match Map.get t.map (aid_to_key aid) with
  | exception Not_found -> None
  | s -> Some (value_to_row s)

let delete (t : t) (aid : Atms_types.assumption_id) : unit =
  try Map.remove t.map (aid_to_key aid)
  with Not_found -> ()

(* [iter] is the resume-from-cold scan.  We open a read cursor and
   walk every key in DBI order (which is byte-LE-int order, i.e. aid
   order).  Per §7.4 the resume path tolerates any traversal order:
   it rebuilds the hot table from scratch and the drain worker re-
   discovers per-row [batch_cursor] from each row's persisted field. *)
let iter (t : t)
    (f : Atms_types.assumption_id ->
         Atms_types.pending_deferred_row -> unit) : unit =
  Cursor.go Ro t.map (fun cursor ->
    let rec loop start =
      match
        if start then Cursor.first cursor
        else Cursor.next cursor
      with
      | exception Not_found -> ()
      | (k, v) ->
          f (key_to_aid k) (value_to_row v);
          loop false
    in
    loop true)

let make_backend (t : t) : Neodymem_atms.Atms_deferred.backend = {
  put    = put t;
  get    = get t;
  delete = delete t;
  iter   = iter t;
}
