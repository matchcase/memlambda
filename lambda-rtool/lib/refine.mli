(** Refinement types for λ-RTool

    Implements the closed grammar of six refinement kinds (Enum, Range, Length,
    Pattern, Brand, Taint) per SPEC §3 and §4. Each kind ships with a decidable
    subtyping rule and per-kind meet/join with bottoms.

    A composite refinement is a record with one optional component per kind;
    [None] denotes the kind's top, [Some _] a non-trivial constraint. Bottom
    is represented inside the [Some] case (e.g. [EnumBot], an empty range).

    Subtyping is componentwise per kind: [r1 ≤ r2] iff each [r1.k ≤ r2.k] using
    [k]'s rule (with absent components treated as [k]'s top). See SPEC §4.3.

    This module is self-contained; it depends only on [Effects] for shared
    Set conventions. Surface-syntax integration happens in [Syntax]. *)

(** {1 Enum kind (SPEC §4.2.1)} *)

(** Integer comparison module for sets *)
module IntSet : Set.S with type elt = int

(** String comparison module for sets *)
module StringSet : Set.S with type elt = string

(** Enum refinement: a finite set of literals, or bottom.

    String enums and integer enums are syntactically distinct: an enum is
    either a set of strings (annotating [String]) or a set of integers
    (annotating [Int]). Cross-base-type joins fall to the kind's top.

    The string/integer-set carriers may be empty as a special case: smart
    constructors do not enforce non-emptiness, but [enum_is_bot] treats
    [EnumStr StringSet.empty] and [EnumInt IntSet.empty] as semantically
    equivalent to [EnumBot]. Lattice ops normalize empties to [EnumBot] in
    their results, but inputs need not be normalized. *)
type enum_refinement =
  | EnumStr of StringSet.t  (** String-literal set (empty = bot) *)
  | EnumInt of IntSet.t     (** Integer-literal set (empty = bot) *)
  | EnumBot                 (** Empty enum [τ<∅>], uninhabited *)
[@@deriving show, eq]

(** {1 Range kind (SPEC §4.2.2)} *)

(** Range endpoint with explicit infinities. The integer model is OCaml's
    63-bit signed [int]; an endpoint at [-∞]/[+∞] denotes "no bound" and is
    canonicalized to [min_int]/[max_int] by [canonicalize_range]. *)
type range_endpoint =
  | NegInf
  | PosInf
  | Bounded of int
[@@deriving show, eq]

(** Closed-interval refinement [Int<a..b>]. Open/half-open intervals at
    well-formed surface syntax are reduced to closed at parse time
    (e.g. [Int<a..b)] becomes [Int<a..b-1>]). *)
type range_refinement = {
  lo : range_endpoint;
  hi : range_endpoint;
}
[@@deriving show, eq]

(** {1 Pattern kind (SPEC §4.2.4)} *)

(** Frozen library of pattern names plus internal conjunction [PatAnd] and
    proved-disjoint bottom [PatBot].  Named patterns form a sound meet/join
    lattice: overlapping patterns (e.g. [PatIntegerString] and
    [PatDecimalString]) meet to [PatAnd] rather than collapsing unsoundly to
    [PatBot], while provably disjoint pairs (e.g. [PatUUID] and [PatEmail])
    meet to [PatBot].  Neither [PatAnd] nor [PatBot] can be written in surface
    syntax. *)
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
  | PatAnd of pattern_name list (** Internal: canonical non-empty pattern intersection *)
  | PatBot                      (** Internal: proved-disjoint bottom; never surface-emittable *)
[@@deriving show, eq]

(** Look up a pattern name from its surface-syntax identifier. *)
val pattern_of_name : string -> pattern_name option

(** Render a pattern name back to its surface syntax (used in pretty-printing
    and error-enum elaboration: "InvalidPattern_<NAME>"). *)
val pattern_to_name : pattern_name -> string

(** [pattern_matches name s] is [true] iff the string [s] satisfies the named
    pattern's regex (SPEC §4.2.4 named library). This is the runtime
    enforcement used at the tool I/O boundary (SPEC §11, T11): a string
    flowing into / out of a Pattern-annotated tool position must match here.
    [PatBot] is unsatisfiable (it is the meet of distinct names and has no
    surface introduction form), so it never matches. *)
val pattern_matches : pattern_name -> string -> bool

(** {1 Brand kind (SPEC §4.2.5)} *)

(** Brand refinement: a nominal tag on a base type. [BrandBot] arises as the
    meet of distinct brands and is internal-only. *)
type brand_refinement =
  | Brand of string
  | BrandBot
[@@deriving show, eq]

(** {1 Taint kind (SPEC §4.2.6)} *)

(** Sink position parameter. Each built-in sink declares its valid positions;
    user-declared sinks specify their own position set. *)
type sink_position =
  (* SQL positions *)
  | SqlFragmentLiteral
  | SqlFragmentIdentifier
  | SqlFragmentKeyword
  | SqlFragmentOrderDirection
  | SqlFragmentNumericLiteral
  | SqlFragmentLikePattern
  | SqlTemplate
  | SqlFinal
  (* Shell positions *)
  | ShellDoubleQuoted
  | ShellSingleQuoted
  | ShellUnquoted
  (* HTML positions *)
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
  (* URL positions *)
  | UrlScheme
  | UrlAuthority
  | UrlUserInfo
  | UrlPath
  | UrlQuery
  | UrlFragment
  (* Path positions *)
  | PathComponent
  (* User-declared sinks specify their own positions by name *)
  | UserPosition of string
  (* No-position sinks like ArgV *)
  | NoPosition
[@@deriving show, eq]

(** Taint label: a syntactic-safety classification for strings.
    [Raw] = unsafe / not-yet-sanitized.
    [Plaintext] = explicitly non-sink-targeting (deployer assertion).
    [Sink (s, p)] = sanitized for sink [s] at position [p].
    [TaintBot] = uninhabited (internal). *)
type taint_label =
  | Raw
  | Plaintext
  | Sink of string * sink_position
  | TaintBot
[@@deriving show, eq]

(** {1 Sink-position classifiers (SPEC §4.2.6, §4.2.7, §6.5)} *)

(** [is_final_position p] iff [p] denotes the "final" position of a sink
    grammar (the position accepted by a tool boundary typed [<sink=S>]).
    Final positions are produced {b only} by template combinators; they
    are forbidden as targets of [trusted], [trusted_source], [sanitizer]
    outputs, and [dangerously_assert_sink]. *)
val is_final_position : sink_position -> bool

(** [is_template_position p] iff [p] denotes the "template" position of a
    sink grammar. Template is introduced {b only} by [trusted "..."]
    literals; it is forbidden as the target of [trusted_source], of a
    [sanitizer] output, or of [dangerously_assert_sink]. *)
val is_template_position : sink_position -> bool

(** {1 Length kind (SPEC §4.2.3)} *)

(** Length refinement: a range over a non-negative quantity (string char count
    or list element count). Reuses [range_refinement]; the well-formedness
    checker rejects negative bounds. *)
type length_refinement = range_refinement
[@@deriving show, eq]

(** {1 Composite refinement} *)

(** A refinement attached to a base type. Each component is independently
    [None] (= top) or [Some v]. Componentwise subtyping checks each non-[None]
    component on either side. *)
type t = {
  enum    : enum_refinement option;
  range   : range_refinement option;
  length  : length_refinement option;
  pattern : pattern_name option;
  brand   : brand_refinement option;
  taint   : taint_label option;
}
[@@deriving show, eq]

(** The all-top refinement (no constraints). *)
val top : t

(** Whether a refinement is the all-top refinement. *)
val is_top : t -> bool

(** Single-component constructors *)

val of_enum_str : StringSet.t -> t
val of_enum_int : IntSet.t -> t
val of_range : range_refinement -> t
val of_length : length_refinement -> t
val of_pattern : pattern_name -> t
val of_brand : string -> t
val of_taint : taint_label -> t

(** {1 Range arithmetic helpers (SPEC §4.4.1)} *)

(** Canonicalize endpoints: [Bounded n] with [n ≤ min_int] becomes [NegInf];
    [Bounded n] with [n ≥ max_int] becomes [PosInf]. This makes well-formedness
    checks (e.g. trivial-top detection for Brand input refinements, §4.2.5)
    robust against an LLM emitting [Int<min_int..max_int>] instead of
    [Int<-∞..∞>]. *)
val canonicalize_range : range_refinement -> range_refinement

(** Whether a range is the full [-∞..∞]. *)
val is_range_top : range_refinement -> bool

(** Whether a range is uninhabited (lo > hi after canonicalization). *)
val is_range_bot : range_refinement -> bool

(** {1 Bottom and uninhabitability checks (SPEC §4.3)} *)

(** Whether a per-kind component is uninhabited (bottom). *)
val enum_is_bot : enum_refinement -> bool
val range_is_bot : range_refinement -> bool
val pattern_is_bot : pattern_name -> bool
val brand_is_bot : brand_refinement -> bool
val taint_is_bot : taint_label -> bool

(** Whether [t] has any uninhabited component (and therefore is itself
    uninhabited). Used by ex-falso typing rule. *)
val has_bottom_component : t -> bool

(** Whether [t] carries at least one non-trivial component; i.e. a kind
    [k ∈ {Enum, Range, Length, Pattern, Brand}] whose component is strictly
    below the kind's top AND strictly above the kind's bottom (after
    canonicalization).

    Used by the coercion-decl well-formedness check (SPEC §4.2.5):
    coercions must constrain their input non-trivially, otherwise
    [coercion] becomes [dangerously_assert_brand] in disguise. *)
val is_non_trivial : t -> bool

(** {1 Subtyping (SPEC §4.3)} *)

(** [enum_subtype a b] iff every value of enum [a] is a value of enum [b]
    (set inclusion). [EnumBot] is bottom (subtype of everything). *)
val enum_subtype : enum_refinement -> enum_refinement -> bool

(** [range_subtype a b] iff every value in interval [a] is in interval [b]
    (interval containment). *)
val range_subtype : range_refinement -> range_refinement -> bool

(** [pattern_subtype a b] iff [a] is [PatBot] or every atomic pattern in [b]
    is enforced by [a]. *)
val pattern_subtype : pattern_name -> pattern_name -> bool

(** [brand_subtype a b] iff [a = b] or [a = BrandBot] (nominal disjointness). *)
val brand_subtype : brand_refinement -> brand_refinement -> bool

(** [taint_subtype a b]: see SPEC §4.2.6 subtyping rules.
    - [TaintBot] is bottom.
    - [Sink (s, Final)] ≤ [Raw] (sanitized final is also a raw string).
      Currently only [SqlFinal] is a Final position in the built-in sink
      table; user-declared sinks expose this rule via a `Final` keyword in
      the [sink] declaration syntax. The implementation matches on
      [SqlFinal] specifically, so user-declared Final positions
      (represented as [UserPosition "Final"]) do *not* trigger this rule:
      they are anti-chain at the type level. This is intentional: user
      sinks must define their own subtyping relationship via the `sink`
      declaration once that surface syntax lands.
    - [Sink (s1, p1)] ≤ [Sink (s2, p2)] iff [s1 = s2 ∧ p1 = p2] (anti-chain
      across distinct positions or sinks).
    - [Plaintext] is incomparable to everything (nominal). *)
val taint_subtype : taint_label -> taint_label -> bool

(** Componentwise subtyping. Absent components are treated as the kind's top
    on both sides. *)
val subtype : t -> t -> bool

(** Semantic equivalence: [a ≡ b] iff [a ≤ b ∧ b ≤ a]. Use this rather than
    [equal] when comparing lattice elements that may carry non-canonical
    bottom representations (e.g. an empty range encoded as
    [{lo=Bounded 5; hi=Bounded 3}] versus the canonical
    [{lo=Bounded 1; hi=Bounded 0}]). *)
val equiv : t -> t -> bool

(** {1 Meet and join (SPEC §4.3, §4.5.5)} *)

val enum_meet : enum_refinement -> enum_refinement -> enum_refinement
val enum_join : enum_refinement -> enum_refinement -> enum_refinement option
(** [enum_join] returns [None] when distinct base types are joined (drops to
    kind top); [Some EnumBot] is impossible because joining moves up. *)

val range_meet : range_refinement -> range_refinement -> range_refinement
val range_join : range_refinement -> range_refinement -> range_refinement
(** Join is convex hull; meet is interval intersection. *)

val pattern_meet : pattern_name -> pattern_name -> pattern_name
val pattern_join : pattern_name -> pattern_name -> pattern_name option
(** Join of distinct names returns [None] (drops to kind top). *)

val brand_meet : brand_refinement -> brand_refinement -> brand_refinement
val brand_join : brand_refinement -> brand_refinement -> brand_refinement option

val taint_meet : taint_label -> taint_label -> taint_label
val taint_join : taint_label -> taint_label -> taint_label option

(** Componentwise meet. Bottom in any component propagates to that component
    (and the resulting refinement is uninhabited per [has_bottom_component]). *)
val meet : t -> t -> t

(** Componentwise join. A component falls to top (i.e. drops out of the
    composite) when its per-kind join returns [None]. *)
val join : t -> t -> t

(** {1 Range arithmetic (SPEC §4.4.1)} *)

(** Result of arithmetic on refined ranges:
    - [Hull r] : mathematical hull fits in machine int; result is exact.
    - [HullOverflow r] : mathematical hull overflows; result is
      [Result<Int<r>, "Overflow">] in the surface type system, where [r]
      is the hull intersected with the machine-int range. *)
type range_arith_result =
  | Hull of range_refinement              (** No overflow possible *)
  | HullOverflow of range_refinement      (** Overflow possible; lift to Result *)
[@@deriving show, eq]

(** Range addition (SPEC §4.4.1). Mathematical hull is [a+c, b+d]. *)
val range_add : range_refinement -> range_refinement -> range_arith_result

(** Range subtraction. Mathematical hull is [a-d, b-c]. *)
val range_sub : range_refinement -> range_refinement -> range_arith_result

(** Range multiplication. *)
val range_mul : range_refinement -> range_refinement -> range_arith_result

(** Range negation. Hull is [-b, -a]. *)
val range_neg : range_refinement -> range_arith_result

(** Range division (truncated-toward-zero, slack-of-1, total via [n/0=0]).
    Never overflows because |q| ≤ |x|. See SPEC §4.4.1 division paragraph. *)
val range_div : range_refinement -> range_refinement -> range_refinement

(** Range modulo (sign of dividend, total via [n mod 0 = 0]).
    Never overflows because |x mod y| < |y|. *)
val range_mod : range_refinement -> range_refinement -> range_refinement

(** {1 Ex-falso check (SPEC §4.3)} *)

(** Whether a refinement on a particular type-construction position makes the
    containing structure uninhabited. Used by [Container-Uninhabitable]
    diagnostic. Currently this is just [has_bottom_component]; the container
    propagation lives in the typing module. *)
val is_uninhabited : t -> bool

(** {1 Pretty-printing} *)

(** Pretty-print a composite refinement in surface-syntax form
    (e.g. ["{\"OPEN\",\"CLOSED\"}, :UserId, sink=SQL[Fragment(Literal)]"]).
    Returns [""] when [t] is the top refinement. *)
val pretty : t -> string

(** Pretty-print a single range as surface syntax (e.g. ["1..100"], ["..0"],
    ["3.."], ["⊥"]). *)
val pretty_range : range_refinement -> string

(** Pretty-print a sink position as it appears in surface syntax inside
    [<sink=S[P]>] (e.g. ["Fragment(Literal)"], ["Body"], ["Component"]). *)
val pretty_sink_position : sink_position -> string

(** Pretty-print a taint label as it appears in surface syntax
    (e.g. ["raw"], ["sink=SQL[Fragment(Literal)]"]). *)
val pretty_taint : taint_label -> string
