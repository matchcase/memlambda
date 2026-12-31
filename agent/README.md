# memlambda Agent Harness

This directory holds the Python agent runtime, workspace CLI (`memd`),
crash-recovery journal, procedural skill reuse, and offline integration tests.
The runtime uses only the Python standard library.

## Quick Offline Demos

After running `opam exec -- dune build` from the repository root, run the
self-checking offline demos directly (no LLM credentials required):

```bash
python3 agent/demo_memd.py --show-rejected   # five-beat workspace demo (see demo_memd.py)
python3 agent/demo_real.py                   # live SQLite taint-mediation demo (see demo_real.py)
```

## Key Entrypoints and Modules

- **Runnable offline demos:** [demo_memd.py](demo_memd.py) (five-beat
  workspace demonstration) and [demo_real.py](demo_real.py) (live SQLite
  taint-mediation check).
- **Agent loop and daemon lifecycle:** [agent.py](agent.py) (`MemLambdaAgent`:
  `teach`, `handle_task`, `explain`, `revise`, `resume_interrupted`).
- **Workspace CLI & supervisor:** [memd.py](memd.py) and
  [supervisor.py](supervisor.py) (standing tasks stored as durable beliefs in
  `neodymem`, accelerated-clock supervision, failure-streak pause policy).
- **Crash-resumable execution (intent log & write barrier):**
  [resume.py](resume.py) implements the `stepIntent` -> `stepReached` ->
  external call -> `stepOutcome` -> `stepClosed` protocol, deterministic
  idempotency keys, and replay divergence guards.
- **Procedural memory / skill reuse:** [skills.py](skills.py) promotes
  verified programs to skills, re-typechecks them on reuse, and invalidates
  them when supporting beliefs are retracted.
- **Synthesis & execution:** [synthesizer.py](synthesizer.py),
  [executor.py](executor.py), [extractor.py](extractor.py),
  [neodymem_client.py](neodymem_client.py), and [llm.py](llm.py).
- **Benchmarks & offline harnesses:**
  [bench_consistency.py](bench_consistency.py),
  [bench_competitors.py](bench_competitors.py),
  [test_crash_resume.py](test_crash_resume.py),
  [test_offline_integration.py](test_offline_integration.py), and
  [mab_adapter/README.md](mab_adapter/README.md).

See [docs/CLAIM_LEDGER.md](../docs/CLAIM_LEDGER.md) for the verified test
scope and open proof obligations before relying on crash-recovery or safety
guarantees.
