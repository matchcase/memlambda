# BENCH.md: memlambda benchmark strategy of record

Decision date: 2026-07-15 (research), confirmed 2026-07-20 (execution start).
Full research: `docs/plans/reviews/research-competitors.md` (~60 systems),
`docs/plans/reviews/research-benchmarks.md` (28 benchmarks). Tasks #46–48.

## Framing (north star)

memlambda is a **harness for extreme long-horizon coherence**. Memory
consistency (mechanized contradiction supersession) and typed execution
(lambda-rtool gate) are two halves of ONE property: the agent stays coherent
(beliefs justified, actions licensed by *current* beliefs) as horizon grows
without bound. Report every metric **as a function of horizon**
(events / episodes / store size), not as a single point-in-time score.

## The decision (verbatim)

Use existing, credible, third-party benchmarks. Building our own benchmark is
the **last resort**: it is a large task in itself AND we would have to fairly
benchmark competitors on it too. Prefer benches where "same model, scaffold
varies" is already the accepted methodology, so the comparison needs no defense.

**Run order:**

1. **MemoryAgentBench** (ICLR 2026): RUN FIRST. Conflict-Resolution track,
   multi-hop (FC-MH) split. The belief-revision claim. Cheapest, highest
   headroom, methodology needs no defense.
   - SOTA on FC-MH is **≤7%** (best community result 12%, posted in repo
     issue #18 as a typed-conflict-resolution precedent: someone has already
     used this exact bench to argue memlambda's thesis, ceiling wide open).
   - Design IS memory-scaffold-vs-scaffold with backbone model held constant.
   - Code + HF dataset fully open (`github.com/HUST-AI-HYZ/MemoryAgentBench`,
     `huggingface.co/datasets/ai-hyz/MemoryAgentBench`). Full sweep ≈ tens of $.
   - This is T0.2 (our oracle-consistency workload) with a third-party stamp.

2. **τ²-bench with pass^k** (Sierra): the reliability/variance +
   action-licensing claim. Policy compliance = actions licensed against rules +
   current DB state (a natural typed-gate demo). pass^k is the ready-made
   variance metric (published: >60% pass@1 → <25% pass^8; variance is *the*
   known weakness and it's our product). Open, MIT-adjacent.
   - **Crash-injection rider** (optional, honest whitespace): kill mid-run,
     resume, verify final DB state. NO existing benchmark tests crash-resume /
     exactly-once external writes; this is a small add-on, not a new bench.

3. **YC-Bench** (Collinear AI, MIT): the year-long operational-coherence
   story. Deterministic, seed-controlled, scaffold-agnostic, one simulated year,
   ~1/3 adversarial clients (agent must revise beliefs from its own outcome
   history). Replaces building our own VB1 sim entirely. `VENDING.md` is now
   deferred/last-resort; its belief schema TRANSFERS to the YC-Bench adapter
   as-is. Cite **Vending-Bench 2** as framing (code closed at Andon Labs; a
   cross-harness score comparison to their leaderboard would be confounded, so
   do not make that comparison; the Andon harness-track email stays a separate,
   not-yet-sent action).

Stretch / supplementary: **LongMemEval** (industry-standard knowledge-update +
abstention, compare vs Zep/Mem0/Letta published numbers); **AgentDojo** (typed
gate under prompt injection: target CaMeL-like ~0% attack success with better
utility retention).

**Avoid LoCoMo as a headline**: near-saturated and publicly discredited
(Zep-vs-Mem0 audit); winning it buys nothing.

## Attack stats to reuse (third-party, citable)

- **BMB**: every RAG memory system scores **0%** on contradiction detection
  (Mem0 29%). Our supersession is mechanical, not retrieval-hoped.
- **Vending-Bench 1** paper: Pearson **r=0.167** between "days until context
  full" and "days until sales stop", so collapse is coherence failure, NOT
  context saturation. Kills the "just use a bigger context window" rebuttal.
- **τ²-bench**: pass@1 >60% → pass^8 <25%. Reliability decay is the field's
  standard failure.

## Positioning (the sales thesis)

Of ~60 systems surveyed, **no system holds both axes** (mechanical belief
revision + typed action licensing) over long horizons. Closest halves:
**Kumiho** (formal AGM belief revision, gates nothing) and **ToolGate** (typed
Hoare-precondition action gate, believes nothing). The verified-execution camp
(CaMeL, FIDES, ToolGate) has ZERO long-horizon evidence; the memory camp proves
chat recall, never sustained operation; the endurance demos (Codex 25h, Claude
30h+) measure survival, never epistemic integrity.

The unclaimed metric that names the product:
**"zero belief-contradicting actions over N hours."**

## Scope discipline

Coherence claims stay within their hedges: audit-clean programs, covered sinks,
value-lies (runtime-catchable) vs provenance-lies (declared trust base). Do not
re-inflate scoped claims into universal ones. Claim a *floor* (variance
collapse), not a higher peak intelligence.
