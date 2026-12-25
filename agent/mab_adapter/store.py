"""Belief-store facade over MemLambdaAgent for factconsolidation.

The mechanism under test. Every extracted `(subject, relation, object)` triple
is asserted through the REAL store (`revise_propositions`), with the relation
declared functional in its subject, so a later fact for the same
`(subject, relation)` supersedes the earlier one exactly as the benchmark's
"larger serial number wins" rule requires. Nothing here re-implements
supersession; it drives the store's own retraction machinery (the same path
`agent/bench_consistency.py` exercises) and then reads the surviving beliefs.

Reads: factconsolidation objects are open-vocabulary, so we cannot enumerate
candidate objects to probe `holds_now` (which needs a ground fluent). Instead
we read the store's LIVE belief set (`agent._index`, from which every
superseded belief has been popped by `revise_propositions`) the same view
`memd beliefs` prints. The answer therefore comes from the store's
post-supersession state, not from any bookkeeping of our own.

Multi-hop resolution walks that live set: each hop resolves `(subject,
relation)` to its current object, and that object string is the next hop's
subject.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from agent import MemLambdaAgent  # noqa: E402

_IDENT = re.compile(r"[^A-Za-z0-9_]")


def relation_predicate(relation_canon):
    """Map a canonical relation token to a fluent predicate identifier.

    Prefixed 'r_' so the result is always a valid identifier (leading letter)
    and can never collide with the store's own predicates (mutex/functional/
    scheduler names). Returns None for an empty relation.
    """
    core = _IDENT.sub("_", relation_canon or "").strip("_")
    return ("r_" + core) if core else None


def _sval(text):
    return {"kind": "string", "value": text}


class FactStore:
    """A memlambda belief store specialised for (subject, relation, object)
    facts with recency supersession keyed on (subject, relation)."""

    def __init__(self, substrate_dir):
        # No mutex pairs; supersession is entirely functional-in-subject.
        # functional_predicates grows as relations are discovered during
        # ingest (agent.functional_preds is a plain set we may extend).
        self.agent = MemLambdaAgent(substrate_dir, functional_predicates=[])
        self.ingested = 0
        self.skipped = 0

    def close(self):
        self.agent.close()

    # -- ingest ----------------------------------------------------------

    def assert_fact(self, subject, relation_canon, obj, utterance=None):
        """Assert one triple with recency supersession. Returns the report
        from revise_propositions, or None if the triple was unusable."""
        pred = relation_predicate(relation_canon)
        if not pred or not subject or not obj:
            self.skipped += 1
            return None
        # Declare this relation functional in its subject BEFORE asserting,
        # so a re-assertion for the same (subject, relation) retracts the
        # incumbent (larger serial wins).
        self.agent.functional_preds.add(pred)
        prop = {"kind": "holds",
                "fluent": {"predicate": pred,
                           "args": [_sval(subject), _sval(obj)]},
                "utterance": utterance or ("%s(%s) = %s"
                                           % (relation_canon, subject, obj))}
        report = self.agent.revise_propositions([prop])
        self.ingested += 1
        return report

    def ingest_triples(self, triples):
        """Assert triples IN ORDER (serial order = recency). ``triples`` is an
        iterable of (subject, relation_canon, object[, utterance]) or None
        (a None is a dropped extraction and is counted as skipped)."""
        for t in triples:
            if t is None:
                self.skipped += 1
                continue
            subject, relation, obj = t[0], t[1], t[2]
            utt = t[3] if len(t) > 3 else None
            self.assert_fact(subject, relation, obj, utterance=utt)

    # -- read (post-supersession live belief set) ------------------------

    def current_map(self):
        """Build {(predicate, subject): object} from the LIVE belief set.

        Every superseded belief has already been popped from agent._index by
        revise_propositions, so each (predicate, subject) appears at most once;
        this is a read view of the store's current state, not our own
        supersession bookkeeping.
        """
        cur = {}
        for _mid, rec in self.agent._index.items():
            fluent = (rec.get("proposition") or {}).get("fluent") or {}
            pred = fluent.get("predicate")
            args = fluent.get("args") or []
            if not pred or len(args) != 2:
                continue
            subj = args[0].get("value")
            obj = args[1].get("value")
            cur[(pred, subj)] = obj
        return cur

    def relation_vocab(self, cur=None):
        """Sorted canonical relation names currently live in the store.

        Given to the question parser so queries are phrased in the store's
        OWN discovered vocabulary (schema-aware querying). This is not a
        hand-written whitelist: the vocabulary is whatever ingest extracted,
        so it generalises to any domain and any relation set.
        """
        if cur is None:
            cur = self.current_map()
        return sorted({pred[2:] for pred, _subj in cur if pred.startswith("r_")})

    def resolve(self, entity, relation_chain, cur=None, repair=None):
        """Follow a chain of canonical relations from ``entity``.

        Returns (terminal_object_or_None, trace) where trace is a list of
        (subject, relation_canon, resolved_object_or_None) per hop. Pass a
        prebuilt ``cur`` (from current_map) to resolve many questions without
        rescanning the index each time.

        ``repair(node, rel, available) -> stored_rel_or_None`` (optional) is
        consulted when a hop misses: given the relation names actually stored
        for that subject, it may name the stored relation the question meant
        (see extract.make_hop_repair). Subjects are additionally matched
        case-insensitively: pure morphology, entity names stay verbatim.
        """
        if cur is None:
            cur = self.current_map()
        forms = {}                       # casefolded subject -> stored form
        for _pred, subj in cur:
            forms.setdefault(subj.casefold(), subj)
        node = entity
        trace = []
        for rel in relation_chain:
            node = forms.get(node.casefold(), node)
            pred = relation_predicate(rel)
            obj = cur.get((pred, node)) if pred else None
            if obj is None and repair is not None:
                available = sorted({p[2:] for (p, s) in cur
                                    if s == node and p.startswith("r_")})
                alt = repair(node, rel, available) if available else None
                if alt:
                    apred = relation_predicate(alt)
                    obj = cur.get((apred, node)) if apred else None
                    if obj is not None:
                        rel = "%s->%s" % (rel, alt)   # visible in the trace
            trace.append((node, rel, obj))
            if obj is None:
                return None, trace
            node = obj
        return node, trace
