(* §14.1: Skill registry.

   Two indexes per the spec:
     1. [by_id]: keyed by [skill_id], valued as [Skill.t].
     2. [by_sig_hash]: keyed by canonical-hash of [Skill.sig_]
                       (BLAKE2b-128 of [Lambda_rtool.string_of_ty sig_])
                       valued as [skill_id list].  Permits exact "find a
                       Skill of this type."

   M6 ships these two; [lookup_by_nl] (the embedding-index variant) lands
   at M9 alongside the embedding service. *)

(* Canonical-hash key for [sig_]: 16-byte BLAKE2b-128 of the surface-
   syntax pretty-print.  Per §14.1's "by canonical hash" clause and
   I-SKL-7's pretty-printer determinism. *)
let canonical_sig_hash (ty : Lambda_rtool.Syntax.ty) : string =
  let s = Skill.canonical_sig_string ty in
  let raw =
    Digestif.BLAKE2B.digest_string s
    |> Digestif.BLAKE2B.to_raw_string
  in
  String.sub raw 0 16

type t = {
  by_id       : (Id.skill_id, Skill.t) Hashtbl.t;
  by_sig_hash : (string, Id.skill_id list) Hashtbl.t;
}

let create () : t = {
  by_id       = Hashtbl.create 32;
  by_sig_hash = Hashtbl.create 32;
}

(* Pre-flight check: per §4.3 the [Skill.mint_registered_tool_brand]
   capability check requires [sid] to resolve through this registry
   before producing the attestation.  [register] is the one place that
   makes [sid] resolvable; downstream mints must run after register. *)
exception Duplicate_sid of Id.skill_id

let register (r : t) (s : Skill.t) : Id.skill_id =
  if Hashtbl.mem r.by_id s.sid then raise (Duplicate_sid s.sid);
  Hashtbl.add r.by_id s.sid s;
  let h = canonical_sig_hash s.sig_ in
  let prior =
    match Hashtbl.find_opt r.by_sig_hash h with
    | Some xs -> xs
    | None -> []
  in
  Hashtbl.replace r.by_sig_hash h (s.sid :: prior);
  s.sid

let lookup_by_id (r : t) (sid : Id.skill_id) : Skill.t option =
  Hashtbl.find_opt r.by_id sid

let lookup_by_sig (r : t) (ty : Lambda_rtool.Syntax.ty) : Id.skill_id list =
  let h = canonical_sig_hash ty in
  match Hashtbl.find_opt r.by_sig_hash h with
  | Some xs -> List.sort String.compare xs   (* stable order for tests *)
  | None    -> []

(* Caller-side resolution of [sid] before minting a [RegisteredTool]
   brand.  Ensures the attestation is tied to a registered Skill, not
   a fabricated [skill_id].  Returns [None] when [sid] is unknown so
   the caller can choose whether to fail-open ([None] → no mint) or
   fail-closed ([None] → error). *)
let resolve_for_mint (r : t) (sid : Id.skill_id) : Skill.t option =
  lookup_by_id r sid

(* All registered Skills, sorted by [sid] for deterministic iteration
   (mirrors [Defaults.all]'s contract). *)
let all (r : t) : Skill.t list =
  Hashtbl.fold (fun _ s acc -> s :: acc) r.by_id []
  |> List.sort (fun a b -> String.compare a.Skill.sid b.Skill.sid)
