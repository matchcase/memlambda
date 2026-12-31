(* §4.2: Time.  Discrete monotone scalar with per-tick sequence counter
   so simultaneous events have a deterministic order.  Pinned by I-TIME-1
   (single substrate-global epoch) and I-TIME-2 (For_testing.mint
   non-collision discipline). *)

type t = { ns : int64 ; seq : int } [@@deriving bin_io, sexp]

exception Seq_overflow

let seq_max = 65535

(* Substrate-global counter state.  All [Time.t] values share one
   epoch baseline + one monotone seq counter per ns tick. *)

let _last_ns = ref 0L
let _last_seq = ref 0

let mtx = Mutex.create ()

(* §4.2 / I-TIME-1: monotonicity is absolute.  When the per-ns seq
   counter saturates (e.g. >65 535 events at the same wall-clock ns
   under heavy load), the substrate steps the logical [ns] forward by
   one and resets [seq] to 0.  This keeps Time.t a strict total order
   and avoids the (unrecoverable) Seq_overflow exception in production.

   The exception is retained for the For_testing path, which uses it
   to assert allocator behaviour under deliberately constructed
   collisions. *)
let now () : t =
  Mutex.lock mtx;
  let cur_ns = Int64.of_float (Unix.gettimeofday () *. 1e9) in
  let t =
    if Int64.compare cur_ns !_last_ns > 0 then begin
      _last_ns := cur_ns;
      _last_seq := 0;
      { ns = cur_ns; seq = 0 }
    end else if !_last_seq >= seq_max then begin
      _last_ns := Int64.add !_last_ns 1L;
      _last_seq := 0;
      { ns = !_last_ns; seq = 0 }
    end else begin
      incr _last_seq;
      { ns = !_last_ns; seq = !_last_seq }
    end
  in
  Mutex.unlock mtx;
  t

let compare a b =
  let c = Int64.compare a.ns b.ns in
  if c <> 0 then c else compare a.seq b.seq

let to_string t =
  if t.seq = 0 then Printf.sprintf "%Ld" t.ns
  else Printf.sprintf "%Ld.seq%d" t.ns t.seq

let to_iso t =
  let s = Int64.to_float t.ns /. 1e9 in
  let tm = Unix.gmtime s in
  Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ"
    (tm.Unix.tm_year + 1900) (tm.Unix.tm_mon + 1) tm.Unix.tm_mday
    tm.Unix.tm_hour tm.Unix.tm_min tm.Unix.tm_sec
    ((Int64.to_int (Int64.rem t.ns 1_000_000_000L)) / 1_000_000)

(* ISO-8601 parsing is not implemented; wire timestamps use explicit
   {ns, seq} records. *)
let of_iso _s : t option = None

type interval = { lo : t; hi : t } [@@deriving bin_io, sexp]
let interval lo hi = { lo; hi }

(* I-TIME-2: test-only minting lives in [Time_testing] under
   neodymem.core_testing. Production builds do not carry the test-only
   Hashtbl or [Test_collision] exception. *)
