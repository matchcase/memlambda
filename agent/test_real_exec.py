#!/usr/bin/env python3
"""Runnable integration test for the --serve-tools real-execution bridge.

No LLM calls. Exercises executor.run_real against hand-written, typechecker-
verified λ-RTool programs:

  1. a pure arithmetic tool (host computes a sum, program returns it);
  2. a tool whose OUTPUT carries a Pattern refinement (pat=Email); both a
     passing value and a value the runtime must reject at the tool boundary
     (the same enforcement path mocked values get);
  3. a tool error raised on the host propagating cleanly into the program's
     Err arm.

Prints a PASS line per case and exits 0 only if every case passes.

Python 3.9, stdlib only.
"""
import os
import stat
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import executor  # noqa: E402
from executor import run_real, ToolError  # noqa: E402

_failures = []


def check(name, cond, detail=""):
    if cond:
        print("PASS: %s" % name)
    else:
        print("FAIL: %s%s" % (name, ("  -- " + detail) if detail else ""))
        _failures.append(name)


# --- Case 1: pure arithmetic tool ------------------------------------------
# The tool takes a record {a, b} and returns {sum}. The host computes it.
def case_arithmetic():
    prog = (
        "tool add : {a: Int, b: Int} -{Read}-> {sum: Int};\n"
        "match exec tool add {a = 20, b = 22} { Ok(r) => r.sum, Err(_) => 0 - 1 }\n"
    )
    calls = []

    def add(arg):
        calls.append(arg)
        return {"sum": arg["a"] + arg["b"]}

    res = run_real(prog, {"add": add})
    check("arithmetic tool returns real host-computed value",
          res.ok and res.value == 42,
          "result=%r" % (res.error if not res.ok else res.value))
    check("arithmetic tool was invoked once with decoded record arg",
          calls == [{"a": 20, "b": 22}], "calls=%r" % (calls,))


# --- Case 2a: Pattern-refined output, valid value (passes boundary) --------
def case_pattern_pass():
    prog = (
        "tool fetch_email : Unit -{Read}-> {email: String<pat=Email>};\n"
        "match exec tool fetch_email () { Ok(r) => r.email, Err(e) => e }\n"
    )

    def fetch_email(_arg):
        return {"email": "alice@example.com"}

    res = run_real(prog, {"fetch_email": fetch_email})
    check("Pattern-refined output: valid Email passes the boundary",
          res.ok and res.value == "alice@example.com",
          "result=%r" % (res.error if not res.ok else res.value))


# --- Case 2b: Pattern-refined output, invalid value (runtime-rejected) -----
def case_pattern_reject():
    prog = (
        "tool fetch_email : Unit -{Read}-> {email: String<pat=Email>};\n"
        "match exec tool fetch_email () { Ok(r) => r.email, Err(e) => e }\n"
    )

    def fetch_email(_arg):
        # Host returns a malformed email; the bridge value must hit the SAME
        # Pattern enforcement mocked values do, surfacing a runtime error.
        return {"email": "not-an-email"}

    res = run_real(prog, {"fetch_email": fetch_email})
    rejected = (not res.ok) and ("Pattern violation" in (res.error or "")) \
        and ("Email" in (res.error or ""))
    check("Pattern-refined output: invalid Email rejected at tool boundary",
          rejected, "error=%r" % (res.error,))


# --- Case 3: host tool error propagates into the Err arm -------------------
def case_tool_error():
    prog = (
        "tool risky : {n: Int} -{Read}-> {ok: Bool};\n"
        "match exec tool risky {n = 7} { Ok(r) => r.ok, Err(_) => false }\n"
    )

    def risky(_arg):
        raise ToolError("backend exploded")

    res = run_real(prog, {"risky": risky})
    # The program catches the Err arm and returns false; the run still succeeds.
    check("host tool error propagates cleanly into Err arm",
          res.ok and res.value is False,
          "result=%r / error=%r" % (res.value, res.error))


# --- Case 4: hanging host tool is bounded by the wall-clock timeout --------
def case_hanging_tool_timeout():
    prog = (
        "tool add : {a: Int, b: Int} -{Read}-> {sum: Int};\n"
        "match exec tool add {a = 1, b = 2} { Ok(r) => r.sum, Err(_) => 0 - 1 }\n"
    )

    def add(_arg):
        time.sleep(60)  # never returns within the deadline
        return {"sum": 0}

    start = time.time()
    res = run_real(prog, {"add": add}, timeout=2)
    elapsed = time.time() - start
    check("hanging host tool: run_real returns a timeout error",
          (not res.ok) and "timed out" in (res.error or ""),
          "result=%r" % (res.error if not res.ok else res.value))
    check("hanging host tool: returns promptly (%.1fs)" % elapsed,
          elapsed < 15, "elapsed=%.1fs" % elapsed)


# --- Case 5: a CLI that never emits a final result is bounded too ----------
def case_silent_cli_timeout():
    # Swap the CLI for a stub that prints nothing and sleeps forever,
    # simulating a wedged typechecker/bridge process.
    fd, stub = tempfile.mkstemp(suffix=".sh")
    with os.fdopen(fd, "w") as fh:
        fh.write("#!/bin/sh\nexec sleep 60\n")
    os.chmod(stub, os.stat(stub).st_mode | stat.S_IXUSR)
    real_cli = executor.CLI
    real_gate = executor.audit_gate
    executor.CLI = stub
    # The audit gate would (correctly, fail-closed) reject against the
    # wedged stub after its own 30s timeout; this case tests the BRIDGE
    # timeout, so let the program through the gate.
    executor.audit_gate = lambda _prog: None
    try:
        start = time.time()
        res = run_real("42\n", {}, timeout=2)
        elapsed = time.time() - start
    finally:
        executor.CLI = real_cli
        executor.audit_gate = real_gate
        os.unlink(stub)
    check("silent CLI: run_real returns a timeout error",
          (not res.ok) and "timed out" in (res.error or ""),
          "result=%r" % (res.error if not res.ok else res.value))
    check("silent CLI: child terminated and call returns promptly (%.1fs)" % elapsed,
          elapsed < 15, "elapsed=%.1fs" % elapsed)


def case_audit_gate():
    # PAPER W-a: the execution gate refuses non-audit-clean programs;
    # an escape hatch an LLM could synthesize (trusted literal,
    # dangerously_assert_sink) must never reach the evaluator, in either
    # execution mode. The rejection names the site.
    hatch = ('let safe = trusted "abc" : '
             "String<sink=SQL[Fragment(Literal)]> in\n"
             '"done"\n')
    res = executor.run(hatch, {})
    check("audit gate: trusted literal rejected in mocked run",
          (not res.ok) and "audit gate rejected" in (res.error or "")
          and "trusted_literal" in (res.error or "")
          and res.raw.get("audit_rejected") is True, repr(res.error))
    res = run_real(hatch, {})
    check("audit gate: trusted literal rejected in real run",
          (not res.ok) and "audit gate rejected" in (res.error or ""),
          repr(res.error))
    assert_hatch = ('dangerously_assert_sink("x",\n'
                    '                        SQL[Fragment(Literal)],\n'
                    '                        "SEC-1234",\n'
                    '                        "alice")\n')
    res = executor.run(assert_hatch, {})
    check("audit gate: dangerously_assert_sink rejected",
          (not res.ok) and "dangerously_assert_sink" in (res.error or ""),
          repr(res.error))


def main():
    case_arithmetic()
    case_pattern_pass()
    case_pattern_reject()
    case_tool_error()
    case_audit_gate()
    case_hanging_tool_timeout()
    case_silent_cli_timeout()
    print("")
    if _failures:
        print("RESULT: %d case(s) FAILED: %s" % (len(_failures),
                                                 ", ".join(_failures)))
        return 1
    print("RESULT: all real-execution bridge cases PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
