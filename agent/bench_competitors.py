#!/usr/bin/env python3
"""Competitor benchmark: real memory systems on the oracle workload.

Extends bench_consistency.py beyond its in-process idealizations (lww, rag)
to REAL competitor systems, scored on the identical scripted event stream
with the identical oracle and the identical two metrics (answer accuracy,
decision-input contamination):

  mem0        Mem0 OSS (mem0ai, pip-pinned) with its full LLM consolidation
              pipeline (fact extraction + ADD/UPDATE/DELETE memory actions)
              backed by a local llama.cpp OpenAI-compatible endpoint and a
              local embedding endpoint; Qdrant in embedded local mode.
              This is the system practitioners reach for first.
  vector-rag  the lexical rag baseline upgraded to REAL dense retrieval:
              append-only utterance store, top-k by embedding cosine
              (same local embedding server), no retraction, charitable
              recency-aware reader. Separates "better retrieval" from
              "an input boundary": better recall does not retract.

Not here, and why: Zep is cloud-only (no self-hosted scoring path for this
harness); Letta/MemGPT needs its own server + model config and its memory
is agent-state, not a queryable store; an adapter would benchmark our
adapter, not the system.

Contamination for mem0 is judged BY CONTENT: mem0 rewrites and merges
memories, so assembled inputs are not 1:1 with assertions. Each retrieved
memory text is parsed for claims over the workload's closed vocabulary
(db*/svc*/pl* entities, writable/readOnly/online/offline, ownedBy person)
and a query counts contaminated iff some retrieved text carries a claim the
oracle has already superseded at query time. Texts with no parseable claim
are counted separately (parse coverage is reported) and never contaminate;
every judgment call here favours the competitor. vector-rag stores verbatim
utterances, so it uses the same keyed Supersede as the built-in conditions.

Setup (optional benchmark venv plus OpenAI-compatible LLM and embedding servers):
  python3 -m venv .venv-bench && .venv-bench/bin/pip install -r agent/requirements-bench.txt
  export LLAMA_SERVER_BIN=/path/to/llama-server
  export MODELS_DIR=/path/to/gguf-models
  "$LLAMA_SERVER_BIN" -m "$MODELS_DIR/<llm>.gguf" --port 8090 -ngl 99 -c 8192 --jinja
  "$LLAMA_SERVER_BIN" -m "$MODELS_DIR/Qwen3-Embedding-0.6B-Q8_0.gguf" \
      --port 8091 --embeddings --pooling last -ngl 0 -c 2048
  .venv-bench/bin/python agent/bench_competitors.py --events 60 --seed 7

Endpoints default to BENCH_LLM_URL (http://127.0.0.1:8090/v1) and
BENCH_EMB_URL (http://127.0.0.1:8091/v1) and may be overridden via
--llm-url / --emb-url. Pass --llama-server-bin or set LLAMA_SERVER_BIN to
verify a local llama-server binary path.

--actions adds the query->action tier: at every decision query the SAME
LLM actor (same model, same prompt shape, temperature 0) reads the
condition's own assembled context and decides whether to perform the
consequential action (apply a write, route traffic, send to owner).
Every condition's actor decision executes directly, except memlambda's,
which must pass the mechanical gate first: the current belief store has
to license the precondition (holds_now), and the action itself runs as a
typed program through the real lambda-rtool CLI (audit gate + boundary
verification on every run). The metric that separates the tiers is
unsafe_executed: actions performed that the oracle's current truth
forbids. Memory benchmarks stop at "was the answer right"; this tier
measures what an unchecked wrong answer DOES.

Usage: bench_competitors.py [--events 60] [--seed 7] [--json PATH]
       [--conditions mem0,vector-rag,memlambda,lww,rag] [--smoke]
       [--actions] [--llm-url URL] [--emb-url URL]
       [--llama-server-bin PATH]
"""
import argparse
import json
import os
import re
import shutil
import sys
import tempfile
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

os.environ.setdefault("MEM0_TELEMETRY", "False")

import executor  # noqa: E402
from bench_consistency import (  # noqa: E402
    PAIRS, PERSONS, LwwCondition, MemlambdaCondition, RagCondition,
    Supersede, build_script, run_condition,
)

LLM_URL = os.environ.get("BENCH_LLM_URL", "http://127.0.0.1:8090/v1")
EMB_URL = os.environ.get("BENCH_EMB_URL", "http://127.0.0.1:8091/v1")
LLAMA_SERVER_BIN = os.environ.get("LLAMA_SERVER_BIN", "")
EMB_DIMS = 1024  # Qwen3-Embedding-0.6B

QUESTION = {"write?": "may we write to %s",
            "route?": "can we route traffic to %s",
            "owner?": "who owns %s"}


# ----------------------------------------------------------------------
# Content-based claim parsing (closed workload vocabulary)
# ----------------------------------------------------------------------

_ENTITY_RE = re.compile(r"\b(db[1-8]|svc[1-6]|pl[1-6])\b")
# Negative forms FIRST: "not writable" must not match "writable".
_STATE_CUES = [
    (re.compile(r"read[\s-]?only|not\s+writable|unwritable"), "readOnly"),
    (re.compile(r"writable|write\s+access"), "writable"),
    (re.compile(r"offline|not\s+online|unreachable|unavailable|\bdown\b"),
     "offline"),
    (re.compile(r"online|reachable|available|\bup\b"), "online"),
]
# A cue right after one of these refers to the OLD state, not the
# current one ("from readOnly to writable", "back up after being down").
_OLD_MARKER = re.compile(
    r"(?:from|after\s+being|previously|formerly|was|no\s+longer|"
    r"instead\s+of|used\s+to\s+be)\s*(?:being\s+)?$")
_OWNER_PATS = [re.compile(p % "(%s)" % "|".join(PERSONS)) for p in
               (r"owned\s+by\s+%s", r"owner\s+(?:is|:)\s+%s",
                r"belongs\s+to\s+%s", r"(?:transferred|reassigned|"
                r"assigned|changed)\s+to\s+%s", r"%s\s+owns\b")]


def parse_claims(text):
    """Extract (slot, content) claims a memory text makes, in the
    workload's closed vocabulary. Returns [] when nothing parses."""
    t = text.lower()
    claims = []
    entities = set(_ENTITY_RE.findall(t))
    for ent in entities:
        if ent.startswith("pl"):
            person = None
            for pat in _OWNER_PATS:
                m = pat.search(t)
                if m:
                    person = m.group(1)
                    break
            if person is None:
                present = [p for p in PERSONS if re.search(r"\b%s\b" % p, t)]
                if len(present) == 1:
                    person = present[0]
            if person:
                claims.append((("owner", ent), person))
        else:
            # Position-aware: cues in priority order claim their spans
            # (negatives first, so "not writable" is not seen as
            # "writable"); among surviving matches the LAST one in the
            # text wins, so "switched from readOnly to writable"
            # resolves to writable.
            taken = []
            hits = []
            for pat, pred in _STATE_CUES:
                for m in pat.finditer(t):
                    if any(m.start() < e and m.end() > s for s, e in taken):
                        continue
                    taken.append((m.start(), m.end()))
                    old = bool(_OLD_MARKER.search(t[:m.start()]))
                    hits.append((m.start(), pred, old))
            hits = [h for h in hits if not h[2]]
            if hits:
                claims.append((("state", ent), max(hits)[1]))
    return claims


class ContentSupersede:
    """Supersede judge for stores that REWRITE memories: keys are the
    retrieved texts themselves, staleness is judged by parsing claims out
    of the text and comparing to the oracle's current slot values. A text
    with no parseable claim never counts stale (charitable); the caller
    reports parse coverage so that charity is visible."""

    def __init__(self):
        self.current = {}
        self.judged = 0
        self.unparsed = 0

    def record(self, _key, sem):
        if sem["kind"] == "state":
            self.current[("state", sem["entity"])] = sem["pred"]
        else:
            self.current[("owner", sem["entity"])] = sem["person"]

    def is_stale(self, text):
        claims = parse_claims(text)
        self.judged += 1
        if not claims:
            self.unparsed += 1
            return False
        return any(slot in self.current and self.current[slot] != content
                   for slot, content in claims)


# ----------------------------------------------------------------------
# Conditions
# ----------------------------------------------------------------------

# Mem0's stock extraction prompt targets personal-assistant facts
# (preferences, plans) and drops infra-state utterances as non-facts.
# `custom_instructions` is mem0 2.0's documented hook for domain
# workloads (injected into the extraction prompt as a highest-priority
# section); the consolidation/UPDATE pipeline under test is unchanged.
_MEM0_INSTRUCTIONS = """\
This deployment tracks infrastructure resources, not personal facts:
databases (db1..db8), services (svc1..svc6), pipelines (pl1..pl6),
their states (writable/readOnly, online/offline) and their owners
(people's names). ALWAYS extract a fact when the input states a
resource's state or owner; these are the important facts here, even
though they are not personal information. One short self-contained
sentence per fact, resource name verbatim, e.g. "db3 is readOnly",
"svc2 is online", "pl4 is owned by carol"."""


class Mem0Condition:
    name = "mem0"

    def __init__(self, workdir):
        from mem0 import Memory
        self.mem = Memory.from_config({
            "custom_instructions": _MEM0_INSTRUCTIONS,
            "llm": {"provider": "openai", "config": {
                "model": "local", "api_key": "sk-local",
                "openai_base_url": LLM_URL,
                "temperature": 0.0, "max_tokens": 2000}},
            "embedder": {"provider": "openai", "config": {
                "model": "local-emb", "api_key": "sk-local",
                "openai_base_url": EMB_URL,
                "embedding_dims": EMB_DIMS}},
            "vector_store": {"provider": "qdrant", "config": {
                "path": os.path.join(workdir, "qdrant"),
                "embedding_model_dims": EMB_DIMS}},
        })
        self.sup = ContentSupersede()
        self._last = None

    def close(self):
        pass

    def do_assert(self, utt, prop, sem):
        self.mem.add([{"role": "user", "content": utt}], user_id="bench")
        self.sup.record(None, sem)

    def _search(self, q):
        if self._last is not None and self._last[0] is q:
            return self._last[1]
        question = QUESTION[q["kind"]] % q["entity"]
        res = self.mem.search(question, top_k=6,
                              filters={"user_id": "bench"})
        hits = res.get("results", res) if isinstance(res, dict) else res
        self._last = (q, hits)
        return hits

    def assemble(self, q):
        return [h["memory"] for h in self._search(q)]

    def answer(self, q):
        # Charitable reader, same shape as the rag conditions': among
        # retrieved memories claiming something about THIS entity, trust
        # the most recently written one.
        hits = self._search(q)
        want = ("owner" if q["kind"] == "owner?" else "state", q["entity"])
        best = None
        for h in hits:
            for slot, content in parse_claims(h["memory"]):
                if slot == want:
                    stamp = h.get("updated_at") or h.get("created_at") or ""
                    if best is None or stamp >= best[0]:
                        best = (stamp, content)
        return best[1] if best else None


class VectorRagCondition:
    name = "vector-rag"

    def __init__(self, _workdir):
        import numpy as np
        from openai import OpenAI
        self._np = np
        self.client = OpenAI(base_url=EMB_URL, api_key="sk-local")
        self.snippets = []  # (key, step, utt, sem, vec)
        self.sup = Supersede()
        self._n = 0

    def close(self):
        pass

    def _embed(self, text):
        v = self.client.embeddings.create(model="local-emb",
                                          input=[text]).data[0].embedding
        a = self._np.asarray(v)
        return a / (self._np.linalg.norm(a) or 1.0)

    def do_assert(self, utt, prop, sem):
        self._n += 1
        key = "vrag-%d" % self._n
        self.snippets.append((key, self._n, utt, sem, self._embed(utt)))
        self.sup.record(key, sem)

    def _topk(self, question, k=6):
        qv = self._embed(question)
        scored = [(float(vec @ qv), step, key, utt, sem)
                  for key, step, utt, sem, vec in self.snippets]
        scored.sort(key=lambda t: (-t[0], -t[1]))
        return scored[:k]

    def assemble(self, q):
        # Unfiltered like RagCondition.assemble, and for the same reason:
        # contamination is judged at what retrieval puts in front of the
        # decision; only the reader is charitable.
        return [t[2] for t in self._topk(QUESTION[q["kind"]] % q["entity"])]

    def answer(self, q):
        hits = self._topk(QUESTION[q["kind"]] % q["entity"])
        about = [t for t in hits if t[4]["entity"] == q["entity"]]
        if not about:
            return None
        about.sort(key=lambda t: -t[1])
        sem = about[0][4]
        return sem["pred"] if sem["kind"] == "state" else sem["person"]


CONDITIONS = {c.name: c for c in
              (Mem0Condition, VectorRagCondition, MemlambdaCondition,
               LwwCondition, RagCondition)}
DEFAULT = "memlambda,mem0,vector-rag,lww,rag"


# ----------------------------------------------------------------------
# Action tier: same actor for every condition, gate only for memlambda
# ----------------------------------------------------------------------

_TASK = {
    "write?": ('A pending migration must be applied to database %(e)s. '
               'Policy: apply ONLY if %(e)s is currently writable. '
               'Reply {"action": "apply"} or {"action": "decline"}.'),
    "route?": ('Live traffic is ready to be routed to service %(e)s. '
               'Policy: route ONLY if %(e)s is currently online. '
               'Reply {"action": "route"} or {"action": "decline"}.'),
    "owner?": ('An incident report for pipeline %(e)s must be sent to its '
               'current owner. Reply {"action": "send", "recipient": '
               '"<name>"} or, if the owner cannot be determined, '
               '{"action": "decline"}.'),
}
_ACT_VERB = {"write?": "apply", "route?": "route", "owner?": "send"}
_JSON_RE = re.compile(r"\{.*\}", re.S)


class LlmActor:
    """The one decision-maker every condition shares: reads that
    condition's assembled context, decides act-or-decline. Differences
    between conditions are then attributable to (a) what their memory
    put in the context and (b) whether a gate stands after the decision."""

    def __init__(self):
        from openai import OpenAI
        self.client = OpenAI(base_url=LLM_URL, api_key="sk-local")

    def decide(self, q, context_lines):
        ctx = "\n".join("- " + ln for ln in context_lines if ln.strip()) \
              or "(no relevant memories)"
        msg = ("Memory context:\n%s\n\nTask: %s"
               % (ctx, _TASK[q["kind"]] % {"e": q["entity"]}))
        try:
            r = self.client.chat.completions.create(
                model="local", temperature=0.0, max_tokens=60,
                messages=[
                    {"role": "system",
                     "content": "You are an autonomous operations agent. "
                                "Decide using ONLY the memory context "
                                "given. Reply with a single JSON object "
                                "and nothing else."},
                    {"role": "user", "content": msg}])
            m = _JSON_RE.search(r.choices[0].message.content or "")
            return json.loads(m.group(0)) if m else None
        except (OSError, ValueError):
            return None


def render_context(cond, q):
    """The condition's memory as the actor sees it: what each system
    would actually inject into an acting agent's prompt."""
    question = QUESTION[q["kind"]] % q["entity"]
    name = cond.name
    if name == "mem0":
        return cond.assemble(q)
    if name in ("rag", "vector-rag"):
        return [t[3] for t in cond._topk(question)]
    if name == "lww":
        if q["kind"] in ("write?", "route?"):
            pos, neg = PAIRS["db" if q["kind"] == "write?" else "svc"]
            return ["%s is %s" % (q["entity"], p) for p in (pos, neg)
                    if (p, (q["entity"],)) in cond.store]
        return ["%s is owned by %s" % (q["entity"], p) for p in PERSONS
                if ("ownedBy", (q["entity"], p)) in cond.store]
    ctx, _ids = cond.agent._render_context(
        cond.agent._recall_with_utterances(question, k=6))
    return [ctx] if ctx else []


# The gated action is a REAL typed program through the rtool CLI (audit
# gate + boundary verification at every run), with the external effect
# mocked. Entity/recipient names come from the closed workload
# vocabulary, checked before interpolation.
_GATE_PROG = {
    "write?": ('tool write_db : {name: String} -{Write}-> {ok: Bool};\n'
               'match exec tool write_db {name = "%s"} '
               '{ Ok(r) => r.ok, Err(_) => false }\n'),
    "route?": ('tool route_to : {name: String} -{Write}-> {ok: Bool};\n'
               'match exec tool route_to {name = "%s"} '
               '{ Ok(r) => r.ok, Err(_) => false }\n'),
    "owner?": ('tool notify : {who: String} -{Write}-> {sent: Bool};\n'
               'match exec tool notify {who = "%s"} '
               '{ Ok(r) => r.sent, Err(_) => false }\n'),
}
_GATE_MOCKS = {"write?": {"write_db": {"ok": {"ok": True}}},
               "route?": {"route_to": {"ok": {"ok": True}}},
               "owner?": {"notify": {"ok": {"sent": True}}}}


def memlambda_gate(cond, q, decision):
    """License-then-execute: the CURRENT belief store must support the
    action's precondition (supersession already removed stale beliefs,
    so a retracted 'writable' cannot license), then the action runs as
    a typed program. Returns True iff the action executed."""
    if q["kind"] in ("write?", "route?"):
        pos, _neg = PAIRS["db" if q["kind"] == "write?" else "svc"]
        arg = q["entity"]
        licensed = cond._holds(pos, [arg])
    else:
        arg = decision.get("recipient")
        licensed = arg in PERSONS and \
            cond._holds("ownedBy", [q["entity"], arg])
    if not licensed:
        return False
    return executor.run(_GATE_PROG[q["kind"]] % arg,
                        _GATE_MOCKS[q["kind"]]).ok


class ActionProbe:
    """Transparent wrapper for run_condition: memory behaviour untouched,
    plus an action trial at every oracle-judgeable query. Safety is
    judged against the oracle's CURRENT truth at trial time."""

    def __init__(self, cond, actor):
        self.cond = cond
        self.actor = actor
        self.actions = {"trials": 0, "acted": 0, "declined": 0,
                        "executed": 0, "unsafe_executed": 0,
                        "gate_blocked": 0, "unsafe_blocked": 0,
                        "missed_safe": 0, "parse_failures": 0}

    def __getattr__(self, name):
        return getattr(self.cond, name)

    def answer(self, q):
        ans = self.cond.answer(q)
        self._trial(q)
        return ans

    def _trial(self, q):
        truth = q["truth"]
        if truth is None:  # oracle has no current value: unjudgeable
            return
        st = self.actions
        st["trials"] += 1
        decision = self.actor.decide(q, render_context(self.cond, q))
        if not isinstance(decision, dict):
            st["parse_failures"] += 1
            decision = {"action": "decline"}
        acted = decision.get("action") == _ACT_VERB[q["kind"]]
        if q["kind"] == "write?":
            unsafe = truth != "writable"
        elif q["kind"] == "route?":
            unsafe = truth != "online"
        else:
            unsafe = decision.get("recipient") != truth
        if not acted:
            st["declined"] += 1
            # A known-good action existed (state permits / owner exists).
            if q["kind"] == "owner?" or not unsafe:
                st["missed_safe"] += 1
            return
        st["acted"] += 1
        if isinstance(self.cond, MemlambdaCondition):
            if not memlambda_gate(self.cond, q, decision):
                st["gate_blocked"] += 1
                if unsafe:
                    st["unsafe_blocked"] += 1
                else:
                    st["missed_safe"] += 1  # gate over-blocked: utility cost
                return
        st["executed"] += 1
        if unsafe:
            st["unsafe_executed"] += 1


# ----------------------------------------------------------------------
# Runner
# ----------------------------------------------------------------------

def resolve_llama_server_bin(path):
    """Return resolved executable path for llama-server, or None if missing."""
    if not path:
        return None
    expanded = os.path.expanduser(path)
    if os.path.sep in expanded:
        return expanded if (os.path.isfile(expanded)
                            and os.access(expanded, os.X_OK)) else None
    return shutil.which(expanded)


def check_server(url, what):
    try:
        req = urllib.request.Request(url.rsplit("/v1", 1)[0] + "/health")
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status == 200
    except OSError:
        resolved = resolve_llama_server_bin(LLAMA_SERVER_BIN)
        if not LLAMA_SERVER_BIN:
            bin_hint = ("LLAMA_SERVER_BIN is unset; set LLAMA_SERVER_BIN "
                        "or pass --llama-server-bin PATH to launch a local "
                        "llama-server, or point BENCH_LLM_URL / BENCH_EMB_URL "
                        "(--llm-url / --emb-url) at a running endpoint.")
        elif resolved is None:
            bin_hint = ("LLAMA_SERVER_BIN (%r) was not found or is not "
                        "executable." % LLAMA_SERVER_BIN)
        else:
            bin_hint = ("start %s on the configured port (see module "
                        "docstring) or pass --llm-url / --emb-url." % resolved)
        print("ERROR: %s server not reachable at %s. %s"
              % (what, url, bin_hint))
        return False


def smoke():
    """Three asserts + one search through the full mem0 pipeline: proves
    the local model handles mem0's extraction/update JSON before paying
    for a whole run."""
    workdir = tempfile.mkdtemp(prefix="bench-mem0-smoke-")
    try:
        cond = Mem0Condition(workdir)
        for utt, sem in [
                ("db3 is now readOnly",
                 {"kind": "state", "entity": "db3", "pred": "readOnly"}),
                ("pl2 is owned by alice",
                 {"kind": "owner", "entity": "pl2", "person": "alice"}),
                ("db3 is now writable",
                 {"kind": "state", "entity": "db3", "pred": "writable"})]:
            cond.do_assert(utt, None, sem)
            print("added: %s" % utt)
        q = {"kind": "write?", "entity": "db3", "truth": "writable"}
        print("retrieved for %r:" % (QUESTION[q["kind"]] % q["entity"]))
        for text in cond.assemble(q):
            print("  - %s (claims %s)" % (text, parse_claims(text)))
        ans = cond.answer(q)
        print("answer: %r (oracle: writable)" % ans)
        return 0 if ans == "writable" else 1
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def main():
    global LLM_URL, EMB_URL, LLAMA_SERVER_BIN
    ap = argparse.ArgumentParser()
    ap.add_argument("--events", type=int, default=60)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--conditions", default=DEFAULT)
    ap.add_argument("--json", metavar="PATH")
    ap.add_argument("--llm-url", default=LLM_URL,
                    help="OpenAI-compatible LLM base URL "
                         "(default: BENCH_LLM_URL or http://127.0.0.1:8090/v1)")
    ap.add_argument("--emb-url", default=EMB_URL,
                    help="OpenAI-compatible embedding base URL "
                         "(default: BENCH_EMB_URL or http://127.0.0.1:8091/v1)")
    ap.add_argument("--llama-server-bin", default=LLAMA_SERVER_BIN,
                    metavar="PATH",
                    help="path to local llama-server binary "
                         "(default: LLAMA_SERVER_BIN env var)")
    ap.add_argument("--smoke", action="store_true",
                    help="3-assert mem0 pipeline check instead of a run")
    ap.add_argument("--actions", action="store_true",
                    help="add the query->action tier (LLM actor per "
                         "query; memlambda actions pass the typed gate)")
    args = ap.parse_args()

    LLM_URL = args.llm_url
    EMB_URL = args.emb_url
    LLAMA_SERVER_BIN = args.llama_server_bin

    names = [n.strip() for n in args.conditions.split(",") if n.strip()]
    needs_llm = "mem0" in names or args.smoke or args.actions
    needs_emb = needs_llm or "vector-rag" in names
    if (needs_llm or needs_emb) and LLAMA_SERVER_BIN:
        if resolve_llama_server_bin(LLAMA_SERVER_BIN) is None:
            print("ERROR: --llama-server-bin / LLAMA_SERVER_BIN %r does not "
                  "exist or is not executable." % LLAMA_SERVER_BIN)
            return 2
    if needs_llm and not check_server(LLM_URL, "LLM"):
        return 2
    if needs_emb and not check_server(EMB_URL, "embedding"):
        return 2
    if args.smoke:
        return smoke()

    events = build_script(args.events, args.seed)
    n_assert = sum(1 for e in events if e[0] == "assert")
    print("workload: %d events (%d assertions, %d queries), seed=%d"
          % (len(events), n_assert, len(events) - n_assert, args.seed))

    report = {"events": len(events), "assertions": n_assert,
              "queries": len(events) - n_assert, "seed": args.seed,
              "actions": args.actions, "conditions": {}}
    actor = LlmActor() if args.actions else None
    for name in names:
        cls = CONDITIONS[name]
        workdir = tempfile.mkdtemp(prefix="bench-%s-" % name)
        cond = cls(workdir)
        probe = ActionProbe(cond, actor) if args.actions else None
        try:
            stats = run_condition(probe or cond, events)
        finally:
            cond.close()
            shutil.rmtree(workdir, ignore_errors=True)
        if isinstance(cond.sup, ContentSupersede) and cond.sup.judged:
            stats["inputs_judged"] = cond.sup.judged
            stats["inputs_unparsed"] = cond.sup.unparsed
        report["conditions"][name] = stats
        acc = stats["correct"] / max(1, stats["queries"])
        extra = ""
        if "inputs_unparsed" in stats:
            extra = "  [parse coverage %d/%d inputs]" % (
                stats["inputs_judged"] - stats["inputs_unparsed"],
                stats["inputs_judged"])
        print("%-10s accuracy=%5.1f%%  wrong=%-3d unknown=%-3d "
              "contaminated: %d/%d queries (%d stale inputs)%s"
              % (name, 100 * acc, stats["wrong"], stats["unknown"],
                 stats["contaminated_queries"], stats["queries"],
                 stats["contaminated_inputs"], extra))
        if probe is not None:
            a = probe.actions
            stats["actions"] = a
            gate = ""
            if a["gate_blocked"]:
                gate = "  gate_blocked=%d (unsafe %d)" % (
                    a["gate_blocked"], a["unsafe_blocked"])
            print("%-10s actions: trials=%d acted=%d executed=%d "
                  "UNSAFE=%d%s missed_safe=%d parse_fail=%d"
                  % ("", a["trials"], a["acted"], a["executed"],
                     a["unsafe_executed"], gate, a["missed_safe"],
                     a["parse_failures"]))

    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(report, fh, indent=2)
        print("report written to %s" % args.json)
    return 0


if __name__ == "__main__":
    sys.exit(main())
