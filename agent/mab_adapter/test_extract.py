"""Extraction robustness tests: truncation salvage + retry of missing lines.

Network-free (MockBackbone only). Run: python3 agent/mab_adapter/test_extract.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from backbone import MockBackbone, json_objects  # noqa: E402
from extract import (canon_entity, extract_facts,  # noqa: E402
                     make_hop_repair, parse_question)


def test_json_objects_salvage():
    truncated = ('[\n{"i": 0, "s": "A", "r": "author", "o": "B"},\n'
                 '{"i": 1, "s": "C", "r": "spouse", "o"')  # cut mid-object
    objs = json_objects(truncated)
    assert len(objs) == 1 and objs[0]["s"] == "A", objs
    print("ok test_json_objects_salvage")


def test_truncated_batch_retries_only_missing():
    lines = ["The author of X is B.", "C is married to D."]
    mb = MockBackbone()
    # Full batch (both lines present): truncated reply -> only line 0 salvaged.
    mb.on_match(lambda s, u: "author of X" in u and "married" in u,
                '[{"i": 0, "s": "X", "r": "author", "o": "B"}, {"i": 1, "s"')
    # Retry carries ONLY the missing line, renumbered from 0.
    mb.on_match(lambda s, u: "married" in u and "author of X" not in u,
                '[{"i": 0, "s": "C", "r": "spouse", "o": "D"}]')
    mb.on("New relation name:", '{"same_as": null}')  # admission of 'spouse'
    out = extract_facts(lines, mb, batch=40)
    assert out[0] == ("X", "author", "B", "author"), out
    assert out[1] == ("C", "spouse", "D", "spouse"), out
    # call 1 = full batch, call 2 = retry of the missing line, call 3 =
    # schema admission for the second relation name
    assert len(mb.calls) == 3, len(mb.calls)
    print("ok test_truncated_batch_retries_only_missing")


def test_canon_entity_strips_quote_pairs():
    assert canon_entity('"Free as a Bird"') == "Free as a Bird"
    assert canon_entity("'X'") == "X"
    # a lone quote is content, not presentation
    assert canon_entity('"unterminated') == '"unterminated'
    print("ok test_canon_entity_strips_quote_pairs")


def test_schema_admission_merges_synonym_relation():
    lines = ["A works in the field of politician.",
             "B works in the field of soldier."]
    mb = MockBackbone()
    mb.on("Facts:", '[{"i": 0, "s": "A", "r": "position", "o": "politician"},'
                    ' {"i": 1, "s": "B", "r": "field of work", "o": "soldier"}]')
    mb.on("New relation name: field_of_work", '{"same_as": "position"}')
    out = extract_facts(lines, mb, batch=40)
    # drifted name folded into the schema name -> same functional key family
    assert out[0][1] == "position" and out[1][1] == "position", out
    print("ok test_schema_admission_merges_synonym_relation")


def test_hop_repair_factory_validates_and_caches():
    mb = MockBackbone()
    mb.on("Question relation: developer", '{"use": "manufacturer"}')
    repair = make_hop_repair(mb)
    assert repair("Windows Phone", "developer",
                  ["manufacturer", "spouse"]) == "manufacturer"
    assert repair("Windows Phone", "developer",
                  ["manufacturer", "spouse"]) == "manufacturer"
    assert len(mb.calls) == 1, len(mb.calls)  # cached second time
    # a reply naming something NOT stored is rejected
    mb2 = MockBackbone()
    mb2.on("Question relation:", '{"use": "hallucinated"}')
    assert make_hop_repair(mb2)("E", "author", ["spouse"]) is None
    print("ok test_hop_repair_factory_validates_and_caches")


def test_unrecoverable_line_leaves_hole_after_bounded_retries():
    mb = MockBackbone()
    mb.on("Facts:", "no json here at all")
    out = extract_facts(["Something unparseable."], mb, batch=40)
    assert out == [None], out
    assert len(mb.calls) == 3, len(mb.calls)  # initial + two retries, bounded
    print("ok test_unrecoverable_line_leaves_hole_after_bounded_retries")


def test_parse_question_retries_once_on_garbage():
    class FlakyBackbone:
        calls = 0

        def chat(self, system, user, max_tokens=512):
            self.calls += 1
            if self.calls == 1:
                return "thinking... ran out of budget"
            assert max_tokens > 512  # retry must raise the budget
            return '{"entity": "X", "chain": ["author"]}'

    fb = FlakyBackbone()
    pq = parse_question("Who is the author of X?", fb)
    assert pq == {"entity": "X", "chain": ["author"]}, pq
    assert fb.calls == 2, fb.calls
    print("ok test_parse_question_retries_once_on_garbage")


if __name__ == "__main__":
    test_json_objects_salvage()
    test_truncated_batch_retries_only_missing()
    test_unrecoverable_line_leaves_hole_after_bounded_retries()
    test_canon_entity_strips_quote_pairs()
    test_schema_admission_merges_synonym_relation()
    test_hop_repair_factory_validates_and_caches()
    test_parse_question_retries_once_on_garbage()
    print("all extract tests passed")
