"""Store tests: real supersession + multi-hop chaining through the daemon.

Needs the neodymem daemon binary (built); this is not the 3.9-stdlib CI
battery; it exercises the actual store the way agent/bench_consistency.py
does. Run: python3 agent/mab_adapter/test_store.py
"""
import os
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from store import FactStore, relation_predicate  # noqa: E402


def _with_store(fn):
    d = tempfile.mkdtemp(prefix="mab-store-test-")
    fs = FactStore(os.path.join(d, "substrate"))
    try:
        fn(fs)
    finally:
        fs.close()
        shutil.rmtree(d, ignore_errors=True)


def test_relation_predicate():
    assert relation_predicate("author") == "r_author"
    assert relation_predicate("country of citizenship") == "r_country_of_citizenship"
    assert relation_predicate("") is None
    assert relation_predicate(None) is None
    # never collides with the store's own predicate names
    assert relation_predicate("ownedBy").startswith("r_")
    print("ok test_relation_predicate")


def test_supersession_single_hop():
    def body(fs):
        # larger serial (later assertion) must win for the same (subj, rel)
        fs.ingest_triples([
            ("Thomas Kyd", "place_of_birth", "London"),
            ("Thomas Kyd", "place_of_birth", "Leeds"),
        ])
        cur = fs.current_map()
        # supersession collapsed two assertions to one live belief
        assert len(cur) == 1, cur
        assert cur[("r_place_of_birth", "Thomas Kyd")] == "Leeds", cur
        ans, _ = fs.resolve("Thomas Kyd", ["place_of_birth"], cur=cur)
        assert ans == "Leeds", ans
    _with_store(body)
    print("ok test_supersession_single_hop")


def test_multihop_chain_reproduces_gold():
    def body(fs):
        fs.ingest_triples([
            ("Our Mutual Friend", "author", "Charles Dickens"),
            ("Our Mutual Friend", "author", "Charles Darwin"),       # wins
            ("Charles Darwin", "spouse", "Emma Darwin"),
            ("Charles Darwin", "spouse", "Amala Paul"),              # wins
            ("Amala Paul", "country_of_citizenship", "India"),
            ("Amala Paul", "country_of_citizenship", "Belgium"),     # wins
        ])
        cur = fs.current_map()
        assert len(cur) == 3, cur  # three (subject, relation) keys survive
        ans, trace = fs.resolve(
            "Our Mutual Friend",
            ["author", "spouse", "country_of_citizenship"], cur=cur)
        assert ans == "Belgium", (ans, trace)
        # every hop resolved through a CONTRADICTED key
        assert [o for _, _, o in trace] == \
            ["Charles Darwin", "Amala Paul", "Belgium"], trace
        # the live vocabulary is the discovered relation set, canon names
        assert fs.relation_vocab(cur=cur) == \
            ["author", "country_of_citizenship", "spouse"], \
            fs.relation_vocab(cur=cur)
    _with_store(body)
    print("ok test_multihop_chain_reproduces_gold")


def test_broken_chain_returns_none():
    def body(fs):
        fs.ingest_triples([("X", "author", "Y")])
        # second hop 'spouse' has no belief for Y -> chain breaks cleanly
        ans, trace = fs.resolve("X", ["author", "spouse"])
        assert ans is None, ans
        assert trace[-1] == ("Y", "spouse", None), trace
    _with_store(body)
    print("ok test_broken_chain_returns_none")


def test_resolve_repair_and_casefold():
    def body(fs):
        fs.ingest_triples([("Windows Phone", "manufacturer", "Microsoft")])
        calls = []

        def repair(node, rel, available):
            calls.append((node, rel, tuple(available)))
            return "manufacturer"

        # relation drift ('developer') repaired against the entity's stored
        # schema; subject matched case-insensitively
        ans, trace = fs.resolve("windows phone", ["developer"], repair=repair)
        assert ans == "Microsoft", (ans, trace)
        assert calls == [("Windows Phone", "developer", ("manufacturer",))], calls
        assert trace[0][1] == "developer->manufacturer", trace
        # repair returning a relation NOT stored leaves the chain broken
        ans2, _ = fs.resolve("Windows Phone", ["spouse"],
                             repair=lambda n, r, a: "nonexistent")
        assert ans2 is None, ans2
    _with_store(body)
    print("ok test_resolve_repair_and_casefold")


def test_skips_unusable_triples():
    def body(fs):
        fs.ingest_triples([
            None,                       # dropped extraction
            ("", "author", "Y"),        # empty subject
            ("X", "", "Y"),             # empty relation
            ("X", "author", "Y"),       # the one good triple
        ])
        assert fs.ingested == 1, fs.ingested
        assert fs.skipped == 3, fs.skipped
    _with_store(body)
    print("ok test_skips_unusable_triples")


if __name__ == "__main__":
    test_relation_predicate()
    test_supersession_single_hop()
    test_multihop_chain_reproduces_gold()
    test_broken_chain_returns_none()
    test_resolve_repair_and_casefold()
    test_skips_unusable_triples()
    print("all store tests passed")
