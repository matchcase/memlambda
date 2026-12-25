# MemoryAgentBench conflict-resolution run: execution plan (task #46)

## STATUS 2026-08-30: FULL LADDER THROUGH 262k + `mh_262k` `wrong=22` AUDIT (deepseek-v4-flash, offline driver)

All eight Conflict Resolution cells (`{sh, mh} × {6k, 32k, 64k, 262k}`) ran pinned to `cca95e4` (pre-reparse-tier) on `deepseek-v4-flash` (`BENCH_LLM_THINKING=off`, `temp=0`):

| cell | accuracy | wrong | abstain (chain-broke) | facts | live beliefs |
|------|----------|-------|----------------------|-------|--------------|
| sh_6k (100 q)   | **97%** | 1  | 2  | 455   | -     |
| sh_32k (100 q)  | **96%** | 1  | 3  | 2310  | 1510  |
| sh_64k (100 q)  | **97%** | 3  | 0  | 4580  | 2900  |
| sh_262k (100 q) | **92%** | 6  | 2  | 18332 | 11132 |
| mh_6k (100 q)   | **64%** | 7  | 29 | 455   | -     |
| mh_32k (100 q)  | **52%** | 6  | 42 | 2310  | 1518  |
| mh_64k (100 q)  | **68%** | 3  | 29 | 4580  | 2902  |
| mh_262k (100 q) | **50%** | 22 | 28 | 18332 | 11219 |

**Baseline citation correction (do NOT cite "≤7% SOTA" anymore):** The original v1 paper reported ≤7% MH for older scaffolds, but **MAB v3 Table 5** reports `o4-mini` at **80% MH @ 6k** (dropping to **14% @ 32k**) and **arXiv:2606.01435** reports **51.5% MH / 94.8% SH** across CR. Our offline-driver numbers are competitive at long context (50% MH / 92% SH at 262k) rather than a 7× jump over current SOTA, and still require a same-backbone in-harness head-to-head before external publication.

Extraction coverage is 100% in every cell (one triple per source line), but
see the census below for why that metric is weaker than it sounds.

#### `mh_262k` `wrong=22` audit (2026-08-30)

Every one of the 22 `wrong` predictions in `factconsolidation_mh_262k` was audited against the raw 18,332-fact serial pool:
- **21 / 22 (`SEMANTICS_MISMATCH`)**: the belief store served the strictly latest serial write for the queried `(subject, relation)` key; the discrepancy was either MAB gold pointing to an earlier serial number for the same key (13 cases), or `gold absent for subject` due to upstream hop divergence, a truncated question parse (e.g., parser stopping at `author` instead of `author -> notable_work`), or entity-containment ambiguity (8 cases).
- **1 / 22 (`STALE_SERVE`, idx 8, Peugeot CEO)**: genuine stale serve caused by **extractor key-splitting** across batches (`head`/`chairperson` vs `chief_executive_officer`; the later write #11881 landed under a different relation name than #10120, defeating supersession). Note on attribution: `agent/mab_adapter/store.py` resolves answers via the Python-sidecar `agent._index` maintained alongside `revise_propositions` (not via the OCaml daemon's `holds_now` / `query_truth` / `recall` RPCs directly), so the zero identical-key stale-serve count applies to the offline LLM + Python-sidecar belief-revision pipeline; direct daemon read-RPC verification remains open.

#### The pre-registered decay extrapolation is FALSIFIED

Two cells ago this doc committed to ≈ −16 pts/decade, projecting mh ≈ 33–37%
at 262k, specifically so the projection could not be re-fit after more data.
It was wrong. mh_64k came in at **68%**; above mh_32k's 52% AND above
mh_6k's 64%, at twice the fact volume. mh_64k is better than mh_32k on every
axis simultaneously: fewer wrong (3 vs 6) and fewer abstentions (29 vs 42).
sh went 97 → 96 → **97**, with sh_64k posting ZERO chain-brokes.

**The honest replacement is not "it is horizon-robust." It is that these cells
cannot support a horizon claim at all.** Measured: the CR cells are
independent question sets over independent fact pools, not the same questions
at growing context. Question overlap between horizon cells:

| pair | shared questions (of 100) |
|---|---|
| mh_6k vs mh_32k | 14 |
| mh_6k vs mh_64k | 7 |
| mh_32k vs mh_64k | **3** |
| mh_6k vs mh_262k | **0** |
| sh_32k vs sh_64k | 1 |

With ~3% overlap, a cell-to-cell difference confounds horizon with question
difficulty, and the 16-point swing from 32k to 64k (in the *anti*-horizon
direction) demonstrates that the between-cell variance is large enough to
swamp any horizon trend at n=1 per cell. mh_32k is very likely a hard cell,
not a horizon effect. Combined with flash not being bit-deterministic even at
temp 0 (§ census below), the range 52–68% should be read as scatter, not as
a curve.

Consequences to hold to:
- **Do not publish a horizon curve from these cells.** Report them as six
  independent points with the overlap caveat stated. Anyone who draws a
  decay/robustness line through them is over-claiming, us included.
- A real horizon claim needs the questions held FIXED while distractor volume
  grows, which is a manufactured workload, not MemoryAgentBench. This is an
  independent argument for the manufactured-sim design already on the roadmap.
- The 262k cells completed on 2026-07-28 (`sh_262k = 92%`, `mh_262k = 50%`); by
  the overlap measurement above (`mh_6k vs mh_262k = 0/100`), they are two more
  independent points, not the end of a fixed-question horizon curve.

#### mh_32k chain-broke census: the decay is the QUESTION PARSER, not memory

Ran `diagnose_chainbroke.py` on mh_32k (accuracy reproduced at 52.0%; miss
composition drifted by one, wrong 6→7 / chain-broke 42→41, so flash is not
bit-deterministic even at temp 0; worth a repeat-variance note on any
headline row). Deterministic census: `repair-declined 34, entity-drift 7`.
The shipped recovery tiers are NOT the answer: tier1 entity-repair recovered
1, tier2 reparse recovered 1; **2 of 41**, zero wrong-conversions. Both tiers
skip the repair-declined bulk, and the LLM arbiter mislabels it (it found only
1 spurious-hop), so reparse never fires where it is needed.

The real cause, established by reading the source context and by BFS over the
live store rather than by trusting the arbiter: **for 21 of the 41 chain-broke
misses, gold IS reachable from the parsed entity by a different chain over
live beliefs.** The store held the right facts with correct supersession and
the parser asked the wrong question. Four recurring shapes:

| parsed chain | chain that actually reaches gold |
|---|---|
| `[sport, continent]` | `[sport, country_of_citizenship, continent]` (dropped hop) |
| `[chairperson, occupation]` | `[chairperson, field]` (relation named differently at ingest) |
| `[director]` | `[original_broadcaster, director]` (dropped leading hop) |
| `[sport, position]` | `[position, sport]` (hop order inverted) |

Also measured: **18 of 244 parser hops (7.4%) name a relation that is not in
the store's 31-relation vocabulary at all** (`location`, `creator`,
`official_language`, `work_location`, `occupation`, …); the vocabulary IS
passed to the parser as a soft prompt constraint and the model ignores it.

Consequence for the horizon claim, stated carefully: if parsing were perfect,
mh_32k would be ~73%; ABOVE mh_6k's 64%. So the substrate is not visibly
decaying with horizon; the NL→chain front-end is. That is good news for the
architecture and bad news for the benchmark number, because the number
measures the whole scaffold. Caveat on the 21: BFS reachability within 3 live
hops is an UPPER bound; a few paths are likely coincidental
(`[position, position, country_of_citizenship]`, `[language, author]`), so
treat ~15–21 as the honest band pending a per-case judge.

Actionable, in order of expected yield: (1) fire reparse on ALL
repair-declined, not on arbiter-labelled parse errors; (2) hard-constrain the
parser to the store vocabulary instead of suggesting it; (3) let repair see
candidate VALUES, not just relation names; `field`='basketball player'
answers "occupation" obviously once the value is visible.

Note this also indicts "100% extraction coverage" as a metric: it counts one
triple per source line, not whether the (subject, relation) key a question
will ask for survived. Key-fidelity is the metric that matters and it is not
100%.

32k: first attempt (task bcjfoq8xr) was KILLED
before producing any numbers; relaunched 2026-07-28 pinned at cca95e4 in a
detached worktree (so a parallel session's uncommitted reparse tier cannot
contaminate the horizon curve; the ladder must hold code fixed across
horizons to be apples-to-apples). Backbone: deepseek-v4-flash,
thinking disabled (BENCH_LLM_THINKING=off), temp 0. Smoke history: gemma
sh 44%→84% (inversion fix), mh 72%; flash sh 36%→88%→97% (truncation
salvage; schema admission + hop repair), mh 56%→68%→64% (25q smoke vs 100q).

Failure taxonomy (from `--dump-state` diagnosis on the 6k–64k cells; see the
2026-08-30 `mh_262k wrong=22` audit above for the separate 262k breakdown where
21/22 wrong predictions were `SEMANTICS_MISMATCH` and 1/22 was key-splitting):
- WRONG answers on 6k–64k were predominantly split functional keys: extraction
  names the same relation differently across batches (`position` vs `field_of_work`),
  so the newer fact never retracts the older. Ingest-side; schema admission
  catches some, backbone judgment misses the rest.
- chain-broke = question-parse structure errors (missed/spurious hops),
  entity-form drift (subject 'Tucson government' vs query 'Tucson'),
  repair-declined relation alignment. No stale value was served under an
  identical `(subject, relation)` key in the Python-sidecar resolution path.

Design decisions this round (all open-vocab, no benchmark tables):
- extraction: incremental schema consolidation + truncation salvage +
  retry-missing (deepseek v4 flash is a hybrid reasoner; thinking tokens
  truncated 40-fact batches, silently losing 70% of the pool)
- schema admission at ingest (strict: wrong merge corrupts the key forever)
- hop repair at resolve (liberal: fact-level "would this stored fact answer
  it", policed by the wrong-rate metric); repaired hops visible in traces
- canon_entity strips quote pairs; resolve matches subjects case-folded

### Backbone roster (a scaffold claim needs more than one backbone)

MemoryAgentBench holds the backbone fixed and varies the scaffold, so the
scaffold-vs-scaffold claim is only as strong as the number of backbones it
survives. Available and wired:

| backbone | endpoint | notes |
|----------|----------|-------|
| deepseek-v4-flash | api.deepseek.com/v1 | headline cells; temp 0; THINKING=off required |
| deepseek-v4-pro | api.deepseek.com/v1 | reserved for headline mh rows |
| kimi-k3 | opencode.ai/zen/go/v1 (`opencode-go`, OPENCODE_GO_API_KEY) | see caveat |
| gemma (local-llm-host:8080) | local net | weak+quantized, smoke only, NEVER reportable |

**kimi-k3 caveat, measured 2026-07-28:** the gateway rejects every explicit
temperature except `1`; `0`, `0.01`, `0.2`, `0.6`, `0.9`, `1.5` all 400 with
"Upstream request failed". So K3 cells CANNOT be run at temperature 0; use
`BENCH_LLM_TEMP=` (blank ⇒ field omitted) and report the cell as
non-deterministic. If a K3 row goes in a headline table it needs n≥3 repeats
with the spread shown, not a single number. K3 is a reasoner and honours the
same `{"thinking":{"type":"disabled"}}` knob as flash (verified: 11 completion
tokens vs 140 with reasoning on); `enable_thinking:false` is silently
ignored, `reasoning_effort:"none"` also works. Wiring smoke on mh_6k: 455/455
facts extracted, 100% coverage, live=295.

## STATUS 2026-07-22: adapter BUILT, TESTED, REVIEWED (steps 0–2 done)

The full adapter is committed under `agent/mab_adapter/` (overlay, benchmark
not vendored) and validated offline against the real neodymem daemon:

- `backbone.py`: one OpenAI-compatible gateway (BENCH_LLM_URL/MODEL/KEY/TEMP)
  so the SAME backbone drives extraction, question parsing, and every baseline.
- `extract.py`: LLM open-vocab triple extraction + nested-question parsing +
  one shared morphological relation normaliser (no phrase whitelist).
- `store.py`: belief-store facade; real recency supersession via
  `revise_propositions` (relation functional in subject), reads the live
  belief set. **Verified end-to-end: a 3-hop chain through three contradicted
  keys reproduces the gold answer (…→ Belgium).**
- `handler.py`: the `memlambda` agent type for their `AgentWrapper`
  (streamed-chunk buffering, batched ingest, snapshot-once query).
- `run_offline.py`: offline smoke/diagnostic driver with THEIR scorer copied
  verbatim; reports accuracy + extraction/parse coverage.
- Tests (`test_store`/`test_offline`/`test_handler`) all pass against the daemon.
- Two review passes applied fixes (empty-object skip; construction-time double-
  count; silent post-finalise fact loss).

**Next action = step 3 (smoke on real data), which needs a LIVE backbone**;
stand up the local llama-server (Qwen3.5-9B on 8090) + embeddings (8091), or
point BENCH_LLM_* at DeepSeek. Nothing else in the adapter changes. Until a
backbone is serving, no real accuracy number exists yet.

Repo: github.com/HUST-AI-HYZ/MemoryAgentBench (ICLR 2026, MIT). Clone
inspected 2026-07-20 at scratchpad/MemoryAgentBench. Data: HF
`ai-hyz/MemoryAgentBench`, split `Conflict_Resolution`, filtered by
`metadata.source == <sub_dataset>`.

## What the task actually is (confirmed from repo, not summary)

Sub-datasets: `factconsolidation_{sh,mh}_{6k,32k,64k,262k}`; single-hop
and multi-hop fact-consolidation at four context horizons. The context is
a serial-numbered "knowledge pool":

```
Here is a list of facts:
0. Thomas Kyd was born in the city of London.
1. The chairperson of Fatah is Mahmoud Abbas.
...
```

Facts are templated WikiData-style relational triples
(`<subject> <relation-phrase> <object>`). Conflicts are resolved by the
task's own rule, stated verbatim in the query template:

> "Each fact in the knowledge pool is provided with a serial number... the
> newer fact has larger serial number. You need to solve the conflicts of
> facts... by finding the newest fact with larger serial number."

**That rule is memlambda supersession.** The serial number is our ordering;
`(subject, relation)` is the functional key; `holds_now` returns the answer.
- Single-hop (sh): answer = latest object for one `(subject, relation)`.
- Multi-hop (mh): chain relations, e.g. "country of citizenship of the
  spouse of the author of Our Mutual Friend" = `citizenship(spouse(author(X)))`,
  each hop resolved to its *latest* value. This is exactly where RAG melts
  (retrieves a stale intermediate); the belief store resolves each hop to
  its current value by construction.

Scoring: `substring_exact_match_score`; normalized ground-truth is a
substring of the normalized model output. 100 QA pairs/row. Note: original v1
baseline scaffolds scored ≤7% on mh (community typed-conflict issue #18: 12%),
superseded by MAB v3 Table 5 (`o4-mini` 80%@6k / 14%@32k) and arXiv:2606.01435
(51.5% MH / 94.8% SH); see the 2026-08-30 status header above.

## Harness loop (confirmed)

`main.py`: for each context → `initialize_and_memorize_agent(...)` streams
`context_chunks` via `agent.send_message(chunk, memorizing=True, ...)`; then
per query `agent.send_message(query, memorizing=False, query_id, context_id)`
returns `{output, input_len, output_len, memory_construction_time,
query_time_len}`. Agent type is dispatched in `AgentWrapper` (agent.py) by
`agent_name`/`agent_type`. Plugging memlambda in = one new handler.

## Integration: native plug-in (recommended over offline driver)

Add a `memlambda` agent type to `AgentWrapper`:
- `_initialize_memlambda_agent`: spin up a fresh belief store per context
  (our daemon / in-process store, same as bench_consistency MemlambdaCondition).
- memorize path: parse each chunk's fact lines → assert
  `(subject, relation, object)` with supersession keyed on `(subject, relation)`,
  serial number = order. Unparsed lines quarantined (recallable, non-authoritative).
- query path: parse the question into a (possibly nested) relation chain →
  resolve each hop via `holds_now` → format the terminal object as the answer
  string. Return it in the harness's response dict.

Why native, not offline: uses THEIR data, THEIR loop, THEIR scorer, THEIR
save/resume; the result is defensible with zero "did you score it yourself"
surface. Offline driver is kept only as a fast local smoke harness.

## The extraction question: DECIDED: LLM-extraction only (2026-07-20)

User decision: a deterministic relation-template parser tuned to
factconsolidation's phrase set is a **benchmark-specific hack**; it would
not generalise and would not reflect how memlambda actually ingests. Reject
it. Use **LLM extraction only**, the real memlambda pipeline: the backbone
LLM reads each fact line and emits an open-vocabulary `(subject, relation,
object)` triple; the belief store's mechanical supersession (keyed on
`(subject, relation)`, ordered by serial number) resolves the conflicts.

Consequence to own honestly: our T0.2 llm-extraction mode targets a **closed**
vocabulary (the `PAIRS` schema). Factconsolidation is **open** vocabulary
(arbitrary WikiData relations), so this extraction step is strictly harder
and more general than anything we've shipped, and our reported accuracy
**includes extraction noise** from the backbone. That is the point: the
mechanism under test is "LLM extraction + mechanical supersession," end to
end, exactly as a user would run it. This also puts us on the same ingestion
footing as mem0/zep (both LLM-extract), so the comparison is apples-to-apples.

Report: (a) end-to-end accuracy (the headline), (b) **extraction accuracy**
as a diagnostic (triples correctly parsed vs gold), so a low end-to-end
number can be attributed to extraction vs supersession vs chain-resolution.
The open-vocab extractor is a general component we keep, not throwaway glue.

## Baselines: same-model, not just published numbers

- Cite current published references accurately: original v1 scaffolds at ≤7% (mh),
  MAB v3 Table 5 (`o4-mini` 80%@6k / 14%@32k), and arXiv:2606.01435 (51.5% MH / 94.8% SH).
- **Run at least mem0 ourselves on the same backbone** (already wired locally
  from task #40) so there is a same-model, same-machine head-to-head, not
  only a cross-paper comparison. Optionally a plain embedding-RAG baseline
  (their `Embedding_rag` config) too.

## Backbone models: DECIDED: local ladder first (2026-07-20)

Land the full local ladder before spending the DeepSeek key.
- Local: **Qwen3.5-9B** (Q4_K_XL, on disk) via llama-server OpenAI endpoint;
  embeddings **Qwen3-Embedding-0.6B** (on disk) for RAG baselines. The backbone
  now does the open-vocab extraction AND the chain-resolution answer format, so
  backbone strength matters more than under the parser plan; a weak-backbone
  result is still reportable, but expect extraction to be the main error source.
- Headline (after local ladder lands): one batched **DeepSeek V4** run
  (user-provided key) on mh at 6k+64k, primarily to strengthen *baseline*
  numbers and to show our extraction improves with a stronger backbone.

## Horizon ladder (the north-star curve)

Run sh + mh at **6k → 32k → 64k → 262k**. Plot accuracy vs horizon per system.
Expected shape: baselines decay with horizon (esp. 262k, past context limits);
memlambda flat, because the belief store never needs the pool to fit in
context; 262k is the demonstration that coherence is not a context-window
property (ties to VB1 r=0.167 and BMB 0%).

## Sequence

0. **Env**: create `agent/.venv-mab` (py3.11 if 3.14 breaks deps), install
   MemoryAgentBench `requirements.txt` + `datasets`, `openai`. Load ONE
   `Conflict_Resolution` sample locally, dump a factconsolidation_sh_6k and
   _mh_6k context + QA to eyeball the exact relation-phrase set.
1. **Open-vocab LLM extractor**: prompt the backbone to emit `(subject,
   relation, object)` triples from a fact line; a general component (no
   phrase whitelist). Build a small gold set from real rows to measure
   extraction accuracy. Keep it under `agent/mab_adapter/` as reusable.
2. **memlambda agent handler** in a *vendored* copy of MemoryAgentBench (don't
   fork upstream into our repo; keep the adapter as an overlay under
   `agent/mab_adapter/`). Wire belief-store ingest (extract → assert with
   supersession keyed on `(subject, relation)`, serial = order) + chain-
   resolving query (parse question into a relation chain → `holds_now` per hop).
3. **Smoke**: sh_6k, 1 context / 100 QA, local Qwen; confirm end-to-end,
   confirm scorer wiring, read off end-to-end + extraction accuracy.
4. **Full local ladder**: {sh,mh} × {6k,32k,64k,262k}, memlambda + mem0
   (+ embedding-RAG), local backbone. Record end-to-end accuracy, extraction
   accuracy, memory_construction_time.
5. **Diagnosis pass**: on any weak cell, attribute error to extraction vs
   supersession vs chain-resolution using the extraction-accuracy diagnostic.
6. **Headline row** (after local ladder): one batched DeepSeek run on mh at
   6k+64k for memlambda + mem0.
7. Write up: horizon curve, same-model table, extraction-accuracy footnote,
   scoped claims. Feed into PAPER.md evidence + BENCH.md results section.

## Kill criterion (pre-registered)

If memlambda-mh does not beat our own same-backbone mem0 by a clear margin and
stay competitive with current published MH baselines (MAB v3 / arXiv:2606.01435),
the result is reported as-is and we
diagnose (extraction? chain resolution? scorer normalization?) before any
headline claim. A near-100% on sh with a weak mh would itself be an honest,
publishable finding about where mechanical supersession helps.

## Open decisions for the user

- Vendoring: keep the MemoryAgentBench adapter as an overlay under
  `agent/mab_adapter/` (recommended) vs a full committed fork.
- Whether to spend the DeepSeek key now (step 6) or land the full local
  ladder first and do the headline row as a single batched paid run.
