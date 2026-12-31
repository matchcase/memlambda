# Finite Applicability Selection Pilot (P8)

This is an isolated, LLM-free mechanics experiment evaluating guard-breadth
candidate selection on a finite scenario domain. It uses a frozen 12-scenario
report task: two services (`alpha`, `beta`), three valid page limits (10, 25,
50), and two weekdays (`mon`, `fri`).

Candidates carry typed metadata rather than behavior selected by an identifier:

- a finite `Guard` predicate over services, limits, and days;
- a `Body` describing which requested values the report uses (a fixed service
  is the "wrong entity" case);
- authority, token length, and a retrieval score used by the similarity
  baseline.

`guard_matches` and `execute` read only that metadata, so renaming a candidate
never changes its outcome. Guard-only breadth (`guard_coverage`) ignores body
correctness and token padding: candidates with the same guard score the same
even when one body is wrong or verbose.

## Selection Protocol

`select(strategy, candidates, train, selection, budget)`:

- checks eligibility (unchanged authority/tool contract) for training cases;
- spends **one shared executor budget per selector** across the training and
  selection partitions, recording a per-candidate `Observation` trail;
- rechecks eligibility for every observed pair, so an unauthorized scenario is
  recorded as `unknown` and never as `match`;
- excludes any candidate with observed false applicability (wrong entity or
  false postcondition) for **every** strategy; unavailable authority remains
  `unknown` for that scenario and is not a successful validation;
- ranks the survivors from guard metadata and recorded evidence only, with no
  outcome-oracle calls;
- abstains when no candidate is eligible.

The winner is frozen before the final partition is executed. On abstention the
final metrics keep every held-out task in `all_attempted` and report
`count_abstention` separately instead of hiding the attempts as zero tasks.

Partitions are deterministic and semantic: scenarios are grouped by canonical
service/limit/day/authority key (authorized sets are sorted and deduplicated)
and each group is assigned to exactly one of train, selection, or final, so a
duplicate scenario cannot leak across partitions.

## Output

`run(seed=17, budget=30)` returns versioned deterministic JSON (`schema`:
`p8-applicability/v2`) containing the seed, domain, candidate metadata, declared
budgets, actual per-selector execution usage, partition IDs, per-candidate
validation observations, and final `all_attempted`,
`count_false_applicability`, `count_unknown`, and `count_abstention` counts plus
documented limitations. `selector_inputs` records that training and selection
are both used, that final is not used during selection, and that ranking makes
zero oracle calls.

Run it with:

```sh
python3 research/p8_applicability/experiment.py --out research/p8_applicability/last_run.json
python3 -m unittest discover -s research/p8_applicability -p 'test_*.py'
```

## Current Mechanics Result

With the default seed and a 30-call shared budget, every selector observes the
broad wrong-entity candidate on an `alpha` training case and excludes it. The
exact selector keeps the single-instance candidate (low held-out coverage), the
similarity and length baselines select the `alpha`-only candidate, and the
breadth and breadth-plus-counterexample selectors select the broad candidate,
which matches all four held-out tasks. These are counts from one finite model,
not evidence of generalization.

## Limitations

This is a finite mechanics check only. It has no LLM, tool, remote authority, or
external-effect calls; authority is modeled locally. It uses uniform scenario
counting rather than task-frequency weights. Token length is a cost metric, not
a breadth signal. The results are domain-scoped and are not a production
promotion, certificate, or proof that breadth improves reuse for agent
workloads. A null result, a false-applicability failure, or an unknown-heavy
partition remains a valid outcome.

The five candidates are hand-authored; the generation count is an inventory,
not measured synthesis cost. The `exact` selector is a narrow-guard surrogate
(it ranks fewer guard matches first), and similarity uses a fixed supplied
score. The shared budget counts executor calls, including training; metadata
checks, guard scans, and final evaluation are outside that budget. No larger
domain, learned retrieval baseline, uncertainty estimate, or production
eligibility certificate has been evaluated here.
