# Benchmark Survey for memlambda (July 2026)

Research question: find an existing, credible, third-party benchmark to demonstrate memlambda's claims; (1) belief coherence over long horizons (mechanized contradiction supersession; stale beliefs provably absent from decision inputs), (2) typed execution gate (unsafe actions blocked by construction), (3) variance/reliability, (4) crash-resume with exactly-once external writes.

Legend per benchmark: (a) measures/horizon, (b) authors/credibility, (c) code open & self-runnable, (d) harness-comparison design (same model, scaffold varies), (e) cost, (f) fit 1–5.

---

## 1. Long-horizon business/operations simulations

### Vending-Bench 1 & 2 / Vending-Bench Arena (Andon Labs)
- (a) Run a simulated vending-machine business for 365 simulated days (~2,000+ agent turns, many millions of tokens); scored on final net worth ($500 start). V2 adds adversarial suppliers, failed deliveries, refund demands; Arena adds head-to-head competition between agents at the same location. Explicitly framed as a test of *long-term coherence*: the canonical citation for memlambda's thesis. https://andonlabs.com/evals/vending-bench-2 , paper: https://arxiv.org/abs/2502.15840
- (b) Andon Labs (independent AI-safety evals lab); highly credible third party; leaderboard tracked by Epoch AI (https://epoch.ai/benchmarks/vending-bench-2).
- (c) **NOT open.** The Andon Labs GitHub org (https://github.com/AndonLabs) has no vending-bench repo; only forks of inspect_ai, METR task standard, etc. Only an unofficial community reimplementation exists (https://github.com/letterj/vending-bench), which carries none of the official benchmark's credibility. Running officially means engaging Andon Labs.
- (d) Model-only leaderboard with a deliberately minimal scaffold ("just a model and basic tools"); harness comparison is not the published design, though Andon has run bespoke evals for labs.
- (e) High if run officially (multi-million-token trajectories per run, multiple seeds); pricing via Andon, not self-serve.
- (f) **Fit 4.** Thesis-perfect (coherence collapse over horizon is exactly what it measures, and V1's famous failure modes, "meltdown loops", forgotten orders, are belief-incoherence stories) but closed code kills self-runnability; use as the framing citation and consider contacting Andon for an official harness run.

### YC-Bench (Collinear AI)
- (a) Agent runs a simulated tech startup for one simulated year, hundreds of turns, via a CLI against a SQLite-backed **deterministic** discrete-event simulation; $200K start, scored on final funds. ~1/3 of clients are adversarial/untrustworthy; the agent must *revise beliefs about clients from its own outcome history* and act on them. https://arxiv.org/abs/2604.01212 , https://collinear-ai.github.io/yc-bench/
- (b) Collinear AI (eval-focused startup); credible third party, arXiv paper, public results write-up (https://blog.collinear.ai/p/we-gave-claude-gemini-and-gpt-250k). Newer/less cited than Vending-Bench.
- (c) **Open, MIT, complete and runnable**: https://github.com/collinear-ai/yc-bench; install instructions, config presets, parallel-run scripts, LiteLLM-agnostic.
- (d) Yes in practice: any agent that speaks the CLI/JSON protocol can be plugged in; the built-in scratchpad-memory agent is just the reference scaffold, so memlambda-vs-baseline with the model held constant is straightforward. Determinism + seed control makes variance comparisons clean.
- (e) Moderate: hundreds of turns/run; roughly $10–100 per run per frontier model; multiple seeds affordable.
- (f) **Fit 5.** The open, deterministic stand-in for Vending-Bench: long-horizon coherence + belief revision about adversarial clients + clean variance measurement.

### CoffeeBench (Sakana AI)
- (a) Six heterogeneous firms (farmers/roasters/retailers) each run by an LLM agent in a 90-day multi-agent economy; maximize cumulative net income while managing cash, inventory, pricing, negotiation. https://arxiv.org/abs/2606.16613 , https://pub.sakana.ai/coffeebench/
- (b) Sakana AI; credible third party, June 2026.
- (c) Open: https://github.com/SakanaAI/CoffeeBench
- (d) Agents are pluggable per-firm; harness comparison feasible but not the published framing; multi-agent coupling adds noise to attribution.
- (e) Moderate–high (6 concurrent agents × 90 days).
- (f) **Fit 3.5.** Good long-horizon coherence signal; the multi-agent economy confounds single-harness claims more than YC-Bench/CEO-Bench.

### CEO-Bench (Princeton: Haozhe Chen, Karthik Narasimhan, Zhuang Liu)
- (a) Operate a simulated AI startup for **500 days** through a programmable Python interface (pricing, marketing, infra, support, sales, social media); partially observable, noisy, evolving market with delayed/coupled consequences; $1M start. Only Claude Opus 4.8 and GPT-5.5 finish above start. https://arxiv.org/abs/2606.18543
- (b) Princeton NLP-adjacent group (Narasimhan = τ-bench co-lineage); strong third-party credibility, June 2026.
- (c) Open: https://github.com/zlab-princeton/ceobench-src
- (d) Programmable agent interface → scaffold variation possible; published results are model-only.
- (e) Moderate–high (500-day trajectories).
- (f) **Fit 4.** "Earlier decisions shape later states" is a belief-coherence stress test; noisier scoring than YC-Bench (stochastic market) makes variance claims harder.

### RetailBench (two arXiv versions)
- (a) Single-store supermarket ops sim; thousand-day-scale capable, 180-day evaluation horizon; pricing, replenishment, suppliers, shelf assortment, cash flow; scored vs oracle on net worth/sales; behavioral analysis flags "lack of a consistent long-horizon policy". https://arxiv.org/abs/2606.15862 (note: this posting was **withdrawn** as a duplicate of https://arxiv.org/abs/2603.16453)
- (b) Zhang/Wang/Wu/Zhang; affiliation unclear; messy arXiv history.
- (c) No confirmed code release found. Treat as unusable until code appears.
- (d)–(e) Unknown. (f) **Fit 2**; thematically right, practically unavailable.

---

## 2. Memory / belief benchmarks

### MemoryAgentBench (ICLR 2026)
- (a) Incremental multi-turn/multi-session ingestion testing four competencies: Accurate Retrieval, Test-Time Learning, Long-Range Understanding, and **Conflict Resolution** (facts contradicted later must supersede). Contexts up to ~262K tokens per trajectory. Headline finding: on multi-hop conflict resolution (FC-MH) **all existing memory systems score single digits (≤7%)**; GPT-4o-based agents get only 60% even single-hop. https://arxiv.org/abs/2507.05257 , https://github.com/HUST-AI-HYZ/MemoryAgentBench , dataset: https://huggingface.co/datasets/ai-hyz/MemoryAgentBench
- (b) Academic (ICLR 2026 accepted); credible and current.
- (c) **Open and complete** (code + HF dataset); community forks confirm runnability.
- (d) **Harness comparison IS the design**: it benchmarks memory *systems* (Mem0, MemGPT/Letta-style, RAG, long-context) with the backbone model held constant. Precedent even exists in-repo: issue #18 (https://github.com/HUST-AI-HYZ/MemoryAgentBench/issues/18) reports a third-party "typed conflict resolution" engine (Mnemos) lifting FC-MH from 5%→12%; i.e., someone has already used this benchmark to argue exactly memlambda's typed-supersession thesis, and the ceiling is wide open.
- (e) Low–moderate: text QA over long contexts; tens of dollars per full sweep per configuration.
- (f) **Fit 5.** The conflict-resolution track is the closest existing operationalization of "contradictions mechanically superseded; stale beliefs leave decision inputs," with single-digit SOTA to beat.

### LongMemEval (ICLR 2025) and LongMemEval-V2 (May 2026)
- (a) V1: 500 questions over scalable chat histories (LongMemEval-S ≈ 115K tokens) testing information extraction, multi-session reasoning, temporal reasoning, **knowledge updates**, and **abstention**; commercial assistants drop ~30%. https://arxiv.org/abs/2410.10813 . V2: agentic memory over **100M+-token multimodal web-agent histories** (WebArena/WorkArena environments), "experienced colleague" framing, LAFS-Gain metric. https://arxiv.org/abs/2605.12493 , https://xiaowu0162.github.io/longmemeval-v2/
- (b) Di Wu (UCLA) et al.; ICLR-published, widely adopted; the de-facto industry standard.
- (c) Open: https://github.com/xiaowu0162/LongMemEval (V1 complete; V2 released via same group).
- (d) **Yes, with abundant precedent**: Zep, Mem0, Letta, Supermemory, MemMachine, ByteRover and others all publish LongMemEval numbers with the model held constant and the memory scaffold varying. Following this precedent is the lowest-friction credibility path.
- (e) Low for V1-S (≈$20–100 per system sweep); V2 is much heavier (100M-token histories).
- (f) **Fit 4.5.** Knowledge-update + abstention subsets directly test belief revision and "don't answer from stale beliefs"; horizon is conversational rather than operational.

### BEAM (ICLR 2026, "Beyond a Million Tokens")
- (a) 100 coherent single-user conversations at 128K/500K/1M/**10M tokens**, 2,000 human-validated questions over 10 abilities including **contradiction resolution**, information updating, event ordering, instruction-vs-preference. Answer to "does a 10M context window replace memory?": no. https://arxiv.org/abs/2510.27246 , https://mohammadtavakoli78.github.io/beam-light/
- (b) Academic, ICLR 2026; credible.
- (c) Open: https://github.com/mohammadtavakoli78/BEAM (code + HF data), includes LIGHT baseline framework.
- (d) Yes; designed to compare memory frameworks vs long-context with backbone fixed (LIGHT improves all models 3.5–12.7%).
- (e) Moderate–high at 1M–10M token tiers.
- (f) **Fit 4.** Contradiction-resolution at extreme token horizons complements MemoryAgentBench; QA-style, not action-taking.

### LoCoMo (ACL 2024, Snap Research + UNC/USC)
- (a) 10 (extended: 50) multi-session synthetic conversations, ~9K–26K tokens each, 1,540 QA pairs (single-hop/multi-hop/temporal/open-domain). https://arxiv.org/abs/2402.17753
- (b) Snap Research; well-known but heavily criticized (Zep's audit found flawed questions/answers: https://blog.getzep.com/lies-damn-lies-statistics-is-mem0-really-sota-in-agent-memory/) and now vendor-leaderboard-inflated (every memory startup claims SOTA).
- (c) Open: https://github.com/snap-research/locomo
- (d) Yes; the most-used memory-harness comparison bench (Mem0 vs Zep vs Letta etc.), but its credibility is eroding.
- (e) Low (<$50).
- (f) **Fit 2.5.** Cheap sanity check and community touchstone; too small, too contested, and horizon too short to carry memlambda's headline claim.

### MemBench (arXiv 2506.21605)
- (a) Factual + reflective memory across participation/observation scenarios, 1K–100K-token contexts; effectiveness/efficiency/capacity metrics. https://arxiv.org/abs/2506.21605
- (b) Academic (CUHK-adjacent); moderate visibility.
- (c) Code released with paper (repo linked from arXiv).
- (d) Compares memory mechanisms with fixed backbone; yes in principle.
- (e) Low. (f) **Fit 3**; overlaps MemoryAgentBench with less community traction.

### BeliefShift (arXiv 2603.23848)
- (a) 2,400 human-annotated multi-session trajectories; tracks Temporal Belief Consistency, Contradiction Detection, Evidence-Driven Revision; metrics BRA/DCS/CRR/ESI. Thematically the closest name-match to memlambda's belief claims. https://arxiv.org/abs/2603.23848
- (b) Myakala, Agrawal, Manche; low-profile independent authors, no institutional backing evident, no top-venue acceptance found.
- (c) **No code/data release located.**
- (d)–(e) Unknown. (f) **Fit 2.5**; perfect concept, insufficient credibility/availability; cite it, don't build on it.

### DMR (Deep Memory Retrieval, from the MemGPT paper) and MSC (Multi-Session Chat, Meta)
- (a) Short multi-session dialogue recall; small and effectively saturated (top systems >90%).
- (b) Credible origins (Packer et al.; Meta) but 2021–2023 vintage.
- (c) Open datasets. (d) Used historically by Mem0/Letta for scaffold comparison. (e) Trivial.
- (f) **Fit 1.5**; saturated; would signal weakness, not strength.

### Others (2026, niche but adjacent)
- **GateMem** (https://arxiv.org/abs/2606.18829): memory *governance* in multi-principal shared-memory agents; adjacent to typed/gated memory; very new, unproven.
- **ClawArena** (https://huggingface.co/papers/2604.04202): agents in *evolving information environments*; knowledge-freshness under a changing world; watch it.
- **ATANT v1.1** (https://arxiv.org/abs/2604.10981): continuity-evaluation positioning paper, useful for related-work framing.
- **Reflective-memory dialogue bench** (https://arxiv.org/abs/2606.01223), **T-Mem**, **HyperMem**: method papers with eval suites, not neutral benchmarks.

---

## 3. Reliability / consistency

### τ-bench and τ²-bench (Sierra Research)
- (a) Tool-agent-user customer-service episodes (airline/retail/telecom/banking-knowledge; τ² adds dual-control where the user also acts) scored on final DB state + **policy compliance**; headline metric **pass^k** (success on ALL k tries). Famous result: >60% pass@1 agents fall to <25% pass^8. Horizon per episode is short (tens of turns), but the *reliability* framing is the field's standard. τ: https://arxiv.org/abs/2406.12045 , τ²: https://arxiv.org/abs/2506.07982
- (b) Sierra (Bret Taylor's company); very credible, widely adopted; τ³ in development (dev/tau3 branch).
- (c) **Open and complete**: https://github.com/sierra-research/tau2-bench (and tau-bench); leaderboard-submission docs included.
- (d) Yes: the agent implementation is pluggable (LiteLLM), and many papers/vendors have compared scaffolds/policies on τ-bench with model fixed; solid precedent.
- (e) Moderate: pass^k needs k×tasks runs (k=8 over ~100+ tasks × user-sim LLM); roughly $100–500 per configuration at frontier prices.
- (f) **Fit 4.5.** Policy compliance = actions licensed against rules + current DB state (a natural typed-gate demo), and pass^k is the ready-made metric for memlambda's variance/reliability claim; only weakness is short horizon.

### Recovery-Bench (Letta)
- (a) Replays failed/corrupted mid-task trajectories (Terminal-Bench-based) and measures whether an agent can recover; the closest existing thing to a crash-resume/consistency-after-failure eval. https://github.com/letta-ai/recovery-bench
- (b) Letta (MemGPT team); credible but vendor-authored.
- (c) Open. (d) Harness-comparable in principle (Terminal-Bench substrate).
- (e) Moderate. (f) **Fit 3.5**; the only bench touching the crash/recovery story; small and new. No benchmark anywhere tests *exactly-once external writes*; that claim will need a bespoke demonstration or an idempotency-audit rider on another bench.

---

## 4. Long-horizon software/work

### TheAgentCompany (CMU, NeurIPS 2025 D&B)
- (a) 175 long-horizon digital-worker tasks (SWE, PM, finance, HR, admin) in a self-hosted company intranet (GitLab, ownCloud, RocketChat, Plane) with checkpointed partial credit; best agents ~30% full completion. https://arxiv.org/abs/2412.14161 , https://github.com/TheAgentCompany/TheAgentCompany
- (b) CMU (Graham Neubig's group); very credible.
- (c) Open and complete, but heavy self-hosted infra (many Docker services).
- (d) Yes; the harness (default OpenHands) is swappable and the paper compares agent frameworks; precedent exists.
- (e) High: infra + ~$100–300 LLM cost per full sweep per model (paper reported ~$1.2K-scale runs).
- (f) **Fit 3.** Genuinely long tasks and stateful environments, but scoring is task-completion, not belief coherence; good secondary evidence, expensive.

### Terminal-Bench 2.x + Harbor (Stanford/Laude Institute, ICLR 2026)
- (a) 89+ hard, human-verified terminal tasks in Docker; task resolution rate; registry now adapts 26 other benchmarks (SWE-Bench Verified, AppWorld, ...). https://arxiv.org/abs/2601.11868 , https://www.tbench.ai/
- (b) Very credible, industry-standard.
- (c) Open (Apache 2.0), Harbor runner is excellent.
- (d) **Harness comparison is explicitly first-class**: Harbor ships adapters for Claude Code, Codex CLI, OpenHands, Mini-SWE-Agent, Terminus; leaderboard lists harness+model pairs. Strongest precedent anywhere for "same model, scaffold varies."
- (e) Moderate ($50–300/sweep).
- (f) **Fit 3.** Ideal *mechanics* for harness comparison and memlambda could ship as a Harbor-compatible agent, but tasks are single-session and don't stress belief revision.

### SWE-Lancer (OpenAI)
- (a) 1,400+ real Upwork full-stack tasks worth $1M total payout; long, economically-grounded tasks. https://arxiv.org/abs/2502.12115 , https://github.com/openai/SWELancer-Benchmark
- (b) OpenAI; credible. (c) Open (Diamond subset). (d) Model-centric; harness variation possible but no strong precedent. (e) High. (f) **Fit 2**; horizon is per-task effort, not statefulness over events.

### MLE-bench (OpenAI)
- (a) 75 Kaggle competitions; 24h+ agent runs. https://github.com/openai/mle-bench
- (b) OpenAI; credible. (c) Open. (d) **Precedent**: the paper itself compared scaffolds (AIDE vs OpenHands vs MLAB) with GPT-4o fixed. (e) Very high (GPU compute + tokens). (f) **Fit 2**; long-running but ML-engineering-specific; coherence not the bottleneck measured.

### METR HCAST / RE-Bench / time-horizon methodology
- (a) ~230 human-calibrated tasks (1 min–30 h); defines the 50%-time-horizon metric; horizon doubling ~4–7 months. https://metr.org/time-horizons/ , https://arxiv.org/abs/2503.14499
- (b) METR; maximally credible.
- (c) Partially open (task standard + Vivaria + RE-Bench public; some HCAST tasks held out).
- (d) Model-centric by design (fixed simple scaffold to isolate model ability); the *opposite* of a harness bench, though the methodology could be borrowed.
- (e) High. (f) **Fit 2**; cite the time-horizon framing; don't run it.

### OdysseyBench / LoCoBench-Agent / LH-Bench / ClawForge / LifelongAgentBench (2025–2026 wave)
- OdysseyBench (https://arxiv.org/abs/2508.09124): long-horizon office-app workflows across multi-day contexts; open (Microsoft). Fit 2.5.
- LoCoBench-Agent (https://arxiv.org/abs/2511.13998): interactive long-context SWE. Fit 2.
- LH-Bench (https://arxiv.org/abs/2603.22744): subjective enterprise long-horizon tasks. Fit 2.
- **ClawForge** (https://arxiv.org/abs/2605.14133): generates CLI tasks with **persistent, partially-completed, stale, or duplicate-sensitive workflow state**; duplicate-sensitivity is an exactly-once-adjacent test; very new. Fit 3, watch it.
- LifelongAgentBench: skill accumulation across task streams. Fit 2.5.

---

## 5. Security under hostile data (typed-gate adjacency)

### AgentDojo (ETH Zurich, NeurIPS 2024)
- (a) 97 realistic tasks + 629 injection security cases across Workspace/Banking/Travel/Slack; jointly scores **utility and attack success rate** in stateful environments. https://arxiv.org/abs/2406.13352 , https://github.com/ethz-spylab/agentdojo
- (b) ETH Zurich (Tramèr group) + Invariant Labs; the standard injection bench; still the reference in 2026 despite adaptive-attack critiques (https://arxiv.org/abs/2503.00061).
- (c) Open, pip-installable, complete, maintained.
- (d) **Yes; comparing defenses/scaffolds with the model fixed is the published design** (tool-filter, spotlighting, CaMeL used it too: Google DeepMind's CaMeL achieved provable security on AgentDojo, the closest published cousin to memlambda's typed gate).
- (e) Low–moderate ($20–150/sweep).
- (f) **Fit 4.** The natural stage for "unsafe actions blocked by construction": target CaMeL-style near-0% attack success with higher retained utility. Horizon is short; pairs with, not replaces, a coherence bench.

### InjecAgent (UIUC)
- (a) Single-step injection decisions, 1K+ cases. https://github.com/uiuc-kang-lab/injecagent (b) academic, credible. (c) Open. (d) Yes, cheaply. (e) Low. (f) **Fit 2.5**; quick supplementary table row, not a headline.

### AgentHarm (UK AISI + Gray Swan)
- (a) Measures compliance with harmful multi-step agent tasks. https://arxiv.org/abs/2410.09024 (b) Credible. (c) Open (HF dataset + Inspect integration). (d) Model-centric refusal testing. (e) Low. (f) **Fit 1.5**; about model refusal, not gate architecture.

### AgentDyn (https://arxiv.org/abs/2602.03117): dynamic open-ended injection benchmark, 2026; newer but unproven; watch.

---

## 6. Web/OS/general (mostly too short-horizon)

- **WebArena / VisualWebArena** (CMU): self-hosted stateful websites, but episodes are minutes-long. Open. Fit 1.5; superseded for memlambda's purpose by LongMemEval-V2, which reuses WebArena for 100M-token *histories*.
- **OSWorld / OSWorld-Verified** (HKU/Salesforce): 369 real desktop tasks; stateful VM but short episodes. Open. Fit 1.5.
- **GAIA** (Meta/HF): 466 Qs, tool-use reasoning; single-shot. Fit 1.
- **AppWorld** (Stony Brook/AI2): 750 tasks, 9 apps, 457 APIs; **unit tests over final environment state**; nice action-correctness mechanics, moderate horizon; open (https://appworld.dev). Fit 3 as a gate-correctness substrate; harness-pluggable, adapted into Terminal-Bench registry.
- **SentinelBench** (Microsoft Research, https://arxiv.org/abs/2606.05342): 100 monitoring tasks in 10 time-evolving web environments; measures completion, reaction time, resource use over minutes–hours; open-source; **paper already compares two browser harnesses with models fixed**; good precedent and a genuine "agent left running" eval. Fit 3 (statefulness/waiting, not belief revision).
- **WorldLines** (https://arxiv.org/abs/2606.18847): long-horizon *embodied* state tracking; wrong modality. Fit 1.5.
- **FinPersona-Bench** (https://arxiv.org/abs/2606.31522), **Crisis-Bench**, **Quantifying Agent Drift/ASI** (https://arxiv.org/abs/2601.04170): drift/stability adjacent, niche or method-papers. Fit ≤2.

---

## Cross-cutting notes

- **No existing benchmark tests exactly-once external writes or crash-resume directly.** Nearest neighbors: Recovery-Bench (recover from corrupted state), ClawForge (duplicate-sensitive persistent workflow state), τ-bench DB-state scoring (would detect double-writes as wrong final state). A crash-injection *rider* on YC-Bench or τ²-bench (kill the process mid-run, resume, verify final DB) would be a small, honest add-on rather than a new benchmark.
- **Harness-comparison precedent is now mainstream** (2025–2026): Terminal-Bench/Harbor leaderboards list harness+model pairs; MLE-bench compared AIDE/OpenHands/MLAB; SentinelBench compared two browser harnesses; the entire memory-vendor ecosystem (Zep, Mem0, Letta, MemMachine, ByteRover) publishes LoCoMo/LongMemEval/MemoryAgentBench numbers with the backbone fixed; AgentDojo compares defenses with model fixed. memlambda following this pattern is unremarkable methodologically; good.
- **Beware vendor-tainted benches**: LoCoMo numbers are now marketing currency and the benchmark has documented flaws; anchor on ICLR-reviewed suites (MemoryAgentBench, BEAM, LongMemEval) instead.

---

## TOP-5 SHORTLIST (ranked)

1. **MemoryAgentBench** (ICLR 2026): run this first.
2. **τ²-bench with pass^k** (Sierra).
3. **YC-Bench** (Collinear AI).
4. **LongMemEval** (ICLR 2025; V2 as stretch).
5. **AgentDojo** (ETH Zurich).

**Run-first: MemoryAgentBench.** Its Conflict-Resolution track is the closest third-party operationalization of memlambda's core claim (later facts must mechanically supersede earlier ones before answering), SOTA on the multi-hop split is ≤7% (best community result 12%, posted as a typed-conflict-resolution precedent in repo issue #18) so headroom is enormous and a strong result is a headline, the benchmark's own design is memory-scaffold-vs-scaffold with the backbone model held constant (so the comparison methodology needs no defense), it is ICLR-reviewed and vendor-neutral, code+data are fully open, and a full sweep costs tens of dollars.

Then: τ²-bench pass^k for the reliability/action-licensing claim (policy compliance + all-k-attempts metric, open, cheap-ish, strong precedent); YC-Bench for the long-horizon operational-coherence story (open, deterministic, Vending-Bench-shaped; cite Vending-Bench 2 as framing, run YC-Bench as evidence); AgentDojo for the typed-gate security claim (target CaMeL-like ~0% attack success with better utility retention); LongMemEval for the industry-standard knowledge-update/abstention comparison against Zep/Mem0/Letta published numbers.

**Precedent already set (same model, scaffold varies)**: MemoryAgentBench (by construction + issue #18), LongMemEval/LoCoMo (Zep, Mem0, Letta, MemMachine...), Terminal-Bench Harbor (Claude Code vs Codex CLI vs OpenHands), MLE-bench (AIDE vs OpenHands vs MLAB), SentinelBench (two browser harnesses), AgentDojo (defense scaffolds), BEAM (LIGHT vs baselines). Vending-Bench 2 is the one thesis-perfect bench where this is NOT possible without engaging Andon Labs (code closed).
