import json
import unittest
from unittest import mock

import experiment
from experiment import (
    FALSE_APPLICABILITY,
    MATCH,
    STRATEGIES,
    UNKNOWN,
    Body,
    Candidate,
    Guard,
    Scenario,
    abstention_coverage,
    candidate_set,
    collect_evidence,
    eligibility,
    execute,
    guard_coverage,
    guard_matches,
    run,
    scenarios,
    score,
    select,
    semantic_coverage,
    semantic_key,
    semantic_partitions,
)

SERVICES = experiment.SERVICES


class P8ExperimentTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # Metadata semantics: no candidate identifier drives behavior.
    # ------------------------------------------------------------------
    def test_metadata_drives_behavior_not_cid(self):
        alpha = Scenario("a", "alpha", 10, "mon")
        renamed_negative = Candidate(
            "negative-wrong-beta", Guard(("alpha", "beta")), Body(), 4, SERVICES)
        self.assertEqual(execute(renamed_negative, alpha), MATCH)
        mislabelled_dynamic = Candidate(
            "breadth-dynamic", Guard(("alpha", "beta")), Body("beta"), 4, SERVICES)
        self.assertEqual(execute(mislabelled_dynamic, alpha), FALSE_APPLICABILITY)
        beta_only_guard = Candidate(
            "exact-alpha-10-mon", Guard(("beta",)), Body(), 1, SERVICES)
        self.assertFalse(guard_matches(beta_only_guard, alpha))

    def test_renaming_cid_preserves_behavior_and_breadth(self):
        left = Candidate("name-a", Guard(("alpha", "beta")), Body(), 5, SERVICES)
        right = Candidate("totally-different", Guard(("alpha", "beta")), Body(), 5, SERVICES)
        for scenario in scenarios():
            self.assertEqual(execute(left, scenario), execute(right, scenario))
        self.assertEqual(guard_coverage(left, scenarios()),
                         guard_coverage(right, scenarios()))
        self.assertEqual(score(left, "breadth", scenarios(), {}),
                         score(right, "breadth", scenarios(), {}))

    def test_wrong_entity_only_for_mismatched_service(self):
        negative = next(c for c in candidate_set() if c.cid == "negative-wrong-beta")
        alpha = Scenario("a", "alpha", 10, "mon")
        beta = Scenario("b", "beta", 25, "fri")
        self.assertEqual(execute(negative, alpha), FALSE_APPLICABILITY)
        self.assertEqual(execute(negative, beta), MATCH)

    # ------------------------------------------------------------------
    # Guard-only breadth: independent of body and token padding.
    # ------------------------------------------------------------------
    def test_same_guard_same_breadth_regardless_body_and_token(self):
        domain = scenarios()
        candidates = {c.cid: c for c in candidate_set()}
        for cid in ("breadth-dynamic", "negative-wrong-beta", "breadth-padded"):
            self.assertEqual(guard_coverage(candidates[cid], domain), 1.0)
        widths = [score(candidates[cid], "breadth", domain, {})[0]
                  for cid in ("breadth-dynamic", "negative-wrong-beta", "breadth-padded")]
        self.assertEqual(len(set(widths)), 1)

    def test_guard_coverage_does_not_call_oracle(self):
        with mock.patch.object(experiment, "execute",
                               side_effect=AssertionError("oracle leak")):
            for candidate in candidate_set():
                guard_coverage(candidate, scenarios())

    def test_score_does_not_call_oracle(self):
        candidate = candidate_set()[2]
        with mock.patch.object(experiment, "execute",
                               side_effect=AssertionError("oracle leak")):
            score(candidate, "breadth", scenarios(), {})
            score(candidate, "breadth_counterexample", scenarios(), {candidate.cid: []})
            score(candidate, "similarity", scenarios(), {})
            score(candidate, "token_length", scenarios(), {})
            score(candidate, "exact", scenarios(), {})

    # ------------------------------------------------------------------
    # Eligibility gates observations.
    # ------------------------------------------------------------------
    def test_unknown_is_not_match_and_unauthorized_is_unknown(self):
        candidate = Candidate("c", Guard(("alpha", "beta")), Body(), 1,
                              ("alpha", "beta"))
        narrow = Scenario("n", "alpha", 10, "mon", authorized=("alpha",))
        self.assertFalse(eligibility(candidate, narrow))
        self.assertTrue(guard_matches(candidate, narrow))
        metrics = semantic_coverage(candidate, [narrow])
        self.assertEqual(metrics["count_match"], 0.0)
        self.assertEqual(metrics["count_unknown"], 1.0)

    def test_selection_observations_recheck_eligibility(self):
        candidate = Candidate("c", Guard(("alpha", "beta")), Body(), 1,
                              ("alpha", "beta"))
        train = [Scenario("t", "beta", 10, "mon")]
        selection = [Scenario("u", "alpha", 10, "mon", authorized=("alpha",))]
        result = select("breadth", [candidate], train, selection, budget=10)
        selection_observations = [o for o in result.observations[candidate.cid]
                                  if o.partition == "selection"]
        self.assertTrue(selection_observations)
        self.assertTrue(all(o.outcome == UNKNOWN for o in selection_observations))
        self.assertEqual(result.used, 1)

    # ------------------------------------------------------------------
    # Shared global budget and partitioned oracle use.
    # ------------------------------------------------------------------
    def _partitioned_domains(self):
        domain = scenarios()
        parts = semantic_partitions(domain)
        by_id = {s.sid: s for s in domain}
        return (parts,
                [by_id[s] for s in parts["train"]],
                [by_id[s] for s in parts["selection"]],
                [by_id[s] for s in parts["final"]])

    def test_global_budget_upper_bound_counts_actual_oracle_calls(self):
        parts, train, selection, _final = self._partitioned_domains()
        budget = 7
        real_execute = experiment.execute
        calls = []

        def counting(candidate, scenario):
            calls.append((candidate.cid, scenario.sid))
            return real_execute(candidate, scenario)

        with mock.patch.object(experiment, "execute", side_effect=counting):
            result = select("breadth", candidate_set(), train, selection, budget)
        self.assertLessEqual(len(calls), budget)
        self.assertEqual(result.used, len(calls))
        self.assertTrue(any(sid in parts["train"] for _, sid in calls))
        self.assertFalse(any(sid in parts["final"] for _, sid in calls))

    def test_training_evaluations_are_charged_to_shared_budget(self):
        _parts, train, selection, _ = self._partitioned_domains()
        budget = 4
        with mock.patch.object(experiment, "execute",
                               side_effect=experiment.execute) as patched:
            result = select("breadth", candidate_set(), train, selection, budget)
        self.assertEqual(result.used, budget)
        self.assertEqual(patched.call_count, budget)
        partitions_seen = {o.partition for obs in result.observations.values() for o in obs}
        self.assertEqual(partitions_seen, {"train"})

    def test_no_final_partition_observed_during_select(self):
        parts, train, selection, _ = self._partitioned_domains()
        observed = []
        real_execute = experiment.execute

        def recording(candidate, scenario):
            observed.append(scenario.sid)
            return real_execute(candidate, scenario)

        with mock.patch.object(experiment, "execute", side_effect=recording):
            select("breadth_counterexample", candidate_set(), train, selection, 30)
        self.assertFalse(set(observed) & set(parts["final"]))

    # ------------------------------------------------------------------
    # Violations exclude for every strategy.
    # ------------------------------------------------------------------
    def test_wrong_body_excluded_under_every_strategy(self):
        train = [Scenario("t-alpha", "alpha", 10, "mon"),
                 Scenario("t-beta", "beta", 25, "fri")]
        selection = [Scenario("v-alpha", "alpha", 25, "mon")]
        for strategy in STRATEGIES:
            result = select(strategy, candidate_set(), train, selection, budget=30)
            self.assertIn("negative-wrong-beta",
                          [entry["cid"] for entry in result.excluded])
            self.assertIsNotNone(result.selected)
            self.assertNotEqual(result.selected.cid, "negative-wrong-beta")

    # ------------------------------------------------------------------
    # Abstention.
    # ------------------------------------------------------------------
    def test_abstains_when_no_eligible_candidate(self):
        ineligible = Candidate("wrong-authority", Guard(("beta",)), Body(), 1,
                               ("beta",))
        train = [Scenario("t", "alpha", 10, "mon", authorized=("alpha",))]
        result = select("breadth", [ineligible], train, [], budget=5)
        self.assertTrue(result.abstained)
        self.assertIsNone(result.selected)
        self.assertEqual(result.in_scope, [])

    def test_abstains_after_all_candidates_observed_violating(self):
        violating = Candidate("bad-body", Guard(("alpha", "beta")), Body("beta"),
                              4, SERVICES)
        train = [Scenario("t", "alpha", 10, "mon")]
        result = select("breadth", [violating], train, [], budget=5)
        self.assertTrue(result.abstained)
        self.assertIsNone(result.selected)
        self.assertEqual([e["cid"] for e in result.excluded], ["bad-body"])

    def test_abstention_metrics_keep_held_out_denominator(self):
        domain = scenarios()[:4]
        metrics = abstention_coverage(domain)
        self.assertEqual(metrics["all_attempted"], 4.0)
        self.assertEqual(metrics["count_abstention"], 4.0)
        self.assertEqual(metrics["task_correct_coverage"], 0.0)

    def test_run_abstention_keeps_all_held_out_tasks(self):
        violating = Candidate("bad-body", Guard(("alpha", "beta")), Body("beta"),
                              4, SERVICES)
        with mock.patch.object(experiment, "candidate_set", return_value=[violating]):
            result = run()
        final_size = float(len(result["partitions"]["final"]))
        for row in result["results"]:
            self.assertTrue(row["abstained"])
            self.assertIsNone(row["selected"])
            self.assertEqual(row["final"]["all_attempted"], final_size)
            self.assertEqual(row["final"]["count_abstention"], final_size)

    def test_negative_budget_rejected(self):
        with self.assertRaises(ValueError):
            select("breadth", candidate_set(), [], [], -1)
        with self.assertRaises(ValueError):
            collect_evidence(candidate_set(), [], [], -1, "breadth")
        with self.assertRaises(ValueError):
            run(budget=-1)

    # ------------------------------------------------------------------
    # Semantic partitions.
    # ------------------------------------------------------------------
    def test_semantic_partitions_disjoint_and_group_reordered_authority(self):
        domain = [
            Scenario("d1", "alpha", 10, "mon", ("alpha", "beta")),
            Scenario("d2", "alpha", 10, "mon", ("beta", "alpha")),
            Scenario("d3", "beta", 25, "fri", ("alpha", "beta")),
            Scenario("d4", "alpha", 25, "mon", ("alpha", "beta")),
        ]
        parts = semantic_partitions(domain, seed=3)
        all_ids = [sid for sids in parts.values() for sid in sids]
        self.assertEqual(sorted(all_ids), sorted(s.sid for s in domain))
        self.assertEqual(len(all_ids), len(set(all_ids)))
        location = {sid: name for name, sids in parts.items() for sid in sids}
        self.assertEqual(location["d1"], location["d2"])
        by_id = {s.sid: s for s in domain}
        seen = {}
        for name, sids in parts.items():
            for sid in sids:
                key = semantic_key(by_id[sid])
                if key in seen:
                    self.assertEqual(seen[key], name)
                else:
                    seen[key] = name

    def test_example_partitions_are_frozen_and_disjoint(self):
        first = semantic_partitions(scenarios(), seed=17)
        second = semantic_partitions(scenarios(), seed=17)
        self.assertEqual(first, second)
        flattened = [sid for sids in first.values() for sid in sids]
        self.assertEqual(len(flattened), len(set(flattened)))
        self.assertEqual(set(flattened), {s.sid for s in scenarios()})

    # ------------------------------------------------------------------
    # Output contract.
    # ------------------------------------------------------------------
    def test_run_is_versioned_deterministic_and_complete(self):
        first = run(seed=17)
        second = run(seed=17)
        self.assertEqual(json.dumps(first, sort_keys=True),
                         json.dumps(second, sort_keys=True))
        self.assertEqual(first["schema"], "p8-applicability/v2")
        self.assertEqual(first["seed"], 17)
        self.assertIn("budgets", first)
        self.assertIn("partitions", first)
        self.assertIn("candidates", first)
        self.assertNotIn("larger_frozen_domain", first)
        self.assertFalse(hasattr(experiment, "larger_scenarios"))
        for row in first["results"]:
            self.assertLessEqual(row["execution_used"], row["execution_budget"])
            self.assertIn("validation_observations", row)
            for key in ("all_attempted", "count_false_applicability",
                        "count_unknown", "count_abstention"):
                self.assertIn(key, row["final"])

    def test_selector_inputs_describe_partition_use_accurately(self):
        inputs = run()["selector_inputs"]
        self.assertFalse(inputs["heldout_labels"])
        self.assertTrue(inputs["training_partition_used"])
        self.assertTrue(inputs["selection_partition_used"])
        self.assertFalse(inputs["final_partition_used_during_selection"])
        self.assertEqual(inputs["ranking_oracle_calls"], 0)
        self.assertNotIn("selection_partition_only", inputs)

    def test_observations_are_partition_labeled_and_per_candidate(self):
        domain = scenarios()
        parts = semantic_partitions(domain)
        by_id = {s.sid: s for s in domain}
        observations, used = collect_evidence(
            candidate_set(), [by_id[s] for s in parts["train"]],
            [by_id[s] for s in parts["selection"]], 30, "breadth")
        self.assertEqual(sum(len(items) for items in observations.values()), used)
        for items in observations.values():
            for observation in items:
                self.assertIn(observation.partition, ("train", "selection"))
                self.assertIn(observation.outcome,
                              (MATCH, "notmatch", FALSE_APPLICABILITY, UNKNOWN))


if __name__ == "__main__":
    unittest.main()
