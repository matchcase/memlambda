# memlambda Competitive Landscape: July 2026

Research date: 2026-07-15. Scope: (1) agent memory systems, (2) agent harnesses/scaffolds, (3) long-running/autonomous-operation harnesses, (4) typed/verified/constrained agent execution. For each competitor: (a) what it is, (b) advertised benchmarks + headline numbers, (c) self-authored vs third-party evidence, (d) long-horizon claims.

---

## Category 1: Agent memory systems / memory DBs

### Mem0
- (a) Vector-store fact-extraction memory layer (open source + cloud); the most-adopted standalone memory API.
- (b) **LoCoMo**: paper claims +26% relative LLM-judge improvement over OpenAI memory; graph variant Mem0g leads temporal reasoning (58.13% vs OpenAI 21.71% on time-sensitive Qs); marketing cites ~92.5 overall LoCoMo in some posts; p95 latency 0.200s; ~72% token reduction vs full-context. Paper: https://arxiv.org/html/2504.19413v1 ; https://mem0.ai/research ; https://mem0.ai/blog/ai-memory-benchmarks-in-2026
- (c) **Self-authored**, and publicly disputed: Zep showed Mem0's comparison used a broken Zep implementation ("Is Mem0 really SOTA?": https://blog.getzep.com/lies-damn-lies-statistics-is-mem0-really-sota-in-agent-memory/). Independent evals place Mem0 much lower (Memori Labs eval: Mem0 62.47% vs Memori 81.95% on LoCoMo: https://memorilabs.ai/docs/memori-cloud/benchmark/results/ ; Hindsight paper likewise beats it: https://arxiv.org/pdf/2512.12818).
- (d) Markets "long-term memory" but no long-horizon *operation* evidence; benchmarks are multi-session chat recall (~300 turns), not days/weeks of autonomous action.

### Zep (Graphiti)
- (a) Temporal knowledge-graph memory (bi-temporal edges; facts marked invalid when superseded); the closest *commercial* neighbor to memlambda's supersession story, but at fact/graph level, not proposition/type level, and it does not gate actions.
- (b) **DMR** (Deep Memory Retrieval): 94.8% (gpt-4-turbo) / 98.2% (gpt-4o-mini) vs MemGPT 93.4%; **LongMemEval**: 63.8% vs Mem0 49.0% (+30% relative), some subtasks +100% vs full-context with 90% latency reduction. Paper: https://arxiv.org/abs/2501.13956 ; https://blog.getzep.com/state-of-the-art-agent-memory/
- (c) **Self-authored** (arXiv preprint + own blog); itself challenged; corrected third-party re-run of Zep's 84% LoCoMo claim got 58.44% (https://github.com/getzep/zep-papers/issues/5).
- (d) "Temporal memory" framing; knows when facts stopped being true; positioned for enterprise agents with changing state. No autonomous-operation-duration claims.

### Letta (MemGPT)
- (a) Agent server where memory is in-context and self-edited by the agent (LLM-as-OS); MemGPT lineage.
- (b) **LoCoMo**: Letta Filesystem 74.0% with gpt-4o-mini (their point: plain files beat specialized memory libs); https://www.letta.com/research/ ; **Letta Leaderboard** (own benchmark suite for memory management, May 2025); **sleep-time compute** paper (Pareto gains, ~5x test-time compute reduction on some tasks: https://www.letta.com/blog/sleep-time-compute/ , https://github.com/letta-ai/sleep-time-compute).
- (c) **Self-authored** (research blog + arXiv); MemGPT paper itself is peer-reviewed/widely cited.
- (d) Strongest long-horizon *positioning* in the memory category: "use the same agent indefinitely; across sessions, days, or months"; background sleep-time agents rewrite memory while idle. 2026 comparison posts rank it "the only choice for agents operating independently for days" (https://explore.n1n.ai/blog/ai-agent-memory-comparison-2026-mem0-zep-letta-cognee-2026-04-23). Evidence is architectural, not a duration benchmark.

### LangMem / LangGraph memory
- (a) LangChain's memory SDK (semantic/episodic/procedural) atop LangGraph checkpointer/store.
- (b) No flagship self-benchmark. Appears as a *baseline* in others' LoCoMo runs (78.05% in Memori Labs eval; beaten by Hindsight). p95 latency 59.82s in Mem0's comparison (https://mem0.ai/blog/benchmarked-openai-memory-vs-langmem-vs-memgpt-vs-mem0-for-long-term-memory-here-s-how-they-stacked-up).
- (c) Third-party-measured only (by competitors); no marketing numbers of its own. Still pre-1.0 (0.0.30, Oct 2025) with no built-in memory eval tooling (https://vectorize.io/articles/langchain-memory-alternatives).
- (d) None specific; "long-term memory" as feature only.

### Cognee
- (a) Open-source knowledge-graph + ontology "AI memory" pipeline (ECL: extract-cognify-load), self-improving via feedback weighting.
- (b) **HotPotQA** (multi-hop QA): 0.93 / optimized 0.815 DeepEval-correctness vs base RAG 0.4; head-to-heads vs Mem0, Graphiti, LightRAG (https://www.cognee.ai/blog/deep-dives/ai-memory-evals-0825 , https://www.cognee.ai/blog/deep-dives/knowledge-graph-memory-benchmarks). Also a paper across three multi-hop QA datasets.
- (c) **Self-authored** benchmarks (own eval framework), plus one peer-reviewable paper.
- (d) None; QA-style retrieval evidence only, no operation-over-time claims.

### Memori (GibsonAI)
- (a) Open-source SQL-native memory engine (Postgres/MySQL; entity extraction, relationship mapping).
- (b) Performance-style claims: 10–50 ms responses "2–4x faster than vector search," 80–90% cost reduction vs vector DBs (https://www.marktechpost.com/2025/09/08/gibsonai-releases-memori-an-open-source-sql-native-memory-engine-for-ai-agents/). No accuracy benchmark advertised.
- (c) Self-authored, informal.
- (d) None.

### Memori Labs (distinct product; also arXiv 2603.19935)
- (a) Persistent memory layer + cloud; publishes its own LoCoMo leaderboard.
- (b) **LoCoMo**: 81.95% overall, claims wins over Zep (79.09%), LangMem (78.05%), Mem0 (62.47%) (https://memorilabs.ai/docs/memori-cloud/benchmark/results/ , https://arxiv.org/pdf/2603.19935).
- (c) **Self-authored** re-implementation of competitors.
- (d) "Long-horizon efficiency/context-awareness" framing in the paper; no operation-duration evidence.

### Supermemory
- (a) Memory API/router ("universal memory layer") with research arm.
- (b) **LongMemEval_s**: claims SOTA; 95% Recall@15 with aggregation, ~720 mean added tokens (99.4% context reduction), May 2026 (https://supermemory.ai/research/longmembench/).
- (c) **Self-authored**.
- (d) Markets solving temporal reasoning/knowledge conflicts in 115k+-token histories; retrieval-level only.

### Memobase
- (a) Profile-based user-modeling memory (identity, preferences, evolving context).
- (b) **LoCoMo**: 85.05% on temporal/time-based questions, tested vs Mem0/Zep/LangMem/OpenAI (https://www.memobase.io/blog/ai-memory-benchmark).
- (c) **Self-authored**.
- (d) None beyond multi-session personalization.

### EverMind (EverMemOS / EverOS)
- (a) "Self-organizing memory OS"; aggressive late-2025/2026 entrant with $80k competition; paper arXiv 2601.02163.
- (b) **LoCoMo 93.05%** (claimed SOTA), **LongMemEval 83.00%**, **HaluMem 90.04% recall** (memory-integrity/hallucination benchmark); claims beating full-context LLMs at a fraction of tokens (https://evermind.ai/ , https://www.prnewswire.com/news-releases/evermemos-redefines-efficiency-in-ai-memory-surpassing-llm-full-context-perfomances-with-far-fewer-tokens-in-open-evaluation-302645884.html , https://finance.yahoo.com/news/end-agentic-amnesia-evermind-launches-183200097.html).
- (c) **Self-authored** ("unified evaluation framework" run by EverMind itself over Mem0, MemOS, Zep, MemU: https://evermind.ai/blogs/a-unified-evaluation-framework-for-ai-memory-systems).
- (d) Tagline is literally "Infinite Memory & Long-Term Consistency for AI Agents"; "long-horizon" used for hallucination reduction, not verified operation duration.

### MemOS (MemTensor)
- (a) "Memory operating system" for LLMs; scheduling/lifecycle for plaintext, activation, and parametric memory (EMNLP 2025; arXiv 2507.03724).
- (b) **LoCoMo 88.83**, **LongMemEval 89.20**; +159% temporal reasoning vs OpenAI memory; 60.95% token-overhead reduction; leads **OmniMemEval** (unified eval of 14 commercial memory products) (https://arxiv.org/pdf/2507.03724 , https://github.com/MemTensor/MemOS).
- (c) Mixed: peer-reviewed paper (EMNLP) + self-run comparisons.
- (d) "Ultra-persistent memory," cross-task skill reuse; no operation-duration benchmark.

### Mastra Observational Memory
- (a) TypeScript agent framework's memory subsystem: Observer/Reflector background agents maintain a dense observation log replacing raw history; prompt-cache-friendly.
- (b) **LongMemEval: 94.87% with gpt-5-mini; claims highest score ever recorded**; 84.23% with gpt-4o (beats oracle by 2pts); 95.5% temporal subtask (https://mastra.ai/research/observational-memory).
- (c) **Self-authored** (open-source, reproducible).
- (d) "Bounded, predictable context across many agent/user turns"; long-conversation, not long-operation.

### OpenAI memory (ChatGPT memory / "Dreaming V3")
- (a) Consumer-scale persistent memory in ChatGPT; complete rewrite shipped June 4, 2026 ("Dreaming V3").
- (b) Time-sensitive memory accuracy 9.4% (2024 system) → 75.1% (V3) per coverage (https://aitoolbriefing.com/industry/chatgpt-memory-dreaming-v3-overhaul-2026/); otherwise OpenAI publishes little; used as the *punching-bag baseline* in nearly every competitor's LoCoMo table. 700M weekly users = largest deployment (https://preuve.ai/blog/ai-memory-systems-statistics-2026).
- (c) Mostly third-party/competitor-measured; OpenAI's own numbers sparse.
- (d) None stated re: autonomous operation.

### Google Vertex AI Memory Bank
- (a) Managed long-term memory in Vertex AI Agent Engine / Gemini Enterprise Agent Platform; Gemini-driven async extraction/consolidation; integrates with ADK.
- (b) No public leaderboard numbers; cites a Google Research method "accepted at ACL 2025" as its foundation (https://cloud.google.com/blog/products/ai-machine-learning/vertex-ai-memory-bank-in-public-preview).
- (c) Academic backing (ACL 2025) but no advertised competitive benchmark.
- (d) Sold alongside "long-running agents" as a named product with SLAs at Cloud Next '26 (pause/resume ADK agents: https://developers.googleblog.com/build-long-running-ai-agents-that-pause-resume-and-never-lose-context-with-adk/).

### AWS Bedrock AgentCore Memory
- (a) Managed short-term + long-term memory for Bedrock AgentCore (managed and self-managed extraction strategies; episodic memory at GA).
- (b) **None advertised**; capability/GA messaging only (https://agentmarketcap.ai/blog/2026/04/09/aws-bedrock-agentcore-vs-azure-ai-agent-service-vs-google-vertex-ai-agents-q2-2026).
- (c) N/A.
- (d) "Agents accumulate experience across sessions and adapt over time"; no numbers.

### Others in the memory long tail (brief)
- **Hindsight** (arXiv 2512.12818): retain/recall/reflect memory; LoCoMo 83.18–85.67%, beats Memobase/Zep/Mem0/LangMem; self-authored paper.
- **ByteRover 2.0**: claims **92.2% LoCoMo**, "rewrites the leaderboard"; self-authored (https://www.byterover.dev/blog/benchmark-ai-agent-memory). Coding-agent memory focus.
- **MemU**: memory framework benchmarked by EverMind's suite; self/competitor numbers only.
- **Memvid**: video-codec-compressed memory; compared in 2026 roundups (https://blog.devgenius.io/ai-agent-memory-systems-in-2026-mem0-zep-hindsight-memvid-and-everything-in-between-compared-96e35b818da8).
- **RetainDB**: 88% preference recall / 79% overall LongMemEval, self-published (https://www.retaindb.com/benchmark).
- **Memanto** (arXiv 2604.22085): "**Typed** semantic memory with information-theoretic retrieval for long-horizon agents"; research neighbor using types at the memory level.
- **MemoryAgentBench** (ICLR 2026), **LongMemEval-V2** (May 2026, agentic memory: https://arxiv.org/html/2605.12493v1), **BEAM**, **HaluMem**, **STALE** (memory staleness), **PersistBench** (forgetting), **MemSyco-Bench** (sycophantic memory): the fast-growing eval long tail.

---

## Category 2: Agent harnesses / scaffolds (general)

### Claude Code / Claude Agent SDK (Anthropic)
- (a) Terminal-first coding agent + SDK of the same harness primitives.
- (b) Rides model benchmarks: **SWE-bench Verified** (Opus 4.8 88.6%; SWE-bench Pro 69.2% lead), **Terminal-Bench**, **OSWorld**, **Tau-bench** via model cards (https://www.codesota.com/tasks/swe-bench , https://www.morphllm.com/ai-coding-agent). Harness itself: internal "30+ hours autonomous coding" demos (11k-line app), `/goal` command (May 2026) with community reports of 52-hour unattended runs (https://addyosmani.com/blog/long-running-agents/).
- (c) Model benchmarks self-reported by Anthropic but heavily third-party replicated (SWE-bench leaderboard, METR). Duration claims are anecdotal/internal.
- (d) Strongest long-horizon marketing among harnesses: multi-hour→multi-day autonomy trajectory; METR 50%-time-horizon (Opus 4.6: 14h30m) is third-party (https://metr.org/time-horizons/).

### OpenHands (ex-OpenDevin) + OpenHands Software Agent SDK
- (a) Open-source software-engineering agent platform; SDK paper arXiv 2511.03690.
- (b) **SWE-bench Verified ~72%**; also SWE-bench Multimodal, GAIA appearances (https://localaimaster.com/blog/openhands-vs-swe-agent , https://arxiv.org/pdf/2511.03690).
- (c) Mixed: academic self-eval + public leaderboard verification.
- (d) Cloud/background execution exists; no distinctive long-horizon coherence claims.

### Devin (Cognition)
- (a) Autonomous software engineer product; $26B valuation June 2026, ~$492M ARR (https://the-agent-report.com/2026/06/cognition-devin-1b-26b-valuation-june-2026/).
- (b) Historic **SWE-bench 13.86%** unassisted (2024, first autonomous-agent number); Devin 2.0 ~45.8% unassisted per reviews (https://aitoolranked.com/blog/devin-ai-review). Current marketing is revenue/case-study-led, not benchmark-led.
- (c) Self-reported originally (and famously criticized); third-party reviews since.
- (d) "Long-horizon planning," parallel sessions, improved context retention (Feb 2026); no published duration/coherence benchmark.

### Manus (Butterfly Effect / Monica)
- (a) Consumer/prosumer general autonomous agent (launched Mar 2025).
- (b) **GAIA**: L1 86.5%, L2 70.1%, L3 57.7%; claimed SOTA at launch (https://blog.getbind.co/2025/03/10/manus-ai-agent-what-does-it-mean-for-coding/ , https://futureagi.com/blog/manus-ai-comparison-2025/).
- (c) **Self-reported**, widely questioned reproducibility.
- (d) "Fully autonomous digital agent" positioning; async cloud tasks; no coherence-over-days evidence.

### AutoGPT (Significant Gravitas)
- (a) Original 2023 autonomous-loop project; classic CLI archived; now "AutoGPT Platform" (visual builder, cloud) v0.6.53 as of Apr 2026 (https://github.com/significant-gravitas/autogpt).
- (b) Own **agbenchmark** (agent-protocol harness); no competitive numbers advertised.
- (c) Self-tooling only.
- (d) The brand that coined "leave it running," now surpassed; successors: **SuperAGI**, OpenAGI, AgentGPT (https://blog.buildbetter.ai/best-autogpt-alternatives-in-2026-10-local-ai-agents-compared/).

### CrewAI
- (a) Role-based multi-agent orchestration framework + enterprise platform.
- (b) No flagship self-benchmark; third-party comparisons: GAIA ~71% in one framework bake-off; "30–60% faster than AutoGen on simple orchestration"; heaviest token footprint on simple tasks (https://pooya.blog/blog/crewai-vs-langgraph-autogen-comparison-2026/ , https://qubittool.com/blog/ai-agent-framework-comparison-2026).
- (c) Third-party.
- (d) None.

### AutoGen / AG2 (Microsoft lineage)
- (a) Conversation-based multi-agent framework (AG2 = community fork; AutoGen folded toward MS Agent Framework).
- (b) Third-party bake-offs: GAIA ~68%; wins "open-ended reasoning" at 5–6x cost; AG2 better on multi-turn negotiation (same sources as CrewAI).
- (c) Third-party.
- (d) None.

### LangGraph (LangChain)
- (a) Graph/state-machine agent runtime with checkpointing; de-facto OSS default.
- (b) Third-party bake-offs: GAIA ~76% (best of the OSS frameworks in that run), fastest latency, $0.08/task (https://pooya.blog/blog/crewai-vs-langgraph-autogen-comparison-2026/).
- (c) Third-party; LangChain markets via case studies + LangSmith evals rather than benchmarks.
- (d) Durable execution/checkpointing pitched for long-running workflows; no coherence numbers.

### Google ADK (Agent Development Kit)
- (a) Google's agent framework (1.0 GA Apr 2026; Python/TS/Java/Go), backbone of Gemini Enterprise Agent Platform.
- (b) None advertised for the framework itself; rides Gemini model benchmarks (https://fast.io/resources/google-adk-vs-openai-agents-sdk/).
- (c) N/A.
- (d) Explicit long-running agent support (pause/resume, never-lose-context messaging + SLAs) (https://developers.googleblog.com/build-long-running-ai-agents-that-pause-resume-and-never-lose-context-with-adk/).

### OpenAI Agents SDK
- (a) OpenAI's lightweight agent framework (handoffs, guardrails, sessions; Python/TS).
- (b) None for the SDK; rides GPT model benchmarks (SWE-bench Pro 56.8% GPT-5.4-Codex, etc.).
- (c) N/A.
- (d) None for SDK; Codex cloud carries the long-task story (see Cat. 3).

### smolagents (Hugging Face)
- (a) Minimal code-first agent library (agents write Python).
- (b) GAIA ~73% in third-party bake-off; HF's own GAIA-leaderboard submissions historically (https://qubittool.com/blog/ai-agent-framework-comparison-2026).
- (c) Mixed.
- (d) None.

### Also-rans in harness roundups
Aider (SWE-bench polyglot benchmark, self-run), Cursor (65.7% SWE-bench Verified w/ Sonnet 4.6, third-party), SWE-Agent (academic, SWE-bench), Strands (AWS), Semantic Kernel / MS Agent Framework, Pi, OpenCode, Antigravity (Google), Hermes. Sources: https://www.firecrawl.dev/blog/best-ai-coding-agents , https://ssojet.com/blog/ai-coding-agents-compared , https://gist.github.com/asermax/4fb2be4f6f1fc0d6be1e3966b6e2bb91

---

## Category 3: Long-running / autonomous-operation harnesses

### OpenAI Codex (cloud agents)
- (a) Cloud delegation platform (app + CLI + IDE) for queued background software tasks.
- (b) Official "run long-horizon tasks with Codex" post: **~25 hours uninterrupted, ~13M tokens, ~30k LOC** building a design tool (https://developers.openai.com/blog/run-long-horizon-tasks-with-codex).
- (c) Self-authored demo, not a benchmark.
- (d) Core pitch: queue tasks, walk away, return to PRs.

### Claude Code `/goal` + Anthropic long-run demos
- (a) Goal-directed unattended operation mode (May 2026).
- (b) 52-hour community-reported runs; Anthropic's 30+ hour Sonnet demos (https://addyosmani.com/blog/long-running-agents/ , https://www.oreilly.com/radar/long-running-agents/).
- (c) Anecdotal/self.
- (d) The explicit product thesis: hours → days → weeks.

### Google Jules
- (a) Asynchronous coding agent: clones repo, works in sandboxed cloud VM, returns diffs.
- (b) No benchmark advertised; positioned for long-running maintenance (dependency upgrades, API migrations) (https://www.tembo.io/blog/jules-alternatives).
- (c) N/A.
- (d) Async-by-design; duration unquantified.

### Cursor background agents
- (a) Parallel background agents over one codebase, merging changes.
- (b) None advertised for the background feature; "multi-day sprints compressed into hours" marketing (https://zackproser.com/blog/cursor-agents-review).
- (c) N/A / reviews.
- (d) Parallelism-as-speed, not coherence-over-time.

### Cognition Devin (parallel sessions)
- See Cat. 2; Feb 2026 parallel sessions + context retention for "long-running tasks"; no duration benchmark.

### Cloudflare Agents / durable-execution platforms (Temporal-style patterns)
- (a) Infra for agents that pause/resume/persist (Cloudflare Agents docs list "long-running agents" as a first-class pattern: https://developers.cloudflare.com/agents/concepts/agentic-patterns/long-running-agents/); same story for Vertex/ADK long-running agents with SLAs.
- (b) None (infra reliability, not agent coherence).
- (d) Durability ≠ epistemic coherence; they checkpoint state, they don't revise beliefs.

### Letta
- See Cat. 1; "same agent for days or months," sleep-time compute; closest memory vendor to a long-horizon operations claim.

### The measurement side (who defines "long-horizon" evidence)
- **METR Time Horizons / HCAST / RE-Bench**: 50%-time-horizon; Opus 4.6 at 14h30m (Feb 2026); doubling every ~4.3 months (Time Horizon 1.1, Jan 2026) (https://metr.org/time-horizons/ , https://metr.org/blog/2026-1-29-time-horizon-1-1/). Third-party, the most trusted long-horizon currency.
- **Vending-Bench / Vending-Bench 2 (Andon Labs)**: year-long simulated business, >20M tokens/run; VB2 leader Claude Opus 4.7 $10,936.76 final balance; best AI ≈13% of good-human ($63k); meltdown loops, forgotten orders are the canonical failure modes memlambda targets (https://andonlabs.com/evals/vending-bench , https://arxiv.org/abs/2502.15840).
- **TheAgentCompany** (arXiv 2412.14161), **Tau/Tau²-bench** (pass^k reliability: GPT-4o 61% pass@1 → 25% pass@8), **Terminal-Bench 2.0** (state decay in debugging loops), **UltraHorizon** (arXiv 2509.21766), **WildClawBench** (2605.10912), **CoffeeBench** (2606.16613), **OSWorld**, **WebArena**, **GAIA**. See https://rapidclaw.dev/blog/ai-agent-benchmarks-2026 , https://decodethefuture.org/en/ai-agent-benchmarks-2026/ .

---

## Category 4: Typed / verified / constrained agent execution (closest technical neighbors)

### CaMeL (Google DeepMind)
- (a) Capability-based defense: privileged LLM writes code in a custom interpreted language; quarantined LLM parses untrusted data; capabilities/data-flow policies gate tool use.
- (b) **AgentDojo**: solved 67% of tasks with provable security; near-zero successful injections for GPT-4o; cost 2.7–2.8x tokens (https://simonwillison.net/2025/Apr/11/camel/ , https://www.infoq.com/news/2025/04/deepmind-camel-promt-injection/).
- (c) Peer-visible research (arXiv, DeepMind); effectively self-authored but independently discussed; NeuralTrust's "ten months after CaMeL" notes near-zero production adoption (https://neuraltrust.ai/blog/camel-prompt-injection).
- (d) None; security per-task, not coherence over time. Requires hand-written policies.

### FIDES (Microsoft Research)
- (a) Information-flow-control planner: confidentiality/integrity labels, dynamic taint-tracking, typed-label product lattice, constrained decoding (arXiv 2505.23643).
- (b) **AgentDojo**: stops *all* prompt injections with policy checks; completes ~16% more tasks than basic planner (24% with prompt tuning) on o1/o3/o4-mini (https://arxiv.org/abs/2505.23643 , https://www.microsoft.com/en-us/research/publication/securing-ai-agents-with-information-flow-control/).
- (c) Self-authored research paper (MSR), formal model included.
- (d) None on long-horizon; per-episode security.

### IsolateGPT / SecGPT (WashU et al., NDSS 2025)
- (a) OS-style execution isolation for LLM apps/tools with hub-mediated inter-app interaction.
- (b) Attack-suite evaluation; <30% overhead for 75% of queries (https://arxiv.org/abs/2403.04960 , https://www.ndss-symposium.org/ndss-paper/isolategpt-an-execution-isolation-architecture-for-llm-based-agentic-systems/).
- (c) Peer-reviewed (NDSS).
- (d) None.

### ToolGate (arXiv 2601.04688)
- (a) **Closest execution-side neighbor**: typed symbolic state + Hoare-style pre/postcondition contracts per tool; preconditions gate invocation, postconditions verified before committing state (https://arxiv.org/abs/2601.04688).
- (b) Evaluated on tool-calling suites in-paper (OpenReview under review); no marketed headline number.
- (c) Self-authored research.
- (d) "Verifiable state evolution throughout reasoning"; trajectory-level, but no days-long operation evidence; and its state is a KV world-model, not revisable beliefs with supersession.

### Lean-Agent Protocol / "Type-Checked Compliance" (arXiv 2604.01483)
- (a) Every agentic action treated as a conjecture; **Lean 4 kernel must prove the action satisfies regulatory axioms before execution** (finance: SEC/FINRA/OCC; uses Harmonic AI's Aristotle for autoformalization).
- (b) Domain compliance evaluation in-paper; no standard benchmark.
- (c) Self-authored (April 2026, independent authors).
- (d) None; per-action proof, no belief store, no long-horizon story.

### Lean4Agent / FormalAgentLib (arXiv 2606.06523)
- (a) Lean4 library formally modeling agent workflows/trajectories with pre/postcondition predicates and semantic self-consistency checks.
- (b) Formal-verification case studies; no competitive benchmark.
- (c) Self-authored research.
- (d) Trajectory verification, not sustained operation.

### Cordon (arXiv 2606.17573)
- (a) Semantic transactions for tool-using agents (transactional integrity around tool effects).
- (b)/(c) Research-stage, self-evaluated. (d) None.

### Guardrails AI
- (a) Validator/policy layer around LLM I/O and tools (RAIL specs, validator hub).
- (b) No flagship accuracy benchmark; appears in guardrail bake-offs (https://generalanalysis.com/guides/best-ai-guardrails); criticized as probabilistic/syntactic vs formal needs (arXiv 2604.01483).
- (c) Third-party roundups. (d) None.

### NVIDIA NeMo Guardrails
- (a) Programmable dialogue/safety rails via Colang; NemoGuard models.
- (b) NemoGuard-8B: F1 0.793 on OpenAI Moderation set, 0.875 HarmBench; sub-50ms latency claims (https://generalanalysis.com/guides/best-ai-guardrails).
- (c) Self + third-party moderation-benchmark numbers. (d) None.

### LMQL
- (a) Query/programming language with hard decoding constraints over LLM output.
- (b) Paper-era efficiency evals; largely dormant by 2026. (c) Academic (self). (d) None.

### Guidance (Microsoft)
- (a) Constrained-generation library (grammars, regex-constrained decoding).
- (b) No agent benchmarks; token-efficiency claims. (c) Self. (d) None.

### DSPy Assertions
- (a) Computational constraints inside LM pipelines with assertion-driven backtracking/self-refinement (arXiv 2312.13382).
- (b) Intrinsic/extrinsic pass-rate improvements on its own task suites (up to large relative gains in-paper).
- (c) Self-authored (Stanford NLP), widely reused. (d) None.

### Related security-eval currency
**AgentDojo** is the shared benchmark of this whole category (CaMeL, FIDES, and successors all report on it). Guardrail-attack benchmarking: arXiv 2502.15427. Multi-agent security survey: arXiv 2505.02077.

### Belief-revision research cluster (the memory-side closest neighbors)
- **MnemeBrain** (+ Belief Maintenance Benchmark, BMB): belief-state memory; evidence support/attack chains; explain() provenance. **BMB: 48 deterministic tasks; MnemeBrain 100%, Mem0 29%, every RAG system 0% on contradiction detection** (https://mnemebrain.github.io/mnemebrain-benchmark/ , https://mnemebrain.ai/blog/mnemebrain-hn-post.html). Self-authored benchmark. No action gating, no typed execution.
- **Kumiho** (arXiv 2603.17244): graph-native memory with **formal AGM belief-revision semantics** (proves K*2–K*6 + Hansson postulates); Supersedes edges; Redis+Neo4j. **LoCoMo-Plus 93.3%** judge accuracy (claimed highest, Feb 2026) (https://kumiho.io/pdfs/kumiho_AI_cognitive_memory_paper.pdf). Self-authored. Memory-only; no execution gate.
- **TOKI** (arXiv 2606.06240): bitemporal operator algebra for contradiction resolution in persistent memory. Research.
- **"Supersede"** (arXiv 2606.27472): diagnoses the memory-update gap; shows supersession-correctness training fixes what scale doesn't.
- **Memanto** (arXiv 2604.22085): typed semantic memory for long-horizon agents.

---

## Synthesis

### Currency benchmarks (what the landscape reports on)
1. **LoCoMo**: the memory category's default (Mem0, Zep, Letta, Memobase, EverMind, MemOS, Memori Labs, Hindsight, ByteRover, Kumiho variants). Also the most disputed: Zep-vs-Mem0 implementation fights, known flaws, contamination-style saturation (85–93% claims everywhere).
2. **LongMemEval** (ICLR 2025; V2 May 2026): the rising memory standard (Zep, Supermemory, EverMind, MemOS, Mastra 94.87% "highest ever," RetainDB).
3. **SWE-bench Verified / Pro**: harness/coding currency (Claude Code, OpenHands, Devin, Cursor; Pro emerging as the uncontaminated replacement).
4. **GAIA**: general-agent currency (Manus, framework bake-offs).
5. **AgentDojo**: the security/constrained-execution currency (CaMeL 67%, FIDES 100% injection-blocking).
6. **Long-horizon specialists**: METR Time Horizons (third-party gold standard; Opus 4.6 = 14.5h), Vending-Bench 1/2 (coherence meltdown canon; best AI ≈13% of human), Tau²-bench pass^k (reliability decay), Terminal-Bench 2.0, plus a 2026 arXiv wave (UltraHorizon, WildClawBench, CoffeeBench, LongMemEval-V2, MemoryAgentBench).
7. Integrity-flavored newcomers aligned with memlambda's thesis: **HaluMem, BMB, STALE, PersistBench, OmniMemEval**; small, mostly vendor-authored, land is still up for grabs.

### Whitespace: competitors with NO long-horizon evidence
- Entire **constrained-execution** category: CaMeL, FIDES, IsolateGPT, ToolGate, Lean-Agent Protocol, Lean4Agent, Guardrails AI, NeMo Guardrails, LMQL, Guidance, DSPy; all per-episode/per-action; none demonstrates or even claims coherence over days. Nobody has connected "verified action" to "operating for a long time."
- Most **memory vendors** (Mem0, Cognee, Memobase, Supermemory, Memori x2, Mastra, ByteRover, EverMind, MemOS): their evidence is multi-session *chat recall*, not sustained autonomous *operation*. Even Letta's "days or months" claim is architectural, benchmark-free.
- Most **frameworks** (CrewAI, AutoGen/AG2, smolagents, OpenAI Agents SDK, Google ADK-as-framework): no long-horizon numbers at all.
- Long-horizon *duration* claims that do exist (Claude Code 52h, Codex 25h, Anthropic 30h, METR 14.5h) are **model/harness endurance demos with zero epistemic-integrity measurement**; nobody reports "no contradictory action taken over N hours." BMB's finding that every RAG memory scores 0% on contradiction detection is the single best attack stat for memlambda; Vending-Bench's meltdown failure modes (forgotten orders, tangent loops) are exactly what a justified-belief execution gate is for.

### Closest single competitor
No shipping system combines both halves. The nearest by half:
- Memory half: **Kumiho** (formal AGM belief revision, supersession edges, self-benchmarked) and **MnemeBrain** (belief states + evidence chains + own benchmark), but neither gates actions; **Zep/Graphiti** is the commercial version of supersession without justification logic.
- Action half: **ToolGate** (typed state + Hoare contracts gating tool calls) and the **Lean-Agent Protocol** (kernel-proved action licensing), but both are stateless about beliefs and have no revision story.

**The single closest is ToolGate** (arXiv 2601.04688): it is the only system where a typed, machine-checked state both licenses tool invocation (preconditions) and is updated only through verified postconditions; a typed execution gate over evolving world-state. What it lacks is memlambda's other half: its state is an extracted KV world-model with no belief justification, no contradiction supersession, no long-horizon operation claim, and it's an unadopted preprint. memlambda's defensible position: *the only system where the same typed substrate does belief revision (mechanical supersession) and action licensing (typechecked gate), evaluated on long-horizon operation*; a combination no one in ~60 surveyed systems currently advertises, and for which the natural proving grounds (Vending-Bench 2, METR-style horizons, BMB/HaluMem-style integrity) are held by systems that each own only one axis.
