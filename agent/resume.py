"""Crash-resumable execution for the memlambda agent (intent log + barrier).

The agent must survive its own death mid-task without duplicating external
writes or silently losing acknowledged state. This module implements the
T2.1 design (docs/plans/IMPROVEMENTS.md): every Write-effect tool call is
bracketed by durable *intent* and *outcome* records committed to neodymem
(whose mutating RPCs are fsynced through the append-only log before they
return, so each ack is a write barrier) plus an fsync'd agent-side journal
holding the content the daemon's wire cannot return (program source, step
results), verified against daemon-committed SHA-256 hashes on resume.

Protocol per Write-effect step k (args hash h):

  commit stepIntent(ep, k, h)     -- durable once acked
  commit stepReached(ep, k)       -- durable once acked   } write barrier
  <issue the external call>
  journal result (fsync)
  commit stepOutcome(ep, k, sha(result))
  commit stepClosed(ep, k)

Because the external call is issued only after BOTH pre-call acks, a crash
leaves exactly one of: no trace (call never made; safe re-run), intent
without outcome (call may or may not have happened; re-issue with the same
idempotency key iff the tool declares support, else fail with the exact
step cited), or a closed step (skip it, feeding the recorded result back to
the program). The idempotency key is a pure function of
(episode, step, args-hash), so a resumed process re-derives it without
needing to read anything back.

Divergence guard: a resumed program re-executes from the top, so Read-effect
tools run again and may answer differently. If replay reaches write step k
with args whose hash differs from the recorded intent, the run aborts with
a receipt; never re-issues, never guesses.

Fluent vocabulary (all committed via remember_proposition, presence-checked
via holds_now with fully-known args): stepIntent(ep, k, h) / stepReached(ep,
k) / stepOutcome(ep, k, h) / stepClosed(ep, k) / programCommitted(ep, sha).

Python 3.9 compatible, standard library only.
"""

import hashlib
import json
import os
import tempfile
from typing import Any, Callable, Dict, List, Optional, Tuple

from neodymem_client import NeodymemClient


def sha256_json(obj: Any) -> str:
    """Canonical content hash: SHA-256 of the sorted-key compact JSON form."""
    blob = json.dumps(obj, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode("utf-8")).hexdigest()


class ResumeAbort(Exception):
    """The run cannot continue safely; the message is the receipt.

    Raised inside a wrapped tool callable (so it surfaces through the
    bridge), and recorded on the ledger so the supervisor can distinguish
    a safety abort from an ordinary tool failure after run_real returns.
    """


# ----------------------------------------------------------------------
# Journal: fsync'd content sidecar, hash-anchored to the daemon
# ----------------------------------------------------------------------

class Journal:
    """Per-episode content journal under ``<substrate_dir>.journal/``.

    Holds what the daemon's wire cannot return (program source, step
    results); every blob's SHA-256 is committed to the daemon, so on
    resume the journal is *verified* content, never trusted content.
    Writes are atomic (temp file + fsync + rename + directory fsync).
    """

    def __init__(self, journal_dir: str, episode_id: str):
        self.dir = journal_dir
        self.path = os.path.join(journal_dir, episode_id + ".json")
        self.data: Dict[str, Any] = {"steps": {}}

    @classmethod
    def load(cls, journal_dir: str, episode_id: str) -> "Journal":
        j = cls(journal_dir, episode_id)
        try:
            with open(j.path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict):
                j.data = data
                j.data.setdefault("steps", {})
        except (OSError, ValueError):
            pass  # absent or corrupt: resume logic treats content as lost
        return j

    def save(self) -> None:
        os.makedirs(self.dir, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=self.dir, suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(self.data, fh)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.path)
            dfd = os.open(self.dir, os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass

    def set_program(self, task: str, program: str) -> str:
        sha = sha256_json(program)
        self.data["task"] = task
        self.data["program"] = program
        self.data["program_sha"] = sha
        self.save()
        return sha

    def set_step(self, step: int, outcome: Dict[str, Any]) -> str:
        """Record a step outcome ({"ok": value} or {"error": msg}); returns
        its content hash."""
        self.data["steps"][str(step)] = outcome
        self.save()
        return sha256_json(outcome)

    def get_step(self, step: int) -> Optional[Dict[str, Any]]:
        rec = self.data["steps"].get(str(step))
        return rec if isinstance(rec, dict) else None


# ----------------------------------------------------------------------
# The ledger: barrier, resume decisions, tool wrapping
# ----------------------------------------------------------------------

class StepLedger:
    """Durable intent/outcome bracketing for one episode's execution.

    Owns its own daemon connection: tool callables run on run_real's
    bridge thread, and NeodymemClient is not thread-safe, so sharing the
    agent's connection would race.

    ``write_tools`` maps each Write-effect tool name to its declared
    idempotency mode: "key" (the tool dedups on an idempotency key, so an
    in-doubt call may be re-issued with the same key) or "none" (an
    in-doubt call is unresolvable: the run aborts with a receipt).
    Tools not named are treated as effect-free and pass through unwrapped.
    """

    def __init__(self, socket_path: str, episode_id: str, journal: Journal,
                 write_tools: Dict[str, str]):
        self.episode_id = episode_id
        self.journal = journal
        self.write_tools = dict(write_tools)
        for name, mode in self.write_tools.items():
            if mode not in ("key", "none"):
                raise ValueError("write_tools[%r]: unknown idempotency mode %r"
                                 % (name, mode))
        self.step = 0                      # ordinal of write-effect calls
        self.abort_reason: Optional[str] = None
        self.resumed_steps: List[int] = []  # steps skipped or re-issued
        self.client = NeodymemClient(socket_path)
        # Test seam: {"after_intent"|"after_effect"|"after_outcome": fn}
        # invoked at the named barrier points (kill-test harness only).
        self.test_hooks: Dict[str, Callable[[int], None]] = {}

    def close(self) -> None:
        self.client.close()

    # -- fluent helpers ----------------------------------------------------

    def _args(self, step: int, h: Optional[str] = None) -> List[Dict[str, Any]]:
        args = [{"kind": "id", "value": self.episode_id},
                {"kind": "int", "value": str(step)}]
        if h is not None:
            args.append({"kind": "string", "value": h})
        return args

    def _commit(self, predicate: str, step: int, h: Optional[str],
                utterance: str) -> None:
        """Commit one bracketing fluent; returning means it is fsync'd."""
        self.client.remember_proposition(
            {"kind": "holds",
             "fluent": {"predicate": predicate, "args": self._args(step, h)}},
            utterance=utterance)

    def _holds(self, predicate: str, step: int, h: Optional[str] = None) -> bool:
        pattern = {"predicate": predicate, "args": self._args(step, h)}
        return self.client.holds_now(pattern).get("value") is not None

    # -- program checkpoint -------------------------------------------------

    def checkpoint_program(self, task: str, program: str) -> None:
        """Journal the program source and durably anchor its hash.

        Returning means the programCommitted ack arrived: execution may
        begin. A crash before this leaves no chance any tool ran.
        """
        sha = self.journal.set_program(task, program)
        self.client.remember_proposition(
            {"kind": "holds",
             "fluent": {"predicate": "programCommitted",
                        "args": [{"kind": "id", "value": self.episode_id},
                                 {"kind": "string", "value": sha}]}},
            utterance="program checkpoint for episode %s" % self.episode_id)

    def program_committed(self, sha: str) -> bool:
        pattern = {"predicate": "programCommitted",
                   "args": [{"kind": "id", "value": self.episode_id},
                            {"kind": "string", "value": sha}]}
        return self.client.holds_now(pattern).get("value") is not None

    # -- the barrier --------------------------------------------------------

    def intent_key(self, step: int, args_hash: str) -> str:
        """Idempotency key: a pure function of (episode, step, args-hash),
        so a resumed process re-derives it instead of reading it back."""
        raw = "%s:%d:%s" % (self.episode_id, step, args_hash)
        return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:32]

    def _hook(self, name: str, step: int) -> None:
        fn = self.test_hooks.get(name)
        if fn is not None:
            fn(step)

    def _abort(self, step: int, reason: str) -> "ResumeAbort":
        receipt = ("cannot safely resume episode %s at write step %d: %s"
                   % (self.episode_id, step, reason))
        self.abort_reason = receipt
        return ResumeAbort(receipt)

    def _issue(self, step: int, fn: Callable[..., Any],
               args: Tuple, key: Optional[str]) -> Any:
        """Issue the external call and durably record its outcome. The
        outcome (success or error) is journaled and hash-anchored either
        way: an error reply is still an external interaction that must not
        be silently repeated as if it never happened."""
        try:
            result = fn(*args, idempotency_key=key) if key is not None \
                else fn(*args)
            outcome: Dict[str, Any] = {"ok": result}
        except ResumeAbort:
            raise
        except Exception as e:  # noqa: BLE001 - becomes the tool's Err arm
            outcome = {"error": "%s: %s" % (type(e).__name__, e)}
        self._hook("after_effect", step)
        h_out = self.journal.set_step(step, outcome)
        self._commit("stepOutcome", step, h_out,
                     "step %d outcome recorded" % step)
        self._hook("after_outcome", step)
        self._commit("stepClosed", step, None, "step %d closed" % step)
        return self._deliver(outcome)

    @staticmethod
    def _deliver(outcome: Dict[str, Any]):
        from executor import ToolError
        if "error" in outcome:
            raise ToolError(str(outcome["error"]))
        return outcome.get("ok")

    def guarded_call(self, tool: str, fn: Callable[..., Any], args: Tuple) -> Any:
        """One Write-effect call through the intent log. Handles the fresh
        path and every resume case with the same decision table."""
        if self.abort_reason is not None:
            # Once aborted, no further external call may be issued.
            raise ResumeAbort(self.abort_reason)
        self.step += 1
        step = self.step
        idem = self.write_tools[tool]
        h = sha256_json([tool, list(args)])
        key = self.intent_key(step, h) if idem == "key" else None

        if self._holds("stepClosed", step):
            # The call completed before a crash; reproduce it, don't repeat it.
            if not self._holds("stepIntent", step, h):
                raise self._abort(step, "replay diverged: recorded intent for "
                                        "this step does not match the re-"
                                        "executed arguments of tool '%s'" % tool)
            rec = self.journal.get_step(step)
            if rec is not None and self._holds("stepOutcome", step,
                                               sha256_json(rec)):
                self.resumed_steps.append(step)
                return self._deliver(rec)
            if idem == "key":
                # Result content lost; the key makes a re-issue safe.
                self.resumed_steps.append(step)
                return self._issue(step, fn, args, key)
            raise self._abort(step, "the call to '%s' completed but its "
                                    "recorded result is unrecoverable and the "
                                    "tool declares no idempotency" % tool)

        if self._holds("stepReached", step):
            # Intent is durable but the step never closed: the call is in
            # doubt, unless the outcome commit itself made it (a crash in
            # the gap before stepClosed), in which case the verified result
            # is reproducible and nothing needs re-issuing.
            if not self._holds("stepIntent", step, h):
                raise self._abort(step, "replay diverged: recorded intent for "
                                        "this step does not match the re-"
                                        "executed arguments of tool '%s'" % tool)
            rec = self.journal.get_step(step)
            if rec is not None and self._holds("stepOutcome", step,
                                               sha256_json(rec)):
                self._commit("stepClosed", step, None,
                             "step %d closed (on resume)" % step)
                self.resumed_steps.append(step)
                return self._deliver(rec)
            if idem == "key":
                self.resumed_steps.append(step)
                return self._issue(step, fn, args, key)
            raise self._abort(step, "an earlier run recorded intent to call "
                                    "'%s' and may or may not have done so; "
                                    "the tool declares no idempotency" % tool)

        # Fresh step. (A stepIntent without stepReached; crash between the
        # two pre-call acks; lands here; the call was provably never made,
        # and re-committing the same fluent is benign under multi-support.)
        self._commit("stepIntent", step, h,
                     "intent: step %d calls %s" % (step, tool))
        self._commit("stepReached", step, None,
                     "step %d reached the write barrier" % step)
        self._hook("after_intent", step)
        return self._issue(step, fn, args, key)

    # -- tool wrapping -------------------------------------------------------

    def wrap_tools(self, tools: Dict[str, Callable[..., Any]]
                   ) -> Dict[str, Callable[..., Any]]:
        """Wrap the Write-effect tools with the barrier; pass the rest through.

        Tools declaring idempotency "key" are invoked with an extra
        ``idempotency_key=`` keyword; their implementation forwards it to
        the external system (e.g. an Idempotency-Key header).
        """
        unknown = set(self.write_tools) - set(tools)
        if unknown:
            raise ValueError("write_tools declares tools not provided: %s"
                             % sorted(unknown))
        wrapped: Dict[str, Callable[..., Any]] = {}
        for name, fn in tools.items():
            if name in self.write_tools:
                def make(nm, f):
                    return lambda *a: self.guarded_call(nm, f, a)
                wrapped[name] = make(name, fn)
            else:
                wrapped[name] = fn
        return wrapped
