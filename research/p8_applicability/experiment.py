#!/usr/bin/env python3
"""Deterministic, LLM-free P8/R1/R4/R5 applicability pilot.

Candidates are defined and compared purely from metadata: a finite ``Guard``
predicate and a ``Body`` specification.  No branch inspects the candidate
identifier, so renaming a candidate never changes its behavior and semantic
deduplication is possible.

A selector may spend one shared execution budget across training and
selection-validation cases.  It records a per-candidate observation trail,
excludes any candidate with an observed violation (wrong entity, unauthorized
scope, or false postcondition) for every strategy, ranks the survivors without
calling the outcome oracle, and executes only the frozen winner on the held-out
final partition.  With no eligible candidate the selector abstains.
"""
from __future__ import annotations

import argparse
import json
import random
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

SCHEMA = "p8-applicability/v2"
SERVICES = ("alpha", "beta")
LIMITS = (10, 25, 50)
DAYS = ("mon", "fri")
STRATEGIES = ("exact", "similarity", "token_length", "breadth",
              "breadth_counterexample")

MATCH = "match"
NOTMATCH = "notmatch"
FALSE_APPLICABILITY = "false_applicability"
UNKNOWN = "unknown"
OUTCOMES = (MATCH, NOTMATCH, FALSE_APPLICABILITY, UNKNOWN)
PARTITIONS = ("train", "selection", "final")
VIOLATION = "observed_violation"


@dataclass(frozen=True)
class Scenario:
    sid: str
    service: str
    limit: int
    day: str
    authorized: Tuple[str, ...] = SERVICES


@dataclass(frozen=True)
class Guard:
    """Finite predicate metadata; ``None`` means the field is unconstrained."""

    services: Optional[Tuple[str, ...]] = None
    limits: Optional[Tuple[int, ...]] = None
    days: Optional[Tuple[str, ...]] = None


@dataclass(frozen=True)
class Body:
    """Task produced by a candidate; ``None`` means "use the requested value"."""

    service: Optional[str] = None
    limit: Optional[int] = None
    day: Optional[str] = None


@dataclass(frozen=True)
class Candidate:
    cid: str
    guard: Guard
    body: Body
    token_length: int
    authority: Tuple[str, ...] = SERVICES
    retrieval_score: float = 0.0
    version: str = "service-limit-day/v1"


@dataclass(frozen=True)
class Observation:
    sid: str
    partition: str
    outcome: str


@dataclass
class SelectionResult:
    strategy: str
    selected: Optional[Candidate]
    observations: Dict[str, List[Observation]]
    used: int
    budget: int
    in_scope: List[str]
    excluded: List[Dict[str, str]]
    abstained: bool


def scenarios() -> List[Scenario]:
    """The frozen 12-scenario mechanics domain: 2 services x 3 limits x 2 days."""
    return [Scenario(f"s{i:02d}", service, limit, day, SERVICES)
            for i, (service, limit, day) in enumerate(
                (s, n, d) for s in SERVICES for n in LIMITS for d in DAYS)]


def semantic_key(scenario: Scenario) -> Tuple[str, int, str, Tuple[str, ...]]:
    # Canonicalize authority so reordered sets group together.
    return (scenario.service, scenario.limit, scenario.day,
            tuple(sorted(set(scenario.authorized))))


def semantic_partitions(domain: Sequence[Scenario], seed: int = 17) -> Dict[str, List[str]]:
    """Deterministically assign whole semantic groups to disjoint partitions.

    Every scenario sharing a semantic key lands in exactly one partition, so a
    duplicate scenario can never leak across the train/selection/final split.
    """
    groups: Dict[Tuple[str, int, str, Tuple[str, ...]], List[str]] = {}
    for scenario in domain:
        groups.setdefault(semantic_key(scenario), []).append(scenario.sid)
    keys = sorted(groups)
    random.Random(seed).shuffle(keys)
    parts: Dict[str, List[str]] = {name: [] for name in PARTITIONS}
    for index, key in enumerate(keys):
        parts[PARTITIONS[index % len(PARTITIONS)]].extend(groups[key])
    return parts


def candidate_set() -> List[Candidate]:
    return [
        Candidate("exact-alpha-10-mon", Guard(("alpha",), (10,), ("mon",)),
                  Body("alpha", 10, "mon"), 7, ("alpha",), 0.4),
        Candidate("similar-alpha-any", Guard(("alpha",), None, None),
                  Body("alpha", None, None), 4, ("alpha",), 0.9),
        Candidate("breadth-dynamic", Guard(("alpha", "beta"), None, None),
                  Body(None, None, None), 5, SERVICES, 0.6),
        # Broad guard, but the body fixes the wrong entity: false applicability.
        Candidate("negative-wrong-beta", Guard(("alpha", "beta"), None, None),
                  Body("beta", None, None), 4, SERVICES, 0.55),
        # Same guard and body as breadth-dynamic, only token padding differs.
        Candidate("breadth-padded", Guard(("alpha", "beta"), None, None),
                  Body(None, None, None), 12, SERVICES, 0.6),
    ]


def guard_matches(candidate: Candidate, scenario: Scenario) -> Optional[bool]:
    """Evaluate guard metadata: True/False, or None when authority is unknown."""
    if scenario.service not in candidate.authority:
        return None
    guard = candidate.guard
    if guard.services is not None and scenario.service not in guard.services:
        return False
    if guard.limits is not None and scenario.limit not in guard.limits:
        return False
    if guard.days is not None and scenario.day not in guard.days:
        return False
    return True


def execute(candidate: Candidate, scenario: Scenario) -> str:
    """Outcome oracle: match/notmatch/false_applicability/unknown."""
    verdict = guard_matches(candidate, scenario)
    if verdict is None:
        return UNKNOWN
    if not verdict:
        return NOTMATCH
    body = candidate.body
    if body.service is not None and body.service not in candidate.authority:
        return FALSE_APPLICABILITY
    if (body.service is None or body.service == scenario.service) \
            and (body.limit is None or body.limit == scenario.limit) \
            and (body.day is None or body.day == scenario.day):
        return MATCH
    return FALSE_APPLICABILITY


def eligibility(candidate: Candidate, scenario: Scenario) -> bool:
    """Unchanged tool/policy contract check; no held-out outcome is consulted."""
    if not set(candidate.authority).issubset(set(scenario.authorized)):
        return False
    if candidate.body.service is not None \
            and candidate.body.service not in candidate.authority:
        return False
    return True


def guard_coverage(candidate: Candidate, domain: Sequence[Scenario]) -> float:
    """R1/R5 guard-only breadth B_D; body correctness and token length ignored."""
    values = [guard_matches(candidate, scenario) for scenario in domain]
    return sum(value is True for value in values) / len(values) if values else 0.0


def semantic_coverage(candidate: Candidate, domain: Sequence[Scenario]) -> Dict[str, float]:
    counts = {outcome: 0 for outcome in OUTCOMES}
    for scenario in domain:
        result = execute(candidate, scenario) if eligibility(candidate, scenario) else UNKNOWN
        counts[result] += 1
    denominator = len(domain)
    return {
        "all_attempted": float(denominator),
        "count_match": float(counts[MATCH]),
        "count_notmatch": float(counts[NOTMATCH]),
        "count_false_applicability": float(counts[FALSE_APPLICABILITY]),
        "count_unknown": float(counts[UNKNOWN]),
        "count_abstention": 0.0,
        "task_correct_coverage": counts[MATCH] / denominator if denominator else 0.0,
        "false_applicability_rate": counts[FALSE_APPLICABILITY] / denominator if denominator else 0.0,
        "unknown_rate": counts[UNKNOWN] / denominator if denominator else 0.0,
    }


def abstention_coverage(domain: Sequence[Scenario]) -> Dict[str, float]:
    """Held-out metrics when no candidate is eligible: every task is counted.

    Failed attempts are not hidden by reporting zero tasks; the whole held-out
    partition stays in the denominator with an explicit abstention count.
    """
    denominator = len(domain)
    return {
        "all_attempted": float(denominator),
        "count_match": 0.0,
        "count_notmatch": 0.0,
        "count_false_applicability": 0.0,
        "count_unknown": 0.0,
        "count_abstention": float(denominator),
        "task_correct_coverage": 0.0,
        "false_applicability_rate": 0.0,
        "unknown_rate": 0.0,
    }


def _training_order(candidates: Sequence[Candidate],
                    train_domain: Sequence[Scenario]):
    for scenario in train_domain:
        for candidate in candidates:
            yield candidate, scenario


def _validation_order(strategy: str, candidates: Sequence[Candidate],
                      selection_domain: Sequence[Scenario]):
    if strategy == "breadth_counterexample":
        ranked = []
        for scenario in selection_domain:
            predictions = {guard_matches(candidate, scenario) for candidate in candidates}
            ranked.append((-len(predictions), scenario.sid, scenario))
        ranked.sort(key=lambda item: (item[0], item[1]))
        ordered = [item[2] for item in ranked]
    else:
        ordered = list(selection_domain)
    for scenario in ordered:
        for candidate in candidates:
            yield candidate, scenario


def collect_evidence(candidates: Sequence[Candidate], train_domain: Sequence[Scenario],
                     selection_domain: Sequence[Scenario], budget: int,
                     strategy: str) -> Tuple[Dict[str, List[Observation]], int]:
    """Charge training and validation executions against one shared budget.

    Eligibility is rechecked for every observed pair.  An unauthorized scenario
    is recorded as ``unknown`` without invoking the oracle, so it can never be
    observed as a match, and only real oracle calls consume the budget.
    """
    if budget < 0:
        raise ValueError("execution budget must be non-negative")
    observations: Dict[str, List[Observation]] = {candidate.cid: [] for candidate in candidates}

    def observe(candidate: Candidate, scenario: Scenario, partition: str) -> bool:
        eligible = eligibility(candidate, scenario)
        outcome = execute(candidate, scenario) if eligible else UNKNOWN
        observations[candidate.cid].append(Observation(scenario.sid, partition, outcome))
        return eligible

    used = 0
    for candidate, scenario in _training_order(candidates, train_domain):
        if used >= budget:
            return observations, used
        if observe(candidate, scenario, "train"):
            used += 1
    for candidate, scenario in _validation_order(strategy, candidates, selection_domain):
        if used >= budget:
            break
        if observe(candidate, scenario, "selection"):
            used += 1
    return observations, used


def score(candidate: Candidate, strategy: str, domain: Sequence[Scenario],
          observations: Dict[str, List[Observation]]) -> Tuple[float, ...]:
    """Rank existing metadata and recorded evidence; never calls the oracle."""
    breadth = guard_coverage(candidate, domain)
    if strategy == "exact":
        matched = sum(guard_matches(candidate, scenario) is True for scenario in domain)
        return (-float(matched), -candidate.token_length)
    if strategy == "similarity":
        return (candidate.retrieval_score, breadth, -candidate.token_length)
    if strategy == "token_length":
        return (-float(candidate.token_length), breadth)
    if strategy == "breadth":
        return (breadth, -candidate.token_length)
    if strategy == "breadth_counterexample":
        evidence = observations.get(candidate.cid, [])
        matches = sum(item.outcome == MATCH for item in evidence)
        unknowns = sum(item.outcome == UNKNOWN for item in evidence)
        return (breadth, float(matches), -float(unknowns), -candidate.token_length)
    raise ValueError(strategy)


def select(strategy: str, candidates: Sequence[Candidate],
           train_domain: Sequence[Scenario], selection_domain: Sequence[Scenario],
           budget: int) -> SelectionResult:
    """Select with guards plus one shared, bounded execution budget.

    Observed false applicability or other violations exclude a candidate for
    every strategy.  The final partition is never passed here.
    """
    in_scope = [candidate for candidate in candidates
                if all(eligibility(candidate, scenario) for scenario in train_domain)]
    observations, used = collect_evidence(
        in_scope, train_domain, selection_domain, budget, strategy)
    excluded: List[Dict[str, str]] = []
    survivors: List[Candidate] = []
    for candidate in in_scope:
        if any(item.outcome == FALSE_APPLICABILITY
               for item in observations[candidate.cid]):
            excluded.append({"cid": candidate.cid, "reason": VIOLATION})
        else:
            survivors.append(candidate)
    if not survivors:
        return SelectionResult(strategy, None, observations, used, budget,
                               [candidate.cid for candidate in in_scope],
                               excluded, True)
    rank_domain = list(train_domain) + list(selection_domain)
    ranked = sorted(survivors,
                    key=lambda candidate: score(candidate, strategy, rank_domain,
                                                observations),
                    reverse=True)
    return SelectionResult(strategy, ranked[0], observations, used, budget,
                           [candidate.cid for candidate in in_scope],
                           excluded, False)


def _observations_to_json(observations: Dict[str, List[Observation]]) -> Dict[str, List[dict]]:
    return {cid: [asdict(item) for item in items] for cid, items in observations.items()}


def run(seed: int = 17, budget: int = 30) -> Dict[str, object]:
    if budget < 0:
        raise ValueError("execution budget must be non-negative")
    domain = scenarios()
    parts = semantic_partitions(domain, seed)
    by_id = {scenario.sid: scenario for scenario in domain}
    candidates = candidate_set()
    train_domain = [by_id[sid] for sid in parts["train"]]
    selection_domain = [by_id[sid] for sid in parts["selection"]]
    final_domain = [by_id[sid] for sid in parts["final"]]

    results = []
    for strategy in STRATEGIES:
        selection = select(strategy, candidates, train_domain, selection_domain, budget)
        if selection.selected is None:
            final_metrics = abstention_coverage(final_domain)
        else:
            final_metrics = semantic_coverage(selection.selected, final_domain)
        results.append({
            "strategy": strategy,
            "selected": selection.selected.cid if selection.selected else None,
            "abstained": selection.abstained,
            "execution_budget": selection.budget,
            "execution_used": selection.used,
            "eligible_after_training": selection.in_scope,
            "excluded": selection.excluded,
            "validation_observations": _observations_to_json(selection.observations),
            "final": final_metrics,
        })

    return {
        "schema": SCHEMA,
        "seed": seed,
        "domain_version": "service-limit-day/v1",
        "domain": [asdict(scenario) for scenario in domain],
        "candidates": [asdict(candidate) for candidate in candidates],
        "budgets": {"candidate_generation": len(candidates),
                    "execution_per_selector": budget},
        "partitions": parts,
        "selector_inputs": {
            "heldout_labels": False,
            "training_partition_used": True,
            "selection_partition_used": True,
            "final_partition_used_during_selection": False,
            "ranking_oracle_calls": 0,
            "shared_budget_across_candidates": True,
        },
        "results": results,
        "limitations": [
            "finite 12-scenario mechanics model",
            "uniform scenario counting, not task-frequency weighted",
            "no LLM, tool, or remote authority calls",
            "authority is modeled, not remotely rechecked",
            "final partition outcomes are computed only after the winner is frozen",
            "conclusions are domain-scoped, not universal program equivalence",
            "not a production promotion or generalization certificate",
        ],
    }


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, default=17)
    parser.add_argument("--budget", type=int, default=30,
                        help="shared execution budget per selector")
    parser.add_argument("--out", type=Path)
    args = parser.parse_args(argv)
    result = run(args.seed, args.budget)
    encoded = json.dumps(result, indent=2, sort_keys=True) + "\n"
    if args.out:
        args.out.write_text(encoded, encoding="utf-8")
    else:
        print(encoded, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
