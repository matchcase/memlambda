# PLAN implementation status

## Offline release verification (2026-12-25)

The code at `fe9f5e2` passed the following checks on Linux with
OCaml 5.4.0, Dune 3.21.0, Python 3.13.12 and pytest 9.2.0. Both Dune
projects share the root workspace. After [setup](../README.md#quickstart),
run these commands from the repository root with the local build queue.

```bash
buildq -- opam exec -- dune build
buildq -- opam exec -- dune runtest --force
buildq -- .venv/bin/python3 -m pytest -q
```

| Test group | Passed |
|---|---:|
| λ-RTool, including 7 output boundary cases and 7 SR-1 cases | 700 in 26 suites |
| neodymem unit tests | 348 in 18 suites |
| neodymem falsifiers | 65 in 1 suite |
| **OCaml total** | **1,113 in 45 suites** |
| MemoryAgentBench adapter with mock model responses | 26 |
| P8 finite experiment | 22 |
| [Offline integration drivers](../agent/test_offline_integration.py) | 8 |
| **pytest total** | **56** |

The release-link and audit-kind checks also passed. Each integration
script counts once, including the [crash harness](../agent/test_crash_resume.py)
with its baseline and six SIGKILL scenarios. The scripted consistency run
used 150 events, seed 7 and two daemon restarts. It recorded zero wrong
answers and zero contaminated inputs over 44 queries.

The first OCaml run lacked permission for local sockets. The rerun with
Unix and loopback sockets passed. The Python run exposed an inline trusted
literal in the SQLite demo. Moving its fixed template to a host tool
allowed the demo to pass with the executor audit gate enabled.
No live model evaluation ran. See the [claim ledger](CLAIM_LEDGER.md)
for open proof and deployment obligations.

## Historical implementation snapshot (2026-09-13)

Implementation is in progress. This bounded delivery does not satisfy every acceptance criterion in [PLAN.md](../PLAN.md). The final source review found unresolved publication and lifecycle defects despite passing tests.

| Package | Implemented or recorded | Remaining work |
|---|---|---|
| P0 | [Claim ledger](CLAIM_LEDGER.md), C1/T1 trust assumptions, qualified documentation, [validation artifact](validation/2026-09-13/README.md) | Complete boundary inventory and evidence for broader deployment claims. |
| P1 | Writer completion tickets; durable memory/retraction/episode waits; API publication gate and uncertain-handle fencing; distinct storage errors; partial-open resource cleanup; crash/fault/concurrency tests | Review findings below; client request identities, status/revision receipts, migration, safe retry protocol, complete kill-point matrix. See [commit contract](COMMIT_PROTOCOL.md). |
| P2 | Seeds and registered justifications; automatic late-seed propagation; replacement/removal/export/import; grounded cycles and alternative support; candidate/round limits; 15 tests | Cold-index failure atomicity, deterministic scheduling, durable justification records/replay, defaults, independent finite reference model, total-work bounds and continuation. Export/import transfers an in-memory registry, not a durable checkpoint. |
| P3 | Additive `query_truth` EC/API/wire outcomes; context visibility before candidate budget; active consistency excludes revoked focus IDs | Revision certificates, client helpers, bounded total scan work, prompt/cache handoff validation, temporal policy and control-flow provenance. |
| P4 | [SR-1 contract](SR1_CONTRACT.md), operation table, six finite conformance/characterization tests | Known Pattern defects, authenticated host registry, complete boundary coverage, core semantics and proofs. |
| P5–P7 | Existing baseline capabilities and plan; shared P1/P3 groundwork | No new completion claim for external effects, retention, reuse certificates or evaluation/scale matrix. |
| P8 | [Finite pilot](../research/p8_applicability/README.md), metadata-driven semantics, guard-only scoring, shared execution budgets, semantic partitions, 22 tests and saved result | Larger domain, measured generation cost, stronger baselines, uncertainty estimates and extraction/dependency ablations. No production promotion claim. |

## September verification

On 2026-09-13, with OCaml 5.4.0, Dune 3.21.0 and Python 3.14.7:

- `opam exec -- dune runtest --force lambda-rtool/test neodymem/test/unit`: **1,019 tests in 42 suites passed**, including 11 API durability, five writer completion, 15 ATMS propagation and six SR-1 cases. The first sandboxed run failed seven Unix-socket cases with `EPERM`; the final run with local socket access passed.
- `opam exec -- dune exec neodymem/test/falsifier/falsifier_main.exe -- test 'i_atms.*'`: **11 ATMS groups passed**. Other groups were skipped. An initial uppercase filter matched no groups and was corrected.
- `python3 -m unittest discover -s research/p8_applicability -v`: **22 tests passed**.
- Regenerated default P8 output is byte-identical to [last_run.json](../research/p8_applicability/last_run.json). Every strategy uses 30 execution calls and excludes the observed wrong-entity candidate. Held-out matches: 0/4 for the narrow-guard surrogate, 2/4 for similarity/length, 4/4 for both breadth selectors. This is one hand-authored finite model.

[Saved logs and the test-input manifest](validation/2026-09-13/README.md) identify the tested tree. The earlier wire-fixture compile error and Episode API opt-in/error mapping are repaired. Pre-existing agent/evaluator edits remain in the working tree; the deleted boundary test was not restored. No paid model evaluation or complete external-effect benchmark is included.

## Final review findings

Repair these before accepting the affected P1/P2 contracts:

1. **ATMS cold publication is not transactional.** `recompute_justifications` publishes labels before reconciling the cold reverse index. A backend `put`/`delete` exception can restore the registry without restoring labels/index. Stage publication atomically or explicitly fence the engine when rollback is unavailable. Successful cold-tier and cap-rejection tests do not exercise this failure.
2. **Bounded propagation needs deterministic scheduling.** `Hashtbl.iter` order can affect intermediate products and round counts. Sort rules by stable identity and test insertion-order permutations. A round bound is not a total-work bound. Replace delimiter-based `derive_key` with an unambiguous encoding for arbitrary rule/premise strings.
3. **Writer shutdown/failure bookkeeping is incomplete.** Failure drains tickets but leaves queued-byte accounting stale; legacy `submit` accepts after stop/failure. Concurrent `stop` calls can see the thread cleared before its join finishes. Reject closed submissions, settle/account for every waiter, and synchronize shutdown completion.
4. **Snapshot lifetime is unenforced.** A snapshot may escape its callback. `entities_of_concept` can then use an expired LMDB transaction and lacks the other helpers' gate/recovery check. Enforce callback lifetime and test every helper after callback exit and fencing.
5. **Episode publication failure mapping is incomplete.** Writer failures are mapped correctly; post-flush tracker publication exceptions are not consistently mapped to an indeterminate result that fences the API. Add deterministic tracker faults. Strengthen queued-waiter and concurrent-reader tests: a sleep alone does not establish that a reader reached the gate.

These are source-review findings, not failures covered by the passing corpus. P1/P2 remain incomplete.

## Coding-agent & Step-0 recovery status (Updated 2026-12-02)

The five Sep 13 final-review findings above were implemented and committed on
`master` (`281ea70`) alongside the Step-0 restoration of the 6 accidentally
reverted July 13 commits (including `lambda-rtool/test/test_boundary.ml` [7
tests], `BoundaryViolation`, `audit_gate`, and `bench_consistency.py`). The
[2026-09-13 validation artifact](validation/2026-09-13/README.md) is retained
as a **historical pre-recovery snapshot** (its manifest hashes predate the
Step-0 restoration).

On 2026-12-02, full post-recovery suites passed on `master`:
- `opam exec -- dune runtest --force` (all λ-RTool suites incl. `test_boundary` and `test_sr1_contract`, all `neodymem` unit suites incl. 16 API durability / writer completion / ATMS propagation tests, and all 65 falsifiers).
- `python3 -m unittest discover -s research/p8_applicability -v` (22/22).
- `agent/mab_adapter/test_{backbone,extract,store,offline,handler}.py`, `agent/test_real_exec.py`, `agent/test_memd.py`, and `agent/test_crash_resume.py`.

## Open audit findings (2026-12-02 → Resolved 2026-12-04)

An independent post-commit read-only audit (`opencode-go/kimi-k3.1-pro`)
verified zero secrets/NDA leakage and confirmed all 6 July 13 restorations are
intact. Immediate runtime/adapter fixes (`eval.ml` 63-bit `checked_mul`
overflow guard + `2^32 * 2^32` test, `api.ml` gated `bucket_sweep_stale`,
`atms.ml` premise deduplication before registration, and MAB post-canonical
parse validation + recovery miss logging) landed in `1a2f480`.

On 2026-12-04, all five remaining audit items were resolved and verified on
`master`:

1. **SR-1 `PatAnd` sound pattern-intersection lattice (`lambda-rtool/lib/refine.ml`, `test_sr1_contract.ml`, `test_refine.ml`):** overlapping patterns (`IntegerString` ∩ `DecimalString`) now meet to canonical `PatAnd` rather than collapsing unsoundly to `PatBot`; only provably disjoint pairs (via regex alphabet/length witnesses, e.g. `UUID` ∩ `Email`) collapse to `PatBot`. All 500× QCheck lattice laws pass with overlapping patterns included.
2. **`SPEC.md` consistency repairs & `test_narrowing.ml`:** arbitrary string ops return `raw` (never preserving `SQL[Final]`), open finite endpoints removed from surface grammar, `Result<A, E>` inhabitation fixed (`A` or `E` inhabited), unrepresentable complements fall back to `φ`, combinator output refinements and `N × m` effect-cost bounds stated accurately, `plaintext` example fixed, and `test_narrowing.ml` comment & overflow-lifting case fixed.
3. **`neodymem` same-thread snapshot isolation (`api.ml`, `test_api_durability.ml`):** `active_snapshots` depth guard (`with_live_mut`) rejects all mutating API calls (and `close`) while a same-thread `Snapshot.with_snapshot` is active, keeping live ANN/EC/ATMS state isolated from snapshots.
4. **Deferred ATMS retraction world demotion & production drain lifecycle (`atms.ml`, `atms_drain_worker.ml`, `api.ml`):** deferred retraction now demotes affected hypothetical worlds immediately (matching synchronous semantics for `Ec.query_now`), and `Api.create`/`close` owns a production `Atms_drain_worker` coordinated under `Api_gate.with_lock` with deadlock-free shutdown join.
5. **Open-episode replay persistence (`log.ml`, `writer.ml`, `store.ml`, `procedural.ml`, `episode.ml`, `api.ml`):** additive backward-compatible `L_episode_begin_v2` and `L_episode_attach_event` log records preserve exact `started` (`ns` + `seq`), serialized `mop_inst` bindings (without `Marshal`), and attached `events` across reopen, while retaining full legacy `L_episode_begin` replay support.
