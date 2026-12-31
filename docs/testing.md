# Testing Matrix

All offline suites run without LLM credentials or external network access (local Unix domain sockets and loopback are required by the daemon tests).

```bash
opam exec -- dune build
opam exec -- dune runtest --force
python3 -m pytest -q
```

## Offline Suites

| Suite | Coverage | Command |
|---|---|---|
| OCaml (`dune`) | 1,113 tests across 45 suites: 700 λ-RTool tests (refinement lattice QCheck laws, narrowing, audit, runtime, 7 output boundary cases, 7 SR-1 contract cases), 348 neodymem unit tests, and 65 invariant falsifiers. | `opam exec -- dune runtest --force` |
| Python (pytest offline) | 56 tests: 26 MemoryAgentBench adapter mock tests, 22 finite applicability pilot tests, and [8 standalone offline integration drivers](../agent/test_offline_integration.py). | `python3 -m pytest -q` |
| Real execution bridge | `--serve-tools` stdio bridge end-to-end: arithmetic, `Pattern` pass/reject on bridged values, error propagation. | `python3 agent/test_real_exec.py` |
| Real SQLite demo | Live SQLite lookup verifying raw-input rejection, quoted hostile lookup, and survival of all 4 seed rows. | `python3 agent/demo_real.py` |
| Crash resume | 1 baseline + 6 `SIGKILL` scenarios checking raw calls, effective writes, and failure receipts on a simulated ledger. | `python3 agent/test_crash_resume.py` |
| Procedural memory | Skill promotion/reuse with zero synthesis calls, persistence across restart, retraction-triggered invalidation, failure-streak demotion, prelude-drift refusal. | `python3 agent/test_skill_reuse.py` |
| Consistency benchmark | Scripted answers (correct, unknown, wrong) and assembled inputs vs. ground-truth oracle across daemon restarts. | `python3 agent/bench_consistency.py --events 150 --seed 7 --restarts 2` |
| `memd` CLI | Full workspace verb chain: `init`, `doctor`, structured `teach`, cited `ask` + refusal, mutex `revise`, `--clarify` / `clarify`, skill-reused `task`, provenance `log`. | `python3 agent/test_memd.py` |
| Supervisor / standing tasks | 600x accelerated supervisor: durable standing tasks, orphan recovery, per-occurrence intent keys, 3-failure pause policy with receipts, stale lease detection. | `python3 agent/test_standing.py` |
| `memd` scripted demo | Five-beat self-checking demo (add `--live` for LLM synthesis). | `python3 agent/demo_memd.py --show-rejected` |
| CI static gates | Checks that no production OCaml target links `*_testing` libraries and that every emitted audit kind is registered. | `bash neodymem/tool/check_release_link.sh && bash neodymem/tool/check_audit_kinds.sh` |

## Optional Live-LLM Suites

These scripts invoke `claude -p` using your local Claude Code authentication and may incur API charges. They are excluded from default collection by [pytest.ini](../pytest.ini).

| Suite | Coverage | Command |
|---|---|---|
| Memory layer (live LLM) | Daemon client methods, LLM extractor round-trip, persistence across daemon restart. | `python3 agent/test_memory_layer.py` |
| Synthesis layer (live LLM) | Multi-tool fetch, SQL-taint rejection + safe repair, and refinement-range repair. | `python3 agent/test_synthesis.py` |
| Three-act demo (live LLM) | End-to-end three-act showcase with per-act assertions. | `python3 agent/demo.py` |

See [CLAIM_LEDGER.md](CLAIM_LEDGER.md) for the exact scope of each test and the proof obligations that remain open.
