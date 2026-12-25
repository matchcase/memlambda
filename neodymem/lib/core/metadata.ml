(* §4.9: Shared metadata.  Carried on Skill, Procedural.mop, and
   Defaults.def for audit/lineage reporting.  Zero deps. *)

type t = {
  author      : string;
  created_at  : Time.t;
  description : string option;
  extra       : (string * string) list;   (* free-form *)
} [@@deriving bin_io, sexp]

let make ?(author="<unknown>") ?(description=None) ?(extra=[]) () : t =
  { author; created_at = Time.now (); description; extra }
