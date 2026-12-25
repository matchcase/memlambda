(* §3.4 / §5.1: persistence record for [Api.remember_proposition].

   [Log.L_api_remember] ships these fields as bin_prot [bytes] (the
   store layer cannot reference [Fluent_pattern] / [Ec], so the api
   layer owns the encode + decode; mirrors the [Skill.serializable]
   bytes pattern in Log §5.1).

   On replay, [Api] reconstructs:
     - the minted assumption (via [Atms.install_assumption], byte-equal
       aid + introduced_at; I-SKL-7');
     - the Ec event (Init / Term over [fluent] under [label] in [ctx]),
       so [holds_now] / [why] / [recall] see the persisted memory after
       a reopen;
     - the [memory_table] binding [mid -> { aid; introduced_at }];
     - the ANN index entry (re-embed [content]).

   The captured wall-clock [at] and the [event_id] are stored verbatim
   so the live and replayed Ec event are byte-identical. *)

open Neodymem_core
open Neodymem_ec

(* Ec.value has bin_io; Ec.predicate_kind does not, so we carry a local
   bin_io-able mirror. *)
type ev_kind = K_init | K_term [@@deriving bin_io]

let ev_kind_of_ec = function
  | Ec.Init -> K_init
  | Ec.Term -> K_term

let ec_kind_of_ev = function
  | K_init -> Ec.Init
  | K_term -> Ec.Term

type t = {
  mid           : Id.memory_id;
  assumption    : Atms_types.assumption;
  event_id      : Id.event_id;
  has_event     : bool;                  (* P_happens-shape records mint the
                                            assumption only, no Ec event *)
  fluent        : Fluent_pattern.t;
  kind          : ev_kind;
  value         : Ec.value option;
  ctx           : Id.context_id;
  label         : Atms_types.label;
  content       : string;                (* verbatim text for ANN re-embed *)
  confidence    : float;
} [@@deriving bin_io]

let to_bytes (r : t) : bytes =
  let buf = Bin_prot.Utils.bin_dump bin_writer_t r in
  let n = Bin_prot.Common.buf_len buf in
  let b = Bytes.create n in
  Bin_prot.Common.blit_buf_bytes buf b ~len:n;
  b

let of_bytes (b : bytes) : (t, string) result =
  try
    let n = Bytes.length b in
    let buf = Bin_prot.Common.create_buf n in
    Bin_prot.Common.blit_bytes_buf b buf ~len:n;
    let pos_ref = ref 0 in
    Ok (bin_read_t buf ~pos_ref)
  with exn ->
    Error ("Remember_log.of_bytes: bin_io decode failed: "
           ^ Printexc.to_string exn)
