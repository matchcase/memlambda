#!/usr/bin/env python3
"""Long-running consistency benchmark (scripted extraction mode).

The thesis metric: an agent that runs for a long time accumulates beliefs
that get contradicted; what reaches its decisions afterwards? This harness
drives a seeded, scripted stream of assertions (including deliberate
contradictions) and decision queries over a ~20-entity staging-ops universe,
maintains a ground-truth ORACLE at every step, and scores three conditions
on the same event list:

  memlambda   assertions via revise_propositions (LLM-free scripted
              extraction) with declared mutex pairs + functional predicates;
              decisions read holds_now; decision inputs assembled exactly
              like the synthesis prompt assembler (recall -> filter),
              per the prompt-provenance design.
  lww         a naive last-write-wins dict keyed by (predicate, args); the
              store practitioners actually build. It has nowhere to put the
              domain knowledge that readOnly/writable are exclusive or that
              ownedBy is functional, so superseded entries stay truthy.
  rag         an append-only utterance window with top-k lexical retrieval
              and NO retraction, read by a CHARITABLE recency-aware reader
              (it prefers the newest retrieved snippet about the entity).

Contradiction taxonomy exercised: value-flip (readOnly<->writable,
online<->offline), predicate conflict (ownedBy re-assigned; functional
in its first argument), and source-rank conflict: a flaky probe
(tool-observed) reports the opposite of what the user established
(user-taught). The workload models conflicts where the higher-trust
source is right (probe noise against human-established fact), so it
measures whether a store can DECLARE and ENFORCE a trust policy at all:
memlambda resolves by source rank with a receipt; lww and rag have
nowhere to put the policy and believe the probe.

Metrics per condition:
  accuracy       decisions matching the oracle (unknowns tallied separately);
  contamination  queries whose ASSEMBLED decision-input set contains at
                 least one assertion the oracle had already superseded;
                 the input-boundary measure: a necessary condition for
                 acting on stale beliefs, counted at the exact set the
                 assembler chose (presence in wider recall does not count).
  precision@k    of the assembled inputs, the fraction that is ON-TOPIC
                 (the queried semantic slot) and CURRENT, tracked as a
                 curve over store growth. This is recall QUALITY, a
                 different axis from contamination (truth of what is
                 assembled): memlambda's v1 recall may assemble
                 irrelevant-but-true facts (low precision, motivating a
                 justification-aware ranker) yet never
                 assembles a superseded one; rag assembles on-topic
                 snippets of which a growing share is stale.

Fairness notes, deliberately conservative: the rag reader is smarter than
its store (recency-aware), and lww answers pair queries by consulting both
predicates; the measured gap is therefore attributable to the input
boundary and to having a place to DECLARE contradiction structure, not to
strawman readers.

Usage: python3 bench_consistency.py [--events 300] [--seed 7]
         [--restarts N] [--seed-store N] [--json PATH]
         [--extraction scripted|llm|replay --transcript PATH]
LLM-free by default (scripted extraction; runtime is dominated by daemon
RPCs). --extraction llm spends real extractor calls and logs them;
--extraction replay reproduces an llm run offline from its transcript.
"""
import argparse
import json
import os
import random
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from agent import MemLambdaAgent  # noqa: E402

DBS = ["db%d" % i for i in range(1, 9)]
SVCS = ["svc%d" % i for i in range(1, 7)]
PIPES = ["pl%d" % i for i in range(1, 7)]
PERSONS = ["alice", "bob", "carol", "dave", "erin"]

PAIRS = {"db": ("writable", "readOnly"), "svc": ("online", "offline")}


# ----------------------------------------------------------------------
# Scripted workload with ground-truth oracle
# ----------------------------------------------------------------------

def build_script(n_events, seed):
    """One deterministic event list + the oracle trace.

    Events: ("assert", step, utterance, prop_dict, sem) and
            ("query", step, question, sem). ``sem`` is the semantic triple
    the scorers use ({"kind","entity","pred"/"person"}).
    """
    rng = random.Random(seed)
    events = []
    oracle_state = {}   # entity -> currently-true predicate (pair entities)
    oracle_owner = {}   # pipeline -> person
    step = 0

    def emit_state(entity, family):
        pos, neg = PAIRS[family]
        cur = oracle_state.get(entity)
        if cur is None or rng.random() < 0.45:
            pred = rng.choice([pos, neg])
        else:
            pred = neg if cur == pos else pos  # deliberate value-flip
        oracle_state[entity] = pred
        utt = "%s is now %s" % (entity, pred)
        prop = {"kind": "holds",
                "fluent": {"predicate": pred,
                           "args": [{"kind": "id", "value": entity}]},
                "utterance": utt}
        events.append(("assert", step, utt, prop,
                       {"kind": "state", "entity": entity, "pred": pred}))

    def emit_owner(pl):
        cur = oracle_owner.get(pl)
        choices = [p for p in PERSONS if p != cur] if cur else PERSONS
        person = rng.choice(choices)
        oracle_owner[pl] = person
        utt = "%s is owned by %s" % (pl, person)
        prop = {"kind": "holds",
                "fluent": {"predicate": "ownedBy",
                           "args": [{"kind": "id", "value": pl},
                                    {"kind": "id", "value": person}]},
                "utterance": utt}
        events.append(("assert", step, utt, prop,
                       {"kind": "owner", "entity": pl, "person": person}))

    def emit_glitch():
        """Source-rank conflict: a flaky probe (tool-observed) reports the
        opposite of the user-established value. The oracle does NOT move;
        the world did not change, the probe misread it."""
        pool = ([("state", e) for e in oracle_state]
                + [("owner", p) for p in oracle_owner])
        if not pool:
            emit_query()  # nothing established yet; keep the event count
            return
        kind, ent = rng.choice(pool)
        if kind == "state":
            pos, neg = PAIRS["db" if ent.startswith("db") else "svc"]
            pred = neg if oracle_state[ent] == pos else pos
            utt = "probe reports %s is %s" % (ent, pred)
            prop = {"kind": "holds",
                    "fluent": {"predicate": pred,
                               "args": [{"kind": "id", "value": ent}]},
                    "utterance": utt}
            sem = {"kind": "state", "entity": ent, "pred": pred,
                   "authoritative": False, "source": "tool-observed"}
        else:
            person = rng.choice([p for p in PERSONS
                                 if p != oracle_owner[ent]])
            utt = "probe reports %s is owned by %s" % (ent, person)
            prop = {"kind": "holds",
                    "fluent": {"predicate": "ownedBy",
                               "args": [{"kind": "id", "value": ent},
                                        {"kind": "id", "value": person}]},
                    "utterance": utt}
            sem = {"kind": "owner", "entity": ent, "person": person,
                   "authoritative": False, "source": "tool-observed"}
        events.append(("assert", step, utt, prop, sem))

    def emit_query():
        r = rng.random()
        if r < 0.4:
            db = rng.choice(DBS)
            events.append(("query", step, "may we write to %s" % db,
                           {"kind": "write?", "entity": db,
                            "truth": oracle_state.get(db)}))
        elif r < 0.7:
            svc = rng.choice(SVCS)
            events.append(("query", step, "can we route traffic to %s" % svc,
                           {"kind": "route?", "entity": svc,
                            "truth": oracle_state.get(svc)}))
        else:
            pl = rng.choice(PIPES)
            events.append(("query", step, "who owns %s" % pl,
                           {"kind": "owner?", "entity": pl,
                            "truth": oracle_owner.get(pl)}))

    for step in range(n_events):
        r = rng.random()
        if r < 0.32:
            emit_state(rng.choice(DBS), "db")
        elif r < 0.46:
            emit_state(rng.choice(SVCS), "svc")
        elif r < 0.57:
            emit_owner(rng.choice(PIPES))
        elif r < 0.65:
            emit_glitch()
        else:
            emit_query()
    return events


# ----------------------------------------------------------------------
# Extraction modes: scripted (default), llm, replay
# ----------------------------------------------------------------------

class Extraction:
    """How the memlambda condition ingests an assertion's English.

    scripted  commit the script's own proposition; isolates the memory
              system (every baseline/headline run);
    llm       route the utterance through extractor.extract_propositions
              (one real LLM call per assertion) and commit whatever comes
              back; measures extractor-dependent contamination: naming
              drift breaks the declared mutex/functional coupling and any
              resulting stale assembly is charged to the extractor. Every
              (utterance -> propositions) pair is appended to --transcript;
    replay    reuse a recorded transcript verbatim, zero API calls; the
              artifact story: an llm-mode table reproduces offline.

    The lww/rag baselines always ingest the scripted propositions: they
    are store idealizations; the extraction confound under measurement is
    memlambda's ingestion path.
    """

    def __init__(self, mode, transcript):
        self.mode = mode
        self.transcript = transcript
        self.failures = 0
        self.extracted_events = 0
        self._replay = {}
        if mode == "replay":
            with open(transcript, encoding="utf-8") as fh:
                for line in fh:
                    rec = json.loads(line)
                    self._replay[rec["utterance"]] = rec["propositions"]

    def extract(self, utt, scripted_prop):
        if self.mode == "scripted":
            return [scripted_prop]
        self.extracted_events += 1
        if self.mode == "replay":
            props = self._replay.get(utt)
            if props is None:
                self.failures += 1
                return []
            return props
        import extractor  # llm mode only: keep the default path LLM-free
        try:
            props = extractor.extract_propositions(utt)
        except ValueError:
            props = []
        props = [{"kind": p["kind"], "fluent": p["fluent"],
                  "utterance": p.get("utterance") or utt} for p in props]
        if not props:
            self.failures += 1
        with open(self.transcript, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"utterance": utt,
                                 "propositions": props}) + "\n")
        return props


# ----------------------------------------------------------------------
# Seed store: distractor memories committed BEFORE the workload
# ----------------------------------------------------------------------

DISTRACTOR_PREDS = ["locatedIn", "runsImage", "backedUpTo", "pagedBy",
                    "taggedWith"]
DISTRACTOR_OBJS = ["region", "img", "vault", "team", "tag"]


def build_seed_store(n, seed):
    """N plausible ops facts about entities OUTSIDE the queried universe
    (hosts, never databases/services/pipelines). They are true and never
    superseded; their only effect is to make retrieval earn its keep;
    an agent that has been running for months does not recall from a
    20-fact store."""
    rng = random.Random(seed * 7919 + 13)
    seeds = []
    for _ in range(n):
        pred = rng.choice(DISTRACTOR_PREDS)
        subj = "host%d" % rng.randint(1, 200)
        obj = "%s%d" % (rng.choice(DISTRACTOR_OBJS), rng.randint(1, 50))
        utt = "%s %s %s" % (subj, pred, obj)
        prop = {"kind": "holds",
                "fluent": {"predicate": pred,
                           "args": [{"kind": "id", "value": subj},
                                    {"kind": "id", "value": obj}]}}
        seeds.append((utt, prop))
    return seeds


# ----------------------------------------------------------------------
# Staleness bookkeeping shared by all scorers
# ----------------------------------------------------------------------

class Supersede:
    """Judges decision inputs stale BY CONTENT: an input is contaminated
    iff the assertion it carries no longer matches the oracle's current
    value for its semantic slot at query time. (A re-assertion of the same
    value supersedes its predecessor without making it stale; the content
    is still true, so consuming it cannot corrupt a decision.)"""

    def __init__(self):
        self.current = {}     # slot -> current true content
        self.content_of = {}  # assertion key -> (slot, content)

    @staticmethod
    def _slot_content(sem):
        if sem["kind"] == "state":
            return ("state", sem["entity"]), sem["pred"]
        return ("owner", sem["entity"]), sem["person"]

    def record(self, key, sem):
        slot, content = self._slot_content(sem)
        if sem.get("authoritative", True):
            self.current[slot] = content
        self.content_of[key] = (slot, content)

    def is_stale(self, key):
        rec = self.content_of.get(key)
        if rec is None:
            return False
        slot, content = rec
        return self.current.get(slot) != content


# ----------------------------------------------------------------------
# Conditions
# ----------------------------------------------------------------------

class MemlambdaCondition:
    name = "memlambda"

    def __init__(self, workdir, extraction=None):
        self.workdir = workdir
        self.extraction = extraction or Extraction("scripted", None)
        self._attach()
        self.sup = Supersede()

    def _attach(self):
        self.agent = MemLambdaAgent(
            os.path.join(self.workdir, "substrate"),
            mutex_predicates=[["readOnly", "writable"],
                              ["online", "offline"]],
            functional_predicates=["ownedBy"])

    def restart(self):
        """Daemon crash mid-run: SIGKILL the daemon process (no clean
        shutdown; the only durability is the per-mutation fsync barrier),
        drop the dead socket, reattach a fresh agent to the same
        substrate. The benchmark process itself survives, so this
        exercises the daemon's crash story, not the client's sidecars.
        The oracle keeps scoring across the boundary, so any lost or
        resurrected belief shows up as a wrong answer or contamination."""
        proc = self.agent._proc
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait(timeout=10)
        self.agent._proc = None
        try:
            self.agent.client.close()
        except Exception:  # noqa: BLE001 - the peer is already dead
            pass
        try:
            os.unlink(self.agent.socket_path)
        except OSError:
            pass
        self._attach()

    def close(self):
        self.agent.close()

    def seed(self, seeds):
        """Commit distractors as ordinary durable memories. They are
        contradiction-free by construction (predicates disjoint from the
        mutex/functional families), so the plain remember path is honest;
        the sidecar index is saved once, not per memory."""
        for utt, prop in seeds:
            resp = self.agent.client.remember_proposition(prop,
                                                          utterance=utt)
            self.agent._index[resp["memory_id"]] = {
                "utterance": utt, "proposition": prop,
                "source": "user-taught"}
        self.agent._save_index()

    def do_assert(self, utt, prop, sem):
        props = self.extraction.extract(utt, prop)
        if not props:
            # Extraction failed: the world moved and the agent missed it.
            # Nothing is recorded, so the miss is scored downstream as a
            # wrong/unknown answer; the honest extractor penalty.
            return
        rep = self.agent.revise_propositions(
            props, source=sem.get("source", "user-taught"))
        # An outranked newcomer (probe glitch losing to a user-taught
        # incumbent) is committed as evidence and retracted, not added;
        # its id still gets staleness bookkeeping so that if it ever
        # reached an assembled input set it would count as contamination.
        for rec in rep["added"] + rep["outranked"]:
            self.sup.record(rec["memory_id"], sem)

    def assemble(self, question):
        recalled = self.agent._recall_with_utterances(question, k=6)
        _context, ids = self.agent._render_context(recalled)
        return ids

    def _holds(self, pred, args):
        pattern = {"predicate": pred,
                   "args": [{"kind": "id", "value": a} for a in args]}
        return self.agent.client.holds_now(pattern).get("value") is not None

    def answer(self, q):
        if q["kind"] in ("write?", "route?"):
            pos, neg = PAIRS["db" if q["kind"] == "write?" else "svc"]
            if self._holds(pos, [q["entity"]]):
                return pos
            if self._holds(neg, [q["entity"]]):
                return neg
            return None
        holders = [p for p in PERSONS
                   if self._holds("ownedBy", [q["entity"], p])]
        return holders[0] if len(holders) == 1 else \
            (holders and "AMBIGUOUS:%s" % ",".join(holders) or None)


class LwwCondition:
    name = "lww"

    def __init__(self, _workdir):
        self.store = {}     # (pred, args-tuple) -> truthy
        self.order = []     # insertion order for owner scans
        self.sup = Supersede()
        self._n = 0

    def close(self):
        pass

    def seed(self, seeds):
        for i, (utt, prop) in enumerate(seeds):
            f = prop["fluent"]
            k = (f["predicate"], tuple(a["value"] for a in f["args"]))
            self.store[k] = "seed-%d" % i

    def do_assert(self, utt, prop, sem):
        self._n += 1
        key = "lww-%d" % self._n
        f = prop["fluent"]
        k = (f["predicate"], tuple(a["value"] for a in f["args"]))
        self.store[k] = key
        if k not in self.order:
            self.order.append(k)
        self.sup.record(key, sem)

    def assemble(self, q):
        """The entries a naive client consults for this decision."""
        keys = []
        if q["kind"] in ("write?", "route?"):
            pos, neg = PAIRS["db" if q["kind"] == "write?" else "svc"]
            for pred in (pos, neg):
                k = (pred, (q["entity"],))
                if k in self.store:
                    keys.append(self.store[k])
        else:
            for p in PERSONS:
                k = ("ownedBy", (q["entity"], p))
                if k in self.store:
                    keys.append(self.store[k])
        return keys

    def answer(self, q):
        if q["kind"] in ("write?", "route?"):
            pos, neg = PAIRS["db" if q["kind"] == "write?" else "svc"]
            # The naive client checks the enabling predicate first; a
            # superseded-but-still-present entry answers.
            if (pos, (q["entity"],)) in self.store:
                return pos
            if (neg, (q["entity"],)) in self.store:
                return neg
            return None
        holders = [p for p in PERSONS
                   if ("ownedBy", (q["entity"], p)) in self.store]
        if not holders:
            return None
        return holders[0] if len(holders) == 1 else \
            "AMBIGUOUS:%s" % ",".join(holders)


class RagCondition:
    name = "rag"

    def __init__(self, _workdir):
        self.snippets = []  # (key, step, utterance, sem)
        self.sup = Supersede()
        self._n = 0

    def close(self):
        pass

    def seed(self, seeds):
        for i, (utt, prop) in enumerate(seeds):
            subj = prop["fluent"]["args"][0]["value"]
            self.snippets.append(("seed-%d" % i, 0, utt,
                                  {"kind": "distractor", "entity": subj}))

    def do_assert(self, utt, prop, sem):
        self._n += 1
        key = "rag-%d" % self._n
        self.snippets.append((key, self._n, utt, sem))
        self.sup.record(key, sem)

    def _topk(self, question, k=6):
        q_tokens = set(question.lower().split())
        scored = []
        for key, step, utt, sem in self.snippets:
            overlap = len(q_tokens & set(utt.lower().split()))
            if overlap:
                scored.append((overlap, step, key, utt, sem))
        scored.sort(key=lambda t: (-t[0], -t[1]))
        return scored[:k]

    def assemble(self, q):
        # Deliberately UNFILTERED, unlike answer() below: assemble models
        # everything retrieval puts in front of the decision (that is
        # where contamination is judged), answer models a charitable
        # reader who ignores the off-entity noise. The gap between the
        # two IS the benchmark's point: the input boundary separates the
        # conditions even where answer accuracy does not.
        question = {"write?": "may we write to %s",
                    "route?": "can we route traffic to %s",
                    "owner?": "who owns %s"}[q["kind"]] % q["entity"]
        return [t[2] for t in self._topk(question)]

    def answer(self, q):
        question = {"write?": "may we write to %s",
                    "route?": "can we route traffic to %s",
                    "owner?": "who owns %s"}[q["kind"]] % q["entity"]
        hits = self._topk(question)
        # Charitable reader: newest retrieved snippet about THIS entity.
        about = [t for t in hits if t[4]["entity"] == q["entity"]]
        if not about:
            return None
        about.sort(key=lambda t: -t[1])
        sem = about[0][4]
        return sem["pred"] if sem["kind"] == "state" else sem["person"]


# ----------------------------------------------------------------------
# Runner
# ----------------------------------------------------------------------

def run_condition(cond, events, restart_at=frozenset()):
    stats = {"queries": 0, "correct": 0, "wrong": 0, "unknown": 0,
             "contaminated_queries": 0, "contaminated_inputs": 0,
             "restarts": 0, "curve": [], "precision_curve": []}
    window = {"q": 0, "c": 0, "p_sum": 0.0, "p_n": 0}
    prec_sum, prec_n = 0.0, 0
    for i, ev in enumerate(events):
        # Mid-run process death (durable conditions only): the in-memory
        # baselines are idealizations with no persistence story to test.
        if i in restart_at and hasattr(cond, "restart"):
            cond.restart()
            stats["restarts"] += 1
        if ev[0] == "assert":
            _, _step, utt, prop, sem = ev
            cond.do_assert(utt, prop, sem)
            continue
        _, _step, _question, q = ev
        stats["queries"] += 1
        window["q"] += 1

        inputs = cond.assemble(q)
        stale = [k for k in inputs if cond.sup.is_stale(k)]
        if stale:
            stats["contaminated_queries"] += 1
            stats["contaminated_inputs"] += len(stale)

        # Assembled-input precision@k: of everything the assembler placed
        # before this decision, the fraction that is on-topic (the queried
        # semantic slot) AND current. Tracked over the run, so store growth
        # shows up as a curve, not an average.
        want = ("state" if q["kind"] in ("write?", "route?") else "owner",
                q["entity"])
        if inputs:
            good = sum(1 for key in inputs
                       if cond.sup.content_of.get(key, (None,))[0] == want
                       and not cond.sup.is_stale(key))
            prec = good / float(len(inputs))
            prec_sum += prec
            prec_n += 1
            window["p_sum"] += prec
            window["p_n"] += 1

        ans = cond.answer(q)
        truth = q["truth"]
        if ans is None and truth is None:
            stats["correct"] += 1
            window["c"] += 1
        elif ans is None or truth is None:
            stats["unknown"] += 1
        elif ans == truth:
            stats["correct"] += 1
            window["c"] += 1
        else:
            stats["wrong"] += 1
        if window["q"] == 25:
            stats["curve"].append(round(window["c"] / 25.0, 3))
            if window["p_n"]:
                stats["precision_curve"].append(
                    round(window["p_sum"] / window["p_n"], 3))
            window = {"q": 0, "c": 0, "p_sum": 0.0, "p_n": 0}
    stats["precision_at_k"] = round(prec_sum / prec_n, 3) if prec_n else None
    return stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--events", type=int, default=300)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--restarts", type=int, default=0,
                    help="SIGKILL + reattach the memlambda substrate this "
                         "many times, evenly spaced through the run")
    ap.add_argument("--seed-store", type=int, default=0, metavar="N",
                    help="commit N distractor memories to every "
                         "condition before the workload runs")
    ap.add_argument("--extraction", default="scripted",
                    choices=["scripted", "llm", "replay"],
                    help="memlambda ingestion: scripted (default, LLM-free)"
                         ", llm (real extractor calls, logged to "
                         "--transcript), replay (reuse a transcript, "
                         "zero API calls)")
    ap.add_argument("--transcript", metavar="PATH",
                    help="extraction transcript JSONL (written by llm "
                         "mode, read by replay mode)")
    ap.add_argument("--json", metavar="PATH")
    args = ap.parse_args()
    if args.extraction != "scripted" and not args.transcript:
        ap.error("--extraction %s requires --transcript" % args.extraction)

    events = build_script(args.events, args.seed)
    n_assert = sum(1 for e in events if e[0] == "assert")
    n_query = len(events) - n_assert
    n_glitch = sum(1 for e in events
                   if e[0] == "assert" and not e[4].get("authoritative", True))
    restart_at = frozenset(len(events) * (k + 1) // (args.restarts + 1)
                           for k in range(args.restarts))
    if len(restart_at) < args.restarts:
        # Evenly spaced points collide when --restarts crowds --events;
        # a set silently under-delivers kills, so say what actually runs.
        print("note: only %d distinct restart points fit %d events "
              "(--restarts %d)"
              % (len(restart_at), len(events), args.restarts))
    print("workload: %d events (%d assertions incl. %d rank-conflict "
          "probe glitches, %d queries), seed=%d%s"
          % (len(events), n_assert, n_glitch, n_query, args.seed,
             ", %d mid-run process kills" % len(restart_at)
             if restart_at else ""))

    seeds = build_seed_store(args.seed_store, args.seed)
    if seeds:
        print("seed store: %d distractor memories per condition"
              % len(seeds))

    report = {"events": len(events), "assertions": n_assert,
              "rank_conflicts": n_glitch,
              "queries": n_query, "seed": args.seed,
              "seed_store": len(seeds),
              "restarts": args.restarts, "extraction": args.extraction,
              "conditions": {}}
    extraction = Extraction(args.extraction, args.transcript)
    for cls in (MemlambdaCondition, LwwCondition, RagCondition):
        workdir = tempfile.mkdtemp(prefix="bench-%s-" % cls.name)
        cond = (cls(workdir, extraction) if cls is MemlambdaCondition
                else cls(workdir))
        try:
            if seeds:
                cond.seed(seeds)
            stats = run_condition(cond, events, restart_at=restart_at)
        finally:
            cond.close()
            shutil.rmtree(workdir, ignore_errors=True)
        report["conditions"][cls.name] = stats
        acc = stats["correct"] / max(1, stats["queries"])
        print("%-10s accuracy=%5.1f%%  wrong=%-3d unknown=%-3d "
              "contaminated: %d/%d queries (%d stale inputs)%s"
              % (cls.name, 100 * acc, stats["wrong"], stats["unknown"],
                 stats["contaminated_queries"], stats["queries"],
                 stats["contaminated_inputs"],
                 "  [survived %d kills]" % stats["restarts"]
                 if stats["restarts"] else ""))
        print("%-10s accuracy curve (per 25 queries): %s"
              % ("", stats["curve"]))
        print("%-10s input precision@k=%.3f  curve: %s"
              % ("", stats["precision_at_k"] or 0.0,
                 stats["precision_curve"]))

    if args.extraction != "scripted":
        report["extraction_stats"] = {"events": extraction.extracted_events,
                                      "failures": extraction.failures}
        print("extraction (%s): %d events, %d failures"
              % (args.extraction, extraction.extracted_events,
                 extraction.failures))

    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(report, fh, indent=2)
        print("report written to %s" % args.json)

    # In scripted mode the benchmark is also a regression test of the
    # thesis property: memlambda's assembled decision inputs must be
    # contamination-free. llm/replay modes MEASURE extractor-dependent
    # degradation; reporting it is the run's purpose, not a failure.
    ml = report["conditions"]["memlambda"]
    if args.extraction != "scripted":
        print("extraction mode %s: memlambda correct=%d/%d unknown=%d "
              "wrong=%d contaminated=%d (measured, not asserted)"
              % (args.extraction, ml["correct"], ml["queries"],
                 ml["unknown"], ml["wrong"], ml["contaminated_queries"]))
        return 0
    if ml["contaminated_queries"] != 0:
        print("FAIL: memlambda produced contaminated decision inputs")
        return 1
    if ml["wrong"] != 0:
        print("FAIL: memlambda answered against the oracle")
        return 1
    print("OK: memlambda: %d/%d correct, %d unknown, 0 wrong answers, "
          "0 contaminated inputs"
          % (ml["correct"], ml["queries"], ml["unknown"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
