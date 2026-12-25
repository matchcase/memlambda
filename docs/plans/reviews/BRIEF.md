# PROJECT BRIEF: memlambda (read this fully before the task below)

You are reviewing planning documents for **memlambda**, a working research
prototype. Everything you need is IN THIS FILE. Do NOT explore any repository,
do NOT read other files, do NOT run commands. Work only from this brief and
the draft document appended below it.

## What memlambda is

An AI agent system with two unusual properties:

1. **The LLM never emits Python.** It emits **λ-RTool**, a refinement-typed
   intermediate representation, which is typechecked (OCaml implementation,
   menhir parser, bidirectional checking) BEFORE any tool runs. The base
   language λ-Tool (prior workshop paper, see below) already guarantees: no
   unhandled errors (Result types with mandatory match), no missing-field
   errors (row types), no unsafe retries (linear tokens !T), termination
   (bounded combinators map/filter/fold/traverse only, no recursion).
   λ-RTool adds a closed grammar of six refinement kinds on base types:
   - `Enum` (closed value sets, narrowing under `if`)
   - `Range` (integer intervals with sound interval arithmetic, e.g. Int<1..100>)
   - `Length` (collection/string length bounds)
   - `Pattern` (regex-checked strings, runtime-verified at tool boundary)
   - `Brand` (nominal tags minted only via declared coercions, e.g. UserId)
   - `Taint/Sink` (SQL-injection safety: raw strings carry taint; SQL sinks
     accept only `String<sink=SQL[Final]>`; the only paths to Final are
     declared sanitizers and `template_sql` slot substitution; a raw or
     tool-returned string flowing into a sink is a TYPE ERROR, statically)
   Effects: {Pure, Read, Write, Network}. Tool signatures declare effects.
   Escape hatches (`trusted`, `dangerously_assert_sink`, coercions) are
   syntactically distinct and enumerable by an audit command.

2. **Every fact the agent learns lives in neodymem**, an OCaml memory daemon:
   an ATMS (assumption-based truth maintenance system, de Kleer style) fused
   with an event calculus (Kowalski/Sergot: fluents, Initiates/Terminates,
   holds_at). Beliefs carry justification structures; `why(id)` returns the
   justification tree; contradictions create nogoods and trigger revision
   (retraction with recorded reasons). Memory is durable: append-only log +
   LMDB index, writer thread with bounded queue + byte budget (rejections
   surface as Backpressure errors BEFORE in-memory mutation; verified),
   replay on open (corrupt-frame policy: fail unless explicit skip env var).
   Served over JSON-RPC on a UNIX socket (NDJSON), per-connection threads,
   max-connections cap + idle timeout. Episodes: begin/end markers wrap task
   attempts, durably logged. Hypothetical worlds (separate focus contexts)
   exist. Retrieval: `recall` = lexical + ANN sidecar index over utterances.

3. **Python agent layer** (stdlib-only, ~3400 lines): `synthesizer.py`
   (NL task → λ-RTool program; repair loop feeds verbatim type errors back to
   the LLM; model pinned via MEMLAMBDA_SYNTH_MODEL), `executor.py` (mock
   tools or real host-side Python tools over a stdio bridge; wall-clock
   timeouts), `extractor.py` (English → propositions, one LLM call),
   `neodymem_client.py` (typed client), `agent.py` (MemLambdaAgent: owns
   daemon lifecycle; verbs teach / handle_task / explain / revise; loop =
   open episode → recall → synthesize → typecheck → execute → remember
   outcome → close episode), `llm.py` (Claude CLI only, `claude -p`).

## Current verification state (all green)

- OCaml: unit + QCheck property tests (typing, refinement arithmetic, taint,
  templates, ATMS/EC invariants, backpressure paths, parser disambiguation).
- Python no-LLM integration: test_real_exec.py, demo_real.py (live SQLite
  SQL-injection demo: naive raw→sink program statically rejected; safe
  template path executes); these run in CI.
- Live-LLM suites (manual): test_memory_layer.py (extract→commit→recall→why→
  persistence across daemon restart), test_synthesis.py (3 tasks incl.
  taint-repair and range-repair), demo.py (3 acts: injection rejected;
  memory survives process death with receipts; contradiction detected →
  readOnly retracted with reason → writable committed → recall reflects it).

## The prior paper (the base this must build on, NOT repeat)

"λ-Tool: A Prescriptive Type System for Safe LLM Tool Composition";
single-author workshop paper. Thesis: common tool-composition failures are
untypeable by construction. Four theorems w/ proof sketches, QCheck validation
(120k cases, zero counterexamples), proof-of-concept eval: 2 Claude models ×
8 tasks × 2 scenarios × 3 samples, λ-Tool 96% generation validity, every
well-typed program executed correctly. Its own threats-to-validity admits:
mocks were COOPERATIVE (Python baseline scored 100% because tool data was
well-formed; adversarial/mismatched data would flip this), small sample,
prompt confound.

## Known limitations / open surface (honest list)

- llm.py is Claude-CLI-only; no provider abstraction.
- Mock tools are cooperative; no adversarial evaluation exists yet.
- No baseline harness (Python-PTC comparison condition not implemented).
- 3 live demo tasks; no long-horizon / multi-episode benchmark.
- recall is shallow (lexical + ANN over utterances; justification structure
  unused in retrieval ranking).
- No memory compaction/snapshotting of the append-only log in the wild
  (snapshot type exists, opaque).
- Contradiction handling: revise() retracts; no clarification-question loop.
- Synthesized programs are discarded after execution (no procedural reuse).
- No sandboxing of real tool execution (host authority; out of scope so far).
- Type errors are compiler-grade text; not optimized as LLM repair prompts.

## Owner's direction (constraints on your review)

- ONE tight paper "that knows what it is saying"; main-conference level.
  NOT an all-encompassing systems survey of the project.
- The owner's utility thesis: this architecture is unusually suited to
  **long-running agents** (durable justified memory + revision + typed
  actions = an agent you can leave running: crashes don't lose state,
  accumulated hostile data can't corrupt actions, accumulated beliefs stay
  consistent and auditable).
- A demonstration agent (small harness atop the `pi` coding-agent CLI or
  standalone) must exist so outsiders can use it.
- Plans must be in terms of WORK ITEMS with dependencies, not calendar time.
