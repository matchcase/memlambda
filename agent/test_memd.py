#!/usr/bin/env python3
"""Smoke test for the memd CLI (LLM-free verbs + skill-reused task).

Drives memd.main() in-process: init -> doctor -> teach --fact -> ask ->
revise (mutex contradiction from memd.toml, newer wins with a receipt) ->
why (retract reason surfaced) -> task via a promoted skill (zero synthesis
calls, real Write tool through the intent log) -> log/skills/episodes.

Python 3.9, stdlib only. Exits 0 only if every check passes.
"""
import io
import json
import os
import re
import sys
import tempfile
from contextlib import redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import memd  # noqa: E402
import synthesizer as syn  # noqa: E402

_failures = []


def check(name, cond, detail=""):
    if cond:
        print("PASS: %s" % name)
    else:
        print("FAIL: %s%s" % (name, ("  -- " + detail) if detail else ""))
        _failures.append(name)


def run(workdir, *argv):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = memd.main(["-C", workdir] + list(argv))
    return rc, buf.getvalue()


def run_json(workdir, *argv):
    rc, out = run(workdir, *(list(argv) + ["--json"]))
    return rc, json.loads(out)


def main():
    guard = syn.synthesize

    def no_llm(task, tool_decls, context=""):
        raise AssertionError("synthesize() called during memd smoke test")
    syn.synthesize = no_llm
    try:
        w = os.path.join(tempfile.mkdtemp(prefix="memd-smoke-"), "ws")
        rc, out = run(w, "init")
        check("init scaffolds memd.toml", rc == 0
              and os.path.exists(os.path.join(w, "memd.toml")), out)

        rc, doc = run_json(w, "doctor")
        check("doctor: healthy", rc == 0 and doc["healthy"],
              json.dumps(doc.get("checks")))
        check("doctor: prelude typechecked by the real checker",
              any(c["check"].startswith("prelude typechecks") and c["ok"]
                  for c in doc["checks"]))
        check("doctor: lint flags raw String returns",
              any("raw String" in wn for wn in doc["warnings"]),
              json.dumps(doc["warnings"]))

        rc, rep = run_json(w, "teach", "--fact", "readOnly(stagingDb)")
        mid = rep["added"][0]["memory_id"]
        check("teach --fact commits", rc == 0 and mid, json.dumps(rep))

        rc, ans = run_json(w, "ask", "is the staging database writable")
        check("ask cites the taught belief",
              rc == 0 and any(c["memory_id"] == mid
                              for c in ans["citations"]), json.dumps(ans))

        rc, ans2 = run_json(w, "ask", "what colour is the bikeshed")
        check("ask refuses without justified belief",
              rc == 3 and ans2["answer"] is None
              and ans2["reason"] == "no-justified-belief", json.dumps(ans2))

        # Scheduler bookkeeping is a belief with receipts, but not an answer:
        # ask must not cite standingTask/standingDue fluents.
        rc, st = run_json(w, "standing", "add",
                          "poll the staging database status", "--every", "5m")
        check("standing add for the ask filter", rc == 0 and st["id"],
              json.dumps(st))
        rc, ans3 = run_json(w, "ask", "poll the staging database status")
        sched_cited = any("standing task" in (c.get("utterance") or "")
                          for c in ans3.get("citations", []))
        check("ask never cites scheduler bookkeeping", not sched_cited,
              json.dumps(ans3))
        rc, _ = run_json(w, "standing", "rm", st["id"])
        check("ask-filter standing task removed again", rc == 0)

        # Mutex contradiction declared in memd.toml: newer wins, receipt kept.
        rc, rev = run_json(w, "revise", "--fact", "writable(stagingDb)")
        check("revise retracts the contradicted belief",
              rc == 0 and [r["memory_id"] for r in rev["retracted"]] == [mid],
              json.dumps(rev))

        rc, out = run(w, "why", mid)
        check("why surfaces the retract reason",
              rc == 0 and "superseded by newer user-taught belief" in out,
              out)

        rc, bel = run_json(w, "beliefs")
        check("beliefs lists only the winner",
              rc == 0 and [b["utterance"] for b in bel["beliefs"]]
              == ["writable(stagingDb)"], json.dumps(bel))

        # Source-ranked revision: a tool observation cannot overwrite what
        # the user taught, even though it is newer...
        rc, sr = run_json(w, "revise", "--fact", "readOnly(stagingDb)",
                          "--source", "tool-observed")
        check("source rank: tool observation refused against user-taught",
              rc == 0 and not sr["retracted"] and len(sr["outranked"]) == 1
              and "user-taught beats tool-observed"
              in sr["outranked"][0]["reason"], json.dumps(sr))
        rc, bel = run_json(w, "beliefs")
        check("source rank: the user-taught belief still stands",
              [b["utterance"] for b in bel["beliefs"]]
              == ["writable(stagingDb)"], json.dumps(bel))
        # ...but a user correction sweeps a tool observation aside.
        rc, _ = run_json(w, "teach", "--fact", "online(api1)",
                         "--source", "tool-observed")
        rc, sr2 = run_json(w, "revise", "--fact", "offline(api1)")
        check("source rank: user correction overrides tool observation",
              rc == 0 and len(sr2["retracted"]) == 1
              and "higher-trust" in sr2["retracted"][0]["reason"],
              json.dumps(sr2))

        # T2.4 clarification flow: a SAME-RANK contradiction with --clarify
        # becomes a durable pending question instead of a silent resolution.
        rc, _ = run_json(w, "teach", "--fact", "online(api9)")
        rc, cl = run_json(w, "revise", "--fact", "offline(api9)",
                          "--clarify")
        check("clarify: same-rank contradiction raises a question (rc 4)",
              rc == 4 and len(cl["clarifications"]) == 1
              and "cannot both hold" in cl["clarifications"][0]["question"],
              json.dumps(cl))
        qid = cl["clarifications"][0]["clarification_id"]
        rc, bel = run_json(w, "beliefs")
        held = [b["utterance"] for b in bel["beliefs"]]
        check("clarify: nothing changes while the question pends",
              "online(api9)" in held and "offline(api9)" not in held)
        rc, pend = run_json(w, "clarify")
        check("clarify: the pending question survives process death",
              rc == 0 and [p["id"] for p in pend["pending"]] == [qid],
              json.dumps(pend))
        rc, res = run_json(w, "clarify", qid, "--adopt")
        check("clarify --adopt: the answer is an ordinary taught fact "
              "(incumbent retracts with a receipt)",
              rc == 0 and len(res["retracted"]) == 1
              and res["added"][0]["utterance"] == "offline(api9)",
              json.dumps(res))
        rc, cl2 = run_json(w, "revise", "--fact", "online(api9)",
                           "--clarify")
        qid2 = cl2["clarifications"][0]["clarification_id"]
        rc, res2 = run_json(w, "clarify", qid2, "--keep")
        check("clarify --keep: newcomer kept as evidence, receipt names "
              "the user's decision",
              rc == 0 and res2["outranked"]
              and "user kept incumbent" in res2["outranked"][0]["reason"],
              json.dumps(res2))
        rc, bel = run_json(w, "beliefs")
        held = [b["utterance"] for b in bel["beliefs"]]
        check("clarify --keep: the incumbent still stands",
              "offline(api9)" in held and "online(api9)" not in held)
        rc, pend = run_json(w, "clarify")
        check("clarify: no questions left pending",
              rc == 0 and pend["pending"] == [])

        # Mixed ranks under --clarify: when the newcomer is outranked by a
        # higher-trust incumbent, the same-rank tie is moot; no question
        # (which would hide the belief that decides), the outrank receipt
        # names the higher-trust incumbent. Two live conflicting beliefs of
        # different ranks is the state plain teach (no contradiction
        # detection) can leave behind; build it directly.
        config = memd.load_config(w)
        agent, _decls = memd.open_agent(w, config)
        mids = {}
        for fact, src in [("ownedBy(db1, alice)", "user-taught"),
                          ("ownedBy(db1, bob)", "tool-observed")]:
            p = memd.parse_fact(fact)
            resp = agent.client.remember_proposition(
                {"kind": p["kind"], "fluent": p["fluent"]}, utterance=fact)
            agent._record_index(resp["memory_id"], fact,
                                {"kind": p["kind"], "fluent": p["fluent"]},
                                source=src)
            mids[src] = resp["memory_id"]
        agent.close()
        rc, mx = run_json(w, "revise", "--fact", "ownedBy(db1, carol)",
                          "--source", "tool-observed", "--clarify")
        check("clarify: outranked newcomer never pends a question",
              rc == 0 and not mx["clarifications"]
              and len(mx["outranked"]) == 1
              and mx["outranked"][0]["kept"] == mids["user-taught"],
              json.dumps(mx))
        rc, pend = run_json(w, "clarify")
        check("clarify: mixed-rank conflict left nothing pending",
              rc == 0 and pend["pending"] == [], json.dumps(pend))

        # A batch that contradicts itself resolves in list order: the
        # later item is the newer belief and wins the same-rank tie,
        # exactly like two sequential revise calls.
        config = memd.load_config(w)
        agent, _decls = memd.open_agent(w, config)
        props = []
        for fact in ("online(api5)", "offline(api5)"):
            p = memd.parse_fact(fact)
            props.append({"kind": p["kind"], "fluent": p["fluent"],
                          "utterance": fact})
        batch = agent.revise_propositions(props)
        agent.close()
        check("self-contradicting batch: later item wins in list order",
              len(batch["added"]) == 2 and len(batch["retracted"]) == 1
              and batch["retracted"][0]["memory_id"]
              == batch["added"][0]["memory_id"], json.dumps(batch))
        rc, bel = run_json(w, "beliefs")
        held = [b["utterance"] for b in bel["beliefs"]]
        check("self-contradicting batch: only the later belief is held",
              "offline(api5)" in held and "online(api5)" not in held,
              json.dumps(held))

        # Promote a skill directly (synthesis is live-LLM), then the task
        # verb must reuse it: zero synthesis calls, real Write execution.
        config = memd.load_config(w)
        agent, _decls = memd.open_agent(w, config)
        prog = ('tool append_note : {path: String, text: String} '
                '-{Write}-> {ok: Bool};\n'
                'match exec tool append_note {path = "notes/deploys.log", '
                'text = "deploy recorded"} { Ok(r) => r.ok, Err(_) => false }\n')
        sid = agent.skills.promote("record the deploy in the notes", prog,
                                   "Bool", ["Write"], None, [],
                                   agent.tool_decls)
        agent.close()

        rc, task = run_json(w, "task", "record the deploy in the notes")
        check("task: reused the skill with zero synthesis calls",
              rc == 0 and task["skill_used"] == sid and task["ok"]
              and task["value"] is True, json.dumps(task))
        note = os.path.join(w, "notes", "deploys.log")
        with open(note) as fh:
            content = fh.read()
        check("task: real Write ran under the intent log (key prefix)",
              re.match(r"^\[[0-9a-f]{32}\] deploy recorded\n$", content),
              repr(content))

        rc, log = run_json(w, "log")
        check("log: provenance recorded the skill-reuse decision inputs",
              rc == 0 and log["provenance"]
              and log["provenance"][-1]["kind"] == "skill_reuse"
              and sid in log["provenance"][-1]["memory_ids"],
              json.dumps(log))

        rc, eps = run_json(w, "episodes")
        check("episodes: none left open", rc == 0 and eps["open"] == [],
              json.dumps(eps))

        rc, sk = run_json(w, "skills")
        check("skills: lists the promoted skill with use count",
              rc == 0 and any(s["skill_id"] == sid and s["uses"] == 1
                              for s in sk["skills"]), json.dumps(sk))
    finally:
        syn.synthesize = guard

    print("")
    if _failures:
        print("RESULT: %d check(s) FAILED: %s" % (len(_failures),
                                                  ", ".join(_failures)))
        return 1
    print("RESULT: all memd CLI scenarios PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
