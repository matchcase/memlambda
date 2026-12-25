"""Chain-broke miss census + recovery-tier experiments (run-plan step 5).

Reruns a factconsolidation cell with per-hop instrumentation and attributes
every chain-broke miss to exactly one cause:

  entity-drift     break-hop node matches NO stored subject -> the relation
                   repair callback never fires (store.resolve only calls it
                   when the node has relations); e.g. query "Tucson" vs
                   stored "Tucson government".
  no-relations     node IS a stored subject but has zero live relations.
  repair-declined  repair fired, had candidates, judged none match (null).
  repair-misfire   repair chose an alternative and it still missed
                   (should not happen; kept as a tripwire).

An LLM arbiter pass then re-labels every miss with full context (question,
chain, trace, gold, break-node relations), which is where spurious-hop
parse errors get separated from entity drift; determinism can't see that.

Finally, two recovery tiers are tested ON THE MISSES ONLY:

  tier1 entity repair  for entity-drift: pick the stored subject the query
                       node means (candidates share a name token), resume
                       the chain from it.
  tier2 reparse        for arbiter-judged parse errors: re-parse the
                       question with the broken trace as feedback, re-resolve.

Each tier reports recovered-correct / recovered-WRONG / still-miss. A
recovered-wrong is a served stale/incorrect value (the class the store
exists to kill), so tiers are judged on both numbers, not just recoveries.

Extraction triples and question parses are cached under --cache-dir so
iterating on classification/tiers costs no backbone calls.

Usage:
  BENCH_LLM_URL=https://api.deepseek.com/v1 BENCH_LLM_MODEL=deepseek-v4-flash \
  BENCH_LLM_KEY=... BENCH_LLM_THINKING=off HF_HUB_OFFLINE=1 \
  .venv-bench/bin/python agent/mab_adapter/diagnose_chainbroke.py \
      --sub factconsolidation_mh_6k --cache-dir /tmp/opencode/mab-cache
"""
import argparse
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from backbone import Backbone, first_json_object  # noqa: E402
from extract import extract_facts, make_hop_repair, parse_question  # noqa: E402
from run_offline import (fact_lines, gold_str, load_row,  # noqa: E402
                         substring_exact_match_score)
from store import FactStore  # noqa: E402


# -- disk caches -------------------------------------------------------------

def _cache_path(cache_dir, name):
    return os.path.join(cache_dir, name)


def cached_triples(cache_dir, sub, lines, backbone):
    path = _cache_path(cache_dir, "%s.triples.json" % sub)
    if os.path.exists(path):
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    triples = extract_facts(lines, backbone)
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(triples, fh)
    return triples


def cached_parse(cache_obj, question, backbone, vocab):
    if question in cache_obj:
        return cache_obj[question]
    cache_obj[question] = parse_question(question, backbone, vocab=vocab)
    return cache_obj[question]


# -- instrumented repair -----------------------------------------------------

class ProbingRepair:
    """Logs every repair invocation (node, rel, available, verdict)."""

    def __init__(self, inner):
        self.inner = inner
        self.events = []

    def __call__(self, node, rel, available):
        alt = self.inner(node, rel, available)
        self.events.append({"node": node, "rel": rel,
                            "available": list(available), "alt": alt})
        return alt


# -- deterministic classification -------------------------------------------

def classify_miss(miss, cur, repair_events):
    """One cause for a chain-broke miss, from trace + repair log alone."""
    node, rel, _obj = miss["trace"][-1]          # the breaking hop
    ev = next((e for e in repair_events
               if e["node"] == node and e["rel"] == rel), None)
    if ev is None:
        subjects = {s for (p, s) in cur if p.startswith("r_")}
        return "entity-drift" if node not in subjects else "no-relations"
    if ev["alt"] is None:
        return "repair-declined"
    return "repair-misfire"


# -- LLM arbiter -------------------------------------------------------------

_ARBITER_SYS = (
    "You classify WHY a multi-hop question against a belief store went "
    "unanswered. Classes:\n"
    " entity-drift: the query names an entity differently than the store "
    "(substring/alias), so lookup found nothing.\n"
    " spurious-hop: the parsed chain has a hop that should not exist "
    "(e.g. a trailing type word like 'city'/'country'), or a wrong hop "
    "structure; the question PARSE is at fault, not naming.\n"
    " repair-declined: the entity matched but the relation name didn't, "
    "and no stored relation for that entity means what the question asks.\n"
    " ingest-miss: the fact needed to answer was never extracted/stored "
    "(or was superseded), so no repair could find it.\n"
    "Pick the SINGLE best class. Also say whether re-parsing the question "
    "with the failure trace as feedback would plausibly fix it.\n"
    'Reply ONLY {"class": "...", "reparseable": true|false, '
    '"rationale": "<=20 words"}.')

_ARBITER_USER = (
    "Question: %s\nGold answer: %s\nParsed entity: %s\nParsed chain: %s\n"
    "Resolution trace (subject, relation, object-or-null) per hop:\n%s\n"
    "Relations stored for the breaking entity: %s\n"
    "Deterministic first-pass label: %s")


def arbitrate(miss, det_label, cur, backbone):
    node = miss["trace"][-1][0]
    avail = sorted({p[2:] for (p, s) in cur
                    if s == node and p.startswith("r_")})
    trace_s = "\n".join("  (%s, %s) -> %s" % (s, r, o)
                        for s, r, o in miss["trace"])
    reply = backbone.chat(
        _ARBITER_SYS,
        _ARBITER_USER % (miss["q"], miss["gold"], miss["entity"],
                         miss["chain"], trace_s,
                         ", ".join(avail) or "(none)", det_label),
        max_tokens=256)
    obj = first_json_object(reply)
    if not isinstance(obj, dict) or "class" not in obj:
        return {"class": det_label, "reparseable": False,
                "rationale": "(arbiter unparseable; kept deterministic label)"}
    return obj


# -- recovery tiers ----------------------------------------------------------

_TIER1_SYS = (
    "A question hop names an entity; the store has no subject with that "
    "exact name. Given candidate stored subjects that share a name token, "
    "pick the ONE the question means, or null if none plausibly is. "
    'Reply ONLY {"use": "<stored subject>"} or {"use": null}.')

_TIER1_USER = "Entity the question means: %s\nCandidate stored subjects: %s"

_TIER2_SYS = (
    "You parse a multi-hop question into {\"entity\": str, \"chain\": [rel,"
    " ...]} (apply-order, innermost first). A previous parse FAILED to "
    "resolve against the store; the trace shows where it broke. Fix the "
    "chain: drop spurious hops, reorder, or rename relations toward the "
    "stored vocabulary. Reply ONLY the corrected JSON object.\n"
    "Relation names currently stored:\n%s")

_TIER2_USER = ("Question: %s\nFailed parse: entity=%s chain=%s\n"
               "Trace (subject, relation, object-or-null):\n%s")


def _token_candidates(node, cur, limit=12):
    toks = {t for t in node.casefold().split() if len(t) > 2}
    cands = sorted({s for (p, s) in cur if p.startswith("r_")
                    and toks & {t for t in s.casefold().split() if len(t) > 2}})
    return cands[:limit]


def tier1_entity_repair(miss, cur, store, repair, backbone):
    """Resume the broken chain from a backbone-chosen stored subject."""
    node, rel, _ = miss["trace"][-1]
    rest = miss["chain"][len(miss["trace"]):]      # hops after the break
    cands = _token_candidates(node, cur)
    if not cands:
        return None, "no-candidates"
    reply = backbone.chat(_TIER1_SYS, _TIER1_USER % (node, ", ".join(cands)),
                          max_tokens=128)
    obj = first_json_object(reply)
    use = obj.get("use") if isinstance(obj, dict) else None
    if use not in cands:
        return None, "declined"
    ans, _trace = store.resolve(use, [rel] + rest, cur=cur, repair=repair)
    return ans, ("resumed via %r" % use)


def tier2_reparse(miss, vocab, store, repair, backbone):
    trace_s = "\n".join("  (%s, %s) -> %s" % (s, r, o)
                        for s, r, o in miss["trace"])
    reply = backbone.chat(
        _TIER2_SYS % ", ".join(vocab),
        _TIER2_USER % (miss["q"], miss["entity"], miss["chain"], trace_s),
        max_tokens=512)
    obj = first_json_object(reply)
    if not isinstance(obj, dict) or not obj.get("entity") \
            or not isinstance(obj.get("chain"), list) or not obj["chain"]:
        return None, "reparse-unparseable"
    ans, _trace = store.resolve(str(obj["entity"]),
                                [str(c) for c in obj["chain"] if c],
                                cur=store.current_map(), repair=repair)
    return ans, "reparsed"


# -- main --------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sub", required=True)
    ap.add_argument("--cache-dir", required=True)
    ap.add_argument("--limit-q", type=int, default=None)
    ap.add_argument("--skip-tiers", action="store_true")
    ap.add_argument("--json", metavar="PATH")
    args = ap.parse_args()

    os.makedirs(args.cache_dir, exist_ok=True)
    backbone = Backbone()

    context, questions, answers = load_row(args.sub)
    lines = fact_lines(context)
    triples = cached_triples(args.cache_dir, args.sub, lines, backbone)

    workdir = tempfile.mkdtemp(prefix="mab-diag-")
    store = FactStore(os.path.join(workdir, "substrate"))
    misses = []
    try:
        store.ingest_triples(triples)
        cur = store.current_map()
        vocab = store.relation_vocab(cur=cur)
        inner_repair = make_hop_repair(backbone)

        parse_cache_path = _cache_path(args.cache_dir,
                                       "%s.parses.json" % args.sub)
        parses = {}
        if os.path.exists(parse_cache_path):
            with open(parse_cache_path, encoding="utf-8") as fh:
                parses = json.load(fh)

        n = len(questions) if args.limit_q is None \
            else min(args.limit_q, len(questions))
        correct = 0
        for q, a in list(zip(questions, answers))[:n]:
            gold = gold_str(a)
            pq = cached_parse(parses, q, backbone, vocab)
            if pq is None:
                misses.append({"q": q, "gold": gold, "reason": "parse-failed"})
                continue
            probe = ProbingRepair(inner_repair)
            ans, trace = store.resolve(pq["entity"], pq["chain"], cur=cur,
                                       repair=probe)
            pred = ans or ""
            if substring_exact_match_score(pred, gold):
                correct += 1
            else:
                misses.append({"q": q, "gold": gold, "pred": pred,
                               "entity": pq["entity"], "chain": pq["chain"],
                               "trace": trace, "repair_events": probe.events,
                               "reason": "wrong" if ans else "chain-broke"})

        with open(parse_cache_path, "w", encoding="utf-8") as fh:
            json.dump(parses, fh)

        # deterministic census
        broke = [m for m in misses if m["reason"] == "chain-broke"]
        for m in broke:
            m["det_class"] = classify_miss(m, cur, m["repair_events"])
        det_census = {}
        for m in broke:
            det_census[m["det_class"]] = det_census.get(m["det_class"], 0) + 1

        # arbiter pass
        arb_census = {}
        for m in broke:
            arb = arbitrate(m, m["det_class"], cur, backbone)
            m["arbiter"] = arb
            arb_census[arb["class"]] = arb_census.get(arb["class"], 0) + 1

        report = {"sub_dataset": args.sub, "questions_scored": n,
                  "correct": correct, "accuracy": round(correct / max(1, n), 4),
                  "miss_total": len(misses),
                  "wrong": sum(1 for m in misses if m["reason"] == "wrong"),
                  "parse_failed": sum(1 for m in misses
                                      if m["reason"] == "parse-failed"),
                  "chain_broke": len(broke),
                  "deterministic_census": det_census,
                  "arbiter_census": arb_census,
                  "misses": misses}

        # recovery tiers on the misses only
        if not args.skip_tiers:
            t1 = {"correct": 0, "wrong": 0, "still": 0, "skipped": 0}
            t2 = {"correct": 0, "wrong": 0, "still": 0, "skipped": 0}
            for m in broke:
                cls = m["arbiter"]["class"]
                if cls == "entity-drift":
                    ans, how = tier1_entity_repair(m, cur, store,
                                                   inner_repair, backbone)
                    m["tier1"] = {"ans": ans, "how": how}
                    if ans is None:
                        t1["still"] += 1
                    elif substring_exact_match_score(ans, m["gold"]):
                        t1["correct"] += 1
                    else:
                        t1["wrong"] += 1
                else:
                    t1["skipped"] += 1
                if m["arbiter"].get("reparseable"):
                    ans, how = tier2_reparse(m, vocab, store,
                                             inner_repair, backbone)
                    m["tier2"] = {"ans": ans, "how": how}
                    if ans is None:
                        t2["still"] += 1
                    elif substring_exact_match_score(ans, m["gold"]):
                        t2["correct"] += 1
                    else:
                        t2["wrong"] += 1
                else:
                    t2["skipped"] += 1
            report["tier1_entity_repair"] = t1
            report["tier2_reparse"] = t2
    finally:
        store.close()

    print("\n== %s ==" % report["sub_dataset"])
    print("accuracy %.1f%% (%d/%d)  misses=%d [wrong=%d chain-broke=%d"
          " parse-failed=%d]"
          % (100 * report["accuracy"], report["correct"],
             report["questions_scored"], report["miss_total"],
             report["wrong"], report["chain_broke"], report["parse_failed"]))
    print("deterministic census: %s" % report["deterministic_census"])
    print("arbiter census:       %s" % report["arbiter_census"])
    if "tier1_entity_repair" in report:
        print("tier1 entity-repair:  %s" % report["tier1_entity_repair"])
        print("tier2 reparse:        %s" % report["tier2_reparse"])
    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(report, fh, indent=2, default=str)
        print("report -> %s" % args.json)
    return 0


if __name__ == "__main__":
    sys.exit(main())
