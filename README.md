# memlambda

**memlambda typechecks generated tool programs before execution and tracks belief justifications so retracting a premise invalidates dependent cached skills.**

Independent research by Sarthak Shah ([matchcase](https://github.com/matchcase)).

Agents fail in two coupled ways: untrusted data reaches a sensitive tool sink, or a stale belief drives a bad decision. **memlambda** addresses both structurally by pairing two OCaml substrates under a Python agent harness:

- **λ-RTool**: a refinement-typed intermediate representation (IR) for programmatic tool calling. The model synthesizes a λ-RTool program that an OCaml typechecker validates against declared tool signatures, refinement kinds, and taint rules before execution.
- **neodymem**: a persistent neuro-symbolic memory daemon combining an assumption-based truth maintenance system (ATMS) with an Event Calculus timeline. Every belief carries an inspectable justification graph (`why`), contradictions retract with recorded reasons, and mutating writes persist across restarts.

### Concrete Example: Belief Revision Invalidates a Cached Skill

Suppose the workspace holds `writable(stagingDb)` (from an earlier `teach --fact 'writable(stagingDb)'`) and promotes a verified λ-RTool maintenance skill whose support cites that belief. Later, an operator runs `revise --fact 'readOnly(stagingDb)'`:

1. `neodymem` detects the declared `readOnly` / `writable` mutex conflict and retracts `writable(stagingDb)` with a recorded reason instead of keeping both assertions live.
2. On the next task, `agent/skills.py` checks the cached skill's live support, sees its premise was retracted, and refuses to replay the stale skill.
3. Running `why "$MEMORY_ID"` prints the derivation and retraction receipt verbatim, while `λ-RTool` statically blocks any untrusted `String<raw>` argument from reaching a declared `SQL[Final]` sink without passing through a host-declared sanitizer and `template_sql`.

## Quickstart

Both OCaml components share the root `dune-workspace`. On Linux, install `opam`, `liblmdb-dev`, `pkg-config`, and Python 3.10+ (CI tests OCaml 5.3 with Python 3.13 for integration tests and Python 3.10 for the stdlib runtime check). The agent runtime uses only the Python standard library; offline test collection requires `pytest`.

```bash
# One-time setup from the repository root
# (Skip switch creation if you already have an OCaml 5.3 or 5.4 switch.)
opam switch create . 5.4.0
eval "$(opam env)"
opam install --deps-only --with-test -y ./lambda-rtool ./neodymem
python3 -m venv .venv
. .venv/bin/activate
python3 -m pip install pytest

# Build both OCaml binaries
opam exec -- dune build

# Run the five-beat offline demo first (no LLM credentials required; prints a live typechecker rejection)
python3 agent/demo_memd.py --show-rejected

# Run the full offline verification suite
opam exec -- dune runtest --force
python3 -m pytest -q
```

Local Unix domain sockets and loopback access are required by the daemon tests. The build produces two OCaml binaries invoked by the Python harness:

```text
_build/default/neodymem/bin/neodymem.exe        # memory daemon (init / daemon / ...)
_build/default/lambda-rtool/bin/main.exe        # typechecker / executor / auditor CLI
```

Optional live-LLM tests (`agent/test_memory_layer.py`, `agent/test_synthesis.py`) and `agent/demo.py` invoke `claude -p` using your local Claude Code authentication and may incur API charges. They are excluded by [pytest.ini](pytest.ini).

## Verification Summary & Scope

The offline suite exercises **1,113 OCaml tests across 45 suites** (700 λ-RTool tests including 7 output boundary cases and 7 SR-1 contract cases; 348 neodymem unit tests; 65 invariant falsifiers) and **56 pytest cases** (26 MemoryAgentBench adapter mock tests, 22 finite applicability tests, and 8 standalone offline integration drivers). See [docs/testing.md](docs/testing.md) for the complete command-by-command test matrix.

| Property | What the offline suite checks |
|---|---|
| Untrusted input to a SQL sink | The checker statically rejects a direct `String<raw>` -> `SQL[Final]` flow. The [SQLite demo](agent/demo_real.py) executes a host-supplied template against quoted hostile input and verifies all seed rows survive. |
| Invalid tool return values | Seven [output boundary tests](lambda-rtool/test/test_boundary.ml) check `Range`, `Length`, and `Enum` violations at tool boundaries, including nested list elements; bridge tests check `Pattern` enforcement. |
| Process crash during external writes | The [SIGKILL harness](agent/test_crash_resume.py) kills the agent at three write-barrier points against a simulated ledger, retrying with the deterministic idempotency key when supported or reporting the unresolved step with a receipt. |
| Belief revision reaching later decisions | The [consistency benchmark](agent/bench_consistency.py) tracks correct answers, unanswered (`unknown`) queries, wrong answers, and stale facts in assembled decision inputs across daemon restarts (150 events, seed 7, 2 restarts: 0 wrong answers, 0 stale inputs across 44 queries). |

**Scope discipline.** SQL mediation assumes audit-clean programs, trusted host declarations, and correct host sanitizers. Host tools execute unsandboxed with process privileges. Universal type soundness, implicit-flow non-interference, and full crash/recovery proofs remain open obligations. See the [Claim and Conformance Ledger](docs/CLAIM_LEDGER.md) for the exact separation between implemented tests and open proof obligations.

## Architecture

```text
                         ┌──────────────────────────────────────────────┐
                         │             the LLM (Claude CLI)             │
                         │   emits λ-RTool programs / extracts facts    │
                         └───────▲───────────────────────┬──────────────┘
                                 │  type errors fed back │  NL text
              ┌──────────────────┴──────────┐            │
              │      synthesizer.py         │            ▼
   task ───►  │  prompt → program → repair  │     ┌──────────────┐
              └──────────────┬──────────────┘     │ extractor.py │ NL → propositions
                             │ λ-RTool source     └──────┬───────┘
                             ▼                           │ remember_proposition
                  ┌────────────────────┐                 ▼
                  │ λ-RTool typechecker│          ┌──────────────────┐
                  │  (main.exe, OCaml) │          │ neodymem_client  │ JSON-RPC / Unix
                  │  checks sink types │          │      .py         │ socket (NDJSON)
                  └─────────┬──────────┘          └────────┬─────────┘
                  well-typed│                              │
                            ▼                              ▼
                  ┌────────────────────┐          ┌──────────────────────┐
                  │    executor.py     │          │   neodymem daemon    │
                  │ mock or real tools │          │  ATMS + event calc   │ why / holds_now
                  │ (--mocks / bridge) │          │  beliefs + log       │ recall / retract
                  └────────────────────┘          └──────────────────────┘
                            ▲                              ▲
                            │                              │
                            └────────────┬─────────────────┘
                                         │
                             ┌───────────┴────────────┐
                             │       agent.py         │  the loop:
                             │   MemLambdaAgent       │  teach · handle_task
                             │  owns daemon lifecycle │  explain · revise
                             └────────────────────────┘
```

`MemLambdaAgent.handle_task` opens an episode in `neodymem` and recalls relevant justified facts. It either reuses a validated skill (skipping synthesis) or synthesizes a λ-RTool program, feeding full compiler errors back to the model for repair. After static typechecking and the Python audit gate, `executor.py` runs mock tools or calls real host-side Python tools over the `--serve-tools` stdio bridge, records the outcome, and closes the episode.

## Components

| Layer | Role | Documentation |
|---|---|---|
| **λ-RTool** | Refinement-typed IR (`Enum`, `Range`, `Length`, `Pattern`, `Brand`, `Taint`). Rejects ill-typed programs statically; validates runtime boundaries. | [lambda-rtool/README.md](lambda-rtool/README.md), [lambda-rtool/skill.md](lambda-rtool/skill.md), [SR1_CONTRACT.md](docs/SR1_CONTRACT.md) |
| **neodymem** | ATMS + Event Calculus memory daemon: justified, persistent, revisable beliefs over JSON-RPC NDJSON. | [neodymem/PROTOCOL.md](neodymem/PROTOCOL.md), [neodymem/NEODYMEM.md](neodymem/NEODYMEM.md) |
| `agent/synthesizer.py` | Natural-language task -> λ-RTool program, typechecked via `main.exe` with compiler-error repair feedback. | System prompt: [lambda-rtool/skill.md](lambda-rtool/skill.md) |
| `agent/executor.py` | Executes well-typed, audit-clean programs against mocks (`--mocks`) or live Python host tools (`--serve-tools`). | [agent/README.md](agent/README.md) |
| `agent/extractor.py` | Neural-to-symbolic bridge: English text -> `remember_proposition` payloads with schema retry. | [neodymem/PROTOCOL.md](neodymem/PROTOCOL.md) |
| `agent/neodymem_client.py` | Typed Python stdlib client for the daemon (`hello`, `recall`, `why`, `assume`, `commit`, `retract`, episodes, ...). | Mirrors [neodymem/PROTOCOL.md](neodymem/PROTOCOL.md) |
| `agent/resume.py` | Write-barrier intent journal (`stepIntent` -> `stepReached` -> call -> `stepOutcome` -> `stepClosed`) for crash recovery. | [agent/README.md](agent/README.md) |
| `agent/skills.py` | Procedural memory: promotes verified programs to reusable skills, re-typechecks against the current prelude, and invalidates on retracted support. | [agent/skills.py](agent/skills.py) |
| `agent/llm.py` | Shared LLM gateway (headless `claude -p`). | [agent/llm.py](agent/llm.py) |
| `agent/agent.py` | `MemLambdaAgent`: owns daemon lifecycle and exposes `teach`, `handle_task`, `explain`, `revise`, and `resume_interrupted`. | [agent/README.md](agent/README.md) |

### Core Agent Verbs

- **`teach(text)`**: extract structured propositions and commit them to `neodymem`.
- **`handle_task(task)`**: run the full recall -> skill-reuse or synthesize/repair -> audit -> execute -> record loop, returning a `TaskResult` with recalled context, synthesis attempts, final program, inferred type, execution output, written memory IDs, and episode ID. With `tools=...` and `write_tools=...`, [resume.py](agent/resume.py) checkpoints programs and write steps before execution. Successful programs are promoted by default via [skills.py](agent/skills.py) and can skip synthesis on future tasks if they clear the nomination threshold and pass demotion, prelude-drift, and live-support checks.
- **`explain(memory_id)`**: walk the `why()` justification graph and render an indented derivation chain (deterministic formatting, no LLM).
- **`revise(text)`**: detect contradictions against active beliefs and record the resolution. Source rank takes precedence; by default, the newer fact wins a tie. With `clarify=True`, a same-rank conflict becomes a durable pending question.
- **`resume_interrupted(tools, write_tools=...)`**: discover open episodes after a crash, re-typecheck the checkpointed program, and replay it. Completed writes are served from the verified journal; uncertain writes are retried with their deterministic idempotency key when supported, or reported with a receipt.

## `memd`: Workspace CLI

`agent/memd.py` turns any directory into a persistent, auditable agent workspace.

### Offline Operations (No LLM Credentials Required)

```bash
# Scaffold memd.toml (tools plus mutex/functional declarations) and verify binaries
python3 agent/memd.py -C ~/ws init
python3 agent/memd.py -C ~/ws doctor

# Teach a structured fact and capture its memory ID
MEMORY_ID=$(python3 agent/memd.py -C ~/ws teach --fact 'readOnly(stagingDb)' --json \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["added"][0]["memory_id"])')

# Query cited memory, then revise with a contradicting mutex fact (newer fact wins by default)
python3 agent/memd.py -C ~/ws ask "is the staging database writable"
python3 agent/memd.py -C ~/ws revise --fact 'writable(stagingDb)'

# Same-rank contradiction with --clarify records a durable pending question (exits 4)
python3 agent/memd.py -C ~/ws revise --fact 'readOnly(stagingDb)' --clarify || true
QUESTION_ID=$(python3 agent/memd.py -C ~/ws clarify --json \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["pending"][0]["id"])')

# Resolve the pending question (--adopt retracts incumbent; --keep retains it) and inspect receipts
python3 agent/memd.py -C ~/ws clarify "$QUESTION_ID" --adopt
python3 agent/memd.py -C ~/ws why "$MEMORY_ID"

# Recover interrupted episodes and inspect prompt provenance
python3 agent/memd.py -C ~/ws resume
python3 agent/memd.py -C ~/ws log
```

### Model-Backed Tasks and Supervision (Requires `claude -p` Auth)

```bash
python3 agent/memd.py -C ~/ws task "record the deploy in the notes"
python3 agent/memd.py -C ~/ws standing add "record the heartbeat in the notes" --every 5m
python3 agent/memd.py -C ~/ws run
```

`doctor` typechecks the generated tool prelude and warns on weak signatures. `ask` declines to answer when recall finds no justified support. `memd run` stores standing tasks and schedules as beliefs in `neodymem`, recovers interrupted episodes before starting new work, and pauses any task after `pause_after` consecutive failures with a durable reason inspectable via `why` (lift with `standing resume`). Pass `--accel` to accelerate the supervisor clock in demos while keeping daemon timestamps on wall time.

`python3 agent/memd.py -C . demo --show-rejected` runs five self-asserting beats offline: cited recall, static rejection of a raw SQL sink argument, deterministic key reuse after `SIGKILL`, contradiction retraction with receipts, and accelerated supervision absorbing a flaky tool by policy. Add `--live` to run the synthesis beats against a live model.

## Live Three-Act Showcase

`python3 agent/demo.py` runs an end-to-end live-LLM narrative with assertions per act:

- **Act 1 (SQL sink mediation):** rejects a hand-written program passing `String<raw>` directly into a SQL sink, then synthesizes and runs a mediated program using a sanitizer and `template_sql` against mock tools. (See [agent/demo_real.py](agent/demo_real.py) for the offline SQLite version verifying live database rows.)
- **Act 2 (Memory with receipts):** teaches facts, uses recalled context in a task, closes and restarts the daemon against the same store, verifies post-restart recall, and prints the `why()` derivation chain.
- **Act 3 (Belief revision):** introduces contradicting information, detects the conflict, retracts the superseded belief with a recorded reason, commits the update, and verifies `holds_now` and `recall`.

## Documentation

- [Claim and Conformance Ledger](docs/CLAIM_LEDGER.md): maps claims and theorems to implemented code, executed tests, and open proof obligations.
- [Testing Matrix](docs/testing.md): full breakdown of offline and live-LLM suites and standalone commands.
- [SR-1 Calculus Contract](docs/SR1_CONTRACT.md): implemented single-refinement fragment, operation/failure table, and trust boundary.
- [λ-RTool README](lambda-rtool/README.md) · [Synthesis Skill Prompt](lambda-rtool/skill.md) · [Full Calculus Specification](lambda-rtool/paper/SPEC.md)
- [neodymem Wire Protocol](neodymem/PROTOCOL.md) · [neodymem Architecture & Status](neodymem/NEODYMEM.md) · [Joint Design Overview](neodymem/SPEC.md)
- [Evaluation Strategy](BENCH.md) · [MemoryAgentBench Adapter](agent/mab_adapter/README.md) · [P8 Applicability Pilot](research/p8_applicability/README.md)

## Current Limitations

- **Host authority.** `--serve-tools` forwards calls over stdio. The Python audit gate rejects selected escape hatches (including inline `trusted` literals, `dangerously_assert_sink`, and brand-to-brand coercions), but neither the typechecker nor the gate authenticates declaration authors or sandboxes host tool code.
- **Recovery scope.** The crash harness tests deterministic kill schedules against a simulated ledger. Real external endpoints may expire or drop idempotency keys, and full daemon fault-matrix, client request-ID, and revision-receipt contracts remain open (see [neodymem/PROTOCOL.md](neodymem/PROTOCOL.md#6-persistence-note) and [docs/CLAIM_LEDGER.md](docs/CLAIM_LEDGER.md)).
- **LLM extraction and synthesis.** Schema validation and one extraction retry do not guarantee the model selected the right propositions or canonical entity names. The synthesis repair loop has no proven token or latency upper bound.
- **Single-process daemon.** One `neodymem` daemon per substrate directory serializes mutations behind a process-wide mutex; clustering and multi-writer replication are out of scope.
- **Lexical retrieval.** `recall` uses a deterministic 256-dimensional feature-hashing lexical embedder (word uni/bigrams + character trigrams, TF-weighted, L2-normalized) behind a swappable `Embedder` interface. Synonyms with low lexical overlap can be missed unless replaced with a dense embedder.
- **Shallow conflict detection.** `revise` catches same-fluent opposite-truth conflicts, declared mutually exclusive predicates (e.g. `readOnly` vs `writable`), and daemon hypothetical-commit conflicts; it does not infer arbitrary open-world semantic antonyms automatically.
- **Local sidecar index.** The agent maintains `<substrate_dir>.index.json` mapping memory IDs to source utterances because wire `why` projections hash utterances for privacy. Protect this file alongside the substrate directory.

## License

Licensing is declared per component; there is no single repository-wide license file:

- **`lambda-rtool/`**: LGPL-3.0-or-later ([lambda-rtool/LICENSE](lambda-rtool/LICENSE), [lambda-rtool/COPYING](lambda-rtool/COPYING)).
- **`neodymem/`**: MIT, as declared in [neodymem/dune-project](neodymem/dune-project) and [neodymem/neodymem.opam](neodymem/neodymem.opam) (no separate `neodymem/LICENSE` text file is currently committed).
- **Third-party scoring code in `agent/mab_adapter/run_offline.py`**: `normalize_answer` and `substring_exact_match_score` are MIT-licensed from [MemoryAgentBench](https://github.com/HUST-AI-HYZ/MemoryAgentBench) (`utils/eval_other_utils.py`); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- **`agent/` and `research/`**: no separate open-source license file is currently committed for the Python harness or research scripts; contact the author before redistributing those components.
