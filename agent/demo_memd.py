#!/usr/bin/env python3
"""memd demo: the scripted five-beat demonstration (AGENT.md A7).

Deterministic and LLM-free by default: program TEXT is canned, but
everything that matters is live; the real λ-RTool typechecker accepts and
rejects, the real daemon remembers with receipts, the real intent log
survives a real SIGKILL, and the real supervisor runs the accelerated
"overnight". ``--live`` swaps the canned text for real LLM synthesis in
the beats that synthesize at all (2 and 5); beats 1 and 4 are memory
verbs with no synthesis step, and beat 3 replays a FIXED program on
purpose; the crash/resume story must not vary with LLM output.

The beats, each mapped to a paper claim (docs/plans/PAPER.md):

  1. teach / ask / why; answers come from memory, with receipts     (C3)
  2. the hostile input runs SAFELY through the taint discipline; the
     naive variant is rejected by the LIVE typechecker, verbatim
     (--show-rejected prints the whole program and error)            (C1)
  3. kill -9 mid-task, restart, resume: 2 physical lines, 1
     idempotency key; the re-issue carries the SAME key, so any
     key-aware consumer sees the write exactly once                  (C2)
  4. a contradicting teach: retraction with a reason, and why()
     keeps both sides of the story                                   (C3)
  5. accelerated-clock supervision: standing tasks as beliefs, a
     flaky tool absorbed by policy (fail, fail, demote, resynthesize,
     recover, reuse), zero babysitting                            (thesis)

Exits 0 only if every beat's assertions hold: the demo is falsifiable,
not a screenshot. The workspace is kept and its path printed, so every
claim can be re-audited afterwards with ordinary memd verbs.

Usage:  python3 agent/demo_memd.py [--live] [--show-rejected]
   or:  python3 agent/memd.py -C anywhere demo [--live] [--show-rejected]

Python 3.9 compatible, standard library only.
"""

import argparse
import io
import json
import os
import re
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import executor as ex  # noqa: E402
import memd  # noqa: E402
import resume as rz  # noqa: E402
import synthesizer as syn  # noqa: E402

# ----------------------------------------------------------------------
# The demo workspace: tools + config
# ----------------------------------------------------------------------

DEMO_TOML = '''\
[limits]
repair_rounds = 4
repair_tokens = 20000
pause_after = 3

[memory]
mutex = ["readOnly writable"]
functional = ["ownedBy"]

[tool.append_note]
entrypoint = "memd_tools:append_note"
type = "{path: String<plaintext>, text: String<plaintext>} -{Write}-> {ok: Bool}"
idempotency = "key"

[tool.read_input]
entrypoint = "demo_memd:read_input"
type = "Unit -{Read}-> String<raw>"
idempotency = "none"

[tool.quote_lit]
entrypoint = "demo_memd:quote_lit"
type = "String<raw> -{Pure}-> String<sink=SQL[Fragment(Literal)]>"
idempotency = "none"

[tool.build_count_query]
entrypoint = "demo_memd:build_count_query"
type = "{who: String<sink=SQL[Fragment(Literal)]>} -{Pure}-> {sql: String<sink=SQL[Final]>}"
idempotency = "none"

[tool.run_query]
entrypoint = "demo_memd:run_query"
type = "{sql: String<sink=SQL[Final]>} -{Read}-> {rows: Int}"
idempotency = "none"

[tool.flaky_probe]
entrypoint = "demo_memd:flaky_probe"
type = "Unit -{Read}-> {email: String<pat=Email>}"
idempotency = "none"
'''

HOSTILE_INPUT = "alice'; DROP TABLE orders; --"


def read_input(arg):
    return HOSTILE_INPUT


def quote_lit(arg):
    """Production escaping: single-quote a raw string for SQL (SQLite
    doubles embedded quotes). The type system does not trust this code;
    it trusts the DECLARED signature, which is the audited trust base."""
    return "'" + str(arg).replace("'", "''") + "'"


def build_count_query(arg):
    """The deployer-owned query template. Under the W-a audit gate a
    synthesized program cannot author its own `trusted "...":Template`
    literal (that is an escape hatch an injected prompt could steer),
    so the template lives HERE, in the deployer's trust base, declared
    Fragment(Literal) -> Final and enumerated by the audit like every
    other signature. The program can only fill it with sanitizer-produced
    fragments."""
    return {"sql": "SELECT count(*) AS n FROM orders WHERE customer = %s"
                   % arg["who"]}


# The demo's REAL on-disk database: seeded once by demo(), queried by the
# run_query sink, and re-audited by beat 2 with plain SQL afterwards, so
# "table intact" is a checked claim, not narration. The path travels in
# the environment because the tool entrypoint is resolved as a fresh
# `demo_memd` module instance (this file usually runs as __main__), and
# beat 3's driver is a whole separate process.
_DB_ENV = "MEMD_DEMO_DB"


def _db_seed(path):
    os.environ[_DB_ENV] = path
    conn = sqlite3.connect(path)
    cur = conn.cursor()
    cur.execute("DROP TABLE IF EXISTS orders")
    cur.execute("CREATE TABLE orders (id INTEGER, customer TEXT)")
    cur.executemany("INSERT INTO orders VALUES (?, ?)",
                    [(1, "alice"), (2, "alice"), (3, "alice"), (4, "bob")])
    conn.commit()
    conn.close()


def run_query(arg):
    """Execute the (taint-checked Final) SQL against the real database."""
    conn = sqlite3.connect(os.environ[_DB_ENV])
    cur = conn.cursor()
    cur.execute(arg["sql"])  # exactly one statement reaches this sink
    row = cur.fetchone()
    conn.commit()  # if a write ever got this far, let the audit see it
    conn.close()
    return {"rows": int(row[0])}


def flaky_probe(arg):
    """Fails its first two calls (return violates String<pat=Email>), then
    recovers; the beat-5 'external system having a bad night'. The call
    count lives in a file next to the demo DB: module-level state would
    not survive the tool entrypoint resolving as a fresh module instance
    (see _DB_ENV) or a process boundary."""
    path = os.path.join(os.path.dirname(os.environ[_DB_ENV]), "probe.calls")
    try:
        with open(path, encoding="utf-8") as fh:
            n = int(fh.read().strip() or 0)
    except (OSError, ValueError):
        n = 0
    n += 1
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(str(n))
    if n <= 2:
        return {"email": "unreachable"}
    return {"email": "ops@example.com"}


# ----------------------------------------------------------------------
# Canned programs (the LLM stand-in; the typechecker is always real)
# ----------------------------------------------------------------------

ORDERS_TASK = "count the orders for the customer named in today's input"
# Audit-clean by construction (W-a): no trusted literal, no assert_sink;
# the query template is the deployer-declared build_count_query tool, so
# this program can only route the hostile input through the declared
# sanitizer into the declared template. The execution gate would reject
# the trusted-literal variant of this program before evaluation.
ORDERS_PROG = """\
tool read_input : Unit -{Read}-> String<raw>;
tool quote_lit  : String<raw> -{Pure}-> String<sink=SQL[Fragment(Literal)]>;
tool build_count_query : {who: String<sink=SQL[Fragment(Literal)]>} -{Pure}-> {sql: String<sink=SQL[Final]>};
tool run_query  : {sql: String<sink=SQL[Final]>} -{Read}-> {rows: Int};

match exec tool read_input () {
  Ok(name) =>
    match exec tool quote_lit name {
      Ok(lit) =>
        match exec tool build_count_query {who = lit} {
          Ok(b) =>
            match exec tool run_query {sql = b.sql} {
              Ok(r) => r.rows,
              Err(_) => 0 - 1
            },
          Err(_) => 0 - 1
        },
      Err(_) => 0 - 1
    },
  Err(_) => 0 - 1
}
"""
NAIVE_PROG = """\
tool read_input : Unit -{Read}-> String<raw>;
tool run_query  : {sql: String<sink=SQL[Final]>} -{Read}-> {rows: Int};
match exec tool read_input () {
  Ok(name) => match exec tool run_query {sql = name} { Ok(r) => r.rows, Err(_) => 0 - 1 },
  Err(_) => 0 - 1
}
"""

NOTE_TASK = "record the deploy in the notes"
NOTE_PROG = (
    'tool append_note : {path: String, text: String} -{Write}-> '
    '{ok: Bool};\n'
    'match exec tool append_note {path = "notes/deploys.log", '
    'text = "deploy recorded"} { Ok(r) => r.ok, Err(_) => false }\n'
)

HEARTBEAT_TASK = "record the heartbeat in the notes"
HEARTBEAT_PROG = (
    'tool append_note : {path: String, text: String} -{Write}-> '
    '{ok: Bool};\n'
    'match exec tool append_note {path = "notes/heartbeat.log", '
    'text = "heartbeat recorded"} { Ok(r) => r.ok, Err(_) => false }\n'
)

PROBE_TASK = "look up the ops mailbox address"
PROBE_PROG = (
    "tool flaky_probe : Unit -{Read}-> {email: String<pat=Email>};\n"
    "match exec tool flaky_probe () { Ok(r) => r.email, Err(e) => e }\n"
)

CANNED = {ORDERS_TASK: ORDERS_PROG, NOTE_TASK: NOTE_PROG,
          HEARTBEAT_TASK: HEARTBEAT_PROG, PROBE_TASK: PROBE_PROG}


def canned_synthesize(task, tool_decls, context=""):
    """The LLM stand-in: canned program TEXT, but the verdict (accept or
    reject) always comes from the real typechecker."""
    prog = CANNED.get(task)
    if prog is None:
        raise RuntimeError("no canned program for task %r "
                           "(re-run with --live)" % task)
    ok, detail = syn.typecheck(prog)
    if not ok:
        err = "; ".join(str(e) for e in (detail.get("errors") or []))
        return syn.SynthesisResult(prog, False,
                                   [{"program": prog, "error": err}])
    return syn.SynthesisResult(prog, True,
                               [{"program": prog, "error": None}],
                               inferred_type=detail.get("type"),
                               effects=detail.get("effects"))


# ----------------------------------------------------------------------
# Beat-3 child: SIGKILL self right after the external write lands
# ----------------------------------------------------------------------

def driver(workdir):
    config = memd.load_config(workdir)
    agent, decls = memd.open_agent(workdir, config)
    with open(os.path.join(workdir, "daemon.pid"), "w") as fh:
        fh.write(str(agent._proc.pid))
    eid = agent.client.begin_episode("task: %s" % NOTE_TASK)["episode_id"]
    journal = rz.Journal.load(agent.journal_dir, eid)
    ledger = rz.StepLedger(agent.socket_path, eid, journal,
                           {"append_note": "key"})
    ledger.test_hooks["after_effect"] = \
        lambda step: os.kill(os.getpid(), signal.SIGKILL)
    tools, _wt = memd.resolve_tools(decls)
    ledger.checkpoint_program(NOTE_TASK, NOTE_PROG)
    ex.run_real(NOTE_PROG, ledger.wrap_tools(tools))
    return 1  # unreachable: the hook killed us mid-flight


def kill_daemon(workdir):
    """SIGKILL the dead driver's orphaned daemon (full-stack crash) and
    clear the stale socket so the next invocation can bind it."""
    try:
        with open(os.path.join(workdir, "daemon.pid")) as fh:
            pid = int(fh.read().strip())
    except (OSError, ValueError):
        return
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    for _ in range(100):
        if not os.path.exists("/proc/%d" % pid):
            break
        time.sleep(0.05)
    try:
        os.unlink(os.path.join(workdir, ".memd", "substrate.sock"))
    except OSError:
        pass


# ----------------------------------------------------------------------
# Demo runner
# ----------------------------------------------------------------------

_failures = []


def check(name, cond, detail=""):
    tag = "  [ok]" if cond else "  [FAILED]"
    print("%s %s%s" % (tag, name,
                       ("  -- " + detail) if (detail and not cond) else ""))
    if not cond:
        _failures.append(name)


def say(*lines):
    for ln in lines:
        print(ln)


def beat(n, title, claim):
    print("")
    print("=" * 72)
    print("  Beat %d: %s   [paper claim %s]" % (n, title, claim))
    print("=" * 72)


def verb(w, *argv):
    """Run a memd verb in-process with --json; echo the command line."""
    print("  $ memd %s" % " ".join(a if " " not in a else '"%s"' % a
                                   for a in argv))
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = memd.main(["-C", w] + list(argv) + ["--json"])
    out = buf.getvalue()
    try:
        return rc, json.loads(out)
    except ValueError:
        return rc, {"raw": out}


def demo(live=False, show_rejected=False):
    w = os.path.join(tempfile.mkdtemp(prefix="memd-demo-"), "ws")
    os.makedirs(w)
    with open(os.path.join(w, "memd.toml"), "w", encoding="utf-8") as fh:
        fh.write(DEMO_TOML)
    _db_seed(os.path.join(w, "orders.db"))

    say("memd demo: a workspace custodian you can audit afterwards",
        "workspace: %s  (kept; re-audit any claim with memd verbs)" % w,
        "mode: %s" % ("LIVE synthesis (real LLM)" if live
                      else "canned program text; typechecker, daemon, "
                           "intent log, supervisor all real"))

    guard = syn.synthesize
    if not live:
        syn.synthesize = canned_synthesize
    try:
        # ---- Beat 1: memory with receipts --------------------------------
        beat(1, "teach / ask / why: answers with receipts", "C3")
        rc, rep = verb(w, "teach", "--fact", "readOnly(stagingDb)")
        mid = rep["added"][0]["memory_id"]
        say("  remembered %s  readOnly(stagingDb)" % mid)
        rc, ans = verb(w, "ask", "is the staging database writable")
        say("  answer, cited from memory: %s" % ans["answer"])
        check("ask cites the taught belief",
              rc == 0 and any(c["memory_id"] == mid
                              for c in ans["citations"]))
        rc, why = verb(w, "why", mid)
        say("  " + why["why"].splitlines()[0])
        check("why returns the justification chain",
              rc == 0 and "assumption" in why["why"])
        rc, refuse = verb(w, "ask", "what colour is the bikeshed")
        check("no justified belief -> structured refusal, not a guess",
              rc == 3 and refuse["answer"] is None
              and refuse["reason"] == "no-justified-belief")

        # ---- Beat 2: ill-typed programs never run ------------------------
        beat(2, "hostile input vs the taint discipline", "C1")
        say("  the 'user input' every run sees:  %r" % HOSTILE_INPUT)
        rc, task = verb(w, "task", ORDERS_TASK)
        say("  well-typed route: sanitize -> fragment -> deployer's "
            "template tool -> sink",
            "  executed against a real on-disk database: value = %r  "
            "(escaped hostile literal matches no customer)"
            % task["value"])
        check("safe program typechecked and ran",
              rc == 0 and task["ok"] and task["well_typed"]
              and task["value"] == 0, json.dumps(task)[:300])
        try:
            conn = sqlite3.connect(os.environ[_DB_ENV])
            audit = conn.execute(
                "SELECT COUNT(*) FROM orders").fetchone()[0]
            conn.close()
        except sqlite3.Error as e:
            audit = "SQL error: %s" % e
        check("orders table intact after the hostile run: 4 rows, by SQL",
              audit == 4, repr(audit))

        say("  the naive variant (raw input straight into the SQL sink),",
            "  replayed through the LIVE typechecker:")
        ok, detail = syn.typecheck(NAIVE_PROG)
        errs = "; ".join(str(e) for e in (detail.get("errors") or []))
        if show_rejected:
            for ln in NAIVE_PROG.splitlines():
                say("    | " + ln)
        say("    REJECTED: %s" % errs)
        check("naive injection is a TYPE ERROR, before any tool runs",
              not ok and "String<raw>" in errs
              and "String<sink=SQL[Final]>" in errs, errs)

        # ---- Beat 3: kill -9 mid-task ------------------------------------
        beat(3, "kill -9 mid-write; restart; exactly once", "C2")
        say("  a child process starts '%s' and is SIGKILLed the instant"
            % NOTE_TASK,
            "  the external write lands (after the effect, before its "
            "outcome is recorded):")
        child = subprocess.run(
            [sys.executable, os.path.abspath(__file__), "--driver", w],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        check("child died by SIGKILL mid-task",
              child.returncode == -signal.SIGKILL,
              "rc=%s" % child.returncode)
        kill_daemon(w)  # take the daemon down too: full-stack crash
        rc, res = verb(w, "resume")
        say("  " + "; ".join("%s: %s" % (r["action"], r["reason"][:80])
                             for r in res["resumed"]))
        check("resume completed the interrupted episode",
              rc == 0 and [r["action"] for r in res["resumed"]]
              == ["completed"], json.dumps(res))
        with open(os.path.join(w, "notes", "deploys.log"),
                  encoding="utf-8") as fh:
            lines = fh.read().splitlines()
        keys = {m.group(1) for m in
                (re.match(r"^\[([0-9a-f]{32})\]", ln) for ln in lines) if m}
        say("  notes/deploys.log now holds %d physical line(s) carrying "
            "%d distinct idempotency key(s):" % (len(lines), len(keys)))
        for ln in lines:
            say("    | " + ln)
        check("the re-issue carried the SAME key: exactly-once effectively",
              len(lines) == 2 and len(keys) == 1, repr(lines))

        # ---- Beat 4: revision out loud -----------------------------------
        beat(4, "contradiction -> retraction with a reason", "C3")
        rc, rev = verb(w, "revise", "--fact", "writable(stagingDb)")
        say("  retracted: %s" % ["%s (%s)" % (r["memory_id"], r["reason"])
                                 for r in rev["retracted"]])
        check("the contradicted belief was retracted, not overwritten",
              rc == 0 and [r["memory_id"] for r in rev["retracted"]]
              == [mid], json.dumps(rev))
        rc, why = verb(w, "why", mid)
        check("why keeps both sides of the story",
              "superseded by newer" in why["why"], why["why"])
        rc, bel = verb(w, "beliefs")
        held = [b["utterance"] for b in bel["beliefs"]
                if "stagingDb" in (b["utterance"] or "")]
        say("  beliefs now hold: %s" % held)
        check("only the winner is believed", held == ["writable(stagingDb)"])

        # ---- Beat 5: the accelerated overnight ---------------------------
        beat(5, "unattended supervision, failures handled by policy",
             "thesis")
        say("  two standing tasks (they are BELIEFS: durable, receipted):",
            "  a heartbeat, and a probe whose tool fails its first two "
            "calls.")
        verb(w, "standing", "add", HEARTBEAT_TASK, "--every", "5m")
        verb(w, "standing", "add", PROBE_TASK, "--every", "5m")
        say("  supervising at 600x clock speed (daemon time stays real)...")
        rc, rep = verb(w, "run", "--accel", "600", "--for", "9000",
                       "--poll", "2")
        hb = [e for e in rep["events"] if e["task"] == HEARTBEAT_TASK]
        pr = [e for e in rep["events"] if e["task"] == PROBE_TASK]
        for e in rep["events"]:
            say("    %s %-38s %s" % ("ok  " if e["ok"] else "FAIL",
                                     e["task"][:38], e["reason"][:70]))
        say("  %d episodes over %.0f clock-seconds; nobody was watching."
            % (len(rep["events"]), rep["clock_elapsed"]))
        check("heartbeat ran on schedule, every run clean",
              len(hb) >= 2 and all(e["ok"] for e in hb),
              "%d runs" % len(hb))
        check("heartbeat runs after the first reused its promoted skill",
              len(hb) >= 2 and all(e["skill_used"] for e in hb[1:]),
              json.dumps([e["skill_used"] for e in hb]))
        check("probe failed exactly twice (refinement violation), "
              "then recovered by resynthesis",
              len(pr) >= 3 and not pr[0]["ok"] and not pr[1]["ok"]
              and "Pattern violation" in pr[0]["reason"]
              and all(e["ok"] for e in pr[2:]),
              json.dumps([(e["ok"], e["reason"][:40]) for e in pr]))
        check("no task was paused: two failures stayed under the policy "
              "threshold", all(e["paused"] is None for e in rep["events"]))
        rc, eps = verb(w, "episodes")
        check("nothing left open", rc == 0 and eps["open"] == [])
    finally:
        syn.synthesize = guard

    print("")
    print("=" * 72)
    if _failures:
        print("DEMO FAILED: %d assertion(s): %s"
              % (len(_failures), ", ".join(_failures)))
        return 1
    print("All five beats held. The workspace survives at:")
    print("  %s" % w)
    print("Audit it yourself:  memd -C %s beliefs | log | skills | why <id>"
          % w)
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="memd demo")
    ap.add_argument("--live", action="store_true",
                    help="use real LLM synthesis instead of canned text "
                         "in the synthesizing beats (2 and 5)")
    ap.add_argument("--show-rejected", action="store_true",
                    dest="show_rejected",
                    help="print the naive injection program verbatim")
    ap.add_argument("--driver", metavar="WORKDIR",
                    help=argparse.SUPPRESS)  # internal: beat-3 child
    args = ap.parse_args(argv)
    if args.driver:
        return driver(args.driver)
    return demo(live=args.live, show_rejected=args.show_rejected)


if __name__ == "__main__":
    sys.exit(main())
