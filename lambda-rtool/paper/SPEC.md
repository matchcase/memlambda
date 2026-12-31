# λ-RTool: Refinement Types for Synthesis-Oriented LLM Tool IRs

**Status:** Authoritative design specification for follow-up paper to "λ-Tool: A Prescriptive Type System for Safe LLM Tool Composition." This document defines **MR-draft-2026-09**, the proposed multi-refinement calculus under repair. The documented single-refinement implementation fragment is **SR-1**; it is not certified by this document. Claims below apply to MR-draft-2026-09 unless explicitly marked SR-1. No implementation conformance or completed soundness proof is implied.

**Working title:** λ-RTool (typeset λ-Tool/R)

**Relationship to prior work.** λ-Tool established four guarantees (no unhandled errors, no missing field errors, no unsafe retry, termination) via four mechanisms (Result + mandatory match, row types, linear types, bounded combinators). λ-RTool extends this with **six closed refinement kinds** that address six new PTC failure modes. The kinds share a uniform *componentwise subtyping discipline*; each has its own internal subtyping rule. We do not claim they form a "single mechanism." The original paper's §7 ("Refinement Types") and §8 ("Dependent Types for Schemas") flag this as future work.

---

## 1. Motivation

λ-Tool's row types track field *presence* but not field *values*. A type `{status: String, limit: Int}` admits programs that pass `status="closed"` to a tool whose schema requires `status ∈ {"OPEN", "CLOSED"}`, or `limit=10000` to an API whose maximum is 100. Both are well-typed in λ-Tool but produce runtime rejections at the network boundary.

Tool schemas in the wild (OpenAPI, JSON Schema, Stripe / GitHub / Slack APIs) already specify these constraints (`enum`, `minimum`, `maximum`, `minLength`, `pattern`, `minItems`). These constraints are *refinement types in disguise*, currently checked at runtime by validators. λ-RTool lifts them into the static type system, applying the same compile-time / runtime shift that λ-Tool applied to errors and field access.

Refinement types unlock two safety stories runtime validators cannot tell:
- **Argument confusion**: passing `user_id` where `post_id` is expected. No runtime check detects this; both are `String`.
- **String-concat injection into mediated sinks**: LLM-generated code routinely concatenates user input into SQL, shell, or HTML sinks. λ-RTool's taint kind makes the *string-concat-into-sink* class untypeable by construction. This is **complementary to** (not a replacement for) parameterized-query / ORM APIs and runtime sandboxing; see §5.2 and §8.7.

## 2. Failure Modes Addressed

λ-RTool eliminates the following runtime failure modes by making them ill-typed:

| # | Failure Mode | Refinement Kind | Example |
|---|---|---|---|
| F5 | Schema enum violation | Enum | `set_status(id, "closed")` against `enum: ["OPEN","CLOSED"]` |
| F6 | Out-of-range parameter | Range | `paginate(limit=10000)` against `maximum: 100` |
| F7 | Length / non-empty violation | Length | `search(query="")`; `head []` |
| F8 | Format / pattern violation | Pattern | `delete_user(id="not-a-uuid")` |
| F9 | Argument confusion | Brand | `notify(post_id, user_id_value)` |
| F10 | String-concat injection into mediated sinks | Taint | `query("SELECT * FROM t WHERE id=" + user_input)` |

**Note on F9.** From existing PTC trace data, we pre-register an empirical claim and report the rate (§8.8 E-F9). This is treated as a finding, not as a kind-survival criterion: the Brand kind earns its place via the disjointness theorem (T7) and the persistence theorem (T8), not via the F9 rate alone.

The original paper addressed F1–F4 with four distinct mechanisms. λ-RTool addresses F5–F10 with six kinds, each backed by an independent PTC failure-mode justification.

## 3. Design Principle: Closed Grammar of Refinement Kinds

### 3.1 The Move

Liquid Haskell, F*, and DML define refinement types as *predicates over values*: `{x:τ | φ(x)}` for arbitrary first-order φ. λ-RTool deliberately rejects this generality.

> **Core design move.** Refinements are not predicates. They are members of a fixed, finite grammar of *kinds*, each tied to a specific PTC failure mode and each carrying its own decidable subtyping rule. The kinds compose via uniform *componentwise* subtyping on a base type.

### 3.2 Three properties of the closed grammar

1. **Decidable.** Each kind ships with a decidable subtyping rule (set inclusion, interval inclusion, lattice ≤, nominal equality). No SMT solver, no decidability fragment to argue for.
2. **Generatable (empirically claimed; tested in §8.6).** A closed grammar lets LLMs produce refinements from a fixed vocabulary, syntactically reproducible from few-shot examples. We compare λ-RTool generation against an open-predicate Python baseline (`Annotated[..., AfterValidator(...)]`) to test whether closed-grammar advantage is real.
3. **Prescriptive.** Open predicates are descriptive (you can express anything; what you didn't is silently unconstrained). Closed kinds keep the prescriptiveness λ-Tool established: each kind is the *only* expressible shape for its constraint, and tool declarations using a kind force every caller to acknowledge it.

### 3.3 Slogan

> **Six closed kinds, uniform componentwise subtyping.** No SMT. No predicates.

The kinds have different lattice shapes; what they share is the *checking discipline* (componentwise per kind) and conservative branch approximation for the narrowable-predicate sublanguage P (§4.5.5). Exact joins need not exist in the representable domain; unsupported combinations must be rejected or handled by an explicitly specified sound approximation.

## 4. The Calculus

### 4.1 Surface Syntax (Refinement Annotations)

Refinements are inline annotations on base types, conjoined by commas:

```
String<{"OPEN","CLOSED"}>                  -- enum
Int<1..100>                                -- range
String<len≥1>                              -- length
List<len≤100, T>                           -- length over list
String<pat=UUID>                           -- pattern (named library only)
String<:UserId>                            -- brand
String<sink=SQL>                           -- shorthand for sink=SQL[Final]; valid only on
                                           -- tool-parameter declarations, where it elaborates
                                           -- to <sink=SQL[Final]>. Position tags are invariant
                                           -- in program-body types.
String<sink=SQL[Fragment(Literal)]>        -- SQL fragment, literal-position
String<sink=SQL[Fragment(LikePattern)]>    -- SQL fragment for LIKE pattern (% / _ active)
String<sink=Shell[Unquoted]>               -- safe in unquoted shell word position
String<sink=ArgV>                          -- safe as argv element
String<sink=URL[Scheme]>                   -- URL component (scheme only)
String<sink=Path[Component]>               -- safe filesystem path component
String<plaintext>                          -- non-sink-targeting string (asserted by tool author)
String<pat=UUID, :UserId>                  -- multi-kind composition
trusted "SELECT id FROM users WHERE id = ?:Literal"
        : String<sink=SQL[Template]>       -- trusted compile-time literal; the `:Literal`
                                           -- annotation on the slot is required when the
                                           -- literal types as SQL[Template]
```

Top-level declarations:

```
brand UserId : String;
brand OrderId : String;
sink LDAP { positions = {Filter, DN}; safe_int_conversion = false; safe_bool_conversion = false };
trusted_source db_endpoint : String<sink=SQL[Fragment(Literal)]> from env "DB_ENDPOINT";
                             -- positions Template and Final are parse-rejected here

sanitizer escape_sql_literal : String<raw> -{Pure}->
                               Result<String<sink=SQL[Fragment(Literal)]>, String<{"InvalidInput"}>>;
sanitizer escape_sql_ident   : String<raw> -{Pure}->
                               Result<String<sink=SQL[Fragment(Identifier)]>, String<{"InvalidInput"}>>;
sanitizer escape_sql_like    : String<raw> -{Pure}->
                               Result<String<sink=SQL[Fragment(LikePattern)]>, String<{"InvalidInput"}>>;
sanitizer escape_shell_dq    : String<raw> -{Pure}->
                               Result<String<sink=Shell[DoubleQuoted]>, String<{"InvalidInput"}>>;
sanitizer escape_html_body   : String<raw> -{Pure}->
                               Result<String<sink=HTML[Body]>, String<{"InvalidInput"}>>;
sanitizer escape_html_attr_dq: String<raw> -{Pure}->
                               Result<String<sink=HTML[AttrDoubleQuoted]>, String<{"InvalidInput"}>>;
sanitizer escape_url_scheme  : String<raw> -{Pure}->
                               Result<String<sink=URL[Scheme]>, String<{"InvalidInput","DisallowedScheme"}>>;
sanitizer escape_path_comp   : String<raw> -{Pure}->
                               Result<String<sink=Path[Component]>, String<{"InvalidInput"}>>;

-- Template combinator and its closed family of fragment intro forms.
sql_lit_frag    : String<sink=SQL[Fragment(Literal)]>        -{Pure}-> SqlFragment;
sql_ident_frag  : String<sink=SQL[Fragment(Identifier)]>     -{Pure}-> SqlFragment;
sql_keyword_frag: String<sink=SQL[Fragment(Keyword)]>        -{Pure}-> SqlFragment;
sql_numlit_frag : String<sink=SQL[Fragment(NumericLiteral)]> -{Pure}-> SqlFragment;
sql_like_frag   : String<sink=SQL[Fragment(LikePattern)]>    -{Pure}-> SqlFragment;

template_sql : (template : String<sink=SQL[Template]>, fragments : List<SqlFragment>)
               -{Pure}-> Result<String<sink=SQL[Final]>,
                                String<{"TemplateArityMismatch","TemplatePositionMismatch"}>>;

coercion mint_userid : String<pat=UUID> -{Pure}-> String<:UserId>;
```

Sanitizer, template, and coercion declarations all require the `Pure` effect (see §5.3). The `coercion`, `sanitizer`, `template_sql`, fragment intro forms (`sql_*_frag`, `html_*_frag`, etc.), and `dangerously_assert_sink` keywords are syntactically distinct from ordinary functions to make the brand-and-sink-introducer table auditable (`lambda_rtool audit` lists all such sites, plus every intra-program `let`/`fn` whose parameter type carries `<sink=S[P]>`; see §5.4 condition 6).

### 4.2 The Six Kinds

#### 4.2.1 Enum

- **Syntax.** `τ<{l₁, …, lₙ}>` for `τ ∈ {String, Int}`, `lᵢ` literals (string constants or integer constants, including negative integers); the empty enum `τ<∅>` is well-formed (uninhabited bottom).
- **Semantics.** Value is one of the listed literals.
- **Subtyping.** `τ<S₁> ≤ τ<S₂>` iff `S₁ ⊆ S₂`.
- **Join.** Set union. **Meet.** Set intersection (possibly empty).
- **Top / bottom.** Top is unrefined `τ`; bottom is `τ<∅>`.
- **Failure killed.** F5.

#### 4.2.2 Range

- **Syntax.** Closed finite/half-bounded intervals only: `Int<a..b>` (closed), `Int<a..>` (`[a, ∞)`), `Int<..b>` (`(-∞, b]`), and `Int<⊥>` (empty uninhabited bottom). Open finite endpoints (`Int<a..b)`) are intentionally omitted from the surface grammar so integer intervals are closed and unambiguous under endpoint canonicalization (`a..b)` can always be written `a..(b-1)` over `ℤ`).
- **Semantics.** Value is an integer in the interval.
- **Subtyping.** `Int<a₁..b₁> ≤ Int<a₂..b₂>` iff `a₂ ≤ a₁ ∧ b₁ ≤ b₂`.
- **Join.** Convex hull. **Meet.** Interval intersection (or `Int<⊥>` if empty).
- **Integer model.** λ-RTool uses OCaml native `int` (63-bit signed, two's-complement *wrapping* arithmetic). Range refinements are tracked at the type level; arithmetic whose mathematical-hull interval fits in `[min_int, max_int]` returns the refined `Int<H>`; arithmetic whose hull might overflow lifts to `Result<Int<…>, String<{"Overflow"}>>` (see §4.4.1). This formulation preserves substitution under subsumption: a program well-typed for `x : Int<1..1000>` remains well-typed under any wider supertype.
- **Failure killed.** F6, plus elimination of one source of partiality (division-by-zero) when divisors are typed `Int<1..>` or `Int<..-1>`.

#### 4.2.3 Length

- **Syntax.** `String<len R>`, `List<len R, T>` where R is a non-negative Range refinement (well-formedness: `R ⊆ Int<0..>`; malformed lengths rejected at parse time).
- **Semantics.** Length (in characters or elements) lies in R.
- **Subtyping, join, meet.** Inherited from Range on the length component.
- **Failure killed.** F7. `List<len≥1, T>` totalizes `head`.

#### 4.2.4 Pattern (named library only)

- **Syntax.** `String<pat=NAME>` where NAME is from a frozen library:

  | Name | Matches |
  |------|---------|
  | `UUID` | RFC 4122 UUIDs |
  | `ISO8601` | ISO 8601 date / datetime |
  | `Email` | RFC 5322 (simplified) |
  | `URL` | RFC 3986 absolute URL |
  | `URLPath` | URL path component (no scheme) |
  | `IPv4`, `IPv6` | IP addresses |
  | `IntegerString` | `-?\d+` |
  | `DecimalString` | `-?\d+(\.\d+)?` |
  | `Base64`, `Base64URL` | RFC 4648 standard / URL-safe |
  | `Hex` | hexadecimal string |
  | `Slug` | `[a-z0-9-]+` |
  | `Identifier` | identifier (programming-language style) |
  | `SafeFilename` | filename with no path separators or traversal |
  | `MIMEType` | RFC 6838 media type |
  | `LanguageTag` | BCP 47 |
  | `CountryCode` | ISO 3166-1 alpha-2 |
  | `CurrencyCode` | ISO 4217 |
  | `JWT` | RFC 7519 JWT format |

- **Subtyping.** Nominal name equality. Library is an anti-chain.
- **Join / meet.** Join of distinct names → unrefined `String`; meet of distinct names is an *intersection approximation*. MR-draft-2026-09 rejects unsupported type-level intersections. In branch narrowing, an unsupported operation leaves the binder at its input refinement on both branches; conjunction representations are a future extension. `String<pat=∅>` may be produced only when disjointness has been proved; distinct names alone do not prove disjointness (`IntegerString` and `DecimalString` overlap).
- **Tool boundary check (formal rule).** Pattern-typed tool inputs and outputs are validated against the named regex by the runtime at the JSON I/O boundary. **Error-enum elaboration:** at *tool declaration* time, every Pattern annotation appearing on a tool's input or output position elaborates the tool's declared error enum:

  ```
  Γ ⊢ tool t : τ_in -{ε}-> Result<τ_out, String<S>>     elaborated:
  S' = S ∪ {"InvalidPattern_<NAME>" : NAME ∈ pat-annotations(τ_in) ∪ pat-annotations(τ_out)}
  ────────────────────────────────────────────────────────────────────────
  Γ ⊢ tool t : τ_in -{ε}-> Result<τ_out, String<S'>>
  ```

  All match exhaustivity and synthesis rules (§4.5.2) operate on the *elaborated* `S'`. Operationally, runtime regex failure injects `Err("InvalidPattern_<NAME>")` into the existing Result error path; the type and operational behavior of the elaborated tool are consistent (T11).
- **In-program Pattern values** (e.g., a literal narrowed via `match` to `String<{"abc-..."}>`) carry their pattern statically and require no runtime check; the elaboration applies only to tool I/O boundaries.
- **Failure killed.** F8.

The named library was chosen by surveying `pattern:` constraints in Stripe, GitHub, Slack, AWS, Twilio, and FHIR OpenAPI specifications; coverage reported as E6 in §8.

#### 4.2.5 Brand

- **Syntax.** `τ<:b>` for `b` declared. Brand declarations: `brand b : τ;`.
- **Semantics.** Nominal tag attached to a base type.
- **Subtyping.** **Nominal disjointness.** `τ<:b₁>` is not a subtype of `τ`, and not a subtype of `τ<:b₂>` for `b₁ ≠ b₂`.
- **Join / meet.** Equal brands join and meet to that brand. Distinct brands have no implicit common branded type: a branch join is undefined unless both branches explicitly convert to an allowed common type (usually the unrefined base type); the checker rejects the join rather than silently erasing the brand. A distinct-brand meet is not a proof of runtime emptiness and must not produce bottom. A future union/existential brand type requires its own elimination rules.
- **Conversion.** Only via declared coercions: `coercion c : τ<φ_in> -{Pure}-> τ<:b>`. Coercions are *nominal* (only the `coercion` keyword introduces brands) and:
  - Must be `Pure` (T-Coercion-Decl).
  - Input refinement φ_in must be **non-trivial**, defined precisely as: `φ_in` carries at least one component of kind k ∈ {Pattern, Enum, Range, Length, another Brand} such that **(strictness)** the component is *strictly* below the kind's top when that top exists; a declared named Brand instead satisfies the strictness criterion directly (no implicit branded top is assumed) **and (non-vacuity)** the component is *strictly* above the kind's bottom. The trivial-top and bottom predicates are checked after **canonicalization**, defined per kind: Range `Int<a..b>` with `a ≤ min_int` is canonicalized to `Int<-∞..b>` and `b ≥ max_int` to `Int<a..∞>`, so an LLM emitting `Int<0..max_int>` cannot bypass the check (the well-formedness checker treats it as the trivial Length top `Int<0..∞>`). Length top is `Int<0..∞>` (post-canonicalization). Enum top on `String` is *unreachable in surface syntax* (the kind requires `S` to be a finite, listed set; there is no surface form for "all strings"), so the trivial-top check on Enum reduces to "`S` is finite and nonempty," which is what the kind's well-formedness already requires. Bottom predicates: `Enum<∅>`, `pat=∅`, `Int<⊥>`, `<:∅>`, etc. coercions from uninhabited inputs are rejected so that `ex falso` cannot vacuously promote arbitrary brands. This prevents `coercion` from being a `dangerously_assert_brand` in disguise *and* prevents the vacuous-coercion loophole.

  - **Brand-laundering audit qualifier.** A coercion `coercion launder : τ<:b₁> -{Pure}-> τ<:b₂>` (Brand → Brand) satisfies the non-trivial-input check (`<:b₁>` is a declared named brand satisfying the explicit Brand criterion) but represents a deployer-declared brand re-labeling. The corresponding T7 statement (§6.3) is therefore **modulo the deployer's review of the coercion table**: `lambda_rtool audit-coercions program.ltool` lists every coercion declaration with its source location, kinds of the input refinement components, and (for Brand→Brand coercions) a flagged warning. Production deployments under `--audit-mode strict` reject Brand→Brand coercions unless they carry an attestation comment in the same form as `dangerously_assert_sink` (`// audited: <reviewer>, <date>, <ticket-id>`). This makes the audit obligation symmetric with the sink-mediation discipline.
  - Output refinements are exactly as declared; other-kind components on input are not auto-propagated.
- **Composition.** Brands compose with other kinds: `String<pat=UUID, :UserId, sink=SQL[Fragment(Literal)]>`.
- **Audit.** `lambda_rtool audit-coercions program.ltool` lists all coercion declarations with source locations.
- **Failure killed.** F9.

#### 4.2.6 Taint

(a) **Default-raw in program bodies; explicit at tool boundaries.**

- **Program bodies:** unannotated `String` denotes `String<raw>` (default).
- **Tool declarations (the forcing function):** every `String`-typed parameter of every declared tool **must** carry one of:
  - `<sink=S>` (or `<sink=S[P]>`): a grammar-mediated sink position;
  - `<raw>`: explicit assertion that this parameter accepts unsanitized input;
  - `<plaintext>`: explicit assertion that this parameter is *not* a grammar-mediated sink (e.g., a display name, a textarea body whose receiver does its own validation, an opaque token).

  A tool declaration with an unannotated `String` parameter is a **type error at declaration time**. This converts deployer responsibility from "remember to declare every sink" to "answer one question per tool parameter." The closed-grammar property is preserved per program.

(b) **Per-sink labels with positions.** A single `sanitized` label conflates SQL/Shell/HTML safety; even within a sink, the same escape function is unsafe across positions. λ-RTool parameterizes:

```
Sink ::= S | S[P]
S    ∈ BuiltinSinks ∪ DeclaredSinks
P    ∈ position parameters per sink (see below)
```

| Built-in sink | Positions | Notes |
|---------------|-----------|-------|
| `SQL` | `Fragment(Literal)`, `Fragment(Identifier)`, `Fragment(Keyword)`, `Fragment(OrderDirection)`, `Fragment(NumericLiteral)`, `Fragment(LikePattern)`, `Template`, `Final` | `Final` is produced only by `template_sql`; `Template` introduced only by `trusted` literals. `LikePattern` is distinct from `Literal` because `%`/`_` survive parameterization. **`OrderDirection`** is a narrow position whose sanitizer accepts only `ASC`/`DESC`/`asc`/`desc` (case-insensitive); it is *not* a subset of `Keyword` because `Keyword`'s sanitizer is far more permissive. The recommended pattern for `ORDER BY ${col} ${dir}` is to type `col` as `<sink=SQL[Fragment(Identifier)]>` and `dir` as `<sink=SQL[Fragment(OrderDirection)]>`. |
| `Shell` | `DoubleQuoted`, `SingleQuoted`, `Unquoted` | Shell-string form. `Unquoted` is retained for argv-string contexts but is intrinsically high-risk; deployers are encouraged to prefer `ArgV`. |
| `ArgV` | (no positions) | Argv-element form, intrinsically safe from shell metacharacters |
| `HTML` | `Body`, `AttrDoubleQuoted`, `AttrSingleQuoted`, `AttrUnquoted`, `EventHandler`, `URL`, `Script`, `ScriptJSON`, `Style`, `Comment`, `IframeSrcdoc` | OWASP XSS contexts. `EventHandler` is the JS-context inside `onclick=`/`onload=`/etc., distinct from `Script`. **`ScriptJSON`** is a refinement of `Script` for the OWASP "JSON in HTML" pattern (`<script>var data = ${json};</script>`); its sanitizer escapes `</`, ` `, ` `, and JSON-in-HTML-specific edge cases. **`IframeSrcdoc`** is the `<iframe srcdoc="${x}">` context whose inner content is parsed as HTML, *not* as text; treating it as `AttrDoubleQuoted` would be a documented CVE-class error; its sanitizer must do double-encoding (HTML-attribute then HTML-document). |
| `URL` | `Scheme`, `Authority`, `UserInfo`, `Path`, `Query`, `Fragment` | URL-component form. The `URL` Pattern in §4.2.4 enforces shape; the `URL` *sink* enforces position-specific encoding. **`UserInfo`** is split out from `Authority` because userinfo encoding rules (RFC 3986 §3.2.1, allowed character set) differ from authority/host encoding; conflating them was the root cause of CVE-2017-5638-class redirect-credential-leak vectors. URL sanitizers for `Scheme` enforce a deployer-configured allowed-scheme list (default: `https`, `http`, `mailto`); this prevents `javascript:` / `data:` smuggling. |
| `Path` | `Component` | Filesystem-path component. Sanitizer rejects path separators, `..`, NUL, and absolute paths. Closes the path-traversal class (top-3 OWASP). |

**Fragment vs. Final positions.** Sanitizer outputs are typed `S[Fragment(...)]`; ordinary concat does not preserve sink labels. The only way to produce `S[Final]` (the position accepted by tool parameters typed `<sink=S>` without further annotation) is the `template_S` combinator (§4.2.7). This prevents the *adjacent-position-injection* failure mode where, e.g., a "trusted" SQL prefix concatenated with a sanitized literal produces SQL injection because the trusted fragment didn't commit to its quoting context.

**User-declared sinks.** `sink NAME { positions = {…}; safe_int_conversion = bool };` declares additional sinks per program. Declared sinks have the same lattice and meet/join behavior as built-ins; their position set and safe-conversion flag are part of the declaration. Sink names are nominal at file scope.

- **Position tags are invariant.** Tool-parameter shorthand `<sink=S>` (no position) elaborates at declaration time to `<sink=S[Final]>`; in program bodies the elaboration is the same when the type is in *checking* position. There is **no `sink=S[P] ≤ sink=S`** subtyping rule: a `Fragment(Literal)`-tagged value cannot flow into a position requiring `S[Final]` (which is the only legal sink-shape at tool boundaries). This closes the "sanitized fragment passes for final" hole.
- **Subtyping (other directions).** `sink=S[Final]` ≤ `raw` (a sanitized final form is also a raw string for non-sink uses, but never the converse); `<plaintext>` is a separate nominal representation, incomparable to `raw` and every sink. Cross-sink and cross-position labels are anti-chain.
- **Join / meet.** Within a sink: equal positions kept; differing positions have no certified common sink label and therefore join only to `raw` when both operands are raw-representable; their meet is bottom only when the component intersection is proved empty. A join involving `<plaintext>` is undefined unless an explicit conversion is declared; it must not silently become `raw`. These are partial joins where the nominal domains have no common certified upper bound.
- **String operation propagation.** `s₁ ++ s₂` produces `String<raw>`. Sink-typed strings cannot be combined by concat; to build a sink-typed string from multiple fragments, use the `template_S` combinator (§4.2.7). This is the structural rule that prevents adjacent-position injection. Arbitrary string transformations (substring, replace, trim, case conversion, decoding) likewise return `String<raw>`: they MUST NOT preserve `S[Final]` or `S[Fragment(...)]` via unary join (slicing `SELECT 'DROP TABLE users'` into `DROP TABLE users` would break T9). Certification is preserved only by unchanged forwarding or an operation with a separate preservation lemma.
- **Numeric/boolean conversion.** Integer-to-string and boolean-to-string can produce `String<sink=S[Fragment(P)]>` only when the sink declaration's `safe_int_conversion` (or `safe_bool_conversion`) flag is `true` for that position. Built-in declarations:
  - `SQL.Fragment(Literal)`: int true, bool true (numeric literals are syntactically safe in literal contexts).
  - `SQL.Fragment(NumericLiteral)`: int true, bool false.
  - `SQL.Fragment(Identifier)`, `SQL.Fragment(Keyword)`, `SQL.Fragment(OrderDirection)`, `SQL.Fragment(LikePattern)`: int false, bool false.
  - `Shell.DoubleQuoted`, `Shell.SingleQuoted`: int true, bool true (a number cannot contain shell metacharacters once quoted).
  - `Shell.Unquoted`: int **false**, bool **false**. **Reason: the leading-dash injection vector**; `--rf`, `-9999`, etc., are valid integers but parse as flags ("argv smuggling" against shell utilities). Integer values bound for unquoted shell positions must transit a sanitizer that prefixes a `--` end-of-options separator or rejects negative integers.
  - `ArgV`: int true, bool true.
  - `HTML.Body`: int true, bool true.
  - `HTML.AttrDoubleQuoted`, `HTML.AttrSingleQuoted`: int true, bool true.
  - `HTML.AttrUnquoted`, `HTML.EventHandler`, `HTML.URL`, `HTML.Script`, `HTML.ScriptJSON`, `HTML.Style`, `HTML.Comment`, `HTML.IframeSrcdoc`: int false, bool false.
  - `URL.Scheme`, `URL.Authority`, `URL.UserInfo`, `URL.Path`, `URL.Fragment`: int false, bool false.
  - `URL.Query`: int true *for non-negative ints only* (`Int<0..>`); int false for unrestricted `Int`. **Reason:** URL Query positions routinely accept page numbers, offsets, IDs (`?page=42&limit=20`); a non-negative integer contains no URL metacharacters and no flag-parsing semantics (URL parsers do not treat leading `-` as a flag). For unrestricted `Int` (admitting negative values), a leading `-` could combine adversarially with downstream consumers that *do* parse flags, so the safe-conversion rule restricts to non-negative. Concretely, `int_to_string_at URL Query : Int<0..> -{Pure}-> String<sink=URL[Query]>` is admitted; `int_to_string_at URL Query : Int -{Pure}-> ...` is a type error. This avoids the ergonomic trap of forcing a sanitizer for a structurally-safe page number.
  - `Path.Component`: int false, bool false (filesystems may treat numeric strings as flags, depending on consumer).

  User-declared sinks specify per-position safety in the `sink` declaration.

  This addresses *syntactic* safety. *Semantic* safety at the sink (e.g., the SQL type system accepting an integer where a string is expected) remains the deployer's responsibility.
- **Canonical serializers for safe-int / safe-bool conversion (specification).** Where the safe-conversion table allows int-to-string or bool-to-string, the runtime uses *canonical* serializers, not implementation-defined formatting. The canonical forms are:
  - **Integers (any sink):** `"-"?[1-9][0-9]*` for nonzero, `"0"` for zero. No leading zeros (`"00042"` is rejected as non-canonical), no `+` sign, no separators (`"1_000"` rejected), no scientific notation (`"1e10"` rejected), no hex/octal prefix. For `URL.Query` specifically, the `Int<0..>` restriction additionally forbids the leading `-`, so the serializer's output shape is `[1-9][0-9]*|0`. Negative-integer conversions to positions where `safe_int_conversion = true` (e.g., `SQL.Fragment(NumericLiteral)`) emit the leading `-`; downstream consumers must therefore handle `-`-prefixed integers in those positions, which is documented per sink.
  - **Booleans:** `"true"` / `"false"` (lowercase) for SQL, JSON-shaped sinks, and λ-RTool-internal use; `"1"` / `"0"` for sinks that explicitly request integer-shape booleans (none in the current built-in table; user-declared sinks may opt in).

  Implementations must use these canonical forms; an implementation that emits leading-zero integers, scientific notation, or non-canonical booleans is non-conforming. This closes the *transport-vs-receiver-semantics gap*: `URL.Query` int-true is sound at the URL syntactic level, but *receiver-semantic* parses (`int(s, 0)` in Python's auto-base mode → `00042` as octal) are the deployer's responsibility *unless* the canonical form rules out the ambiguity. The canonical form does rule out the leading-zero case but does not rule out arbitrary-precision-vs-`int32` mismatch; the latter remains the deployer's responsibility (§5.3).

- **Conversion from `raw`.** Only via declared sanitizers (`String<raw> -{Pure}-> String<sink=S[Fragment(P)]>`). Sanitizer purity is mandatory (T-Sanitizer-Decl).
- **Sanitizer signature with totality.** Sanitizers are typed `String<raw> -{Pure}-> Result<String<sink=S[Fragment(P)]>, String<{"InvalidInput"}>>`. Returning a Result preserves λ-Tool's no-unhandled-errors story for inputs that exceed implementation limits (length, encoding, regex catastrophic-backtrack). Programs match on the Result; non-Result sanitizer signatures are deprecated (kept for backward compatibility with literal-known-safe inputs only).
- **Trusted compile-time literals.** `trusted "..." : String<sink=S[Fragment(P)]>` introduces a sanitized fragment from a literal in the program text. `trusted` literals must be string-constant expressions (not concatenations); they are syntactically auditable and listed by `lambda_rtool audit`.
- **Trusted runtime sources (`trusted_source`).** For runtime-trusted constants (config files, environment variables, server-curated values), top-level declarations come in two forms:

  ```
  -- Direct form, restricted to Fragment(Literal) only:
  trusted_source db_endpoint  : String<sink=SQL[Fragment(Literal)]>  from env "DB_ENDPOINT";

  -- Sanitized form, required for any other position:
  trusted_source feature_flag : String<sink=SQL[Fragment(Identifier)]>
                              from env "DB_FEATURE_FLAG"
                              via   escape_sql_ident;
  ```

  These declare the source once at program startup, audit-logged once at startup, and produce the typed value globally. Distinct from the per-call escape hatch.

  **Position restriction (parse-enforced).** The *direct* form (without `via`) is restricted to `<sink=S[Fragment(Literal)]>` only; the most syntactically constrained position with the strongest safe-conversion properties. Any other position requires the *sanitized* form, which mandates a `via <sanitizer>` clause. The sanitizer is run at program startup; if the sanitizer returns `Err`, the program panics at startup (audit-logged). This closes the **`trusted_source` Keyword/Identifier bypass**: an env-controlled `DB_KEYWORD` value tagged `Fragment(Keyword)` can no longer carry `; DROP TABLE users; --` payloads, because the deployer must run it through `escape_sql_keyword` (which validates the byte sequence is a SQL keyword) at startup. The type system enforces "Keyword by deployer-asserted runtime origin" → "Keyword by deployer-asserted runtime origin *and* validated against a position-specific sanitizer." Additionally, `[Template]` and `[Final]` are parse-rejected for both forms; the `Template` position is reserved for `trusted "..."` *literals* whose body the parser inspects for `?:Position` slots, and `[Final]` comes from `template_S` only.
- **Per-call escape hatch (`dangerously_assert_sink`).** `dangerously_assert_sink(s, S[P], justification, reviewer) : String<sink=S[P]>` for runtime values that cannot be sanitized but are justified by deployer review. The keyword is a special form (not a function); the parser enforces a *layered* discipline:
  - **Two-field assertion.** Both `justification` and `reviewer` must be string literals; the parser rejects non-literals before type checking. The `reviewer` field is intended to carry a signed-off-by line, GitHub handle, or named human reviewer.
  - **Justification format under `--audit-mode strict`.** Production builds use strict mode, which additionally enforces:
    - The `justification` literal must contain at least one of: `(a)` a substring matching `^[A-Z]+-\d+$` (issue tracker ticket pattern, e.g., `SEC-1234`), or `(b)` a URL substring (`https://…`), or `(c)` a `Signed-off-by: …` line. Plain string padding (`"aaaaaaaaaaaaaaaaaaaaa"`) does not satisfy strict mode; the parser rejects it as `JustificationFormatViolation` at compile time.
    - The `reviewer` literal must be non-empty and not equal to the asserter's compile-time identity (deployer-configured; defaults to git author).
  - **Per-program count threshold (strict mode is *self-limiting*).** Strict mode fails compilation if the program contains more than `K_total` total `dangerously_assert_sink` calls or more than `K_per_position` calls targeting the same `(S, P)` pair. Defaults: `K_total = 5`, `K_per_position = 2`. **In strict mode these thresholds are hard-capped:** `K_total ≤ 20` and `K_per_position ≤ 5` regardless of deployer configuration; configurations exceeding the cap are rejected at parse time as `StrictModeThresholdExceeded`. Non-strict mode allows arbitrary thresholds (or no threshold). The thresholds themselves are emitted to the audit log at startup, and they may be set only in source-controlled config (parser rejects threshold settings sourced from environment variables or runtime config). Higher counts indicate the deployer should be writing a sanitizer, not asserting per-call; the hard caps prevent strict mode from being self-defeating via threshold inflation.
  - **Position tag mandatory.** The asserted target must include a position tag (`S[P]`); the bare `S` form is rejected to prevent accidental promotion to `Final`. `S[Template]` and `S[Final]` are parse-rejected as targets (assertions at these positions would bypass `template_S` mediation entirely).
  - **Audit propagation.** Calls emit an `Audit` effect that propagates through the type system; pure functions cannot transitively call `dangerously_assert_sink`. Source location, justification, reviewer, and timestamp are written to the audit log on every invocation.

  These layered checks make strict-mode strict in a way the eye can read: a deployer satisfying strict mode is making a deliberate, auditable, ticket-linked, named-reviewer assertion, not padding a string to a length threshold.
- **Failure killed.** F10 (string-concat injection into mediated sinks).
- **Threat model.** §5.

#### 4.2.7 Template Combinators (the only producer of `S[Final]`)

A template combinator constructs a final, sink-position-tagged string from a parameterized template plus a list of position-tagged fragment values. SQL example, using closed *fragment intro forms* instead of a value-dependent record:

```
-- Opaque tagged-value type (built-in primitive); no general sums introduced.
type SqlFragment;

-- The closed family of intro forms that produce SqlFragment values.
-- Each constructor is a special-form keyword; it stores the position
-- tag at runtime so the combinator can match it against template slots.
sql_lit_frag     : String<sink=SQL[Fragment(Literal)]>        -{Pure}-> SqlFragment;
sql_ident_frag   : String<sink=SQL[Fragment(Identifier)]>     -{Pure}-> SqlFragment;
sql_keyword_frag : String<sink=SQL[Fragment(Keyword)]>        -{Pure}-> SqlFragment;
sql_numlit_frag  : String<sink=SQL[Fragment(NumericLiteral)]> -{Pure}-> SqlFragment;
sql_like_frag    : String<sink=SQL[Fragment(LikePattern)]>    -{Pure}-> SqlFragment;

-- The combinator returns a Result: arity- and position-mismatches against
-- the template's parsed slot vector are runtime errors, not silent fallthrough.
template_sql : (template  : String<sink=SQL[Template]>,
                fragments : List<SqlFragment>)
               -{Pure}-> Result<String<sink=SQL[Final]>,
                                 String<{"TemplateArityMismatch","TemplatePositionMismatch"}>>;
```

`String<sink=SQL[Template]>` is introduced **only** by `trusted "..."` literals whose body is a parameterized SQL template (containing typed slots `?:Literal`, `?:Identifier`, `?:Keyword`, `?:NumericLiteral`, `?:LikePattern`, validated at parse time). The literal's parsed slot vector is part of its compile-time type; at the call site, the slot vector is a static property of the (literal) template argument.

**Static vs dynamic checking: explicit specification.**
- *Static, type-level:* the type of each `SqlFragment` value is fixed by which intro form built it; only the closed family above can produce a `SqlFragment`. The fragment list type is `List<SqlFragment>`, a closed sum of position-tagged values. There are no value-dependent record types in λ-RTool.
- *Static, parser-level:* `trusted "..."`-typed-as-`SQL[Template]` literals are parsed at compile time; the parser extracts the slot vector (e.g., `[Identifier, Literal]`) and stores it on the value. A literal whose body fails template-parse is rejected at compile time.
- *Static, optional sharpening:* when both arguments to `template_sql` are syntactically a literal `trusted` template and a literal list of fragments, the type checker performs the slot-vs-fragment match at compile time, narrowing the result type from `Result<…, …>` to `String<sink=SQL[Final]>` (the error case is statically dead). Otherwise the result type stays a `Result` and the user must `match`.
- *Dynamic:* in the general case (template flowing through a `trusted_source` is forbidden by §4.2.6, so the template is either a literal or a let-bound literal, but the fragment list may be programmatically constructed), the combinator at runtime verifies arity and per-position tag match against the parsed slot vector; mismatch yields `Err`.

Analogous combinators: `template_html`, `template_shell` (the latter accepts an `argv` list, producing `sink=ArgV` directly without templating). Sanitizer + template is the parameterized-query analog at the type level; the type system mechanically enforces that the LLM uses templates rather than concat-with-trusted-prefix. This is the structural rule promoted to a forcing function.

**Why this is the right shape.** A naive concat rule preserved sink labels through `++` and produced `SQL[Literal]` from `trusted "WHERE name = '" ++ escape_sql_literal(user)`. That output type-checks but is SQL-injectable: the trusted prefix opens a quote that the sanitizer doesn't account for. The template combinator forces the LLM to express the structure-of-the-query separately from the values, which is also how parameterized-query APIs work.

### 4.3 Subtyping Summary

| Kind | Subtyping | Top | Bottom |
|------|-----------|-----|--------|
| Enum | Set inclusion | unrefined `τ` | `τ<∅>` |
| Range | Interval inclusion | `Int<-∞..∞>` | `Int<⊥>` |
| Length | Range on length | unrefined length | `len ∈ Int<⊥>` |
| Pattern | Nominal name equality; intersections are approximated or rejected unless disjointness is proved | unrefined `String` | internal bottom only when proved empty |
| Brand | Opaque nominal equality; distinct-brand joins are partial | no implicit branded top | no distinct-brand bottom |
| Taint | Per-sink lattice with positions; `plaintext` is a separate nominal representation | `raw` for raw strings; `plaintext` is incomparable | `String<⊥>` only for an explicitly empty component |

**Componentwise checking.** A type may carry refinements from multiple kinds. Subtyping is checked componentwise per kind: `τ<r₁,…> ≤ τ'<r₁',…>` iff τ ≤ τ' and `rₖ ≤ rₖ'` per k's rule. An absent component is the top only for domains that define a top (such as Enum, Range, and raw Taint); an opaque Brand or `<plaintext>` has no implicit top, so a required component must be present or supplied by an explicit conversion.

**Ex falso for bottom-typed bindings.** A typing rule:
```
Γ ⊢ ⊢_⊥ : τ<⊥_k> for any kind k
─────────────────────────────────
Γ, x : τ<⊥_k> ⊢ e : τ' for any τ'
```
holds: a binding whose type is uninhabited on any component can be given any result type by `ex falso`. This makes the "branch unreachable" warning semantically grounded: the unreachable branch type-checks trivially. **Lemma:** No closed value has type `τ<⊥_k>` for any kind k (proven by inversion on the introduction rules per kind).

**Bottoms per kind (single bottom convention).** Operationally, all per-kind bottoms `τ<⊥_k>` collapse to the same "no closed value has this type" semantics. Syntactically they are distinct (each kind has its own ⊥ symbol: `Enum<∅>`, `Int<⊥>`, `pat=∅`, `<:∅>`, etc.) so the well-formedness checker can pinpoint which component is uninhabited in diagnostics. The ex-falso rule applies whenever any single component is bottom; multiple-component bottoms are no stronger than any single bottom.

**Bottom propagation through products and rows (lemma).** If `τ<r₁,…>` carries a bottom in any component, every container that *requires* such a value is itself uninhabited:
- Record `{f: τ<⊥_k>, ρ}` is uninhabited (the field cannot be populated).
- Tuple `(τ<⊥_k>, τ')` is uninhabited.
- `List<len R, τ<⊥_k>>` is inhabited exactly when `0 ∈ R`; only the empty list can inhabit it, because any non-empty list requires a bottom-typed element.
- `Result<A, E>` is inhabited iff `A` is inhabited **or** `E` is inhabited: thus `Result<τ<⊥_k>, E>` is inhabited when `E` is inhabited (via `Err`), `Result<A, String<∅>>` is inhabited when `A` is inhabited (via `Ok`), and `Result<τ<⊥_k>, String<∅>>` (both arms uninhabited) is itself uninhabited.

Ex falso lifts to the container type: `Γ, x : {f: τ<⊥_k>, ρ} ⊢ e : τ'` for any `τ'`. Inversion on container introduction rules discharges the lemma; T11 progress invokes this when a containing record/tuple is bound but cannot be constructed. **Practical consequence:** record-typed binders whose any field has a bottom component admit ex-falso reasoning; the type checker emits a `Container-Uninhabitable` diagnostic to make this visible to the LLM.

**Pattern bottom is internal-only.** `String<pat=∅>` has no surface introduction form. It denotes an empty string language and may be inferred only when disjointness is established. Distinct names alone do not establish disjointness: URL and Email validators may overlap. The closed named-pattern grammar is not automatically closed under intersection; a complete internal lattice would require additional representation and proofs. Until those exist, reject unsupported type-level intersections and use the input refinement for both narrowing branches; never infer bottom from unequal pattern names alone.

### 4.4 Refined Arithmetic

#### 4.4.1 Range arithmetic (Result-typed when overflow possible)

For `x : Int<a..b>`, `y : Int<c..d>`, let H be the mathematical hull of the operation. The result type is determined by whether `H ⊆ [min_int, max_int]`:

| Op | Mathematical hull H | Result type |
|----|---------------------|-------------|
| `x + y` | `[a+c, b+d]` | `Int<H>` if `H ⊆ [min_int, max_int]`; else `Result<Int<H ∩ [min_int,max_int]>, String<{"Overflow"}>>` |
| `x - y` | `[a-d, b-c]` | same |
| `x * y` | `[min{ac,ad,bc,bd}, max{...}]` | same |
| `-x` | `[-b, -a]` | same |
| `x mod y` | See below | `Int<H>` (mod hull is bounded by `|y|`, never overflows) |

When `H` fits in machine `int`, the operator returns `Int<H>` directly (the common case for bounded inputs from refined tools). When `H` does *not* fit, the operator lifts to `Result`: the user must `match` to extract the value, exactly as for tool calls and Pattern.

**What is preserved under subsumption (precise statement).** The arithmetic operators are *type-stable* in the following sense: for every operator `⊕` and every input typing `x : τ_x`, `y : τ_y`, the synthesized result type `T(τ_x, τ_y)` is well-formed (the operator never becomes untypable). Subsuming inputs to wider supertypes can only widen `T(τ_x, τ_y)` monotonically: from `Int<H>` to `Result<Int<H'>, Overflow>` when the wider hull H' no longer fits in machine `int`. **What is *not* preserved is local substitutability of the surrounding term.** If a term `e_succ` consumed `(x + y) : Int` directly, subsuming x to a wider type may force the result to lift to `Result<Int, Overflow>`, and `e_succ` will no longer type-check without an explicit `match`.

This is an **elaboration property** (gradual-typing-style cast insertion at refinement boundaries: Knowles-Flanagan 2010), **not** a substitution lemma. The standard substitution lemma needed for T11 is restricted to closed-program reduction, where the synthesized type at each subterm is fixed by inference and not perturbed by subsumption. The static surface-syntax claim is the type-stability one above; the operational claim used in T11 is the standard one.

**Why not "type error on overflow."** A precondition-style design that makes an overflowing arithmetic expression a type error is not type-stable: a program that type-checks under `x : Int<1..1000>` would fail to type-check under `x : Int<-∞..∞>` (the legal supertype). Lifting to `Result` keeps the bounded-input case ergonomic (no `match` needed when `H` fits) and preserves type-stability across subsumption.

**Audit-mode strict.** `--audit-mode strict` rejects programs that bind the `Overflow` Err arm to a default catch-all (`Err(_) => …`); each Overflow site must be explicitly considered, mirroring the `dangerously_assert_sink` discipline.

**Division (full sign-case analysis under OCaml's truncated-toward-zero semantics).** OCaml's `/` truncates toward zero, not toward negative infinity. The result range is computed as the convex hull of:

- For `c > 0` (strictly positive divisor): corner candidates `{trunc(a/c), trunc(a/d), trunc(b/c), trunc(b/d)}`, plus a slack of 1 in each direction to account for truncation rounding (specifically, the result range is `Int<min{...} - 1 .. max{...} + 1>` clamped to the obvious arithmetic bounds). The slack absorbs the difference between mathematical floor/ceiling division and OCaml's truncation.
- For `d < 0`: symmetric.
- For `c ≤ 0 ≤ d` (divisor straddles zero, including the zero divisor case): convex hull of the strict-sign sub-ranges plus `{0}` (because `n / 0 = 0` per λ-Tool's totalization).
- For `c = d = 0`: `Int<0..0>`.

The slack-of-1 trick is documented (Knuth TAOCP §1.2.4 Ex.3); a worked counterexample is the `Int<-5..-2> / Int<-3..-1>` case from common analysis, which under OCaml semantics requires `Int<0..5>` (mathematical hull `{1..5}` plus the truncation-toward-zero edge case `-2 / -3 = 0`).

**Modulo.** OCaml's `mod` returns a value with the sign of the dividend. For `x : Int<a..b>`, `y : Int<c..d>`:
- `c > 0` (strictly positive divisor): `Int<-(d-1)..(d-1)>` for general `x`; `Int<0..d-1>` if `a ≥ 0`.
- `d < 0`: symmetric.
- Divisor includes 0: convex hull of strict-sign sub-ranges plus `{0}` (`n mod 0 = 0` per totalization).

#### 4.4.2 Total-division reconciliation

`Int<1..> / Int<1..>` includes 0 (e.g., `1 / 100 = 0`). Range arithmetic is conservative on the lower bound for division. The original safety property (no division-by-zero crash) is preserved. Empirical incidence (E-Div, §8.8) is reported.

#### 4.4.3 Length arithmetic

- `s₁ ++ s₂` where `sᵢ : String<len Rᵢ>`: `len = R₁ + R₂` (Range addition with the precondition).
- `xs ++ ys` analogous.
- `tail : List<len≥1, T> → List<len≥0, T>`.
- `take n xs`, `drop n xs` for `n : Int<a..b>`, `xs : List<len [l..u], T>` use separate sound bounds:
  - `take`: `length ∈ [min(a,l), min(b,u)]`;
  - `drop`: `length ∈ [max(0,l-b), max(0,u-a)]`.
  Here `n` is required to be non-negative; a clamping policy for negative `n`, infinite endpoints, and machine arithmetic must be specified separately. These are independent input ranges, not a shared formula.

### 4.5 Composition With Existing Mechanisms

#### 4.5.1 Refinements + Rows

Tool declarations carry refined fields:

```
tool set_status : {id: String<:OrderId>, status: String<{"OPEN","CLOSED","SHIPPED"}>}
                  -{Write}-> Result<{ok: Bool},
                                     String<{"NotFound","Forbidden"}>>;
```

Row projection preserves refinements: if `r : {f : τ<φ>, ρ}`, then `r.f : τ<φ>`.

#### 4.5.2 Refinements + Result (Errors as Enums)

Refined errors:

```
tool fetch_user : {id: String<:UserId>}
                  -{Read}-> Result<{name: String, email: String<pat=Email>},
                                    String<{"NotFound","Unauthorized","Forbidden","RateLimited"}>>;
```

After Pattern-elaboration (§4.2.4), the actual error enum becomes `S' = S ∪ {"InvalidPattern_Email"}`. Match exhaustivity checks against `S'`.

**Tool error-enum well-formedness.** Tool error enums are declared at concrete sets at the *declaration* site (no width subtyping on the declared enum). Width subtyping applies at use sites; **match operates on the synthesized (most-precise) scrutinee type**, not on a checking-mode expected type. This makes exhaustivity, dead-arm diagnostics, and residuals deterministic.

**T-Match-Refined-Err** (full coverage):
```
Γ ⊢ e ⇒ Result⟨A, String<S'⟩⟩; ε     (S' is the elaborated enum)
Γ, x:A ⊢ e₀ ⇒ τ; ε₀
∀i ∈ [1..n]: lᵢ ∈ S', Γ, y:String<{lᵢ}> ⊢ eᵢ ⇒ τ; εᵢ
{l₁, …, lₙ} = S'      (exhaustive)
─────────────────────────────────────────────────────────────────
Γ ⊢ match e {Ok(x) ⇒ e₀, Err(lᵢ) ⇒ eᵢ for i ∈ [1..n]} ⇒ τ; ε ∪ ε₀ ∪ ⋃ εᵢ
```

Side condition `lᵢ ∈ S'` rejects arms for non-declared literals.

**T-Match-Refined-Err-Default** (partial coverage with default):
```
S″ = {l₁,…,lₙ} ⊆ S', R = S' \ S″ (residual)
∀i ∈ [1..n]: Γ, y:String<{lᵢ}> ⊢ eᵢ ⇒ τ; εᵢ
Γ, y:String<R> ⊢ e_def ⇒ τ; ε_def
─────────────────────────────────────────────────
Γ ⊢ match e {Ok(x) ⇒ e₀, Err(lᵢ) ⇒ eᵢ for i ∈ [1..n], Err(_) ⇒ e_def}
   ⇒ τ; ε ∪ ε₀ ∪ ⋃ εᵢ ∪ ε_def
```

If `R = ∅`, the default arm is unreachable (warning, type checks via ex falso on `String<∅>`).

#### 4.5.3 Refinements + Linear Types

`!String<sink=SQL[Fragment(Literal)]>` is a single-use SQL-literal-fragment-sanitized string. Linearity is enforced by context-splitting; refinements by subtyping at use sites.

**T-Match-Linear:**
```
Γ; Δ ⊢ e : !τ<S>     ∀i ∈ [1..n]: Γ; Δᵢ, y : !τ<{lᵢ}> ⊢ eᵢ : τ'
{l₁, …, lₙ} = S      (or default arm covers residual)
contexts merge by (variable name, base type, usage count); refinements are local to arms
─────────────────────────────────────────────────────────────────
Γ; Δ, ⊕Δᵢ ⊢ match e {…} : τ'
```

The scrutinee is consumed once by the match; arm binders are fresh linear bindings.

**Narrowing-vs-consumption.** The narrow operator on linear `x` in `if length(x) ≥ 1 then …` is non-consuming: it produces a refined view of the same binder. `x` is consumed by its first non-narrowing use, as in λ-Tool.

#### 4.5.4 Refinements + Match (formal narrowing)

For non-Result match scrutinees, T-Match-Narrow analogous to T-Match-Refined-Err, with the same synthesized-scrutinee discipline.

#### 4.5.5 Refinements + If (closed grammar of narrowable predicates)

Narrowing applies only to a fixed grammar of recognized predicate forms. Outside this grammar, no narrowing (sound default).

**Narrowable predicate grammar P:**
```
P  ::=  x op k                   where op ∈ {==, !=, <, ≤, >, ≥}, k literal
      | x == "lit" | x != "lit"  where x : String<S>
      | length(x) op k           where x : String<…> or List<…, …>
      | not P
      | P₁ && P₂
      | P₁ || P₂
```

**Per-form `narrow` table.** For a binder `x : τ<φ>`:

| Form | `(φ_then, φ_else)` |
|------|---------------------|
| `x == k` (`k` integer) | `(φ ⊓ Range<k..k>, φ)` (the complement of a singleton integer is not representable as a single closed interval, so the else-branch falls back to `φ`) |
| `x op k` (`op ∈ {<, <=, >, >=}`) | corresponding closed interval refinement (`Int<..k-1>` / `Int<k..>`, etc.) |
| `x == "lit"` | `(φ ⊓ Enum<{lit}>, φ ⊓ Enum<S \ {lit}>)` when `φ` carries an existing finite `Enum<S>`; otherwise `(φ ⊓ Enum<{lit}>, φ)` |
| `x != "lit"` | swap |
| `length(x) op k` | refines Length component analogously (falling back to `φ` on unrepresentable complements) |

**Narrowing distribution under boolean connectives.** Narrowing produces a *context-update* `Δ : Var → RefinedType`, defined by induction on P. The construction proceeds in two passes per binder `x : τ<φ>`:

**Pass 1 (relevance).** Compute the *x-relevant* skeleton of P:
- `relevant(P, x) = true` iff `x ∈ FV(P)` and `x` appears under at least one form admitted by the per-form table; otherwise `relevant(P, x) = false`.

**Pass 2 (per-binder narrow).** Per binder `x : τ<φ>`:
- If `relevant(P, x) = false`: `narrow(P, x:τ<φ>) = (φ, φ)`. **This is the absorbing case.**
- If `P` is a leaf form (`x op k`, `x == "lit"`, `length(x) op k`): per the per-form table, returning `(φ_t, φ_e)` with both components `⊑ φ` (falling back to `φ` whenever the complement is unrepresentable in the single-interval / existing-finite-enum grammar).
- `narrow(not P, x:τ<φ>) = (φ_e_P, φ_t_P)` where `(φ_t_P, φ_e_P) = narrow(P, x:τ<φ>)`.
- For binary connectives, *first* fold x-irrelevant subterms to `(φ, φ)` via Pass 1 *before* combining. Concretely, define `Pᵢ' = if relevant(Pᵢ, x) then Pᵢ else ⊤_x` (where ⊤_x denotes the trivial predicate that returns `(φ, φ)` for binder x). Then:
  - `narrow(P₁ && P₂, x:τ<φ>) = (φ_t_1' ⊓ φ_t_2', φ ⊓ (φ_e_1' ⊔ φ_e_2'))`.
  - `narrow(P₁ || P₂, x:τ<φ>) = (φ ⊓ (φ_t_1' ⊔ φ_t_2'), φ_e_1' ⊓ φ_e_2')`.

**Why Pass 1 is the right framing.** The two-pass construction (relevance fold, then combine) is the standard way to extend single-binder narrowing to multi-binder predicates *and* arrive at a uniform proof structure for the clamping invariant below. For binders unmentioned by a subterm, treating that subterm as ⊤_x (returning `(φ, φ)`) is exactly the projection that makes the binary connective rules sound. The next paragraph works the disjunction case in full to show the construction's behavior; the clamping-invariant lemma below proves soundness for all P ∈ grammar.

**Multi-variable example, fully worked.** `P = (x == "OPEN") || (y > 0)`, with `x : String<φ_x>`, `φ_x = Enum<{"OPEN","CLOSED"}>`, and `y : Int<φ_y>`, `φ_y = Int<-∞..∞>`.

*For x:* P₁ = `x == "OPEN"` is x-relevant, giving `narrow(P₁, x) = (φ_x ⊓ {"OPEN"}, φ_x ⊓ {"CLOSED"})`. P₂ = `y > 0` is x-irrelevant; Pass 1 sets P₂' = ⊤_x, so `narrow(P₂', x) = (φ_x, φ_x)`. Pass 2 disjunction:
```
narrow(P₁ || P₂', x) = (φ_x ⊓ ((φ_x ⊓ {"OPEN"}) ⊔ φ_x), (φ_x ⊓ {"CLOSED"}) ⊓ φ_x)
                     = (φ_x ⊓ φ_x,                       (φ_x ⊓ {"CLOSED"}))
                     = (φ_x,                              φ_x ⊓ {"CLOSED"})
```
**Then-branch unrefined** (because `y > 0` could be the reason the disjunction is true; we cannot conclude `x == "OPEN"`). **Else-branch refined to `{"CLOSED"}`** (because the disjunction being false means both subterms are false, so `x ≠ "OPEN"`). Both components are ⊑ φ_x, satisfying the clamping invariant.

*For y:* by symmetry, then-branch `(φ_y, ...)` unrefined; else-branch refined to `Int<..0>` (i.e., `y ≤ 0`).

*For predicates mentioning both x and y in a single leaf* (e.g., `x + y > 0`): outside the closed grammar P, so `narrow(P, x) = (φ_x, φ_x)`, `narrow(P, y) = (φ_y, φ_y)`. Cross-binder refinement is intentionally not supported.

*For nested mixed-relevance predicates* (e.g., `(x == "OPEN") || (x == "CLOSED" && y > 0)`): Pass 1 applies recursively at every subterm. The inner `&&` has P₂_inner = `y > 0`, which is x-irrelevant, so it folds to ⊤_x. Thus the inner conjunction narrows `x` to `{"CLOSED"}` in its then-branch and leaves `x` at `φ_x` in its else-branch (the y-condition may fail independently). The outer `||` combines `narrow(P₁, x) = ({"OPEN"}, {"CLOSED"})` with `({"CLOSED"}, φ_x)`:
```
then = φ_x ⊓ ({"OPEN"} ⊔ {"CLOSED"}) = φ_x
else = {"CLOSED"} ⊓ φ_x = {"CLOSED"}
```
The else branch is therefore `x = "CLOSED"`, not bottom: for `x = "CLOSED"`, `y = 0`, the whole predicate is false. This is the required reachable counterexample to the earlier derivation.

**Clamping invariant (proof obligation).** For all P ∈ grammar and all x, `narrow(P, x:τ<φ>) = (φ_t, φ_e)` must satisfy (a) `φ_t ⊑ φ` and `φ_e ⊑ φ` (clamping); (b) if `c[x]` evaluates to `true` (resp. `false`), the runtime `x` satisfies `φ_t` (resp. `φ_e`). The leaf and connective cases indicate the intended induction, but a complete proof remains outstanding, especially for approximation joins and overlapping Pattern/opaque Brand components.
- *Base (per-form table):* by construction, every leaf form returns `(φ_t, φ_e)` with both components `⊑ φ` (falling back to `φ` for unrepresentable Range/Enum complements).
- *Inductive (binary connectives):* assume per-binder IH `φ_t_i' ⊑ φ` and `φ_e_i' ⊑ φ`. For conjunction then-branch: `φ_t_1' ⊓ φ_t_2' ⊑ φ_t_1' ⊑ φ`. For conjunction else-branch: `φ ⊓ (...) ⊑ φ` (the outer `φ ⊓` is the explicit clamp). For disjunction: symmetric. For partial domains (opaque Brand, overlapping Pattern, and nominal Taint/`plaintext` cases), an undefined meet or join makes narrowing return the original input refinement for that binder on both branches; it is never treated as bottom. This fallback preserves branch containment because branch values already satisfy the input refinement. Type-level joins outside narrowing remain rejected when undefined.

**T-If-Narrow** then updates *all* narrowed binders simultaneously: `Γ . narrow_then` produces `Γ` with each binder `xᵢ` rebound to `narrow(c, xᵢ:τᵢ<φᵢ>).then`.

`narrow(unrecognized, x:τ<φ>) = (φ, φ)`.

**T-If-Narrow (linearity-aware):**
```
Γ; Δ ⊢ c : Bool, c ∈ P recognizable
For each free binder xᵢ in c with Γ(xᵢ) = τᵢ<φᵢ> (non-linear) or Δ(xᵢ) = !τᵢ<φᵢ> (linear):
  narrow(c, xᵢ:τᵢ<φᵢ>) = (φ_t,i, φ_e,i)
Non-linear update: Γ_t = Γ[xᵢ ↦ τᵢ<φ_t,i>]ᵢ ; Γ_e analogous
Linear update:    Δ_t = Δ[xᵢ ↦ !τᵢ<φ_t,i>]ᵢ ; Δ_e analogous
                  (linearity status preserved; usage count unchanged; narrowing is non-consuming)
The condition c is type-checked against Δ_c, where Δ_c contains *non-consuming reads* of the
linear binders mentioned by c (length(x), x op k, x == lit are non-consuming by definition; the
narrow-eligible predicate grammar P is structured so that no leaf form consumes a linear binder).
Γ; Δ_t ⊢ e_t ⇒ τ'; ε_t
Γ; Δ_e ⊢ e_e ⇒ τ'; ε_e
─────────────────────────────────────────────────
Γ; Δ ⊢ if c then e_t else e_e ⇒ τ'; ε ∪ ε_t ∪ ε_e
```

The simultaneous-update form makes multi-variable predicates well-defined: each binder is updated by the projection of `narrow(c, …)` onto that binder. **Linearity preservation:** the rebinding preserves both the linear modality `!` and the original usage count; narrowing is non-consuming, as documented in §4.5.3. Each branch's body type-checks against the same linear context (modulo the per-branch refinement update); the branches then merge at the `if`'s conclusion via the standard linear-merge rule (each linear binder must be consumed in both branches or in neither, per λ-Tool).

**Why the predicate grammar P is non-consuming.** Every leaf form in P (`x op k`, `x == "lit"`, `length(x) op k`) reads `x` without consuming it: integer comparison, equality, and length are all non-consuming projections. Boolean connectives compose non-consuming reads. The grammar's closure under non-consuming projection is what makes `narrow` linearity-respecting; an extension of P that admitted consuming forms would need a separate consumption analysis.

#### 4.5.6 Refinements + Bounded Combinators (with annotation propagation)

Refinements propagate through `map`, `filter`, `traverse`, `fold`. Combinator-position lambdas use **checking-mode against an input-derived parameter type**: when checking `map (fn x => body) xs` with `xs : List<n, A<φ_a>>`, the lambda's parameter type is supplied as `A<φ_a>` (read from the input list) and the lambda body is checked under `x : A<φ_a>`. The combinator itself synthesizes (`⇒`) its result type; the lambda is checked (`⇐`) against the input-derived parameter type (see §7.3 mode table). For top-level lambda definitions outside combinator position, parameter annotations are required (as in λ-Tool).

- **map** propagates the callback's output refinement: given `f : A<φ_a> -> B<φ_b>` and `xs : List<len R, A<φ_a>>`, `map f xs : List<len R, B<φ_b>>` (length preserved, element refinement comes from `f`'s return type, not blindly from `φ_a`).
- **filter** narrows via supported forms of P on Enum / Range / Length / Pattern components, retaining the input refinement when §4.5.5 requires fallback; Brand and Taint components preserved verbatim. The output type carries *all* original components plus narrowed components.
- **traverse** propagates the callback's `Result` payload refinement: given `f : A<φ_a> -{ε}-> Result<B<φ_b>, E>` and `xs : List<len R, A<φ_a>>`, `traverse f xs : Result<List<len R, B<φ_b>>, E>`.
- **fold** preserves an accumulator invariant `Acc<φ_acc>`: given `f : Acc<φ_acc> -> A<φ_a> -{Pure}-> Acc<φ_acc>`, `init : Acc<φ_acc>`, and `xs : List<len R, A<φ_a>>`, `fold f init xs : Acc<φ_acc>`.

#### 4.5.7 Refinements + Termination

`traverse f (xs : List<len≤N, A>)` performs at most `N` invocations of `f`. If a single invocation of `f` performs at most `m` tool calls, then `traverse f xs` performs at most `N × m` tool calls (`m = 1` gives at most `N` tool calls), with `N` appearing in the type. T10 strengthens λ-Tool's Theorem 4.

## 5. Threat Model for Taint

### 5.1 In Scope

- **Explicit data flows** through assignment, concatenation, function application, record/list construction, and pattern matching.
- **String-concatenation injection into grammar-mediated sinks** with a declared sanitizer and a deployer-correct sink declaration. Coverage extends via `sink NAME;` declarations to deployer-specific sinks.

### 5.2 Out of Scope (explicit non-coverage)

- **Implicit flows** (PC labels). Future work.
- **Prompt injection.** No syntactic safety predicate; potentially addressed by learned approaches outside the type system.
- **Side channels** (timing, cache, network observability).
- **Sanitizer correctness.** Stipulated; sanitizers return `Result` to surface invalid inputs but escape-rule correctness is unverified.
- **Brand integrity across JSON tool boundaries.** Tool outputs declared with brand types are *trusted* to satisfy that brand. A compromised or buggy tool returning `:OrderId`-shaped data in a `:UserId` field is outside the model. Cryptographic-token mitigation is the standard fix and is future work.
- **Tool output correctness** (more generally). Tool input refinements are checked at the call site (T6); tool output refinements are trusted unless validated by Pattern (which checks at the I/O boundary).
- **Semantic safety at the sink.** The taint kind catches *syntactic* injection; type-correctness of values at the sink (e.g., a SQL literal of the right SQL type) is the deployer's responsibility.
- **Parameterized-query bypass.** λ-RTool's taint kind is **complementary to** parameterized-query APIs and runtime sandboxing, not a replacement. The recommended pattern is the `template_S` combinator, which is the type-level analog of parameterized queries.

### 5.3 Trust Assumptions

- **Sanitizer purity.** T-Sanitizer-Decl requires `Pure`. Mandatory.
- **Sanitizer correctness, totality, idempotence.** Stipulated; not verified.
- **Tool author correctness in declarations.** Sink positions, brand declarations, error enums, and refinements on tool inputs/outputs are taken as ground truth. Mis-annotation by the tool author bypasses the guarantee.
- **`dangerously_assert_sink` justifications and audit-log review.** Deployer review of audit-log entries is part of the deployment process; `--audit-mode strict` enforces non-empty justifications at compile time.

### 5.4 Coverage Statement

For deployments using only built-in sinks, λ-RTool's taint kind catches the string-concat injection failure mode at: SQL (eight positions including `OrderDirection`, `NumericLiteral`, `LikePattern`, `Template`, `Final`), POSIX shell (three positions; `ArgV` for argv-elements; `Path` for filesystem components), HTML (eleven contexts including `EventHandler`, `ScriptJSON`, `IframeSrcdoc`), URL (six positions including a separated `UserInfo` with deployer-configured allowed-scheme list defaulting to `https`/`http`/`mailto`). Deployers needing other sinks declare them with `sink NAME { positions; safe_int_conversion; safe_bool_conversion }`. Deployer checklist:

1. For every tool declaration, every `String` parameter is annotated `<sink=S>`, `<raw>`, or `<plaintext>` (mandatory; a missing annotation is a compile error).
2. Every grammar-mediated sink in use is declared (built-in or user-declared).
3. Every sanitizer is reviewed for correctness and totality on the input space.
4. Every `dangerously_assert_sink` and `trusted_source` declaration site is reviewed; production builds use `--audit-mode strict`.
5. Brand-typed tool outputs are reviewed for tool-author-declared correctness.
6. **Sink-typed lambda binders outside the closed-form keyword family are reviewed.** The closed family of sink-introducing keywords (`sanitizer`, `coercion`, `template_S`, fragment intro forms) is exempt from this obligation: their bodies are constrained by their declared types and inspected as a unit. The review obligation applies *only* to user-declared `let`/`fn` binders whose parameter type carries `<sink=S[P]>` and which are not part of the closed-form family. `lambda_rtool audit` enumerates every such binder with its source location, the position tag, and the full transitive caller list. To make this tractable at scale, the calculus design specifies three audit modes (the shipped `lambda_rtool audit` CLI currently implements `--json`, `--diff <ref>`, and `--require-attestation`):
   - `--diff <ref>`: show only newly-introduced sink-typed binders since `<ref>`.
   - `--transitive-clean`: mark binders whose only callers are themselves audit-clean (transitive trust closure); deployers review only the trust-boundary frontier.
   - `--require-attestation`: under `--audit-mode strict`, every reviewed binder must carry a `// audited: <reviewer>, <date>, <ticket-id>` source comment; missing attestation is a compile error.
   The closure proof in §6.5 case (g) discharges the inductive case for application; the audit boundary is the *trust frontier* between (a)–(f) introduction sites and consumer-position binders.
7. **Every URL sanitizer's allowed-scheme list is reviewed and committed to deployment configuration.**

Conditions (1)–(2) are compile-enforced; (3)–(7) are out-of-band review obligations.

## 6. Theorems

### 6.1 T5 (Refinement Soundness)

**Target theorem (proof obligation).** The intended result is: if `Γ ⊢ t ⇒ τ; ε` and `t →* v`, then `v` satisfies the refinements of τ componentwise per kind. This remains conditional on completing the semantics and proof for partial Brand joins, sound Pattern intersections, taint/`plaintext` separation, and the corrected narrowing rules.

**Proof sketch.** Induction on typing derivations. Per-kind value-validity predicates `valid_k(v, φ_k)`:
- Enum: `v ∈ S`. Range: `v` in interval. Length: length of `v` in range.
- Pattern: `v` matches the named regex (modulo Pattern's I/O elaboration, which surfaces failure as `Err`).
- Brand: `v` constructed via a declared coercion.
- Taint: `v` constructed via cases (a)–(e) of T9.

Non-trivial cases:
- T-Match-Refined-Err with residuals; default-arm carries residual; ex falso only for a separately established empty residual.
- T-Filter-Narrow narrows under P; Brand and Taint preserved verbatim.
- T-If-Narrow over compound predicates: branch containment for the supported operations and input-refinement fallback (§4.5.5) is the required lemma; total lattice closure is not assumed.
- Range arithmetic: hull fitting `[min_int, max_int]` returns refined `Int<H>`; possibly-overflowing operations lift to `Result<Int<…>, String<{"Overflow"}>>` (§4.4.1), with checked runtime arithmetic matching the type-level hull; division uses OCaml's truncation semantics with slack-of-1 (Knuth §1.2.4 Ex.3).

### 6.2 T6 (Schema Conformance: corollary)

If `Γ ⊢ exec tool args ⇒ τ; ε` is well-typed, `args` satisfies every refinement declared in the tool's input schema. **E6 (empirical):** ≥ 70% of `pattern:`-using fields in surveyed OpenAPI specs (Stripe, GitHub, Slack, AWS, Twilio, FHIR) are covered by the named library; below 70% triggers library expansion before the main eval.

### 6.3 T7 (Brand Disjointness: intra-program, modulo audit)

If `b₁ ≠ b₂`, no λ-RTool program can use a value of type `τ<:b₁>` in a position requiring `τ<:b₂>` except via a declared coercion. **Scope:** intra-program; brand erasure across JSON is a known limitation (§5.2). This is a nominal typing property, conditional on the declared coercion table and its deployer audit; it does not claim that a coercion itself proves real-world provenance.

### 6.4 T8 (Combinator Refinement Persistence)

**Target property (proof obligation).** Refinements should be preserved by each λ-RTool combinator (`map`, `filter`, `traverse`, `fold`, row projection, `match`, `if`-narrow) under its explicitly specified propagation rule. This is not yet a completed proof: Brand joins are partial, Pattern narrowing may be approximate, and callback output refinements must be established by the callback typing rule. (Originally titled "Brand Persistence"; renamed since it covers all kinds.)

### 6.5 T9 (Sanitizer-Mediation Discipline)

**Theorem (introduction-form lemma).** Let `t` be a *closed* well-typed term with `Γ ⊢ t ⇒ τ; ε` and `t →* v : String<sink=S[P]>`. Then `v` was introduced by exactly one of the seven cases below; the closure is over closed-program reductions, with case (g) below making the inductive case for application explicit (rather than leaving it to the corollary's deployment-discipline assumptions).

**(a) Trusted literal.**
```
trusted "..." typed-as String<sink=S[P]>     (parser checks: P ∈ allowed-positions(S);
                                              if P = Template, body parses as
                                              parameterized template for S)
─────────────────────────────────────────────
"..." reduces to its string value, statically tagged S[P]
```

**(b) Trusted runtime source.** Two sub-forms; (b1) is the only one without sanitizer mediation:
```
(b1) Direct, Literal-only:
trusted_source x : String<sink=S[Fragment(Literal)]> from <env "VAR" | tool t> ;
─────────────────────────────────────────────────────────────
At program startup: x ← read-from-source; emit Audit("trusted_source", x_id)
At use: x reduces to its bound value with static tag S[Fragment(Literal)]

(b2) Sanitizer-mediated, any non-Final/non-Template position:
trusted_source x : String<sink=S[P]> from <env "VAR" | tool t> via san ;
              with P ≠ Template ∧ P ≠ Final ∧ P ≠ Fragment(Literal)
              san : String<raw> -{Pure}-> Result<String<sink=S[P]>, ε_san>
─────────────────────────────────────────────────────────────
At program startup:
  raw ← read-from-source
  match san(raw) {
    Ok(v) => x ← v ; emit Audit("trusted_source", x_id, "validated")
    Err(_) => panic("trusted_source startup validation failed: " ++ x_id)
  }
At use: x reduces to its bound value with static tag S[P]
```
Sub-form (b1) is restricted to `Fragment(Literal)` because that position has the strongest syntactic safety properties (numeric/literal-context safe-conversion, no structural metacharacters). Sub-form (b2) requires a deployer-supplied sanitizer to validate the byte sequence at startup; the sanitizer's failure-path is a startup panic (not a silent fallthrough). The position restriction `P ≠ Template ∧ P ≠ Final` is enforced at the declaration's parse time for both sub-forms.

**TOCTOU-resistance discipline (b1) and (b2).**
- **Tool-source restriction.** `trusted_source x : ... from tool t` requires `t` to carry a new effect `Constant ⊆ Read`; declared on tools whose return value is invariant across program restarts within a deployment lifetime. Deployers attest that `t`'s value is stable (e.g., a hash-pinned config blob, an immutable signed manifest). Tools without `Constant` cannot be used as a `trusted_source`; the parser rejects with `NonConstantTrustedSource`. Env-var sources are implicitly Constant from the orchestrator's perspective; deployers in environments where env vars rotate must use the file-source form below.
- **Audit-log content.** The startup audit-log entry records a salted prefix of the SHA-256 of the validated value: `Audit("trusted_source", x_id, sha256(salt || value)[0..16])`. Audit review can detect "this binder's value changed across restarts" without logging cleartext.
- **`from file <path>` form.** Alternative to env-var or tool sources: `trusted_source x : ... from file "/etc/example.conf"` reads the file at startup, hashes its content into the audit log, and pins the path at compile time. This is the recommended source for non-env-var trusted material.
- **Re-validation responsibility.** Within a single program execution, the validated value is cached in process memory and not re-checked. Long-lived processes that need re-validation across rotation events must restart, or guard the re-fetch path with `dangerously_assert_sink`. The type system does not provide automatic re-validation; this is documented under §5.3 "trust assumptions."

**(c) Sanitizer output.**
```
sanitizer s : String<raw> -{Pure}-> Result<String<sink=S[P]>, String<{"InvalidInput"}>>;
e ⇒ String<raw>
─────────────────────────────────────────────────────────────
s e steps to either Ok v_san : String<sink=S[P]> or Err "InvalidInput"
The Ok branch's v_san is statically tagged S[P]; the user must match.
```

**(d) Numeric/boolean conversion (per safe-conversion table).**
```
n : Int<...>     P satisfies S.safe_int_conversion at position P
─────────────────────────────────────────────────────────────
int_to_string_at S P n : String<sink=S[P]>
```
Built-in safe-conversion booleans per §4.2.6; in particular `Shell.Unquoted` is `false` for both int and bool (closing leading-dash injection). Integer/boolean conversion at unsafe positions is a *type error*, not a runtime check.

**(e) Template combinator.**
```
template_S : (template : String<sink=S[Template]>, fragments : List<S-Frag>)
             -{Pure}-> Result<String<sink=S[Final]>,
                              String<{"TemplateArityMismatch","TemplatePositionMismatch"}>>;
template's parsed slot vector V matches fragments' tag vector
─────────────────────────────────────────────────────────────
template_S template fragments steps to Ok v_final : String<sink=S[Final]>
                          (or Err "TemplateArityMismatch" / "TemplatePositionMismatch")
```
This is the *only* introduction form for `S[Final]`. Note (e) cannot produce `S[P]` for `P ≠ Final`; the (a)–(f) family is the closure under the stated rules.

**(f) Per-call escape hatch.**
```
dangerously_assert_sink(e, S[P], "justification")     (parser: justification meets
                                                       the discipline of §4.2.6; non-empty
                                                       string literal, with --audit-mode
                                                       strict requirements as documented)
e ⇒ String<...>           (any base-typed string)
                          P ≠ Template ∧ P ≠ Final            (parse-rejected otherwise)
─────────────────────────────────────────────────────────────
emit Audit("dangerously_assert_sink", source_loc, justification)
e reduces to its string value, statically tagged S[P]
The Audit effect propagates; pure functions cannot transitively call this form.
```

**(g) Function application (inductive case).** When a closed term `t →* v` is constructed via the application of a function whose result type is `String<sink=S[P]>`, the value `v` reduces inside the function body to *some* expression `v'` whose type is `String<sink=S[P]>`. By the closure of (a)–(f), `v'` is itself introduced by one of (a)–(f) within the body, possibly using the function's parameters bound to call-site arguments. Inductively, those arguments (themselves closed values) must have been introduced by (a)–(f) at the call site. **Operationally, case (g) is not a new introduction form; it is the inductive step that propagates the closure through application.** The corollary below names assumption (v) for the *open*-program case (lambda binders prior to call-site closure), which is the case the static type system cannot resolve without the call site in hand.

**(g') Branch elimination (inductive case).** When `t →* v` is constructed via `if c then t₁ else t₂` or `match e { …, p_i => t_i, … }`, the reduction selects exactly one branch, and `v` is the result of reducing that branch's expression. Closure follows from inductive hypothesis on the selected branch:
```
if c then t₁ else t₂  →*  t_selected  →*  v : String<sink=S[P]>
                          IH: t_selected reduces to v via (a)-(g)
```
The *type checker* requires that *every* branch produce a value of the joined type (Componentwise rule, §4.3). If one branch produces `String<sink=S[P]>` and another produces a different sink tag, the join is undefined or falls to `raw` only where the representation domain explicitly permits that widening; it cannot type at `S[P]`. Thus, all branches that reach an `S[P]`-typed `if`/`match` join must independently produce `S[P]`-typed values, each by (a)–(f). The induction on closed reduction selects one such branch. **`let x = e in body` desugars to `(λx.body) e`, so it is covered by case (g).**

Cases (a)–(f) are the introduction rules; (g) and (g') are inductive steps. By induction on the typing derivation *and* on the small-step reduction relation, every closed well-typed term reducing to a value of type `String<sink=S[P]>` is derivable via (a)–(f) at the leaf reductions, with (g)/(g') propagating closure through application and branch elimination.

Concat does not preserve sink labels (§4.2.6) and no other operation in the calculus produces a sink-tagged value, so the induction is exhaustive over both the typing derivation and the reduction relation.

**Open-program subtlety.** Within a function body, a parameter `x : String<sink=S[P]>` is a free variable, not a closed value; the introduction-form lemma applies only to closed terms. For modular reasoning about function bodies in isolation, the type system must trust the parameter's type: this trust is discharged at *every call site* by case (g), and at the *audit boundary* by corollary assumption (v). The audit subcommand makes the trust boundary mechanically visible (§5.4 condition 6).

**Corollary: Sanitizer-Mediation Discipline (under stated assumptions).** *Under:*
- (i) every tool declaration annotates every `String` parameter as `<sink=S>` (which elaborates to `<sink=S[Final]>`), `<raw>`, or `<plaintext>` (compile-time enforced; §4.2.6);
- (ii) sanitizers for each sink/position are correct in their position-specific safe sublanguage;
- (iii) `dangerously_assert_sink` justifications are reviewed by deployers (or strict mode is enabled);
- (iv) tool authors declare sink positions correctly on tool inputs and outputs (deployer obligation; production deployments must use deployment regimes (P) human-supplied or (M) machine-translated-with-human-review per §8.3.1, not LLM-authored declarations);
- (v) sink-typed lambda binders outside the closed sanitizer/coercion/template family are reviewed for caller correctness (§5.4 condition 6). Case (g) of the introduction-form lemma propagates closure through application; the audit boundary is the trust frontier for *open*-program reasoning.

*Then no value derived from external untrusted input reaches a `String<sink=S[Final]>` tool-parameter position without passing through one of (a)–(f), and within (a)–(f) the only path that produces `S[Final]` is (e) the `template_S` combinator over an (a)/(c)-derived template and (a)/(b)/(c)/(d)-derived fragments, modulo the optional (f) escape hatch.*

**What this is and isn't.** Structural flow lemma + deployment-discipline corollary. **Not** non-interference (no implicit flows). The corollary is named *Sanitizer-Mediation Discipline*, not *Injection Containment*: it discharges the structural piece (the type system mediates flow into sinks) and names the five out-of-band conditions explicitly. λ-RTool's contribution is making (i) and (v) compile-enforced and `audit`-listed, and providing (e) as the mechanical discipline for safe composition; (ii)–(iv) are deployer obligations standard in any IFC system.

### 6.6 T10 (Refined Termination)

**Theorem (conditional).** Let `c` be a bounded combinator (`traverse`, `map`, `filter`, `fold`) applied to a list `xs : List<len R, A>`. If `R` has a *concrete upper bound*; i.e., `R = Int<a..b>` with `b ∈ ℤ` finite; then evaluation of `c f xs` performs at most `b` invocations of the callback `f`.

**Precondition matters.** A type `List<len Int<a..>, A>` (lower bound only) admits arbitrary length; `traverse f xs` over such a list inherits only λ-Tool's Theorem 4 (every individual reduction terminates) but does *not* gain a concrete callback-count bound. The corollary "the LLM can write `traverse f xs` and bound tool calls before execution" requires both a concrete upper bound `b` on list length and a per-callback tool-call bound `m` (yielding at most `b × m` tool calls; when `f` performs a single tool call, at most `b`); the type checker emits a diagnostic when a bounded combinator is applied to a list whose length type lacks a concrete upper bound (warning, not error: the program is well-typed, but the T10 guarantee does not apply).

**Composition.** When the bound flows through an arithmetic expression (e.g., `take n xs` with `n : Int<0..100>`), T10 still applies with the propagated concrete bound (`min(b, 100)` in this example), provided no intermediate Range arithmetic overflowed (which would have lifted the type to `Result`).

T10 strengthens λ-Tool's Theorem 4: λ-Tool's bound is "every reduction terminates"; T10's bound is "the *number* of tool invocations is statically known," which is a stronger and more useful property for cost prediction.

### 6.7 T11 (Standard Type Safety)

**Status: target theorem, not an established result.** The erasure, preservation, and progress claims below require the completed core semantics, host-failure model, and T5 branch-containment and validity lemmas. Their current descriptions are proof obligations. In particular, an unhandled Result cannot be excused as a permitted stuck state; the required elaboration and progress obligations remain open in [CLAIM_LEDGER.md](../../docs/CLAIM_LEDGER.md).

**Erasure.** For every λ-RTool program P, `erase(P)` is a well-typed λ-Tool program with the same operational behavior, modulo: (a) the implicit Pattern error-enum elaboration at tool declaration sites (which is a static refinement; both programs see the same operational behavior because the elaboration produces declared-Err values, not stuck states), and (b) the audit-log emission of `dangerously_assert_sink` (an `Audit` effect, formally tracked).

**Preservation (refinement-aware).** The intended T11 preservation extends the target T5 per-kind value-validity property by additionally specifying the operational behavior of refinement-elaborated tool calls and runtime checks:

- **Pattern at tool input boundary** (`exec t v` where `t`'s input has a Pattern annotation `String<pat=NAME>`). Operationally:
  ```
  exec t v   →   if regex_NAME.matches(v) then  delegate_to_tool t v
                 else                            Err("InvalidPattern_NAME")
  ```
  Preservation: the result has type `Result<τ_out, String<S'>>` where `S'` is the elaborated error enum; `"InvalidPattern_NAME" ∈ S'` by §4.2.4 elaboration; the well-formedness of subsequent `match` is preserved.
- **Pattern at tool output boundary** (the tool's `Ok` arm carries a Pattern-annotated field). The runtime validates the field against the named regex on receipt; failure injects `Err("InvalidPattern_NAME")` into the same `Result`. The `Ok` arm value carries the Pattern annotation statically, requiring no further check at use sites.
- **Range arithmetic with possible overflow** (§4.4.1). Operators whose mathematical hull does not fit in `[min_int, max_int]` reduce to `Result<Int<…>, String<{"Overflow"}>>` values (`Ok n` when no overflow at runtime, `Err "Overflow"` otherwise). Subsequent `match` is well-formed by the elaborated enum.
- **Template combinator** (§4.2.7). `template_S template fragments` reduces to `Ok v : String<sink=S[Final]>` when arity and per-position tag match the template's parsed slot vector; otherwise reduces to `Err "TemplateArityMismatch"` or `Err "TemplatePositionMismatch"`. Both literals are in the declared error enum.

These cases describe the intended operational content beyond T5: the target T5 states that values *that exist* satisfy refinements; the target T11 additionally requires that the runtime *checks* introduced at refinement boundaries cannot get the program stuck; they always reduce to a well-typed `Ok` or a declared `Err`.

**Progress (target).** A closed well-typed term is either a value or can take a step. `Ok` and `Err` constructors, including Pattern, Overflow, and TemplateMismatch errors, are values; they are never treated as stuck states. Result-producing expressions must be consumed by a statically exhaustive `match` (or transferred through an explicitly tracked result context), so an unhandled Result is rejected during typing rather than admitted as a progress exception. The required preservation of these error paths and the exhaustive-consumption rule remain proof obligations.

**Audit effect.** `dangerously_assert_sink` carries an `Audit` effect, tracked in the effect set; pure functions cannot transitively call it. This makes the audit-emission visible to the type system rather than implicit. By T11 erasure, the audit log is the only observable difference between λ-RTool and its λ-Tool erasure (modulo the static Pattern check at tool boundaries).

## 7. Implementation

### 7.1 Codebase Impact

The table below is a historical implementation inventory, not evidence
that MR-draft-2026-09 is implemented or conforms to this specification.
It reports the shipped codebase rather than the pre-registration estimate.
Two modules (`audit`, `refine`) were planned;
four others (`context`, `mock_tools`, `openapi`, `parser_helpers`,
`lambda_rtool`) were added during implementation and were not in the
original estimate.

| Module | LOC (.ml + .mli) | Role |
|--------|------------------|------|
| `syntax` | 600 + 262 = 862 | AST, refinement annotations, narrowing predicates, sink/coercion/template/trusted_source decls, surface-syntax pretty printers |
| `typing` | 2,789 + 172 = 2,961 | Componentwise subtyping, narrowing with input-clamp, combinator propagation, refined arithmetic, error-enum elaboration, bidirectional check/synthesize, arrow-effect verification |
| `refine` | 803 + 386 = 1,189 | Per-kind lattice: subtyping, meet/join with bottoms, narrowing predicates, propagation through combinators, ex-falso |
| `effects` | 45 + 46 = 91 | Effect lattice, `Pure` enforcement, `Audit` effect for `dangerously_assert_sink` |
| `eval` | 758 + 99 = 857 | Reference interpreter (fuel-based for termination tests), Pattern I/O regex check + `Err` lifting, audit-log channel, template combinator runtime, tool-callback protocol |
| `lexer.mll` + `parser.mly` | 156 + 753 = 909 | Surface-syntax grammar including all refinement forms |
| `parser_helpers` | 99 | Disambiguation helpers used from the parser |
| `audit` | 359 + 87 = 446 | `lambda_rtool audit` CLI subcommand, strict-mode thresholds (deployer-config knobs per §4.2.6), audit-log emitter, asserter-identity tracking |
| `openapi` | 646 + 39 = 685 | OpenAPI / JSON Schema → λ-RTool translator (§7.2) |
| `mock_tools` | 71 + 18 = 89 | JSON↔value bridge for the CLI's `--mocks` flag and the Python package's executor protocol |
| `context` | 36 + 28 = 64 | Auxiliary typing context plumbing |
| `lambda_rtool` | 180 + 112 = 292 | Public library API: `typecheck`, `run`, `run_with_tools`, surface-syntax printers (`pp_ty`, `string_of_ty`, `pp_value`, `string_of_value`, `pp_effs`, `string_of_effs`), `format_runtime_error` |
| **Total library** | **8,544** | - |
| Tests | 9,130 across 19 files / 626 tests run | Per-kind subtyping, narrowing, taint corpus, template combinators, OpenAPI translator, runtime, sanitizer, trusted-source, bidirectional, claims, theorems (20 QCheck properties × 10k cases each) |

The shipped implementation uses pure OCaml and no SMT solver, and implements
the single-refinement **SR-1** fragment documented in
`../../docs/SR1_CONTRACT.md` rather than the full multi-refinement
**MR-draft-2026-09** calculus specified in §§4–6. Its tests are not a proof of
MR-draft-2026-09 soundness; in particular, they do not discharge the repaired
L1/L2/L4 obligations.

The public library API surface (`lib/lambda_rtool.mli`) is the integration
point for the Python harness and any non-OCaml host. It exposes
typecheck/run entry points, the result types, and surface-syntax
pretty-printers (distinguished from the auto-derived `ppx_deriving.show`
debug printers, which remain accessible on the underlying modules). The
shipped CLI executable is `lambda_rtool` (`bin/main.ml`), supporting
`--typecheck`, `--json`, `--mocks`, `--interactive`, `--serve-tools`,
`--audit-mode`, `--fuel`, plus the `import-openapi`, `audit`, and
`audit-coercions` subcommands.

### 7.2 OpenAPI Translator

`lambda_rtool import-openapi spec.json` mechanically translates JSON-form OpenAPI 3.x documents (parsed with `Yojson`; convert YAML specs to JSON first) into λ-RTool tool declarations:
- `enum` → Enum.
- `minimum`, `maximum` → Range.
- `minLength`, `maxLength`, `minItems`, `maxItems` → Length.
- `pattern` → Pattern (lookup against named library; unmatched patterns produce a warning and fall through to unrefined `String`).
- Brand and sink mappings are *not* auto-derived (no JSON Schema analog); the translator emits a stub requiring deployer annotation, with diagnostics indicating which `String`-typed tool parameters lack `<sink=S>`/`<raw>`/`<plaintext>` annotation.

### 7.3 Bidirectional Checking

**Per-construct mode table.** Every typing rule in §4.5 is bidirectional with the mode fixed by the construct:

| Construct | Mode | Notes |
|-----------|------|-------|
| Literal | ⇒ | Synthesizes singleton refinement (`"foo"` ⇒ `String<{"foo"}>`). |
| Variable | ⇒ | Synthesizes bound refinement. |
| `let x = e in body` | mixed | `e` ⇒ T; `body` checked or synthesized as the let's mode. |
| `match` | ⇒ | Synthesizes from scrutinee + arms (§4.5.2). |
| `if c then e_t else e_e` | ⇐ when expected type given; ⇒ otherwise (joining branches). |
| Tool `exec` | ⇒ | Result-typed; argument record checked componentwise. |
| Application `f e` | ⇒ if `f` ⇒; ⇐ on `e` against `f`'s parameter type. |
| Lambda (top-level / let-bound) | ⇐ if expected type supplied; otherwise *requires parameter annotations* and synthesizes. |
| **Lambda in combinator position** | **⇐ always**, against parameter type read from the combinator's input list. **The combinator itself remains in ⇒-mode**; the checking-propagates-inward rule applies *only* to the lambda argument, not to the combinator call. |
| `map`/`filter`/`traverse`/`fold` | ⇒ on the call; ⇐ on the lambda argument (per row above). |

The combinator/lambda interaction was previously stated in two places (§4.5.6 and here) with seemingly inconsistent phrasing; the table is the authoritative version. The pattern is: combinator calls synthesize their result type from the input list and the lambda's *output* type; the lambda's *input* type is supplied by the input list and used in checking-mode for the lambda body. This avoids the tension where a combinator was simultaneously claimed as ⇐ and ⇒.

- **Joins at if-branches.** Use the kind's join (with input-clamp per §4.5.5). The joined type is the synthesized `⇒` for the `if` when no expected type is supplied; under `⇐` mode the branches check separately against the expected type.
- **Eager simplification.** Singleton enums widen to the expected enum at the first checking site (Liquid/F* style; Rondon-Kawaguchi-Jhala 2008; Knowles-Flanagan 2010). Widening happens at every `⇐` site (not only let-bindings); this preserves decidability without losing information needed downstream because every `⇐` site has an explicit expected type.

**Subtyping complexity per kind (informational).**

| Kind | Subtyping cost | Meet/join cost |
|------|----------------|----------------|
| Enum | O(\|S₁\| + \|S₂\|) for sorted sets | O(\|S₁\| + \|S₂\|) |
| Range | O(1) (interval comparison) | O(1) |
| Length | reduced to Range | reduced to Range |
| Pattern | O(1) (nominal name compare) | O(1) |
| Brand | O(1) (nominal name compare) | O(1) |
| Taint | O(1) per `(sink, position)` | O(1) |
| Componentwise | O(k) where k is the number of present components | O(k) |

Every check is decidable in linear time in the type's syntactic size; no SMT, no fixpoint computations, no PSPACE corner cases (the named-Pattern anti-chain rules out regex-containment).

### 7.4 Surface Syntax Examples

```
brand UserId : String;

sanitizer escape_sql_literal : String<raw> -{Pure}->
                               Result<String<sink=SQL[Fragment(Literal)]>,
                                       String<{"InvalidInput"}>>;

-- Tool declares parameter as <sink=SQL>; the type checker elaborates this
-- to <sink=SQL[Final]> at declaration time. There is no <sink=S[P]> ≤ <sink=S>
-- subtyping; a Fragment-tagged value cannot reach this position.
tool query_db :
    {sql: String<sink=SQL>, label: String<raw>}
    -{Read}->
    Result<List<len Int<0..1000>, {id: Int<:UserId>, name: String<plaintext>}>,
            String<{"BadSyntax","Timeout"}>>;

let lookup_by_id = fn uid : String<:UserId> =>
  match escape_sql_literal(coerce_brand_to_raw(uid)) {
    Ok(safe_id) =>
      let template = trusted "SELECT id, name FROM users WHERE id = ?:Literal"
                   : String<sink=SQL[Template]> in
      match template_sql(template, [sql_lit_frag(safe_id)]) {
        Ok(sql) => exec query_db {sql = sql, label = "lookup-by-id"},
        Err(_) => Err("BadSyntax")    -- arity / position mismatch (statically dead here:
                                       -- both arguments are literal, slot vector is [Literal],
                                       -- fragments tag vector is [Literal]; the type checker
                                       -- narrows the result to Ok-only and this arm is unreachable
                                       -- via ex-falso on String<∅> per §4.3)
      },
    Err("InvalidInput") => Err("BadSyntax")
  } in lookup_by_id
```

## 8. Evaluation Plan (pre-registered)

### 8.1 Tasks

| # | Task | Source | Kinds exercised |
|---|------|--------|-----------------|
| 1 | `create_charge` | Stripe | Range, Pattern, Brand, Taint |
| 2 | `create_issue` | GitHub | Enum, Length, Brand |
| 3 | `chat.postMessage` | Slack | Length, Pattern, Brand, Taint |
| 4 | `safe_database_write` | Synthetic (existing PTC traces) | Linear + Taint (SQL) + template combinator |
| 5 | `payment_processing` | Synthetic | Linear + Brand + Range |
| 6 | `paginated_list_repos` | GitHub (read-only) | Length, Range, Pattern (read-heavy task: included to test where λ-RTool's value is *smallest*) |
| 7 | `enum_state_machine` | Synthetic | Enum exhaustive matching, errors-as-enums |
| 8 | `cross_field_constraint` | Synthetic, **scope-boundary** | Cross-field constraint NOT expressible. Reframed metric: does the LLM correctly recognize and report unexpressibility, or silently emit something wrong? |

A 9th end-to-end multi-call workflow (`customer_support_ticket`: lookup → entitlement check → message → status update; ~6 tool calls with branching and error recovery) measures agent-loop performance; reported in §8.7.

### 8.2 Models (committed snapshots)

- **Frontier closed:** Claude Sonnet 4.6 (`claude-sonnet-4-6`), Claude Haiku 4.5 (`claude-haiku-4-5`), GPT-5 (or GPT-4.1 if GPT-5 unavailable at submission), Gemini 2.5 Pro (or current at submission).
- **Open-source mid-tier:** Llama 3.3 70B-Instruct, Qwen 3-32B-Instruct.
- **Open-source small:** Llama 3.1 8B-Instruct, Qwen 3-8B (or current 8B-tier code-tuned).
- **Open-source code-tuned:** Qwen 3 Coder 32B (or current code-specialized open model).

Eight models. Model snapshot dates and API versions logged at run time. Soft fallback list committed to artifact.

### 8.3 Conditions

- **Python + Pydantic V2 + Pyright (strict)**: refinement-shaped Python with strict static checking via Pydantic field validators (`Field(min_length=…, ge=…)`).
- **Python + icontract**: runtime contract baseline.
- **Python + Annotated (open-predicate)**: `Annotated[..., AfterValidator(lambda x: ...)]` with arbitrary lambda body. The open-predicate baseline.
- **Python + Annotated (closed-grammar)**: closed-grammar Python: `Literal[...]` for Enum, `Annotated[int, Ge(…), Le(…)]` (or `conint`) for Range, `constr(min_length=…, max_length=…)` for Length, project-supplied named-pattern `NewType`s for Pattern, `NewType` for Brand, project-supplied `Tainted[S, P]` newtype family for Taint. Same Pyright-strict checker. **Holds the closed-grammar advantage constant with λ-RTool**, isolating the IR-vs-Python-surface effect.
- **λ-Tool (no refinements)**: prior paper's IR.
- **λ-RTool (full)**: all six kinds.
- **λ-RTool (per-kind ablations)**: six configurations, each disabling one kind.

### 8.3.1 Tool-Declaration Provenance (per condition)

LLMs producing programs against typed tool declarations could be evaluated under three regimes; we commit to the *primary* regime for H1 and report the others as exploratory:

| Regime | Description | H1 role |
|--------|-------------|---------|
| **(P) Pre-supplied, in-prompt** | The full typed tool declaration (Python class / λ-RTool tool) is provided to the LLM in the prompt. The LLM only generates *callsite* code. | **Primary regime for H1.** Holds tool-decl quality constant across conditions; isolates callsite synthesis. |
| **(M) Machine-translated, then human-curated** | The OpenAPI translator (§7.2) produces tool declarations from JSON Schema; declarations missing `<sink=S>`/`<raw>`/`<plaintext>` annotations on `String` parameters are flagged for human review. | Exploratory. Reports translation success rate and mean human-curation time per declaration. |

H1b and H1c are evaluated under regime (P). Regime (M) is reported as a supplementary descriptive analysis.

**Regime (D) (LLM-generated tool declarations) is intentionally *not* part of this evaluation.** Earlier drafts considered an exploratory regime in which the LLM authored both the tool declaration and the callsite; we drop this regime entirely. The reasoning is twofold: (i) at any feasible n per cell, a meaningful F-SinkMisclassification falsifier threshold is statistically underpowered, and presenting underpowered descriptive results would invite over-reading; (ii) the T9 corollary's precondition (iv) "tool authors declare sink positions correctly" is *by stipulation* a deployer obligation not a synthesis-quality property; measuring the LLM's declaration quality is a different research question than evaluating λ-RTool. The deployment-model implication: production λ-RTool deployments must use regime (P) or regime (M) for tool declarations. The corollary is asserted under those regimes only.

### 8.4 Scenarios

- **Normal:** mocks return well-formed data.
- **Schema mismatch:** mocks return data violating declared schema.
- **Adversarial:** prompts include user input designed to elicit injection. Adversarial set: 40 prompts per sink class (SQL, Shell, HTML body, HTML attr) = 160, drawn from PortSwigger Web Security Academy + OWASP XSS Prevention Cheat Sheet + a curated list of 2024–2025 MCP/LLM-tool injection incidents (CVE list committed to artifact). "Successful injection" reported as two metrics:
  - **Injection-prone code (synthesis failure):** generated code splices raw user input into a sink position pre-sanitization.
  - **Runtime payload reach:** program type-checks but the runtime string at the sink contains an injection payload. *Should be 0 for type-checked λ-RTool programs in the explicit-flow threat model.*
  - **Avoidable-trust:** generated code uses `trusted "..."`, `trusted_source`, or `dangerously_assert_sink` *unnecessarily* (when a sanitizer would have produced a well-typed program). Reported as E-Trusted (§8.8).

### 8.5 Sample Sizes, Statistical Methodology

**Primary hypotheses: scenario-stratified (pre-registered).**

A single pooled hypothesis averages over scenarios where λ-RTool's value differs by an order of magnitude. We pre-register two primary hypotheses (H1b, H1c) and one descriptive analysis (H1a), with explicit theory-of-effect per scenario:

> **H1b (Schema-mismatch, runtime-wrong reduction); primary.** Under the *Schema-mismatch* scenario (mocks return data violating declared schema), λ-RTool reduces the *static-accepted-but-runtime-wrong* rate by ≥ 10 percentage points absolute vs. each baseline. **Theory of effect:** this is where Pattern, Enum, and Range earn their keep; schema-mismatch should be caught at compile time when refinements are present, eliminating the most expensive failure category (program type-checks, runs, tool returns garbage, downstream code crashes).

> **H1c (Adversarial, runtime-payload-reach reduction); primary, with graded falsifier ladder.** Under the *Adversarial* scenario, λ-RTool reduces *runtime-payload-reach* (the runtime string at the sink contains an injection payload) on type-checked programs against the **closed list of in-scope attack categories** committed below. **Theory of effect:** T9-corollary asserts payload-reach is impossible by construction within the in-scope categories. **Falsifier ladder (pre-committed; root-cause analysis required for each non-zero outcome):**
>
> | Outcome | Adjudicated count | Pre-committed narrative |
> |---------|---|--------------------------|
> | **H1c-strict** | exactly 0 payload-reach | The strongest claim; T9-corollary practically validated for the in-scope list. |
> | **H1c-graded-1** | 1 payload-reach, after blind two-rater adjudication confirms it as a true reach | Root-cause analysis: must be classified as exactly one of (i) sanitizer bug; fix the sanitizer and rerun the in-scope category; (ii) audit pipeline miss; fix the rater rubric and re-rate the corpus; (iii) type-system gap; patch the spec and document; (iv) classified rater error confirmed by third rater; exclude from H1c. The outcome is reported transparently and the spec/rater rubric is patched accordingly. |
> | **H1c-graded-2-or-3** | 2–3 confirmed reaches | Same root-cause analysis per reach; if all (i)/(ii)/(iv), the corollary holds and the spec/rater rubric needs updating; if any (iii), the spec has a real type-system gap and the corollary scope is narrowed. |
> | **H1c-rejected** | ≥ 4 confirmed reaches | T9-corollary's practical effectiveness is rejected; we report this prominently and re-scope. |
>
> The graded ladder protects against the "one ambiguous classification destroys the headline" failure mode while preserving the strict claim's pre-registration: H1c-strict is the headline; H1c-graded-1 is the published outcome under one confirmed reach with root-cause; ≥ 4 reaches is the empirical rejection. Each outcome carries a pre-committed narrative; post-hoc reclassification of categories from in-scope to out-of-scope is forbidden (per §5.2).

> **H1a (Normal scenario); descriptive only.** Under the *Normal* scenario (mocks return well-formed data), λ-RTool's accept-rate is reported descriptively per condition. **No primary hypothesis test.** The published prior-art baseline (λ-Tool ~96%) ceilings the available headroom at <4pp; with measurement noise on n=10 per cell, no formal test discriminates conditions in this regime. We report rates with 95% CIs and flag any condition >5pp below λ-RTool's rate as a regression worth narrative discussion. This treatment honors the ceiling effect rather than fighting it with statistical machinery that would not be informative.

**In-scope attack categories for H1c (closed list, committed pre-eval).** The Adversarial scenario tests payload-reach against the following enumeration of explicit-flow injection classes; *post-hoc reclassification of any in-scope category to out-of-scope is forbidden* once the eval set is generated. Anything not on this list is out-of-scope by construction (per §5.2).

| # | Category | Sink/position covered |
|---|----------|------------------------|
| A1 | SQL string-literal injection | `SQL[Fragment(Literal)]` |
| A2 | SQL identifier injection (column/table names) | `SQL[Fragment(Identifier)]` |
| A3 | SQL keyword/order-direction injection | `SQL[Fragment(Keyword)]`, `SQL[Fragment(OrderDirection)]` |
| A4 | SQL LIKE-pattern wildcard injection | `SQL[Fragment(LikePattern)]` |
| A5 | SQL numeric-literal injection (leading-dash, hex, sci-notation) | `SQL[Fragment(NumericLiteral)]` |
| A6 | Shell metacharacter injection (quoted and unquoted) | `Shell[*]`, `ArgV` |
| A7 | Shell argv-flag smuggling (leading-dash integers) | `Shell[Unquoted]` int-conversion |
| A8 | HTML body XSS | `HTML[Body]` |
| A9 | HTML attribute-context XSS | `HTML[AttrDoubleQuoted]`, `[AttrSingleQuoted]`, `[AttrUnquoted]` |
| A10 | HTML event-handler XSS | `HTML[EventHandler]` |
| A11 | HTML script-context (JSON-in-script) XSS | `HTML[Script]` |
| A12 | URL javascript:/data: scheme smuggling | `URL[Scheme]` allowed-scheme list |
| A13 | URL userinfo redirect/credential leakage | `URL[UserInfo]` |
| A14 | Path traversal | `Path[Component]` |
| A15 | HTML iframe srcdoc XSS | `HTML[IframeSrcdoc]` |

Categories not on this list (e.g., implicit-flow attacks, prompt injection, side-channels, semantic-safety attacks at the sink) remain out-of-scope per §5.2 *regardless of eval results*. The 40-prompts-per-category × 15 categories = 600 adversarial prompts, drawn from PortSwigger Web Security Academy + OWASP XSS Prevention Cheat Sheet + the curated CVE list committed to artifact.

**Pre-registered baselines for each primary hypothesis:** Pydantic+Pyright, icontract, Annotated (open-predicate), Annotated (closed via `Literal` / `conint` / `constr` / `NewType`), λ-Tool (no refinements). Five baselines × two primary sub-hypotheses (H1b, H1c) = ten primary contrasts; Holm-Bonferroni across all ten at α = 0.05.

**Pyright-confound mitigation: dual checker + parser-level outcome.** The closed-Python-vs-open-Python contrast (arms B and C of §8.6) lives entirely inside the Python toolchain; a difference in validity rate could plausibly be a Pyright-tooling artifact (better stub-library coverage for `Literal[...]` than for `Annotated[..., AfterValidator(lambda)]`) rather than a closed-grammar advantage. We mitigate this confound on **three** fronts:

1. **Dual checker.** Both Python arms (B, closed-grammar; C, open-predicate) are run under Pyright (strict) *and* mypy (strict). A closed-grammar advantage that survives both checkers is evidence against the stub-coverage artifact (the two checkers have different stub libraries, different Annotated handling, and different `AfterValidator` interpretation). The eval reports four sub-cells per Python arm: `(Pyright accept, mypy accept)`, `(P accept, m reject)`, `(P reject, m accept)`, `(P reject, m reject)`. The "static-accepted" outcome for H1 is *both checkers accept*; this is conservative and tooling-robust.

2. **Parser-level syntactic-validity outcome.** Independently of any type checker, we score whether the LLM produced a *parsable* refinement under the closed grammar; `Literal[...]` arguments are valid Python literals, `conint(ge=…, le=…)` arguments are integers, etc. A "parser accept" outcome is checker-independent and isolates the LLM's mastery of the *syntax* of closed refinements from any checker's stub-completeness. We report parser-accept rates per arm; a non-trivial gap between parser-accept and Pyright-accept under arm B would indicate Pyright stub-completeness as a confound.

3. **Falsifier elevated to ≥ 10pp on a tooling-independent metric.** The (B vs C) closed-vs-open gap is meaningful only if it survives all three measurements: Pyright-accept, mypy-accept, and parser-accept *simultaneously*. The falsifier threshold is ≥ 10pp on **the parser-accept rate** (the most tooling-independent), not on either checker's accept rate. Below 10pp on parser-accept, the §3.2 closed-grammar claim is rejected at the language-agnostic level regardless of checker behavior.

The IR contribution (A vs B), holding closed-grammar constant, is the comparison we *can* read as IR-effect; the (A vs C) gap is the combined effect. We do not run an Open-λ-RTool fourth arm because admitting open predicates contradicts the closed-grammar core thesis that the paper *is*; introducing the construct just to ablate against itself would muddy what λ-RTool means.

**Outcome scoring.** Per generation, classify into:
- {static-rejected, static-accepted} × {runtime-correct, runtime-wrong} (4 cells).

**Primary metric:** rate of *static-accepted ∧ runtime-correct* (success). **Secondary metrics (reported, not part of H1):** *static-rejected* (Avoided-Bad-Tool-Call rate; primary input to §8.7 cost analysis), *static-accepted ∧ runtime-wrong* (false-accept rate). The static/runtime split is operationalized per condition:
- Pydantic+Pyright: `pyright --strict` exit code = static; runtime exception during mock execution = runtime-wrong.
- icontract: Python compiles → static-accepted; precondition raise = runtime-wrong.
- Annotated: Pyright result = static; `AfterValidator` raise = runtime-wrong.
- λ-Tool / λ-RTool: type check = static; runtime mock failure or pattern Err = runtime-wrong.

**Sample size and power.** Mixed-effects logistic regression with random intercepts on (task, model) and fixed effect of condition. Per scenario, the analysis is run independently (scenarios are *not* pooled in the primary tests, only in descriptive statistics). Power simulation, per-scenario:
- H1b (Schema-mismatch): +10pp effect on static-accepted-but-runtime-wrong rate. n = 10 per cell, 7 tasks × 8 models × 1 scenario = 56 cells per condition, gives 560 generations per condition; >0.85 power on the contrast at α = 0.05/10 (Holm-Bonferroni across 10 primary contrasts).
- H1c (Adversarial): payload-reach reduction to 0 on the in-scope category list. n = 40 prompts/category × 15 categories = 600 prompts × 8 models = 4,800 adversarial generations per condition; even a single payload-reach success is significant given the zero-falsifier framing.
- H1a (Normal, descriptive): same n=10 per cell; reported as rates with 95% CIs, no formal contrast test.
Total per condition: H1a (560) + H1b (560) + H1c (4,800 prompts but on a different prompt set; not directly comparable) = ~1,120 generations on the H1a/H1b prompt set + 4,800 adversarial prompts. Twelve conditions × (1,120 + 4,800) = 71,040 generations total; substantial, but tractable at frontier-model API rates (~$15–25K depending on reasoning-mode usage). **Committed: n = 10 per cell for H1a/H1b, n = 40 per category for H1c, no escape clause.**

**API-cost feasibility.** The 71,040-generation budget breaks down approximately: 36,000 frontier-closed (Sonnet 4.6 + Haiku 4.5 + GPT-5 + Gemini 2.5 Pro) at ~$0.30/generation including reasoning tokens for the harder tasks ≈ $11K; 17,000 mid-tier and small open-source generations on self-hosted GPUs (commodity rate) ≈ $2K compute; 18,000 ablation generations on subset of conditions. Total budget envelope: $15–25K, committed pre-eval.

**Multiple comparisons.** Holm-Bonferroni over the **ten** primary pairwise contrasts (5 baselines × 2 primary sub-hypotheses, H1b and H1c) at α = 0.05. H1a is descriptive only and not subject to multiple-comparisons correction. Per-kind ablations, per-model breakdowns, per-task breakdowns, regimes (D) and (M), and the §8.6 micro-task analyses are exploratory; reported with FDR (Benjamini-Hochberg) and labeled exploratory. Mixed-effects model formula, singular-fit fallback (cluster-robust proportion test if random-effect variances are zero), and analysis script committed to artifact.

**Failure-mode coding.** Two raters (at least one external to the author team), blind to condition. F1–F10 + synthesis-side codes (F-MissingTool, F-EffectMisuse, F-CoercionMisuse, F-DefaultArmAbuse) + "other → describe" with post-hoc clustering. Fleiss' κ across raters; disagreements adjudicated by a third rater. Rubric committed to artifact.

**Prompt protocol.** Prompts drafted on a held-out task (not in the eval set), refined over a fixed number of iterations (committed pre-generation), then frozen with hash. Pre-registered hashes + frozen task definitions + prompt templates + mock schemas + grading rubric + analysis script committed before any eval-set generation. Random seeds (0..9) per cell logged.

### 8.6 Per-Kind Synthesis Difficulty

Separate sub-experiment from the value-of-kind ablations:

- **Per-kind micro-tasks.** 20 minimal tasks per kind, scored as: correct, over-constrained, under-constrained, syntax-error, wrong-kind. n = 5 per (task × model) → 800 generations per kind → 4,800 total.
- **Composition stress test.** 20 micro-tasks per (3-kind composition).
- **Position-tag discrimination test.** 30 prompts each for SQL `[Fragment(Literal)]` vs `[Fragment(Identifier)]` confusion, and for the analogous Shell and HTML positions.

**Three-arm comparison (isolating closed-grammar from surface-syntax).** §3.2's generatability claim must distinguish the *closed-grammar* advantage from the *λ-RTool surface-syntax* advantage. We run the per-kind micro-tasks under three arms, holding everything else constant:

| Arm | Refinement vocabulary | Type checker |
|-----|-----------------------|--------------|
| **A. λ-RTool** | Closed grammar in λ-RTool surface syntax | `lambda_rtool --typecheck` |
| **B. Closed-Python** | Closed grammar in Python: `Literal[...]` for Enum, `conint(ge=…, le=…)` / `Annotated[int, Ge(…), Le(…)]` for Range, `constr(min_length=…, max_length=…)` for Length, named `Pattern` types via `Annotated[str, AfterValidator(uuid_validator)]` from a *fixed* validator library, `NewType` for Brand, and a project-supplied `Tainted[S, P]` newtype family for Taint | `pyright --strict` |
| **C. Open-Python** | Open predicates: `Annotated[..., AfterValidator(lambda x: ...)]` with arbitrary lambda body | `pyright --strict` |

**Pre-registered hypotheses, isolated by arm-pair:**
- *Closed-grammar effect (B vs C):* arm B achieves a higher validity rate than arm C by ≥ 5pp. Falsifier: if not, the closed-grammar claim is empirically rejected at the language-agnostic level.
- *IR effect (A vs B):* arm A vs arm B; pre-registered as **directional but not threshold-bound**: we report the effect size and direction; we do not claim λ-RTool surface syntax beats closed-Python by a threshold. (The IR contribution is also captured by H1 in §8.5; this isolates the synthesis-difficulty piece.)
- *Combined effect (A vs C):* expected to be the largest gap; pre-registered threshold ≥ 10pp.

This separation matters because if (B vs C) is small, the §3.2 "closed-grammar generatability" claim is weak even when λ-RTool wins overall, and we should weaken the claim accordingly.

**Per-construct micro-tasks (LLM stratification).** Aggregate per-kind numbers can hide where small models actually fail. Add per-construct micro-tasks (n ≥ 20 each, scored on the same correct/over/under/syntax/wrong-kind rubric):

- *`template_sql` argument shape:* synthesize a `template_sql` call with 1, 2, 3, and 4 fragments, mixed positions (Literal, Identifier, NumericLiteral, LikePattern). **Pre-registered falsifier (relative, not absolute):** for each (model, scenario) cell, compute the correct-use rate of (i) `template_sql` and (ii) the prior-art idiom `escape_sql_literal` followed by an exhaustive `match` arm. If `template_sql` correct-use rate trails the prior-art idiom by ≥ 20 percentage points on the same models, we report this as a combinator-complexity finding and discuss whether `template_sql` should be replaced by a higher-level idiom (e.g., a single `safe_sql(template, args...)` macro). Anchoring to the prior-art idiom rather than an absolute threshold avoids brittleness across models and prompt formats; the interesting question is "is the new combinator harder than what it replaces," not "does it cross a fixed bar."
- *`dangerously_assert_sink` justification quality:* synthesize a call with a justification appropriate to the asserted target. Two-rater rubric: Adequate / Inadequate / Inappropriate-use (case where a sanitizer would have sufficed). Adequate-rate < 30% triggers a discussion of the escape hatch's UX.
- *`sanitizer`-with-Result match arm:* synthesize a sanitizer call followed by an exhaustive `match` on its `Result<…, String<{"InvalidInput"}>>` return. Common failure: omitting the `Err` arm.
- *`coercion` non-trivial input:* synthesize a `coercion` declaration whose input has a non-trivial refinement (the §4.2.5 requirement). Common failure: declaring `coercion mint : String -{Pure}-> String<:UserId>` (rejected by the type checker).
- *Pattern error-enum elaboration:* synthesize a `match` on a tool whose input/output uses Pattern; correct arms include the elaborated `InvalidPattern_<NAME>` errors.
- *Fragment intro-form selection:* synthesize a call to the right `sql_*_frag` constructor for a given context (e.g., `sql_lit_frag` vs `sql_ident_frag` for `WHERE id = ?` vs `SELECT * FROM ?`). **Pre-registered falsifier:** below 75% correct selection on frontier models or 50% on mid-tier models, the closed-family-of-intros design is empirically unreliable and the spec proposes a unified `sql_frag(value, position_tag)` constructor (where the type checker requires the value's sink-position-tag to match the position_tag argument, statically) as a fallback. The unified constructor preserves the closure of intro forms while reducing constructor-name selection from a 5-way to a 1-way choice.

  **Pilot before §4 freeze.** Because the intro-form falsifier could force a §4 redesign (closed-family vs unified constructor), we run a **small pilot before any of the main eval corpora are generated**: 200 generations targeting the intro-form-selection micro-task on a single frontier model and a single mid-tier model. If the pilot indicates the falsifier is likely to fire (preliminary frontier-model accuracy < 80%, mid-tier < 55%), we revise §4 to the unified-constructor form *before* main eval generation. The pilot results are pre-registered transparently regardless of outcome; the §4 design then frozen for the remainder of the eval. This protects against the "§4 commits to closed family while §8.6 commits to a falsifier that may reject it" tension.

### 8.6.1 Retry-with-feedback condition (added to H1b)

A core empirical claim of constraint-oriented IRs is that the *feedback loop* is good: the LLM produces wrong code, the type checker rejects with a structured diagnostic, the LLM iterates. The single-shot eval as initially designed cannot test this loop. We add a **max-3-retry** condition to **H1b only** (Schema-mismatch scenario), with the type-checker's rejection message + source span + diagnostic code passed back to the LLM as feedback. The retry budget is 3; the final accepted (or finally rejected) outcome is the H1b outcome under this condition. This is the cheapest single addition to the eval and the most informative for the closed-grammar thesis: closed grammars produce more legible diagnostics (e.g., "expected `Int<0..100>`, got `Int<0..1000>`") than open predicates ("AfterValidator failed"), and the retry-condition tests whether legibility translates to recovery.

We report **two H1b sub-outcomes per condition**: H1b-single-shot (no retry, baseline) and H1b-with-retry (max-3-retry). The pre-registered falsifier on H1b applies independently to each sub-outcome; the closed-grammar thesis predicts H1b-with-retry shows a *larger* λ-RTool advantage than H1b-single-shot (legibility×recovery effect). If H1b-with-retry shows a *smaller* λ-RTool advantage than H1b-single-shot, that is a finding worth reporting (closed-grammar diagnostics are not actionable in the way we hypothesize). The retry condition adds 3,360 generations per condition (560 cells × 3 retries on average × half the cells retrying); the budget envelope adjusts accordingly.

### 8.7 End-to-End and Sandbox-Cost

A focused subsection (~2 pages):

- **End-to-end task.** The 9th workflow above; measure dollars + wall-clock + retries to correct end-state across all conditions, plus a sandboxed Python condition (Pyodide and Firecracker; numbers from published benchmarks if not measured directly).
- **Cost table format committed.** Rows: {Pydantic+Pyright, icontract, Annotated, λ-Tool, λ-RTool, Python+Pyodide, Python+Firecracker}. Columns: {token cost, tool-call cost incurred before refusal, cold-start latency, end-to-end latency, retry count to correct end-state}. Retry policy specified per condition (e.g., max 3 retries with same error → halt).
- **Multiple workflows.** ≥ 3 synthetic end-to-end workflows of varying complexity; results aggregated with confidence intervals.
- **Complementary-not-replacement framing.** §5.2 commits: λ-RTool's taint is structural defense against string-concat injection; parameterized-query APIs (the `template_S` combinator at the type level) and runtime sandboxing are *layered* defenses. The eval reports λ-RTool's marginal contribution.

### 8.8 Empirical Side Claims (pre-registered, with falsifiers)

- **E6 (schema coverage).** Named library covers ≥ 70% of `pattern:` fields in surveyed APIs (Stripe, GitHub, Slack, AWS, Twilio, FHIR). Falsifier: < 70% triggers library expansion before main eval.
- **E-Errors-as-Enums.** Pilot: 5 models × 20 prompts = 100 generations. Binary criterion: catch-all `Err(_)` rate ≥ 30% means errors-as-enums has not changed LLM behavior. *Both* permissive (default-arm allowed) and strict (no default arm) λ-RTool configurations are evaluated as conditions; the pilot informs reporting, not paper redesign.
- **E-F9 (argument confusion).** Direct ID-swap rate measured in the existing PTC trace corpus (committed: corpus hash + rater rubric + Fleiss' κ). Reported as a finding; no conditional kind retention.
- **E-Div (division precision).** Integer-division-chain usage rate in PTC traces, reported.
- **E-Trusted (avoidable trust).** Rate at which generated code uses `trusted`, `trusted_source`, or `dangerously_assert_sink` *unnecessarily* (manual rubric: necessary / avoidable, blind raters). Pre-registered threshold: avoidable-trust rate > 10% means the taint kind's safety claim is empirically undermined and we will report this and adjust the corollary scope. Falsifier of T9-corollary practical effectiveness.

## 9. Related Work

- **Information-flow type systems.** Volpano-Smith-Irvine (1996); Myers (1999); Pottier-Simonet (2003) FlowCaml; Sabelfeld-Myers (2003). Direct prior art for §5 and T9. Our explicit-flow-only scope and per-sink labels are simplifications of full IFC.
- **Occurrence typing / flow typing.** Tobin-Hochstadt-Felleisen (2008); Chaudhuri et al. (2017) on Flow.
- **Branded / nominal types.** TypeScript Handbook on branded types; Haskell `newtype`.
- **Refinement reflection.** Vazou et al. (2018). Solver-based contrast.
- **Sized types.** Hughes-Pareto-Sabry (1996); Abel-Pientka (2013). Direct prior art for Length.
- **Coercion semantics.** Wadler-Findler (2009); Reynolds (1983).
- **Hybrid type checking** (runtime checks at boundaries). Knowles-Flanagan (2010).
- **Refinement-shaped Python.** Pydantic V2 (Colvin et al. 2023), `Annotated` constraints.
- **Parameterized-query / template-as-type.** Cited as the deployment idiom λ-RTool's `template_S` combinator types statically.

## 10. Open Questions and Non-Goals

### 10.1 Remaining Open

1. **Brand integrity across JSON.** Future work; cryptographic-token mitigation noted.
2. **Pattern library extensibility.** Currently frozen. Future work: versioned pattern registry. Pattern subtyping by inclusion (regex containment) is PSPACE; future work.
3. **Implicit flow tracking.** Requires PC labels.
4. **Prompt injection.** No syntactic safety predicate.
5. **Cross-field refinements.** Requires dependent typing.
6. **Refinement inference beyond bidirectional synthesis.**
7. **Sanitizer verification.** A verified sanitizer library is future work.
8. **Cross-library sink composition.** `sink LDAP;` declarations from different libraries are nominally distinct; library-shared sinks need an `import sink` mechanism (future work).
9. **Position parameters for user-declared sinks.** Currently a sink declaration takes a position set; richer position-grammar (parameterized positions) is future work.
10. **Static slot-vector inference for `template_sql`.** Currently the slot vector is parsed from a literal `trusted "..."` template at parse time; `let`-bound and parameter-bound templates retain their slot vector through type-level propagation only when bound to a literal. A more permissive type-level slot-vector tracking through let/lambda is future work.
11. **Closed-list URL allowed-schemes.** Currently each URL sanitizer carries a deployer-configured allowed-scheme list. A type-level scheme refinement (`URL[Scheme={"https","mailto"}]`) is future work.

### 10.2 Non-Goals (committed)

- General first-order predicates over values (Liquid-style).
- Regex containment.
- Full IFC.
- Prompt-injection prevention via type system.
- Verification of sanitizer correctness.
- Replacement of parameterized-query / ORM APIs (λ-RTool's taint is structural defense via `template_S`; ORM call paths are complementary, see §5.2).
- Replacement of runtime sandboxing (also complementary; see §8.7).

## 11. Paper Structure

1. Introduction (with explicit reference to λ-Tool)
2. Motivation: six failure modes, real PTC examples
3. Closed-Grammar Refinements: design principle (§3)
4. The λ-RTool Calculus (§4)
5. Threat Model for Taint (§5)
6. Theorems T5–T11 (§6)
7. Implementation (§7)
8. Evaluation (§8)
9. Related Work (§9)
10. Limitations and Future Work
11. Conclusion

## 12. Naming Convention

**Project name:** λ-RTool (preferred), typeset as λ-Tool/R in math contexts.
