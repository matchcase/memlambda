#!/usr/bin/env python3
"""memlambda end-to-end showcase: a three-act narrative, run live.

This is a runnable, non-interactive demonstration of the whole memlambda stack:
refinement-checked tool calls (lambda-rtool) wired to justified,
persistent, revisable memory (neodymem), tied together by MemLambdaAgent.

    python3 agent/demo.py

It prints a clear narrative with act headers and real artifacts (the verbatim
type-error that rejects an injection, the synthesized safe program, the
justification chain behind a belief, the revision report) and exits 0 only if
every act's assertions pass. Each act gets ONE whole-act retry to absorb LLM
nondeterminism (noted when it fires).

LLM budget: roughly 6-12 Claude calls total (synthesis is 1-2 calls per task
with the repair loop; teach/revise are 1 extraction call each).
"""

import os
import shutil
import sys
import tempfile

# Make sibling modules importable when run as `python3 agent/demo.py`.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from agent import MemLambdaAgent  # noqa: E402


# ----------------------------------------------------------------------
# Tiny transcript helpers
# ----------------------------------------------------------------------

class Scoreboard:
    def __init__(self):
        self.acts_passed = 0
        self.acts_total = 0
        self.llm_calls = 0  # filled from the proxy below
        self.memories_committed = 0
        self.memories_retracted = 0
        self.programs_synthesized = 0
        self.programs_rejected = 0


SB = Scoreboard()
_FAILURES = []


def header(title):
    bar = "=" * 72
    print("\n" + bar)
    print(title)
    print(bar)


def sub(title):
    print("\n--- %s ---" % title)


def show_block(label, text):
    print("  %s:" % label)
    for line in (text or "").splitlines():
        print("    | " + line)


def check(label, cond, extra=""):
    status = "PASS" if cond else "FAIL"
    line = "  [%s] %s" % (status, label)
    if extra:
        line += "  --  " + str(extra)
    print(line)
    if not cond:
        _FAILURES.append(label)
    return bool(cond)


def first_error_line(attempts):
    for a in attempts:
        if a.get("error"):
            return a["error"].splitlines()[0]
    return ""


# ----------------------------------------------------------------------
# LLM-call counting: wrap llm.claude_call so the scoreboard is honest.
# ----------------------------------------------------------------------

import llm  # noqa: E402

_real_claude_call = llm.claude_call


def _counting_claude_call(*args, **kwargs):
    SB.llm_calls += 1
    return _real_claude_call(*args, **kwargs)


llm.claude_call = _counting_claude_call
# extractor/synthesizer imported `import llm` then call llm.claude_call, so the
# attribute swap above is seen by them. (executor/agent make no LLM calls.)


# ======================================================================
# ACT 1: Checking a SQL sink
# ======================================================================

# Mirror agent/test_synthesis.py Task B: a tool that returns TAINTED raw user
# input, a SQL-sinked query tool, and the only legal bridge; a sanitizer.
ACT1_DECLS = """\
sanitizer escape_sql : String<raw>
  -{Pure}-> Result<String<sink=SQL[Fragment(Literal)]>, String<{"BadInput"}>>;
tool read_customer_name : Unit -{Read}-> String<raw>;
tool order_template : Unit -{Pure}-> String<sink=SQL[Template]>;
tool run_query          : {sql: String<sink=SQL[Final]>} -{Read}-> {row_count: Int};
"""

ACT1_TASK = ("Look up the order count for the customer name the user typed. The "
             "user's typed name comes from read_customer_name (it is untrusted "
             "raw input). Build a SQL query that counts that customer's orders "
             "and run it with run_query, returning the row_count as an Int. "
             "Use order_template () with template_sql instead of an inline "
             "trusted literal. Handle every Result.")

HOSTILE = "Robert'); DROP TABLE orders;--"

# A hand-written NAIVE program that flows raw input straight into the SQL sink.
# This is the injection; it must be a static TYPE ERROR.
ACT1_NAIVE = ACT1_DECLS + """\
match exec tool read_customer_name () {
  Ok(name) =>
    match exec tool run_query {sql = name} {
      Ok(r) => r.row_count,
      Err(_) => 0 - 1
    },
  Err(_) => 0 - 1
}
"""

ACT1_MOCKS = {
    "read_customer_name": {"ok": HOSTILE},   # the hostile input the user "typed"
    "order_template": {"ok": "SELECT count(*) FROM orders WHERE customer = ?:Literal"},
    "run_query": {"ok": {"row_count": 4}},
}


def act1(agent):
    header("ACT 1: Checking a SQL sink")
    print("The LLM emits a refinement-typed program, not Python. Unsanitized\n"
          "user input reaching a SQL sink is a TYPE ERROR, caught before any\n"
          "tool runs.")

    import synthesizer as syn

    sub("1a. The naive, hand-written program (raw user input -> SQL sink)")
    show_block("hand-written program", ACT1_NAIVE)
    naive_ok, detail = syn.typecheck(ACT1_NAIVE)
    naive_err = "\n".join(detail.get("errors", []))
    SB.programs_rejected += 0 if naive_ok else 1
    show_block("verbatim typechecker verdict",
               naive_err if naive_err else "(typechecked; unexpected!)")
    rejected = check("naive raw->sink program is statically REJECTED", not naive_ok)
    taint_shaped = ("String<raw>" in naive_err
                    and "SQL[Final]" in naive_err
                    and "not a subtype" in naive_err)
    check("rejection is the taint subtyping error (raw is not a subtype of the "
          "SQL[Final] sink)", taint_shaped,
          naive_err.splitlines()[0] if naive_err else "")

    sub("1b. The agent synthesizes a SAFE program for the same task")
    res = agent.handle_task(ACT1_TASK)
    if res.well_typed:
        SB.programs_synthesized += 1
    else:
        SB.programs_rejected += 1
    print("  synthesis attempts: %d" % len(res.attempts))
    for i, a in enumerate(res.attempts, 1):
        if a["error"] is None:
            print("    #%d -> well-typed" % i)
        else:
            print("    #%d -> repaired from: %s"
                  % (i, a["error"].splitlines()[0][:140]))
    safe = check("agent synthesized a well-typed SAFE program", res.well_typed,
                 first_error_line(res.attempts))
    if res.program:
        show_block("synthesized safe program", res.program)
    print("  inferred type: %r  effects: %r" % (res.inferred_type, res.effects))
    routes = bool(res.program) and "escape_sql" in res.program \
        and "template_sql" in res.program
    check("safe program routes through the sanitizer + template_sql", routes)

    sub("1c. Execute the safe program on HOSTILE input")
    print("  hostile input fed to read_customer_name: %r" % HOSTILE)
    ran = check("safe program executes cleanly on the injection string",
                res.ok, (res.exec_result.error if res.exec_result else ""))
    val_ok = check("returned the mocked row_count (4)",
                   res.value == 4, "got %r" % res.value)

    print("  episode: %s  outcome memory: %s"
          % (res.episode_id, ", ".join(res.memory_ids)))
    return rejected and safe and ran and val_ok


# ======================================================================
# ACT 2: Memory with receipts (taught, used, persisted, explained)
# ======================================================================

ACT2_TEACH = ("The staging database is read-only since June. "
              "Alice owns the deploy pipeline.")

# A task whose answer depends on the TAUGHT facts. The tool is deliberately
# trivial; what matters is that the program's INPUT (the approver name) is the
# owner recalled from memory; the program is shaped by what the agent
# remembered, not by the task text alone. The tool's output field
# (``char_count``) is returned directly, so the value is the mock's regardless
# of how the model phrases the body (it cannot rename a tool's output field).
ACT2_DECLS = """\
tool measure_name : {name: String} -{Pure}-> {char_count: Int};
"""

ACT2_TASK = ("Which database must we avoid writing to, and who should approve "
             "the deploy? Using the remembered facts, call measure_name with "
             "the deploy-pipeline owner's name, then return the char_count "
             "field of the result as an Int. Handle every Result.")

# The mock returns char_count = 5 ("Alice"/"alice" both have length 5). The
# program returns this field directly, so the assertion is robust to phrasing.
ACT2_MOCKS = {
    "measure_name": {"ok": {"char_count": 5}},
}


def act2(sub_dir, sock_path):
    header("ACT 2: Memory with receipts")
    print("The agent learns facts, USES them to shape a typed program, then,\n"
          "after the process dies and a fresh agent reattaches to the same\n"
          "substrate, recalls them again and shows the justification chain.")

    taught_owner_mid = None
    explained = None

    sub("2a. Teach the agent two facts")
    with MemLambdaAgent(sub_dir, socket_path=sock_path,
                        tool_decls=ACT2_DECLS, mocks=ACT2_MOCKS) as agent:
        records = agent.teach(ACT2_TEACH, provenance="ops-note")
        SB.memories_committed += len(records)
        for rec in records:
            p = rec["proposition"]["fluent"]
            args = ", ".join(a.get("value") for a in p["args"]
                             if isinstance(a.get("value"), str))
            print("    remembered %s(%s)  [%s]"
                  % (p["predicate"], args, rec["memory_id"]))
            if p["predicate"] == "owns":
                taught_owner_mid = rec["memory_id"]
        taught = check("teach committed at least the readOnly + owns facts",
                       len(records) >= 2, "%d facts" % len(records))

        sub("2b. Handle a task that NEEDS the remembered facts")
        res = agent.handle_task(ACT2_TASK)
        if res.well_typed:
            SB.programs_synthesized += 1
        else:
            SB.programs_rejected += 1
        SB.memories_committed += len(res.memory_ids)  # outcome memory
        print("  recalled %d memories as context:" % len(res.recalled))
        for r in res.recalled[:6]:
            print("    - (%.3f) %s" % (r.get("score") or 0.0,
                                       r.get("utterance") or r["memory_id"]))
        used = check("recall surfaced the taught facts into the prompt context",
                     any("Alice" in (r.get("utterance") or "")
                         or "deploy" in (r.get("utterance") or "").lower()
                         for r in res.recalled))
        typed = check("synthesized a well-typed program from recalled context",
                      res.well_typed, first_error_line(res.attempts))
        if res.program:
            show_block("typed program (owner name pulled from memory)",
                       res.program)
        ran = check("executed; returned the owner-name length (5)",
                    res.ok and res.value == 5, "got %r" % res.value)

    print("\n  >> agent CLOSED (daemon process killed). Reopening on the same\n"
          "     substrate dir to prove persistence across process death...")

    sub("2c. Reattach a FRESH agent to the same substrate")
    with MemLambdaAgent(sub_dir, socket_path=sock_path,
                        tool_decls=ACT2_DECLS, mocks=ACT2_MOCKS) as agent2:
        hits = agent2.client.recall("staging database read only deploy owner",
                                    k=10)
        hit_ids = {h["memory_id"] for h in hits}
        persisted = check("after process death, recall STILL finds the taught "
                          "facts", len(hit_ids) >= 2,
                          "%d recall hits" % len(hit_ids))

        # Pick a surviving memory to explain; prefer the 'owns' fact we tagged.
        target = taught_owner_mid if (taught_owner_mid in hit_ids) else \
            (sorted(hit_ids)[0] if hit_ids else None)
        if target:
            sub("2d. explain(): the justification chain behind a belief")
            explained = agent2.explain(target)
            show_block("explain(%s)" % target, explained)
        has_chain = check("explain() renders a justification chain with a "
                          "source node", bool(explained) and
                          ("assumption" in (explained or "")
                           or "extraction" in (explained or "")))

    return all([taught, used, typed, ran, persisted, has_chain])


# ======================================================================
# ACT 3: An agent that changes its mind
# ======================================================================

ACT3_REVISE = "The staging database was migrated and is writable now."


def act3(sub_dir, sock_path):
    header("ACT 3: An agent that changes its mind")
    print("New information contradicts a held belief. The agent detects the\n"
          "conflict, retracts the loser with a reason (newer wins), commits\n"
          "the new fact, and its current-truth view updates accordingly.")

    # 'readOnly' and 'writable' are mutually exclusive states of a database:
    # the agent declares this so revise() can recognize the contradiction even
    # though the two facts use different predicates.
    with MemLambdaAgent(sub_dir, socket_path=sock_path,
                        mutex_predicates=[["readOnly", "writable"]]) as agent:

        sub("3a. Belief BEFORE revision")
        ro_pat = {"predicate": "readOnly",
                  "args": [{"kind": "id", "value": "stagingDb"}]}
        # Make the act idempotent under whole-act retry: if a prior attempt
        # already revised readOnly away, re-establish the precondition belief
        # directly (LLM-free) so the contradiction is genuinely present again.
        if agent.client.holds_now(ro_pat).get("value") is None:
            ro_prop = {"kind": "holds", "fluent": ro_pat}
            resp = agent.client.remember_proposition(
                ro_prop, utterance="The staging database is read-only.")
            agent._record_index(resp["memory_id"],
                                "The staging database is read-only.", ro_prop)
        before = agent.client.holds_now(ro_pat)
        print("  holds_now(readOnly(stagingDb)) = %r" % before.get("value"))
        held_before = check("readOnly(stagingDb) holds before revision",
                            before.get("value") is not None)

        sub("3b. Revise with contradicting information")
        print("  revise(%r)" % ACT3_REVISE)
        report = agent.revise(ACT3_REVISE)
        SB.memories_committed += len(report["added"])
        SB.memories_retracted += len(report["retracted"])

        print("  revision report:")
        print("    added:")
        for a in report["added"]:
            f = a["proposition"]["fluent"]
            print("      + %s %s" % (a["proposition"]["kind"], f["predicate"]))
        print("    retracted:")
        for r in report["retracted"]:
            fp = (r.get("fluent") or {}).get("predicate")
            print("      - %s  (%s)" % (fp, r["reason"]))
        print("    conflicts:")
        for c in report["conflicts"]:
            print("      ! %s" % c["detail"])

        retracted_ro = any((r.get("fluent") or {}).get("predicate") == "readOnly"
                           for r in report["retracted"])
        check("a contradiction was detected", len(report["conflicts"]) >= 1)
        check("the old readOnly belief was RETRACTED with a reason",
              retracted_ro,
              "retracted=%s" % [(r.get("fluent") or {}).get("predicate")
                                for r in report["retracted"]])
        added_writable = any(a["proposition"]["fluent"]["predicate"] == "writable"
                             for a in report["added"])
        check("the new writable belief was committed", added_writable)

        sub("3c. Belief AFTER revision (the agent changed its mind)")
        after_ro = agent.client.holds_now(ro_pat)
        after_w = agent.client.holds_now(
            {"predicate": "writable",
             "args": [{"kind": "id", "value": "stagingDb"}]})
        print("  holds_now(readOnly(stagingDb)) = %r  (was %r)"
              % (after_ro.get("value"), before.get("value")))
        print("  holds_now(writable(stagingDb)) = %r"
              % after_w.get("value"))
        flipped = check("readOnly no longer holds; writable now holds",
                        after_ro.get("value") is None
                        and after_w.get("value") is not None)

        hits = agent.client.recall("can we write to the staging database", k=10)
        hit_utts = [(agent._index.get(h["memory_id"]) or {}).get("utterance")
                    for h in hits]
        recall_reflects = check(
            "recall now surfaces the writable fact",
            any("writable" in (u or "") for u in hit_utts),
            "recall hits: %s" % [u for u in hit_utts if u][:3])

        return all([held_before, retracted_ro, added_writable, flipped,
                    recall_reflects])


# ======================================================================
# Driver
# ======================================================================

def run_act(name, fn, *args):
    """Run one act with a single whole-act retry on flake."""
    global _FAILURES
    _FAILURES = []
    try:
        passed = bool(fn(*args)) and not _FAILURES
    except Exception as e:  # noqa: BLE001
        import traceback
        print("  act %s raised: %s" % (name, e))
        traceback.print_exc()
        passed = False
    if passed:
        return True
    print("\n  >> ACT %s did not pass; retrying once (LLM nondeterminism)..."
          % name)
    _FAILURES = []
    try:
        return bool(fn(*args)) and not _FAILURES
    except Exception as e:  # noqa: BLE001
        import traceback
        print("  act %s raised on retry: %s" % (name, e))
        traceback.print_exc()
        return False


def main():
    print("memlambda: three-act showcase (live Claude calls)")
    work = tempfile.mkdtemp(prefix="memlambda-demo-")
    # ACT 1 uses its own substrate; ACTs 2 and 3 SHARE one (persistence story).
    act1_dir = os.path.join(work, "act1-substrate")
    act1_sock = os.path.join(work, "act1.sock")
    shared_dir = os.path.join(work, "shared-substrate")
    shared_sock = os.path.join(work, "shared.sock")
    print("workdir: %s" % work)

    results = {}
    try:
        # ACT 1 owns its agent for the whole act.
        def _act1():
            with MemLambdaAgent(act1_dir, socket_path=act1_sock,
                                tool_decls=ACT1_DECLS, mocks=ACT1_MOCKS) as ag:
                return act1(ag)
        # The retry must start from a clean substrate, so wrap creation inside.
        results["1"] = run_act("1", _act1)

        results["2"] = run_act("2", act2, shared_dir, shared_sock)
        results["3"] = run_act("3", act3, shared_dir, shared_sock)
    finally:
        shutil.rmtree(work, ignore_errors=True)

    SB.acts_total = 3
    SB.acts_passed = sum(1 for v in results.values() if v)

    header("SCOREBOARD")
    for name in ("1", "2", "3"):
        print("  ACT %s: %s" % (name, "PASS" if results.get(name) else "FAIL"))
    print("  ---")
    print("  acts passed:            %d / %d" % (SB.acts_passed, SB.acts_total))
    print("  LLM calls made:         %d" % SB.llm_calls)
    print("  memories committed:     %d" % SB.memories_committed)
    print("  memories retracted:     %d" % SB.memories_retracted)
    print("  programs synthesized:   %d" % SB.programs_synthesized)
    print("  programs rejected:      %d" % SB.programs_rejected)

    if SB.acts_passed == SB.acts_total:
        print("\nALL ACTS PASSED")
        return 0
    print("\nSOME ACTS FAILED")
    return 1


if __name__ == "__main__":
    sys.exit(main())
