# Theory repairs and research improvements for neodymem and λ-RTool

Date: 2026-09-05  
Status: repair roadmap with an initial repair pass; see §12 for completed changes, checks, and remaining gaps.

## 1. Purpose and evidence boundary

Repair the formal contracts behind typed tool use, belief revision, and procedural memory before extending the system's learning claims. Then evaluate whether selecting less restrictive, evidence-compatible skill hypotheses improves reuse.

The initial review was based only on the repository's theory and design documents and the external papers cited below; implementation source and repository tests were excluded at that stage. Subsequent repair work inspected a bounded implementation surface and ran the checks recorded in §12. A counterexample to a written rule establishes a specification problem; it does not establish that the deployed implementation follows that rule.

The [joint specification](../neodymem/SPEC.md) explicitly acknowledges divergence from the implementation, including single-refinement types versus the proposed product of refinement kinds. Existing implementation-review documents are not evidence that the theoretical issues here are either present in code or already fixed.

Each work item distinguishes:

- **Required repair:** a false statement, contradictory rule, or missing condition needed for an advertised guarantee.
- **Proof obligation:** a property that still needs a derivation against explicit semantics.
- **Research improvement:** an optional design proposed here, whose benefit must be measured.

Acceptance scenarios below remain proposed checks unless §12 explicitly records their execution.

The corrected take/drop bounds were independently checked by finite enumeration for all nonnegative input intervals with endpoints 0 through 7. That establishes agreement on this finite domain, not implementation conformance or a general proof.

## 2. Source map and specification ownership

| Document | Relevant responsibility |
|---|---|
| [λ-RTool design](../lambda-rtool/paper/SPEC.md) | Refinement domains, narrowing, arithmetic, sink mediation, T5–T11, evaluation |
| [λ-RTool reference](../neodymem/LAMBDA_RTOOL.md) | Forwarding pointer to the authoritative calculus specification |
| [Original λ-Tool paper](../lambda-rtool/paper/main.pdf) | Foundational Result, linearity, termination, preservation, and progress claims |
| [neodymem design](../neodymem/NEODYMEM.md) | ATMS, event calculus, defaults, contexts, classification, retrieval |
| [Joint design](../neodymem/SPEC.md) | Skill contracts and the interaction between the two systems |
| [Memory protocol](../neodymem/PROTOCOL.md) | Observable retraction and query semantics |
| [Paper plan](plans/PAPER.md) | Integrated threat model, C1–C4, crash recovery, decision-input claims |
| [Improvement roadmap](plans/IMPROVEMENTS.md) | Skill promotion, synthesis dependencies, evaluation plans |

**Required document repair:** designate one authoritative calculus and replace the duplicate with a reference or generated copy. Give the deployed fragment and proposed extensions separate version identifiers. State which version each theorem addresses. Synchronize the joint specification, protocol, paper plan, and README claims when those statements change.

Do not resolve a theoretical disagreement by silently treating whichever document is more convenient as authoritative.

## 3. Priorities and dependencies

P1 blocks the affected soundness claim. P2 repairs scope, completeness, or measurement. R denotes an optional research experiment.

| ID | Priority | Work | Depends on |
|---|---|---|---|
| L1 | P1 | Correct narrowing and its semantic invariant | L4 |
| L2 | P1 | Correct list bounds and container inhabitation | L4 |
| L3 | P1 | Make sink labels stable only under proven operations | L4, L5 |
| L4 | P1 | Define consistent refinement and provenance domains | Specification ownership |
| L5 | P1 | Fix the trusted environment and generated-program boundary | Specification ownership |
| L6 | P1 | Define arithmetic elaboration and boundary-check semantics | L4 |
| L7 | P2 | Repair Result and combinator theorem statements | L1–L6 |
| L8 | P1 | Complete the linear closure and resource argument | Base calculus |
| L9 | P2 | Separate termination, callback bounds, and effect budgets | L2, L6, L8 |
| N1 | P1 | Preserve alternative ATMS support | Specification ownership |
| N2 | P1 | Record default prerequisites and defeat conditions | N1 |
| N3 | P1 | Make acknowledged retraction immediately effective | N1 |
| N4 | P1 | Make bounded truth queries respect context isolation | N1, N3 |
| N5 | P2 | Distinguish world change, correction, and historical belief | N1, N3, N4 |
| N6 | P1 | Specify information flow out of hypothetical contexts | L5, N4 |
| N7 | P2 | Repair classification and retrieval invariants | N1, N4 |
| X1 | P1 | State one end-to-end decision-validity contract | L1–L8, N1–N6 |
| X2 | P2 | Align experiments with the properties actually claimed | X1 |
| X3 | P2 | Complete the crash-recovery assumptions | L8, L9, N3 |
| R1–R5 | R | Explore semantic breadth in learning and skill selection | Relevant P1 repairs |

Priority applies to the theory, not to a claimed implementation vulnerability. L8 and N6 are missing proof obligations; their examples identify cases a completed calculus must address.

## 4. Required λ-RTool repairs

### L1. Correct narrowing and prove branch containment

**Source:** λ-RTool §4.5.5, particularly the nested mixed-relevance example; §4.3 ex falso; T5 and T11.

With `x ∈ {"OPEN", "CLOSED"}`, the expression

```text
(x == "OPEN") || (x == "CLOSED" && y > 0)
```

is false for `x = "CLOSED", y = 0`. The worked example assigns bottom to the else branch and calls it unreachable. That is false.

The preceding general rules can handle this example correctly. For x, the inner conjunction's else approximation is the original enum, because the y-condition can fail independently. The outer else approximation is therefore `{"CLOSED"}`. Repair the derivation rather than weakening the invariant to accommodate it.

**Required semantics:** if γ maps a refinement to its possible concrete values, narrowing a binder with original refinement r must satisfy:

```text
Every reachable then-branch value belongs to γ(r_then).
Every reachable else-branch value belongs to γ(r_else).
γ(r_then) ⊆ γ(r), and γ(r_else) ⊆ γ(r).
```

The last line alone does not establish the first two. An empty approximation always satisfies inclusion but is unsound for a reachable branch.

A single interval is not closed under complement: removing 0 from [-2, 2] leaves two intervals. Keep a sound over-approximation, such as the original interval, or introduce a separately specified finite-union domain. Do not invent an exact complement inside the existing interval grammar.

**Acceptance:** enumerate small finite valuations for nested `and`, `or`, and `not`, including unrelated binders. Every concrete branch value must survive its inferred refinement. Include the example above and equality tests whose complements are disconnected.

### L2. Separate take/drop bounds and repair bottom propagation

**Source:** λ-RTool §4.4.3 and §4.3 container-bottom lemma.

The shared upper bound for `take` and `drop` is wrong. `drop 1` on a list of length 10 has length 9, while the written rule gives an upper bound of 1.

For nonnegative n ∈ [a, b] and list length m ∈ [l, u], use:

```text
length(take n xs) ∈ [min(a, l), min(b, u)]
length(drop n xs) ∈ [max(0, l - b), max(0, u - a)]
```

These bounds describe independent input ranges. Define negative n, infinite endpoints, and machine arithmetic separately. A simple contract rejects negative n; another may clamp it to zero, but then the formulas must operate on the clamped range.

Also replace the container-bottom condition with:

```text
List<len R, Bottom> is inhabited exactly when 0 ∈ R.
```

The empty list inhabits `List<len 0..1, Bottom>`. A record requiring a bottom-valued field remains uninhabited; a Result with an inhabited error arm remains inhabited.

**Acceptance:** check lengths 0, 1, and 10; n = 0, n = length, and n > length; empty length ranges; and lists of bottom elements allowing or excluding zero.

### L3. Invalidate sink certification under arbitrary string edits

**Source:** λ-RTool §4.2.6 string operations and §6.5 T9.

The specification drops sink labels on concatenation but preserves joined input labels for substring and replacement. A unary substring can consequently keep `SQL[Final]`.

For a renderer using SQL literal quoting:

```text
Safe final query: SELECT 'DROP TABLE users'
Substring:       DROP TABLE users
```

The original query treats the text as data. The substring changes its grammatical role. The example requires no incorrect sanitizer.

**Required repair:** classify operations by whether they preserve the certified value.

| Operation | Permitted certification behavior |
|---|---|
| Assignment, record projection, storage/retrieval of unchanged authenticated values | Preserve existing provenance |
| Selecting between values with the same certification | Preserve that certification |
| Arbitrary concat, substring, replace, trim, case conversion, decoding | Return raw, unless a separate preservation lemma applies |
| Registered sanitizer | Introduce only its declared fragment certification |
| Registered template renderer | Introduce Final after checking template structure and slot compatibility |
| Tool boundary receiving a provenance claim | Accept only under an explicit trusted producer contract |

Define sink safety relative to a grammar, dialect, encoding, and slot context. Template validation must verify actual grammatical positions, not merely match user-written slot labels. For nested contexts, specify the order of encoders.

Recast T9 as a provenance argument over evaluation events, not just a predicate over string bytes. Unchanged forwarding is not a new certification event.

**Acceptance:** slicing a final query or an escaped fragment cannot retain sink certification. Identity transport preserves it. Identical bytes with different provenance do not automatically acquire the same certification.

### L4. Repair the refinement domains before claiming uniform lattice laws

**Source:** λ-RTool §§4.2.4–4.2.6, §4.3, and §4.5.5.

There are three separate issues.

**Brands.** The text simultaneously says `Brand(B) ≰ Base` and `Brand(B1) join Brand(B2) = Base`. Those statements cannot define a join: both operands must be below their upper bound.

Recommended minimal design: treat brands as opaque nominal types. Reject a mixed-brand branch result unless both branches explicitly convert to a permitted common type. Do not silently erase the brand. If a future union or existential brand type is introduced, define its elimination rules before using it as a common upper bound.

**Patterns.** Regex languages overlap. The string `"12"` satisfies both IntegerString and DecimalString. Distinct pattern names therefore do not justify an empty concrete intersection.

An internal conjunction of names can represent intersection while retaining a finite library. A smaller alternative preserves a known sound approximation during flow analysis or rejects an unsupported combined annotation. Only a proved-disjoint pair may produce bottom. An approximation used for narrowing must not be reused as proof that a value satisfies an arbitrary requested pattern.

**Taint and plaintext.** Reconcile the nominal incomparability of plaintext with the claim that raw is the top of the entire domain. Define either a separate common supertype or separate typing relations for representation and certification.

Publish an operation table giving γ, subtyping, join, intersection approximation, and emptiness rules for each supported domain. Universal requirements include:

```text
r1 ≤ r2 implies γ(r1) ⊆ γ(r2).
γ(r1) ∪ γ(r2) ⊆ γ(join(r1, r2)), whenever join is defined.
A narrowing intersection must contain every possible concrete intersection value.
Proved bottom implies γ(r) = ∅.
```

Conservative emptiness checking is acceptable: failure to prove emptiness must not make a branch unreachable.

**Acceptance:** the brand upper-bound laws hold wherever a join exists; overlapping patterns remain possible; absent components do not manufacture certification; every ex-falso application has a valid emptiness argument.

### L5. Define the trusted environment independently of generated programs

**Source:** λ-RTool §§4.2.6–4.2.7, §5, §6.5; paper plan §§2 and 4.

The integrated paper bans `trusted` from generated programs, while the calculus introduces SQL templates only with trusted literals. Resolve this by defining:

```text
Trusted environment Σ:
  registered tools, contracts, templates, sanitizers, brand authorities

Generated program P:
  references to approved entries in Σ; no new trust declarations
```

A runtime byte check can establish an enum, numeric range, length, or named-pattern property. It cannot establish that the bytes came from an authorized brand issuer or passed through a correct sanitizer. Source comments, ticket-shaped strings, and reviewer names are audit metadata, not authenticated approval.

State sanitizer mediation over executions of `(Σ, P)`, assuming correctness of the certified producers in Σ. Include trusted sources and tool-return certifications in the introduction accounting, or prohibit them for the relevant type. Protect the environment from generated shadow declarations.

Rename the integrated T1 to explicit-flow sanitizer mediation. An adversarial input may still influence which valid branch or tool is chosen; that is outside a theorem without control-flow labels.

**Acceptance:** ordinary safe SQL composition is expressible in the admitted fragment; generated programs cannot mint trusted templates, sanitizers, brands, or new effect declarations; missing and shadowed registrations fail explicitly.

### L6. Give arithmetic and boundary validation explicit core semantics

**Source:** λ-RTool §4.2.2, §4.4.1, §6.7; paper plan C1.

Changing an inferred result from Int to Result<Int, Overflow> is an elaboration choice, not ordinary widening under the stated subtype relation. Define separate elaborated operations, for example:

```text
add_proven_safe(x, y) : Int<result range>
add_checked(x, y)    : Result<Int<result range>, Overflow>
```

The surface checker chooses one operation and fixes that choice in the core term. Reduction must not choose again after arguments become concrete or receive more precise types. Prove substitution and preservation on the elaborated language, then prove the surface-to-core correspondence.

The arithmetic specification must cover zero divisors, divisors crossing zero, truncation toward zero, the minimum integer divided by -1, and endpoint calculations without accidental machine overflow. Define the policy for each operation consistently with its returned type.

For tool results, recursively validate the supported value refinements before exposing an Ok value to the program. Enumerate boundary failures in the elaborated error type or a separately specified host-failure channel. Keep provenance trust separate, as in L5.

**Acceptance:** substituting a small literal into a checked-overflow operation still returns Result; branch matching remains well typed; malformed nested tool fields cannot reach a consumer as certified values.

### L7. Replace overbroad Result and combinator claims

**Source:** original λ-Tool paper §4.1; λ-RTool §§4.5.6, 6.1, 6.4, and 6.7.

A function returning Result has a function outer type. A record can contain Result fields. Therefore “non-Result outer type implies no unmatched Results” is false.

Choose a precise obligation: each produced fallible outcome must be matched, returned to a responsible caller, or transferred into a container whose obligation is tracked. If the language instead forbids storing such outcomes, say so in formation rules. Matching both branches establishes explicit handling, not that the error branch performs an appropriate recovery.

Similarly, `map (x => 0)` does not preserve an input refinement of Int<1..100>. State:

- map preserves list length and produces the callback's output refinement;
- filter preserves element properties and may narrow them soundly;
- traverse produces callback output refinements within Result;
- fold preserves a declared accumulator invariant only when its callback proves that invariant;
- projection and unchanged forwarding preserve the selected value's properties.

The progress theorem should say a closed well-typed term is a value or can step, with any admitted host failures explicitly modeled. Result values are values, not an additional category of stuck programs.

**Acceptance:** functions and containers returning errors have a coherent obligation policy; map can legitimately change refinements; all progress cases correspond to defined core syntax.

### L8. Complete the higher-order linearity argument

**Source:** original λ-Tool paper §§3.5 and 4.3; λ-RTool §4.5.3.

Counting one occurrence of a token in source syntax does not prove one dynamic use if a closure capturing the token can be called twice.

```text
Acquire token t.
Create closure f whose body consumes t once.
Invoke f twice, directly or through a list combinator.
```

The written calculus needs either a rule forbidding unrestricted closures from capturing linear resources, or a linear closure type whose use is itself tracked. A callback invoked repeatedly must not close over one token intended for a single write; passing distinct tokens as linear elements requires its own traversal rule.

State resource consumption per executed path, not total textual occurrence across mutually exclusive branches. Specify whether unused resources are prohibited (linear) or allowed (affine). Define token introduction and connect a token to the external operation it authorizes.

This is a proof-completion requirement, not a claim that the current checker accepts the example.

**Acceptance:** duplicate invocation of a captured-token closure is rejected; mutually exclusive branches consume resources consistently; fresh-token acquisition does not silently become a theorem of cross-restart exactly-once effects.

### L9. Separate termination from quantitative effect bounds

**Source:** original λ-Tool paper §4.4; λ-RTool §§4.5.7 and 6.6.

T10's defensible local bound is at most n callback invocations on a list of length at most n. If the callback makes two tool calls, the tool-call bound is 2n.

For an optional effect-cost judgment, use rules such as:

```text
sequential composition: bound(P; Q) ≤ bound(P) + bound(Q)
conditional:            bound(if c then P else Q)
                        ≤ bound(c) + max(bound(P), bound(Q))
bounded traversal:      bound(traverse f xs)
                        ≤ bound(evaluate f and xs) + n × bound(callback f)
```

Include nested combinators and short-circuit failures. Distinguish primitive tool invocations, bridge attempts, and externally committed effects. Crash recovery adds a separate retry dimension.

The callback bound must apply uniformly to every admitted callback argument and relevant execution state; measuring one invocation is insufficient.

Termination of pure reduction follows only for the specified total core and finite inputs. Termination of an execution with host tools also needs returning tools or an explicit timeout/failure transition. No list bound provides a wall-clock latency guarantee by itself.

**Acceptance:** a two-call callback over ten elements has a bound of twenty calls; nested bounds compose; a hanging tool is accounted for outside the pure normalization theorem.

## 5. Required neodymem repairs

### N1. Preserve every independent justification

**Source:** neodymem §§4.4, 7.2, and 7.5; protocol retraction semantics.

The propagation pseudocode replaces a belief's label with the candidates from its newest derivation. With independent rules `a → p` and `b → p`, that loses the first support when the second is installed.

Specify incremental insertion as:

```text
new_candidates = consistent unions of premise environments for this justification
L_new(p) = subset_minimal(consistent(L_old(p) ∪ new_candidates))
```

Then propagate the label change to dependent beliefs. Retraction removes invalid environments, preserving every independent surviving alternative. Failure of a new derivation, including a candidate-cap failure, must leave previously accepted justifications intact under the chosen transaction semantics.

The standard ATMS properties distinguish soundness, consistency, completeness, and subset minimality. Incremental updates merge environments into the existing label. These are separate obligations; dropping a valid support usually loses completeness, even if each remaining support is sound. See [de Kleer, §2.2 and UPDATE](https://cdn.aaai.org/AAAI/1988/AAAI88-034.pdf).

For a bounded engine, state completeness only for accepted, fully processed derivations. Incompleteness must be observable and cannot silently be converted into a negative belief.

**Acceptance:** install `a → p` and `b → p` in both orders. Retracting either assumption alone preserves p; retracting both removes it. A rejected third derivation leaves the first two intact. Cyclic derivations without a grounded support do not manufacture belief.

### N2. Connect defaults to prerequisites and future defeat

**Source:** neodymem §§9.1–9.4.

A fresh default assumption does not by itself record why the default was applicable. For `Bird(t) : Flies(t) / Flies(t)`, the conclusion must depend on both a support for Bird(t) and a defeasible default-application assumption.

Conceptually:

```text
L(conclusion) gains:
  { E ∪ {default_application} : E supports the prerequisite in this context }
```

For compound prerequisites, compose all supporting environments. Preserve a separate application identity per rule binding, context, and relevant temporal scope.

Register dependencies for both kinds of invalidation:

- a prerequisite loses support or ceases to hold over the applicable time interval;
- the default justification becomes inconsistent, even if that inconsistency does not directly negate the conclusion.

The current override rule mentions contradiction of the consequent; that is insufficient for general defaults whose justification differs from their consequent.

Choose and name an operational semantics. A deterministic single pass with a suppression policy can be useful, but its output must not be called a full default-logic extension without the corresponding closure and consistency argument. Either restrict the initial fragment, or specify bounded rounds with explicit incomplete outcomes.

**Acceptance:** withdrawing Bird(t), terminating it in time, or defeating the default justification removes only conclusions that lack another valid support. Defaults from separate contexts cannot defeat each other accidentally. Re-firing and suppression after correction follow a documented policy.

### N3. Make retraction visibility atomic even when cleanup is deferred

**Source:** neodymem §7.4, I-ATMS-1, I-ATMS-8, and I-ATMS-9; paper plan C3; protocol retract.

The background-cleanup design leaves a withdrawn assumption live until its queue drains, while the invariants describe immediate exclusion after successful retraction.

Recommended contract: atomically and durably record revocation, advance the memory revision, and only then acknowledge the retract. Physical label cleanup may run later. Every current-state reader uses the revocation state at its snapshot.

A proposed live-support predicate is:

```text
live(b, c, v) iff there exists E ∈ L_v(b) such that:
  E ⊆ focus_v(c)
  E ∩ revoked_v = ∅
  no recorded nogood at v is a subset of E
```

Require the context focus itself to be consistent with recorded nogoods. Stored stale labels may exist during cleanup; they must not count as live support. Rewrite I-ATMS-1 to distinguish semantic invalidation from physical removal.

Apply the same predicate to recall, expansion, truth queries, skill reuse, and answer construction. Record the snapshot revision with assembled decision inputs. Inputs fetched before a retract but submitted afterward must be revalidated if the advertised contract excludes post-retraction use.

Historical explanations may intentionally display retracted content, marked as historical. Exclude that explicit mode from the claim about current decision support.

**Acceptance:** retract an assumption with 10,000 dependents while cleanup is paused. Immediately after acknowledgment, no dependent lacking alternative support is available as a current fact. Crash and restart preserve that result before cleanup finishes. A racing prompt assembly cannot submit a stale support set as current.

### N4. Apply context visibility before bounded truth selection

**Source:** neodymem §6.3, I-EC-1, and I-HYP-1.

Taking the newest 256 fluent events before context filtering can hide an older Real initiation behind hypothetical events. Absence from the truncated window does not imply absence from the context.

Use a context-aware index or continue searching until the latest visible decisive event is found. If a resource bound prevents an exact answer, return an explicit incomplete result with its reason. Do not return false or an indistinguishable empty result.

Specify at least these distinct query outcomes:

| Outcome | Meaning |
|---|---|
| Supported(value) | A valid derivation or visible fluent state supports this answer |
| Refuted | Explicit negative evidence supports the negative claim |
| Unknown | No sufficient positive or negative support is available |
| Incomplete(reason) | The requested inference/search was not completed |

A terminated fluent and an explicitly false proposition need not have identical semantics. Pin the interpretation for each API.

For strict hypothetical isolation, indexing and resource accounting must keep unrelated hypothetical events from changing a completed Real answer. If resource exhaustion can affect availability, scope that separately from semantic isolation.

**Acceptance:** place one Real initiation before more than 256 hypothetical events for the same fluent. The completed Real answer remains unchanged. Repeat with a Real termination, revoked events, and demoted contexts.

### N5. Separate temporal change from correction of evidence

**Source:** neodymem §§4.2, 6.1, 7.2.1, and 18.1; protocol timeline clipping.

An initiation at time 1 and a termination at time 2 are compatible historical events. Recording their conjunction as a timeless nogood would confuse change with contradiction.

Define two operations:

- **World change:** preserve earlier support and end its effective interval.
- **Evidence correction:** withdraw an assertion's justification; current reconstructed history may change.

Also distinguish effective time from recording time. A report received today about yesterday should not be rejected merely because its effective time predates the latest ingested event. A monotone log order can coexist with out-of-order reports about the world.

If historical belief is an advertised feature, define a query in both dimensions:

```text
value(fluent, effective_time, knowledge_revision)
```

An older knowledge revision preserves what the agent believed then; the latest revision describes its corrected account of that effective time. If the system only supports the latter, narrow the claim explicitly.

**Acceptance:** turning a light on and later off retains the earlier on-interval. Correcting a false report changes the latest reconstruction while its historical receipt remains explainable. Conflicting values generate nogoods only under the declared context and temporal overlap rules.

### N6. Specify provenance on hypothetical query results

**Source:** joint design §4.2; neodymem §§15.2–15.4 and 18.3.

Branding context handles prevents passing a hypothetical handle where a Real handle is required. It does not, by itself, stop information returned by `holds_in` from being copied into a new Real assertion.

The exposed result type is an ordinary Value. A caller can read a hypothetical result and attempt to re-assert equivalent content through an ordinary write path. No handle coercion is involved.

Choose the intended guarantee:

- **State isolation for trusted callers:** assume/query operations do not mutate the parent, and callers are responsible for explicit re-assertions.
- **Provenance isolation for generated programs:** query-derived values carry context provenance; operations preserve that provenance; Real commits require a permitted promotion or fresh authorized evidence.

The stronger option needs more than value taint if a hypothetical answer can control a branch that writes a constant. Either add control-flow provenance or prohibit Real effects within the hypothetical evaluation scope. Do not claim semantic non-leakage from handle brands alone.

Treat `commit` as an explicit authority-bearing transition. Preserve original context provenance after promotion, and state who may request it.

**Acceptance:** cover direct copying, a helper function returning the value, and a conditional Real write controlled by a hypothetical answer. Each must be rejected, explicitly promoted, or outside the precisely stated trusted-caller guarantee.

### N7. Repair classification, confidence, and retrieval invariants

**Source:** neodymem §8.5, §12.6, §15.3, and §18.

**Classification:** use `TBox ∪ visible ABox ⊨ C(x)`, with a consistency assumption or a specified inconsistency-tolerant policy. The TBox alone does not generally establish membership of a particular individual.

Role-disjoint additions are not sufficient for classification stability: adding C(x) itself changes membership without adding any role fact. Track consulted concept assertions, identity relationships, schema versions, and relevant role dependencies. State a conservative invalidation policy when dependencies are uncertain.

**Latency:** a measured 50 ms target is an empirical budget under a pinned ontology and workload. Separate it from logical termination. Include ontology size and supported constructors in the computational contract.

**Spreading activation:** edge weights at most one imply that extending a particular path cannot increase that path's score. They do not imply that every longer path scores below every shorter path to the same node. A direct edge of weight 0.7 loses to a two-edge path with weights 0.95 and 0.95. Rewrite I-RET-1 as a prefix-extension property.

**Confidence:** a score of 0.8 is not an 80% truth probability without calibration. Keep extraction confidence, source authority, current support, and hypothesis generality as separate fields. A higher score cannot repair contradictory provenance.

**Acceptance:** direct concept assertions invalidate affected classifications; inconsistent contexts do not silently prove everything; the alternate-path example satisfies the corrected retrieval invariant; thresholds have separately reported calibration evidence.

## 6. Shared proof and evaluation contract

### X1. Prove the composition explicitly

A repaired type system and repaired ATMS do not automatically establish an end-to-end agent theorem. Define an execution state containing:

```text
trusted environment version
elaborated program
current memory revision and context
support sets for decision inputs
external resource versions where available
effect tokens and recovery records
```

Then separate three properties:

1. **Typed execution:** values passed to registered tools satisfy the checked contracts, conditional on the declared trusted producers and boundary validation.
2. **Current decision support:** every current factual input has at least one live support in the required revision; revoked dependencies cannot be reused as current.
3. **External action preconditions:** when an action requires a world fact, the tool contract specifies how that fact is checked at execution time or how a stale version causes rejection.

A memory snapshot cannot prevent an external resource from changing between a read and a write. Where the claim requires such protection, use a version-conditioned operation or equivalent host guarantee. Where that facility is unavailable, state the weaker guarantee.

Skill postconditions require evidence. A well-typed program returning Ok does not prove a domain postcondition, and an asserted successful episode does not justify universal applicability.

### X2. Correct the evaluation definitions

**Source:** λ-RTool §8.5; paper plan C1–C4; improvement roadmap T0.2.

| Claim | Measurement to use |
|---|---|
| Static refinement checking | Rejection of programs whose arguments cannot satisfy declared contracts |
| Host output validation | Rejection of malformed returned values before an Ok value is exposed |
| Sink mediation | Valid certification paths and renderer/slot checks |
| Injection resistance | Whether attacker-controlled data changes executable structure or causes the prohibited effect |
| Decision support | Invalid support in the exact assembled input at its validation revision |
| Semantic freshness | Stale content in inputs, answers, or actions, judged separately against a world oracle |
| Revision completeness | Supported alternatives remain available after one source is withdrawn |
| Skill reuse | Task-correct completion on held-out situations, including false applicability |
| Recovery | Duplicate effects, unresolved outcomes, lost acknowledged state, and resume/abort rates |

Host schema lies cannot be detected statically from a trusted declaration. Payload strings may legitimately reach a sink as data. Retraction-ID exclusion alone does not detect stale paraphrases, cached summaries, or another memory ID repeating the same claim.

A single genuine counterexample inside a universal theorem's assumptions falsifies that statement. Do not use a threshold of four failures before acknowledging a theoretical counterexample. Classify the cause separately from reporting the observed system failure.

Publish common tool semantics and protections for baselines. Report first-attempt and repaired validity, utility losses from rejection, all attempted-task denominators, model/condition splits, and repair budgets. Repeated generations for one task are clustered observations; choose uncertainty estimates that reflect the sampling design.

**Acceptance:** a safe query containing hostile-looking literal data is scored as safe; a rejected malformed host value is recorded as a runtime boundary rejection; a stale paraphrase can fail semantic freshness even when its memory ID is new.

### X3. Complete the crash-recovery assumptions

**Source:** paper plan §§3 and 5; original λ-Tool linearity claim.

The intent barrier is a sound starting structure, but exactly-once effects require an external contract, not just a declaration flag:

- the endpoint atomically associates the key with the effect or its durable outcome;
- the key scope and retention cover the full recovery period;
- the same key cannot authorize changed arguments;
- recovery uses stable step identities and recorded observations sufficient to replay the same control path;
- simultaneous recovery attempts are coordinated or safely deduplicated;
- relevant tool/environment changes are detected before replay.

A timeout means an outcome may be unknown. It is not proof that no effect occurred. For endpoints without deduplication or outcome lookup, preserve an unresolved receipt and do not blindly retry.

Separate at-most-once safety from eventual completion. Exactly one successful effect additionally needs a successful eventual attempt and an endpoint that honors its contract. Repeated crashes or a permanently unavailable endpoint cannot satisfy unconditional liveness.

**Acceptance:** include a crash after the effect but before the reply, expiry of a deduplication key, changed arguments, a changed read result before a pending write, and two recovery workers. Report which assumptions each scenario satisfies.

## 7. Guidance from arXiv:2301.12987

Michael Timothy Bennett's [The Optimal Choice of Hypothesis Is the Weakest, Not the Shortest, v4](https://arxiv.org/html/2301.12987v4) defines a finite language L of jointly satisfiable predicate sets. A statement h has extension:

```text
Z_h = {z ∈ L : h ⊆ z}
weakness(h) = |Z_h|
```

For a task with situations S and correct decisions D, admissible models satisfy `Z_S ∩ Z_h = D`. Selection therefore concerns models that already satisfy the observed task. The paper argues for maximizing extension size under its uniform task-distribution assumption and evaluates the idea on small binary arithmetic problems. Its description-length measure is defined within that representation. See Definitions 2–8 and §§4–5 of the [paper](https://arxiv.org/html/2301.12987v4).

The proposals below are our adaptations, not consequences already established for memlambda. Their working principle is: remove unsupported restrictions from a candidate's applicability while retaining all requirements needed for correctness, authority, and evidence.

### 7.1 Keep four meanings of “weaker” separate

| Concept | Meaning here | Permitted use |
|---|---|---|
| Broader skill applicability | More input situations satisfy a candidate's guard | Rank candidates for validation |
| Weaker value refinement | A type admits more values | Only when callers still satisfy the unchanged tool contract |
| Smaller ATMS support set | Fewer assumption IDs in one sufficient environment | Retain if actually sufficient; never equate size with truth or generalization |
| Lower confidence | Less certainty in an extraction or hypothesis | Calibrate and expose uncertainty; not a breadth score |

Additional distinctions matter:

- Syntactically different hypotheses can have identical behavior. Token count measures representation cost.
- A wider input guard may admit more unsafe or incorrect cases. Breadth alone is not a validity check.
- A fewer-assumption explanation may contain one extremely restrictive assumption.
- Many hypotheses can remain plausible. Preserving that uncertainty does not authorize asserting their conjunction.
- Uniform sampling of input values or worlds is different from uniform sampling of tasks.

Before claiming a transferred probability theorem, define the repository's task space and measure, show how programs map to hypotheses, and independently check the required counting argument. Otherwise report an empirical ranking heuristic.

## 8. Proposed improvements

### R1. Rank skill candidates by finite-domain applicability

**Objective:** evaluate whether avoiding accidental specialization improves skill reuse after safety and evidence checks.

For a fixed experiment, define:

```text
D          = a finite, versioned set of input-and-world scenarios
Σ          = the unchanged trusted tool and policy environment
h          = (program P_h, applicability guard Pre_h, task contract Post_h)
A_D(h)     = {x ∈ D : Pre_h(x)}
B_D(h)     = |A_D(h)| / |D|
```

D includes entity bindings and world conditions, not just argument shapes. Choose D independently of the candidate so a candidate cannot improve its score by changing the denominator.

This B_D is a proposed applicability metric. It is not the paper's Z-based measure. Use it initially to prioritize further validation of candidates.

A candidate is eligible for ranking only if it:

1. typechecks against Σ with the allowed effects and registered authorities;
2. satisfies the known positive and negative examples of the task;
3. preserves required sink mediation, brand provenance, and resource bounds;
4. has live evidential support at its recorded memory revision.

For a production execution, also require the appropriate applicability evidence and checks for the particular task and world state. Training compatibility and a high B_D do not prove the postcondition on unseen inputs. Research candidates stay outside automatic effectful reuse until the selected validation policy admits them.

Use breadth as the primary experimental ranking and measured execution cost as a tie-breaker. Keep token length as a separate cost metric. A deployment-weighted score can replace uniform coverage with fixed scenario weights, but that is a distinct heuristic requiring its own evaluation.

**Concrete experiment:** use two authorized services, three valid page limits, and two weekdays: 12 scenarios. Compare a skill restricted to its observed service/limit/day, one generalized over limits and days, and one generalized over services as well. All retain the tool's limit maximum and authorization policy. Evaluate whether the broader candidates actually produce the requested report, rather than merely returning a well-typed response.

**Falsifier:** a broadened guard admits cases where the body uses the wrong entity, scope, or business rule. Count these as false applicability; do not count them as successful reuse.

### R2. Store competing interpretations as explicit candidates

**Objective:** avoid turning an ambiguous extraction into an unjustifiably precise fact.

For ambiguous input, retain a bounded candidate set with source spans, alternative entity bindings, modality, temporal scope, and evidence revision. Represent alternatives as alternatives, not as simultaneously accepted Real facts.

Choose an accepted interpretation only when the evidence or an explicit decision policy distinguishes it. If a useful conclusion is supported by every retained candidate, it may be reported with the appropriate scope. If actions differ across candidates, request disambiguating evidence or keep the answer unknown.

Do not select an interpretation merely because its natural-language serialization is shorter. Evaluate semantic compatibility with the utterance and resistance to unsupported additional detail. An interpretation that discards what the user actually said is not acceptable simply because it leaves more possibilities open.

When a candidate cap is reached, preserve an observable incomplete/ambiguous status. A truncated candidate set cannot support a claim that all possible interpretations agree.

**Acceptance experiment:** use ownership ambiguity, possible versus definite events, entity-name collisions, and late reports. Measure extraction precision, unsupported commitments, clarification rate, and later correction cost.

### R3. Separate historical provenance from certified skill dependencies

**Source connection:** improvement roadmap T1.1 currently describes the full synthesis-prompt memory set as a skill's justification frontier.

**Objective:** avoid invalidating a reusable skill because an irrelevant retrieved fact changed, without losing a required dependency.

Keep two records:

| Record | Contents | Retention rule |
|---|---|---|
| Synthesis provenance | All material supplied during generation, versions, source program, and episode receipts | Immutable historical account |
| Reuse certificate | The conditions and evidence sufficient for this program's applicability and correctness claim | Versioned; invalidated when a required condition fails |

Initially use the full frontier conservatively. Removing an item requires a new certificate or a narrower explicitly validated applicability claim. An LLM's assertion that a fact was irrelevant is insufficient.

Dynamic dataflow alone is also insufficient: a recalled fact may have shaped a literal in the generated program or a control decision. Include control dependencies, task assumptions, and externally checked preconditions in the argument.

Use the repaired ATMS to preserve alternative sufficient certificates. If either independent authority a or b supports a required fact, withdrawing a should leave the b-supported certificate usable. Never minimize by source count alone.

**Acceptance experiment:** vary irrelevant context, retract a necessary permission, and retract one of two independent valid supports. Desired outcomes are respectively continued reuse after justified recertification, immediate refusal, and continued reuse under the surviving certificate.

### R4. Seek discriminating counterexamples before promotion

**Objective:** spend validation effort where competing candidates disagree.

Given a fixed finite scenario set and surviving candidates, identify scenarios where applicability or predicted outcomes differ. Prioritize informative, low-cost cases. This selection rule is a proposal to evaluate, not a claim of optimal active learning.

Run effectful validation against an isolated model or suitable test endpoint. Repeatedly trying live writes merely to distinguish hypotheses would change the world being modeled.

Record each counterexample as evidence attached to the candidate version. Update applicability guards and dependencies through normal revision. Broader coverage can be earned by successful validation or proof; a failed case must remain visible when a successor candidate is evaluated.

**Acceptance experiment:** compare random validation cases with disagreement-guided cases at the same query budget. Measure false applicability remaining, correct held-out coverage, and validation cost.

### R5. Bound semantic counting and state precisely what is counted

**Objective:** obtain a practical ranking signal without turning the typechecker into an unrestricted model counter.

Start with guards drawn from the repaired closed fragment: finite enums, bounded numeric intervals, and approved context predicates. Compute membership over a frozen finite D, using cached sets or bitsets where appropriate.

Semantic deduplication over D prevents variable renaming, redundant guard syntax, or token padding from changing B_D. The certificate must say “equivalent on D,” not universally equivalent.

If exact enumeration is too expensive, estimate coverage on a fixed held-out scenario sample and report uncertainty. Declare the sampling distribution, reuse it for all candidates, and avoid selecting and evaluating on the same samples. Unknown predicates produce an unknown score component, not automatically a match.

Cache keys include the candidate semantics, vocabulary/domain definition, trusted environment, and memory revision relevant to the guard. A changed authorization fact invalidates affected scores and applicability decisions.

**Acceptance experiment:** semantically equivalent guards on D receive equal scores; score changes after a vocabulary/domain update are explicit; stale evidence cannot survive through a cached high-coverage score.

## 9. Research evaluation protocol

Run this only after the applicable P1 repairs have precise semantics. Keep candidate generation, tool protections, and total validation budgets constant across selection strategies.

| Condition | Candidate-selection rule |
|---|---|
| Length baseline | Shortest valid program under a published token or AST-size measure |
| Similarity baseline | Highest semantic-retrieval score among eligible candidates |
| Exact reuse baseline | Reuse only the originally validated task instance |
| Breadth condition | Largest B_D among eligible candidates |
| Breadth plus counterexamples | B_D ranking followed by R4 validation |

A token-length baseline is an engineering proxy; do not label it a reproduction of the external paper's formal description-length experiment.

Use separate training, selection-validation, and final evaluation partitions. Include entity-disjoint and temporal splits, rare exceptions, misleadingly similar tasks, and changed permissions. The evaluator may know the world oracle; the selector must not receive held-out labels.

Report:

- task-correct reuse coverage, with all attempted tasks in the denominator;
- false applicability and refusal rates;
- sink/contract violations and unauthorized effects separately from task errors;
- repair calls, validation calls, tokens, and execution cost;
- unnecessary invalidations versus failures to invalidate;
- performance under skewed task frequencies and distribution changes;
- confidence intervals that account for task grouping.

**Go/no-go rule:** prefer the improvement only if it increases useful held-out coverage at a stated budget without exceeding the predeclared false-applicability tolerance or violating any hard safety contract. Failed safety checks block deployment; they are not averaged away by a larger coverage score.

An optional theoretical pilot can enumerate a very small finite predicate/task universe and compare directly counted generalization frequencies with a proposed counting formula. State its exact sample space, treatment of tasks without models, and conditioning on observed evidence. This pilot checks the transfer argument; it does not establish a theorem about arbitrary agent workloads.

## 10. Delivery sequence and completion criteria

### Phase A: freeze semantics

Select the authoritative documents and versioned language fragment. Resolve L4 and L5 first. Specify the accepted host-failure model, context boundaries, truth-query outcomes, and revision snapshots.

**Complete when:** every advertised theorem has a domain, assumptions, observable conclusion, and named authoritative rules.

### Phase B: repair the local guarantees

Apply L1–L3 and L6–L9 to the calculus. Apply N1–N4 to belief maintenance and truth queries. Resolve the temporal and context choices in N5–N6 and correct N7.

**Complete when:** the counterexamples in this document are handled by explicit rules, and the small finite reference semantics validates the corresponding cases independently of implementation code.

### Phase C: prove and evaluate the composition

Establish X1 against the corrected local semantics. Align X2's metrics and complete X3's recovery assumptions. Extend the bounded implementation checks in §12 into a separate engineering conformance review.

**Complete when:** theorem claims, protocol behavior, empirical measurements, and implementation status are distinguished in the paper and documentation.

### Phase D: evaluate learning improvements

Begin with R1 and R5 on a small finite domain. Add R3's dependency certificates, then R2's candidate interpretations and R4's targeted validation where they provide measurable benefit.

**Complete when:** a frozen evaluation produces reproducible results, including negative outcomes, and any promoted feature retains its required validity checks.

## 11. Required artifacts for the follow-up work

- [ ] One authoritative, versioned theory specification with duplicate ownership resolved.
- [ ] Corrected refinement-domain definitions and rules for certified provenance.
- [ ] Surface elaboration and core operational semantics, including host failures.
- [ ] Revised Result, linearity, normalization, and effect-bound statements.
- [ ] ATMS insertion/retraction semantics preserving alternative support.
- [ ] A precise contract for defaults, historical time, and hypothetical contexts.
- [ ] Revision-aware validity for assembled inputs and reused skills.
- [ ] Proofs or explicitly labeled proof obligations for each universal guarantee.
- [ ] A counterexample corpus derived from L1–L9 and N1–N7.
- [ ] Evaluation definitions corrected according to X2 and X3.
- [ ] A finite-domain research protocol with frozen candidates, budgets, and partitions.
- [ ] Implementation conformance evidence obtained separately; no inferred “fixed” status.

The checklist describes full-roadmap completion. Partial progress below does not discharge the remaining proofs or experiments.


## 12. Initial repair pass (2026-09-05)

### Changes and remaining obligations

| Item | Completed in this pass | Remaining |
|---|---|---|
| Ownership/versioning | `lambda-rtool/paper/SPEC.md` is authoritative; `neodymem/LAMBDA_RTOOL.md` forwards to it. Names distinguish the documented implementation fragment **SR-1** from **MR-draft-2026-09**. Joint specification links and theorem qualifications updated. | Complete the cross-document theorem inventory and certify implementation conformance separately. Version labels alone are not certification. |
| L1 | Corrected the nested mixed-relevance example: the else branch contains CLOSED. Added positive and negative checker regressions; existing narrowing behavior satisfies both. | General branch-containment proof across refinement domains. |
| L2 | Corrected separate nonnegative take/drop bounds and the rule for bottom-element lists, retaining the empty list when length zero is permitted. | Negative counts, infinite endpoints, arithmetic semantics, and future implementation. The documented take/drop operations are absent from the inspected implementation; these checks do not certify them. |
| L4 | Removed automatic brand erasure at joins and name-inequality-as-disjointness for Pattern. Distinguished nominal plaintext from raw. Unsupported narrowing operations retain the input refinement on both branches; unsupported type-level joins/intersections are rejected. | Full algebra, certification semantics, cross-kind interactions, and implementation conformance. Other theorem claims still require the repairs listed above. |
| N1 | `Atms.derive` accumulates independent alternatives, normalizes consistent old and new environments, returns the installed label, and updates reverse indices. Candidate-cap rejection preserves old support; an empty premise preserves valid independent support. Oversize auditing applies to the merged label. Specification pseudocode updated. | Persistent justification/rule registry and automatic downstream propagation; exactness/completeness beyond local insertion. |
| N3 | Deferred retraction records a singleton nogood before returning. Visibility requires the same environment to satisfy context focus and consistency. Derivation filters revoked environments even before stored labels are cleaned. The design now separates acknowledgement from physical cleanup. | Durable atomic acknowledgement, recovery fencing, concurrent reads, cache/prompt invalidation, and complete context lifecycle semantics. In-memory tests do not establish end-to-end linearizability. |

The implementation changes are limited to ATMS insertion/retraction and label filtering, plus regression tests. Existing evaluator and agent changes were preserved. No arXiv-inspired selection heuristic was introduced: R1–R5 remain research proposals subject to the paper's assumptions and the evaluation protocol above.

### Verification

- `opam exec -- dune exec neodymem/test/unit/test_m1.exe`: **16 tests passed**. Added assertions cover alternative derivations in both insertion orders, returned labels, reverse indices, empty premises, candidate-cap preservation, deferred revocation before cleanup, independent support, loss of final query support, and rejection of a hypothetical alternative as support in Real.
- `opam exec -- dune runtest neodymem/test/unit`: **passed after rerunning outside the sandbox**. The sandboxed attempt encountered `Unix.EPERM` in socket-related tests; the rerun completed successfully. This is unit-suite evidence, not a daemon crash-recovery or concurrency proof.
- Calculus checks in an isolated temporary copy: **40 narrowing, 12 length, 71 refinement, and 39 combinator-refinement tests passed**. In that copy only, the Dune stanza for the already absent `test_boundary.ml` was omitted. The working-tree deletion was preserved; the boundary suite was not run, and the original-tree calculus test command remains blocked by that missing module.
- `git diff --check` passed; checksums confirmed that pre-existing modified agent and evaluator files were unchanged by this repair pass.

### Next bounded work

First complete N3's persistence ordering and recovery tests, then N1's justification propagation. In the theory, finish L4/L5's domain and operational-semantics definitions before treating the remaining preservation, termination, and effect-bound sketches as theorems. The research pilot should follow those contracts rather than substitute for them.


## 13. Review and recovery follow-up (2026-09-06)

The review found that queue recovery alone did not re-establish semantic revocation in a fresh ATMS engine. `resume_pending_deferred` previously reloaded pending work without restoring the singleton nogood or the idempotence marker. A pending belief could therefore remain visible until physical cleanup unless another replay path had independently restored its revocation.

The recovery helper now reconstructs both from each persisted pending row, reusing its recorded timestamp. API startup already calls this helper before constructing the query-facing components. This closes the helper-level gap; it does not prove that all startup/replay interleavings or completed retractions are durable.

**Regression evidence:** the fresh-engine test failed before the fix because the restored label remained visible. It passes after the fix and checks timestamp preservation, repeated-resume idempotence, repeated-retract idempotence, and rejection of new derivations from the revoked support. A separate fault-injection test checks that a backend enqueue failure leaves support visible and retryable, and that successful retry revokes it. These tests use an in-memory cold-backend fixture; they are not process-kill or filesystem durability tests.

**Theory review:** clarified the non-trivial input criterion for named Brand components without requiring a nonexistent branded top, applied the conservative fallback to the filter description and T5 proof outline, and labeled T11's erasure/preservation/progress discussion as conditional proof obligations. The unhandled-Result progress wording and elaboration semantics remain explicitly assigned to L5/L6.

**Verification:** M1 now passes **18 tests**. The selected `i_atms_8` falsifier passes. `opam exec -- dune runtest neodymem/test/unit` also passed outside the sandbox. The initial automatic approval review timed out; its permitted retry succeeded. `git diff --check` passed, and pre-existing agent/evaluator file checksums remained unchanged.

**Remaining recovery work:** prove or test persistence of revocation after the pending row is removed, partial-write failure outcomes, actual daemon restart and read fencing, and concurrent/cache consumers. A pending row is sufficient recovery evidence only while that row exists; it cannot replace the durable retraction log or a persistent nogood registry.


## 14. Completion and review pass (2026-09-07)

Closed the concrete follow-ups from the preceding implementation pass:

- **Recovery after cleanup:** added an LMDB-backed test that persists a retraction log record, drains deferred cleanup, verifies removal of the persisted queue row, closes/reopens the store, and replays the log into a fresh engine. The nogood and its original timestamp survive without a pending row. This is an orderly reopen test, not a process-kill experiment.
- **Live/replay identity:** review found that API `forget`/`retract` minted one timestamp for the queued record and another for the live ATMS operation. Both now share one timestamp. An API close/reopen regression failed on timestamp equality before the fix and passes afterward.
- **Result progress:** T11 now treats `Ok` and `Err` as values and states the usual value-or-step target. Unhandled Results are a typing/consumption issue, not an allowed stuck-state exception. Core elaboration and the general proof remain open.
- **Working-tree calculus verification:** removed the obsolete Dune entry for the already-deleted boundary test. All remaining calculus tests run in the actual working tree; the deleted boundary test has not been restored or counted as coverage. This supersedes §12's missing-module blockage.

### Final checks for this pass

`opam exec -- dune runtest lambda-rtool/test` passed: **685 tests in 23 suites**. `opam exec -- dune runtest neodymem/test/unit` passed with socket access; M1 and M2 each contain **18 tests**, and M10 contains **83**. `git diff --check` passed. Checksums of pre-existing modified agent and evaluator files remained unchanged.

Independent review checked the edited Brand/T11 discussion. The local engineering review found and repaired timestamp divergence, verified queue-rejection handling remains unchanged, and checked recovery timestamp/idempotence behavior. It found no further introduced defect in that bounded surface. The independent bounded code review likewise reported no material introduced bug and retained the writer-queue durability limitation; this was not an exhaustive concurrency audit. The full roadmap checklist in §11 remains separate from completion of these bounded follow-ups.

### Explicit remaining work

Review confirmed a concrete durability limitation: `Writer.submit` acknowledges insertion into an in-memory queue. It does not wait for log append/fsync, even when the writer later uses a synchronous flushing policy. The API comment now states this accurately. A durable public acknowledgement requires a writer completion/error channel and tests that kill the process between queue insertion, log append, fsync, and response. Orderly reopen tests cannot establish that guarantee.

N1's persistent justification registry/automatic propagation, N3's concurrent/cache/prompt consumers and durability barrier, the remaining L/N/X proof obligations, and R1–R5 research experiments are **not complete**. No proof or experiment has been marked complete merely to close this review pass.
