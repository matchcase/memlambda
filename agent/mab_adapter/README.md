# memlambda × MemoryAgentBench adapter

Overlay for the **Conflict_Resolution / factconsolidation** track of
[MemoryAgentBench](https://github.com/HUST-AI-HYZ/MemoryAgentBench) (ICLR 2026,
MIT). Full run plan: `docs/plans/memoryagentbench-run.md`. Strategy of record:
`BENCH.md`.

## Why this benchmark

factconsolidation's scoring rule is stated verbatim in its own query template:
*"the newer fact has larger serial number … solve the conflicts … by finding
the newest fact with larger serial number."* **That rule is memlambda
supersession**: `(subject, relation)` is the functional key, the serial is the
ordering, `holds_now` returns the answer. Measured on the real HF data:

- ~60% of `(subject, relation)` keys are genuinely contradicted at every horizon.
- Single-hop and multi-hop share a **byte-identical** context; only the
  questions differ, so the sh→mh gap isolates *chaining*, not retrieval.
- A pure latest-serial walk reproduces the gold answer for **100/100** mh
  questions with a **0% exception rate** (0 need a stale value). RAG melts here
  (published SOTA ≤7%) because it retrieves both the stale and current value for
  a contradicted key and cannot reliably pick the higher serial, and multi-hop
  compounds that at every hop.

## What is committed here (and what is not)

Committed: the adapter only.

| file | role |
|---|---|
| `backbone.py` | one OpenAI-compatible gateway; the SAME backbone drives extraction, question parsing, and every baseline (scaffold-vs-scaffold) |
| `extract.py` | open-vocab triple extractor + nested-question parser + one shared morphological relation normaliser (no phrase whitelist) |
| `store.py` | belief-store facade over `MemLambdaAgent`; real supersession via `revise_propositions`, chain resolution over the live belief set |
| `handler.py` | the `memlambda` agent type plugged into MemoryAgentBench's `AgentWrapper` |
| `run_offline.py` | offline driver over the HF data for fast smoke + extraction-accuracy diagnostics |

**Not** committed: MemoryAgentBench itself. It is cloned into the scratchpad; we
overlay `handler.py` into a working copy at run time rather than vendoring a
fork we would have to keep in sync.

## Extraction is LLM-only, and we own the consequence

Extraction uses the backbone LLM, not a template parser tuned to this
benchmark's phrases (that decision is recorded in the run plan). factconsolidation
is **open** vocabulary, so this is strictly harder than the closed-vocabulary
`PAIRS` extraction memlambda already ships, and reported end-to-end accuracy
**includes backbone extraction noise**. We therefore report two numbers: (a)
end-to-end accuracy (headline) and (b) extraction accuracy (diagnostic), so a
weak cell can be attributed to extraction vs supersession vs chain resolution.

## Config

Backbone via env (defaults to a local llama-server, same as
`agent/bench_competitors.py`): `BENCH_LLM_URL`, `BENCH_LLM_MODEL`,
`BENCH_LLM_KEY`, `BENCH_LLM_TEMP`. For the headline DeepSeek row, point those at
the DeepSeek endpoint; nothing else changes.
