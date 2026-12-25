"""Offline driver for the factconsolidation track; fast local iteration.

Runs memlambda end-to-end over one MemoryAgentBench Conflict_Resolution row
WITHOUT their harness: load a sub_dataset, extract triples from the fact pool
via the backbone, ingest into a real FactStore (recency supersession), parse
each question via the backbone, resolve the chain over the live belief set,
and score with THEIR scorer (normalize_answer/substring_exact_match_score,
copied verbatim below so the offline number matches the in-harness number).

This is the smoke/diagnostic path (run-plan step 3): it reports end-to-end
accuracy AND extraction coverage / question-parse coverage, so a weak cell is
attributable to extraction vs supersession vs chain resolution. The in-harness
handler (handler.py) is the defensible-scoring path; this driver is for speed.

Usage:
  python3 agent/mab_adapter/run_offline.py --sub factconsolidation_mh_6k \\
          [--limit-q 20] [--json out.json]
Needs the bench venv (datasets, openai) + a running backbone (BENCH_LLM_URL)
+ the neodymem daemon binary.
"""
import argparse
import json
import os
import re
import shutil
import string
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from backbone import Backbone  # noqa: E402
from extract import (extract_facts, make_hop_repair,  # noqa: E402
                     parse_question, reparse_question)
from store import FactStore  # noqa: E402

_SERIAL_LINE = re.compile(r"^\s*(\d+)\.\s+(.*\S)\s*$")


# -- MemoryAgentBench scorer, copied verbatim (utils/eval_other_utils.py) ----

def normalize_answer(answer_text):
    text = answer_text.lower()
    text = ''.join(char for char in text if char not in string.punctuation)
    text = re.sub(r'\b(a|an|the)\b', ' ', text)
    text = ' '.join(text.split())
    return text


def substring_exact_match_score(prediction, ground_truth):
    return normalize_answer(ground_truth) in normalize_answer(prediction)


# -- data loading ------------------------------------------------------------

def load_row(sub_dataset):
    """One Conflict_Resolution row selected by metadata.source == sub_dataset.
    Returns (context, questions, answers)."""
    from datasets import load_dataset
    ds = load_dataset("ai-hyz/MemoryAgentBench", split="Conflict_Resolution")
    for row in ds:
        if row["metadata"]["source"] == sub_dataset:
            return row["context"], row["questions"], row["answers"]
    raise SystemExit("no row with metadata.source == %r" % sub_dataset)


def fact_lines(context):
    """Fact sentences in serial order (serial numbers stripped)."""
    out = []
    for line in context.split("\n"):
        m = _SERIAL_LINE.match(line)
        if m:
            out.append(m.group(2))
    return out


def gold_str(answer):
    return answer[0] if isinstance(answer, list) else answer


# -- run ---------------------------------------------------------------------

def run(sub_dataset, backbone, limit_q=None, workdir=None, row=None,
        dump_state=False):
    """``row`` (context, questions, answers) may be injected to bypass the
    HF load; used by tests and by the in-harness handler's smoke path.
    ``dump_state`` additionally records every live (predicate, subject,
    object) in the report, so a chain-broke miss can be diagnosed against
    exactly what the store holds."""
    context, questions, answers = row if row is not None \
        else load_row(sub_dataset)
    lines = fact_lines(context)
    triples = extract_facts(lines, backbone)
    extracted = sum(1 for t in triples if t is not None)

    owns_workdir = workdir is None
    workdir = workdir or tempfile.mkdtemp(prefix="mab-offline-")
    store = FactStore(os.path.join(workdir, "substrate"))
    try:
        store.ingest_triples(triples)
        cur = store.current_map()
        vocab = store.relation_vocab(cur=cur)
        repair = make_hop_repair(backbone)

        n = len(questions) if limit_q is None else min(limit_q, len(questions))
        correct = parsed = 0
        reparse_attempted = reparse_recovered = reparse_correct = 0
        misses = []
        for q, a in list(zip(questions, answers))[:n]:
            gold = gold_str(a)
            pq = parse_question(q, backbone, vocab=vocab)
            if pq is None:
                misses.append({"q": q, "gold": gold, "reason": "parse-failed"})
                continue
            parsed += 1
            ans, trace = store.resolve(pq["entity"], pq["chain"], cur=cur,
                                       repair=repair)
            recovered = False
            rp = None
            if ans is None:
                # Recovery tier: reparse once with the broken trace as
                # feedback (test-time compute, disclosed in the report).
                reparse_attempted += 1
                rp = reparse_question(q, backbone, pq, trace, vocab=vocab)
                if rp is not None:
                    ans2, trace2 = store.resolve(rp["entity"], rp["chain"],
                                                 cur=cur, repair=repair)
                    if ans2 is not None:
                        ans, trace, recovered = ans2, trace2, True
                        reparse_recovered += 1
            pred = ans or ""
            if substring_exact_match_score(pred, gold):
                correct += 1
                if recovered:
                    reparse_correct += 1
            else:
                miss = {"q": q, "gold": gold, "pred": pred,
                        "entity": pq["entity"], "chain": pq["chain"],
                        "trace": trace,
                        "reason": "wrong" if ans else "chain-broke"}
                if recovered:
                    miss["reparse_recovered"] = True
                    miss["reparse_entity"] = rp["entity"]
                    miss["reparse_chain"] = rp["chain"]
                misses.append(miss)
    finally:
        store.close()
        if owns_workdir:
            shutil.rmtree(workdir, ignore_errors=True)

    rep = {
        "sub_dataset": sub_dataset,
        "facts": len(lines),
        "extracted_triples": extracted,
        "extraction_coverage": round(extracted / max(1, len(lines)), 4),
        "live_beliefs": len(cur),
        "relation_vocab": vocab,
        "questions_scored": n,
        "questions_parsed": parsed,
        "correct": correct,
        "accuracy": round(correct / max(1, n), 4),
        "reparse_attempted": reparse_attempted,
        "reparse_recovered": reparse_recovered,
        "reparse_correct": reparse_correct,
        "misses": misses,
    }
    if dump_state:
        rep["live"] = sorted([pred, subj, obj]
                             for (pred, subj), obj in cur.items())
    return rep


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sub", required=True,
                    help="sub_dataset, e.g. factconsolidation_mh_6k")
    ap.add_argument("--limit-q", type=int, default=None,
                    help="score only the first N questions (smoke)")
    ap.add_argument("--show-misses", type=int, default=5,
                    help="print this many miss traces")
    ap.add_argument("--json", metavar="PATH")
    ap.add_argument("--dump-state", action="store_true",
                    help="record every live (predicate, subject, object) in "
                         "the JSON report for miss diagnosis")
    args = ap.parse_args()

    rep = run(args.sub, Backbone(), limit_q=args.limit_q,
              dump_state=args.dump_state)
    print("%s: facts=%d extracted=%d (%.1f%% coverage) live=%d"
          % (rep["sub_dataset"], rep["facts"], rep["extracted_triples"],
             100 * rep["extraction_coverage"], rep["live_beliefs"]))
    print("questions: %d scored, %d parsed -> accuracy %.1f%% (%d/%d) "
          "[reparse: %d attempted, %d recovered, %d correct]"
          % (rep["questions_scored"], rep["questions_parsed"],
             100 * rep["accuracy"], rep["correct"], rep["questions_scored"],
             rep["reparse_attempted"], rep["reparse_recovered"],
             rep["reparse_correct"]))
    for m in rep["misses"][:args.show_misses]:
        print("  MISS [%s] %s" % (m["reason"], m["q"]))
        if "trace" in m:
            for s, r, o in m["trace"]:
                print("     (%s, %s) -> %s" % (s, r, o))
            print("     pred=%r gold=%r" % (m.get("pred"), m["gold"]))
    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(rep, fh, indent=2, default=str)
        print("report -> %s" % args.json)
    return 0


if __name__ == "__main__":
    sys.exit(main())
