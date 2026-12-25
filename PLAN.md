# memlambda improvement plan

Date: 2026-09-07

Status: implementation in progress. See [PLAN_PROGRESS.md](docs/PLAN_PROGRESS.md) for current artifacts, failed/passing checks, and remaining work.

## Purpose and source of truth

Make typed actions, revisable memory, and skill reuse reliable enough to evaluate together. Prioritize observable correctness and reproducible evidence, then improve reuse and operating cost.

This file owns the next delivery sequence. [THEORY_FIXES.md](docs/THEORY_FIXES.md) owns the detailed counterexamples, L/N/X/R identifiers, and repair history. [The calculus specification](lambda-rtool/paper/SPEC.md) owns language rules; [the memory design](neodymem/NEODYMEM.md) and [protocol](neodymem/PROTOCOL.md) own their respective contracts. The older [improvement roadmap](docs/plans/IMPROVEMENTS.md) and [paper plan](docs/plans/PAPER.md) remain sources of candidate features and experiments. Their completion labels and universal claims require reconciliation with the newer review before reuse in release or paper claims.

The current implementation fragment is labeled **SR-1** and the proposed multi-refinement calculus **MR-draft-2026-09**. These names are scope markers, not certifications. Work below starts with SR-1; adopting the full draft is a separate decision after its semantics are defined.

## Starting evidence

The following is recorded evidence from the preceding repair passes, not a new implementation audit performed for this plan:

| Area | Established in the bounded review | Still open |
|---|---|---|
| Calculus | Corrected mixed-relevance narrowing example, list-bound and bottom-list rules, partial-domain fallback, and conditional theorem wording; remaining calculus suite passed 685 tests in 23 suites. | Full boundary-coverage inventory, trusted environment, elaboration, closure/resource semantics, and proofs. The previously deleted boundary test was excluded, not replaced. |
| ATMS | Repeated derivations retain independent alternatives; cap rejection preserves prior support; revoked environments are filtered before deferred cleanup. | Persistent justifications, automatic propagation, defaults, bounded completeness, and concurrency. |
| Recovery | Pending rows restore revocation; a persisted retract survives orderly reopen after cleanup removes its queue row; live/replay timestamps agree. | Queue submission is not a durable acknowledgement. Process-kill tests, completion/error handling, and read publication ordering remain open. |
| Integration | Neodymem unit suites passed; prior agent/evaluator edits were preserved. | No complete conformance review of those edits, skill reuse, prompt assembly, or external-effect recovery. |

Passing tests do not certify an unspecified contract. A counterexample within a theorem's assumptions blocks that theorem even if the aggregate pass rate is high.

## Delivery order

Every item starts **planned**. Mark completion only against its exit criteria and retain the validation artifact. Dependencies refer to the relevant completed contract or capability, not to every possible research extension in that area.

| ID | Priority | Deliverable | Dependencies | Theory / older roadmap |
|---|---|---|---|---|
| P0 | First | Claim and conformance ledger; reproducible baseline | None | Ownership, X2; T0, paper W1 |
| P1 | First | Durable commit results and recovery publication | P0 | N3, X3; T2.1 |
| P2 | First | Persistent justification propagation and default support | P0; P1 commit contract for persistence | N1, N2; T1.1, T2.4 |
| P3 | First | Context, time, and revision-aware decision inputs | P0; P1/P2 contracts for integration | N3–N7, X1; T0.2, T2.2, T2.8 |
| P4 | First, parallel | Explicit SR-1 semantics and calculus conformance | P0 | L1–L9; paper W-a, W-b, T3.7 |
| P5 | Next | External-effect recovery and retention contracts | P1; P4 trusted-boundary contract | X3, L8/L9; T2.1, T2.3 |
| P6 | Next | Evidence-backed skill reuse and diagnostics | P2, P3, P4; P5 for resumable effects | X1, R3; T1.1, T1.2, T1.5 |
| P7 | Continuous measurement; gated conclusions | Evaluation, runtime budgets, and scale limits | Baseline after P0; claims depend on applicable P1–P6 work | X2, N7; T0, T1.3, T2.7 |
| P8 | Optional research | Finite-domain candidate-selection pilot | P0 plus an explicitly validated model; production use needs P3/P4/P6 | R1–R5; T3 |

Start P1 and P4 after P0. P2/P3 contract design and P7 instrumentation can proceed alongside them. Integrate P2/P3 after the required commit and support behavior is available. P8 may run in an isolated finite model without waiting for every production proof; it cannot authorize production skill promotion.

## P0: Reconcile claims and establish a baseline

Produce one ledger mapping each advertised property to its authoritative rule, fragment/version, assumptions, observable behavior, implementation evidence, and validation artifact. Use statuses such as specified, implemented, tested, proved, and unsupported separately. Reconcile the README, protocol, paper plan, and older feature completion labels against this ledger.

Inventory existing capabilities before rebuilding them. In particular, verify claimed promotion, revision, intent logging, boundary validation, and recovery against the current working tree; an earlier “shipped” label is not enough. Preserve existing user edits and record the tested revision plus a fingerprint of relevant uncommitted changes.

Inventory coverage for every boundary and every corrected counterexample. Identify the obligations formerly associated with the deleted boundary test and decide whether equivalent coverage exists or needs replacement. Do not restore a deleted test solely to increase the count.

**Exit:** each C1–C4/T5–T11 claim has a status and evidence link; missing coverage is named; documented test commands reproduce the baseline. Claims without evidence are qualified rather than silently accepted. Include a dedicated C1/T1 ledger entry reconciling the audit-clean program definition with host-approved trusted sources and tool-output certification. Its allowed introduction cases must match the sanitizer/template mediation claim; excluding generated trust declarations does not itself exclude every host-certified source. This plan needs no new application code or test execution to be reviewed.

## P1: Make durable acknowledgement an explicit protocol

Specify commit states and failure outcomes before changing the writer/API:

- Queue acceptance means pending work. A durable success includes a stable operation identity and committed revision/log position only after the required record is durably recoverable and its logical effects are published to readers.
- Distinguish rejection before acceptance, known commit failure, committed success, and an indeterminate outcome after timeout/disconnection. Retrying an indeterminate operation must use the same identity or query its status; it must not assume that no mutation occurred.
- Add a writer completion/error channel. State how batch flushing, shutdown, worker failure, and backpressure resolve waiting callers. An intentionally weaker sync mode must report a weaker contract rather than the same durable-success response.
- Choose the durable authority and recovery ordering for the append log and LMDB state. Do not assume atomicity across two stores. Prefer a replayable authoritative record with deterministic derived-state recovery; specify the commit marker and reconciliation of partial writes.
- Define the publication point for revocation, support/revision state, and API bookkeeping. After success, a new read cannot observe pre-commit support. Recovery must reconstruct that state before serving reads or resuming effects.

Version new record/protocol fields. Define migration for old rows without operation identities or revision watermarks, and preserve their weaker evidential status. A failed migration or unreadable required record must not expose a partially recovered live view.

**Exit:** a deterministic fault-injection harness kills the daemon at queue insertion, append, flush, derived-state update, publication, response, and deferred cleanup. Cover an acknowledged retract both while its pending row exists and after removal. Persist the test oracle outside the killed process. Verify committed-state survival, indeterminate-result recovery, stable timestamps/identities, retry behavior, and visibility before cleanup. Add write/flush failure and concurrent-reader schedules. A clean close/reopen remains a separate test category.

## P2: Maintain justifications through their full lifecycle

Persist rule applications with stable identities, premise/conclusion bindings, context, and temporal scope. Maintain indices from premises to dependent applications and from assumptions to supported beliefs. Derive labels from registered justifications and run an incremental work queue to a defined fixed point.

Specify insert, replacement, removal, and replay behavior. Preserve alternative sufficient environments during all operations. Grounded cycles may propagate support; ungrounded cycles must not manufacture it. Define transaction boundaries so a rejected derivation leaves accepted support intact.

For defaults, record prerequisite support together with a distinct default-application assumption. Track both prerequisite loss and defeat of the justification, including cases where the defeating fact does not negate the conclusion. Start with an explicitly restricted default fragment or report incomplete processing; do not label an arbitrary pass as a complete default-logic extension.

Define limits for candidate products, label size, and propagation work. Exhaustion returns an observable incomplete state and continuation policy; it cannot become a false belief. Persist enough progress to resume deterministically. Existing labels without reconstructible justifications must be marked as legacy/opaque until migrated, not assigned invented provenance.

**Exit:** compare incremental results with an independent finite reference model for chains, diamonds, cycles, premise replacement, and both retraction orders. Retracting one of two independent supports preserves downstream conclusions; retracting the last removes them. Include default defeat, cap exhaustion, and replay partway through propagation. Explainability reports the surviving derivation rather than only the first one installed.

## P3: Define what queries, prompts, and skills may treat as current

First settle the semantic choices left in N4–N7: proof search under query limits, treatment of inconsistent contexts, hypothetical export, and valid time versus recorded time. Proposed query outcomes distinguish supported, refuted, unknown, inconsistent, and incomplete; exact public names and compatibility are a protocol design task. A search limit or lack of proof is not a negative fact.

Define a consistent active assumption view even if Real's stored focus retains historical revoked IDs. A historical container is not itself evidence of current consistency. Keep archived/hypothetical explanations distinguishable from facts admissible in a current Real answer. Choose explicitly between a trusted-caller API guarantee and provenance enforcement for generated programs. The latter must address hypothetical answers controlling a Real write through a branch, using control-flow provenance or a prohibition on Real effects in that scope; handle brands alone are insufficient. Promotion is an authorized transition with retained origin, not an implicit cast.

Attach context, memory revision, and supporting environments to query and cache results. Prompt/answer assembly records the exact evidence used, including summaries and derived claims. Validate it at a documented handoff point; if support changed, rebuild or decline. A prompt already handed off before a retract cannot be retroactively changed: state that ordering explicitly and define cancellation separately if needed.

Skill applicability and cached summaries follow the same validation rule. Authority, extraction confidence, retrieval score, and live support remain separate. Ranking cannot revive a revoked belief. Define classification over the visible assertions plus schema, with invalidation for changed concept, identity, and role dependencies. For spreading activation, distinguish decay along one path from comparison across paths; a longer alternative path may score higher than a direct edge. At the external action boundary, recheck required external versions/permissions through an endpoint contract where available; memory freshness alone does not prevent a remote state change.

**Exit:** a scheduled race between recall, retract, assembly, and handoff never admits revoked support in a handoff ordered after committed revocation. Test alternate supports, copied/paraphrased stale content, cached summaries, direct and control-flow hypothetical leakage, late corrections, and classification invalidation. Place a Real event behind more than 256 unrelated hypothetical events and require the same completed Real answer or an explicit incomplete result. Test a direct retrieval edge of 0.7 against a two-edge path of 0.9 × 0.9; do not discard the better path merely because it is longer. Report evidence-support validity and semantic freshness as separate results. Unknown/incomplete outcomes remain visible through the client and user-facing explanation.

## P4: Complete the calculus contracts before expanding them

Deliver in three reviewable stages:

1. **Trust and domains:** fix the host-owned registry of tools, coercions, sanitizers, templates, and policies; specify what generated programs may declare. Define SR-1 value/refinement validity, certified provenance, partial operations, and conservative narrowing. Specify the proposed MR product separately, including cross-kind consistency.
2. **Elaboration and execution:** define source-to-core treatment of arithmetic overflow, boundary checks, Pattern/Enum/Range/Length failures, and Result consumption. Specify malformed outputs and host exceptions. Separate list and string operations that preserve certification from those that require recertification. Proposed take/drop rules need negative-count, infinite-bound, and machine-arithmetic policies before implementation.
3. **Resources and metatheory:** define linear capture/application and callback consumption, then state preservation and progress over those rules. Separate termination, callback counts, and tool/effect budgets. A callback bound does not by itself bound its effects.

Map each accepted/rejected counterexample to its rule and test. Add an independent finite semantics for branch containment and supported arithmetic/list cases. Keep T5–T11 conditional until their respective lemmas are discharged; choose a small stable fragment for mechanization before attempting the whole research draft.

**Exit:** publish an operation table enumerating each supported operand combination, every partial operation, and its defined fallback or rejection rule. Check every supported call path against that table, including unsupported combinations; do not infer coverage from aggregate test success. No accepted path proceeds through an undefined operation, and Results are never an allowed stuck-state exception. A maintainer can determine from the ledger which properties are runtime-checked, statically enforced, assumed of the host, or proved. Full theorem completion requires reviewable proofs; finite conformance tests satisfy only the testing portion.

## P5: Recover external effects under explicit endpoint contracts

Build on durable commit results for program checkpoints, intents, observations, and outcomes. Before an effect, persist the intent and required replay observations. Stable step IDs, program/prelude versions, and argument hashes must preserve the same control path on restart.

For deduplicating endpoints, require atomic association of key and effect/outcome, documented key scope/retention, and rejection of changed arguments for the same key. Coordinate competing recovery workers. Without deduplication or outcome lookup, retain an unresolved receipt and avoid blind reissue. Exactly one successful effect additionally requires eventual success; deduplication safety alone does not establish that liveness property.

Define retention roots before compaction: unresolved intents, their source programs/observations, required evidence, and deduplication metadata. Compaction must preserve recovery and explanation contracts or explicitly expire them under a documented policy. Do not assume that an endpoint's key retention is indefinite.

**Exit:** mock endpoint tests cover process death before/after external effect and before/after durable outcome, changed arguments, key expiry, lost responses, concurrent resumers, and prelude drift. Assert duplicate-effect, unresolved-outcome, resume, and abort counts separately. Compaction during an interrupted episode produces the same allowed outcomes as the un-compacted baseline.

## P6: Make skill reuse explainable and evidence-backed

Extend existing promotion/reuse paths only after P0 confirms what exists. Record immutable synthesis provenance separately from a versioned reuse certificate containing task contract, applicability guard, required authority, evidence revision, and program/prelude identity.

Initially retain the full synthesis frontier conservatively. Remove dependencies only through justified recertification; an LLM's assertion of irrelevance or a dataflow trace alone is insufficient. Preserve alternative valid certificates through P2. A typechecked `Ok` or one asserted successful episode does not establish a universal task postcondition.

Expose concise reasons for reuse, refusal, revalidation, and fallback. Include prelude drift, revoked permission, unsupported binding, incomplete query, and unresolved prior effect. Tool-prelude lint and structured type diagnostics should help authors repair specific missing contracts. Memory of past repairs may suggest candidates but cannot bypass checking.

**Exit:** test necessary versus irrelevant evidence withdrawal, one surviving alternative certificate, changed permissions, task misbinding, and prelude changes. Reuse reports task-correct completion and false applicability. Refusal produces a reason and preserves the history required to explain it.

## P7: Measure benefits and enforce operating limits

Start logging and transcript replay early; freeze final comparison configurations only after the relevant contracts are implemented. Separate static rejection, host-value rejection, sink violations, task failure, input contamination, stale-world content, and unresolved effects. Use common tool semantics and equivalent protections across baselines.

Run deterministic, LLM-free counterexamples and replay suites first. Then use a bounded model matrix with predeclared repair-round, token, latency, and validation budgets. Report all attempted tasks, grouped uncertainty, first-attempt versus repaired success, and cost per correct task. Record model identifiers and run dates at experiment time; do not base the plan on assumed future pricing or model rankings.

Add runtime limits for tool calls, retries, queued work, propagation, and retained history, with explicit exhaustion outcomes. Measure p50/p95/p99 latency, throughput, memory growth, startup/replay cost, and label/derivation growth at increasing store sizes. Optimize only after identifying a measured bottleneck and preserve semantic behavior under every limit.

**Exit:** one versioned configuration reproduces metrics and tables from saved artifacts without paid API access. Each claimed benefit has a baseline and falsifier. Long-run/kill results identify exactly which processes and stores were interrupted. Performance reports include semantic loss from limits rather than hiding dropped work in throughput numbers.

## P8: Evaluate broader applicability as a research hypothesis

[Bennett's arXiv:2301.12987v4](https://arxiv.org/html/2301.12987v4) motivates testing a preference for weaker valid hypotheses. Its extension-counting result assumes its formal task space and a uniform distribution over tasks; its experiments concern binary arithmetic. The applicability score below is a project-specific heuristic, not that theorem or a proven transfer to agents.

Use the protocol in THEORY_FIXES R1–R5: freeze a finite scenario domain and compare eligible candidates by the fraction satisfying their applicability guard. Eligibility requires unchanged tool/policy contracts, evidence compatibility, and validation of the selected model's semantics. A broader guard cannot compensate for the wrong entity, unauthorized scope, or false postcondition.

Begin with the 12-scenario service/limit/day example as a mechanics check, then use a larger frozen domain with separate training, selection-validation, and final partitions. Compare exact-instance reuse, similarity, token/AST length, breadth, and breadth plus disagreement-guided counterexamples at equal candidate-generation and validation budgets. Deduplicate equivalent guards only relative to the declared domain. Count unknown predicates as unknown, not matches.

Keep extraction ambiguity (R2) in a separate ablation: alternatives are candidate interpretations, never simultaneous Real facts. A candidate cap must preserve an incomplete/ambiguous status. Keep R3 dependency reduction separately attributable from candidate ranking.

**Exit:** publish domain/version, hypotheses, eligibility checks, budgets, partitions, and negative results. Freeze false-applicability tolerance before evaluating; any hard contract violation disqualifies production promotion regardless of coverage gain. Report held-out task-correct coverage, false applicability, unnecessary invalidation, clarification rate where relevant, and total cost. A null result completes the experiment without requiring deployment.

## First implementation batches after this planning turn

1. P0 ledger and missing-coverage inventory; reconcile the durability and reuse claims that currently exceed evidence.
2. P1 protocol/design decision for commit states, stable identities, failure outcomes, and log/LMDB recovery authority. In parallel, P4 trust/domain specification.
3. P1 completion/error mechanism plus deterministic fault hooks and API publication ordering as one tested change; follow with process-kill tests. Do not expose a durable-success mode after implementing only the writer-side notification.
4. P2 justification schema and finite reference model, then propagation/default integration; P3 context/time contract can be reviewed alongside that work.

Each batch records affected contracts, compatibility/migration, required validation, and remaining claims before merging. These are proposed batches, not commits performed by this planning pass. Later batches are selected by their exit criteria rather than calendar promises.

## Review and stopping point

Review this plan against: coverage of open L/N/X/R items; absence of circular dependencies; separation of accepted, durable, and published state; migration/recovery behavior; explicit truth-query incompleteness; external-effect assumptions; measurable acceptance; and separation of research ranking from certification.

**Review completed:** the local pass added control-flow hypothetical isolation, bounded context filtering, and alternative-path retrieval cases. Independent review requested explicit C1/T1 trust-introduction reconciliation and an exhaustive partial-operation fallback/rejection table; both are incorporated above. Local links, work-package exit criteria, and whitespace were checked. No implementation tests were rerun for this documentation-only change.

The original planning pass stopped after review. The user subsequently authorized implementation; current progress and remaining acceptance criteria are recorded in [PLAN_PROGRESS.md](docs/PLAN_PROGRESS.md).
