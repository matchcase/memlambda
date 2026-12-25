"""Handler tests: drive MemlambdaAgent exactly like MemoryAgentBench does.

Streams a pool in chunks that split fact lines (to exercise buffering), then
issues a query and checks the returned dict. MockBackbone (no network) + real
store (needs the daemon). Run: python3 agent/mab_adapter/test_handler.py
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from backbone import MockBackbone  # noqa: E402
from handler import (MemlambdaAgent, _drain_complete_lines,  # noqa: E402
                     _serial_sentence)


def test_drain_and_serial():
    complete, partial = _drain_complete_lines("a\nb\nhalf")
    assert complete == ["a", "b"] and partial == "half", (complete, partial)
    assert _serial_sentence("0. Thomas Kyd was born in London.") \
        == "Thomas Kyd was born in London."
    assert _serial_sentence("Here is a list of facts:") is None
    print("ok test_drain_and_serial")


def _mock():
    mb = MockBackbone()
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


def test_streamed_memorize_then_query():
    pool = ("Here is a list of facts:\n"
            "0. The author of Our Mutual Friend is Charles Dickens.\n"
            "1. The author of Our Mutual Friend is Charles Darwin.\n"
            "2. Charles Darwin is married to Amala Paul.\n"
            "3. Amala Paul is a citizen of Belgium.")  # no trailing newline
    agent = MemlambdaAgent(backbone=_mock(), extract_batch=40)
    try:
        # stream in fixed-size chunks that split lines mid-word
        for i in range(0, len(pool), 17):
            r = agent.send_message(pool[i:i + 17], memorizing=True)
            assert r["output"] == "" and r["output_len"] == 0, r
        resp = agent.send_message(
            "What is the country of citizenship of the spouse of the author "
            "of Our Mutual Friend?", memorizing=False, query_id="q0",
            context_id="c0")
        assert resp["output"] == "Belgium", resp
        assert resp["output_len"] == len("Belgium"), resp
        assert resp["memory_construction_time"] > 0, resp
        assert resp["query_time_len"] >= 0, resp
        # supersession: author asserted twice -> 3 live keys, not 4
        assert len(agent._cur) == 3, agent._cur
    finally:
        agent.close()
    print("ok test_streamed_memorize_then_query")


def test_vocab_threads_to_later_batches():
    """The relation names discovered in batch 1 must be shown to batch 2
    (extraction-side schema consolidation), and the store's vocabulary must
    be shown to the question parser (query-side)."""
    from extract import extract_facts, parse_question  # noqa: E402
    mb = MockBackbone()
    mb.on("0. A wrote B.", json.dumps(
        [{"i": 0, "s": "B", "r": "author", "o": "A"}]))
    mb.on("0. C wrote D.", json.dumps(
        [{"i": 0, "s": "D", "r": "author", "o": "C"}]))
    triples = extract_facts(["A wrote B.", "C wrote D."], mb, batch=1)
    assert triples[0] and triples[1], triples
    assert "already used in this memory" not in mb.calls[0][1]
    assert "already used in this memory" in mb.calls[1][1], mb.calls[1][1]
    assert "author" in mb.calls[1][1]

    mb.on("Question:", json.dumps({"entity": "B", "chain": ["author"]}))
    pq = parse_question("Who is the author of B?", mb,
                        vocab=["author", "spouse"])
    assert pq == {"entity": "B", "chain": ["author"]}, pq
    assert "currently stored in memory" in mb.calls[-1][1]
    assert "spouse" in mb.calls[-1][1]
    print("ok test_vocab_threads_to_later_batches")


def test_reset_gives_fresh_store():
    agent = MemlambdaAgent(backbone=_mock(), extract_batch=40)
    try:
        agent.send_message("0. The author of X is Y.\n", memorizing=True)
        agent._finalize()
        assert len(agent._cur) >= 0
        agent.reset()
        assert agent._cur is None and agent._buf == "" and not agent._pending
    finally:
        agent.close()
    print("ok test_reset_gives_fresh_store")


if __name__ == "__main__":
    test_drain_and_serial()
    test_streamed_memorize_then_query()
    test_vocab_threads_to_later_batches()
    test_reset_gives_fresh_store()
    print("all handler tests passed")
