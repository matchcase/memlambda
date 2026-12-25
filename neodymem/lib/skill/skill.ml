(* §4.11 / §14: Skill.  Closed λ-RTool programs (Skill.t) plus the
   serializable projection persisted to the log.

   Re-elaboration discipline (I-SKL-7).  Per §14.4, two log replays of
   the same [L_skill_register] entry must produce identical reducer
   behaviour as long as the elaborator is byte-for-byte the same in
   both calls.  The §20.3 M5.5 spec text writes the elaborator as
   [Lambda_rtool.parse_string] / [parse_term] and [Lambda_rtool.string_of_ty].

   At [lambda_rtool 0.2.1] the full parser-driven path is available:
   - [string_of_ty] / [parse_ty]: round-trip [Syntax.ty] through
     surface syntax.
   - [string_of_term] / [parse_term]: round-trip [Syntax.term] through
     surface syntax (fully-parenthesized form for round-trip determinism).
   - [string_of_ty] is also the canonical-hash bytestring for
     [Skill_registry.lookup_by_sig].

   [Skill.serializable]'s [sig_s] / [body_s] use the parser-driven path;
   re-elaboration on replay calls [parse_ty] / [parse_term] which
   (per the library contract) is deterministic on byte-equal input
   under a fixed parser.  The substrate's [lambda_rtool_dep_version]
   field on every [L_skill_register] payload (§5.3) operationally
   enforces the parser-equality precondition: replay refuses on
   dep-version mismatch.

   For [pre]/[post] (the §4.9 [fluent_pattern] list referenced from
   [Skill.t]), there is no surface-syntax representation in lambda_rtool;
   these are substrate-side values.  Marshal is acceptable here
   because the encoded bytes never cross the substrate↔library
   boundary; they're an internal log payload between [to_serializable]
   and [of_serializable] for the same substrate version.  The
   [lambda_rtool_dep_version] pin still gates cross-version replay
   correctness because the OCaml runtime ABI changes in lockstep with
   library upgrades (the substrate's opam-pin advances both). *)

(* §4.9 fluent_pattern: referenced by [Skill.t.{pre, post}].  M9+
   extraction wires the actual pattern-matching evaluator; M6 ships
   the type so [Skill.t] compiles.  Kept inline here (rather than in
   [core]) so [core] stays free of [lambda_rtool] / [Neo_d.value]
   coupling beyond what's in [§4.3]. *)
type arg_pattern =
  | A_exact of Neo_d.value
  | A_wild
  | A_var   of string
[@@deriving bin_io, sexp]

type fluent_pattern = {
  predicate : string option;
  args      : arg_pattern list;
} [@@deriving bin_io, sexp]

(* §4.11 Skill.t: a closed λ-RTool program. *)
type t = {
  sid       : Id.skill_id;
  name      : string;
  sig_      : Lambda_rtool.Syntax.ty;
  body      : Lambda_rtool.Syntax.term;
  pre       : fluent_pattern list;
  post      : fluent_pattern list;
  metadata  : Metadata.t;
}

(* §4.11 [Skill.serializable]: pre-rendered byte form persisted in the
   log.  See module-header note for the M6 Marshal deviation. *)
type serializable = {
  sid_s    : Id.skill_id;
  name_s   : string;
  sig_s    : string;          (* opaque byte form; see header note *)
  body_s   : string;          (* opaque byte form; see header note *)
  pre_s    : string list;
  post_s   : string list;
  meta_s   : Metadata.t;
} [@@deriving bin_io, sexp]

(* The pinned [lambda_rtool] opam version, recorded on every
   [L_skill_register] / [L_default_register] / [L_mop_register] payload
   per §20.3 M5.5 / §14.4 I-SKL-7's parser-equality precondition.
   Replay refuses on mismatch.  Bumped in lockstep with the library
   pin in [dune-project] and the [Audit.event.schema_version] tag. *)
let lambda_rtool_dep_version = "0.2.1"

(* Surface-syntax pretty-print of a [ty]; deterministic on the AST
   modulo source positions (per LAMBDA_RTOOL.md §9 pretty-printer
   property).  Used by [Skill_registry] for the canonical-hash key
   under [lookup_by_sig]. *)
let canonical_sig_string (ty : Lambda_rtool.Syntax.ty) : string =
  Lambda_rtool.string_of_ty ty

(* Parser-driven byte forms for [sig_] and [body] per M5.9 spec text.
   Round-trip is [string_of_ty]/[parse_ty] for [ty] and
   [string_of_term]/[parse_term] for [term].  Determinism on byte-equal
   input is the library contract for these printers (fully-parenthesized
   output, no precedence-driven ambiguity). *)
let sig_to_bytes (ty : Lambda_rtool.Syntax.ty) : string =
  Lambda_rtool.string_of_ty ty

let sig_of_bytes (s : string) : (Lambda_rtool.Syntax.ty, string) result =
  Lambda_rtool.parse_ty s

let body_to_bytes (t : Lambda_rtool.Syntax.term) : string =
  Lambda_rtool.string_of_term t

let body_of_bytes (s : string) : (Lambda_rtool.Syntax.term, string) result =
  Lambda_rtool.parse_term s

(* [fluent_pattern] is substrate-side and has no λ-RTool surface form.
   Marshal here is acceptable: the bytes never cross the substrate↔
   library boundary, only travel between [to_serializable] and
   [of_serializable] within the same substrate process / log file.
   The [lambda_rtool_dep_version] pin still tracks cross-version
   replay because OCaml runtime ABI advances in lockstep with the
   library opam-pin in [dune-project]. *)
let fp_to_bytes (fp : fluent_pattern) : string =
  Bytes.to_string (Marshal.to_bytes fp [])

let fp_of_bytes (s : string) : (fluent_pattern, string) result =
  try Ok (Marshal.from_string s 0 : fluent_pattern)
  with exn -> Error (Printexc.to_string exn)

let to_serializable (s : t) : serializable =
  {
    sid_s  = s.sid;
    name_s = s.name;
    sig_s  = sig_to_bytes s.sig_;
    body_s = body_to_bytes s.body;
    pre_s  = List.map fp_to_bytes s.pre;
    post_s = List.map fp_to_bytes s.post;
    meta_s = s.metadata;
  }

(* Re-elaborate from byte form; pins I-SKL-7's parser-equality
   precondition under the M6 Marshal substitute.  Failure cases:
   [Skill_parse_error] for a malformed sig/body/pre/post byte string. *)
let of_serializable (sz : serializable) : (t, Neodymem_error.t) result =
  let ( let* ) = Result.bind in
  let* sig_ =
    match sig_of_bytes sz.sig_s with
    | Ok t -> Ok t
    | Error reason ->
        Error (Neodymem_error.Skill_parse_error
                 { reason = "sig: " ^ reason })
  in
  let* body =
    match body_of_bytes sz.body_s with
    | Ok t -> Ok t
    | Error reason ->
        Error (Neodymem_error.Skill_parse_error
                 { reason = "body: " ^ reason })
  in
  let parse_fps tag bs =
    List.fold_left (fun acc b ->
      match acc with
      | Error _ as e -> e
      | Ok xs ->
          (match fp_of_bytes b with
           | Ok fp -> Ok (fp :: xs)
           | Error reason ->
               Error (Neodymem_error.Skill_parse_error
                        { reason = tag ^ ": " ^ reason })))
      (Ok []) bs
    |> Result.map List.rev
  in
  let* pre  = parse_fps "pre"  sz.pre_s  in
  let* post = parse_fps "post" sz.post_s in
  Ok {
    sid      = sz.sid_s;
    name     = sz.name_s;
    sig_;
    body;
    pre;
    post;
    metadata = sz.meta_s;
  }

(* §14.2 / §14.4 I-BRAND-1: the only authorized path for minting a
   "RegisteredTool" Brand_attestation.  CI grep allowlist
   (`tool/check_brand_mint_sites.sh`) restricts
   [Brand_attestation.Internal.mint_registered_tool] callers to
   [lib/skill/]. *)
let mint_registered_tool_brand (sid : Id.skill_id) : Brand_attestation.t =
  Brand_attestation.Internal.mint_registered_tool sid
