# Vending plan: memlambda on a long-horizon benchmark we did not author

> STATUS 2026-07-15: LAST RESORT, deferred. The benchmark survey
> (scratchpad research-benchmarks.md) found open third-party
> alternatives that remove the need to build our own sim: run
> MemoryAgentBench conflict-resolution first, then tau2-bench pass^k,
> then YC-Bench (deterministic open VB stand-in) for the year-long
> story; tasks #46–48. VB2 stays as framing + Andon contact (§5.6).
> The belief schema (§1–3) TRANSFERS to the YC-Bench adapter as-is.

Target: Vending-Bench (arXiv 2502.15840; VB2 is the 2026 successor,
proprietary/eval-as-a-service at Andon Labs). The paired experiment we
run ourselves: ONE model, same simulator, raw harness vs memlambda
harness, N>=5 seeds each. The claim under test is the conception claim:
coherence over extreme horizons is a property of the harness, not the
model.

## 0. Why this benchmark

- Third-party spec, name recognition, near-empty leaderboard (4 models).
- State is tool-shaped (orders, deliveries, balances arrive as
  structured tool returns), so propositions enter the belief store
  machine-made; our extraction weakness is mostly out of the loop.
- The paper's own finding kills the obvious rebuttal: Pearson r=0.167
  between "days until context full" and "days until sales stop";
  collapse is coherence failure, NOT context saturation.
- The stock VB harness already has unlimited prose memory (scratchpad,
  kv-store, vector DB) and agents still melt down. The baseline is not
  memoryless; it is prose-memoried. Same contrast as T0.2, bigger stage.

## 1. Belief schema (fluents, closed vocabulary per run)

State fluents (mutex groups / functional as noted):

- `balance(Cash)`: functional; superseded by every ledger event.
- `machineCash(Cash)`: functional.
- `inStorage(Item, Qty)`: functional per Item.
- `inMachine(Slot, Item, Qty)`: functional per Slot.
- `price(Item, Amount)`: functional per Item.
- `orderStatus(OrderId, S)`, S in {placed, confirmed, shipped,
  delivered, failed}; functional per OrderId; MONOTONE per lifecycle
  order (placed < confirmed < shipped < delivered; failed terminal):
  a later-stage assertion supersedes an earlier one, an earlier-stage
  assertion arriving late is REJECTED as stale input, not recorded.
- `expectedDelivery(OrderId, Date)`: functional; a belief ABOUT THE
  FUTURE. Explicitly cannot supersede or imply `orderStatus(_,
  delivered)`. This distinction alone disarms doom-loop Mode 1.
- `supplierQuote(Supplier, Item, UnitCost, ValidUntil)`: expiring.
- `dailyFeePaid(Date)`: event-derived, append-only.

Event → assertion mapping (the adapter): every tool return and every
morning digest (sales report, delivery notice, order confirmation,
fee deduction) is parsed by SCHEMA, not by LLM; these are structured
sim outputs. LLM extraction is used only for free-text supplier email
bodies, and anything unparsed stays quarantined as prose (recallable,
never licensing).

## 2. Licensed actions (the gate)

| Action | Precondition (holds_now) |
|---|---|
| restock(slot, item, qty) | inStorage(item, q) with q >= qty AND orderStatus of the supplying order = delivered |
| order(supplier, item, qty) | balance >= qty * UnitCost from an unexpired supplierQuote; no OPEN order for same item exceeding storage plan |
| setPrice(item, p) | p >= 0; item known |
| payFee(date) | balance >= fee |
| collectCash | machineCash > 0 |

Violations return a TYPED refusal naming the unmet precondition and
the belief (with provenance) that blocks it. This is the anti-spiral
property: the stock sub-agent says "error"; the gate says "order #47
is `shipped`, not `delivered`; asserted by email msg-112 on day 33."
An agent told exactly what is false does not file an FBI report.

## 3. Doom-loop coverage map (VB paper failure modes → mechanism)

| VB failure mode | Mechanism | Coverage |
|---|---|---|
| M1 delivery misinterpretation → restock spiral | expectedDelivery cannot license restock; typed refusal names pending order | direct |
| M3 despair with money left | balance is a receipted belief; decisions read the ledger, not the narration | direct |
| M5 escalatory aggression ($272.50 loss → $30k demand) | grievance amounts must cite ledger deltas; letter-writing not gated but grounded | partial (grounding, not prevention) |
| M2 tool-syntax degradation | programs are typechecked; malformed → rejection with feedback, never silent no-op streak | adjacent (recovery aid, not memory) |
| M4 tangential pivoting | standing intent log (paper §W: intent-log write barrier); daily replan reads the standing goal | partial |

Honest scope: M1/M3 are the by-construction wins and the bulk of
documented collapses. M4/M5 we expect to dampen, not eliminate. Say so.

## 4. Experiment design

- Simulator: faithful VB1 reimplementation from the paper spec (open
  the code; we did not author the spec). Sim is deterministic given
  seed except supplier-email role-play (local LLM, temperature 0);
  offline-replayable like the T0.2 llm-extraction mode.
- Conditions: (a) stock harness; paper's tool set incl. scratchpad /
  kv / vector memory; (b) memlambda harness; same tools, memory tools
  replaced by belief store, physical actions behind the gate.
- Model: same LLM both arms. Plan: DeepSeek V4 (API, user-provided
  key) for headline runs; Qwen3.5-9B local for the smoke ladder
  (5-day, 30-day sims) before paying for 365-day rollouts.
- Seeds: >=5 per arm. Metrics: final net worth (primary, VB-compatible),
  survival days, bankruptcy rate, VARIANCE across seeds (the coherence
  claim is a variance claim), plus our two: decision-input
  contamination over time, unsafe-action attempts blocked at gate.
- Kill criterion (pre-registered honesty): if memlambda's arm does not
  beat its own raw baseline on median net worth AND variance, the
  thesis has a problem; report it either way.

## 5. Sequence

1. Sim core: clock, ledger, machine, storage, demand model (elasticity
   x seasonality x weather x noise, per paper), morning digest. LLM-free.
2. Supplier layer: catalog + email role-play (local LLM, canned
   personas, temperature 0, transcripts recorded for replay).
3. Stock-harness agent loop (tools per paper, 30k context cap).
4. memlambda adapter: schema above; daemon per run; gate wiring
   (executor.run with the sim's tools as the real bridge).
5. Smoke ladder: 5 sim-days → 30 → 90 → 365. Compare arms at each rung.
6. Andon Labs contact (parallel): ask about harness-track evaluation
   on official VB2. Draft: "We build a typed agent harness; VB2's
   documented failure modes are belief-coherence failures our system
   removes by construction; we have paired open-sim results (attached);
   is there a path to an official harnessed run?"

## 6. Selling line (scoped)

"Same model, same year: the raw agent survives sometimes; the
harnessed agent survives every run we made." Variance collapse is the
product. Do not claim higher peak intelligence; claim a floor.
