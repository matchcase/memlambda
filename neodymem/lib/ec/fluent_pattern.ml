(* §6.2 fluent_pattern: predicate-with-args representation suitable
   for canonical hashing.  M1 uses a flat string-args representation;
   the §4.9 typed shape (with Refinement.t-tagged values) lands when
   the extraction pipeline arrives in M9. *)

type arg =
  | A_string of string
  | A_int of int64
  | A_entity of string  (* entity_id (ULID) *)
[@@deriving bin_io, sexp]

type t = {
  predicate : string;
  args      : arg list;
} [@@deriving bin_io, sexp]

let canonicalize (p : t) : t =
  (* §6.2: lowercase predicate; sort args.  Since the spec calls for
     "sort args", we sort by the canonical encoding of each arg.  This
     is symmetric only for predicates whose argument positions are
     interchangeable; for ordered predicates the caller should not
     canonicalize. *)
  {
    predicate = String.lowercase_ascii p.predicate;
    args = List.sort compare p.args;
  }

let arg_bytes = function
  | A_string s ->
      let b = Bytes.create (1 + String.length s) in
      Bytes.set b 0 's';
      Bytes.blit_string s 0 b 1 (String.length s);
      b
  | A_int i ->
      let b = Bytes.create 9 in
      Bytes.set b 0 'i';
      Bytes.set_int64_le b 1 i;
      b
  | A_entity e ->
      let b = Bytes.create (1 + String.length e) in
      Bytes.set b 0 'e';
      Bytes.blit_string e 0 b 1 (String.length e);
      b

(* 16-byte BLAKE2b-128 of the predicate + args.  Used as the
   fluent_idx key per §5.2. *)
let canonical_hash (p : t) : string =
  let p = canonicalize p in
  let buf = Buffer.create 64 in
  Buffer.add_string buf p.predicate;
  Buffer.add_char buf '\x00';
  List.iter (fun a -> Buffer.add_bytes buf (arg_bytes a)) p.args;
  let raw =
    Digestif.BLAKE2B.digest_string (Buffer.contents buf)
    |> Digestif.BLAKE2B.to_raw_string
  in
  String.sub raw 0 16

let matches (p : t) (q : t) : bool =
  let p = canonicalize p in
  let q = canonicalize q in
  p.predicate = q.predicate && p.args = q.args

let equal a b = canonical_hash a = canonical_hash b

let pp ppf p =
  Format.fprintf ppf "%s(%s)" p.predicate
    (String.concat ", " (List.map (function
       | A_string s -> Printf.sprintf "%S" s
       | A_int i -> Int64.to_string i
       | A_entity e -> Printf.sprintf "@%s" e) p.args))
