"""Driver tests: scorer parity, fact-line parsing, and a mock end-to-end.

The end-to-end uses a MockBackbone (no network) but a REAL FactStore (needs
the daemon binary), so it exercises extract -> ingest -> resolve -> score with
deterministic backbone replies. Run: python3 agent/mab_adapter/test_offline.py
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from backbone import MockBackbone  # noqa: E402
from run_offline import (fact_lines, normalize_answer,  # noqa: E402
                         substring_exact_match_score, run)


def test_scorer_matches_benchmark():
    # normalize_answer: lowercase, strip punctuation, drop a/an/the, collapse ws
    assert normalize_answer("The  Soviet Union.") == "soviet union"
    assert normalize_answer("Russellville") == "russellville"
    # substring match: normalized gold is a substring of normalized prediction
    assert substring_exact_match_score("It is Belgium.", "Belgium")
    assert substring_exact_match_score("the answer is Soviet Union", "soviet union")
    assert not substring_exact_match_score("India", "Belgium")
    print("ok test_scorer_matches_benchmark")


def test_fact_lines():
    ctx = ("Here is a list of facts:\n"
           "0. Thomas Kyd was born in the city of London.\n"
           "1. The author of Our Mutual Friend is Charles Dickens.\n"
           "\n"
           "some trailing prose without a serial")
    lines = fact_lines(ctx)
    assert lines == ["Thomas Kyd was born in the city of London.",
                     "The author of Our Mutual Friend is Charles Dickens."], lines
    print("ok test_fact_lines")


def _mock_backbone():
    """Extraction of a 4-line pool + parse of one 3-hop question, scripted."""
    mb = MockBackbone()
    # extraction: one JSON array echoing indices 0..3
    triples = [
        {"i": 0, "s": "Our Mutual Friend", "r": "author", "o": "Charles Dickens"},
        {"i": 1, "s": "Our Mutual Friend", "r": "author", "o": "Charles Darwin"},
        {"i": 2, "s": "Charles Darwin", "r": "spouse", "o": "Amala Paul"},
        {"i": 3, "s": "Amala Paul", "r": "country of citizenship", "o": "Belgium"},
    ]
    mb.on("Facts:", json.dumps(triples))
    mb.on("New relation name:", '{"same_as": null}')  # schema admission
    mb.on("Question:",
          json.dumps({"entity": "Our Mutual Friend",
                      "chain": ["author", "spouse", "country of citizenship"]}))
    return mb


def test_mock_end_to_end():
    context = ("Here is a list of facts:\n"
               "0. The author of Our Mutual Friend is Charles Dickens.\n"
               "1. The author of Our Mutual Friend is Charles Darwin.\n"
               "2. Charles Darwin is married to Amala Paul.\n"
               "3. Amala Paul is a citizen of Belgium.\n")
    questions = ["What is the country of citizenship of the spouse of the "
                 "author of Our Mutual Friend?"]
    answers = [["Belgium"]]
    rep = run("factconsolidation_mh_6k", _mock_backbone(),
              row=(context, questions, answers))
    assert rep["facts"] == 4, rep
    assert rep["extracted_triples"] == 4, rep
    assert rep["live_beliefs"] == 3, rep   # author supersession -> 3 keys
    assert rep["questions_parsed"] == 1, rep
    assert rep["correct"] == 1, rep
    assert rep["accuracy"] == 1.0, rep
    assert rep["reparse_recovered"] == 0, rep
    assert rep["reparse_correct"] == 0, rep
    print("ok test_mock_end_to_end")


def test_mock_reparse_recovery():
    """Chain-broke on first parse triggers reparse_question and surfaces counters."""
    mb = MockBackbone()
    triples = [
        {"i": 0, "s": "Our Mutual Friend", "r": "author", "o": "Charles Dickens"},
        {"i": 1, "s": "Our Mutual Friend", "r": "author", "o": "Charles Darwin"},
        {"i": 2, "s": "Charles Darwin", "r": "spouse", "o": "Amala Paul"},
        {"i": 3, "s": "Amala Paul", "r": "country of citizenship", "o": "Belgium"},
    ]
    mb.on("Facts:", json.dumps(triples))
    mb.on("New relation name:", '{"same_as": null}')
    # Hop-repair declines the bad relation so first resolve breaks and triggers reparse
    mb.on("Question relation:", '{"match": null}')
    # Put the more specific reparse matcher BEFORE the generic "Question:" matcher
    mb.on("Failed parse:",
          json.dumps({"entity": "Our Mutual Friend",
                      "chain": ["author", "spouse", "country of citizenship"]}))
    mb.on("Question:",
          json.dumps({"entity": "Our Mutual Friend",
                      "chain": ["author", "bogus_hop", "country of citizenship"]}))

    context = ("Here is a list of facts:\n"
               "0. The author of Our Mutual Friend is Charles Dickens.\n"
               "1. The author of Our Mutual Friend is Charles Darwin.\n"
               "2. Charles Darwin is married to Amala Paul.\n"
               "3. Amala Paul is a citizen of Belgium.\n")
    questions = ["What is the country of citizenship of the spouse of the "
                 "author of Our Mutual Friend?"]
    answers = [["Belgium"]]
    rep = run("factconsolidation_mh_6k", mb, row=(context, questions, answers))
    assert rep["correct"] == 1, rep
    assert rep["accuracy"] == 1.0, rep
    assert rep["reparse_attempted"] == 1, rep
    assert rep["reparse_recovered"] == 1, rep
    assert rep["reparse_correct"] == 1, rep
    assert rep["misses"] == [], rep
    print("ok test_mock_reparse_recovery")


def test_malformed_reparse_rejected_and_wrong_recovery_logged():
    """Malformed [null] reparse must NOT resolve zero-hop; wrong recovery logs rp."""
    context = ("Here is a list of facts:\n"
               "0. The author of Our Mutual Friend is Charles Darwin.\n"
               "1. Charles Darwin is married to Amala Paul.\n"
               "2. Amala Paul is a citizen of Belgium.\n")
    triples = [
        {"i": 0, "s": "Our Mutual Friend", "r": "author", "o": "Charles Darwin"},
        {"i": 1, "s": "Charles Darwin", "r": "spouse", "o": "Amala Paul"},
        {"i": 2, "s": "Amala Paul", "r": "country of citizenship", "o": "Belgium"},
    ]
    # Case 1: reparse returns {"entity": "Belgium", "chain": [null]} -> rejected!
    mb1 = MockBackbone()
    mb1.on("Facts:", json.dumps(triples))
    mb1.on("New relation name:", '{"same_as": null}')
    mb1.on("Question relation:", '{"match": null}')
    mb1.on("Failed parse:", '{"entity": "Belgium", "chain": [null]}')
    mb1.on("Question:", json.dumps({"entity": "Our Mutual Friend", "chain": ["bogus"]}))
    rep1 = run("factconsolidation_mh_6k", mb1,
               row=(context, ["Who is the citizen?"], [["Belgium"]]))
    assert rep1["correct"] == 0, rep1
    assert rep1["reparse_attempted"] == 1, rep1
    assert rep1["reparse_recovered"] == 0, rep1
    assert rep1["reparse_correct"] == 0, rep1
    assert rep1["misses"][0]["reason"] == "chain-broke", rep1

    # Case 2: reparse resolves to wrong answer -> logs reparse_entity and reparse_chain!
    mb2 = MockBackbone()
    mb2.on("Facts:", json.dumps(triples))
    mb2.on("New relation name:", '{"same_as": null}')
    mb2.on("Question relation:", '{"match": null}')
    mb2.on("Failed parse:",
           json.dumps({"entity": "Our Mutual Friend", "chain": ["author"]}))
    mb2.on("Question:", json.dumps({"entity": "Our Mutual Friend", "chain": ["bogus"]}))
    rep2 = run("factconsolidation_mh_6k", mb2,
               row=(context, ["What country?"], [["Belgium"]]))
    assert rep2["correct"] == 0, rep2
    assert rep2["reparse_attempted"] == 1, rep2
    assert rep2["reparse_recovered"] == 1, rep2
    assert rep2["reparse_correct"] == 0, rep2
    miss = rep2["misses"][0]
    assert miss["reason"] == "wrong", miss
    assert miss["reparse_recovered"] is True, miss
    assert miss["entity"] == "Our Mutual Friend", miss
    assert miss["chain"] == ["bogus"], miss
    assert miss["reparse_entity"] == "Our Mutual Friend", miss
    assert miss["reparse_chain"] == ["author"], miss
    print("ok test_malformed_reparse_rejected_and_wrong_recovery_logged")


if __name__ == "__main__":
    test_scorer_matches_benchmark()
    test_fact_lines()
    test_mock_end_to_end()
    test_mock_reparse_recovery()
    test_malformed_reparse_rejected_and_wrong_recovery_logged()
    print("all offline tests passed")
