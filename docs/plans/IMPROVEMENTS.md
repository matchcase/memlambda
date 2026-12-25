# memlambda: Improvement Roadmap

v3; after two review rounds (deepseek-v4-pro on v1 and v2) + own ideation,
2026-07-07. v1→v2: new T0 tier (eval infrastructure; v1's blind spot);
intent-log crash-resume redesign; semantic procedural reuse; compaction
resequenced; six new entries. v2→v3: T0.2 workload fully specified with a
ground-truth oracle and the metric renamed to what it measures
(decision-input contamination via prompt-provenance logging); write-barrier
semantics for mid-commit crashes; GC liveness defined; typed effect budgets
moved to research tier; mock-parity mechanism specified via the stdio
bridge; implementation anchors verified against the actual protocol/code.

Tiers: **T0** eval infrastructure · **T1** paper-critical capabilities ·
**T2** long-running strength · **T3** research directions.
Each entry: motivation / design / work items / risk / feeds.

### P0 status qualification

The dated **SHIPPED** labels below are implementation milestones, not proofs
of the paper claims. They mean that the named path and its listed checks were
present when the status was recorded. They do not establish durable writer
acknowledgement, daemon fault-point coverage, universal theorem validity,
semantic freshness after prompt handoff, or the unrun evaluation matrices.
Use [docs/CLAIM_LEDGER.md](../CLAIM_LEDGER.md) for the current distinction
between specified, implemented, tested, and proved. In particular, the
300/300 crash-resume result is a recorded agent-harness result over a mocked
external ledger; it is not evidence for all daemon-only crash schedules.

---

## T0: Evaluation & measurement infrastructure (was missing entirely)

### T0.1 Synthesis measurement harness
One config-driven runner for every generation-side question: N tasks × M
models × K scenarios → JSON report (repair-round distribution, first-round
success, per-refinement-kind failure rate, error-class distribution, token
cost, phase latency medians/p95). Consumed by the paper's table generator
and by every T1 A/B flag. All LLM transcripts logged from day one →
**replay mode** reproduces tables with zero API access (artifact story).
*Feeds:* PAPER W2–W5, W8, W9, W12.

### T0.2 Long-running consistency benchmark
The thesis metric. **Workload spec (v3, was qualitative):** domain = the
staging-db ops universe extended to ~20 entities (databases, services,
owners, pipelines); fluents = subject–predicate–value triples; the script
maintains a **ground-truth oracle** (true world state at every step) and
derives each episode's success predicate from it. Contradiction taxonomy:
value-flip (readOnly→writable), predicate conflict, source-rank conflict
(user-taught vs tool-observed). Episodes ×100+, restarts ×5, extraction
mode flag {scripted, llm}; scripted isolates the memory system (baseline
runs); llm-mode measures extractor-dependent items like T2.6 on the same
workload. Baselines: last-write-wins store, RAG-window; ablation:
revision-off.
Core metric: **decision-input contamination** (renamed from v2's
"stale-belief actions", which overclaimed): a contamination event = a
retracted memory-id present in the id set that the prompt assembler
actually placed into a synthesis/answer prompt after the retraction.
Mechanism: **prompt-provenance logging**; the assembler (code we control)
records the exact memory-id set per prompt; presence in recall results that
were NOT assembled does not count. This measures the input boundary; a
necessary condition for acting-on-stale, stated as such. Plus recall
precision@k over store growth and task-success-over-time curves.
*Feeds:* PAPER C3; without this the headline claim has no table.
Sub-phase **T0.2a (seed store)**: build the 1k-memory seeded store with
distractors first; it doubles as T2.2's weight-fitting data (breaks the v2
circular dependency).
**Status 2026-07-08: scripted-mode v1 SHIPPED**; `agent/bench_consistency.py`
(in CI): 20-entity ops universe, seeded script + ground-truth oracle,
value-flip + predicate-conflict (functional `ownedBy`, new agent-declared
`functional_predicates` machinery) contradictions; conditions memlambda /
last-write-wins / RAG-window; contamination judged BY CONTENT against the
oracle at query time on the exact assembled input set (prompt-provenance
logging landed in agent.py: `TaskResult.prompt_memory_ids` +
`.provenance.jsonl` sidecar). First numbers (300 events, 4 seeds):
memlambda 100% accuracy 0 contaminated; LWW 40–63% accuracy degrading over
time; RAG 100% accuracy under a deliberately charitable recency-aware
reader yet 66–75% of its queries assembled stale inputs; accuracy alone
does not separate the conditions; the input boundary does.
**2026-07-08: mid-run restarts SHIPPED**; `--restarts N` SIGKILLs the
memlambda daemon (no clean shutdown; the benchmark process survives, so
this exercises the daemon's crash story, not the client sidecars) evenly
through the run and reattaches; invariants held (0 wrong, 0 contaminated,
"survived N kills" in the output line); CI runs `--restarts 2`. The in-memory
baselines are documented as idealizations with no persistence story to
test. Remaining: llm-extraction mode, source-rank conflicts (needs T2.4),
recall precision@k over store growth, scale to 100+ episodes with the
T0.2a seed store.

### T0.3 LLM-free soak harness
Random well-typed program generator (QCheck-style) driving executor+memory
for 10^5 episodes: leak hunting, compaction validation, replay-time growth
curves; long-running credibility at zero LLM cost.
*Feeds:* T2.3 validation; ops confidence.

---

## T1: Paper-critical capabilities

### T1.1 Procedural memory: promote well-typed programs to reusable skills
**Motivation.** A synthesized program is the most expensive artifact the
agent produces (typechecked, executed, outcome-scored), and today it is
discarded. Promotion turns synthesis into skill acquisition, uniquely safe
here because the artifact carries a machine-checked type.
**Design (v2).**
- Promotion: after a Success episode (see success definition below), commit
  a `procedure` proposition: name, λ-RTool source, inferred type+effects,
  task utterance, parameter signature, episode id; justified by the
  episode's Success, so `why(skill)` explains its origin and later failures
  can *retract a skill* with receipts.
- **Reuse is semantic, not exact-match** (review fix): recall score above a
  threshold nominates a procedure; an **argument-binding step** (one small
  LLM call mapping NL spans of the new task to the procedure's typed
  parameters) produces a substitution; the re-typecheck gate validates it
  against the *current* prelude. **Prelude drift is a distinct structured
  error class** (signature diff computed before typechecking), so the
  fallback logic can tell "the world changed" from "the binding was wrong"
  (v3, review fix). Binding failure → fresh synthesis; never guess.
  Invalidated/demoted skills are **listed-with-retraction-reason** in
  recall surfaces but never auto-reused (v3: the UX path is pinned).
- **Justified cache invalidation**: the promotion record stores the memory
  ids that were in the synthesis prompt (its justification frontier).
  Retraction of any of them auto-invalidates the skill via ordinary ATMS
  propagation; cache invalidation solved by truth maintenance.
- **Success is structured, not "didn't crash"**: optional `assert`
  expressions in λ-RTool (runtime-checked refinements on results, expected
  post-fluents). Executor scores assertions; failures commit structured
  Failure outcomes. Skills need ≥1 asserted Success to be promotable.
**Implementation anchor (verified in code):** the daemon already exposes
`neodymem.v1.invoke_skill` (skill_id, args, slot_refinements, slot_names)
backed by `Skill_registry` in `api.mli`, so the daemon side of skill
storage/invocation exists; the new work is agent-side promotion, durable
registration, and recall integration, not a greenfield subsystem.
**Work items.** (1) `procedure` schema + client calls; (2) assert grammar +
executor checks; (3) promotion path; (4) recall nomination + binding call;
(5) re-typecheck gate; (6) invalidation wiring + test (retract a supporting
fact → skill gone, with reason); (7) demotion policy (N failures → retract).
**Status 2026-07-08: (1), (3), (4-nomination), (5), (6), (7) SHIPPED**;
`agent/skills.py` (SkillStore: fsync'd journal hash-anchored by
`procedureCommitted` fluents; nomination via the LLM-free lexical recall,
threshold 0.55 measured against real score gaps; validation order demoted →
frontier → integrity → prelude-drift-by-signature-diff → typecheck;
demotion IS retraction, so dead skills drop out of recall and `why(skill)`
keeps the verbatim reason) + handle_task reuse path (zero LLM calls on a
hit; refused skills surface on `TaskResult.skill_rejected`, never
auto-reused) + `agent/test_skill_reuse.py` in CI. NOTE: prelude drift is
detected by signature diff alone; synthesized programs embed their own
tool decls, so re-typechecking cannot see the agent's prelude move.
Remaining: (2) assert grammar (success is still "executed cleanly", not
asserted), (4-binding) the LLM argument-binding step for parameterized
reuse (today reuse is verbatim re-execution of closed programs).
**Risk.** Binding-call quality; mitigated by the typecheck gate (wrong
bindings don't run). **Feeds.** Paper headline capability; demo speedup;
cost reduction (T2.7).

### T1.2 Type errors as repair prompts + pitfall memory
**Design (v2).** `--explain-for-repair`: failed rule + expected/actual
refinement in surface syntax + canonical fix pattern parameterized by the
actual prelude ("sanitizers in scope: …") + **the program prefix up to the
last successfully-checked expression with its inferred type** (the checker
has this state at failure; review addition). Companion: **pitfall memory**:
failed (task-pattern, error-class, fix-that-worked) triples committed as
memories; synthesizer prompt gains a recalled "known pitfalls" section.
Measurable prediction: repair rounds *decrease over agent lifetime*,
learning to write well-typed code across episodes without fine-tuning.
**Work items.** (1) error-class enumeration from logs; (2) fix-pattern
text; (3) prefix-state extraction in the checker; (4) A/B flag; (5) pitfall
commit+recall path; (6) lifetime-trend measurement in T0.2.
**Risk.** Low; verbatim default until measured. **Feeds.** Paper C4
ablation + a novel longitudinal result.

### T1.3 Adversarial mocks + baseline conditions
**Design (v2/v3).** Scenario variants per task: normal / hostile-data /
schema-drift / range-violation / **value-lying-tool** (return violates a
declared VALUE refinement → boundary rejection visible; provenance lies are
excluded, not runtime-detectable, see PAPER §2). **Stub-behavior parity
mechanism (v3, was a blank)**: mock semantics = one Python module; the
λ-RTool side consumes it as host tools served over the existing
`--serve-tools` stdio bridge (run_real path), and the Python baselines
import the same module directly; one implementation, two consumers; the
OCaml `--mocks` path is not used for this eval.
Scoreboard distinguishes: sink violation executed / boundary-rejected /
statically rejected / wrong-output / crash, so λ-RTool-only protections
are visible rather than conflated (review fix). Baselines: Python-naive,
Python-defensive (explicit defensive-coding instructions), **ReAct-style
JSON tool-calling** (what practitioners actually deploy; review addition),
guardrails-framework on a subset.
**Work items.** (1) scenario plumbing; (2) payload corpus (small, documented,
released); (3) shared mock semantics module; (4) baseline runners
(subprocess-isolated); (5) scoreboard emitter (feeds T0.1).
**Risk.** Baseline fairness attacks: mitigated by parity module + published
prompts. **Feeds.** Paper C1 headline table.

### T1.4 Provider-agnostic `llm.py`
Driver table: `claude-cli` (today) + `openai-compat` (stdlib urllib), keyed
by env. Same envelope-error surfacing. Smoke-run suites on a second vendor.
*Feeds:* eval breadth; artifact usability (reviewers without Claude CLI).

### T1.5 Tool-prelude authoring & lint
**Motivation.** The guarantees are only as strong as tool signatures;
untyped-string-returning tools weaken the system silently. memd (AGENT A2)
needs this too.
**Design.** Prelude assembled from declarations is typechecked on load;
**prelude-lint** warns: raw String returns reachable from sinks, missing
effects, unbranded entity ids, unbounded Ints in known-domain positions.
Authoring doc with the six-kinds decision table.
**Work items.** (1) lint rules; (2) load-time validation path; (3) doc.
**Risk.** Low. **Feeds.** Demo usability; paper "how do users write types?"
objection; boundary-check story (PAPER W-b).

---

## T2: Long-running strength

### T2.1 Crash-resumable episodes via intent log (redesigned)
**Motivation.** The agent must survive its own death mid-task. v1's policy
(resume only if no Write began) made real tasks unresumable; demoted to
fallback for tools without idempotency support (review fix).
**Design (v2).**
- **Intent log with write barrier** (v3: mid-commit semantics settled):
  before every Write-effect tool call, commit {episode, step-id,
  idempotency-key (UUID), args-hash, program-memory-id} through the writer
  queue and **wait for the ack before issuing the external call**. Daemon
  death mid-flush ⇒ the intent is either durable or absent; absent ⇒ the
  barrier guarantees the call was never made ⇒ safe re-run. Resume is
  deterministic on intent-record presence. After each call, commit the
  outcome. All are ordinary durable memories. The full program source is
  itself committed at synthesis time (fsync barrier before execution);
  intent entries reference it by memory id + content hash.
- **Resume**: on startup, find open episodes; load the **checkpointed
  program verbatim** (committed at synthesis time; re-typecheck against
  current prelude; NEVER re-synthesize a half-executed task; divergence
  fix from review). Execution replays: steps with committed outcomes are
  skipped; a step with intent-but-no-outcome consults the tool: tools
  declaring idempotency support receive the same key (safe re-issue);
  otherwise policy = close-as-Failure with the exact step cited (the
  fallback, now with receipts).
- Linear tokens remain the *static* no-blind-retry guarantee inside a
  program; the intent log is the *dynamic* cross-restart complement.
- **Kill-test matrix**: SIGKILL at pre/post-synthesis, pre/post-write,
  mid-commit × {agent-only, agent+daemon} × ≥50 trials (power fix).
**Work items.** (1) open-episode query API; a NEW protocol method (verified:
PROTOCOL.md has begin/end_episode but no episode listing; the daemon holds
the table internally); (2) program + intent + outcome checkpointing; (3) tool
idempotency declaration in prelude grammar; (4) resume executor mode;
(5) kill harness + duplicate/loss detectors; (6) policy flag. **Depends on T2.3 v1 (bounded replay) for meaningful
long-store measurement; resequenced per review.**
**Status 2026-07-07: (1), (2), (4), (5) SHIPPED.** `neodymem.v1.list_episodes`
+ replay-time open-episode rehydration (daemon); `agent/resume.py` (Journal +
StepLedger: intent/outcome fluents hash-anchor an fsync'd content journal;
deterministic idempotency keys; divergence guard); `handle_task(tools=…)` +
`resume_interrupted` (agent.py); `agent/test_crash_resume.py` (in CI: 3 kill
points × {key,none} × full-stack SIGKILL, exactly-once assertions on an
external effects ledger). **2026-07-08: the ≥50-trial matrix SHIPPED**;
`test_crash_resume.py --trials N` aggregates the exactly-once table;
measured result: **300/300 trials held** (50 per cell × 6 cells: 3 kill
points × {key,none}, 97s wall); the paper's C2 table. Remaining: (3)
idempotency declaration in the prelude grammar (today: the `write_tools`
dict, as in AGENT.md's memd.toml), (6) policy flag, daemon-only kills.
**Risk.** Correctness-critical; the kill matrix is the mitigation.
**Feeds.** Paper C2; demo beat 3; the thesis.

### T2.2 Justification-aware recall (concretized)
**Design (v2/v3).** Score = weighted sum of *computable* features: BM25/ANN
similarity; justification-degree (count of live fluents this memory
supports; reverse index exists in the ATMS, needs a query surface);
source multiplicity (independent supporting sources); contradiction
adjacency (an active nogood in the justification subtree penalizes; an
`--only-uncontradicted` filter exposed) [both from the Gravitate ideation,
appendix]; episode-outcome prior (memory originated in a Success episode
whose task embedding is within θ of the query's); recency of last
justificatory use.
Weights fit on a held-out slice of the **T0.2a seed store** (built before
the benchmark runs; v3 fix for the circular T0.2↔T2.2 dependency);
metrics: recall@k and MRR vs the v1 ranker.
**Work items.** (1) reverse-index query; (2) feature extraction; (3) scorer
+ `recall_v2`; (4) eval slice + report. **Feeds.** C3 recall curve; demo.

### T2.3 Log compaction: segment truncation first
**Design (v2/v3).** Stage 1 (cheap): truncate log prefixes not reachable
from live data. **Liveness (v3, was undefined):** the reachability walk
starts from the union of (a) all assumptions in the current Real focus and
(b) every justification node transitively reachable from any live belief's
why-graph; any log frame referenced by that closure is live; conservative
by construction so `why(id)` never dangles after GC. Stage 2: full snapshot (serialize ATMS focus +
fluents + episodes at offset N; write through the writer queue; delete
segments only after fsync+verify; corrupt-snapshot policy mirrors replay
policy). Replay-time benchmark before/after via T0.3.
**Sequenced BEFORE T2.1's evaluation** (unbounded replay would poison the
resume-time story; review fix). **Feeds.** Long-running credibility.

### T2.4 Contradiction-driven clarification (+ source-ranked revision)
**Design (v2).** Prerequisite: **source-ranked assumptions**; tag every
assumption user-taught / tool-observed / llm-inferred; revision default
resolves by trust order, recency breaks ties; makes revise() defensible
instead of mechanical.
**Status 2026-07-08: the prerequisite SHIPPED**; `revise_propositions`
(agent.py) resolves by trust order: an outranked newcomer is committed as
evidence and immediately retracted with a receipt naming the incumbent
(reported under `"outranked"`; a tool observation can no longer silently
overwrite a user-taught fact), while an equal-or-higher-rank newcomer
supersedes with the rank named in the retract reason. Surfaced in memd as
`teach/revise --source`; covered by test_memd.py.
**2026-07-08: the clarification flow v1 SHIPPED**;
`revise_propositions(clarify=True)`: a SAME-RANK contradiction is not
resolved by recency; nothing commits or retracts, and a durable pending
question (fsync'd sidecar, survives process death) proposes both
resolutions with stakes (v1 stakes = promoted skills whose justification
frontier includes the incumbent; deterministic, template-first per the
plan). `resolve_clarification(id, adopt)`: adopt routes the answer
through the ordinary revision path (incumbent retracts with a receipt);
keep commits the newcomer as evidence and retracts it with a receipt
naming the user's decision. memd: `teach/revise --clarify` (exit 4) +
`clarify [<id> --adopt|--keep]`; 7 checks in test_memd.py. Remaining:
assume/diff-computed both-worlds stakes, the optional LLM polish pass
(T2.7 budget hook), and tagging tool-observed facts automatically from
executor outcomes. Then: when a nogood pits same-rank user-taught facts
against each other, render the *minimal conflicting set* as a question that
**proposes candidate resolutions with stakes** ("keep X → these 3 beliefs
survive; keep Y → they retract"; the ATMS computes both worlds exactly via
`assume`/`diff`: verified protocol surface). Rendering is **template-first**
(deterministic, budget-free); an optional LLM polish pass sits behind the
T2.7 budget hook (v3: mechanism pinned). Pending clarifications are episode state; answers are new
taught facts that resolve the nogood.
**Feeds.** Demo wow-moment; paper qualitative; safety posture.

### T2.5 Continuous consistency audit
Background daemon pass walking recent fluents for latent nogoods (the agent
only notices contradictions revise() happens to touch today). Query surface
`inconsistency_surface` → currently-live contradictions; policy: auto-revise
by source rank or queue for T2.4. Gives the paper a *consistency-over-time*
curve, not just event-triggered revision. *(From review.)*

### T2.6 Cross-episode entity resolution
Extractor prompt includes the current entity set (fluent subjects); the LLM
grounds coreferent mentions or declares new entities; grounding annotations
stored on propositions; recall boosts entity-sharing memories. Measured via
T0.2 recall metrics. *(From review.)* **Feeds.** Long-run memory quality;
"that server" on day 5 links to day 1's facts.

### T2.7 Cost budgets (runtime)
Per-episode token budget (fluent, enforced by the supervisor: cheap-model
fallback → defer → alert) + runtime cap on Write-effect calls per episode.
The **typed** version (generalize linear !T to counted !T^n) is moved to
T3.8 (v3, review fix): consumption rules, syntax for n, and interaction
with single-use semantics make it a research item, not a scheduling one.
**Feeds.** Days-long runs become affordable and bounded; demo practicality.

### T2.8 Time-travel audit
`replay <episode>`: reconstruct beliefs as-of that episode (verified
foundation: `neodymem.v1.valid_range` already returns holding intervals, and
`assume`/`holds_in`/`diff` provide context forking; as-of queries compose
from these plus event timestamps) and
show the program + justifications that drove the action. "Why did you do
that last Tuesday" answered exactly. Near-free given durability; pairs with
memd's `--json` audit surface. **Feeds.** The receipts story; compliance.

---

## T3: Research directions (post-paper)

### T3.1 LLM-call-as-sink (prompt injection gets the taint treatment)
New sink family `Prompt` with positions (System/User/Quoted);
`template_prompt` mirrors `template_sql`; sanitizers = framing combinators
(fenced-quote + provenance header). Tool-returned text reaching a sub-LLM
call outside auditable framing is a type error. Doesn't solve injection;
makes the exposure surface enumerable. Likely its own paper.

### T3.2 Session-typed tool protocols
Multi-step APIs (transactions, cursors) as protocol types; typechecker
rejects out-of-order sequences; generalizes linear one-shot to sequencing.

### T3.3 Memory-driven task decomposition
Complex goals decomposed by recalling prior episodes whose structures match
subtasks (episode graph, not text); emitted program threads fluents from
earlier subtasks into later ones. *(From review.)*

### T3.4 Multi-agent shared memory
Per-agent focus contexts over one daemon; shared vs private beliefs;
cross-agent justifications ("B believes X because A's episode 12").

### T3.5 Graded belief / evidence accumulation
Confidence annotates justification, never replaces it; recall ranks by
warranted confidence; decay only for observation-class assumptions.

### T3.6 Counterfactual pre-flight gating
Before a Write-effect program runs: hypothetical world per low-trust
supporting belief negated; if the plan's justification collapses under any
single flip, downgrade to ask-first. Uses existing hypothetical contexts.
"Is this action robust to my being wrong?"

### T3.7 Mechanized metatheory
Mechanize T1 (sink non-interference) for the core calculus; PL-venue
credibility for a follow-up.

### T3.8 Counted linear tokens (!T^n)
The typed half of effect budgets (moved from T2.7): define consumption
rules (all-or-nothing vs partial), the syntax and binding site for n, and
n=1 coherence with existing linear semantics. A typechecker extension with
a proof obligation: research, not scheduling.

---

## Sequencing (work-item dependency graph)

```
T0.1 harness ──────────────► every T1 measurement
T0.2 benchmark ────────────► paper C3   ◄── T2.2, T2.5, T2.6 (measured by it)
T0.3 soak ─────────────────► T2.3 validation
T1.5 prelude-lint ─► T1.3 mocks ─► baselines ─► paper C1
T1.2 repair prompts ─► paper C4          T1.4 drivers ─► eval breadth
T2.3 stage-1 GC (basic) ─► T2.1 intent-log resume ─► paper C2, demo beat 3
T2.3 validated (via T0.3 soak) ─► post-T2.1, ops credibility
T1.1 procedural memory ─► T2.7 budgets ─► demo overnight economics
T2.4 clarification / T2.8 replay ─► demo polish
T3.* after the paper
```
**If forced to choose two:** T2.1 (intent-log resume) and T1.1 (procedural
memory); they create the *capabilities* that make the long-running thesis
true; T0.2 is the piece that makes it *provable*.

---

## Appendix: triaged ideation-agent ideas (deepseek-v4-pro blue-sky pass)

Full text in `docs/plans/reviews/c_ideas4.txt`. Triage (name · pitch · tier):

- **MemTaint**: extend taint/trust levels *into memory*: a belief's trust
  is computed from its justification graph (single tool return = Tainted;
  independently corroborated = Clean); synthesis can require Clean for
  dangerous operations, unifying program taint and memory trust in one
  discipline. → **T3.9** (research headline; generalizes T2.4's source
  ranks). Risk: source-disjointness is heuristic.
- **Refract**: mine refinement constraints from contradiction nogoods and
  propose them as permanent tool-signature tightenings (contradiction →
  missing refinement → static prevention: the loop that justifies having
  both subsystems). → **T3.10**, human-in-the-loop proposals only.
- **Paleo**: optimistic twin of Refract: learn tighter refinements from
  accumulated justified observations (200 calls all in Int<-90..60> →
  propose tightening). → **T3.10** (same mining framework); risk:
  non-i.i.d. observations demand version-tagged refinements.
- **Scry**: retrospective safety audit: re-typecheck the whole action log
  under *current* (tightened) signatures; "what would we have caught if
  we'd known then." → **T2.8 extension** (near-free given time-travel
  replay + logged program sources); lovely compliance story.
- **Parallax**: cross-world divergence explanation: merge two hypothetical
  contexts, assert both conclusions, let the ATMS extract the minimal
  differing assumption set. → **T3.11**; uses verified assume/diff surface.
- **Gravitate**: justification-weighted retrieval. → merged INTO **T2.2**
  (adds source-multiplicity and contradiction-adjacency features to the
  scorer; `--only-uncontradicted` filter adopted).
- **Haunt**: two-phase execution: run in a hypothetical world, check
  declared postcondition fluents, only then execute for real. → **T3.12**;
  honest caveat: sound only for tools with faithful mocks.
- **Echo**: the typechecker queries the event calculus as a refinement
  oracle; oracle-discharged subsumptions embed the belief id in the typing
  derivation (`why(type_judgment)` = an auditable safety case). → **T3.13**,
  flagged as *a paper of its own*; soundness now depends on belief
  correctness, so gate on MemTaint-Clean evidence and forbid for
  Taint/Sink kinds.
