# memlambda x MemoryAgentBench Adapter

Overlay adapter for the **Conflict_Resolution / factconsolidation** track of
[MemoryAgentBench](https://github.com/HUST-AI-HYZ/MemoryAgentBench) (ICLR 2026,
MIT; HuggingFace dataset `ai-hyz/MemoryAgentBench`, split
`Conflict_Resolution`). See [BENCH.md](../../BENCH.md) for the broader
evaluation strategy.

## Why This Benchmark

`factconsolidation`'s scoring rule is stated directly in its query template:
*"the newer fact has larger serial number ... solve the conflicts ... by finding
the newest fact with larger serial number."* This maps directly to memlambda's
belief supersession: `(subject, relation)` is the functional key, the serial is
the ordering, and the live belief store tracks the latest justified value.

### Dataset Structure vs. End-to-End LLM Accuracy

Separate the **deterministic upper bound on structured gold facts** from
**end-to-end LLM extraction and answering**:

- **Dataset structure (diagnostic oracle, NOT end-to-end LLM accuracy):**
  on the `Conflict_Resolution` split of `ai-hyz/MemoryAgentBench`, roughly 60%
  of `(subject, relation)` keys are contradicted across context horizons, and
  single-hop (`sh`) and multi-hop (`mh`) share byte-identical contexts so the
  `sh` -> `mh` gap isolates chaining rather than retrieval. A **deterministic
  latest-serial walk over parsed gold triples** reproduces the gold answer on
  100/100 multi-hop questions (0% stale-value exceptions), confirming that
  latest-serial supersession matches the benchmark's scoring semantics.
- **End-to-end LLM evaluation (different pipeline stage):** running this
  adapter end-to-end invokes the configured backbone LLM for open-vocabulary
  triple extraction, nested-question parsing, and hop repair. End-to-end
  scores therefore include LLM extraction and parsing noise and will be lower
  than the deterministic latest-serial walk. No pinned end-to-end result JSON
  is committed in this repository yet; always run with a fixed dataset
  revision, split, and backbone model and report end-to-end accuracy alongside
  extraction and question-parse coverage.

## Module Layout and Import Path

This directory is an overlay package (MemoryAgentBench itself is not vendored).
`handler.py` imports sibling modules from `agent/mab_adapter/`, and `store.py`
imports `MemLambdaAgent` from `agent/` and launches the built `neodymem` daemon
binary (`_build/default/neodymem/bin/neodymem.exe`). Overlaying `handler.py`
alone is not sufficient; keep the full `agent/mab_adapter/` directory intact
alongside `agent/` and add `agent/` to `PYTHONPATH` when invoking from an
external MemoryAgentBench checkout.

| File | Role |
|---|---|
| `__init__.py` | Package marker |
| `backbone.py` | OpenAI-compatible LLM gateway (`Backbone`) plus `MockBackbone` for offline tests |
| `extract.py` | Open-vocabulary triple extractor, nested-question parser, hop-repair callback, and morphological relation normalizer |
| `store.py` | Belief-store facade (`FactStore`) over `agent.MemLambdaAgent`: functional supersession via `revise_propositions` and chain resolution over live beliefs |
| `handler.py` | `MemlambdaAgent` class implementing MemoryAgentBench's `send_message(..., memorizing=...)` interface |
| `run_offline.py` | Standalone evaluation driver over `ai-hyz/MemoryAgentBench` (`Conflict_Resolution`) for smoke runs and extraction diagnostics |
| `diagnose_chainbroke.py` | Per-hop instrumentation and miss-attribution utility for diagnosing chain failures |
| `test_*.py` | 26 offline mock-backbone tests (`test_backbone.py`, `test_extract.py`, `test_store.py`, `test_handler.py`, `test_offline.py`) |

## Dependencies

- **Offline mock tests:** built OCaml binaries (`opam exec -- dune build`) plus
  `pytest` (stdlib runtime only, no LLM or network access).
- **Live end-to-end runs (`run_offline.py` / `handler.py`):** built `neodymem`
  daemon plus Python packages `openai` and `datasets` (for loading
  `ai-hyz/MemoryAgentBench` from HuggingFace) and a reachable OpenAI-compatible
  model endpoint.

## Configuration

Configure the backbone LLM via environment variables (see
[backbone.py](backbone.py)):

- `BENCH_LLM_URL`: OpenAI-compatible base URL (default `http://127.0.0.1:8090/v1`)
- `BENCH_LLM_MODEL`: model ID (default `"local"`)
- `BENCH_LLM_KEY`: API key (default `"sk-local"`)
- `BENCH_LLM_TEMP`: sampling temperature (default `"0"`; set to `""` or `"none"` to omit)
- `BENCH_LLM_THINKING`: set to `"off"` to send `extra_body={"thinking": {"type": "disabled"}}`

## Running

### 1. Offline Mock Test Suite (No LLM or Network Required)

From the repository root, after `opam exec -- dune build`:

```bash
python3 -m pytest -q agent/mab_adapter
```

### 2. Standalone Offline Driver Against a Live Backbone

With `datasets` and `openai` installed and an OpenAI-compatible server running:

```bash
BENCH_LLM_URL=http://127.0.0.1:8090/v1 \
BENCH_LLM_MODEL=local \
BENCH_LLM_KEY=sk-local \
python3 agent/mab_adapter/run_offline.py \
  --sub factconsolidation_mh_6k \
  --limit-q 20 \
  --json /tmp/mab-smoke.json
```

### 3. Wiring Into an External MemoryAgentBench Checkout

Clone `HUST-AI-HYZ/MemoryAgentBench` externally, add `<memlambda>/agent` to
`PYTHONPATH`, and wire `MemlambdaAgent` into MemoryAgentBench's `AgentWrapper`:

```python
from mab_adapter.handler import MemlambdaAgent

# Inside AgentWrapper initialization:
elif self.agent_type == "memlambda":
    self.agent = MemlambdaAgent(workdir=per_context_dir)
```

## Extraction Policy

Extraction uses the configured backbone LLM rather than a hand-written template
parser tuned to benchmark phrasings. Because `factconsolidation` is
open-vocabulary, always report (a) end-to-end accuracy and (b) extraction and
question-parse coverage together so errors can be attributed cleanly across
extraction, supersession, and chain resolution.
