# memlambda

**An AI agent that typechecks tool calls and can explain why it changed its mind.**

Independent research by Sarthak Shah ([matchcase](https://github.com/matchcase)).

The model writes **λ-RTool** programs. An OCaml checker validates them against
declared tool signatures before execution. **neodymem** records beliefs,
their justifications and retractions using an assumption-based truth
maintenance system (ATMS) and event calculus.

## At a Glance / Verification Summary

| Question | What the offline tests check |
|---|---|
| Can raw input reach a SQL sink? | The checker rejects a direct `String<raw>` → `SQL[Final]` flow. The [SQLite demo](agent/demo_real.py) also runs a host-supplied template with a quoted hostile input. |
| What if a tool returns an invalid value? | Seven [output boundary tests](lambda-rtool/test/test_boundary.ml) exercise Range, Length and Enum checks, including a violation inside a list. |
| What happens after a crash? | The [SIGKILL harness](agent/test_crash_resume.py) checks three kill points on a simulated ledger. An uncertain write is retried with its key or flagged for review if no key is supported. |
| Does a revision change the next decision? | The [scripted benchmark](agent/bench_consistency.py) checks for stale facts in assembled inputs. What a model infers from those inputs remains unverified. |

**Scope.** SQL mediation assumes audit-clean programs, trusted declarations and
correct sanitizers. Host tools run unsandboxed. Universal type soundness,
implicit-flow protection and end-to-end crash guarantees remain unproved.
The [claim ledger](docs/CLAIM_LEDGER.md) separates tests from proof obligations.

In the [offline run on 2026-12-25](docs/PLAN_PROGRESS.md#offline-release-verification-2026-12-25),
**1,113 OCaml tests and 56 pytest cases passed.** Run from the workspace
root after [setup](#quickstart). Local sockets and loopback are required.
No model credentials are needed.

```bash
opam exec -- dune build
opam exec -- dune runtest --force
python3 -m pytest -q
```

---

## Architecture

```
                         ┌──────────────────────────────────────────────┐
                         │                  the LLM (Claude)             │
                         │   emits λ-RTool programs / extracts facts      │
                         └───────▲───────────────────────┬───────────────┘
                                 │  type errors fed back  │  NL text
              ┌──────────────────┴──────────┐            │
              │      synthesizer.py          │            ▼
   task ───►  │  prompt → program → repair   │     ┌──────────────┐
              └──────────────┬───────────────┘     │ extractor.py │ NL → propositions
                             │ λ-RTool source       └──────┬───────┘
                             ▼                              │ remember_proposition
                  ┌────────────────────┐                   ▼
                  │ λ-RTool typechecker │            ┌──────────────────┐
                  │  (main.exe, OCaml)  │            │ neodymem_client  │  JSON-RPC / UNIX
                  │  checks sink types  │            │      .py         │  socket (NDJSON)
                  └─────────┬───────────┘            └────────┬─────────┘
                  well-typed │                                 │
                             ▼                                 ▼
                  ┌────────────────────┐            ┌──────────────────────┐
                  │    executor.py     │            │   neodymem daemon    │
                  │ mock or real tools │            │  ATMS + event calc   │  why / holds_now
                  │ (--mocks / bridge) │            │  beliefs + log       │  recall / retract
                  └────────────────────┘            └──────────────────────┘
                             ▲                                 ▲
                             │                                 │
                             └────────────┬────────────────────┘
                                          │
                              ┌───────────┴────────────┐
                              │       agent.py         │   the loop:
                              │   MemLambdaAgent       │   teach · handle_task
                              │  owns daemon lifecycle │   explain · revise
                              └────────────────────────┘
```

`MemLambdaAgent.handle_task` opens an episode and recalls relevant facts.
It can reuse a validated skill or synthesize a λ-RTool program, feeding
type errors back to the model for repair. After typechecking and audit,
the executor runs mock tools or calls the host over the `--serve-tools`
stdio bridge. The agent records the outcome and closes the episode.

---

## Components

| Layer | What it does | Contract / docs |
|---|---|---|
| **λ-RTool** | Refinement-typed IR (Enum, Range, Length, Pattern, Brand, Taint). The checker rejects ill-typed programs before execution. The Python executor also audits the program. | [`lambda-rtool/README.md`](lambda-rtool/README.md), [`lambda-rtool/skill.md`](lambda-rtool/skill.md) |
| **neodymem** | ATMS + event-calculus memory daemon: justified, persistent, revisable beliefs over a JSON-RPC UNIX socket. | [`neodymem/PROTOCOL.md`](neodymem/PROTOCOL.md) |
| `agent/synthesizer.py` | NL task → λ-RTool program; typecheck via the CLI; repair loop feeds the full type error back to the LLM. | system prompt is `lambda-rtool/skill.md` |
| `agent/executor.py` | Run a well-typed program against mock tools (`run`, `--mocks`) or real host-side Python tools over the stdio bridge (`run_real`, `--serve-tools`). | - |
| `agent/extractor.py` | Neural→symbolic bridge: English → `remember_proposition` payloads with one retry on invalid output. | - |
| `agent/neodymem_client.py` | Typed Python client for the daemon (handshake, recall, why, assume, commit, retract, episodes, …). | mirrors `neodymem/PROTOCOL.md` |
| `agent/llm.py` | Shared LLM gateway (headless `claude -p`). | - |
| `agent/agent.py` | **`MemLambdaAgent`**: owns the daemon lifecycle and ties everything together (`teach`, `handle_task`, `explain`, `revise`). | this file |
| `agent/demo.py` | The three-act showcase (below). | this file |

### The agent verbs

- **`teach(text)`**: extract propositions and commit them to memory.
- **`handle_task(task)`**: the full loop above; returns a `TaskResult` carrying
  the recalled context, every synthesis attempt + error, the final program,
  inferred type, execution result, written memory ids, and the episode id.
  With `tools=...`, the agent checkpoints the program before execution.
  Register writes in `write_tools` so [the intent log](agent/resume.py)
  records each write and its outcome. Key-based recovery requires the
  endpoint to retain and deduplicate the key.
  By default the agent promotes successful programs to [skills](agent/skills.py).
  A recalled skill can skip synthesis if it clears the nomination threshold
  and passes checks for demotion, prelude changes and retracted supporting
  memories.
- **`explain(memory_id)`**: walk the `why()` justification graph and render a
  readable indented derivation chain (pure formatting, no LLM).
- **`revise(text)`**: check for contradictions and record the resolution.
  Source rank takes precedence. By default the newer fact wins a tie.
  With `clarify=True`, a same-rank conflict can become a pending question.
- **`resume_interrupted(tools, write_tools=...)`**: discover open episodes,
  recheck the checkpointed program and replay it. Reads may run again.
  The journal supplies completed write results. For an uncertain write,
  the agent retries with the original key when supported or reports the
  unresolved step.

---

## memd: the CLI

The `memd` CLI (`agent/memd.py`) turns a directory into an agent workspace.

```bash
python3 agent/memd.py -C ~/ws init      # scaffold memd.toml (tools, mutex/functional decls)
python3 agent/memd.py -C ~/ws doctor    # health: binaries, config, prelude typecheck, lint, daemon
python3 agent/memd.py -C ~/ws teach --fact 'readOnly(stagingDb)'   # no LLM
python3 agent/memd.py -C ~/ws ask "is the staging database writable"  # answers from memory, cited
python3 agent/memd.py -C ~/ws revise --fact 'writable(stagingDb)'  # contradiction → retract w/ reason
python3 agent/memd.py -C ~/ws revise --fact '...' --clarify        # same-rank conflict → a QUESTION
python3 agent/memd.py -C ~/ws clarify <id> --adopt                 # (or --keep) answer it, with receipts
python3 agent/memd.py -C ~/ws why <memory-id>                      # the receipts
python3 agent/memd.py -C ~/ws task "record the deploy in the notes"  # may invoke the LLM
python3 agent/memd.py -C ~/ws resume    # attempt recovery of open episodes
python3 agent/memd.py -C ~/ws log       # prompt provenance: what reached which decision
python3 agent/memd.py -C ~/ws standing add "record the heartbeat in the notes" --every 5m
python3 agent/memd.py -C ~/ws run       # supervisor, may invoke the LLM
```

The checker validates tool signatures from `memd.toml` and `doctor` warns
about weak signatures. `ask` can decline to answer when recall finds no
support. `task` can reuse a promoted skill without synthesis.

`memd run` stores standing tasks as beliefs. The supervisor attempts
recovery before starting new work. After `pause_after` consecutive failures,
it pauses the task and records a reason. Use `why` to inspect the reason
and `standing resume` to lift the pause. The `--accel` option speeds up
the supervisor clock for demos. Daemon timestamps stay on wall time.

`python3 agent/memd.py -C . demo --show-rejected` runs five scripted checks.
It shows cited recall, rejection of a raw SQL argument, key reuse after
SIGKILL, retraction with a reason and supervision of a flaky tool. It
leaves the workspace available for inspection. Add `--live` to use a
model for synthesis.

---

## Quickstart

Both OCaml projects share the root `dune-workspace`. On Linux, install
opam, the LMDB development library (`liblmdb-dev` on Ubuntu), `pkg-config`
and Python 3.13 with `venv`. The agent uses the Python standard library.
The offline test runner also needs pytest.

```bash
# One-time setup from the repository root. Skip switch creation if using
# an existing OCaml 5.3 or 5.4 switch.
opam switch create . 5.4.0
eval "$(opam env)"
opam install --deps-only --with-test -y ./lambda-rtool ./neodymem
python3 -m venv .venv
. .venv/bin/activate
python3 -m pip install pytest

# Build and verify offline.
opam exec -- dune build
opam exec -- dune runtest --force
python3 -m pytest -q

# Watch the scripted demo without an LLM.
python3 agent/demo_memd.py --show-rejected
```

The optional live tests (`agent/test_memory_layer.py`,
`agent/test_synthesis.py`) and `agent/demo.py` invoke `claude -p`
with your Claude Code authentication and may incur charges. The
[offline pytest configuration](pytest.ini) excludes these scripts.

The Python layer calls these two binaries.

```
_build/default/neodymem/bin/neodymem.exe        # the memory daemon (init / daemon / …)
_build/default/lambda-rtool/bin/main.exe        # the typechecker / executor CLI
```

---

## The demo: three acts

`python3 agent/demo.py` runs a self-checking narrative and prints a scoreboard.

- **Act 1: Checking a SQL sink.** The checker rejects a hand-written
  program that passes raw input to the sink. The synthesis task asks for a
  sanitizer and `template_sql` with a host-supplied template. Execution
  uses a mock row count. The separate [SQLite demo](agent/demo_real.py)
  checks the database contents after the hostile lookup.
- **Act 2: Memory with receipts.** The agent learns two facts, uses
  recalled context in a task, closes the daemon and reopens the same store.
  It checks recall after that restart and prints a justification chain.
- **Act 3: An agent that changes its mind.** New information contradicts a held
  belief. The agent detects the conflict, retracts the loser with a reason
  (same rank, newer wins), commits the new fact, and `holds_now` / `recall` reflect the
  revision.

---

## Test matrix

| Suite | What it covers | How to run |
|---|---|---|
| OCaml | λ-RTool refinement, audit, runtime and bridge cases, including QCheck properties. neodymem unit tests and invariant falsifiers. | `opam exec -- dune runtest --force` |
| Python: offline | Adapter tests with mock backbones, the finite P8 experiment and [eight standalone integration drivers](agent/test_offline_integration.py), including the crash harness. | `python3 -m pytest -q` |
| Python: memory layer (live LLM) | Daemon client methods, an extractor round-trip, and persistence across a daemon restart. | `python3 agent/test_memory_layer.py` |
| Python: synthesis layer (live LLM) | Three tasks end to end: happy-path multi-tool fetch, the SQL-taint rejection + safe repair, and a refinement-range repair. | `python3 agent/test_synthesis.py` |
| Python: real execution | The `--serve-tools` stdio bridge end to end (no LLM needed): arithmetic, Pattern pass/runtime-reject on bridged values, tool-error propagation. | `python3 agent/test_real_exec.py` |
| Integration: the demo (live LLM) | The three acts above, with per-act assertions; exits 0 only if all pass. | `python3 agent/demo.py` |
| Integration: real SQL | The SQLite lookup checks row counts, rejection of raw input and survival of all four seed rows. | `python3 agent/demo_real.py` |
| Python: crash resume (no LLM) | One baseline and six SIGKILL scenarios. Checks raw calls, effective writes and failure receipts on the simulated ledger. | `python3 agent/test_crash_resume.py` |
| Python: procedural memory (no LLM) | Skill promotion/reuse: repeat + paraphrased tasks handled with zero synthesis calls, persistence across agent death, justified invalidation on a supporting fact's retraction (receipt carried), failure-streak demotion with `why()`-preserved reason, prelude-drift refusal. | `python3 agent/test_skill_reuse.py` |
| Benchmark: consistency over time (no LLM) | Compares scripted answers and assembled inputs against an oracle. Checks for wrong answers and stale inputs across two daemon restarts. | `python3 agent/bench_consistency.py --events 150 --seed 7 --restarts 2` |
| Python: memd CLI (no LLM) | The full verb chain in a scratch workspace: init/doctor (prelude typechecked by the real checker, lint), structured teach, cited ask + structured refusal, mutex revise with receipts, skill-reused `task` executing a real Write under the intent log, provenance log. | `python3 agent/test_memd.py` |
| Python: supervisor / standing tasks (no LLM) | The always-on loop under a 600× accelerated clock: standing tasks committed as durable beliefs, orphaned-episode recovery at start, skill-reused scheduled runs (distinct intent-log keys per occurrence), the 3-consecutive-failures pause policy with a durable receipted pause, resume/rm with receipts, stale-supervisor-lease detection in doctor. | `python3 agent/test_standing.py` |
| Integration: the memd demo (no LLM) | The scripted five-beat demo, each beat asserted against a paper claim: receipts (C3), live injection rejection (C1), key reuse after SIGKILL (C2), retraction with reasons (C3), accelerated unattended supervision with a flaky tool absorbed by policy (thesis). | `python3 agent/demo_memd.py --show-rejected` |

---

## Current limitations (honest)

- **Host authority.** `--serve-tools` forwards calls over stdio. The Python
  audit gate rejects selected escape hatches, including inline trusted
  literals. Neither the checker nor the gate authenticates declaration
  authors or verifies host implementations. Host code retains its process
  permissions.
- **Recovery scope.** The harness tests specific schedules. Real endpoints
  may lose keys, and the [commit protocol](docs/COMMIT_PROTOCOL.md) leaves
  daemon fault points and acknowledgement semantics open.
- **LLM extraction and synthesis.** Schema validation and one extraction
  retry cannot ensure the model chose the right facts or canonical names.
  The repair loop has no demonstrated token or latency bound.
- **Single-process daemon.** One `neodymem` daemon per substrate directory,
  serving connections behind a process-wide mutex. No clustering or
  multi-writer replication.
- **Lexical retrieval.** `recall` uses a deterministic
  feature-hashing lexical embedder (word uni/bigrams + character trigrams,
  TF-weighted, L2-normalized, 256 dims) behind a swappable `Embedder`
  interface. Synonyms with little lexical overlap can be missed.
- **Conflict detection is shallow.** `revise` resolves same-fluent
  opposite-truth contradictions and agent-declared mutually-exclusive predicates
  (e.g. `readOnly` vs `writable`), plus the daemon's hypothetical-commit conflict
  check. It does not infer arbitrary semantic antonyms on its own.
- **Local sidecar index.** The agent keeps a small JSON sidecar
  (`<substrate_dir>.index.json`) mapping memory ids to their source utterance,
  because the wire `why` projection hashes utterances for privacy. Protect
  this file alongside the store. Its text can appear in prompts and `explain` headers.

---

## License

Licensing varies by component. [λ-RTool](lambda-rtool/LICENSE) uses
LGPL-3.0-or-later (see also [COPYING](lambda-rtool/COPYING)).
[neodymem](neodymem/dune-project) declares MIT. The
[adapter scorer](agent/mab_adapter/run_offline.py) comes from
[MemoryAgentBench](https://github.com/HUST-AI-HYZ/MemoryAgentBench)
(`utils/eval_other_utils.py`). See the [third-party MIT notice](THIRD_PARTY_NOTICES.md)
for Yuanzhe Hu’s scorer. There is no repository-wide license grant.
