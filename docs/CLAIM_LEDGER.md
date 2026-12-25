# Claim and conformance ledger

Updated 2026-12-25. This ledger records the P0 inventory and bounded implementation evidence.
It separates a written contract, executable implementation, executed tests,
and a proof. A test or a captured protocol exchange is evidence for that
behavior only; neither establishes a universal theorem.

The authoritative calculus document is [lambda-rtool/paper/SPEC.md](../lambda-rtool/paper/SPEC.md),
with the deployed fragment identified there as SR-1 and the proposed product
calculus as MR-draft-2026-09. The memory wire contract is
[neodymem/PROTOCOL.md](../neodymem/PROTOCOL.md). The source review explicitly
records that implementation source was excluded from the initial theory
review and that the joint specification diverges from implementation
([THEORY_FIXES.md](THEORY_FIXES.md), §1). This ledger therefore does not infer
conformance from design prose.

## Baseline identity

The [2026-12-25 offline run](PLAN_PROGRESS.md#offline-release-verification-2026-12-25)
records 1,113 passing OCaml tests and 56 passing pytest cases, including
the six crash scenarios on a simulated ledger. It did not repeat the
historical 300-trial experiment or evaluate live model behavior.

> **2026-12-02 Step-0 recovery update:** The [2026-09-13 validation artifact](validation/2026-09-13/README.md)
> below is preserved as a **historical pre-recovery snapshot** of commit
> `f4dd44224ae54d2b05034daa1665dcba2881c9ce` plus the uncommitted September
> tree (when `lambda-rtool/test/test_boundary.ml` and 5 other July 13 files
> had been accidentally reverted). On 2026-12-02, those 6 July 13 commits
> (including the 7-test `lambda-rtool/test/test_boundary.ml` suite,
> `BoundaryViolation`, `audit_gate`, and `bench_consistency.py`) were restored
> and the September/December work was committed cleanly on `master`, passing
> the full OCaml (`opam exec -- dune runtest --force`, incl. all 65 falsifiers,
> 16 API durability tests, `test_boundary`, and `test_sr1_contract`), P8
> (22/22), MAB adapter, `test_real_exec`, `test_memd`, and `test_crash_resume`
> suites. Do **not** compare the Sep 13 `test-inputs.sha256` manifest against
> current `HEAD`; see [PLAN_PROGRESS.md](PLAN_PROGRESS.md) for current open
> audit findings.

Historical Sep 13 snapshot baseline (`f4dd44224ae54d2b05034daa1665dcba2881c9ce` +
uncommitted Sep 13 tree): the
[validation artifact](validation/2026-09-13/README.md) records a 331-file
manifest, explicit inventory algorithm, missing-input list, toolchain versions
and saved logs (Manifest SHA-256: `16ed0613bc2c29304bc4ac8d9e5971054f5fca95e0772bb669f77013e8a7397e`).
No `.env` or credential contents are evidence.

Historical Sep 13 snapshot results: 1,019 OCaml tests across 42 suites, 11 selected ATMS
falsifier groups and 22 isolated Python tests, all passing. The broader agent
benchmarks and external-effect experiments were not rerun. Links in the tables
below remain scoped evidence inventories, not universal conformance claims.
See [PLAN_PROGRESS.md](PLAN_PROGRESS.md#open-audit-findings-2026-12-02--resolved-2026-12-04) for
the December fixes. The proof obligations below remain open.

## Integrated claims

| Claim | Specified | Implemented evidence | Tested evidence | Proved? | Current qualification / missing coverage |
|---|---|---|---|---|---|
| C1 typed actions under hostile data | Yes, scoped to audit-clean programs, covered SQL sinks, and declared value lies ([PAPER §3](plans/PAPER.md#3-claims-and-experiments), [§2](plans/PAPER.md#2-threat-model)) | Audit walker and execution checks: [audit.ml](../lambda-rtool/lib/audit.ml), [eval.ml](../lambda-rtool/lib/eval.ml#L184), bridge execution in [executor.py](../agent/executor.py) | Unit corpus includes taint, templates, trusted declarations, assertion sinks, and Pattern boundary tests ([test_adversarial.ml](../lambda-rtool/test/test_adversarial.ml), [test_template.ml](../lambda-rtool/test/test_template.ml), [test_trusted.ml](../lambda-rtool/test/test_trusted.ml)); the planned adversarial matrix is not present | No | Only the covered sink family and declared value checks are supported. Provenance lies, host authority, sanitizer correctness, and implicit flows remain assumptions. The seven restored [output checks](../lambda-rtool/test/test_boundary.ml) use an in-process executor. Exhaustive bridge equivalence remains open. |
| C2 crash/restart and external effects | Yes, with idempotency-aware exactly-once and non-idempotent at-most-once scopes ([PAPER §3](plans/PAPER.md#3-claims-and-experiments), §5) | Intent journal and resume path: [resume.py](../agent/resume.py), episode discovery [agent.py](../agent/agent.py), protocol `list_episodes` ([PROTOCOL §4](../neodymem/PROTOCOL.md#4-methods)) | [test_crash_resume.py](../agent/test_crash_resume.py) documents three kill hooks and 300/300 trials in its roadmap entry ([IMPROVEMENTS T2.1](plans/IMPROVEMENTS.md#t21-crash-resumable-episodes-via-intent-log-redesigned)) | No | This evidence covers the agent harness and its mocked external ledger. Daemon-only kills, writer completion/error outcomes, durable acknowledgement semantics, endpoint key retention, and the paper’s >=200-per-point matrix remain open. “Never” must remain a measured result, not a theorem. |
| C3 revision reaches decision inputs | Partly specified as input-boundary contamination, not downstream semantic freshness ([PAPER §3](plans/PAPER.md#3-claims-and-experiments), [IMPROVEMENTS T0.2](plans/IMPROVEMENTS.md#t02-long-running-consistency-benchmark)) | Revision/retraction and provenance fields exist in [agent.py](../agent/agent.py) and [PROTOCOL §6](../neodymem/PROTOCOL.md#6-persistence-note) | Scripted benchmark and restart mode are described in [bench_consistency.py](../agent/bench_consistency.py) and T0.2 status; no independent audit artifact is recorded here | No | Current mechanism measures the exact assembled memory-id boundary. It does not prove that an LLM ignored stale text, nor cover all cache/summary/control-flow paths. LLM extraction, source-rank conflicts, and scale targets remain open. |
| C4 typed IR at bounded cost | Budget and repair claims are specified in [PAPER §3](plans/PAPER.md#3-claims-and-experiments) | Synthesis/typecheck/repair path: [synthesizer.py](../agent/synthesizer.py) | [test_synthesis.py](../agent/test_synthesis.py) exercises end-to-end tasks; no saved matrix or token/latency report is present | No | “Bounded cost” is unsupported until repair rounds, 20k token cap, model IDs, latency, and comparison baselines are instrumented and replayable. |

## Calculus theorem ledger (T5–T11)

### C1/T1 trust-introduction reconciliation

An audit-clean program and an authenticated host environment are separate
requirements. The closed-term mediation claim permits certified SQL fragment
constructors, reviewed sanitizers, and templates under their declared
contracts. An open program may also receive host-certified tool outputs or
trusted-source values. Such values are additional trust introductions: they
must be named in the environment and covered by the claim's assumptions.
Rejecting generated `trusted` declarations alone does not exclude them.

The parser/checker accepts declarations without authenticating their author.
Therefore, the deployment restriction to host-owned tools, sanitizers,
coercions, templates, and trusted sources is **specified/assumed of the host**,
not statically enforced by this repository. Runtime Pattern checks establish
membership in a checked language; they cannot establish source authority or
the correctness of a sanitizer. See [SR-1 trust boundary](SR1_CONTRACT.md#trust-boundary)
and [THEORY_FIXES L1/L2](THEORY_FIXES.md). Host-registry authentication,
declaration shadowing, and every open-program certification path still need
coverage before C1/T1 can be advertised without these assumptions.

| Theorem | Contract status | Implementation/tests | Proof status and gap |
|---|---|---|---|
| T5 refinement soundness | Conditional target; the SPEC lists unresolved domains and narrowing obligations ([SPEC §6.1](../lambda-rtool/paper/SPEC.md#61-t5-refinement-soundness)) | Refinement operations and QCheck/unit tests in [refine.ml](../lambda-rtool/lib/refine.ml), [test_refine.ml](../lambda-rtool/test/test_refine.ml), [test_narrowing.ml](../lambda-rtool/test/test_narrowing.ml) | Not proved. Need complete semantics/proof for Brand joins, overlapping Pattern intersections, taint/plaintext separation, corrected narrowing, and elaborated partial operations. |
| T6 schema conformance | Specified as a corollary ([SPEC §6.2](../lambda-rtool/paper/SPEC.md#62-t6-schema-conformance--corollary)) | Tool input checks in [typing.ml](../lambda-rtool/lib/typing.ml); OpenAPI checks in [test_openapi.ml](../lambda-rtool/test/test_openapi.ml) | No universal proof or E6 survey artifact. Coverage of every schema/refinement kind at the bridge is incomplete. |
| T7 brand disjointness | Specified only intra-program and modulo audited coercions ([SPEC §6.3](../lambda-rtool/paper/SPEC.md#63-t7-brand-disjointness--intra-program-modulo-audit)) | Nominal brand checks and tests in [test_brand.ml](../lambda-rtool/test/test_brand.ml); audit listing in [test_audit.ml](../lambda-rtool/test/test_audit.ml) | No mechanized proof. JSON boundary brand erasure and correctness of declared coercions remain outside scope. |
| T8 combinator refinement persistence | Explicitly a target/proof obligation ([SPEC §6.4](../lambda-rtool/paper/SPEC.md#64-t8-combinator-refinement-persistence)) | Combinator and refinement tests in [test_combinator_refine.ml](../lambda-rtool/test/test_combinator_refine.ml), [test_narrowing.ml](../lambda-rtool/test/test_narrowing.ml), [test_template.ml](../lambda-rtool/test/test_template.ml) | Not proved for every combinator, callback, partial operation, or alternative support. |
| T9 sanitizer-mediation discipline | Closed-term introduction lemma plus deployment assumptions ([SPEC §6.5](../lambda-rtool/paper/SPEC.md#65-t9-sanitizer-mediation-discipline)) | Audit and sink tests in [test_audit.ml](../lambda-rtool/test/test_audit.ml), [test_sanitizer.ml](../lambda-rtool/test/test_sanitizer.ml), [test_assert_sink.ml](../lambda-rtool/test/test_assert_sink.ml), [test_template.ml](../lambda-rtool/test/test_template.ml) | No proof. It is conditional on trusted environment, sanitizer correctness, declaration review, and open-program audit closure; it excludes implicit flows. |
| T10 refined termination | Conditional on a finite concrete list upper bound ([SPEC §6.6](../lambda-rtool/paper/SPEC.md#66-t10-refined-termination)) | Bounded combinator implementation/tests in [eval.ml](../lambda-rtool/lib/eval.ml), [test_theorems.ml](../lambda-rtool/test/test_theorems.ml) | No proof of callback/effect separation or all list-bound propagation. Lower-bound-only lists do not satisfy this claim. |
| T11 standard type safety | Explicitly target theorem, not established ([SPEC §6.7](../lambda-rtool/paper/SPEC.md#67-t11-standard-type-safety)) | Adversarial accepted/rejected checks in [test_adversarial.ml](../lambda-rtool/test/test_adversarial.ml), bidirectional Result checks in [test_bidirectional.ml](../lambda-rtool/test/test_bidirectional.ml), overflow tests in [test_theorems.ml](../lambda-rtool/test/test_theorems.ml) | Not proved. Erasure, preservation, progress, host-failure, Result consumption, and refinement-boundary elaboration remain proof obligations. |

## Boundary and counterexample coverage inventory

The corrected narrowing examples and take/drop bounds are represented in
[test_narrowing.ml](../lambda-rtool/test/test_narrowing.ml) and the finite
enumeration described in [THEORY_FIXES.md](THEORY_FIXES.md) §1, but the latter
is evidence for the finite model only. The [SR-1 contract](SR1_CONTRACT.md)
and [test_sr1_contract.ml](../lambda-rtool/test/test_sr1_contract.ml) cover
finite examples. The restored [boundary suite](../lambda-rtool/test/test_boundary.ml)
checks accepted and rejected Range, Length and Enum tool outputs, including
a nested range violation. The [Python bridge tests](../agent/test_real_exec.py)
exercise Pattern checks and the executor audit gate. These checks leave open
exhaustive value-boundary coverage across the bridge, multi-brand joins,
trusted-source shadowing, host-certified source introduction, daemon kills
during append/flush/publication/response, prompt handoff races, and stale
summary or control-flow leakage. Draft rules outside SR-1 still need
coverage for negative, infinite and overflowing take/drop bounds and loss
of certification after substring or replace operations.

The September 13 integration adds durable completion, episode lifecycle
acknowledgement and process-kill tests to C2's evidence. It covers four
acknowledged memory/retraction/episode schedules and injected write/publication
failures, not all daemon kill points or endpoint exactly-once behavior. See
[test_api_durability.ml](../neodymem/test/unit/test_api_durability.ml) and the
[commit contract](COMMIT_PROTOCOL.md). The C2 table's earlier open writer and
daemon evidence is therefore partially addressed, with the remaining scope
tracked in PLAN_PROGRESS. The December [Pattern implementation](../lambda-rtool/lib/refine.ml)
preserves overlapping names with `PatAnd`. The SR-1 suite checks the
`IntegerString` and `DecimalString` witness. T5 remains open.

The ledger intentionally leaves unsupported or unproved entries qualified.
Updating a status requires a linked implementation artifact, reproducible
test result, or reviewable proof, with the applicable fragment/version named.
