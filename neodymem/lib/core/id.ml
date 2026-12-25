(* §4.1: IDs.  Opaque ULID-encoded 26-char strings.

   For M0 we keep IDs as plain strings without phantom-type tagging;
   the spec describes a phantom-tagged ['tag t] surface but enabling
   that requires either custom bin_io derivers per tag or a more
   elaborate scheme; deferred to M1. *)

type t = string [@@deriving bin_io, sexp]

let to_string s = s
let of_string s = s

let crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

let last_ms = ref 0
let last_rand = Bytes.make 10 '\x00'

(* §4.1: ULID entropy must be unpredictable.  OCaml's [Random] module
   defaults to a *fixed* seed, so an unseeded process minted the same
   ULID random-tail sequence on every run; two fresh substrates would
   collide their ids byte-for-byte.  Seed the PRNG from the OS CSPRNG
   once at module load.  We read /dev/urandom directly; if it is
   unavailable we fall back to [Random.self_init] (time + pid based)
   rather than leaving the fixed default seed in place. *)
let () =
  try
    let fd = Unix.openfile "/dev/urandom" [ Unix.O_RDONLY ] 0 in
    Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ())
      (fun () ->
        let b = Bytes.create 32 in
        let rec fill at =
          if at >= 32 then ()
          else
            let r = Unix.read fd b at (32 - at) in
            if r <= 0 then raise Exit else fill (at + r)
        in
        fill 0;
        (* Fold the 32 entropy bytes into an int-array seed for
           [Random.full_init]. *)
        let seed = Array.init 8 (fun i ->
          let base = i * 4 in
          (Char.code (Bytes.get b base) lsl 24)
          lor (Char.code (Bytes.get b (base + 1)) lsl 16)
          lor (Char.code (Bytes.get b (base + 2)) lsl 8)
          lor (Char.code (Bytes.get b (base + 3)))) in
        Random.full_init seed)
  with _ -> Random.self_init ()

let random_bytes n =
  let b = Bytes.create n in
  for i = 0 to n - 1 do
    Bytes.set b i (Char.chr (Random.int 256))
  done;
  b

let increment_bytes b =
  let n = Bytes.length b in
  let rec go i =
    if i < 0 then ()
    else
      let c = Char.code (Bytes.get b i) in
      if c = 255 then (Bytes.set b i '\x00'; go (i - 1))
      else Bytes.set b i (Char.chr (c + 1))
  in
  go (n - 1)

let encode_crockford bytes =
  let buf = Buffer.create 26 in
  let len = Bytes.length bytes in
  let bits = ref 0 in
  let acc = ref 0 in
  for i = 0 to len - 1 do
    acc := (!acc lsl 8) lor Char.code (Bytes.get bytes i);
    bits := !bits + 8;
    while !bits >= 5 do
      bits := !bits - 5;
      let v = (!acc lsr !bits) land 0x1f in
      Buffer.add_char buf crockford.[v]
    done
  done;
  if !bits > 0 then begin
    let v = (!acc lsl (5 - !bits)) land 0x1f in
    Buffer.add_char buf crockford.[v]
  end;
  let s = Buffer.contents buf in
  if String.length s >= 26 then String.sub s 0 26
  else s ^ String.make (26 - String.length s) '0'

let fresh () : t =
  let ms = int_of_float (Unix.gettimeofday () *. 1000.0) in
  if ms = !last_ms then increment_bytes last_rand
  else begin
    last_ms := ms;
    Bytes.blit (random_bytes 10) 0 last_rand 0 10
  end;
  let combined = Bytes.create 16 in
  for i = 0 to 5 do
    let shift = (5 - i) * 8 in
    Bytes.set combined i (Char.chr ((ms lsr shift) land 0xff))
  done;
  Bytes.blit last_rand 0 combined 6 10;
  encode_crockford combined

(* Inverse of [encode_crockford], restricted to the 48-bit millisecond
   timestamp carried by a ULID's first 6 bytes.  The first 10 crockford
   chars encode bits 127..78 of the 128-bit id, i.e. the 48 timestamp
   bits followed by the top 2 entropy bits; decode them as a 50-bit
   value and drop the low 2.  Returns [None] on a malformed id (wrong
   length or a non-crockford character).  Used by replay to reconstruct
   an episode's [started] time: [L_episode_begin] predates the need and
   carries no clock value, and extending its bin_io shape would orphan
   every existing log. *)
let timestamp_ms (id : t) : int64 option =
  if String.length id <> 26 then None
  else
    let rec go i acc =
      if i >= 10 then Some acc
      else
        match String.index_opt crockford id.[i] with
        | None -> None
        | Some v ->
            go (i + 1) Int64.(logor (shift_left acc 5) (of_int v))
    in
    Option.map (fun bits50 -> Int64.shift_right_logical bits50 2) (go 0 0L)

(* Aliases for type-document purposes: these are all just [t] under
   the hood for M0; M1 will reintroduce phantom typing. *)
type entity_id    = t [@@deriving bin_io, sexp]
type event_id     = t [@@deriving bin_io, sexp]
type fluent_id    = t [@@deriving bin_io, sexp]
type belief_id    = t [@@deriving bin_io, sexp]
type memory_id    = t [@@deriving bin_io, sexp]
type context_id   = t [@@deriving bin_io, sexp]
type episode_id   = t [@@deriving bin_io, sexp]
type skill_id     = t [@@deriving bin_io, sexp]
type mop_id       = t [@@deriving bin_io, sexp]
