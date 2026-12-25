# memlambda: Review Recommendations

This document captures the findings and recommendations from a code review of
the `memlambda` project (the lambda-rtool typechecker, the neodymem memory
daemon, and the Python agent layer). It reflects the state of the repository at
the time of review and is organized by priority.

## Resolution status (2026-07-07)

All ten recommendations were validated against the code and addressed:

| # | Recommendation | Resolution |
|---|---|---|
| 1 | llm.py error surfacing | `claude_call` parses stdout JSON first (incl. the newer CLI's event-array shape) and reports the envelope's error text |
| 2 | Pin synthesis model | `MEMLAMBDA_SYNTH_MODEL` env var, default `claude-opus-4-8` |
| 3 | Writer.submit rejections | Durable writes submit before mutating; rejections surface as `Backpressure_*` errors; `test_backpressure.ml` exercises all four rejected paths |
| 4 | run_real timeout | Wall-clock timeout (default 120 s) with graceful child teardown; hanging-tool and silent-CLI tests added |
| 5 | CI integration tests | ocaml job runs `test_real_exec.py` + `demo_real.py` after `dune runtest` |
| 6 | Parser conflicts | Useless precedences dropped; both shift-preferences made explicit via `%prec` anchors (0 s/r left); the one inherent reduce/reduce (unary minus vs subtraction under juxtaposition application) documented with its ordering invariant and pinned by a "parser disambiguation" test group |
| 7 | SQL template dedup | Shared `Sql_template` module consumed by `Typing` and `Eval`; `test_sql_template.ml` drives every slot kind through both paths |
| 8 | Docs/spec drift | README toolchain line, SPEC.md refinement-composition note, and stale api.ml milestone comments all reconciled |
| 9 | Replay corruption | Undecodable `L_api_remember` records now fail the open with `Index_corrupt` unless `NEODYMEM_REPLAY_SKIP_CORRUPT=1`; tested both ways |
| 10 | Daemon bounds | `--max-connections` (default 64, JSON-RPC refusal) + `--idle-timeout-s` (default 300, SO_RCVTIMEO); the agent passes `--idle-timeout-s 0` for the private daemon it owns |

An independent model review of the Python layer contributed further fixes:
neodymem_client hardening (handshake leak, non-dict error crash, request
read timeout, poisoned-connection close), synthesizer CLI exit-code check,
and agent.py robustness (guarded `assume` result, truncated outcome
utterances, loud sidecar-index load warnings).

## Verification performed

The following were run during the review:

- `dune build`: passed (with parser conflict warnings in lambda-rtool).
- `dune runtest`: passed outside the sandbox (socket/loopback-binding tests
  require `bind`, which is denied inside a restricted sandbox).
- `python3 -m compileall -q agent`: passed.
- All `lambda-rtool/examples/*.ltool` files typecheck.
- `python3 agent/test_real_exec.py`: passed (no LLM needed).
- `python3 agent/demo_real.py`: passed (live SQLite SQL-injection demo).
- `python3 agent/test_memory_layer.py`: passed outside the sandbox.
- `python3 agent/test_synthesis.py`: failed, because the Claude CLI returned a
  model-unavailable error that the agent layer surfaced only as
  `claude exited 1:` (see High-priority findings 1 and 2).

Note: several issues described in the bundled `FIXES.md` appear to have already
been addressed in the current checkout (range division soundness, overflow /
eval agreement, Pattern runtime boundary checks, writer-thread persistence,
CSPRNG snapshot key, per-connection daemon threading, per-instance ANN index).

## High priority

1. **Surface Claude CLI errors in `agent/llm.py`.**
   `claude_call` raises on a nonzero return code before parsing stdout, but the
   Claude CLI emits a JSON envelope on stdout with `is_error: true` and an empty
   stderr. The result is an opaque `claude exited 1:` message. Parse stdout JSON
   first (even on nonzero exit) and include `envelope["result"]`; fall back to
   stderr only when stdout is not parseable.

2. **Pin or configure the synthesis model.**
   `agent/synthesizer.py:synthesize()` uses `model=None`, so synthesis depends on
   the user's default Claude CLI model. When that default is unavailable, every
   synthesis task fails. Pin a known-supported model (as the extractor already
   does), support a `MEMLAMBDA_SYNTH_MODEL` env var, or fail with a clear
   diagnostic.

3. **Do not ignore `Writer.submit` results on durable writes.**
   In `neodymem/lib/api/api.ml` (`remember_proposition`, `drop_and_persist_retract`)
   and `neodymem/lib/procedural/episode.ml`, the `Writer.submit` result is
   discarded. Under queue pressure it can return `Rejected_full` /
   `Rejected_byte_budget` while the API still reports success and mutates
   in-memory state, breaking the persistence guarantee. Treat non-`Submitted`
   as an error (ideally before mutating in-memory state) and add a test with a
   small writer-queue cap.

4. **Add an execution timeout to `executor.run_real()`.**
   `run()` uses `subprocess.run(..., timeout=120)`, but `run_real()` reads the
   child's stdout in a loop and calls `proc.wait()` with no timeout. A stuck CLI,
   blocked host callback, or protocol deadlock hangs forever. Add a wall-clock
   timeout, terminate the owned child gracefully on expiry, and add tests for a
   hanging host tool and a CLI that never emits a final result.

5. **Run the no-LLM Python integration tests in CI.**
   `.github/workflows/ci.yml` only does `compileall` + an import check for the
   Python layer. Add a job (after `dune build`) that runs `agent/test_real_exec.py`
   and `agent/demo_real.py`, both of which need no LLM and passed locally. Keep
   the live-Claude tests (`test_synthesis.py`, `demo.py`) manual/optional.

## Medium priority

6. **Resolve or document lambda-rtool parser conflicts.**
   `dune build` reports shift/reduce and many reduce/reduce conflicts that are
   "arbitrarily resolved." For a language meant as an LLM synthesis target, pin
   the expected conflict count in CI, add parser tests around the ambiguous
   constructs, and document any intentional conflicts.

7. **De-duplicate SQL template parsing.**
   `parse_sql_template` is duplicated in `lambda-rtool/lib/typing.ml` and
   `lambda-rtool/lib/eval.ml` with "must stay in sync" comments. Extract a shared
   `Sql_template` module and add a test exercising both the typing and eval paths
   for every slot kind.

8. **Reconcile docs/spec drift.**
   - Root README recommends OCaml 5.4.1 while CI uses 5.3; align them.
   - `neodymem/SPEC.md` describes multiple refinements composing on one base
     type, but `lambda-rtool/README.md` states each `<...>` carries exactly one
     refinement (no comma conjunction). Mark the obsolete design text.
   - Some `neodymem/lib/api/api.ml` comments describe earlier milestones where
     methods were "absent" though they are now implemented.
   Treat the root README as user-facing truth and add a short "implementation vs
   original design spec" note.

9. **Make replay corruption policy explicit.**
   In `neodymem/lib/api/api.ml`, a `Log.L_api_remember` frame whose inner
   `Remember_log.of_bytes` decode fails is silently skipped (`| Error _ -> ()`),
   which can silently lose memories. Emit a loud audit/error, and prefer failing
   replay unless an explicit recovery mode is requested.

10. **Bound daemon connection handling.**
    `neodymem/bin/neodymem.ml` spawns one thread per accepted connection with no
    cap or backpressure. Add a max-connection / thread-pool limit and an idle
    timeout, plus tests for concurrent and slow clients.

## Security notes

The type system is a strong value-shape / sink safety boundary, not a full
sandbox:

- Protected: raw input cannot flow directly into a SQL final sink; brand
  mix-ups, out-of-range values, and Pattern-violating tool outputs are rejected
  (statically or at the runtime boundary).
- Not protected: host tools run with host authority; sanitizer correctness is
  assumed, not proven; prompt injection can still steer which well-typed program
  is synthesized; real execution is not sandboxed.

## Strengths (keep)

- The lambda-rtool taint/sink safety story works end to end (verified via
  `demo_real.py`): the naive raw->sink program is statically rejected and the
  safe template path runs against real SQLite.
- Substantial OCaml test coverage (typing, refinement arithmetic, taint,
  templates, OpenAPI translation, bridge codec, ATMS/EC/retrieval/hypothetical
  invariants) that passes after dependencies are installed.
- neodymem persistence/replay is wired and verified across a daemon restart by
  `test_memory_layer.py`.
- The root README is candid about current limitations.

## Suggested order of work

1. Fix `agent/llm.py` error handling (1).
2. Pin/configure the synthesis model (2).
3. Handle `Writer.submit` rejection in neodymem write paths (3).
4. Add a `run_real()` timeout + tests (4).
5. Extend CI with the no-LLM Python integration tests (5).
6. Address the medium-priority cleanups (6-10) as follow-ups.
