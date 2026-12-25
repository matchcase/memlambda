(** Refinement types for λ-RTool: implementation.

    Per-kind data, lattice arithmetic, subtyping, and refined integer
    arithmetic with overflow detection. See [refine.mli] for documentation. *)

module IntSet = struct
  include Set.Make(Int)
  let pp fmt s =
    Format.fprintf fmt "{%s}"
      (String.concat ", " (List.map string_of_int (elements s)))
end

module StringSet = struct
  include Set.Make(String)
  let pp fmt s =
    Format.fprintf fmt "{%s}"
      (String.concat ", " (List.map (fun x -> "\"" ^ x ^ "\"") (elements s)))
end

(* ===== Enum kind (SPEC §4.2.1) ============================================ *)

type enum_refinement =
  | EnumStr of StringSet.t
  | EnumInt of IntSet.t
  | EnumBot
[@@deriving show, eq]

let enum_is_bot = function
  | EnumBot -> true
  | EnumStr s -> StringSet.is_empty s
  | EnumInt s -> IntSet.is_empty s

let enum_subtype a b =
  match a, b with
  | EnumBot, _ -> true
  | _, EnumBot -> enum_is_bot a
  | EnumStr s1, EnumStr s2 -> StringSet.subset s1 s2
  | EnumInt s1, EnumInt s2 -> IntSet.subset s1 s2
  | EnumStr _, EnumInt _ | EnumInt _, EnumStr _ ->
    (* Cross-base-type enums are unrelated; subtype only if a is bot. *)
    enum_is_bot a

let enum_meet a b =
  match a, b with
  | EnumBot, _ | _, EnumBot -> EnumBot
  | EnumStr s1, EnumStr s2 ->
    let i = StringSet.inter s1 s2 in
    if StringSet.is_empty i then EnumBot else EnumStr i
  | EnumInt s1, EnumInt s2 ->
    let i = IntSet.inter s1 s2 in
    if IntSet.is_empty i then EnumBot else EnumInt i
  | EnumStr _, EnumInt _ | EnumInt _, EnumStr _ -> EnumBot

let enum_join a b =
  match a, b with
  | EnumBot, x | x, EnumBot -> Some x
  (* Two bot-equivalent (empty) sets join to bot, not to top. *)
  | EnumStr s1, EnumStr s2 -> Some (EnumStr (StringSet.union s1 s2))
  | EnumInt s1, EnumInt s2 -> Some (EnumInt (IntSet.union s1 s2))
  | EnumStr s, EnumInt _ when StringSet.is_empty s -> Some b
  | EnumInt s, EnumStr _ when IntSet.is_empty s -> Some b
  | EnumStr _, EnumInt s when IntSet.is_empty s -> Some a
  | EnumInt _, EnumStr s when StringSet.is_empty s -> Some a
  | EnumStr _, EnumInt _ | EnumInt _, EnumStr _ ->
    (* Cross-base-type join falls to kind top *)
    None

(* ===== Range kind (SPEC §4.2.2) =========================================== *)

type range_endpoint =
  | NegInf
  | PosInf
  | Bounded of int
[@@deriving show, eq]

type range_refinement = {
  lo : range_endpoint;
  hi : range_endpoint;
}
[@@deriving show, eq]

(* Endpoint comparison and arithmetic: NegInf < Bounded n < PosInf. *)

(* leq treats NegInf as smaller than everything and PosInf as larger. *)
let endpoint_leq a b =
  match a, b with
  | NegInf, _ | _, PosInf -> true
  | PosInf, NegInf | PosInf, Bounded _ -> false
  | Bounded _, NegInf -> false
  | Bounded m, Bounded n -> m <= n

(* Endpoint min/max for join (convex hull) and meet (intersection). *)
let endpoint_min a b = if endpoint_leq a b then a else b
let endpoint_max a b = if endpoint_leq a b then b else a

let canonicalize_range r =
  let lo' = match r.lo with
    | Bounded n when n <= min_int -> NegInf
    | x -> x
  in
  let hi' = match r.hi with
    | Bounded n when n >= max_int -> PosInf
    | x -> x
  in
  { lo = lo'; hi = hi' }

let is_range_top r =
  let r = canonicalize_range r in
  r.lo = NegInf && r.hi = PosInf

let is_range_bot r =
  let r = canonicalize_range r in
  match r.lo, r.hi with
  | Bounded m, Bounded n -> m > n
  | PosInf, _ | _, NegInf -> true   (* impossible canonical bot *)
  | _ -> false

let range_is_bot = is_range_bot

let range_subtype a b =
  let a = canonicalize_range a and b = canonicalize_range b in
  if is_range_bot a then true
  else if is_range_bot b then false
  else endpoint_leq b.lo a.lo && endpoint_leq a.hi b.hi

(* Canonical bot marker. All bottom ranges are normalized to this single
   representation by [range_meet] (and downstream consumers via
   [canonicalize_range]). *)
let range_bot = { lo = Bounded 1; hi = Bounded 0 }

let range_meet a b =
  if is_range_bot a || is_range_bot b then range_bot
  else
    let lo = endpoint_max a.lo b.lo in
    let hi = endpoint_min a.hi b.hi in
    (* Empty intersection (e.g. [3..5] ⊓ [7..10]): collapse to canonical bot
       so the result is uniquely shaped. *)
    if not (endpoint_leq lo hi) then range_bot
    else canonicalize_range { lo; hi }

let range_join a b =
  if is_range_bot a then canonicalize_range b
  else if is_range_bot b then canonicalize_range a
  else
    let lo = endpoint_min a.lo b.lo in
    let hi = endpoint_max a.hi b.hi in
    canonicalize_range { lo; hi }

(* ===== Pattern kind (SPEC §4.2.4) ========================================= *)

type pattern_name =
  | PatUUID
  | PatISO8601
  | PatEmail
  | PatURL
  | PatURLPath
  | PatIPv4
  | PatIPv6
  | PatIntegerString
  | PatDecimalString
  | PatBase64
  | PatBase64URL
  | PatHex
  | PatSlug
  | PatIdentifier
  | PatSafeFilename
  | PatMIMEType
  | PatLanguageTag
  | PatCountryCode
  | PatCurrencyCode
  | PatJWT
  | PatAnd of pattern_name list
  | PatBot
[@@deriving show, eq]

let rec pattern_to_name = function
  | PatUUID -> "UUID"
  | PatISO8601 -> "ISO8601"
  | PatEmail -> "Email"
  | PatURL -> "URL"
  | PatURLPath -> "URLPath"
  | PatIPv4 -> "IPv4"
  | PatIPv6 -> "IPv6"
  | PatIntegerString -> "IntegerString"
  | PatDecimalString -> "DecimalString"
  | PatBase64 -> "Base64"
  | PatBase64URL -> "Base64URL"
  | PatHex -> "Hex"
  | PatSlug -> "Slug"
  | PatIdentifier -> "Identifier"
  | PatSafeFilename -> "SafeFilename"
  | PatMIMEType -> "MIMEType"
  | PatLanguageTag -> "LanguageTag"
  | PatCountryCode -> "CountryCode"
  | PatCurrencyCode -> "CurrencyCode"
  | PatJWT -> "JWT"
  | PatAnd ps -> String.concat "&" (List.map pattern_to_name ps)
  | PatBot -> "∅"

let pattern_of_name = function
  | "UUID" -> Some PatUUID
  | "ISO8601" -> Some PatISO8601
  | "Email" -> Some PatEmail
  | "URL" -> Some PatURL
  | "URLPath" -> Some PatURLPath
  | "IPv4" -> Some PatIPv4
  | "IPv6" -> Some PatIPv6
  | "IntegerString" -> Some PatIntegerString
  | "DecimalString" -> Some PatDecimalString
  | "Base64" -> Some PatBase64
  | "Base64URL" -> Some PatBase64URL
  | "Hex" -> Some PatHex
  | "Slug" -> Some PatSlug
  | "Identifier" -> Some PatIdentifier
  | "SafeFilename" -> Some PatSafeFilename
  | "MIMEType" -> Some PatMIMEType
  | "LanguageTag" -> Some PatLanguageTag
  | "CountryCode" -> Some PatCountryCode
  | "CurrencyCode" -> Some PatCurrencyCode
  | "JWT" -> Some PatJWT
  | _ -> None

(* Runtime regexes for the frozen pattern library (SPEC §4.2.4). These are
   the I/O-boundary enforcement (SPEC §11, T11): a string flowing into or out
   of a Pattern-annotated tool position is validated against the corresponding
   regex. We keep them deliberately conservative; they reject the
   obviously-malformed inputs the failure-mode table targets (e.g. a non-UUID
   into a [pat=UUID] slot) without claiming RFC-perfect coverage.

   IMPORTANT: OCaml's [Str] supports only [* + ? [...] \(...\) \|]; it has NO
   counted-repetition operator ([\{n\}] / [\{n,m\}] are taken literally and
   never match). We therefore EXPAND every fixed/bounded count programmatically
   with the helpers below, rather than emitting [\{n\}]. *)

(* [cls] is a character-class atom like "[0-9]"; [rep n cls] = exactly n
   copies; [rep_atleast n cls] = n-or-more; [rep_between lo hi cls] =
   [lo..hi] copies via [lo] mandatory + [(hi-lo)] optional. *)
let rep n cls =
  let b = Buffer.create (n * String.length cls) in
  for _ = 1 to n do Buffer.add_string b cls done;
  Buffer.contents b

let rep_atleast n cls =
  if n <= 0 then cls ^ "*" else rep (n - 1) cls ^ cls ^ "+"

let rep_between lo hi cls =
  let b = Buffer.create 16 in
  Buffer.add_string b (rep lo cls);
  for _ = lo + 1 to hi do
    Buffer.add_string b "\\(" ; Buffer.add_string b cls ; Buffer.add_string b "\\)?"
  done;
  Buffer.contents b

let pattern_regex name =
  let hex = "[0-9a-fA-F]" and d = "[0-9]" and alpha = "[A-Za-z]" in
  match name with
  | PatUUID ->
    String.concat "-" [rep 8 hex; rep 4 hex; rep 4 hex; rep 4 hex; rep 12 hex]
  | PatISO8601 ->
    (* date, with optional time and optional zone *)
    rep 4 d ^ "-" ^ rep 2 d ^ "-" ^ rep 2 d
    ^ "\\(T" ^ rep 2 d ^ ":" ^ rep 2 d ^ ":" ^ rep 2 d
    ^ "\\(\\.[0-9]+\\)?\\(Z\\|[-+]" ^ rep 2 d ^ ":" ^ rep 2 d ^ "\\)?\\)?"
  | PatEmail ->
    "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\." ^ rep_atleast 2 alpha
  | PatURL ->
    "[A-Za-z][A-Za-z0-9+.-]*://[^ \t\n]+"
  | PatURLPath ->
    "/[A-Za-z0-9._~%/?#+=&-]*"
  | PatIPv4 ->
    let oct = rep_between 1 3 d in
    oct ^ "\\." ^ oct ^ "\\." ^ oct ^ "\\." ^ oct
  | PatIPv6 ->
    (* permissive: hex groups and colons (covers compressed :: forms) *)
    "[0-9a-fA-F:]+"
  | PatIntegerString ->
    "-?[0-9]+"
  | PatDecimalString ->
    "-?[0-9]+\\(\\.[0-9]+\\)?"
  | PatBase64 ->
    "[A-Za-z0-9+/]+=*"
  | PatBase64URL ->
    "[A-Za-z0-9_-]+=*"
  | PatHex ->
    "[0-9a-fA-F]+"
  | PatSlug ->
    "[a-z0-9]+\\(-[a-z0-9]+\\)*"
  | PatIdentifier ->
    "[A-Za-z_][A-Za-z0-9_]*"
  | PatSafeFilename ->
    "[A-Za-z0-9._-]+"
  | PatMIMEType ->
    "[A-Za-z0-9.+-]+/[A-Za-z0-9.+-]+"
  | PatLanguageTag ->
    rep_between 2 3 alpha ^ "\\(-[A-Za-z0-9]+\\)*"
  | PatCountryCode ->
    rep 2 alpha
  | PatCurrencyCode ->
    rep 3 alpha
  | PatJWT ->
    "[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"
  | PatAnd _ ->
    (* Conjunctions are matched component-by-component in [pattern_matches]. *)
    ".*"
  | PatBot ->
    (* unsatisfiable: proved-disjoint intersection, no surface intro form *)
    "[^\000-\255]"

let rec pattern_matches name s =
  match name with
  | PatBot | PatAnd [] -> false
  | PatAnd ps -> List.for_all (fun p -> pattern_matches p s) ps
  | _ ->
    let re = Str.regexp (pattern_regex name) in
    (* Anchor to the whole string: [string_match] anchors the start; require
       the match to consume to the end. *)
    Str.string_match re s 0 && Str.match_end () = String.length s

(* Sound pairwise disjointness witnesses derived strictly from the regexes above.
   Returns [true] ONLY when every string in [L(a)] is provably excluded from
   [L(b)] (either via a mandatory separator character outside the other's
   alphabet or via disjoint string-length intervals).  Never returns [true]
   for overlapping languages such as [PatIntegerString] and [PatDecimalString]. *)
let pattern_required_chars = function
  | PatUUID -> ['-']
  | PatISO8601 -> ['-']
  | PatEmail -> ['@'; '.']
  | PatURL -> [':'; '/']
  | PatURLPath -> ['/']
  | PatIPv4 -> ['.']
  | PatMIMEType -> ['/']
  | PatJWT -> ['.']
  | PatIPv6 | PatIntegerString | PatDecimalString | PatBase64 | PatBase64URL
  | PatHex | PatSlug | PatIdentifier | PatSafeFilename | PatLanguageTag
  | PatCountryCode | PatCurrencyCode | PatAnd _ | PatBot -> []

let pattern_allows_char p c =
  match p with
  | PatUUID ->
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') || c = '-'
  | PatISO8601 ->
    (c >= '0' && c <= '9') || c = '-' || c = 'T' || c = ':' || c = '.' || c = 'Z' || c = '+'
  | PatEmail ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || c = '.' || c = '_' || c = '%' || c = '+' || c = '-' || c = '@'
  | PatURL ->
    c <> ' ' && c <> '\t' && c <> '\n'
  | PatURLPath ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || c = '.' || c = '_' || c = '~' || c = '%' || c = '/' || c = '?'
    || c = '#' || c = '+' || c = '=' || c = '&' || c = '-'
  | PatIPv4 ->
    (c >= '0' && c <= '9') || c = '.'
  | PatIPv6 ->
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') || c = ':'
  | PatIntegerString ->
    (c >= '0' && c <= '9') || c = '-'
  | PatDecimalString ->
    (c >= '0' && c <= '9') || c = '-' || c = '.'
  | PatBase64 ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || c = '+' || c = '/' || c = '='
  | PatBase64URL ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || c = '_' || c = '-' || c = '='
  | PatHex ->
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
  | PatSlug ->
    (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-'
  | PatIdentifier ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '_'
  | PatSafeFilename ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || c = '.' || c = '_' || c = '-'
  | PatMIMEType ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || c = '.' || c = '+' || c = '-' || c = '/'
  | PatLanguageTag ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-'
  | PatCountryCode | PatCurrencyCode ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
  | PatJWT ->
    (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || c = '_' || c = '-' || c = '.'
  | PatAnd _ -> true
  | PatBot -> false

let pattern_length_bounds = function
  | PatUUID -> (36, Some 36)
  | PatCountryCode -> (2, Some 2)
  | PatCurrencyCode -> (3, Some 3)
  | PatISO8601 -> (10, None)
  | PatIPv4 -> (7, Some 15)
  | PatEmail -> (5, None)
  | PatURL -> (5, None)
  | PatJWT -> (5, None)
  | PatMIMEType -> (3, None)
  | PatLanguageTag -> (2, None)
  | PatURLPath | PatIPv6 | PatIntegerString | PatDecimalString
  | PatBase64 | PatBase64URL | PatHex | PatSlug | PatIdentifier
  | PatSafeFilename | PatAnd _ | PatBot -> (0, None)

let intervals_disjoint (lo_a, hi_a) (lo_b, hi_b) =
  (match hi_a with Some ha -> ha < lo_b | None -> false)
  || (match hi_b with Some hb -> hb < lo_a | None -> false)

let is_alpha c = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
let is_digit c = c >= '0' && c <= '9'
let is_hex c = is_digit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

let pattern_first_char_allows p c =
  match p with
  | PatUUID | PatHex -> is_hex c
  | PatISO8601 | PatIPv4 -> is_digit c
  | PatIPv6 -> is_hex c || c = ':'
  | PatIntegerString | PatDecimalString -> is_digit c || c = '-'
  | PatURLPath -> c = '/'
  | PatURL | PatLanguageTag | PatCountryCode | PatCurrencyCode -> is_alpha c
  | PatIdentifier -> is_alpha c || c = '_'
  | PatSlug -> (c >= 'a' && c <= 'z') || is_digit c
  | PatEmail ->
    is_alpha c || is_digit c || c = '.' || c = '_' || c = '%' || c = '+' || c = '-'
  | PatBase64 -> is_alpha c || is_digit c || c = '+' || c = '/'
  | PatBase64URL | PatJWT -> is_alpha c || is_digit c || c = '_' || c = '-'
  | PatSafeFilename -> is_alpha c || is_digit c || c = '.' || c = '_' || c = '-'
  | PatMIMEType -> is_alpha c || is_digit c || c = '.' || c = '+' || c = '-'
  | PatAnd _ -> true
  | PatBot -> false

let pattern_hyphen_count_bounds = function
  | PatUUID -> (4, Some 4)
  | PatISO8601 -> (2, Some 3)
  | PatIntegerString | PatDecimalString -> (0, Some 1)
  | PatIPv4 | PatIPv6 | PatHex | PatIdentifier | PatCountryCode | PatCurrencyCode
  | PatBase64 -> (0, Some 0)
  | PatEmail | PatURL | PatURLPath | PatBase64URL | PatSlug | PatSafeFilename
  | PatMIMEType | PatLanguageTag | PatJWT | PatAnd _ | PatBot -> (0, None)

let pattern_dot_count_bounds = function
  | PatIPv4 -> (3, Some 3)
  | PatJWT -> (2, Some 2)
  | PatDecimalString | PatISO8601 -> (0, Some 1)
  | PatUUID | PatIPv6 | PatIntegerString | PatBase64 | PatBase64URL | PatHex
  | PatSlug | PatIdentifier | PatLanguageTag | PatCountryCode | PatCurrencyCode ->
    (0, Some 0)
  | PatEmail | PatURL | PatURLPath | PatSafeFilename | PatMIMEType | PatAnd _ | PatBot ->
    (0, None)

(* When a string in [L(p)] contains at least one ['-'], bounds on the 0-based
   index of its first ['-']. Derived directly from the regex prefixes above. *)
let pattern_first_hyphen_pos_if_present = function
  | PatUUID -> Some (8, Some 8)
  | PatISO8601 -> Some (4, Some 4)
  | PatLanguageTag -> Some (2, Some 3)
  | _ -> None

let first_chars_disjoint a b =
  let rec any_common code =
    if code > 127 then false
    else
      let c = Char.chr code in
      if pattern_first_char_allows a c && pattern_first_char_allows b c then true
      else any_common (code + 1)
  in
  not (any_common 0)

let patterns_provably_disjoint a b =
  if equal_pattern_name a b then false
  else
    let char_conflict =
      List.exists (fun c -> not (pattern_allows_char b c)) (pattern_required_chars a)
      || List.exists (fun c -> not (pattern_allows_char a c)) (pattern_required_chars b)
    in
    let len_conflict =
      intervals_disjoint (pattern_length_bounds a) (pattern_length_bounds b)
    in
    let first_char_conflict = first_chars_disjoint a b in
    let h_a = pattern_hyphen_count_bounds a in
    let h_b = pattern_hyphen_count_bounds b in
    let hyphen_conflict = intervals_disjoint h_a h_b in
    let dot_conflict =
      intervals_disjoint (pattern_dot_count_bounds a) (pattern_dot_count_bounds b)
    in
    let first_hyphen_conflict =
      if max (fst h_a) (fst h_b) >= 1 then
        match pattern_first_hyphen_pos_if_present a,
              pattern_first_hyphen_pos_if_present b with
        | Some pa, Some pb -> intervals_disjoint pa pb
        | _ -> false
      else false
    in
    char_conflict || len_conflict || first_char_conflict
    || hyphen_conflict || dot_conflict || first_hyphen_conflict

let rec pattern_atoms_opt = function
  | PatBot | PatAnd [] -> None
  | PatAnd ps ->
    let rec collect acc = function
      | [] -> Some acc
      | p :: rest ->
        (match pattern_atoms_opt p with
         | None -> None
         | Some xs -> collect (xs @ acc) rest)
    in
    collect [] ps
  | atom -> Some [atom]

let canonicalize_pattern_atoms atoms =
  let sorted =
    List.sort_uniq (fun a b -> String.compare (pattern_to_name a) (pattern_to_name b)) atoms
  in
  let rec has_disjoint = function
    | [] -> false
    | x :: rest ->
      List.exists (patterns_provably_disjoint x) rest || has_disjoint rest
  in
  if sorted = [] || has_disjoint sorted then PatBot
  else match sorted with
    | [single] -> single
    | many -> PatAnd many

let canonicalize_pattern p =
  match pattern_atoms_opt p with
  | None -> PatBot
  | Some atoms -> canonicalize_pattern_atoms atoms

let pattern_is_bot p =
  match canonicalize_pattern p with
  | PatBot -> true
  | _ -> false

let pattern_subtype a b =
  match canonicalize_pattern a, canonicalize_pattern b with
  | PatBot, _ -> true
  | _, PatBot -> false
  | a', b' ->
    let atoms_a = Option.get (pattern_atoms_opt a') in
    let atoms_b = Option.get (pattern_atoms_opt b') in
    (* Intersection [a'] is a subtype of [b'] whenever every constraint in [b']
       is present in [a']. *)
    List.for_all (fun q -> List.exists (equal_pattern_name q) atoms_a) atoms_b

let pattern_meet a b =
  match pattern_atoms_opt (canonicalize_pattern a), pattern_atoms_opt (canonicalize_pattern b) with
  | None, _ | _, None -> PatBot
  | Some xs, Some ys -> canonicalize_pattern_atoms (xs @ ys)

let pattern_join a b =
  match canonicalize_pattern a, canonicalize_pattern b with
  | PatBot, x | x, PatBot -> Some x
  | a', b' ->
    let atoms_a = Option.get (pattern_atoms_opt a') in
    let atoms_b = Option.get (pattern_atoms_opt b') in
    let common =
      List.filter (fun p -> List.exists (equal_pattern_name p) atoms_b) atoms_a
    in
    if common = [] then None
    else Some (canonicalize_pattern_atoms common)

(* ===== Brand kind (SPEC §4.2.5) =========================================== *)

type brand_refinement =
  | Brand of string
  | BrandBot
[@@deriving show, eq]

let brand_is_bot = function BrandBot -> true | _ -> false

let brand_subtype a b =
  match a, b with
  | BrandBot, _ -> true
  | _, BrandBot -> brand_is_bot a
  | Brand x, Brand y -> x = y

let brand_meet a b =
  match a, b with
  | BrandBot, _ | _, BrandBot -> BrandBot
  | Brand x, Brand y -> if x = y then Brand x else BrandBot

let brand_join a b =
  match a, b with
  | BrandBot, x | x, BrandBot -> Some x
  | Brand x, Brand y -> if x = y then Some (Brand x) else None

(* ===== Taint kind (SPEC §4.2.6) =========================================== *)

type sink_position =
  | SqlFragmentLiteral
  | SqlFragmentIdentifier
  | SqlFragmentKeyword
  | SqlFragmentOrderDirection
  | SqlFragmentNumericLiteral
  | SqlFragmentLikePattern
  | SqlTemplate
  | SqlFinal
  | ShellDoubleQuoted
  | ShellSingleQuoted
  | ShellUnquoted
  | HtmlBody
  | HtmlAttrDoubleQuoted
  | HtmlAttrSingleQuoted
  | HtmlAttrUnquoted
  | HtmlEventHandler
  | HtmlURL
  | HtmlScript
  | HtmlScriptJSON
  | HtmlStyle
  | HtmlComment
  | HtmlIframeSrcdoc
  | UrlScheme
  | UrlAuthority
  | UrlUserInfo
  | UrlPath
  | UrlQuery
  | UrlFragment
  | PathComponent
  | UserPosition of string
  | NoPosition
[@@deriving show, eq]

type taint_label =
  | Raw
  | Plaintext
  | Sink of string * sink_position
  | TaintBot
[@@deriving show, eq]

(** [is_final_position p] iff [p] denotes the "final" position of a sink
    grammar; i.e., the position accepted directly by tool boundaries
    typed [<sink=S>]. SPEC §4.2.6/§4.2.7: Final positions are produced
    {b only} by template combinators ([template_S]); they are forbidden as
    targets of [trusted "..."], [trusted_source], [sanitizer] outputs, and
    [dangerously_assert_sink]. *)
let is_final_position = function
  | SqlFinal -> true
  | _ -> false

(** [is_template_position p] iff [p] denotes the "template" position of a
    sink grammar. SPEC §4.2.7: Template is introduced {b only} by
    [trusted "..."] literals whose body is a parameterized template; it is
    forbidden as the target of a [trusted_source] declaration, of a
    [sanitizer] output, or of [dangerously_assert_sink]. *)
let is_template_position = function
  | SqlTemplate -> true
  | _ -> false

let taint_is_bot = function TaintBot -> true | _ -> false

let taint_subtype a b =
  match a, b with
  | TaintBot, _ -> true
  | _, TaintBot -> taint_is_bot a
  | Raw, Raw -> true
  | Plaintext, Plaintext -> true
  | Sink (s1, p1), Sink (s2, p2) -> s1 = s2 && equal_sink_position p1 p2
  | Sink (_, SqlFinal), Raw -> true
  (* SPEC §4.2.6: "sink=S[Final] ≤ raw"; only the Final position has this rule.
     A sanitized fragment is *not* automatically a raw string for non-sink uses. *)
  | _ -> false

let taint_meet a b =
  match a, b with
  | TaintBot, _ | _, TaintBot -> TaintBot
  | Raw, Raw -> Raw
  | Plaintext, Plaintext -> Plaintext
  | Sink (s1, p1), Sink (s2, p2) when s1 = s2 && equal_sink_position p1 p2 ->
    Sink (s1, p1)
  (* Final ≤ Raw, so the meet of Final and Raw is Final. *)
  | Sink (_, SqlFinal), Raw -> a
  | Raw, Sink (_, SqlFinal) -> b
  | _ -> TaintBot

let taint_join a b =
  match a, b with
  | TaintBot, x | x, TaintBot -> Some x
  | Raw, Raw -> Some Raw
  | Plaintext, Plaintext -> Some Plaintext
  | Sink (s1, p1), Sink (s2, p2) when s1 = s2 && equal_sink_position p1 p2 ->
    Some (Sink (s1, p1))
  | Sink (_, SqlFinal), Raw | Raw, Sink (_, SqlFinal) -> Some Raw
  | Sink (s1, _), Sink (s2, _) when s1 = s2 ->
    (* Cross-position within a sink: anti-chain → drop to kind top per §4.2.6 *)
    None
  | Sink _, Sink _ -> None    (* cross-sink → kind top *)
  | Plaintext, _ | _, Plaintext -> None   (* incomparable to everything *)
  | _ -> None

(* ===== Length kind (SPEC §4.2.3); alias of Range with non-negative invariant *)

type length_refinement = range_refinement
[@@deriving show, eq]

(* ===== Composite refinement ============================================== *)

type t = {
  enum    : enum_refinement option;
  range   : range_refinement option;
  length  : length_refinement option;
  pattern : pattern_name option;
  brand   : brand_refinement option;
  taint   : taint_label option;
}
[@@deriving show, eq]

let top = {
  enum = None;
  range = None;
  length = None;
  pattern = None;
  brand = None;
  taint = None;
}

let is_top t =
  t.enum = None && t.range = None && t.length = None
  && t.pattern = None && t.brand = None && t.taint = None

let of_enum_str s = { top with enum = Some (EnumStr s) }
let of_enum_int s = { top with enum = Some (EnumInt s) }
let of_range r = { top with range = Some r }
let of_length r = { top with length = Some r }
let of_pattern p = { top with pattern = Some p }
let of_brand b = { top with brand = Some (Brand b) }
let of_taint l = { top with taint = Some l }

(* ===== Bottom propagation (SPEC §4.3) ===================================== *)

let has_bottom_component t =
  (match t.enum with Some e -> enum_is_bot e | None -> false)
  || (match t.range with Some r -> range_is_bot r | None -> false)
  || (match t.length with Some l -> range_is_bot l | None -> false)
  || (match t.pattern with Some p -> pattern_is_bot p | None -> false)
  || (match t.brand with Some b -> brand_is_bot b | None -> false)
  || (match t.taint with Some l -> taint_is_bot l | None -> false)

let is_uninhabited = has_bottom_component

(* SPEC §4.2.5: a coercion's input refinement is non-trivial iff at least
   one component is strictly below the kind's top AND strictly above its
   bottom. We exclude Taint here because taint refinements are about sink
   labeling, not about narrowing the value space. *)
let is_non_trivial t =
  let enum_nontrivial = match t.enum with
    | Some (EnumStr s) -> not (StringSet.is_empty s)
    | Some (EnumInt s) -> not (IntSet.is_empty s)
    | Some EnumBot | None -> false
  in
  let range_nontrivial = match t.range with
    | Some r ->
      let r = canonicalize_range r in
      not (is_range_top r) && not (is_range_bot r)
    | None -> false
  in
  let length_nontrivial = match t.length with
    | Some r ->
      let r = canonicalize_range r in
      not (is_range_top r) && not (is_range_bot r)
    | None -> false
  in
  let pattern_nontrivial = match t.pattern with
    | None -> false
    | Some p -> not (pattern_is_bot p)
  in
  let brand_nontrivial = match t.brand with
    | Some BrandBot | None -> false
    | Some (Brand _) -> true
  in
  enum_nontrivial || range_nontrivial || length_nontrivial
  || pattern_nontrivial || brand_nontrivial

(* ===== Componentwise subtyping (SPEC §4.3) ================================ *)

(* For a present-vs-absent component pair: absent on the left = top, so the
   left is only a subtype of the right if the right is also absent (right is
   any present component is more restrictive than top). Conversely absent on
   the right = top, so left is always a subtype regardless of left. *)

let subcomp_opt sub_eq a b =
  match a, b with
  | _, None -> true              (* right is top *)
  | None, Some _ -> false        (* left is top, right is more restrictive *)
  | Some x, Some y -> sub_eq x y

let subtype t1 t2 =
  subcomp_opt enum_subtype t1.enum t2.enum
  && subcomp_opt range_subtype t1.range t2.range
  && subcomp_opt range_subtype t1.length t2.length
  && subcomp_opt pattern_subtype t1.pattern t2.pattern
  && subcomp_opt brand_subtype t1.brand t2.brand
  && subcomp_opt taint_subtype t1.taint t2.taint

let equiv a b = subtype a b && subtype b a

(* ===== Componentwise meet and join ======================================= *)

let meet_opt meet_kind a b =
  match a, b with
  | None, x | x, None -> x
  | Some x, Some y -> Some (meet_kind x y)

(* Per-kind joins for kinds whose join may drop to the kind's top: those
   kinds return [option] from the per-kind join. The composite-join helper
   threads None (= "drops to top") to the composite-component None. *)
let join_opt_drop join_kind a b =
  match a, b with
  | None, _ | _, None -> None     (* top in either argument → top in result *)
  | Some x, Some y -> join_kind x y

(* Per-kind joins for kinds whose join is total (Range / Length: convex hull
   is always defined): the per-kind join returns the kind type directly. *)
let join_opt_total join_kind a b =
  match a, b with
  | None, _ | _, None -> None     (* top in either argument → top in result *)
  | Some x, Some y -> Some (join_kind x y)

let meet t1 t2 = {
  enum    = meet_opt enum_meet t1.enum t2.enum;
  range   = meet_opt range_meet t1.range t2.range;
  length  = meet_opt range_meet t1.length t2.length;
  pattern = meet_opt pattern_meet t1.pattern t2.pattern;
  brand   = meet_opt brand_meet t1.brand t2.brand;
  taint   = meet_opt taint_meet t1.taint t2.taint;
}

let join t1 t2 = {
  enum    = join_opt_drop enum_join t1.enum t2.enum;
  range   = join_opt_total range_join t1.range t2.range;
  length  = join_opt_total range_join t1.length t2.length;
  pattern = join_opt_drop pattern_join t1.pattern t2.pattern;
  brand   = join_opt_drop brand_join t1.brand t2.brand;
  taint   = join_opt_drop taint_join t1.taint t2.taint;
}

(* ===== Range arithmetic (SPEC §4.4.1) ==================================== *)

type range_arith_result =
  | Hull of range_refinement
  | HullOverflow of range_refinement
[@@deriving show, eq]

(* Endpoint arithmetic with infinity preservation. The result is a *bigint-like*
   conceptual value; we represent it as range_endpoint and detect overflow
   when converting back to a machine [int]. *)

(* For mathematical hull computation, we use a wider numeric domain than
   machine int by tracking infinities symbolically. The arithmetic ops below
   compute the *mathematical* endpoint without overflow checking; the
   [check_hull_fits] step then determines whether a Result lift is needed. *)

(* Bounded endpoints are computed via OCaml's [Int64] to detect overflow, then
   reduced to native [int] (63-bit signed on 64-bit platforms). When a result
   endpoint exceeds [min_int .. max_int], it is replaced by the corresponding
   infinity, which is what triggers [HullOverflow] downstream. *)

(* Add two endpoints, preserving infinities.

   Precondition: callers must not pass an [NegInf+PosInf] pair, which would
   correspond to an addition of an unbounded-from-below endpoint with an
   unbounded-from-above endpoint; semantically indeterminate. The caller
   ([range_add]) guarantees this by always pairing low-with-low and
   high-with-high in canonicalized non-bot ranges, so [NegInf+PosInf] is
   only reachable when [a] is the lo-endpoint of one range and [b] is the
   hi-endpoint of another, but both ranges must be canonicalized non-bot
   for [range_add] to call this, and those ranges have lo ≤ hi by
   canonicalization. The pair therefore cannot arise from addition. We
   nonetheless return a defensive [Bounded 0] rather than crashing, since
   subsequent canonicalization handles the result safely. *)
let endpoint_add a b =
  match a, b with
  | NegInf, PosInf | PosInf, NegInf -> Bounded 0
  | NegInf, _ | _, NegInf -> NegInf
  | PosInf, _ | _, PosInf -> PosInf
  | Bounded m, Bounded n ->
    (* Use Int64 to detect overflow. *)
    let r = Int64.add (Int64.of_int m) (Int64.of_int n) in
    if r < Int64.of_int min_int then NegInf
    else if r > Int64.of_int max_int then PosInf
    else Bounded (Int64.to_int r)

let endpoint_neg = function
  | NegInf -> PosInf
  | PosInf -> NegInf
  | Bounded n ->
    (* -min_int overflows; treat as PosInf. *)
    if n = min_int then PosInf else Bounded (-n)

let endpoint_sub a b = endpoint_add a (endpoint_neg b)

(* Multiply two endpoints, preserving infinities. Sign rules apply. *)
let endpoint_mul a b =
  let sign_of = function
    | NegInf -> -1
    | PosInf -> 1
    | Bounded n -> compare n 0
  in
  match a, b with
  | Bounded 0, _ | _, Bounded 0 -> Bounded 0
  | NegInf, _ | _, NegInf | PosInf, _ | _, PosInf ->
    let s = sign_of a * sign_of b in
    if s > 0 then PosInf else if s < 0 then NegInf else Bounded 0
  | Bounded m, Bounded n ->
    (* The product of two native (63-bit) ints can need up to ~125 bits, which
       overflows [Int64] itself, so a plain [Int64.mul] followed by a
       range check is UNSOUND: the [Int64] product silently wraps and may land
       back inside [min_int..max_int], reporting a finite (wrong) endpoint
       where the true product is astronomically large. (This was the
       [range_mul] soundness hole: e.g. [(min_int/2) * (min_int/2)] reported a
       finite hull instead of overflowing.)

       We detect overflow against the *native int* range exactly:
         - [m = 0] ⇒ product is 0 (no overflow);
         - otherwise compute [r = m * n] in native int (which wraps) and verify
           [r / m = n]. If it does not, the native multiply overflowed, so the
           true product is out of range; its sign is [sign m * sign n].
       This is the standard checked-multiply guard, and because native ints are
       63-bit the check itself never overflows. *)
    let signed s = if s > 0 then PosInf else NegInf in
    if m = 0 || n = 0 then Bounded 0
    (* [min_int] has no positive magnitude counterpart, so the division-based
       guard below (which can itself trip on [min_int / -1]) is unsafe when an
       operand is [min_int]. Handle it directly: [min_int * 1 = min_int] is the
       only non-overflowing case. *)
    else if m = min_int then (if n = 1 then Bounded min_int else signed (compare n 0 * -1))
    else if n = min_int then (if m = 1 then Bounded min_int else signed (compare m 0 * -1))
    else
      (* Neither operand is 0 or [min_int]: [r / m] cannot trip the
         [min_int / -1] trap, so the checked-multiply guard is exact. *)
      let r = m * n in
      if r / m = n then Bounded r
      else signed (compare m 0 * compare n 0)

(* Whether an endpoint pair (lo, hi) fits inside [min_int, max_int]. *)
let hull_fits lo hi =
  let lo_fits = match lo with
    | NegInf -> false
    | _ -> true
  in
  let hi_fits = match hi with
    | PosInf -> false
    | _ -> true
  in
  lo_fits && hi_fits

(* Clamp the hull to the machine-int range when overflow is possible. Both
   endpoints are clamped on both sides: an endpoint that overflowed to [PosInf]
   (or [NegInf]) is pinned to [max_int] (resp. [min_int]). Clamping the lo side
   for [PosInf] and the hi side for [NegInf] matters for [range_mul], whose
   true product range can sit entirely above [max_int] (lo = [PosInf]); without
   it the clamped Ok-arm range would be the malformed [[+∞ .. max_int]]. *)
let clamp_hull lo hi =
  let clamp = function
    | NegInf -> Bounded min_int
    | PosInf -> Bounded max_int
    | x -> x
  in
  { lo = clamp lo; hi = clamp hi }

let make_arith lo hi =
  if hull_fits lo hi then Hull (canonicalize_range { lo; hi })
  else HullOverflow (clamp_hull lo hi)

let range_add a b =
  let lo = endpoint_add a.lo b.lo in
  let hi = endpoint_add a.hi b.hi in
  make_arith lo hi

let range_sub a b =
  let lo = endpoint_sub a.lo b.hi in
  let hi = endpoint_sub a.hi b.lo in
  make_arith lo hi

let range_mul a b =
  (* Hull is min/max of the four corner products. *)
  let products = [
    endpoint_mul a.lo b.lo;
    endpoint_mul a.lo b.hi;
    endpoint_mul a.hi b.lo;
    endpoint_mul a.hi b.hi;
  ] in
  let lo = List.fold_left endpoint_min PosInf products in
  let hi = List.fold_left endpoint_max NegInf products in
  make_arith lo hi

let range_neg a =
  let lo = endpoint_neg a.hi in
  let hi = endpoint_neg a.lo in
  make_arith lo hi

(* Division: never overflows because |x/y| ≤ |x|. Truncation-toward-zero with
   slack-of-1 (Knuth TAOCP §1.2.4 Ex.3). Total: n/0 = 0 per λ-Tool design
   (matched in [Eval]: [if d = 0 then 0 else n / d]).

   {b Soundness w.r.t. divisors near zero.} The extreme quotients of [n/d] do
   NOT always occur at the corners of the divisor interval: the magnitude
   [|n/d|] grows as [|d|] shrinks, so the largest-magnitude quotients occur at
   the divisor value with the smallest nonzero magnitude. When the divisor
   range contains [+1] or [-1], that smallest magnitude is [1] and the
   quotient is [±n], which the four corner quotients miss entirely for a
   straddling divisor (e.g. [Int<10..10> / Int<-5..5>] has corner quotients
   [10/±5 = ±2] but [10/1 = 10] and [10/-1 = -10] at runtime). We therefore
   add divisor [±1] as explicit candidates whenever they lie in the divisor
   range; this covers the worst case [±max(|a.lo|,|a.hi|)] conservatively. *)
let range_div a b =
  (* Special case: divisor is exactly {0}. *)
  let b_is_zero = b.lo = Bounded 0 && b.hi = Bounded 0 in
  if b_is_zero then { lo = Bounded 0; hi = Bounded 0 }
  else
    (* Compute corner candidates, treating any infinity in the divisor as
       "this corner contributes 0 toward the quotient" (the limit). For
       unbounded numerators we fall back to the dividend's range. *)
    let div_corner num den =
      match num, den with
      | _, Bounded 0 -> Bounded 0  (* total: n/0 = 0 *)
      (* [min_int / -1] is the one division that overflows native int (the
         true quotient [-min_int] is not representable; OCaml wraps it back to
         [min_int]). The mathematically-correct endpoint is [+∞] for our
         clamped model; promoting it keeps the hull a sound over-approximation
         (the matching slack/clamp turns it into [max_int]). *)
      | Bounded n, Bounded (-1) when n = min_int -> PosInf
      | Bounded n, Bounded d -> Bounded (n / d)   (* truncation toward zero *)
      | NegInf, Bounded d when d > 0 -> NegInf
      | NegInf, Bounded d when d < 0 -> PosInf
      | PosInf, Bounded d when d > 0 -> PosInf
      | PosInf, Bounded d when d < 0 -> NegInf
      | _, NegInf | _, PosInf -> Bounded 0   (* x / ±∞ → 0 *)
      | _ -> Bounded 0
    in
    let candidates = [
      div_corner a.lo b.lo;
      div_corner a.lo b.hi;
      div_corner a.hi b.lo;
      div_corner a.hi b.hi;
    ] in
    (* Divisor values nearest zero produce the largest-magnitude quotients.
       Whenever [+1]/[-1] are in the divisor range, the quotient there is
       [±n] for each numerator endpoint; these dominate the corner quotients
       for zero-straddling divisors and MUST be added to keep the hull sound.
       [div_corner _ (Bounded ±1)] also handles the unbounded-numerator
       limits correctly (e.g. [PosInf / 1 = PosInf]). *)
    let contains v = endpoint_leq b.lo (Bounded v) && endpoint_leq (Bounded v) b.hi in
    let candidates =
      if contains 1 then
        div_corner a.lo (Bounded 1) :: div_corner a.hi (Bounded 1) :: candidates
      else candidates
    in
    let candidates =
      if contains (-1) then
        div_corner a.lo (Bounded (-1)) :: div_corner a.hi (Bounded (-1)) :: candidates
      else candidates
    in
    (* The evaluator computes [n / d] with OCaml's native (wrapping) division,
       and the one input where that disagrees with the mathematical quotient is
       [min_int / -1], which wraps to [min_int] at runtime (the true quotient
       [-min_int] is unrepresentable). [div_corner] reports the *mathematical*
       endpoint [+∞] there; to stay sound w.r.t. ACTUAL eval semantics we must
       also admit the wrapped runtime value [min_int] whenever the numerator
       range includes [min_int] and the divisor range includes [-1]. *)
    let num_has_min_int =
      endpoint_leq a.lo (Bounded min_int) && endpoint_leq (Bounded min_int) a.hi
    in
    let candidates =
      if contains (-1) && num_has_min_int then Bounded min_int :: candidates
      else candidates
    in
    (* If divisor straddles zero, include 0 in candidates per totalization. *)
    let candidates =
      if endpoint_leq b.lo (Bounded 0) && endpoint_leq (Bounded 0) b.hi then
        Bounded 0 :: candidates
      else candidates
    in
    let lo = List.fold_left endpoint_min PosInf candidates in
    let hi = List.fold_left endpoint_max NegInf candidates in
    (* Slack-of-1 to absorb truncation rounding. OCaml's [int] is wrapping,
       so we must promote to infinity rather than producing a wrapped
       endpoint. *)
    let lo' = match lo with
      | Bounded n when n > min_int -> Bounded (n - 1)
      | Bounded _ -> NegInf
      | x -> x
    in
    let hi' = match hi with
      | Bounded n when n < max_int -> Bounded (n + 1)
      | Bounded _ -> PosInf
      | x -> x
    in
    canonicalize_range { lo = lo'; hi = hi' }

(* Modulo: sign of dividend. n mod 0 = 0 (total). *)
let range_mod a b =
  let b_is_zero = b.lo = Bounded 0 && b.hi = Bounded 0 in
  if b_is_zero then { lo = Bounded 0; hi = Bounded 0 }
  else
    (* The mod result's magnitude is bounded by max(|c|, |d|) - 1. Sign follows
       the dividend. *)
    let abs_max =
      (* Safe abs: abs(min_int) wraps to min_int in OCaml, so promote to
         PosInf when the magnitude doesn't fit. *)
      let max_abs e =
        match e with
        | NegInf | PosInf -> PosInf
        | Bounded n when n = min_int -> PosInf
        | Bounded n -> Bounded (abs n)
      in
      let m1 = max_abs b.lo and m2 = max_abs b.hi in
      let m = endpoint_max m1 m2 in
      match m with
      | Bounded n when n > 0 -> Bounded (n - 1)
      | Bounded 0 -> Bounded 0
      | x -> x
    in
    (* Sign cases on the dividend *)
    let dividend_pos = endpoint_leq (Bounded 0) a.lo in
    let dividend_neg = endpoint_leq a.hi (Bounded 0) in
    let lo, hi =
      if dividend_pos then
        Bounded 0, abs_max
      else if dividend_neg then
        endpoint_neg abs_max, Bounded 0
      else
        endpoint_neg abs_max, abs_max
    in
    canonicalize_range { lo; hi }

(* ===== Pretty-printing =================================================== *)

let pretty_endpoint = function
  | NegInf -> "-∞"
  | PosInf -> "∞"
  | Bounded n -> string_of_int n

let pretty_range r =
  let r = canonicalize_range r in
  if is_range_bot r then "⊥"
  else
    Printf.sprintf "%s..%s" (pretty_endpoint r.lo) (pretty_endpoint r.hi)

let pretty_sink_position = function
  | SqlFragmentLiteral -> "Fragment(Literal)"
  | SqlFragmentIdentifier -> "Fragment(Identifier)"
  | SqlFragmentKeyword -> "Fragment(Keyword)"
  | SqlFragmentOrderDirection -> "Fragment(OrderDirection)"
  | SqlFragmentNumericLiteral -> "Fragment(NumericLiteral)"
  | SqlFragmentLikePattern -> "Fragment(LikePattern)"
  | SqlTemplate -> "Template"
  | SqlFinal -> "Final"
  | ShellDoubleQuoted -> "DoubleQuoted"
  | ShellSingleQuoted -> "SingleQuoted"
  | ShellUnquoted -> "Unquoted"
  | HtmlBody -> "Body"
  | HtmlAttrDoubleQuoted -> "AttrDoubleQuoted"
  | HtmlAttrSingleQuoted -> "AttrSingleQuoted"
  | HtmlAttrUnquoted -> "AttrUnquoted"
  | HtmlEventHandler -> "EventHandler"
  | HtmlURL -> "URL"
  | HtmlScript -> "Script"
  | HtmlScriptJSON -> "ScriptJSON"
  | HtmlStyle -> "Style"
  | HtmlComment -> "Comment"
  | HtmlIframeSrcdoc -> "IframeSrcdoc"
  | UrlScheme -> "Scheme"
  | UrlAuthority -> "Authority"
  | UrlUserInfo -> "UserInfo"
  | UrlPath -> "Path"
  | UrlQuery -> "Query"
  | UrlFragment -> "Fragment"
  | PathComponent -> "Component"
  | UserPosition n -> n
  | NoPosition -> ""

let pretty_taint = function
  | Raw -> "raw"
  | Plaintext -> "plaintext"
  | TaintBot -> "⊥"
  | Sink (s, NoPosition) -> Printf.sprintf "sink=%s" s
  | Sink (s, p) -> Printf.sprintf "sink=%s[%s]" s (pretty_sink_position p)

let pretty_enum = function
  | EnumStr s ->
    let elts = StringSet.elements s in
    "{" ^ String.concat "," (List.map (fun e -> "\"" ^ e ^ "\"") elts) ^ "}"
  | EnumInt s ->
    let elts = IntSet.elements s in
    "{" ^ String.concat "," (List.map string_of_int elts) ^ "}"
  | EnumBot -> "∅"

let pretty_pattern p = "pat=" ^ pattern_to_name p

let pretty_brand = function
  | Brand b -> ":" ^ b
  | BrandBot -> ":∅"

let pretty t =
  let parts = List.filter_map (fun x -> x) [
    Option.map pretty_enum t.enum;
    Option.map pretty_range t.range;
    Option.map (fun r -> "len " ^ pretty_range r) t.length;
    Option.map pretty_pattern t.pattern;
    Option.map pretty_brand t.brand;
    Option.map pretty_taint t.taint;
  ] in
  String.concat ", " parts
