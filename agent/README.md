# memlambda agent harness

This directory holds the agent's executable modules and its crash-recovery
protocol. The short descriptions below point to the authoritative sources:

- **Crash-resumable execution / intent log / journal:** `agent/resume.py` (module
  docstring describes the `stepIntent` → `stepReached` → external call →
  `stepOutcome` → `stepClosed` protocol, the idempotency key, and the
  divergence guard). Its limits are documented in `docs/CLAIM_LEDGER.md` row
  **C2** (crash/restart and external effects: mocked external ledger only;
  daemon-only kills, durable acknowledgement semantics, endpoint key
  retention, and the >=200-per-point matrix remain open).
- **Episode discovery and the agent loop:** `agent/agent.py`.
- **Consistency benchmark:** `agent/bench_consistency.py`.
- **Tests and kill-hook trials:** `agent/test_crash_resume.py`.

See `docs/CLAIM_LEDGER.md` row C2 before relying on these guarantees.
