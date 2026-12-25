#!/usr/bin/env python3
"""Supervisor + standing tasks (AGENT.md A3/A5/A6), LLM-free.

Scenario, driven through memd.main() in-process:

  1. A workspace with two promoted skills and one orphaned episode (a
     "crashed" process left it open).
  2. `standing add` twice: a healthy Write task and a task whose tool
     violates its return refinement (Pattern) on every run. Standing tasks
     are BELIEFS; durable, receipted.
  3. `memd run --accel 600` (accelerated supervisor clock; daemon time
     stays real): recovers the orphan first, then runs both tasks when
     due. The healthy task reuses its skill every time (zero synthesis).
     The failing one fails twice (demoting its skill), then the synthesis
     fallback hits the no-LLM guard; third consecutive failure trips the
     pause policy (pause_after = 3 in memd.toml) and commits a durable
     standingPaused receipt. Nothing is silently dropped.
  4. Fresh invocations rebuild the table from memory: list / resume the
     paused task (retract with receipt) / rm.
  5. `doctor` warns about a stale supervisor lease (dead pid).

Python 3.9, stdlib only. Exits 0 only if every check passes.
"""
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from contextlib import redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import memd  # noqa: E402
import supervisor as sup  # noqa: E402
import synthesizer as syn  # noqa: E402

NOTE_TASK = "record the heartbeat in the notes"
NOTE_PROG = (
    'tool append_note : {path: String, text: String} -{Write}-> '
    '{ok: Bool};\n'
    'match exec tool append_note {path = "notes/heartbeat.log", '
    'text = "heartbeat recorded"} { Ok(r) => r.ok, Err(_) => false }\n'
)
# A task whose failure is a real execution failure (boundary refinement
# violation), so the skill demotes and the failure streak accumulates.
PROBE_TASK = "probe the ops mailbox address"
PROBE_PROG = (
    "tool failing_probe : Unit -{Read}-> {email: String<pat=Email>};\n"
    "match exec tool failing_probe () { Ok(r) => r.email, Err(e) => e }\n"
)

TOML = '''\
[limits]
repair_rounds = 4
repair_tokens = 20000
pause_after = 3

[memory]
mutex = ["readOnly writable"]
functional = []

[tool.append_note]
entrypoint = "memd_tools:append_note"
type = "{path: String, text: String} -{Write}-> {ok: Bool}"
idempotency = "key"

[tool.failing_probe]
entrypoint = "test_standing:failing_probe"
type = "Unit -{Read}-> {email: String<pat=Email>}"
idempotency = "none"
'''


def failing_probe(arg):
    return {"email": "not-an-email"}  # violates String<pat=Email>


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
        raise RuntimeError("llm driver unavailable (test guard, task=%r)"
                           % task)
    syn.synthesize = no_llm
    try:
        check("parse_every units",
              sup.parse_every("90") == 90 and sup.parse_every("5m") == 300
              and sup.parse_every("2h") == 7200)
        try:
            sup.parse_every("0")
            zero_ok = False
        except ValueError:
            zero_ok = True
        check("parse_every rejects a zero interval", zero_ok)

        w = os.path.join(tempfile.mkdtemp(prefix="memd-standing-"), "ws")
        os.makedirs(w)
        with open(os.path.join(w, "memd.toml"), "w", encoding="utf-8") as fh:
            fh.write(TOML)

        # Promote both skills and leave one episode open ("crash").
        config = memd.load_config(w)
        agent, _decls = memd.open_agent(w, config)
        sid_note = agent.skills.promote(NOTE_TASK, NOTE_PROG, "Bool",
                                        ["Write"], None, [],
                                        agent.tool_decls)
        agent.skills.promote(PROBE_TASK, PROBE_PROG, "String", ["Read"],
                             None, [], agent.tool_decls)
        orphan = agent.client.begin_episode("task: orphaned by a crash")
        agent.close()  # daemon dies with the episode still open

        rc, added = run_json(w, "standing", "add", NOTE_TASK,
                             "--every", "5m")
        note_id = added.get("id")
        check("standing add commits a durable task",
              rc == 0 and note_id and added["every_s"] == 300,
              json.dumps(added))
        rc, dup = run_json(w, "standing", "add", NOTE_TASK, "--every", "5m")
        check("standing add refuses a duplicate", rc == 1 and dup["error"],
              json.dumps(dup))
        rc, added = run_json(w, "standing", "add", PROBE_TASK,
                             "--every", "5m")
        probe_id = added.get("id")
        check("second standing task added", rc == 0 and probe_id)

        # Standing tasks are beliefs: visible, receipted.
        rc, bel = run_json(w, "beliefs")
        check("standing task is a listed belief",
              any("standing task: %s" % NOTE_TASK in (b["utterance"] or "")
                  for b in bel["beliefs"]), json.dumps(bel))

        # The supervisor, accelerated 600x for ~15s of real time.
        rc, rep = run_json(w, "run", "--accel", "600", "--for", "9000",
                           "--poll", "2")
        check("run exits cleanly", rc == 0, json.dumps(rep)[:400])
        check("run recovered the orphaned episode first",
              [r["episode_id"] for r in rep["resumed"]]
              == [orphan["episode_id"]]
              and rep["resumed"][0]["action"] == "closed_unstarted",
              json.dumps(rep["resumed"]))

        note_evs = [e for e in rep["events"] if e["id"] == note_id]
        probe_evs = [e for e in rep["events"] if e["id"] == probe_id]
        check("healthy task ran repeatedly on schedule",
              len(note_evs) >= 2 and all(e["ok"] for e in note_evs),
              "%d events" % len(note_evs))
        check("healthy task reused its skill every run (zero synthesis)",
              all(e["skill_used"] == sid_note for e in note_evs),
              json.dumps([e["skill_used"] for e in note_evs]))
        check("failing task ran exactly 3 times then stopped",
              len(probe_evs) == 3
              and not any(e["ok"] for e in probe_evs),
              json.dumps(probe_evs))
        check("first failures are the refinement violation",
              "Pattern violation" in probe_evs[0]["reason"],
              probe_evs[0]["reason"])
        check("final failure is the guarded synthesis fallback "
              "(skill was demoted after 2 failures)",
              "run raised" in probe_evs[2]["reason"]
              and "llm driver unavailable" in probe_evs[2]["reason"],
              probe_evs[2]["reason"])
        check("pause policy tripped on the 3rd consecutive failure",
              probe_evs[2]["paused"] is not None
              and "3 consecutive failures" in probe_evs[2]["paused"],
              json.dumps(probe_evs[2]))

        # Real external effects: one line per successful run, distinct
        # idempotency keys (each run is its own episode).
        with open(os.path.join(w, "notes", "heartbeat.log"),
                  encoding="utf-8") as fh:
            lines = fh.read().splitlines()
        keys = [re.match(r"^\[([0-9a-f]{32})\] heartbeat recorded$", ln)
                for ln in lines]
        check("one note line per successful run, all under the intent log",
              len(lines) == len(note_evs) and all(keys)
              and len({m.group(1) for m in keys}) == len(lines),
              repr(lines[:3]))

        # Durability: a FRESH process rebuilds the whole table from memory.
        rc, ls = run_json(w, "standing", "list")
        rows = {r["id"]: r for r in ls["standing"]}
        check("fresh process rebuilds the standing table",
              rc == 0 and set(rows) == {note_id, probe_id}
              and rows[note_id]["task"] == NOTE_TASK
              and rows[note_id]["runs"] >= 2, json.dumps(ls))
        check("pause state is durable with its reason",
              rows[probe_id]["paused"] is not None
              and "consecutive failures"
              in rows[probe_id]["paused"]["reason"], json.dumps(ls))
        check("skill demotion from the run is durable",
              any(s["skill_id"] != sid_note and s["demoted"]
                  for s in run_json(w, "skills")[1]["skills"]))
        rc, eps = run_json(w, "episodes")
        check("no episodes left open", rc == 0 and eps["open"] == [])

        # The accelerated frame left absolute dues far ahead of wall
        # time; a real-time supervisor heals them on start instead of
        # silently deferring the every-5m schedule for hours.
        check("accelerated run left a far-future due (the hazard)",
              rows[note_id]["due"] is not None
              and rows[note_id]["due"] > time.time() + 600,
              repr(rows[note_id]["due"]))
        rc, rep2 = run_json(w, "run", "--ticks", "1")
        check("real-time run after an accelerated one exits cleanly",
              rc == 0, json.dumps(rep2)[:200])
        rc, ls = run_json(w, "standing", "list")
        rows = {r["id"]: r for r in ls["standing"]}
        check("start healed the due to within one interval",
              rows[note_id]["due"] is not None
              and rows[note_id]["due"] <= time.time() + 300 + 5,
              repr(rows[note_id]["due"]))

        # Lift the pause: the receipt survives retraction.
        paused_mid = rows[probe_id]["paused"]["memory_id"]
        rc, res = run_json(w, "standing", "resume", probe_id)
        check("standing resume lifts the pause",
              rc == 0 and res["resumed"] == probe_id, json.dumps(res))
        rc, ls = run_json(w, "standing", "list")
        check("task is active again",
              all(r["paused"] is None for r in ls["standing"]))
        rc, out = run(w, "why", paused_mid)
        check("why preserves both the pause reason and the lift",
              "resumed by user" in out, out)

        rc, res = run_json(w, "standing", "rm", note_id)
        check("standing rm retracts the task", rc == 0
              and res["removed"] == note_id)
        rc, ls = run_json(w, "standing", "list")
        check("removed task is gone from the table",
              [r["id"] for r in ls["standing"]] == [probe_id])

        # A dead supervisor's lease: doctor warns, workspace stays usable.
        dead = subprocess.Popen(["true"])
        dead.wait()
        lease = os.path.join(w, ".memd", "substrate.lease")
        with open(lease, "w", encoding="utf-8") as fh:
            json.dump({"pid": dead.pid, "ts": time.time(), "tick": 7}, fh)
        rc, doc = run_json(w, "doctor")
        check("doctor flags a stale supervisor lease",
              any("stale supervisor lease" in wn for wn in doc["warnings"]),
              json.dumps(doc["warnings"]))
        check("doctor is otherwise healthy", doc["healthy"],
              json.dumps(doc["checks"]))

        # The lease is enforced, not just reported: a live pid with a
        # fresh heartbeat refuses a second supervisor outright...
        with open(lease, "w", encoding="utf-8") as fh:
            json.dump({"pid": os.getpid(), "ts": time.time(), "tick": 1},
                      fh)
        rc, res = run_json(w, "run", "--ticks", "1")
        check("run refuses a workspace under a live lease",
              rc == 1 and res.get("error") == "lease-held",
              json.dumps(res))
        # ...while a live pid whose heartbeat stopped long ago is stale:
        # pids get recycled, so the heartbeat age is what proves life.
        with open(lease, "w", encoding="utf-8") as fh:
            json.dump({"pid": os.getpid(), "ts": time.time() - 3600,
                       "tick": 1}, fh)
        rc, doc = run_json(w, "doctor")
        check("doctor treats a dead heartbeat as stale despite a live pid",
              any("stale supervisor lease" in wn for wn in doc["warnings"]),
              json.dumps(doc["warnings"]))
        os.unlink(lease)
    finally:
        syn.synthesize = guard

    print("")
    if _failures:
        print("RESULT: %d check(s) FAILED: %s" % (len(_failures),
                                                  ", ".join(_failures)))
        return 1
    print("RESULT: all supervisor / standing-task scenarios PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
