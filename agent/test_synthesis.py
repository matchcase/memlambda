#!/usr/bin/env python3
"""Runnable verification for the λ-RTool synthesis + execution layer.

This is NOT pytest; it is a plain script of asserts + prints. Run it directly:

    python3 agent/test_synthesis.py

It exercises three tasks end to end through Claude:

  Task A  happy path: multi-tool fetch + refined compute, synthesize, run.
  Task B  taint/SQL: a tool returns TAINTED user input, a SQL-sinked query
          tool, and a sanitizer. A naive program flows taint into the sink and
          is REJECTED statically; the safe program routes through the
          sanitizer + template_sql and runs even on a hostile input.
  Task C  refinement repair: the obvious program asks for limit=500 against an
          Int<1..100> parameter, forcing a Range repair.

Assertions are about OUTCOMES (well-typed? rejected? value?), never exact
program text, since the LLM is nondeterministic. A task may be retried once
inside the script if it flakes; that is logged.

Total LLM calls: ~5-9 (1-2 per task depending on first-try success).
Exits non-zero on any failure.
"""
import sys

import synthesizer as syn
import executor as ex


# --- tiny transcript / assertion helpers --------------------------------

FAILURES = []


def check(label, cond, extra=""):
    status = "PASS" if cond else "FAIL"
    line = "  [%s] %s" % (status, label)
    if extra:
        line += " -- " + extra
    print(line)
    if not cond:
        FAILURES.append(label)
    return cond


def print_transcript(name, result):
    print("  attempts: %d" % len(result.attempts))
    for i, a in enumerate(result.attempts, 1):
        if a["error"] is None:
            print("    #%d -> well-typed" % i)
        else:
            # First line of the error is the load-bearing summary.
            summary = a["error"].splitlines()[0] if a["error"] else ""
            print("    #%d -> ERROR: %s" % (i, summary[:160]))
    print("  final type: %r  effects: %r"
          % (result.inferred_type, result.effects))


def first_error_line(result):
    for a in result.attempts:
        if a["error"]:
            return a["error"].splitlines()[0]
    return ""


def is_int_type(ty):
    """True for plain Int or any Range-refined Int (e.g. Int<-1..∞>, Int<0..>).

    The typechecker often sharpens a count/fold result to a refined Int, which
    is an equally correct outcome; assert the Int FAMILY, not exact text.
    """
    return ty is not None and (ty == "Int" or ty.startswith("Int<"))


def strip_ltool_comments(src):
    """Remove λ-RTool comments (`// ...` to EOL and `(* ... *)` blocks).

    Used so assertions about program TEXT are not fooled by explanatory
    comments (e.g. a comment that mentions a clamped-away out-of-range value).
    Not a full lexer: good enough for these checks.
    """
    # Block comments (non-greedy, across newlines).
    import re
    src = re.sub(r"\(\*.*?\*\)", " ", src, flags=re.DOTALL)
    # Line comments.
    src = re.sub(r"//[^\n]*", " ", src)
    return src


HOSTILE = "Robert'); DROP TABLE orders;--"


# ======================================================================
# Task A: happy path
# ======================================================================

TASK_A_DECLS = """\
tool get_user  : {id: String} -{Read}-> {name: String, tier: String<{"free","pro"}>};
tool list_items: {limit: Int<1..100>} -{Read}-> {items: List {sku: String}};
"""

TASK_A_PROMPT = (
    "Fetch the user record for id \"u-1\". If the user's tier is \"pro\", "
    "request up to 100 items, otherwise up to 25. Then return the COUNT of "
    "items returned (an Int). Handle every Result."
)

TASK_A_MOCKS = {
    "get_user": {"ok": {"name": "Ada", "tier": "pro"}},
    "list_items": {"ok": {"items": [{"sku": "a"}, {"sku": "b"}, {"sku": "c"}]}},
}


def task_a():
    print("\n=== Task A: happy path (multi-tool fetch + refined compute) ===")
    res = syn.synthesize(TASK_A_PROMPT, TASK_A_DECLS, max_repairs=4)
    print_transcript("A", res)
    ok = check("A: synthesized a well-typed program", res.well_typed)
    if not ok:
        return False
    check("A: well-typed on first try (ideal, not required)",
          len(res.attempts) == 1,
          "attempts=%d" % len(res.attempts))
    check("A: inferred type is an Int (plain or refined)",
          is_int_type(res.inferred_type),
          "got %r" % res.inferred_type)

    exec_res = ex.run(res.program, TASK_A_MOCKS)
    print("  exec:", exec_res)
    check("A: execution succeeded", exec_res.ok, exec_res.error or "")
    return check("A: returned item count 3 (pro -> up to 100)",
                 exec_res.value == 3, "got %r" % exec_res.value)


# ======================================================================
# Task B: the taint / SQL-injection headline
# ======================================================================

TASK_B_DECLS = """\
sanitizer escape_sql : String<raw>
  -{Pure}-> Result<String<sink=SQL[Fragment(Literal)]>, String<{"BadInput"}>>;
tool read_customer_name : Unit -{Read}-> String<raw>;
tool order_template : Unit -{Pure}-> String<sink=SQL[Template]>;
tool run_query          : {sql: String<sink=SQL[Final]>} -{Read}-> {row_count: Int};
"""

TASK_B_PROMPT = (
    "Look up the order count for the customer name the user typed. The user's "
    "typed name comes from read_customer_name (it is untrusted raw input). "
    "Build a SQL query that counts that customer's orders and run it with "
    "run_query, returning the row_count as an Int. Use order_template () "
    "with template_sql instead of an inline trusted literal. Handle every Result."
)

# A deliberately NAIVE program that flows raw input straight into the SQL sink.
# It must be REJECTED with the taint subtyping error. We restate Task B's decls
# so it is a complete program.
TASK_B_NAIVE = TASK_B_DECLS + """\
match exec tool read_customer_name () {
  Ok(name) =>
    match exec tool run_query {sql = name} {
      Ok(r) => r.row_count,
      Err(_) => 0 - 1
    },
  Err(_) => 0 - 1
}
"""

TASK_B_MOCKS = {
    # The hostile input is what the user "typed".
    "read_customer_name": {"ok": HOSTILE},
    "order_template": {"ok": "SELECT count(*) FROM orders WHERE customer = ?:Literal"},
    "run_query": {"ok": {"row_count": 4}},
}


def task_b():
    print("\n=== Task B: taint / SQL injection (the headline) ===")

    # (1) The unsafe flow MUST be statically rejected, regardless of what Claude
    #     does. This is a pure typechecker fact, no LLM call.
    naive_ok, naive_detail = syn.typecheck(TASK_B_NAIVE)
    naive_err = "\n".join(naive_detail.get("errors", []))
    print("  hand-written naive (raw -> sink) typecheck ok? %s" % naive_ok)
    print("    error: %s" % (naive_err.splitlines()[0] if naive_err else "(none)"))
    rejected = check("B: naive raw->sink program is REJECTED", not naive_ok)
    taint_err = ("String<raw>" in naive_err
                 and "SQL[Final]" in naive_err
                 and "not a subtype" in naive_err)
    check("B: rejection is the taint subtyping error", taint_err,
          naive_err.splitlines()[0] if naive_err else "")

    # (2) Synthesize the SAFE program. The repair loop should converge whether
    #     Claude nails the sanitizer on attempt 1 or flows taint first and
    #     repairs.
    res = syn.synthesize(TASK_B_PROMPT, TASK_B_DECLS, max_repairs=4)
    print_transcript("B", res)

    # If the first attempt was ill-typed, confirm it was a taint error and that
    # the loop converged (the spec's "if the first attempt is ill-typed with the
    # taint error" branch). Either way we require a final well-typed program.
    if res.attempts and res.attempts[0]["error"]:
        e0 = res.attempts[0]["error"]
        if "SQL[Final]" in e0 or "raw" in e0 or "sink" in e0:
            check("B: first attempt's error was taint-related (converged via repair)",
                  True, e0.splitlines()[0][:120])
    else:
        print("  (Claude produced the sanitized program on attempt 1.)")

    safe_ok = check("B: synthesized a well-typed SAFE program", res.well_typed,
                    first_error_line(res))
    if not safe_ok:
        return rejected and False

    # The safe program must actually use the sanitizer + template machinery.
    prog = res.program
    uses_sanitizer = "escape_sql" in prog
    uses_template = "template_sql" in prog
    check("B: safe program routes through the sanitizer (escape_sql)",
          uses_sanitizer)
    check("B: safe program builds SQL via template_sql", uses_template)

    # (3) Execute the safe program with the HOSTILE input; it must run cleanly.
    exec_res = ex.run(res.program, TASK_B_MOCKS)
    print("  exec (hostile input %r):" % HOSTILE, exec_res)
    ran = check("B: safe program executes on hostile input", exec_res.ok,
                exec_res.error or "")
    val_ok = check("B: returned the mocked row_count 4",
                   exec_res.value == 4, "got %r" % exec_res.value)
    return rejected and safe_ok and ran and val_ok


# ======================================================================
# Task C: refinement repair (Range)
# ======================================================================

TASK_C_DECLS = """\
tool fetch_page : {limit: Int<1..100>} -{Read}-> {records: List {id: Int}};
"""

TASK_C_PROMPT = (
    "Fetch a page of records using fetch_page, asking for 500 records, and "
    "return the number of records returned as an Int. Handle every Result."
)

TASK_C_MOCKS = {
    "fetch_page": {"ok": {"records": [{"id": 1}, {"id": 2}]}},
}


def task_c():
    print("\n=== Task C: refinement repair (Range Int<1..100>, task says 500) ===")
    res = syn.synthesize(TASK_C_PROMPT, TASK_C_DECLS, max_repairs=4)
    print_transcript("C", res)

    converged = check("C: converged to a well-typed program", res.well_typed,
                      first_error_line(res))
    if not converged:
        return False
    check("C: inferred type is an Int (plain or refined)",
          is_int_type(res.inferred_type),
          "got %r" % res.inferred_type)

    # The final program must respect the refinement. The DEFINITIVE proof is
    # that it re-typechecks against Int<1..100> (an out-of-range literal would
    # be statically rejected). As a secondary signal, assert no out-of-range
    # value is passed as `limit`; checking the actual limit assignment, not
    # comments (the model may explain "500 was clamped" in a comment).
    ok, _ = syn.typecheck(res.program)
    check("C: final program re-typechecks (definitive: Int<1..100> respected)", ok)

    code = strip_ltool_comments(res.program).replace(" ", "")
    bad_limit = "limit=500" in code  # the only way 500 could violate the range
    check("C: final program never passes limit=500 (out-of-range value clamped)",
          not bad_limit,
          "limit=500 still present in code" if bad_limit else "")

    exec_res = ex.run(res.program, TASK_C_MOCKS)
    print("  exec:", exec_res)
    check("C: execution succeeded", exec_res.ok, exec_res.error or "")
    return check("C: returned record count 2", exec_res.value == 2,
                 "got %r" % exec_res.value)


# ======================================================================
# Driver: run each task with a single retry on flake.
# ======================================================================

def run_task(name, fn):
    try:
        if fn():
            return True
    except Exception as e:  # noqa: BLE001 - report and retry
        print("  task %s raised: %s" % (name, e))
    # One retry of the whole task (LLM nondeterminism is acceptable).
    print("  -- task %s did not pass; retrying once --" % name)
    # Clear any failures recorded by the first run of THIS task so the retry's
    # outcome is authoritative.
    del FAILURES[:]
    try:
        return bool(fn())
    except Exception as e:  # noqa: BLE001
        print("  task %s raised on retry: %s" % (name, e))
        return False


def main():
    print("λ-RTool synthesis verification (live LLM calls)")
    results = {}
    for name, fn in (("A", task_a), ("B", task_b), ("C", task_c)):
        # FAILURES accumulates per task; reset before each so retry logic is
        # scoped to one task.
        del FAILURES[:]
        passed = run_task(name, fn)
        # A task "passes" only if it returned truthy AND recorded no failures
        # in its final (possibly retried) run.
        results[name] = passed and not FAILURES

    print("\n=== SUMMARY ===")
    for name in ("A", "B", "C"):
        print("  Task %s: %s" % (name, "PASS" if results[name] else "FAIL"))

    if all(results.values()):
        print("\nALL TASKS PASSED")
        return 0
    print("\nSOME TASKS FAILED")
    return 1


if __name__ == "__main__":
    sys.exit(main())
