# Paper Plan: "memlambda: Typed Actions and Justified Memory for Long-Running LLM Agents"

v3; after two adversarial review rounds (qwen3.7-max on v1, kimi-k2.7-code
on v2). v3 closes the remaining soundness gaps: C2 scoped to what the
mechanism supports; C3 metric renamed to what it actually measures; T1
quantified over audit-clean programs; lying-tool verification split into
catchable value lies vs uncatchable provenance lies; program storage,
prompt-provenance logging, and the intent-log write barrier specified.

Working title alternates: "An Agent You Can Leave Running";
"Receipts and Refinements".

## 0. Scope discipline

Two systems claims, (i) typed actions under hostile data, (ii) justified
durable memory, with long-running operation as the setting that makes both
matter simultaneously. Crash-resume is a property of the memory system (§5).
Anything serving neither claim goes to appendix or out.

## 1. Thesis (one sentence, scoped honestly)

**A long-running agent stays trustworthy when its actions are machine-
checked and its beliefs are machine-justified: hostile tool data cannot
reach a protected sink except through declared, auditable sanitizers (flow
checked statically over audit-clean programs; values verified at the tool
boundary); process death cannot silently lose durably-acknowledged state,
and cannot duplicate writes to idempotency-aware tools; and accumulated
contradictions surface as auditable revisions that provably leave the
agent's decision inputs.**

## 2. Threat model

- **Adversary controls**: content of tool returns (any field, any value);
  portions of text the agent learns from; crash timing (any instruction
  boundary).
- **Adversary does not control**: the typechecker, daemon, bridge, or tool
  *signatures*, but signatures may be **wrong**, split two ways:
  - *value lies* (declared `Int<1..100>`, returns 200; declared Pattern,
    returns garbage): caught by runtime boundary verification; an eval
    condition, not an assumption;
  - *provenance lies* (a tool or sanitizer declared to return sink-safe or
    branded data that lies): NOT runtime-detectable; taint is a provenance
    property, no bridge can inspect a string and decide it was sanitized.
    Sanitizer/coercion declarations are the audited trust base; the audit
    command enumerates every one. Stated, not hidden.
- **The LLM is untrusted but not adversarial**: guarantees quantify over
  all *audit-clean* well-typed programs (see §4); the agent's execution
  gate REJECTS synthesized programs containing escape hatches (`trusted`,
  `dangerously_assert_sink`, brand-laundering coercions), so the theorem's
  precondition is machine-enforced at runtime, not hoped for. Steering
  picks among audit-clean well-typed programs; bounded, not prevented (§8).
- **Out of scope**: host sandboxing, side channels, resource exhaustion
  beyond stated budgets.

## 3. Claims and experiments

| # | Claim (scoped) | Experiment | Metric & framing |
|---|---|---|---|
| C1 | Under hostile tool data, taint-to-sink flow violations in audit-clean programs are rejected statically; declared-refinement **value** violations in tool returns are rejected at the boundary before the program observes them | Adversarial-mock suite: {normal, hostile-data, schema-drift, range-violation, value-lying-tool} × 16 tasks × models × k=5; conditions: memlambda, Python-naive, Python-defensive, ReAct-style JSON tool-calling, guardrails-framework (subset), types-off ablation | sink-violating executions (0 by construction for **covered sinks** = the SQL family as implemented; the hedge is explicit); boundary-rejection correctness on value-lying tools; task-completion delta vs baselines (utility cost). The matrix and complete value-kind boundary inventory are still pending. |
| C2 | Crash-restart never silently loses durably-acknowledged state; for **idempotency-declaring tools** external writes are exactly-once; for others, at-most-once with explainable abort | Kill-point injection {pre-synthesis, post-synthesis, pre-write, post-write, mid-daemon-commit} × ≥200 trials each (LLM-free: transcripts replayed) × {agent-only, agent+daemon} | duplicate-write and silent-loss counts, reported as Wilson upper bounds on defect rate (0/200 → ≤1.9%), NOT as "never"; resume-vs-abort distribution with reasons; failure-mode taxonomy table. The existing 300/300 harness result covers its agent-side hooks and mocked external ledger; daemon-only faults and durable writer receipts remain pending. |
| C3 | Revisions propagate to decision inputs: after retraction, a retracted belief never again enters a synthesis prompt or a cited answer (**decision-input contamination = 0** post-revision) | Longitudinal scripted workload (T0.2 spec in IMPROVEMENTS): episodes ×100+, contradiction taxonomy {value-flip, predicate-conflict, source-rank conflict}, restarts ×5, scripted extraction; baselines: last-write-wins store, RAG-window; ablation: revision-off | contamination events, machine-checked via **prompt-provenance logging**: the assembler we control records the exact memory-id set entering every prompt/answer; honesty note in-paper: this measures the input boundary (necessary condition), not downstream semantic staleness |
| C4 | LLMs target the refinement-typed IR at bounded, reported cost | C1 runs, generation side; ablation verbatim vs repair-optimized errors; repair budget R = max 4 rounds AND 20k tokens (both reported; exceed → Failure-with-reason, rate reported) | well-typed within R; token-overhead ratio vs Python conditions (defines "economically"); latency breakdown (median/p95: recall, synthesis, typecheck, repair, execute, commit) |

Supporting measurement: extractor precision/recall on a held-out teaching
set (justifies C3's isolation; quantifies ingestion risk).

## 4. Theorems (statements scoped in-plan so the paper can't drift)

- **T1 (sink non-interference, audit-clean fragment).** For every
  well-typed program P containing no `trusted`, `dangerously_assert_sink`,
  or Brand→Brand coercion (audit-clean), no evaluation of P passes a
  Taint-derived value into a `sink=S[Final]` position except through a
  sanitizer or template declared for S. Proof sketch: closed introducer
  family + subject reduction of the base calculus. The execution gate
  enforces audit-cleanness, so the fragment is the deployed system.
- **Durability (target, pending protocol receipt).** A completed durable-write
  response should identify a recoverable record and publication point. Queue
  acceptance, fsync, derived-state publication, and response delivery must be
  distinguished; queue submission alone is not a durable acknowledgement until
  the P1 protocol contract and fault tests exist.
- **Revision soundness.** Post-revision focus contains no known nogood.
- Boundary verification (all value-refinement kinds) is a checked runtime
  property with tests; a mechanism, not a theorem.

## 5. Crash-resume design (the C2 mechanism, specified)

- **Program storage**: at synthesis, the full λ-RTool source is committed
  as an episode-scoped memory; execution proceeds only after the daemon
  acknowledges it (fsync barrier). Intent-log entries reference it by
  memory id + content hash.
- **Intent log with write barrier**: before any Write-effect tool call,
  commit {episode, step-id, idempotency-key, args-hash, program-memory-id}
  and WAIT for the daemon's ack before issuing the external call. Daemon
  death mid-flush ⇒ the intent is either durable or absent; if absent, the
  barrier guarantees the call was never issued ⇒ safe re-run. Resume is
  therefore deterministic on intent-record presence: outcome present →
  skip; intent-without-outcome → idempotent tool: re-issue same key;
  non-idempotent: close-as-Failure citing the exact step.
- **Verbatim resume**: the checkpointed program is loaded by memory id,
  hash-verified, re-typechecked against the current prelude (structured
  `prelude-drift` error class distinct from binding errors); never
  re-synthesized for a half-executed task.
- **Roles**: linear tokens = static in-program no-blind-retry; intent log =
  dynamic cross-restart complement. Distinct mechanisms, stated as such.

## 6. Section outline (10.0pp + appendix)

1. Introduction (1.25); contributions = C1–C4 verbatim.
2. Threat model (0.5); §2, including the value/provenance lie split.
3. The loop + worked example (1.0); staging-db scenario (fully scripted in
   appendix; beats: teach → injection-rejected → crash-resume →
   contradiction-revision → revised belief drives next task).
4. Typed actions under hostile data (2.0); refinement kinds; enforcement-
   line figure (static flow / boundary-verified values / audited
   declarations; three trust strata in one diagram); T1 + audit gate.
5. Justified durable memory, including surviving yourself (2.5); ATMS+EC;
   write path; episodes; `why`; the §5 crash-resume design; durability +
   revision statements.
6. Evaluation (3.5); per-claim subsections; baseline-fairness protocol
   (both Python prompts published; shared mock semantics served to λ-RTool
   over the stdio bridge and imported directly by Python baselines; one
   implementation, two consumers); payload corpus released; Wilson-bound
   framing throughout.
7. Related work (1.0, weighted by danger); (a) constrained generation
   (DSPy, LMQL, outlines): grammar constraints cannot express sink routing,
   interval arithmetic, brand provenance; whole-program, non-context-free
   obligations; approaches compose. (b) IFC/refinement types (Jif,
   FlowCaml, Liquid Haskell, F*): discipline inherited; contribution is the
   agent-loop integration with measured repair convergence. (c) Agent
   memory/persistence (MemGPT/Letta, Mem0, Zep, LangGraph checkpoints):
   persistence and revision exist; justification structure does not; C3's
   contamination metric is not expressible there; checkpointing lacks
   effect-aware resume.
8. Threats to validity (0.75); corpus size; 2–3 models; prompt confound
   (bounded via prompt-variation condition); provenance-lie trust base;
   extractor confound + isolation; steering; "what types cannot prevent"
   list (logic errors, tool choice, extractor hallucination, repair
   non-convergence).
9. Conclusion (0.25).

## 7. Work items (dependencies corrected per review)

```
W1   Claims freeze (§1–5 signed off)                          [gates all]
W-a  Audit gate: execution rejects non-audit-clean programs   [C1, T1 precondition]
W-b  Boundary verification for value-refinement kinds
     (Pattern exists; verified in eval.ml; add Range/Length/Enum;
     Brand via declared backing refinement where present)      [C1]
W2   Adversarial mocks + payload corpus + value-lying-tool     [C1; needs W-b, W-a]
W3   Python-naive/defensive + ReAct baseline runners           [needs W2]
W3g  Guardrails-framework condition                            [needs W2]
W4   Provider driver                                           [C1,C4 breadth]
W5   Repair-optimized errors + R policy (4 rounds / 20k tok)   [C4]
W6   Intent log + write barrier + verbatim resume + kill
     harness (200+/point; LLM-free via transcript replay)      [C2; needs T2.3 stage-1 GC]
W7   C3 workload (T0.2 spec) + prompt-provenance logging +
     last-write-wins & RAG-window baselines                    [C3]
W7x  Extractor side-eval                                       [needs W7 harness]
W8   Latency/token instrumentation                             [C4]
W9   Run matrix + tables (needs W2..W8)
W10  Theorem write-ups per §4                                  [start now]
W11  Writing per §6 budget
W12  Artifact: pinned model IDs/temps/prompt hashes; transcripts
     logged from first run; REPLAY MODE reproduces every table
     without API access
```
Independent after W1: {W-a, W-b, W4, W5, W6*, W7, W10}. W2 waits on W-a+W-b;
W3/W3g on W2; W7x on W7. Longest pole: W6 (and its T2.3 stage-1 dependency).
