# Claim and Conformance Ledger

This ledger separates **written specifications**, **executable
implementations**, **executed tests**, and **formal proofs**. A passing test
suite or captured wire trace is evidence for the exercised cases only; neither
establishes a universal theorem.

The authoritative calculus document is
[lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md), which defines the
proposed multi-refinement research draft (**MR-draft-2026-09**). The deployed
single-refinement implementation fragment is documented in
[SR1_CONTRACT.md](SR1_CONTRACT.md) (**SR-1**). The memory daemon wire contract
is [neodymem/PROTOCOL.md](../neodymem/PROTOCOL.md). Where design prose in
[neodymem/SPEC.md](../neodymem/SPEC.md) or
[lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md) describes proposed
extensions beyond SR-1, this ledger does not infer implementation conformance
from design prose.

## Offline Verification Baseline

Reproduce the full offline suite from the repository root (no LLM credentials
required; local Unix sockets and loopback required):

```bash
opam exec -- dune build
opam exec -- dune runtest --force
python3 -m pytest -q
```

Verified offline test inventory:

| Suite | Count | Scope |
|---|---:|---|
| λ-RTool (`lambda-rtool/test`) | 700 in 26 suites | Typing, narrowing, refinement lattice QCheck laws, audit, runtime, 7 output boundary cases, 7 SR-1 contract cases |
| neodymem unit tests (`neodymem/test/unit`) | 348 in 18 suites | Storage, replay, durability, writer completion, ATMS propagation, EC, DL, API |
| neodymem falsifiers (`neodymem/test/falsifier`) | 65 in 1 suite | Named invariant falsifiers (`I-*`) |
| **OCaml total** | **1,113 in 45 suites** | Full `dune runtest --force` |
| MemoryAgentBench adapter (mock backbone) | 26 | `agent/mab_adapter/test_*.py` |
| P8 applicability finite pilot | 22 | `research/p8_applicability/test_experiment.py` |
| Offline integration drivers | 8 | [agent/test_offline_integration.py](../agent/test_offline_integration.py), including SIGKILL crash harness and consistency benchmark |
| **pytest total** | **56** | Full `python3 -m pytest -q` |

The CI gate scripts ([check_release_link.sh](../neodymem/tool/check_release_link.sh)
and [check_audit_kinds.sh](../neodymem/tool/check_audit_kinds.sh)) also verify
that no production OCaml target links `*_testing` libraries and that every
emitted audit kind is registered. No live-model evaluation is included in the
offline baseline; all proof obligations below remain open.

## Integrated System Claims

| Claim | Specified scope | Implemented evidence | Tested evidence | Proved? | Current qualification / open gaps |
|---|---|---|---|---|---|
| **C1: Typed actions under hostile data** | Scoped to audit-clean programs, covered SQL sinks, and declared value violations | Audit walker and runtime checks: [audit.ml](../lambda-rtool/lib/audit.ml), [eval.ml](../lambda-rtool/lib/eval.ml#L184), bridge audit gate in [executor.py](../agent/executor.py) | Unit and integration suites cover taint, templates, trusted declarations, assertion sinks, Pattern boundary checks, and SQLite mediation ([test_adversarial.ml](../lambda-rtool/test/test_adversarial.ml), [test_template.ml](../lambda-rtool/test/test_template.ml), [test_trusted.ml](../lambda-rtool/test/test_trusted.ml), [test_boundary.ml](../lambda-rtool/test/test_boundary.ml), [test_real_exec.py](../agent/test_real_exec.py), [demo_real.py](../agent/demo_real.py)) | No | Only covered sink families and declared value checks are enforced. Provenance lies, host authority, sanitizer correctness, and implicit flows remain assumptions. The seven output checks in [test_boundary.ml](../lambda-rtool/test/test_boundary.ml) run in-process; exhaustive bridge equivalence and a full adversarial evaluation matrix remain open. |
| **C2: Crash/restart and external effects** | Idempotency-aware retry for keyed writes; explicit failure receipt for unkeyed uncertain writes | Intent journal and resume path: [resume.py](../agent/resume.py), episode discovery in [agent.py](../agent/agent.py), protocol `list_episodes` ([PROTOCOL.md §4](../neodymem/PROTOCOL.md#4-methods)), durable writer completion in [neodymem/lib/api/api.ml](../neodymem/lib/api/api.ml) | [test_crash_resume.py](../agent/test_crash_resume.py) exercises 1 baseline and 6 `SIGKILL` scenarios across 3 kill points on a simulated ledger; [test_api_durability.ml](../neodymem/test/unit/test_api_durability.ml) tests 4 acknowledged memory/retraction/episode schedules and injected write/publication faults | No | Covers the agent harness with a simulated external ledger plus selected daemon durability faults. Client-supplied request IDs, durable log revision receipts in public responses, full daemon kill-point matrix, power-loss durability, and real endpoint key retention remain open. |
| **C3: Belief revision reaches decision inputs** | Input-boundary contamination (retracted beliefs excluded from assembled inputs), not downstream LLM reasoning freshness | Revision, retraction with reasons, and provenance fields in [agent.py](../agent/agent.py) and [PROTOCOL.md §6](../neodymem/PROTOCOL.md#6-persistence-note) | [bench_consistency.py](../agent/bench_consistency.py) checks scripted answers and assembled inputs across daemon restarts (150 events, seed 7, 2 restarts: 0 wrong answers, 0 contaminated inputs across 44 queries); [test_memd.py](../agent/test_memd.py) and [test_skill_reuse.py](../agent/test_skill_reuse.py) verify retraction propagation and skill invalidation | No | Measures the exact assembled memory-ID boundary. Does not prove an LLM ignores stale text already in a prompt, nor cover arbitrary cached summaries or control-flow leakage. Open-world LLM extraction errors and large-scale latency/recall targets remain open. |
| **C4: Typed IR synthesis at bounded cost** | Synthesis + compiler-error repair loop | Synthesis/typecheck/repair loop in [synthesizer.py](../agent/synthesizer.py) | [test_synthesis.py](../agent/test_synthesis.py) (live LLM, opt-in) exercises end-to-end tasks; no saved token/latency benchmark matrix is committed | No | Bounded synthesis cost is unsupported until repair rounds, token budgets, model IDs, latencies, and baselines are systematically measured and archived. |

## Calculus Theorem Ledger (T5–T11)

### Trust-Introduction Reconciliation

An audit-clean program and an authenticated host environment are separate
requirements. The closed-term mediation property permits certified SQL fragment
constructors, reviewed sanitizers, and templates under their declared
contracts. An open program may also receive host-certified tool outputs or
trusted-source values. Such values are additional trust introductions that must
be declared in the host environment and covered by deployment assumptions;
rejecting generated `trusted` literals alone does not exclude them.

The parser and checker accept declarations without authenticating their author.
Restricting `tool`, `trusted`, `coercion`, `sanitizer`, and `trusted_source`
declarations to trusted host definitions is therefore **specified and assumed
of the host**, not statically enforced by this repository. Runtime `Pattern`
checks establish membership in a checked regular language; they cannot
establish source authority or sanitizer correctness. See the
[SR-1 trust boundary](SR1_CONTRACT.md#trust-boundary). Host-registry
authentication, declaration shadowing, and open-program certification coverage
remain open obligations.

| Theorem | Contract status | Implementation / tests | Proof status and open gaps |
|---|---|---|---|
| **T5: Refinement soundness** | Conditional target ([SPEC §6.1](../lambda-rtool/paper/SPEC.md#61-t5-refinement-soundness)) | Refinement lattice and QCheck/unit tests in [refine.ml](../lambda-rtool/lib/refine.ml), [test_refine.ml](../lambda-rtool/test/test_refine.ml), [test_narrowing.ml](../lambda-rtool/test/test_narrowing.ml) | Not proved. Requires complete core semantics and proofs for Brand joins, overlapping Pattern intersections (`PatAnd`), taint/plaintext separation, narrowing branch containment, and elaborated partial operations. |
| **T6: Schema conformance** | Specified as a corollary ([SPEC §6.2](../lambda-rtool/paper/SPEC.md#62-t6-schema-conformance-corollary)) | Tool input checks in [typing.ml](../lambda-rtool/lib/typing.ml); OpenAPI checks in [test_openapi.ml](../lambda-rtool/test/test_openapi.ml) | No formal proof. Exhaustive schema/refinement coverage across the host execution bridge remains incomplete. |
| **T7: Brand disjointness** | Specified intra-program modulo audited coercions ([SPEC §6.3](../lambda-rtool/paper/SPEC.md#63-t7-brand-disjointness-intra-program-modulo-audit)) | Nominal brand checks in [test_brand.ml](../lambda-rtool/test/test_brand.ml); audit listing in [test_audit.ml](../lambda-rtool/test/test_audit.ml) | No mechanized proof. JSON-boundary brand erasure and host correctness of declared coercions remain outside scope. |
| **T8: Combinator refinement persistence** | Target proof obligation ([SPEC §6.4](../lambda-rtool/paper/SPEC.md#64-t8-combinator-refinement-persistence)) | Combinator and refinement tests in [test_combinator_refine.ml](../lambda-rtool/test/test_combinator_refine.ml), [test_narrowing.ml](../lambda-rtool/test/test_narrowing.ml), [test_template.ml](../lambda-rtool/test/test_template.ml) | Not proved for all combinators, callbacks, partial operations, or alternative support. |
| **T9: Sanitizer-mediation discipline** | Closed-term introduction lemma plus deployment assumptions ([SPEC §6.5](../lambda-rtool/paper/SPEC.md#65-t9-sanitizer-mediation-discipline)) | Audit and sink tests in [test_audit.ml](../lambda-rtool/test/test_audit.ml), [test_sanitizer.ml](../lambda-rtool/test/test_sanitizer.ml), [test_assert_sink.ml](../lambda-rtool/test/test_assert_sink.ml), [test_template.ml](../lambda-rtool/test/test_template.ml) | No proof. Conditional on trusted environment, sanitizer correctness, declaration review, and open-program audit closure; excludes implicit flows. |
| **T10: Refined termination** | Conditional on a finite concrete list upper bound ([SPEC §6.6](../lambda-rtool/paper/SPEC.md#66-t10-refined-termination)) | Bounded combinators and tests in [eval.ml](../lambda-rtool/lib/eval.ml), [test_theorems.ml](../lambda-rtool/test/test_theorems.ml) | No proof separating callback bounds from effect budgets or covering all list-bound propagation. Lower-bound-only lists do not satisfy this bound. |
| **T11: Standard type safety** | Target theorem, not established ([SPEC §6.7](../lambda-rtool/paper/SPEC.md#67-t11-standard-type-safety)) | Adversarial accepted/rejected tests in [test_adversarial.ml](../lambda-rtool/test/test_adversarial.ml), bidirectional `Result` checks in [test_bidirectional.ml](../lambda-rtool/test/test_bidirectional.ml), overflow tests in [test_theorems.ml](../lambda-rtool/test/test_theorems.ml) | Not proved. Erasure, preservation, progress, host failure, `Result` consumption, and refinement-boundary elaboration remain proof obligations. |

## Boundary and Regression Coverage Inventory

- **Narrowing and refinement lattice:** Mixed-relevance narrowing regressions are checked in [test_narrowing.ml](../lambda-rtool/test/test_narrowing.ml). Overlapping `Pattern` intersections are represented canonically via `PatAnd` in [refine.ml](../lambda-rtool/lib/refine.ml), with the `IntegerString` / `DecimalString` witness (`"12"`) checked in [test_sr1_contract.ml](../lambda-rtool/test/test_sr1_contract.ml) and lattice laws tested via QCheck in [test_refine.ml](../lambda-rtool/test/test_refine.ml).
- **Tool boundaries:** [SR1_CONTRACT.md](SR1_CONTRACT.md) and [test_sr1_contract.ml](../lambda-rtool/test/test_sr1_contract.ml) document finite conformance checks. [test_boundary.ml](../lambda-rtool/test/test_boundary.ml) checks accepted and rejected `Range`, `Length`, and `Enum` tool outputs (including nested list violations) in-process; [test_real_exec.py](../agent/test_real_exec.py) exercises `Pattern` boundary checks and the Python audit gate over the stdio bridge.
- **Durability and recovery:** [test_api_durability.ml](../neodymem/test/unit/test_api_durability.ml) covers durable writer completion, acknowledged memory/retraction/episode schedules, snapshot isolation, handle fencing on indeterminate commits, and injected write/publication failures. See [neodymem/PROTOCOL.md §6](../neodymem/PROTOCOL.md#6-persistence-note) for wire-level persistence semantics.
- **Open coverage gaps:** Exhaustive value-boundary parity across the stdio bridge, multi-brand joins, trusted-source shadowing, host-certified source introduction, arbitrary daemon kill points across append/flush/publication/response, prompt handoff races, stale summary or control-flow leakage, and non-SR-1 draft rules (`take`/`drop` edge cases, arbitrary string editing) remain open.

This ledger intentionally keeps unsupported or unproved entries qualified. Updating a status requires a linked implementation artifact, reproducible test command, or reviewable proof naming the applicable fragment.
