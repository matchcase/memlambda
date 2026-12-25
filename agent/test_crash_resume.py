#!/usr/bin/env python3
"""Kill-test harness for crash-resumable execution (resume.py, T2.1).

No LLM calls. A driver subprocess executes a fixed, typechecker-verified
two-write program under the intent log and SIGKILLs ITSELF at a configured
barrier point during the second write step; the parent then SIGKILLs the
daemon too (full-stack crash), restarts everything on the same substrate,
and drives ``MemLambdaAgent.resume_interrupted``. An append-only "external
world" effects file (written by the tools themselves, fsync'd per call)
provides the duplicate/loss detectors.

Safety properties asserted per scenario:

  * an acknowledged external write is NEVER re-issued blindly: for
    idempotency-declaring tools a re-issue carries the SAME key (the
    external world dedups to one effective write); for non-idempotent
    tools an in-doubt step fails the resume with a receipt naming it,
    leaving the single original write untouched;
  * a step killed BEFORE its external call leaves zero external effects
    and is safe to (re-)issue on resume;
  * a step killed AFTER its durable outcome commit is reproduced from the
    verified journal without touching the external world at all;
  * completed steps before the kill point are skipped on resume (their
    one external write stays exactly one).

Kill points (ledger test hooks): after_intent (intent durable, call not
made) / after_effect (call made, outcome not recorded) / after_outcome
(outcome durable, step not closed).

Python 3.9, stdlib only. Exits 0 only if every scenario passes.
"""
import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import resume as rz  # noqa: E402
from agent import MemLambdaAgent  # noqa: E402
from executor import run_real  # noqa: E402

TASK = "notify the team and charge the deploy fee"
PROG = (
    "tool get_config : Unit -{Read}-> {n: Int};\n"
    "tool send_alert : {msg: String} -{Write}-> {status: String};\n"
    "tool charge : {amount: Int} -{Write}-> {receipt: String};\n"
    "let cfg = match exec tool get_config () "
    "{ Ok(r) => r.n, Err(_) => 0 - 1 } in\n"
    "let alert = match exec tool send_alert {msg = \"deploy started\"} "
    "{ Ok(r) => r.status, Err(e) => e } in\n"
    "match exec tool charge {amount = 42} "
    "{ Ok(r) => r.receipt, Err(e) => e }\n"
)
FINAL_VALUE = "r-42"
KILL_STEP = 2  # the `charge` call: step 1 (send_alert) completes first


def make_tools(effects_path):
    """Real tools whose only side effect is one fsync'd JSONL line per
    invocation; the observable 'external world' the detectors read."""
    def record(tool, key):
        with open(effects_path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"tool": tool, "key": key}) + "\n")
            fh.flush()
            os.fsync(fh.fileno())

    def get_config(_arg, idempotency_key=None):
        return {"n": 7}

    def send_alert(_arg, idempotency_key=None):
        record("send_alert", idempotency_key)
        return {"status": "sent"}

    def charge(_arg, idempotency_key=None):
        record("charge", idempotency_key)
        return {"receipt": FINAL_VALUE}

    return {"get_config": get_config, "send_alert": send_alert,
            "charge": charge}


def effects(effects_path):
    """Parse the external world: per-tool raw lines and effective (key-
    deduplicated) write counts."""
    raw = {}
    effective = {}
    try:
        with open(effects_path, "r", encoding="utf-8") as fh:
            for line in fh:
                rec = json.loads(line)
                tool = rec["tool"]
                raw.setdefault(tool, []).append(rec)
                dedup = effective.setdefault(tool, set())
                # A None key never dedups: each call is its own effect.
                dedup.add(rec["key"] if rec["key"] is not None
                          else ("raw", len(raw[tool])))
    except OSError:
        pass
    return raw, {t: len(ks) for t, ks in effective.items()}


# ----------------------------------------------------------------------
# Driver: run the program under the ledger, killing self at the hook
# ----------------------------------------------------------------------

def driver(workdir, kill_at, idem):
    sub = os.path.join(workdir, "substrate")
    agent = MemLambdaAgent(sub)
    with open(os.path.join(workdir, "daemon.pid"), "w") as fh:
        fh.write(str(agent._proc.pid))

    eid = agent.client.begin_episode("task: %s" % TASK)["episode_id"]
    write_tools = {"send_alert": idem, "charge": idem}
    journal = rz.Journal.load(agent.journal_dir, eid)
    ledger = rz.StepLedger(agent.socket_path, eid, journal, write_tools)

    if kill_at != "none":
        def boom(step):
            if step == KILL_STEP:
                os.kill(os.getpid(), signal.SIGKILL)
        ledger.test_hooks[kill_at] = boom

    tools = make_tools(os.path.join(workdir, "effects.jsonl"))
    ledger.checkpoint_program(TASK, PROG)
    res = run_real(PROG, ledger.wrap_tools(tools))
    # Only the no-kill baseline reaches this point.
    agent.client.end_episode(eid, outcome_kind="Success" if res.ok
                             else "Failure", reason="driver finished")
    ledger.close()
    agent.close()
    print(json.dumps({"ok": res.ok, "value": res.value, "error": res.error}))
    return 0 if res.ok else 1


# ----------------------------------------------------------------------
# Parent: scenario matrix
# ----------------------------------------------------------------------

_failures = []
_workdirs = []  # default-mode scenario dirs; removed at exit unless a check failed


def check(name, cond, detail=""):
    if cond:
        print("PASS: %s" % name)
    else:
        print("FAIL: %s%s" % (name, ("  -- " + detail) if detail else ""))
        _failures.append(name)


def kill_daemon(workdir):
    """SIGKILL the driver's daemon (full-stack crash) and clear the stale
    socket node so the resume phase can bind the same path."""
    pid_path = os.path.join(workdir, "daemon.pid")
    try:
        with open(pid_path) as fh:
            pid = int(fh.read().strip())
    except (OSError, ValueError):
        return
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    # Not our child: poll /proc until it is gone (or give up loudly;
    # a daemon that survives SIGKILL here would poison the next phase).
    for _ in range(100):
        if not os.path.exists("/proc/%d" % pid):
            break
        time.sleep(0.05)
    else:
        print("WARNING: daemon pid %d still alive 5s after SIGKILL" % pid)
    sock = os.path.join(workdir, "substrate") + ".sock"
    try:
        os.unlink(sock)
    except OSError:
        pass


def run_scenario(kill_at, idem):
    """Run driver (killed at kill_at) then resume; return everything the
    assertions need."""
    workdir = tempfile.mkdtemp(prefix="crash-resume-")
    effects_path = os.path.join(workdir, "effects.jsonl")
    proc = subprocess.run(
        [sys.executable, os.path.abspath(__file__), "--driver", workdir,
         "--kill", kill_at, "--idem", idem],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180)
    kill_daemon(workdir)

    reports = None
    open_after = None
    if kill_at != "none":
        sub = os.path.join(workdir, "substrate")
        agent = MemLambdaAgent(sub)
        try:
            reports = agent.resume_interrupted(
                make_tools(effects_path),
                write_tools={"send_alert": idem, "charge": idem})
            open_after = agent.client.list_episodes()
        finally:
            agent.close()
    raw, effective = effects(effects_path)
    return {"proc": proc, "reports": reports, "open_after": open_after,
            "raw": raw, "effective": effective, "workdir": workdir}


def scenario_baseline():
    s = run_scenario("none", "key")
    _workdirs.append(s["workdir"])
    out = s["proc"].stdout.decode("utf-8", "replace").strip().splitlines()
    final = json.loads(out[-1]) if out else {}
    check("baseline: driver completes with the program value",
          s["proc"].returncode == 0 and final.get("value") == FINAL_VALUE,
          "rc=%s out=%r" % (s["proc"].returncode, out[-3:]))
    check("baseline: exactly one effective write per tool",
          s["effective"] == {"send_alert": 1, "charge": 1},
          "effective=%r" % s["effective"])


# The kill matrix and its exactly-once expectations (the paper's C2
# table): kill point x idempotency declaration -> resume action, raw
# charge-call count, effective (key-deduplicated) charge count.
MATRIX = [
    # Intent durable, call never made: safe to issue either way, but only
    # a key-declaring tool may do it silently; "none" must refuse with a
    # receipt (the barrier cannot prove the negative to the resumer).
    ("after_intent", "key",
     {"action": "completed", "charge_raw": 1, "charge_eff": 1,
      "reason": None}),
    ("after_intent", "none",
     {"action": "failed", "charge_raw": 0, "charge_eff": 0,
      "reason": "write step 2"}),
    # Call made, outcome unrecorded: the in-doubt case the design is for.
    ("after_effect", "key",
     {"action": "completed", "charge_raw": 2, "charge_eff": 1,
      "reason": None}),
    ("after_effect", "none",
     {"action": "failed", "charge_raw": 1, "charge_eff": 1,
      "reason": "write step 2"}),
    # Outcome durable, step unclosed: reproduced from the verified journal,
    # zero new external effects, even without idempotency support.
    ("after_outcome", "key",
     {"action": "completed", "charge_raw": 1, "charge_eff": 1,
      "reason": None}),
    ("after_outcome", "none",
     {"action": "completed", "charge_raw": 1, "charge_eff": 1,
      "reason": None}),
]


def trial(kill_at, idem, exp):
    """One silent kill-matrix trial. Returns [] iff every expectation held,
    else the list of deviations (for the --trials aggregate mode)."""
    s = run_scenario(kill_at, idem)
    problems = []
    if s["proc"].returncode != -signal.SIGKILL:
        problems.append("driver rc=%s" % s["proc"].returncode)
    reports = s["reports"] or []
    if len(reports) != 1:
        problems.append("%d resume reports" % len(reports))
    else:
        rep = reports[0]
        if rep["action"] != exp["action"]:
            problems.append("action=%s" % rep["action"])
        if exp["action"] == "completed" and (
                rep["exec_result"] is None
                or rep["exec_result"].value != FINAL_VALUE):
            problems.append("bad resumed value")
        if exp["reason"] and exp["reason"] not in (rep["reason"] or ""):
            problems.append("receipt lacks %r" % exp["reason"])
    if s["effective"].get("send_alert") != 1 \
            or len(s["raw"].get("send_alert", [])) != 1:
        problems.append("first write not exactly-once")
    if len(s["raw"].get("charge", [])) != exp["charge_raw"]:
        problems.append("charge_raw=%d" % len(s["raw"].get("charge", [])))
    if s["effective"].get("charge", 0) != exp["charge_eff"]:
        problems.append("charge_eff=%d" % s["effective"].get("charge", 0))
    if s["open_after"] != []:
        problems.append("episodes left open")
    if not problems:
        shutil.rmtree(s["workdir"], ignore_errors=True)
    return problems


def trials_mode(n):
    """Run the whole kill matrix n times per cell and print the aggregate
    exactly-once table (the paper's C2 evidence). Exit 0 only if every
    trial of every cell held."""
    print("crash-resume kill matrix: %d trials per cell, %d cells"
          % (n, len(MATRIX)))
    t0 = time.time()
    total_bad = 0
    for kill_at, idem, exp in MATRIX:
        held = 0
        deviations = []
        for t in range(n):
            problems = trial(kill_at, idem, exp)
            if problems:
                deviations.append("trial %d: %s" % (t, "; ".join(problems)))
            else:
                held += 1
        total_bad += len(deviations)
        print("  kill@%-13s idem=%-4s  %4d/%d held   "
              "(expect: %s, charge raw=%d effective=%d)"
              % (kill_at, idem, held, n, exp["action"],
                 exp["charge_raw"], exp["charge_eff"]))
        for d in deviations[:5]:
            print("      DEVIATION %s" % d)
    print("total: %d/%d trials held (%.0fs)"
          % (len(MATRIX) * n - total_bad, len(MATRIX) * n,
             time.time() - t0))
    if total_bad:
        print("RESULT: %d trial(s) DEVIATED from the exactly-once table"
              % total_bad)
        return 1
    print("RESULT: every trial matched the exactly-once table")
    return 0


def scenario(kill_at, idem, expect_action, expect_charge_raw,
             expect_charge_effective, expect_reason_frag=None):
    name = "kill@%s idem=%s" % (kill_at, idem)
    s = run_scenario(kill_at, idem)
    _workdirs.append(s["workdir"])
    check("%s: driver died by SIGKILL" % name,
          s["proc"].returncode == -signal.SIGKILL,
          "rc=%s out=%r" % (s["proc"].returncode,
                            s["proc"].stdout.decode("utf-8", "replace")[-300:]))
    reports = s["reports"] or []
    check("%s: resume produced exactly one report" % name,
          len(reports) == 1, "reports=%r" % reports)
    if len(reports) != 1:
        return
    rep = reports[0]
    check("%s: action=%s" % (name, expect_action),
          rep["action"] == expect_action,
          "action=%r reason=%r" % (rep["action"], rep["reason"]))
    if expect_action == "completed":
        check("%s: resumed run returns the program value" % name,
              rep["exec_result"] is not None
              and rep["exec_result"].value == FINAL_VALUE,
              "exec_result=%r" % (rep["exec_result"],))
    if expect_reason_frag is not None:
        check("%s: receipt names the in-doubt step" % name,
              expect_reason_frag in (rep["reason"] or ""),
              "reason=%r" % rep["reason"])
    check("%s: the completed first write stays exactly once" % name,
          s["effective"].get("send_alert") == 1
          and len(s["raw"].get("send_alert", [])) == 1,
          "raw=%r" % s["raw"])
    check("%s: charge raw=%d effective=%d" % (name, expect_charge_raw,
                                              expect_charge_effective),
          len(s["raw"].get("charge", [])) == expect_charge_raw
          and s["effective"].get("charge", 0) == expect_charge_effective,
          "raw=%r effective=%r" % (s["raw"], s["effective"]))
    check("%s: no episode left open after resume" % name,
          s["open_after"] == [], "open=%r" % s["open_after"])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--driver", metavar="WORKDIR")
    parser.add_argument("--kill", default="none",
                        choices=["none", "after_intent", "after_effect",
                                 "after_outcome"])
    parser.add_argument("--idem", default="key", choices=["key", "none"])
    parser.add_argument("--trials", type=int, default=1,
                        help="run the matrix N times per cell and print "
                             "the aggregate exactly-once table (paper C2)")
    args = parser.parse_args()
    if args.driver:
        return driver(args.driver, args.kill, args.idem)
    if args.trials > 1:
        return trials_mode(args.trials)

    scenario_baseline()
    for kill_at, idem, exp in MATRIX:
        scenario(kill_at, idem, exp["action"],
                 expect_charge_raw=exp["charge_raw"],
                 expect_charge_effective=exp["charge_eff"],
                 expect_reason_frag=exp["reason"])

    print("")
    if _failures:
        print("RESULT: %d check(s) FAILED: %s"
              % (len(_failures), ", ".join(_failures)))
        print("workdirs kept for inspection: %s" % ", ".join(_workdirs))
        return 1
    for wd in _workdirs:
        shutil.rmtree(wd, ignore_errors=True)
    print("RESULT: all crash-resume kill scenarios PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
