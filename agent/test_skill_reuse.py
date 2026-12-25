#!/usr/bin/env python3
"""Runnable test for procedural memory (skills.py + agent integration, T1.1).

No LLM calls: ``synthesizer.synthesize`` is replaced by a guard that fails
the test if the reuse path ever falls through to it unexpectedly, and by a
canned-program stub where fallback is the point. Three isolated scenarios:

  A. reuse + justified invalidation; a promoted skill handles the same
     task with ZERO synthesis calls (executing for real over the
     --serve-tools bridge, hence under the crash-resume intent log);
     a paraphrased task reuses it semantically; it survives agent death;
     retracting a fact it was synthesized from refuses reuse with that
     retraction's reason as the receipt, falls back to synthesis, and the
     fresh success promotes a new skill.
  B. demotion: consecutive real execution failures (a Pattern refinement
     violation at the tool boundary, not a caught Err arm) retract the
     skill, and the daemon's ``why`` preserves the demotion reason verbatim.
  C. prelude drift: changed tool declarations refuse reuse as their own
     error class, before any synthesis.

Python 3.9, stdlib only. Exits 0 only if every check passes.
"""
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import synthesizer as syn  # noqa: E402
from agent import MemLambdaAgent  # noqa: E402

TASK = "notify the team about the deploy"
PROG = (
    "tool send_alert : {msg: String} -{Write}-> {status: String};\n"
    "match exec tool send_alert {msg = \"deploy started\"} "
    "{ Ok(r) => r.status, Err(e) => e }\n"
)
FALLBACK_PROG = (
    "tool send_alert : {msg: String} -{Write}-> {status: String};\n"
    "match exec tool send_alert {msg = \"deploy done\"} "
    "{ Ok(r) => r.status, Err(e) => e }\n"
)
# A skill whose failure is a real execution failure (boundary refinement
# violation), not a program-visible Err arm: demotion accounting keys on
# ExecResult.ok, and a caught Err arm is a SUCCESSFUL run.
EMAIL_PROG = (
    "tool fetch_email : Unit -{Read}-> {email: String<pat=Email>};\n"
    "match exec tool fetch_email () { Ok(r) => r.email, Err(e) => e }\n"
)
EMAIL_TASK = "look up the on-call engineer's email"

_failures = []


def check(name, cond, detail=""):
    if cond:
        print("PASS: %s" % name)
    else:
        print("FAIL: %s%s" % (name, ("  -- " + detail) if detail else ""))
        _failures.append(name)


def no_llm_guard(task, tool_decls, context=""):
    raise AssertionError("synthesize() was called; the reuse path leaked "
                         "an LLM call (task=%r)" % task)


def canned_synth(program):
    def fake(task, tool_decls, context=""):
        return syn.SynthesisResult(program, True, [],
                                   inferred_type="String",
                                   effects=["Write"])
    return fake


def make_tools(calls):
    def send_alert(arg, idempotency_key=None):
        calls.append(arg["msg"])
        return {"status": "sent:%s" % arg["msg"]}
    return {"send_alert": send_alert}


def teach_fact(agent, utterance):
    """LLM-free stand-in for teach(): commit one proposition directly."""
    prop = {"kind": "holds",
            "fluent": {"predicate": "deployFee",
                       "args": [{"kind": "id", "value": "team"}]}}
    resp = agent.client.remember_proposition(prop, utterance=utterance)
    agent._record_index(resp["memory_id"], utterance, prop)
    return resp["memory_id"]


def fresh_agent(prefix):
    work = tempfile.mkdtemp(prefix=prefix)
    return MemLambdaAgent(os.path.join(work, "substrate"))


def scenario_reuse_and_invalidation():
    calls = []
    tools = make_tools(calls)
    wt = {"send_alert": "key"}
    real_synthesize = syn.synthesize
    syn.synthesize = no_llm_guard
    try:
        agent = fresh_agent("skill-reuse-")
        fact = teach_fact(agent, "the deploy fee is charged to the team")
        sid = agent.skills.promote(TASK, PROG, "String", ["Write"], None,
                                   [fact], agent.tool_decls)

        # (1) Same task: reuse, zero synthesis, real execution.
        r = agent.handle_task(TASK, tools=tools, write_tools=wt)
        check("reuse: skill handled the task", r.skill_used == sid,
              "skill_used=%r rejected=%r" % (r.skill_used, r.skill_rejected))
        check("reuse: executed for real, once",
              r.ok and r.value == "sent:deploy started" and len(calls) == 1,
              "ok=%r value=%r calls=%r" % (r.ok, r.value, calls))
        check("reuse: no synthesis attempts recorded", r.attempts == [],
              "attempts=%r" % r.attempts)

        # (2) Paraphrase: semantic nomination, same skill. (The lexical
        # embedder scores this ~0.69 vs 0.55 threshold; a looser rewording
        # like "tell the team the deploy is happening" scores ~0.44 and
        # deliberately falls back to synthesis; unsure means fresh.)
        r2 = agent.handle_task("notify the whole team about the deploy",
                               tools=tools, write_tools=wt)
        check("paraphrase: same skill nominated and reused",
              r2.skill_used == sid and r2.ok,
              "skill_used=%r rejected=%r" % (r2.skill_used, r2.skill_rejected))

        # (3) Persistence: the skill survives agent death.
        agent.close()
        agent = MemLambdaAgent(agent.substrate_dir)
        r3 = agent.handle_task(TASK, tools=tools, write_tools=wt)
        check("restart: skill reused after agent death",
              r3.skill_used == sid and r3.ok,
              "skill_used=%r rejected=%r" % (r3.skill_used, r3.skill_rejected))

        # (4) Justified invalidation: retract the supporting fact.
        agent.client.retract(fact, reason="the deploy fee moved to ops")
        syn.synthesize = canned_synth(FALLBACK_PROG)
        r4 = agent.handle_task(TASK, tools=tools, write_tools=wt)
        rej = r4.skill_rejected or {}
        check("invalidation: reuse refused after supporting retract",
              r4.skill_used is None
              and rej.get("kind") == "support_retracted",
              "rejected=%r" % (r4.skill_rejected,))
        check("invalidation: receipt carries the retract reason",
              "the deploy fee moved to ops" in (rej.get("reason") or ""),
              "reason=%r" % rej.get("reason"))
        check("invalidation: fell back to synthesis and succeeded",
              r4.ok and r4.value == "sent:deploy done",
              "ok=%r value=%r" % (r4.ok, r4.value))
        check("promotion: fresh success minted a new skill",
              r4.promoted_skill_id is not None
              and r4.promoted_skill_id != sid,
              "promoted=%r" % r4.promoted_skill_id)
        agent.close()
    finally:
        syn.synthesize = real_synthesize


def scenario_demotion():
    def broken_fetch(_arg, idempotency_key=None):
        return {"email": "not-an-email"}  # violates String<pat=Email>

    tools = {"fetch_email": broken_fetch}
    real_synthesize = syn.synthesize
    syn.synthesize = canned_synth(FALLBACK_PROG)
    try:
        agent = fresh_agent("skill-demote-")
        sid = agent.skills.promote(EMAIL_TASK, EMAIL_PROG, "String",
                                   ["Read"], None, [], agent.tool_decls)
        # Failures 1 and 2: the skill nominates + validates, but execution
        # fails at the tool boundary (refinement violation).
        r1 = agent.handle_task(EMAIL_TASK, tools=tools, auto_promote=False)
        r2 = agent.handle_task(EMAIL_TASK, tools=tools, auto_promote=False)
        check("demotion: both failing runs went through the skill",
              r1.skill_used == sid and r2.skill_used == sid
              and not r1.ok and not r2.ok,
              "r1=(%r,%r) r2=(%r,%r)" % (r1.skill_used, r1.ok,
                                         r2.skill_used, r2.ok))
        check("demotion: failure is a boundary refinement violation",
              "Pattern violation" in (r1.exec_result.error or ""),
              "error=%r" % (r1.exec_result and r1.exec_result.error,))
        # Third run: demotion IS retraction, and retract drops the recall
        # binding; the dead skill no longer even nominates, so the task
        # falls straight through to fresh synthesis. The receipt lives in
        # why(skill_id), checked below.
        r3 = agent.handle_task(EMAIL_TASK, tools=tools, auto_promote=False)
        check("demotion: third run bypasses the demoted skill entirely",
              r3.skill_used is None and r3.skill_rejected is None,
              "rejected=%r skill_used=%r" % (r3.skill_rejected, r3.skill_used))
        check("demotion: journal keeps the failure streak",
              agent.skills.skills[sid].get("failures") == 2,
              "entry=%r" % agent.skills.skills.get(sid))
        why = agent.client.why(sid)
        check("demotion: why(skill) preserves the demotion reason",
              "consecutive execution failures"
              in (why.get("root", {}).get("retract_reason") or ""),
              "why.root=%r" % (why.get("root"),))
        agent.close()
    finally:
        syn.synthesize = real_synthesize


def scenario_prelude_drift():
    calls = []
    tools = make_tools(calls)
    wt = {"send_alert": "key"}
    real_synthesize = syn.synthesize
    syn.synthesize = no_llm_guard
    try:
        agent = fresh_agent("skill-drift-")
        sid = agent.skills.promote(TASK, PROG, "String", ["Write"], None,
                                   [], agent.tool_decls)
        r = agent.handle_task(TASK, tools=tools, write_tools=wt)
        check("drift: baseline reuse works before the prelude moves",
              r.skill_used == sid and r.ok, "r=%r" % r)
        # The world changes: the agent's tool declarations gain a field.
        agent.tool_decls = ("tool send_alert : {msg: String, chan: String} "
                            "-{Write}-> {status: String};")
        syn.synthesize = canned_synth(FALLBACK_PROG)
        r2 = agent.handle_task(TASK, tools=tools, write_tools=wt,
                               auto_promote=False)
        rej = r2.skill_rejected or {}
        check("drift: reuse refused as prelude_drift, before synthesis",
              r2.skill_used is None and rej.get("kind") == "prelude_drift",
              "rejected=%r skill_used=%r" % (r2.skill_rejected, r2.skill_used))
        agent.close()
    finally:
        syn.synthesize = real_synthesize


def main():
    scenario_reuse_and_invalidation()
    scenario_demotion()
    scenario_prelude_drift()
    print("")
    if _failures:
        print("RESULT: %d check(s) FAILED: %s" % (len(_failures),
                                                  ", ".join(_failures)))
        return 1
    print("RESULT: all procedural-memory scenarios PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
