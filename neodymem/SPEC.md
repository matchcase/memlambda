# λ-RTool + Memory Substrate: Reference Specification

**Status:** joint design overview (research draft under theory repair). This
document summarizes the proposed joint architecture; it does not certify
implementation conformance. For the implemented OCaml subsystems and CLI, see
[NEODYMEM.md](NEODYMEM.md) and [PROTOCOL.md](PROTOCOL.md). For the deployed
single-refinement λ-RTool fragment (**SR-1**), see
[SR1_CONTRACT.md](../docs/SR1_CONTRACT.md) and
[lambda-rtool/README.md](../lambda-rtool/README.md); multi-kind composition
belongs to **MR-draft-2026-09** in
[lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md).

**Authoritative calculus:** [lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md)
owns λ-RTool definitions and theorem statements. This joint overview cannot
override those rules. Verification status and open obligations are recorded in
[CLAIM_LEDGER.md](../docs/CLAIM_LEDGER.md).

---

## 1. Overview

Two projects, one design:

- **λ-RTool** extends the existing typed IR for programmatic tool calling with **six closed refinement kinds** (Enum, Range, Length, Pattern, Brand, Taint) addressing failure modes F5–F10 (schema-enum violations, out-of-range parameters, length violations, format/pattern violations, argument confusion, string-concat injection into mediated sinks). SR-1 uses one refinement per type. MR-draft-2026-09 proposes composition using the repaired domain rules; nominal domains need not admit a join for every pair. The design aims for decidable checks without an SMT solver. Complexity and safety claims require the representation and trusted-boundary assumptions in the authoritative calculus.
- **neodymem (Memory Substrate)** is a neuro-symbolic memory for agentic systems built on Event Calculus + ATMS + neo-Davidsonian event semantics + Description Logic classification, with retrieval and graph expansion. Goal: a memory that can answer (a) what do I currently believe, (b) why, (c) what changes if X were different, (d) what was true at time T, with inspectable justifications behind a minimal tool API.

The synergy: **Skills in the memory substrate are typed λ-RTool programs.** Procedural memory becomes a composable, type-checked program space. Hypothetical reasoning is enforced safe via a **distinct Brand** (`HypotheticalContext` vs `RealContext`); the Brand kind from λ-RTool literally provides the type discipline. Tool arguments flowing into the memory substrate's event log carry the Taint kind's sink discipline. The two projects are one design.

---

## 2. λ-RTool

*Full design in [lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md).
This section summarizes the joint design; multi-kind examples are research
syntax rather than SR-1 syntax.*

### 2.1 Carryover from λ-Tool v1

Preserved unchanged:
- Bidirectional type checking
- Linear types (`!T`)
- Row-typed records
- Effect annotations on function arrows (`-{Effects}->`)
- Mandatory `Result` matching, path-sensitive
- Bounded iteration via `map` / `filter` / `fold` / `traverse`; no general recursion
- Total functions
- Minimal surface area

### 2.2 The six closed kinds

| Kind | Surface syntax | Subtyping | Failure mode killed |
|---|---|---|---|
| **Enum** | `String<{"OPEN","CLOSED"}>`, `Int<{1,2,3}>` | Set inclusion | F5: schema-enum violation |
| **Range** | `Int<1..100>`, `Int<0..>` | Interval inclusion | F6: out-of-range parameter |
| **Length** | `String<len≥1>`, `List<len≤100, T>` | Range on length | F7: length / non-empty violation |
| **Pattern** | `String<pat=UUID>`, `String<pat=Email>` | Nominal name equality (frozen named library) | F8: format / pattern violation |
| **Brand** | `String<:UserId>`, `Int<:OrderId>` | Nominal disjointness; conversion only via declared `coercion` | F9: argument confusion |
| **Taint** | `String<sink=SQL[Fragment(Literal)]>`, `String<raw>`, `String<plaintext>` | Per-sink lattice with positions | F10: string-concat injection into mediated sinks |

Each kind has a specified subtyping discipline. Nominal equality and value-set
containment are different relations; overlapping patterns cannot be treated
as disjoint merely because their names differ. A blanket linear-time claim
is deferred until the representation and operation costs are fixed.

### 2.3 Composition: componentwise subtyping

> **Implementation note (obsolete design text).** As implemented, each `<...>`
> carries **exactly one** refinement; there is no comma-conjunction and the
> examples below do not parse (see `lambda-rtool/README.md`, "exactly one
> refinement"). Componentwise multi-kind composition remains an unimplemented
> design idea; this section is kept for the design rationale only.

Multiple kinds compose on the same base type:

```
String<pat=UUID, :UserId>
String<pat=Email, len≥1, len≤320>
String<sink=SQL[Fragment(Literal)], :SafeId>
```

For the proposed product, subtyping must satisfy each requested component's
rule. Absence may denote an unconstrained component only for domains that
actually admit that top. It does not authorize dropping an opaque brand or
inventing sink certification. Unsupported combinations are rejected rather
than assigned an unsound join or bottom; see the authoritative §4.3.

### 2.4 Taint discipline (the security story)

The Taint kind does the most work and has the most surface area. Key commitments:

- **Tool declarations must annotate every `String` parameter** as one of `<sink=S>`, `<raw>`, or `<plaintext>`. Unannotated `String` in a tool declaration is a type error at declaration time. This converts deployer responsibility from "remember to declare every sink" to "answer one question per tool parameter."
- **Per-sink labels with positions.** SQL has eight positions (`Fragment(Literal)`, `Fragment(Identifier)`, `Fragment(Keyword)`, `Fragment(OrderDirection)`, `Fragment(NumericLiteral)`, `Fragment(LikePattern)`, `Template`, `Final`); HTML has eleven (including `EventHandler`, `ScriptJSON`, `IframeSrcdoc`); Shell, URL, Path, ArgV similarly position-decomposed.
- **Concatenation does not preserve sink labels.** `s₁ ++ s₂` always produces `String<raw>`. The only path to a sink-tagged final string is the `template_S` combinator, which is the type-level analog of parameterized queries.
- **Sanitizers** are declared with the `sanitizer` keyword, must be `Pure`, and return `Result<String<sink=S[Fragment(P)]>, String<{"InvalidInput"}>>`; the user must `match`.
- **Template combinators** (`template_sql`, `template_html`, `template_shell`) are the only producer of `S[Final]` (the position accepted at tool boundaries). They take a `trusted` template literal plus a list of fragment-tagged values; arity and per-position tag mismatches return `Err`.
- **Escape hatches** (`trusted "..."`, `trusted_source`, `dangerously_assert_sink`) are syntactically distinct, audit-logged, and listed by `lambda_rtool audit`. `--audit-mode strict` enforces non-empty justifications with ticket/URL/Signed-off-by, hard-capped per-program count thresholds, and `Audit` effect propagation that prevents pure functions from transitively asserting.

### 2.5 Theorems

The following are intended properties of the repaired calculus, not a claim
that all proofs or SR-1/MR conformance checks are complete. The authoritative
§6 owns their assumptions and current proof status.

| # | Theorem | What it says |
|---|---|---|
| T5 | Refinement Soundness | Closed well-typed terms reduce to values satisfying their refinements componentwise per kind. |
| T6 | Schema Conformance (corollary) | Tool calls satisfy every refinement in the tool's input schema. |
| T7 | Brand Disjointness (modulo audit) | `:b₁` and `:b₂` are non-interchangeable except via declared coercion; production `--audit-mode strict` requires attestation on Brand→Brand coercions. |
| T8 | Combinator Refinement Persistence | Each combinator follows its transfer rule: map/traverse use callback output refinements; filter preserves or soundly narrows elements; fold requires an accumulator invariant. |
| T9 | Sanitizer-Mediation Discipline | Closed values typed `String<sink=S[P]>` are introduced by exactly one of seven cases; the only path to `S[Final]` is the `template_S` combinator. Has structural-flow lemma + deployment-discipline corollary. |
| T10 | Refined Termination (conditional) | A list with upper length bound N permits at most N callback invocations; a tool-call bound also requires a uniform bound on each callback's effects. |
| T11 | Standard Type Safety | Erasure to λ-Tool preserves operational semantics modulo the static Pattern check at tool boundaries and `Audit` effect emission. Refinement-aware preservation covers Pattern boundary checks, Range arithmetic overflow lifting, and template combinator arity/position checks. |

### 2.6 Implementation impact

From the existing λ-Tool codebase (~2,346 LOC OCaml), λ-RTool adds approximately **+1,880 LOC** (~80% growth):

- `syntax.ml`: +280 (refinement AST, narrowing AST, sink/coercion/template/trusted_source decls, mandatory tool-param annotation)
- `typing.ml`: +750 (componentwise subtyping with bottoms, narrowing rules, combinator propagation, refined arithmetic, error-enum elaboration)
- `effects.ml`: +30 (`Pure` enforcement; new `Audit` effect)
- `eval.ml`: +140 (Pattern I/O regex check, audit-log, template combinator runtime)
- `lexer.mll`, `parser.mly`: +250
- New `refine.ml`: +350 (per-kind subtyping/narrowing/propagation, meet/join with bottoms, ex falso)
- New `audit.ml`: +80 (CLI subcommand, strict mode, audit-log emitter)
- Tests: +1,000

**No SMT solver.** All decidability discharged in pure OCaml.

### 2.7 Out of scope (committed non-goals)

- General first-order predicates over values (Liquid-style)
- Regex containment
- Full information-flow control (PC labels, implicit flows)
- Prompt-injection prevention via type system
- Verification of sanitizer correctness
- Replacement of parameterized-query / ORM APIs (λ-RTool is *complementary* via `template_S`)
- Replacement of runtime sandboxing (also complementary)

See [lambda-rtool/README.md](../lambda-rtool/README.md) for the implemented SR-1 fragment and [lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md#10-open-questions-and-non-goals) (§10.2 non-goals, §10.1 open questions) for the proposed calculus.

---

## 3. Memory Substrate

### 3.1 Pitch

A memory that answers, with formal guarantees, behind a minimal tool API:

1. **What do I currently believe?** (`holds_now`)
2. **Why do I believe it?** (`why` → JustificationTree)
3. **What changes if X were different?** (`assume` / `holds_in` / `commit`)
4. **What was true at time T?** (`valid_range`)

Nothing in the GraphRAG / MemGPT / Zep / Mem0 / Letta lineage offers (b)–(d) with formal grounding. EC + ATMS + neo-D is the minimal combination that does.

### 3.2 Core formalism

- **Event Calculus** over **neo-Davidsonian event terms.** Events are reified as terms; predicates `Happens(e, t)`, `Initiates(e, f, t)`, `Terminates(e, f, t)`, `HoldsAt(f, t)`. Fluents are time-indexed properties. One event ontology, no impedance.
- **ATMS** (de Kleer 1986). Every event, fluent, and derived belief carries a label of minimal assumption sets that justify it. Retraction is automatic via label propagation. Multiple consistent worlds tracked simultaneously.
- **Authored Reiter-style defaults.** Defaults generate ATMS assumptions when nothing contradicts them. Authored, not learned (see §3.9).
- **DL classifier** over a fixed top ontology with extensible specialization beneath. Bottom-up classification places new instances in the lattice automatically.

### 3.3 Top ontology (v1 final, semantics-fixed)

13 concepts, fixed at v1 ship; specialization concepts may be added beneath them at runtime (auto via classifier or manual via admin).

| Concept | Role |
|---|---|
| `Event` | Reified action or occurrence; subject of `Happens(e, t)` |
| `Fluent` | Time-indexed property; subject of `HoldsAt(f, t)` |
| `Time` | Temporal point or interval |
| `Agent` | Actor; includes self/user/other distinction as `Role` |
| `Object` | Non-agent entity referenced in events and fluents |
| `Role` | Functional position an entity plays in an event (actor, patient, instrument, …) |
| `Belief` | Asserted proposition with ATMS label; first-class so `why` returns a real object |
| `Proposition` | Truth-bearing structure (neo-D term) independent of belief status |
| `Justification` | Derivation step; node in a JustificationTree |
| `Context` | Set of assumptions defining a consistent world |
| `Episode` | Bounded sub-trace with start/end events and an outcome |
| `MOP` | Memory Organization Packet; episode template with slots |
| `Skill` | Typed λ-RTool program signature with composable surface |

### 3.4 Procedural layer

- **Authored MOP templates.** v1 ships with a seed corpus (see §5.1). Runtime MOP-instance matching is the substrate's commitment.
- **Episodes** have explicit `begin_episode` / `end_episode` markers and a required outcome.
- **Outcomes** are typed: `success | failure | partial | aborted | unknown`, plus an open-text reason field for filterability.
- **Skills** are typed λ-RTool programs (see §4.1). MOPs are skill templates; instantiated MOPs are executable λ-RTool functions.

### 3.5 Index layer

Three retrieval modes, composable:

1. **ANN over dense embeddings** of (NL surface form, neo-D term sequences). Standard k-NN.
2. **Structural projection** over neo-D subgraphs. Subgraph matching for precision retrieval.
3. **Spreading activation** as a graph-walk operator (not a top-level retrieval mode). Takes seed nodes, an iteration budget, a threshold, and optional edge-weight overrides. Composes after the other two (`recall(sim) → expand(...) → filter(struct)`).

**Edge-type-specific decay constants**, hand-tuned and shipped:

| Edge type | Decay rate | Rationale |
|---|---|---|
| Subsumption | Slow (0.9 per hop) | Categorical facts persist strongly |
| Justification | Strong propagation (0.95) | A recalled fact's supports are highly relevant |
| Temporal | Recency-weighted (exp decay, λ tunable) | Recent events activate more |
| Role | Moderate (0.7) | Same-event entities are related but not identical |

Re-tuning script ships with v1. Learned decay rates are out of scope (§3.9).

### 3.6 API surface (v1 final, pinned)

```
-- Writing
remember(nl: String, type_hint?: Concept) -> MemoryId
begin_episode(name: String, context_tag?: ContextId) -> EpisodeId
end_episode(episode_id: EpisodeId, outcome: Outcome) -> ()
forget(memory_id: MemoryId) -> ()
retract(memory_id: MemoryId, reason: String) -> ()

-- Reading (truth)
holds_now(fluent_query: FluentPattern) -> Value
valid_range(fluent_query: FluentPattern) -> Interval
conflicts_with(proposed_event: Event) -> [ConflictReport]
expand_conflicts(report: ConflictReport) -> TransitiveReport

-- Reading (retrieval)
recall(query: String, k: Int) -> [MemoryId]
expand(seed_set: [MemoryId], budget: Int, edge_weights?: EdgeWeights) -> ActivatedSet

-- Hypothetical reasoning (Brand-distinct contexts; see §4.2)
assume(proposition: Proposition) -> Context<:Hypothetical>
holds_in(context: Context<:Hypothetical>, query: FluentPattern) -> Value
would_conflict_on_commit(context: Context<:Hypothetical>) -> [Conflict]
commit(context: Context<:Hypothetical>,
       on_conflict: {retract | fail | defer} = retract) -> CommitReport
diff(ctx1: Context, ctx2: Context) -> ContextDiff

-- Explanation
why(memory_id: MemoryId) -> JustificationTree
```

`JustificationTree`: structured navigable object. Leaves are assumptions; internal nodes are derivations; defaults are marked distinctly from derived facts. Operations: `expand_node`, `collapse_node`, `traverse`.

### 3.7 Cross-cutting

#### 3.7.1 Canonical entity store
- Hybrid resolver: vector similarity + structural match + LLM judge.
- Every event references entity IDs (Branded with the entity-class), never raw strings. The Brand kind from λ-RTool means a user-ID cannot be passed where an order-ID is expected, even at the substrate's API surface.
- Mis-resolutions are ATMS assumptions and retract cleanly when corrected. Failure mode handled by the same machinery as everything else.

#### 3.7.2 Dual-backend extraction
- AMR parser (e.g., AMRBART or successor) as the structured path; normalize AMR output to neo-Davidsonian canonical form.
- LLM with constrained decoding as fallback when parser confidence is below threshold.
- Per-utterance routing decision based on parser confidence score.
- Low-confidence extractions are marked as **weak ATMS assumptions** that retract gracefully when better evidence arrives. Substrate's degradation story extends through extraction.

#### 3.7.3 ATMS bounding
- Focused ATMS (de Kleer's later work): cap live worlds at K (default 32, configurable).
- Old / low-traffic worlds demoted to flat archived assumption form. Lossy but bounded.

#### 3.7.4 Forgetting policy
- TTL on archived events with importance-weighted reprieve: high-justification-fanout events get longer TTL.
- Explicit `forget(memory_id)` primitive for user-initiated forgetting.
- Documented retention curves and re-tuning script ship with v1.

### 3.8 Performance commitments (verified before v1 ship)

Benchmark harness at 10K / 100K / 1M events, measuring:

- `holds_now` latency
- `recall` + `expand` latency
- `assume` + `holds_in` latency
- `why` traversal latency
- ATMS label propagation cost on retraction

If `expand` (spreading activation) breaks at 1M events, **topology pruning is part of v1**, not a follow-up. Bounds are established before commitment, not after.

### 3.9 Out of scope (named research threads, not v2 features)

Each of the following is a real research project that could feed back into the substrate. None are deferred features within the substrate.

- **Learned defaults via ILP.** Muggleton's Progol/Aleph/Metagol; mode declarations and language bias to avoid spurious patterns. Authored defaults are the v1 commitment.
- **MOP induction via anti-unification.** Plotkin's LGG, slot variability scoring, outcome-correlation filtering. Authored MOPs are the v1 commitment.
- **Learned decay rates.** Trained from agent traces. Bootstrap problem: no traces exist at first deployment. Hand-tuned with documented derivation is the v1 commitment.
- **Online TBox semantic revision.** Top ontology semantics fixed at v1; specialization is allowed beneath fixed top concepts.
- **Cross-substrate federation.** Multiple substrate instances communicating. Out of scope.

---

## 4. The Synergy: One Design

### 4.1 Skill as typed λ-RTool program

A `Skill` in the memory substrate is a typed λ-RTool program. With λ-RTool's closed-grammar refinements, the signature carries genuine value-level constraints:

```
Skill = {
  signature: λ-RTool function type (
    input:    refined record (Brands for entity IDs, Enums for status fields,
              Patterns for formats, Lengths for bounded collections,
              sink positions for any String parameter touching a mediated sink
    output:   refined record (similar discipline)
    effects:  declared effect set
  ),
  body:           λ-RTool expression (closed),
  preconditions:  [FluentPattern]   -- checked via holds_now before invocation
  postconditions: [FluentPattern]   -- asserted after successful invocation
  metadata:       { author, created_at, success_history, ... }
}
```

Concrete consequences of using λ-RTool's actual kinds:

- **Skills retrieved from the procedural memory layer have type-checked argument schemas.** A Skill that expects `String<:UserId, pat=UUID>` cannot be called with a raw user-supplied string; the type system rejects at compose time.
- **Sink discipline propagates from Skills into the substrate's event log.** A Skill calling `query_db {sql: String<sink=SQL[Final]>, ...}` can only be invoked with a `template_sql`-constructed SQL string, even when its arguments come from the memory substrate's stored facts. Stored facts that need to flow into sinks must transit a sanitizer at the call site, not at the storage site.
- **Skills are retrievable by type signature**, not just embedding similarity. "Find a Skill `_ -{Read}-> List String<:Email>`" is a structured query against the substrate's Skill index.
- **Skills are testable** under λ-RTool's existing eval harness (totality + bounded iteration).
- **MOP instances bind concrete arguments to a Skill template**; the binding is type-checked using λ-RTool's componentwise subtyping. A MOP whose slot is declared `String<{"OPEN","CLOSED"}>` can only be instantiated with one of those two literals.

This makes λ-RTool the formal substrate for the entire procedural memory layer, not a single feature.

### 4.2 HypotheticalContext via Brand distinction

In λ-RTool's closed grammar, the type-distinct hypothetical/real context boundary is **literally a Brand declaration**. No new machinery needed:

```
brand HypotheticalContext : Context;
brand RealContext         : Context;

assume      : Proposition -> Context<:HypotheticalContext>
holds_in    : Context<:HypotheticalContext> -> FluentPattern -> Value
commit      : Context<:HypotheticalContext>
              -> {on_conflict: ...}
              -> CommitReport
              -- The only typed path from Hypothetical to Real.
              -- Internally elaborated as the implementation of the
              -- coercion; no user-visible coercion declaration is
              -- needed because commit is a substrate primitive, not
              -- a user-authored coercion.
```

By T7 (Brand Disjointness), the model **cannot** pollute real beliefs with hypotheticals: `Context<:HypotheticalContext>` is not a subtype of `Context<:RealContext>` and there is no user-declared coercion between them. `commit` is the substrate's privileged path that performs the promotion (with audit and ATMS retraction semantics); from the model's perspective this is a single typed primitive, not a `coercion` declaration.

The default `on_conflict` is `retract`, consistent with the substrate's self-healing posture. `would_conflict_on_commit` is the pre-flight check that prevents the "I commit, see the report, can't undo" footgun.

This is the cleanest demonstration of the synergy: λ-RTool provides the type discipline; the substrate provides the operational semantics; the model sees one typed primitive that is provably non-leaking by T7.

### 4.3 Tool-call-to-event mapping

When a λ-RTool tool call executes, it becomes a neo-D event with EC bookkeeping. Crucially, the event preserves λ-RTool's refinements on arguments and results, including sink positions for Taint-typed strings:

```
λ-RTool call:
  exec tool query_db {sql = sql_safe, name = "lookup-by-id"}
    where sql_safe : String<sink=SQL[Final]> from template_sql

becomes:

  Event e_42:
    type:       ToolCall
    actor:      Agent<:Self>
    action:     Symbol<:RegisteredTool>(query_db)
    arguments:  {
                  sql:  String<sink=SQL[Final]>,   -- preserved
                  name: String<plaintext>,          -- preserved
                }
                -- arguments record is stored with full refinement type;
                -- the event log is itself a typed λ-RTool value.
    effects:    Result<List<len Int<0..1000>, ...>, String<{"BadSyntax","Timeout"}>>
    time:       t_now
    Happens(e_42, t_now)

  plus fluent transitions implied by the Ok arm of the result, e.g.:
    Initiates(e_42, KnownUsers([id_1<:UserId>, id_2<:UserId>, ...]), t_now)
```

The mapping table is part of v1. Every `tool` declaration in λ-RTool comes with a default event-construction schema, which can be overridden per-tool. This bridge is small but load-bearing: it's where the synergy stops being conceptual.

The crucial property: **brands and sink positions survive into the event log**, so a stored fact's refinements are still in force when it flows back into a future Skill's arguments. This is what makes "stored facts that need to flow into sinks must transit a sanitizer at the call site" structurally enforceable.

### 4.4 Demo artifact

A single trace where Skill, MOP, `assume`/`commit`, JustificationTree, and λ-RTool refinements all appear:

1. Agent receives a task involving a user lookup and notification.
2. Agent calls `recall` and `expand` to retrieve relevant Skills and Episodes.
3. Agent retrieves a Skill (typed λ-RTool program with `String<:UserId, pat=UUID>` input) instantiated from a MOP template.
4. Agent enters `assume(...)`; the returned `Context<:HypotheticalContext>` is type-distinct from the real context.
5. Agent runs the Skill inside the HypotheticalContext. The Skill's tool calls become typed events in the hypothetical scope.
6. Agent calls `holds_in` on the HypotheticalContext to inspect predicted outcomes.
7. Agent calls `why(memory_id)` and navigates the JustificationTree.
8. Agent either calls `commit` (with surfaced CommitReport) or discards. Type system has guaranteed throughout that no real belief was modifiable from the hypothetical scope.
9. Episode is closed with `end_episode(outcome=success)`.

One artifact; λ-RTool's type system load-bearing throughout (Brand for context distinction, Pattern for ID validation, Taint for tool argument flow); procedural and hypothetical capabilities both visibly downstream of λ-RTool. This is the demo that justifies treating both projects as one design.

---

## 5. Bootstrap

### 5.1 Seed MOP corpus (v1 ships with these)

Domain-agnostic meta-MOPs:

- `AskForClarification`: when the user's request is ambiguous, request a specific clarification before acting.
- `RetryOnTransientError`: on a tagged transient error (typed in the Skill's error enum), retry up to N times with exponential backoff.
- `SummarizeOnContextOverflow`: when working memory exceeds a threshold, summarize older content into a higher-level fluent.
- `ConfirmBeforeIrreversible`: for actions with `Write` effects to non-rollback-safe targets, request explicit confirmation.
- `DecomposeMultiStepTask`: for tasks exceeding a complexity threshold, emit a sub-episode plan.
- `RecordOutcome`: at task end, write structured outcome to current episode.

The corpus is small, generic, and visibly extensible. Documented authoring guide ships with v1.

### 5.2 Seed defaults corpus

Reiter-style defaults:

- `MostRecentReferent`: in the absence of explicit binding, "the project" / "the user" / "that thing" refers to the most recently discussed referent of the matching type (Brand-tagged).
- `PersistUnlessTerminated`: a fluent persists across events that don't explicitly terminate it (this is the EC frame default; surfaced as a Reiter default for uniformity).
- `ToolFailureIsTransient`: a single tool failure with a transient-tagged error variant does not invalidate the tool's preconditions for future use (overrideable).
- `UserAssertionsAreTrue`: facts asserted by the user are accepted as assumptions unless contradicted by tool evidence.

Each default is parameterized (override threshold, applicable scope) and editable by deployers.

### 5.3 Decay constants (initial values)

| Edge type | Constant |
|---|---|
| Subsumption | 0.9 per hop |
| Justification | 0.95 per hop |
| Temporal | exp(-λ Δt), λ = 1 / (24 hours) |
| Role | 0.7 per hop |

Tuning study and re-tuning script ship with v1. These values are starting points calibrated against the seed MOP corpus.

### 5.4 Top ontology semantics

Each top concept ships with formal characterization:

- A neo-D term schema (e.g., what fields an `Event` has).
- A set of axioms in the DL TBox (e.g., `Episode ⊑ ∃has_outcome.Outcome`).
- An EC role (e.g., `Fluent` is the type of arguments to `HoldsAt`).
- A documented relationship to other concepts.

These semantics are **fixed**. Specialization concepts beneath them are not.

---

## 6. Build order

Suggested phasing (each phase is independently testable):

1. **λ-RTool** per [lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md) (implemented SR-1 fragment in [lambda-rtool/README.md](../lambda-rtool/README.md)). Implement the six closed kinds, subtyping, Taint discipline with template combinators, and audit infrastructure. **No SMT dependency**: all decidability in pure OCaml.
2. **Memory substrate core formalism.** EC + neo-D term store + ATMS label propagation, no API yet, no extraction. Build in OCaml; aim for ~1,500 LOC for the core.
3. **Entity store and dual-backend extraction.** Test against a corpus of natural-language utterances; measure extraction quality. Entity IDs are Branded from creation.
4. **DL classifier and top ontology.** Wire in a DL reasoner (HermiT, RACER, or a homegrown ALC tableau). Ship the fixed top ontology.
5. **Indexed retrieval (ANN + structural).** Get sim-and-struct retrieval working before activation.
6. **Spreading activation.** Implement as graph-walk operator with hand-tuned constants.
7. **Defaults layer.** Authored Reiter defaults generating ATMS assumptions.
8. **Procedural layer.** MOPs, episodes, outcomes. Skills as typed λ-RTool programs (depends on phase 1).
9. **Hypothetical reasoning API.** `assume` / `holds_in` / `commit` with `Context<:HypotheticalContext>` Brand discipline (depends on phase 1).
10. **Performance benchmark harness.** 10K / 100K / 1M event scenarios. Verify bounds. If anything breaks, fix before ship.
11. **Demo artifact.** End-to-end trace per §4.4.

Phases 1 and 2 can run in parallel. Phases 3–6 can begin once phase 2 is stable. Phases 8 and 9 require phase 1. Phase 11 requires everything.

---

## 7. Reading list

### λ-RTool background (closed-grammar refinements, related design points)

- **Information-flow type systems.** Volpano, Smith & Irvine (1996); Myers (1999); Pottier & Simonet (2003) FlowCaml; Sabelfeld & Myers (2003). Direct prior art for the Taint kind.
- **Sized types.** Hughes, Pareto & Sabry (1996); Abel & Pientka (2013). Direct prior art for Length.
- **Branded / nominal types.** TypeScript Handbook on branded types; Haskell `newtype`. Direct prior art for Brand.
- **Occurrence typing / flow typing.** Tobin-Hochstadt & Felleisen (2008); Chaudhuri et al. (2017) on Flow.
- **Hybrid type checking** (runtime checks at boundaries). Knowles & Flanagan (2010).
- **Coercion semantics.** Wadler & Findler (2009); Reynolds (1983).
- **Refinement-shaped Python.** Pydantic V2 (Colvin et al. 2023), `Annotated` constraints.
- **Refinement reflection.** Vazou et al. (2018), useful as the contrast (solver-based, what λ-RTool deliberately rejects).

### Memory substrate (formal KR)
- Brachman & Levesque, *Knowledge Representation and Reasoning* (2004): primary textbook.
- van Harmelen, Lifschitz & Porter (eds.), *Handbook of Knowledge Representation* (2008): encyclopedic.
- Reiter, *Knowledge in Action* (2001): situation calculus, definitive.
- Mueller, *Commonsense Reasoning* (2nd ed., 2014): Event Calculus, hands-on.
- Baader et al., *Description Logic Handbook* (2003).
- Sowa, *Conceptual Structures* (1984) and *Knowledge Representation* (2000).
- Forbus & de Kleer, *Building Problem Solvers* (1993): TMS implementation reference.
- Lenat & Guha, *Building Large Knowledge-Based Systems* (1990): Cyc microtheories.
- Brachman, "What's in a Link?" (1979).
- de Kleer, "An Assumption-Based TMS" (1986).
- Kowalski & Sergot, "A Logic-Based Calculus of Events" (1986).
- McCarthy & Hayes, "Some Philosophical Problems from the Standpoint of Artificial Intelligence" (1969).
- Reiter, "A Logic for Default Reasoning" (1980).

### Memory substrate (cognitive/episodic)
- Schank, *Dynamic Memory* (1982) and *Scripts, Plans, Goals and Understanding* (1977).
- Kolodner, *Case-Based Reasoning* (1993): closer to a formal treatment of MOPs.
- Laird, *The Soar Cognitive Architecture* (2012): chunking, episodic memory.
- Anderson & Lebiere, *The Atomic Components of Thought* (1998): ACT-R.
- Collins & Loftus, "A Spreading-Activation Theory of Semantic Processing" (1975).

### Research threads (out of scope but worth tracking)
- Muggleton, **ILP**: Progol, Aleph, Metagol.
- Plotkin, "A Note on Inductive Generalization" (1970): LGG / anti-unification.
- Park et al. (Stanford 2023), *Generative Agents*: modern memory-stream baseline.
- Wang et al. (2023), **Voyager**: skill library precedent.
- Packer, Wooders et al., **MemGPT / Letta**: OS-style memory hierarchy.

---

## 8. Design discipline

Load-bearing substrate properties should be specified in terms of concrete data structures, algorithms, and bounds, while longer-term extensions (learned defaults, MOP induction, learned decay rates, federation) stay separated as named research threads. See [NEODYMEM.md](NEODYMEM.md) for what is implemented today and [CLAIM_LEDGER.md](../docs/CLAIM_LEDGER.md) for verified test boundaries.

For λ-RTool: any addition to the six kinds, any extension of the named Pattern library, or any new sink position requires a concrete decidable subtyping rule, a named target failure mode, and explicit surface syntax without relying on an external SMT solver.

---

*End of specification.*
