(** Syntax definitions for λ-Tool

    This module defines the abstract syntax tree for λ-Tool, including:
    - Row types for static field checking
    - Result types for mandatory error handling
    - Linear types for safe resource consumption
    - Effect annotations on function types *)

(** Location information for error reporting *)
type loc = {
  start_line : int;
  start_col : int;
  end_line : int;
  end_col : int;
}
[@@deriving show, eq]

(** Dummy location for generated terms *)
val dummy_loc : loc

(** Binary operators for arithmetic, comparison, and logic *)
type binop =
  | Add | Sub | Mul | Div  (** Arithmetic: +, -, *, / *)
  | Eq | Neq               (** Equality: ==, != *)
  | Lt | Gt | Le | Ge      (** Comparison: <, >, <=, >= *)
  | And | Or               (** Logical: &&, || *)
[@@deriving show, eq]

(** Row types for records - enables static field checking *)
type row =
  | REmpty                           (** Empty row {} *)
  | RExtend of string * ty * row     (** Field extension {f: τ | ρ} *)
  | RVar of string                   (** Row variable ρ *)
[@@deriving show, eq]

(** Types *)
and ty =
  | TUnit                            (** Unit type *)
  | TBool                            (** Boolean type *)
  | TInt                             (** Integer type *)
  | TString                          (** String type *)
  | TRecord of row                   (** Record type with row {f₁: τ₁, ...} *)
  | TList of ty                      (** List type [τ] *)
  | TResult of ty * ty               (** Result type Result⟨Ok, Err⟩ *)
  | TArrow of ty * Effects.t * ty    (** Function type τ₁ -{ε}-> τ₂ *)
  | TLinear of ty                    (** Linear type !τ (must use exactly once) *)
  | TVar of string                   (** Type variable α *)
  | TSqlFragment
      (** Opaque tagged-value type for SQL template fragments
          (SPEC §4.2.7). Built-in primitive; produced only by the closed
          family of [SqlFrag] intro forms, consumed only by [TemplateSql]. *)
  | TRefined of ty * Refine.t
      (** Refinement-decorated base type τ<φ>: see {!Refine} for the closed
          grammar of kinds. The base may itself be a [TLinear] for combined
          linear-and-refined types like [!String<sink=SQL[Final]>]. A
          trivial-top refinement is normalized away; see {!strip_top}. *)
[@@deriving show, eq]

(** Terms *)
type term =
  | Var of loc * string                              (** Variable reference *)
  | Lam of loc * string * ty * term                  (** Lambda abstraction *)
  | App of loc * term * term                         (** Application *)
  | Let of loc * string * term * term                (** Let binding *)

  (* Literals *)
  | Unit of loc                                      (** Unit value *)
  | Bool of loc * bool                               (** Boolean literal *)
  | Int of loc * int                                 (** Integer literal *)
  | String of loc * string                           (** String literal *)

  (* Tools *)
  | Tool of loc * string                             (** Tool reference *)
  | Exec of loc * term * term                        (** Execute tool with argument *)

  (* Result handling - MANDATORY *)
  | Ok of loc * term                                 (** Success result *)
  | Err of loc * term                                (** Error result *)
  | Match of loc * term * string * term * string * term
      (** Pattern match: match e { Ok(x) => e₁, Err(y) => e₂ } *)

  (* Records with row types *)
  | Record of loc * (string * term) list             (** Record literal *)
  | Proj of loc * term * string                      (** Field projection r.f *)

  (* List operations *)
  | Nil of loc * ty                                  (** Empty list with type *)
  | Cons of loc * term * term                        (** List cons *)

  (* Bounded iteration only - NO general recursion *)
  | Map of loc * term * term                         (** map f xs *)
  | Filter of loc * term * term                      (** filter p xs *)
  | Fold of loc * term * term * term                 (** fold f init xs *)
  | Traverse of loc * term * term                    (** traverse f xs (effectful map) *)

  (* Linear resource operations *)
  | Use of loc * term * term                         (** use token in body *)

  (* Binary operations *)
  | BinOp of loc * term * binop * term               (** e₁ op e₂ *)

  (* Conditionals *)
  | If of loc * term * term * term                   (** if cond then e₁ else e₂ *)

  | Trusted of loc * string * ty
      (** [trusted "..." : String<sink=S[P]>]; compile-time literal
          asserted by deployer to satisfy a sink-tagged String type
          (SPEC §4.2.6). Audit-listed. *)

  | SqlFrag of loc * Refine.sink_position * term
      (** SQL fragment intro form (SPEC §4.2.7). [pos] selects the
          position; argument must check at
          [String<sink=SQL[Fragment(pos)]>]; result type [TSqlFragment]. *)

  | TemplateSql of loc * term * term
      (** SQL template combinator (SPEC §4.2.7); only producer of
          [String<sink=SQL[Final]>]. Args: a [SQL[Template]]-typed
          template plus a [List TSqlFragment]. Result: a [Result]
          (narrowed to [String<sink=SQL[Final]>] when both args are
          syntactic literals and slot/fragment vectors statically
          match). *)

  | Length of loc * term
      (** [length(t)] yields [Int<0..>] for [t : String] or [t : List T].
          SPEC §4.5.5: introduced primarily to anchor the
          [length(x) op k] leaf form of the narrowable predicate
          grammar; usable as an ordinary expression too. The result's
          Range refinement is sharpened to the source's [<len R>]
          component when present. *)

  | DangerouslyAssertSink of {
      loc : loc;
      value : term;
      sink_name : string;
      position : Refine.sink_position;
      justification : string;
      reviewer : string;
    }
      (** Per-call escape hatch (SPEC §4.2.6). Asserts a runtime String
          value satisfies a [<sink=S[P]>] tag without sanitizer
          mediation. Justification and reviewer are parser-validated
          string literals; the form emits an [Audit] effect that
          propagates so pure functions cannot transitively contain a
          sink assertion. *)
[@@deriving show, eq]

(** Extract location from a term *)
val loc_of_term : term -> loc

(** Tool declarations *)
type tool_decl = {
  tool_name : string;
  tool_loc : loc;
  input_ty : ty;
  output_ty : ty;              (** The Ok type; actual return is Result⟨output_ty, TString⟩ *)
  tool_effect : Effects.t;
}
[@@deriving show, eq]

(** Brand declaration: [brand b : τ;] introduces nominal tag [b] on a base
    type [τ]. SPEC §4.2.5. *)
type brand_decl = {
  brand_name : string;
  brand_loc : loc;
  brand_base : ty;
}
[@@deriving show, eq]

(** Coercion declaration: [coercion c : τ<φ_in> -{Pure}-> τ<:b>;]
    Pure effect is mandatory; input refinement must be non-trivial.
    SPEC §4.2.5. *)
type coercion_decl = {
  coercion_name : string;
  coercion_loc : loc;
  coercion_input : ty;
  coercion_output : ty;
}
[@@deriving show, eq]

(** Sanitizer declaration: SPEC §4.2.6. Output must be a [Result] whose Ok
    arm is a [<sink=S[P]>]-tagged String. Pure effect mandatory. *)
type sanitizer_decl = {
  sanitizer_name : string;
  sanitizer_loc : loc;
  sanitizer_input : ty;
  sanitizer_output : ty;
}
[@@deriving show, eq]

(** Source of a [trusted_source] runtime constant. *)
type trusted_source_origin =
  | EnvVar of string
  | FileSource of string
[@@deriving show, eq]

(** Trusted-source declaration. SPEC §4.2.6. *)
type trusted_source_decl = {
  trusted_source_name : string;
  trusted_source_loc : loc;
  trusted_source_ty : ty;
  trusted_source_origin : trusted_source_origin;
  trusted_source_via : string option;
}
[@@deriving show, eq]

(** A complete program *)
type program = {
  tools : tool_decl list;
  brands : brand_decl list;
  coercions : coercion_decl list;
  sanitizers : sanitizer_decl list;
  trusted_sources : trusted_source_decl list;
  body : term;
}
[@@deriving show, eq]

(** {2 Refinement Helpers} *)

(** Normalize a type by collapsing trivial refinements. Idempotent. *)
val strip_top : ty -> ty

(** Extract the base type, stripping a single refinement layer. *)
val base_of_ty : ty -> ty

(** Extract the refinement attached to a type, or [Refine.top] if unrefined. *)
val refinement_of_ty : ty -> Refine.t

(** Wrap a base type with a refinement, normalizing trivial refinements. *)
val with_refinement : ty -> Refine.t -> ty

(** {2 Human-Readable Pretty Printing} *)

(** Pretty-print a type in human-readable form (e.g. "Int", "{name: String}") *)
val pretty_ty : ty -> string

(** Pretty-print a term in surface syntax.  Output is parser-readable:
    [parse_term (pretty_term t)] reproduces [t] modulo source positions.
    Output is fully parenthesized (no precedence rules) so byte-form
    determinism on a fixed AST holds without grammar disambiguation
    coupling.  Used by neodymem's [Skill.serializable] for the
    [body_s] byte form per I-SKL-7. *)
val pretty_term : term -> string

(** Pretty-print a row type *)
val pretty_row : row -> string

(** Pretty-print an effect (e.g. "Read") *)
val pretty_eff : Effects.eff -> string

(** Pretty-print an effect set (e.g. "{Read, Write}") *)
val pretty_effs : Effects.t -> string

(** {2 Free Variable Analysis} *)

module StringSet : Set.S with type elt = string

(** Free variables in a term *)
val free_vars : term -> StringSet.t

(** Check whether a Result-typed variable is properly consumed in a term.
    A variable is consumed if it only appears as:
    - A match scrutinee (directly matched)
    - A let-rebinding to another name that is itself consumed
    Any other usage (equality, record field, list element, etc.) is an escape. *)
val result_is_consumed : string -> term -> bool

(** Count linear uses of a variable with context splitting for branches.
    For If/Match, both branches must use the variable the same number of times.
    Returns [Error reason] if branches use the variable inconsistently. *)
val count_linear_uses : string -> term -> (int, string) result
