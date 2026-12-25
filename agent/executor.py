"""Execution layer for the memlambda agent.

Two execution modes against the prebuilt λ-RTool CLI:

  run()      - mocked tools via the CLI's `--mocks` protocol (canned responses
               consumed in call order). Pure replay, no host callbacks.

  run_real() - REAL tool execution via the CLI's `--serve-tools` bridge. The
               CLI emits one JSON request line per tool call on its stdout and
               blocks reading one JSON reply line on its stdin; this module
               dispatches each request to a Python callable and writes the
               reply back. The CLI's runtime refinement enforcement (Pattern
               validation, taint/linearity discipline, fuel accounting) applies
               to bridge-returned values through the very same evaluator path it
               uses for mocked values.

Bridge protocol (one JSON object per line, both directions):
  CLI -> host:  {"type":"tool_call","id":N,"tool":"<name>","args":[<arg>]}
  host -> CLI:  {"id":N,"ok":<value>}     tool succeeded, returning <value>
                {"id":N,"error":"<msg>"}  tool signalled an error
The CLI flushes stdout after every request. The final line the CLI prints is
the program result envelope ({"ok":true,"type":...,"value":...} or
{"ok":false,"errors":[...]}), which carries no "type":"tool_call" marker.

Python 3.9 compatible, stdlib only.
"""
import json
import os
import subprocess
import tempfile
import threading
from typing import Any, Callable, Dict, List, Optional

# Reuse the CLI path discovered by the synthesizer so the two stay in sync.
from synthesizer import CLI


class ExecResult:
    """Outcome of run().

    ok     True iff the CLI reported a successful run ({"ok": true} with a value).
    value  the parsed program return value (Python int/str/list/dict/None), or
           None if the run failed.
    error  human-readable error string, or None on success.
    raw    the full parsed CLI JSON dict (always populated when the CLI emitted
           JSON; may be a synthesized {"ok": false, ...} on a process failure).
    """

    def __init__(self, ok, value=None, error=None, raw=None):
        self.ok = ok
        self.value = value
        self.error = error
        self.raw = raw or {}

    def __repr__(self):
        if self.ok:
            return "ExecResult(ok=True, value=%r)" % (self.value,)
        return "ExecResult(ok=False, error=%r)" % (self.error,)


# PAPER W-a: the execution gate. The T1 theorem quantifies over
# AUDIT-CLEAN programs: no `trusted "..."` literals, no
# `dangerously_assert_sink`, no Brand->Brand coercion. This gate makes the
# theorem's precondition machine-enforced at runtime rather than hoped
# for: every program run through this module (mocked, real, skill reuse,
# crash resume) is audited first, and a program carrying an escape hatch
# is rejected with the sites named. Deployer-declared trust-base entries
# (sanitizers, templates, trusted_source) remain allowed; they are the
# audited declarations the threat model already names; the gate only
# closes the in-program hatches an LLM could synthesize.
_AUDIT_REJECT_KINDS = ("trusted_literal", "dangerously_assert_sink")


def audit_gate(program: str) -> Optional[str]:
    """Return None iff ``program`` is audit-clean, else a rejection reason.

    Fails CLOSED: if the audit subcommand cannot run or its output cannot
    be parsed, the program is rejected with that reason; an unauditable
    program must not execute.
    """
    fd, path = tempfile.mkstemp(suffix=".ltool")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(program)
        try:
            proc = subprocess.run([CLI, "audit", "--json", path],
                                  stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, timeout=30)
        except (OSError, subprocess.TimeoutExpired) as e:
            return "audit gate could not run: %s" % e
        if proc.returncode != 0:
            return ("audit gate failed (rc %d): %s"
                    % (proc.returncode,
                       proc.stderr.decode("utf-8", "replace").strip()[:400]))
        try:
            sites = json.loads(proc.stdout.decode("utf-8", "replace"))["sites"]
        except (ValueError, KeyError) as e:
            return "audit gate output unparseable: %s" % e
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    violations = [
        s for s in sites
        if s.get("kind") in _AUDIT_REJECT_KINDS
        or (s.get("kind") == "coercion" and s.get("brand_to_brand"))
    ]
    if not violations:
        return None
    return ("audit gate rejected program (not audit-clean): "
            + "; ".join("%s '%s' at line %s"
                        % (s.get("kind"), s.get("name"),
                           (s.get("loc") or {}).get("start_line", "?"))
                        for s in violations))


def _gate_or_none(program: str) -> Optional["ExecResult"]:
    reason = audit_gate(program)
    if reason is None:
        return None
    return ExecResult(False, error=reason,
                      raw={"ok": False, "errors": [reason],
                           "audit_rejected": True})


def _normalize_mocks(mocks: Dict[str, Any]) -> Dict[str, List[Dict]]:
    """Coerce the caller's mocks dict into the CLI's on-disk format.

    The CLI expects each tool name -> a JSON ARRAY of response entries, each
    entry being {"ok": <value>} or {"error": "<msg>"}, consumed in call order.

    Accepted caller forms per tool, for convenience:
      - {"ok": v} / {"error": m}            -> wrapped in a one-element list
      - [ {"ok": v}, {"error": m}, ... ]    -> a response sequence, used as-is
      - a list of already-wrapped entries   -> used as-is
      - any other bare value v              -> treated as {"ok": v}
    """
    out: Dict[str, List[Dict]] = {}
    for name, spec in mocks.items():
        out[name] = _coerce_responses(spec)
    return out


def _coerce_responses(spec: Any) -> List[Dict]:
    if isinstance(spec, list):
        # A sequence of responses. Wrap any bare values defensively.
        return [_coerce_one(entry) for entry in spec]
    # A single response (dict envelope or bare value).
    return [_coerce_one(spec)]


def _coerce_one(entry: Any) -> Dict:
    if isinstance(entry, dict) and ("ok" in entry or "error" in entry):
        return entry
    # Bare value -> success envelope.
    return {"ok": entry}


def run(program: str, mocks: Dict[str, Any], fuel: Optional[int] = None) -> ExecResult:
    """Execute `program` with `mocks`, returning an ExecResult.

    Writes the program to a temp .ltool file and the mocks to a temp .json file
    in the CLI's `--mocks` format, runs `main.exe --json --mocks <m> <prog>`,
    and parses the result.

    mocks maps tool name -> canned response. A value may be a single response
    ({"ok": v} / {"error": m} / a bare value) or a LIST of responses consumed in
    call order (the CLI's per-tool response queue).

    fuel, if given, is forwarded as --fuel; note the CLI ignores --fuel when
    --mocks is supplied (it prints a warning to stderr), so it is effectively a
    no-op for mocked runs and is accepted only for interface completeness.
    """
    rejected = _gate_or_none(program)
    if rejected is not None:
        return rejected
    prog_fd, prog_path = tempfile.mkstemp(suffix=".ltool")
    mock_fd, mock_path = tempfile.mkstemp(suffix=".json")
    try:
        with os.fdopen(prog_fd, "w", encoding="utf-8") as fh:
            fh.write(program)
        with os.fdopen(mock_fd, "w", encoding="utf-8") as fh:
            json.dump(_normalize_mocks(mocks), fh)

        cmd = [CLI, "--json", "--mocks", mock_path]
        if fuel is not None:
            cmd += ["--fuel", str(int(fuel))]
        cmd.append(prog_path)

        try:
            proc = subprocess.run(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=120,
            )
        except (OSError, subprocess.TimeoutExpired) as e:
            return ExecResult(False, error="CLI invocation failed: %s" % e,
                              raw={"ok": False, "errors": [str(e)]})

        out = proc.stdout.decode("utf-8", "replace").strip()
        try:
            detail = json.loads(out)
        except ValueError:
            stderr = proc.stderr.decode("utf-8", "replace").strip()
            return ExecResult(
                False,
                error="Unparseable CLI output: %s%s"
                      % (out[:400], (" / " + stderr[:400]) if stderr else ""),
                raw={"ok": False, "errors": [out]},
            )

        if detail.get("ok"):
            # A successful exec carries "value"; a successful typecheck-only run
            # would not, but run() always evaluates, so value should be present.
            return ExecResult(True, value=detail.get("value"), raw=detail)

        errs = detail.get("errors") or ["unknown error"]
        if isinstance(errs, list):
            msg = "; ".join(str(e) for e in errs)
        else:
            msg = str(errs)
        return ExecResult(False, error=msg, raw=detail)
    finally:
        for p in (prog_path, mock_path):
            try:
                os.unlink(p)
            except OSError:
                pass


class ToolError(Exception):
    """Raise inside a real-tool callable to signal a tool error to the program.

    The message is forwarded over the bridge as {"id":N,"error":<msg>}, which
    the λ-RTool program observes as the Err arm of the tool's Result. (Any other
    exception type is also caught and treated as a tool error, so this class is
    only a convenience for explicit, message-controlled failures.)
    """


def _drain(stream, sink):
    """Background reader that accumulates a binary stream into a list of bytes."""
    try:
        for chunk in iter(lambda: stream.read(4096), b""):
            sink.append(chunk)
    except (OSError, ValueError):
        pass


def run_real(
    program: str,
    tools: Dict[str, Callable[..., Any]],
    fuel: Optional[int] = None,
    timeout: Optional[float] = 120.0,
) -> ExecResult:
    """Execute `program` with REAL tools over the CLI's `--serve-tools` bridge.

    `tools` maps a tool name to a Python callable. When the program invokes that
    tool, the callable is applied to the decoded argument(s) (the single λ-RTool
    argument value, JSON-decoded to a Python object) and its return value is sent
    back as the tool result. Raising from the callable (ToolError or anything
    else) signals a tool error, which the program sees as the tool's Err arm.

    `fuel`, if given (> 0), is forwarded as --fuel and bounds total evaluation
    steps; tool calls over the bridge run under the same fuel accounting.

    `timeout` is a wall-clock bound (seconds) on the WHOLE bridge session,
    covering host-tool execution time too (unlike fuel, which only counts
    evaluation steps). On expiry the CLI is terminated (then killed) and an
    ok=False "timed out" ExecResult is returned. None disables the bound.

    Threading contract: tool callables are invoked (serially) on an internal
    bridge thread, not the caller's thread, so the timeout can bound a hung
    callable. Thread-affine resources (e.g. a sqlite3 connection created on
    the caller's thread with check_same_thread=True) must be made shareable.

    Returns an ExecResult shaped exactly like run(): ok/value on success, or
    ok=False/error on a type error, runtime error (incl. a Pattern/taint
    refinement violation at a tool boundary), or process failure.
    """
    rejected = _gate_or_none(program)
    if rejected is not None:
        return rejected
    prog_fd, prog_path = tempfile.mkstemp(suffix=".ltool")
    try:
        with os.fdopen(prog_fd, "w", encoding="utf-8") as fh:
            fh.write(program)

        cmd = [CLI, "--json", "--serve-tools"]
        if fuel is not None and int(fuel) > 0:
            cmd += ["--fuel", str(int(fuel))]
        cmd.append(prog_path)

        try:
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
        except OSError as e:
            return ExecResult(False, error="CLI invocation failed: %s" % e,
                              raw={"ok": False, "errors": [str(e)]})

        # Drain stderr concurrently so a chatty CLI can't deadlock on a full pipe.
        err_chunks: List[bytes] = []
        err_thread = threading.Thread(
            target=_drain, args=(proc.stderr, err_chunks), daemon=True)
        err_thread.start()

        # The bridge loop runs on a worker thread so a wall-clock deadline can
        # bound it even when it is stuck inside a hanging HOST tool callable
        # (which terminating the child would not unblock). state is written
        # only by the worker and read only after join.
        state: Dict[str, Any] = {"final": None, "loop_error": None}

        def _bridge_loop():
            try:
                for raw_line in proc.stdout:
                    line = raw_line.decode("utf-8", "replace").strip()
                    if not line:
                        continue
                    try:
                        msg = json.loads(line)
                    except ValueError:
                        state["loop_error"] = "Unparseable CLI line: %s" % line[:400]
                        return
                    if isinstance(msg, dict) and msg.get("type") == "tool_call":
                        reply = _dispatch_tool_call(msg, tools)
                        proc.stdin.write((json.dumps(reply) + "\n").encode("utf-8"))
                        proc.stdin.flush()
                    else:
                        # First non-request line is the program result envelope.
                        state["final"] = msg if isinstance(msg, dict) else {
                            "ok": False,
                            "errors": ["CLI emitted non-object result: %s" % line[:400]]}
                        return
            except (OSError, ValueError) as e:
                state["loop_error"] = "Bridge I/O error: %s" % e

        loop_thread = threading.Thread(target=_bridge_loop, daemon=True)
        loop_thread.start()
        loop_thread.join(timeout if timeout and timeout > 0 else None)
        timed_out = loop_thread.is_alive()
        if timed_out:
            # Deadline expired: kill the CLI. That unblocks a pipe-stuck loop;
            # a loop stuck in a hanging host callable stays stuck, but it is a
            # daemon thread and we stop waiting on it.
            try:
                proc.terminate()
            except OSError:
                pass
            loop_thread.join(timeout=2)
        try:
            proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        err_thread.join(timeout=5)

        stderr = b"".join(err_chunks).decode("utf-8", "replace").strip()

        if timed_out:
            return ExecResult(False,
                error="execution timed out after %ss" % timeout,
                raw={"ok": False,
                     "errors": ["execution timed out after %ss" % timeout]})

        final: Optional[Dict[str, Any]] = state["final"]
        loop_error: Optional[str] = state["loop_error"]
        if loop_error is not None:
            return ExecResult(False,
                error="%s%s" % (loop_error,
                                (" / " + stderr[:400]) if stderr else ""),
                raw={"ok": False, "errors": [loop_error]})

        if final is None:
            return ExecResult(False,
                error="CLI produced no result%s"
                      % ((": " + stderr[:400]) if stderr else ""),
                raw={"ok": False, "errors": [stderr or "no output"]})

        if final.get("ok"):
            return ExecResult(True, value=final.get("value"), raw=final)

        errs = final.get("errors") or ["unknown error"]
        if isinstance(errs, list):
            emsg = "; ".join(str(e) for e in errs)
        else:
            emsg = str(errs)
        return ExecResult(False, error=emsg, raw=final)
    finally:
        try:
            os.unlink(prog_path)
        except OSError:
            pass


def _dispatch_tool_call(msg: Dict[str, Any],
                        tools: Dict[str, Callable[..., Any]]) -> Dict[str, Any]:
    """Apply the host callable for a tool_call request, building the reply dict.

    The reply always echoes the request "id" so the CLI can correlate it. A
    missing tool, or any exception from the callable, becomes an {"error": ...}
    reply (the program observes the tool's Err arm).
    """
    req_id = msg.get("id")
    name = msg.get("tool")
    args = msg.get("args")
    if not isinstance(args, list):
        args = [args]
    fn = tools.get(name)
    if fn is None:
        return {"id": req_id, "error": "no host tool registered for '%s'" % name}
    try:
        result = fn(*args)
    except ToolError as e:
        return {"id": req_id, "error": str(e)}
    except Exception as e:  # noqa: BLE001 - any failure is a tool error
        return {"id": req_id, "error": "%s: %s" % (type(e).__name__, e)}
    return {"id": req_id, "ok": result}
