(* §8.2: DL ALC fragment types.

   Concept = ⊤ | ⊥ | A | ¬C | C ⊓ D | C ⊔ D | ∃R.C | ∀R.C
   Axiom   = C ⊑ D  (GCI)
   TBox    = list of axioms
   ABox    = instance assertions + role facts *)

open Neodymem_core

type concept =
  | C_top
  | C_bot
  | C_atom of string
  | C_neg  of concept
  | C_and  of concept * concept
  | C_or   of concept * concept
  | C_some of role * concept
  | C_all  of role * concept
[@@deriving sexp]

and role = string [@@deriving sexp]

type axiom = concept * concept [@@deriving sexp]

(* Canonical hash of an axiom list; BLAKE2b-128 over sorted
   S-expr forms.  Used as the cache key so two distinct TBoxes
   never alias on subsumption results (B1 from M2 review). *)
let canonical_hash (axs : axiom list) : string =
  let strs =
    List.map (fun ax -> Sexplib0.Sexp.to_string (sexp_of_axiom ax)) axs
  in
  let sorted = List.sort String.compare strs in
  let buf = Buffer.create (32 * List.length sorted) in
  List.iter (fun s ->
    let len = String.length s in
    Buffer.add_char buf (Char.chr ((len lsr 24) land 0xff));
    Buffer.add_char buf (Char.chr ((len lsr 16) land 0xff));
    Buffer.add_char buf (Char.chr ((len lsr  8) land 0xff));
    Buffer.add_char buf (Char.chr ( len         land 0xff));
    Buffer.add_string buf s
  ) sorted;
  let digest = Digestif.BLAKE2B.digest_string (Buffer.contents buf) in
  let raw = Digestif.BLAKE2B.to_raw_string digest in
  String.sub raw 0 16   (* 128-bit prefix, matching the §6.5 / §7.1 pattern *)

type tbox = {
  axioms  : axiom list;
  version : int;            (* monotonic counter; debug/audit only *)
  hash    : string;         (* 16-byte BLAKE2b-128, used as cache key *)
}

let make_tbox ?(version = 1) (axioms : axiom list) : tbox =
  { axioms; version; hash = canonical_hash axioms }

(* ABox role-fact value type; matches Ec.value so the §8.2 surface
   is preserved without a cross-module dep.  v1 keeps it minimal. *)
type abox_value =
  | V_string of string
  | V_int of int64
  | V_bool of bool
  | V_entity of Id.entity_id
[@@deriving sexp]

type abox = {
  instances  : (Id.entity_id * concept) list;
  role_facts : (Id.entity_id * role * abox_value) list;
}

(* §3.4 typed errors carry through Dl. *)
exception Dl_error of string
