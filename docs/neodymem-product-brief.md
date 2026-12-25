# neodymem as a standalone product: factual brief for market research

**Date:** 2026-07-28
**Author's stance:** everything below about *the artifact* is verified against the
code, the test suite, and measured benchmark output. Everything below about *the
market* is a question, not a claim. This document deliberately contains no
estimate of market size, competitor traction, or willingness to pay, because the
author does not know those things and guessing would poison the research.

**How to use this document.** §1–§7 are ground truth about what exists. §8–§9 are
the candidate businesses. §10 is the actual research assignment; a numbered list
of questions where each one names, in advance, what answer would change the
decision. A researcher should treat §10 as the deliverable and §1–§9 as context.

---

## 1. What neodymem is, in one paragraph

neodymem is a persistent memory substrate for AI agents, written in OCaml, that
stores beliefs rather than documents. Every stored belief carries a machine-checked
justification: the system can be asked *what do I currently believe*, *why do I
believe it* (returning a derivation chain, not a log line), *what was true at time
T*, and *what would change if X were different*. Contradictory updates are detected
rather than accumulated; committing a new fact that conflicts with an existing one
retracts the loser and records the reason, and anything derived from the retracted
belief is invalidated automatically. It is a library plus a single-writer daemon
speaking JSON-RPC over a Unix socket. It is not a database, not a framework, and
currently not a service.

The mechanism is three classical AI techniques wired together: an **ATMS**
(assumption-based truth maintenance, de Kleer 1986) for justification and automatic
retraction, the **Event Calculus** for time-indexed truth (`holds_now`,
`valid_range`, fluents that terminate), and an **ALC description-logic tableau**
for classification against a fixed top ontology. None of these are novel. The claim
is not novelty of technique; it is that nobody currently shipping "AI memory" has
put them under a production-shaped API.

---

## 2. The product surface as it exists today

21 JSON-RPC methods behind a version-gated handshake (`neodymem.hello` →
`neodymem.v1.*`). Grouped by what they're for:

| Group | Methods | What a buyer would call this |
|---|---|---|
| Write | `remember_proposition`, `remember` (needs sidecar, see §4), `remember_derived` | ingest |
| Truth | `holds_now`, `valid_range`, `holds_in` | "what is true now / at T" |
| Explanation | `why` | audit trail / provenance |
| Retrieval | `recall`, `expand`, `conflicts_with`, `expand_conflicts` | search + graph walk |
| Revision | `retract`, `forget` | correction with a reason |
| Hypothetical | `assume`, `diff`, `would_conflict_on_commit`, `commit`, `commit_with_recheck` | what-if / dry-run / TOCTOU-safe write |
| Procedural | `begin_episode`, `end_episode`, `list_episodes`, `invoke_skill` | crash-resumable task state |

Two of these have no obvious analogue in competing products and are worth flagging
to a researcher as the differentiators to price-check:

- **`why`** returns a *computed derivation*, not a stored citation. It walks the
  justification graph. It costs 0.001 ms at p50 over 10k events because it is
  pure graph traversal with no model call.
- **`assume` / `would_conflict_on_commit` / `commit_with_recheck`** are a
  transactional what-if surface: fork a hypothetical world, ask what would break,
  commit only if the world hasn't changed underneath you. This is the shape of a
  concurrency-safe write API, and it exists because the substrate was built for
  agents that act on their beliefs.

---

## 3. What is built and measured

**Code.** 16,686 lines of OCaml (library + daemon), 15,652 lines of tests; a
near-1:1 test ratio. 67 "falsifier" tests, each pinned to a named invariant from
the spec, plus 15 unit modules. MIT licensed. Dependencies are conventional
(LMDB, bin_prot, lwt, cmdliner, yojson). Storage is an append-only log with
LMDB indexes that are rebuildable from the log by replay.

**Latency, measured, 10,000-event store, AMD Ryzen AI 9 HX 370:**

| operation | p50 | p99 |
|---|---|---|
| `why` | 0.001 ms | 0.002 ms |
| `recall` | 0.005 ms | 0.007 ms |
| `forget` | 0.006 ms | 0.013 ms |
| `assume` + `holds_in` | 0.021 ms | 0.042 ms |
| `commit` (no conflicts) | 0.050 ms | 0.125 ms |
| `holds_now` | 5.5 ms | 8.9 ms |
| `expand` (spreading activation) | 9.0 ms | 14.3 ms |
| `recall` + `expand` + filter | 10.8 ms | 17.6 ms |
| `commit` (with conflicts) | 25.3 ms | 44.9 ms |

Read the shape, not the numbers: everything is sub-millisecond *except* the
operations that do real inference. Cost is dominated by an LLM extraction call in
front of the substrate (§9), not by the substrate.

**Benchmark evidence: MemoryAgentBench, Conflict Resolution split.** This is a
third-party benchmark (HuggingFace `ai-hyz/MemoryAgentBench`, MIT). The
Conflict Resolution split feeds a long stream of facts where later facts supersede
earlier ones, then asks what is true now. 100 questions per cell.

| cell | neodymem | wrong answers | abstentions | facts in context |
|---|---|---|---|---|
| single-hop, 6k tokens | **97%** | 1 | 2 | 455 |
| single-hop, 32k tokens | **96%** | 1 | 3 | 2310 |
| single-hop, 64k tokens | **97%** | 3 | 0 | 4580 |
| multi-hop, 6k tokens | **64%** | 7 | 29 | 455 |
| multi-hop, 32k tokens | **52%** | 6 | 42 | 2310 |
| multi-hop, 64k tokens | **68%** | 3 | 29 | 4580 |

Published SOTA on the multi-hop cells is **≤7%**; the best community-built
typed-conflict engine the author is aware of reports **12%**. Backbone for all
rows is `deepseek-v4-flash` at temperature 0 with reasoning disabled.

Three honest qualifications a researcher must carry forward:

1. **These six numbers are not a horizon curve, and should not be sold as one.**
   The benchmark's cells are independent question sets over independent fact
   pools; measured overlap between the 32k and 64k multi-hop cells is 3 questions
   out of 100. A cell-to-cell difference therefore confounds context length with
   question difficulty, and the 16-point swing from 52% to 68% going *up* in
   horizon shows that variance is large. An earlier version of this document
   projected a decay to ~33–37% at 262k from the first two multi-hop points; the
   third point falsified it. Read 52–68% as scatter around a level, not as a
   trend in either direction. Establishing genuine horizon-robustness requires a
   workload that holds questions fixed while distractor volume grows, which this
   benchmark does not provide.
2. **The decay is abstention, not error.** Wrong answers went 7 → 6 while
   abstentions went 29 → 42. The system stops answering rather than starting to
   lie. Whether "refuses to answer rather than confabulating" is a feature anyone
   pays for is a research question (§10.4), not a settled claim.
3. **The decay is in the front-end, not the substrate.** A per-miss census on the
   32k multi-hop cell found that for **21 of 41** abstentions, the correct answer
   was reachable from the parsed entity by a *different* chain over live beliefs;
   the memory held the right facts with correct supersession, and the
   natural-language→query translator asked the wrong question (dropped hops,
   inverted hop order, relation named differently at ingest than at query). With
   perfect parsing the 32k score would be ~73%, i.e. *higher* than the 6k score.
   This is good news about the architecture and a caution about the number: the
   benchmark scores the whole pipeline, and the weak component is the LLM
   scaffolding in front of neodymem, not neodymem. (The 21 is an upper bound from
   graph reachability; the honest band is ~15–21.)

---

## 4. What is designed but NOT built (read this before believing any pitch)

These gaps are load-bearing. A researcher assessing feasibility should assume
every one of them is real work.

- **Semantic retrieval is not wired.** The default embedder is a deterministic
  *lexical* feature-hasher; 256-dim, FNV-1a, word unigrams/bigrams plus character
  trigrams. It matches vocabulary overlap, not meaning. The interface is pluggable
  and a real model can be installed at daemon startup, but nothing ships wired to
  one. **Every mainstream competitor's core feature is semantic recall.** On that
  axis neodymem is currently behind a weekend project.
- **Natural-language ingest is not built.** `remember` (utterance → structured
  belief) requires an AMR parser sidecar. The `sidecar/` directory is empty. All
  current ingest either passes structured propositions directly or uses an
  external LLM extraction step written in Python outside the substrate.
- **No hosted story at all.** Single writer, single process, local Unix socket.
  No authentication: the API explicitly documents that it does not authenticate
  callers. No multi-tenancy. No replication. No cluster. No encryption at rest.
  No TLS. Turning this into an API product means building the entire serving,
  isolation, and tenancy layer from zero.
- **No SDK surface** beyond one Python client mirroring the wire protocol.
- **The NL→query front-end is the weakest link and is not part of the substrate.**
  Per §3, it accounts for roughly half the remaining multi-hop misses. 7.4% of
  generated query hops name a relation that does not exist in the store's
  vocabulary, despite that vocabulary being supplied to the model. This is
  addressable (constrain the parser to the vocabulary rather than suggesting it;
  let relation-repair see candidate values, not just names) but it is unbuilt,
  and it is the component a hosted product would have to be good at.
- **Only one of four benchmark axes tested.** MemoryAgentBench has four:
  Accurate Retrieval, Test-Time Learning, Long-Range Understanding, and Conflict
  Resolution. Only Conflict Resolution has been run. Given that semantic
  retrieval is unwired (above), Accurate Retrieval is likely to score *badly*.
- **No head-to-head baseline.** The comparison above is against *published*
  numbers from other systems, not against mem0/Zep run on the same backbone with
  the same harness. That is the single most important missing experiment and it
  is not hard to do.
- **Self-scored.** The benchmark's own scoring function was copied verbatim into
  an offline driver rather than running through the official harness. The
  numbers should be reproduced through the real harness before being published.
- **Written in OCaml.** Excellent for correctness, a genuine question mark for
  adoption, hiring, and contribution. The daemon-over-socket design mitigates
  this (callers never touch OCaml), but it affects the open-source path.

---

## 5. The one property that is genuinely unusual

Stripped of everything else: **neodymem answers "what is true *now*, and why, given
a stream of updates that contradict each other", and when a belief is withdrawn,
everything derived from it is invalidated automatically, with a reason attached.**

Competing memory products are, architecturally, retrieval systems: they store
things and find them again, with recency heuristics and sometimes an LLM pass to
reconcile. They accumulate. neodymem *collapses*; one live value per functional
key, superseded beliefs popped and recorded.

That collapse is exactly why it wins Conflict Resolution by a wide margin. It is
also the reason it is not obviously a general memory product: the same collapse
that CR rewards is something Accurate Retrieval needs *preserved* and Long-Range
Understanding needs *aggregated*. Generalizing across all four axes means
rebuilding what mem0 and Zep already are, while diluting the outlier property.
A researcher should keep this tension in view: it is the central strategic fact
about this artifact.

---

## 6. Provenance as a possible second axis

The `why` chain is not a log. It is a derivation the system can recompute, and it
is what makes automatic invalidation possible. Two consequences worth
market-testing separately from the memory framing:

- An agent that acted on a belief can be asked, after the fact, what it believed,
  when, and on what basis, and whether that basis has since been withdrawn.
- Cached derived work (in this codebase, "skills"; reusable typed programs) is
  invalidated by truth maintenance: retract a premise, and everything synthesized
  under it is refused with a citation to the retraction.

If any regulatory or procurement regime requires "explain why the system believed
X at the time it acted," this is a compliance mechanism rather than a nicety. §10.6
asks whether such a regime exists in practice or only in vendor marketing.

---

## 7. What it explicitly is not

Naming these prevents a researcher from investigating the wrong category:

- Not a vector database, and not competing with one.
- Not a RAG pipeline.
- Not a context-window manager or compaction tool.
- Not a personalization layer for chat assistants (the "remember the user likes
  Python" category); it could serve that, but nothing about the design is aimed
  at it.
- Not a knowledge graph product, though it contains a graph.
- Not currently multi-user anything.

---

## 8. Candidate product shapes

Each is stated with what it sells, what it requires that does not exist yet, and
what would have to be true about the market for it to work.

**A. Open source + hosted tier.** Publish the substrate, sell a managed endpoint.
*Requires:* semantic embedder wired, auth, tenancy, an SDK, docs, and a serving
layer; realistically the largest engineering item on this list. *Requires of the
market:* enough developers hitting belief-conflict problems to generate inbound
from a public benchmark result.

**B. Belief-consistency layer (narrow).** Not "memory"; a service that answers
"what is the current value of this key given a stream of contradicting updates,
with an audit trail of what was superseded and why." Buyers would be agent-state
reconciliation, record deduplication across systems, policy/config currency, ops
runbook state. *Requires:* far less than A; the differentiated part already
works, semantic recall barely matters. *Requires of the market:* that this pain
is named and budgeted somewhere, rather than being solved by "just use the latest
row."

**C. Audit/provenance layer for agent decisions.** Sells §6 rather than §5.
*Requires:* integration adapters for whatever frameworks buyers actually run.
*Requires of the market:* a live compliance driver (§10.6).

**D. On-prem deployment + integration, high price, low volume.** The author's
stated preference. Sells a bespoke deployment plus the engineering to fit it.
*Requires:* essentially nothing new technically; it requires *the author's time*,
which is the scarce resource. *Requires of the market:* buyers who have this
problem, buy on-prem, and can be reached by one person without a sales function.

**E. Don't spin out: publish and keep the leverage.** Open-source the substrate,
publish the Conflict Resolution result, and let it function as credential and
lead-generator rather than as a business. Cost is near zero, downside is near
zero, and it preserves optionality on A–D. This is the author's current default
and the bar the others must beat.

---

## 9. Cost structure skeleton

Marked so a researcher can fill in the unknowns rather than trusting a guess.

- **Substrate compute: negligible.** Sub-millisecond operations, single process,
  runs on a laptop. Not a cost center at small scale.
- **Extraction: the entire variable cost.** Turning text into beliefs is an LLM
  call per batch of facts. At benchmark scale this dominates by orders of
  magnitude. A fine-tuned small model for extraction is the obvious lever and is
  the soundest of the author's original ideas; it is the difference between
  viable and non-viable gross margin. *Unknown: what competitors charge per unit
  of ingest, and therefore what margin is available.*
- **Storage: cheap.** Append-only log plus LMDB.
- **Human: one person, part-time.** The binding constraint on every option.

---

## 10. The research assignment

Each question names what answer would change the decision. Answers of the form
"it depends" are not useful here; approximate-but-committed is better than
hedged.

**10.1: Who is actually paying for agent memory in mid-2026, and out of whose
budget?** Is it a line item, or is it bundled into an agent platform? Name real
buyers if findable.
*Changes what:* if there is no independent line item, options A and B collapse
into "feature of someone else's platform" and the spinout is dead.

**10.2: Have the model providers absorbed this?** OpenAI, Anthropic, and Google
memory features as of mid-2026: what do they cover, and does a third-party memory
layer still have a reason to exist for a team already on one of those platforms?
*Changes what:* if native memory is good enough for the common case, the only
survivable positioning is the narrow, non-chat one (option B).

**10.3: Competitive census.** For each of mem0, Zep/Graphiti, Letta/MemGPT,
Cognee, Supermemory, LangMem, and anything newer: what do they actually do about
*contradicting updates*? Do they detect conflicts, or last-write-wins? Do they
expose provenance? Do any publish MemoryAgentBench numbers?
*Changes what:* if two or more have shipped real conflict handling since the
benchmark's SOTA numbers were published, the 52–97% advantage is stale and the
entire thesis needs re-founding.

**10.4: Is belief conflict a felt pain or a benchmark artifact?** Search
practitioner sources (issue trackers, forums, incident writeups) for teams
describing agents acting on stale or contradicted state. Is it named? Is it
attributed to memory, or to prompting?
*Changes what:* this is the single highest-leverage question. If the pain is real
and named, option B is a business. If it only exists inside benchmarks, none of
A–D are, and option E is correct by default.

**10.5: Is MemoryAgentBench respected?** Who cites it, who runs it, is it
considered a credible yardstick or an obscure academic artifact?
*Changes what:* determines whether "we beat SOTA 7× on CR" is a credential or a
curiosity, and therefore whether option E generates any inbound at all.

**10.6: Is there a compliance driver for decision provenance?** EU AI Act
logging obligations, financial-advice record-keeping, healthcare decision audit,
or sector procurement requirements; does any of them actually require explaining
*why a system believed something* at the time it acted, in a way that ordinary
logging fails to satisfy?
*Changes what:* a real requirement makes option C viable and gives option D its
buyer. Absence makes provenance a nice-to-have.

**10.7: Pricing models in the category.** Per-token ingest, per-stored-memory,
per-seat, per-agent, flat platform fee? What do published price pages say?
*Changes what:* determines whether the extraction cost in §9 leaves any margin.

**10.8: Funding and traction reference points.** What have memory-layer startups
raised, at what stage, on what evidence of traction? Are any dying or being
acquired?
*Changes what:* calibrates whether a solo, unfunded entrant can reach escape
velocity, or whether the category is already past the window for one.

**10.9: Does on-prem demand exist?** Are there buyers who require agent
infrastructure to run inside their own perimeter, and do they buy from
single-person vendors?
*Changes what:* option D lives or dies here, and D is the option that best fits
the author's constraints.

**10.10: Is OCaml a blocker?** Precedent for infra products in non-mainstream
languages succeeding when the interface is language-agnostic.
*Changes what:* if it is a real blocker, the open-source path (E) weakens, and a
hosted-only shape (A) becomes relatively more attractive.

**10.11: Is the eval itself a product?** Is anyone selling agent-memory
evaluation, benchmarking, or reliability measurement as a service?
*Changes what:* the author has built substantial benchmark harness infrastructure
alongside the substrate. If evaluation is a market, that is a second, unexamined
option.

---

## 11. Feasibility constraints

- One independent researcher. Further development depends on evidence of demand.
- Stated ideal: a product that sells itself; i.e. inbound-driven, minimal sales
  motion. Willing to run a small production API; willing to do high-fee on-prem
  deployments.
- **Open question.** Confirm ownership and redistribution rights before
  publication or sale.

---

## 12. Falsifiers

Stated in advance so the conclusion cannot be back-fitted.

- **If 10.3 shows two or more competitors have shipped real conflict resolution,**
  the technical advantage is not durable and the answer is option E.
- **If 10.4 finds no practitioner naming this pain,** there is no product here,
  only a benchmark result; option E.
- **If 10.2 shows native provider memory covers the common case,** options A and C
  are not viable for a solo founder.
- **If 10.6 finds no compliance driver,** provenance is a feature, not a wedge.
- **The horizon-robustness claim is already retired**: not falsified, but shown
  to be unsupportable from this benchmark (§3, qualification 1). Any pitch that
  leans on "holds up at long context" needs a purpose-built workload first, and
  a researcher should discount that claim until one exists.
- **Conversely:** if 10.4 and 10.9 both come back positive, option B or D is a
  real business and the correct move is to wire a semantic embedder, run the mem0
  head-to-head, and publish.
