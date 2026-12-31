# Evaluation & Benchmark Strategy

## Core Framing

**memlambda** targets **long-horizon agent coherence**. Mechanized belief
revision (`neodymem`) and statically checked tool execution (`λ-RTool`) address
two halves of the same requirement: keeping an agent's beliefs justified and
its actions licensed against *current* beliefs as task horizons grow.

Accordingly, evaluation reports metrics **as a function of horizon** (events,
episodes, context length, or store size) rather than only as single
point-in-time averages, and compares scaffolds with the backbone LLM held
constant.

## Benchmark Selection Principles

Prefer established, public, third-party benchmarks where **scaffold-vs-scaffold
comparison under a fixed backbone model** is the native methodology. Custom
synthetic benchmarks are reserved for targeted diagnostics (such as
[agent/bench_consistency.py](agent/bench_consistency.py) for input-boundary
contamination and [agent/test_crash_resume.py](agent/test_crash_resume.py) for
write-barrier crash recovery).

## Target Benchmarks

### 1. MemoryAgentBench (ICLR 2026): Conflict Resolution

- **Track:** `Conflict_Resolution` / `factconsolidation`, single-hop (`sh`) and
  multi-hop (`mh`) across increasing context lengths (6k through 262k tokens).
- **What it tests:** Mechanized belief supersession and multi-hop chaining over
  heavily contradicted fact streams with the backbone LLM held constant across
  memory scaffolds.
- **Implementation:** See the overlay adapter in
  [agent/mab_adapter/README.md](agent/mab_adapter/README.md).
- **Reporting discipline:** Report both end-to-end accuracy and extraction
  accuracy separately so extraction noise is not confounded with belief
  supersession or chain resolution. Always compare against same-backbone
  baselines run in the same harness before making cross-system claims.

### 2. τ²-bench (`pass^k`)

- **What it tests:** Action-licensing reliability and run-to-run variance under
  explicit policy and database constraints. Published results show steep
  reliability decay from `pass@1` (>60%) to `pass^8` (<25%), making variance
  reduction under typed constraints a direct test of the execution gate.
- **Crash-injection extension:** Because standard benchmarks do not exercise
  process death mid-write, an optional crash-injection rider kills the harness
  mid-run, resumes from durable state, and verifies final database state.

### 3. YC-Bench (Long-Horizon Operational Coherence)

- **What it tests:** Deterministic, seed-controlled, scaffold-agnostic
  multi-step operation over a simulated year with adversarial clients, requiring
  belief revision from execution outcomes.
- **Relationship to Vending-Bench:** Vending-Bench 1 (arXiv:2502.15840) provides
  important motivation (finding Pearson `r = 0.167` between time-to-context-full
  and operational collapse, indicating coherence failure rather than simple
  context saturation). Because Vending-Bench 2 is closed-source, open
  benchmarks like YC-Bench are used for direct controlled comparisons rather
  than confounded cross-harness leaderboard comparisons.

### Supplementary Benchmarks

- **LongMemEval:** Standard knowledge-update and abstention evaluation against
  published memory-system baselines.
- **AgentDojo:** Typed execution gate under prompt injection, measuring both
  attack success rate and benign utility retention.

## Literature Context

Prior work typically addresses one axis in isolation:

- **Formal belief revision** (e.g., AGM-style memory systems such as Kumiho)
  tracks belief consistency without statically gating external tool execution.
- **Verified or taint-tracked execution** (e.g., CaMeL, FIDES, ToolGate) gates
  tool calls without pairing execution with persistent, revisable long-horizon
  memory.
- **Long-horizon agent benchmarks and endurance runs** measure task completion
  or duration, rarely tracking whether actions contradict active beliefs or
  whether external writes survive process restarts.

The target evaluation metric connecting both halves of memlambda is the rate of
**belief-contradicting or ill-typed actions across increasing horizon length**.

## Scope Discipline

All benchmark claims remain bounded by the system's explicit assumptions:
audit-clean programs, covered sink families, runtime-checkable value violations
versus host-declared provenance trust, and same-backbone controlled comparisons.
The goal is demonstrating a **reliability floor and variance reduction**, not
claiming higher peak backbone intelligence. See
[docs/CLAIM_LEDGER.md](docs/CLAIM_LEDGER.md) for the current evidence boundary.
