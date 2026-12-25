"""Supervisor: the always-on half of memd (docs/plans/AGENT.md A3 + A5).

Standing tasks are BELIEFS, not supervisor state. ``StandingStore.add``
commits a ``standingTask`` proposition whose recallable utterance carries
the task text and interval, plus a ``standingDue`` fluent holding the next
absolute due time; every schedule change flows through the normal event
API (retract the old due, commit the new one), so scheduler state survives
process death WITH receipts; ``why`` on a superseded due record answers
with the reschedule reason. The supervisor process holds only
reconstructible runtime state: on start it recovers interrupted episodes
(``resume_interrupted``) and rebuilds the task table from memory.

Failure policy (AGENT.md §2): after ``pause_after`` consecutive failures a
task is PAUSED by committing a ``standingPaused`` proposition whose
utterance is the reason. A paused task stops running but stays listed;
``standing resume`` retracts the pause (the receipt survives in ``why``).
Nothing is silently dropped; every give-up is an episode outcome plus a
durable pause record, and an exception out of ``handle_task`` (LLM driver
down, daemon hiccup) is a recorded failure, never a dead loop.

Clock design (AGENT.md A3): triggers consult a ``Clock``; demo/test
acceleration speeds up ONLY the supervisor's clock; daemon commits keep
real timestamps and real append order. Next-due values are absolute times
computed via the Clock, so accelerated and real frames interoperate (an
accelerated clock starts at the real epoch and advances faster).

One supervisor per workspace: a heartbeat lease file
(``<substrate>.lease``) names the owning pid each tick and is removed on
clean shutdown, which is how ``memd doctor`` tells a live supervisor's
open episodes from orphans (A6).

Python 3.9 compatible, standard library only.
"""

import hashlib
import json
import os
import re
import tempfile
import time
from typing import Any, Callable, Dict, List, Optional, Tuple


# ----------------------------------------------------------------------
# Clock
# ----------------------------------------------------------------------

class Clock:
    """Wall-clock time. The supervisor consults nothing else for triggers."""

    def now(self) -> float:
        return time.time()

    def sleep(self, seconds: float) -> None:
        time.sleep(seconds)


class AccelClock(Clock):
    """A clock that advances ``factor``x faster than wall time, starting at
    the real epoch. Absolute due times written under acceleration run
    ahead of wall time by the simulated span, so a later real-time
    supervisor would sit on them for hours; :meth:`Supervisor.start`
    heals any due beyond one interval instead."""

    def __init__(self, factor: float):
        self.factor = float(factor)
        self._t0 = time.time()

    def now(self) -> float:
        return self._t0 + (time.time() - self._t0) * self.factor

    def sleep(self, seconds: float) -> None:
        time.sleep(max(0.0, seconds / self.factor))


_EVERY_RE = re.compile(r"^(\d+)\s*(s|m|h|d)?$")
_UNIT_S = {"s": 1, "m": 60, "h": 3600, "d": 86400}


def parse_every(text: str) -> int:
    """'90' / '90s' / '5m' / '2h' / '1d' -> seconds."""
    m = _EVERY_RE.match(text.strip())
    if not m:
        raise ValueError("--every expects e.g. 30s / 5m / 2h, got %r" % text)
    every_s = int(m.group(1)) * _UNIT_S[m.group(2) or "s"]
    if every_s <= 0:
        # An every-0 task would refire on every tick forever; an
        # unthrottled loop of real tool runs is never what was meant.
        raise ValueError("--every must be positive, got %r" % text)
    return every_s


# ----------------------------------------------------------------------
# Lease (A6): one supervisor per workspace
# ----------------------------------------------------------------------

# A heartbeat older than this means the owning process is gone (or its
# heartbeats are failing, which reads the same from outside). A live pid
# alone is not proof of life: pids get recycled.
LEASE_FRESH_S = 600.0


def lease_state(lease_path: str) -> Tuple[Optional[int], str]:
    """Judge a lease file: ``(pid, state)`` with state ``"none"`` (no
    readable lease), ``"live"`` (pid alive AND heartbeat fresh) or
    ``"stale"`` (pid gone, or heartbeat older than ``LEASE_FRESH_S``;
    ``os.kill(pid, 0)`` answers for a recycled pid too)."""
    try:
        with open(lease_path, "r", encoding="utf-8") as fh:
            rec = json.load(fh)
        pid = int(rec.get("pid"))
        ts = float(rec.get("ts") or 0.0)
    except (OSError, ValueError, TypeError):
        return None, "none"
    try:
        os.kill(pid, 0)
    except OSError:
        return pid, "stale"
    if time.time() - ts > LEASE_FRESH_S:
        return pid, "stale"
    return pid, "live"


# ----------------------------------------------------------------------
# Durable standing-task table
# ----------------------------------------------------------------------

_UTTER_RE = re.compile(r"^standing task: (.*) \(every (\d+)s\)$")


class StandingStore:
    """The standing-task table, durable in the agent's memory.

    Existence, schedule, and pause state are daemon-committed propositions
    (``standingTask`` / ``standingDue`` / ``standingPaused``) recorded in
    the agent's sidecar index like any other belief. Run counters live in
    a small atomic sidecar (``<substrate>.standing.json``) and rebuild as
    zeros if lost; they are bookkeeping, not truth.
    """

    def __init__(self, agent):
        self.agent = agent
        self.counters_path = agent.substrate_dir + ".standing.json"
        self.counters: Dict[str, Dict[str, Any]] = {}
        try:
            with open(self.counters_path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict):
                self.counters = data
        except (OSError, ValueError):
            pass  # counters are rebuildable bookkeeping

    def _save_counters(self) -> None:
        d = os.path.dirname(self.counters_path) or "."
        fd, tmp = tempfile.mkstemp(dir=d, suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(self.counters, fh)
            os.replace(tmp, self.counters_path)
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass

    # -- proposition plumbing (same idiom as agent.revise_propositions) --

    def _scan(self, predicate: str):
        """Live indexed propositions of ``predicate`` as
        (memory_id, [arg values], utterance) rows."""
        rows = []
        for mid, rec in self.agent._index.items():
            prop = rec.get("proposition") or {}
            f = prop.get("fluent") or {}
            if prop.get("kind") == "holds" and f.get("predicate") == predicate:
                args = [a.get("value") for a in (f.get("args") or [])]
                rows.append((mid, args, rec.get("utterance") or ""))
        return rows

    def _commit(self, predicate: str, args: List[str], utterance: str) -> str:
        prop = {"kind": "holds",
                "fluent": {"predicate": predicate,
                           "args": [{"kind": "id" if i == 0 else "string",
                                     "value": a}
                                    for i, a in enumerate(args)]}}
        resp = self.agent.client.remember_proposition(prop,
                                                      utterance=utterance)
        mid = resp["memory_id"]
        self.agent._record_index(mid, utterance, prop)
        return mid

    def _retract(self, mid: str, reason: str) -> None:
        self.agent.client.retract(mid, reason=reason)
        self.agent._index.pop(mid, None)
        self.agent._save_index()

    # -- verbs -----------------------------------------------------------

    def add(self, text: str, every_s: int, now: float) -> str:
        """Commit a standing task; returns its id. Due immediately."""
        digest = hashlib.sha256(text.encode("utf-8")).hexdigest()
        existing = {a[0]: u for _, a, u in self._scan("standingTask") if a}
        # 8 hex chars is the human-facing id; if it is taken by a task
        # with DIFFERENT text (hash collision), take more of the digest
        # rather than refusing the add with a misleading "already exists".
        width = 8
        slug = "st_" + digest[:width]
        while slug in existing and not existing[slug].startswith(
                "standing task: %s (every " % text):
            width += 4
            slug = "st_" + digest[:width]
        if slug in existing:
            raise ValueError("standing task %s already exists (%r)"
                             % (slug, text))
        utter = "standing task: %s (every %ds)" % (text, every_s)
        self._commit("standingTask", [slug, str(int(every_s))], utter)
        self.set_due(slug, now, note="first occurrence")
        self.counters[slug] = {"runs": 0, "failures": 0, "streak": 0,
                               "last": None}
        self._save_counters()
        return slug

    def set_due(self, slug: str, ts: float,
                note: str = "next occurrence scheduled") -> None:
        for mid, args, _ in self._scan("standingDue"):
            if args and args[0] == slug:
                self._retract(mid, "superseded: " + note)
        stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(ts))
        self._commit("standingDue", [slug, "%.3f" % ts],
                     "standing task %s next due at %s (clock)"
                     % (slug, stamp))

    def pause(self, slug: str, reason: str) -> str:
        return self._commit("standingPaused", [slug],
                            "standing task %s paused: %s" % (slug, reason))

    def resume(self, slug: str) -> bool:
        """Retract the pause (receipt survives in why). False if not paused."""
        found = False
        for mid, args, _ in self._scan("standingPaused"):
            if args and args[0] == slug:
                self._retract(mid, "resumed by user")
                found = True
        return found

    def remove(self, slug: str, reason: str) -> bool:
        found = False
        for pred in ("standingTask", "standingDue", "standingPaused"):
            for mid, args, _ in self._scan(pred):
                if args and args[0] == slug:
                    self._retract(mid, reason)
                    found = found or pred == "standingTask"
        self.counters.pop(slug, None)
        self._save_counters()
        return found

    def record_run(self, slug: str, ok: bool, reason: str) -> int:
        """Update counters; returns the consecutive-failure streak."""
        c = self.counters.setdefault(slug, {"runs": 0, "failures": 0,
                                            "streak": 0, "last": None})
        c["runs"] += 1
        if ok:
            c["streak"] = 0
        else:
            c["failures"] += 1
            c["streak"] += 1
        c["last"] = ("ok: " if ok else "FAIL: ") + reason[:200]
        self._save_counters()
        return c["streak"]

    def list(self) -> List[Dict[str, Any]]:
        due = {a[0]: float(a[1])
               for _, a, _ in self._scan("standingDue") if len(a) >= 2}
        paused: Dict[str, Dict[str, str]] = {}
        for mid, a, utt in self._scan("standingPaused"):
            if a:
                paused[a[0]] = {"memory_id": mid, "reason": utt}
        rows = []
        for mid, args, utt in self._scan("standingTask"):
            if len(args) < 2:
                continue
            slug = args[0]
            m = _UTTER_RE.match(utt)
            c = self.counters.get(slug) or {}
            rows.append({"id": slug, "memory_id": mid,
                         "task": m.group(1) if m else utt,
                         "every_s": int(args[1]),
                         "due": due.get(slug),
                         "paused": paused.get(slug),
                         "runs": c.get("runs", 0),
                         "failures": c.get("failures", 0),
                         "streak": c.get("streak", 0),
                         "last": c.get("last")})
        rows.sort(key=lambda r: r["id"])
        return rows


# ----------------------------------------------------------------------
# The supervisor loop
# ----------------------------------------------------------------------

class Supervisor:
    """Run standing tasks when due, forever (or for a bounded test window).

    Each due task runs through the FULL agent loop (recall, skill reuse,
    synthesis fallback, crash-resumable execution, promotion), so a
    standing task enjoys every guarantee a one-shot ``memd task`` does.
    """

    def __init__(self, agent, tools: Dict[str, Callable[..., Any]],
                 write_tools: Optional[Dict[str, str]] = None,
                 clock: Optional[Clock] = None, pause_after: int = 3,
                 poll_s: float = 2.0,
                 on_event: Optional[Callable[[Dict[str, Any]], None]] = None):
        self.agent = agent
        self.tools = tools
        self.write_tools = write_tools or {}
        self.clock = clock or Clock()
        self.pause_after = pause_after
        self.poll_s = poll_s
        self.on_event = on_event
        self.store = StandingStore(agent)
        self.lease_path = agent.substrate_dir + ".lease"
        self.resumed: List[Dict[str, Any]] = []
        self._stop = False
        self._started = False

    def stop(self) -> None:
        """Request a graceful stop (finishes the task in flight)."""
        self._stop = True

    # -- lease (A6: how doctor tells live supervision from orphans) ------

    def _heartbeat(self, tick: int) -> None:
        try:
            with open(self.lease_path, "w", encoding="utf-8") as fh:
                json.dump({"pid": os.getpid(), "ts": time.time(),
                           "tick": tick}, fh)
        except OSError:
            pass  # lease is advisory; the intent log is the safety net

    def _clear_lease(self) -> None:
        try:
            os.unlink(self.lease_path)
        except OSError:
            pass

    # -- lifecycle --------------------------------------------------------

    def start(self) -> List[Dict[str, Any]]:
        """Recover episodes a dead incarnation left open, before any new
        run; the standing-task table itself needs no rebuild call, it is
        read live from memory each tick."""
        self.resumed = self.agent.resume_interrupted(
            self.tools, write_tools=self.write_tools)
        # Heal dues written by a faster clock frame: an --accel run
        # stores absolute times hours ahead of wall clock, which would
        # silently defer an every-5m task for hours here. No legitimate
        # due exceeds now + every.
        now = self.clock.now()
        for st in self.store.list():
            if st["due"] is not None and st["due"] > now + st["every_s"]:
                self.store.set_due(st["id"], now + st["every_s"])
        self._started = True
        return self.resumed

    def tick(self) -> List[Dict[str, Any]]:
        """Run every unpaused task whose due time has arrived."""
        now = self.clock.now()
        events = []
        for st in self.store.list():
            if self._stop:
                break
            if st["paused"] is not None:
                continue
            # A task with no due record (crash between the task commit and
            # the first due commit) is due immediately.
            if st["due"] is not None and st["due"] > now:
                continue
            events.append(self._run_one(st))
        return events

    def _run_one(self, st: Dict[str, Any]) -> Dict[str, Any]:
        ev = {"id": st["id"], "task": st["task"], "ok": False, "reason": "",
              "episode_id": None, "skill_used": None, "paused": None,
              "clock": self.clock.now()}
        # Claim the occurrence BEFORE running: a crash mid-task then leaves
        # a future due, so the next incarnation resumes the interrupted
        # episode (exactly-once, via the intent log) instead of also
        # re-running the slot. A crash before record_run below costs only
        # a counter update, never an extra run.
        self.store.set_due(st["id"], self.clock.now() + st["every_s"],
                           note="occurrence claimed by this run")
        try:
            res = self.agent.handle_task(st["task"], tools=self.tools,
                                         write_tools=self.write_tools)
            ev["ok"] = bool(res.ok)
            ev["episode_id"] = res.episode_id
            ev["skill_used"] = res.skill_used
            if res.ok:
                ev["reason"] = "value=%r" % (res.value,)
            elif res.exec_result is not None and res.exec_result.error:
                ev["reason"] = res.exec_result.error
            else:
                ev["reason"] = ("synthesis did not produce a runnable "
                                "program")
        except Exception as e:  # noqa: BLE001; a task must not kill the loop
            # handle_task already closed its episode (Aborted) on the way
            # out; record the failure (LLM driver down, daemon hiccup...)
            # so the pause policy sees it. Nothing is silently dropped.
            ev["reason"] = "run raised: %s" % e
        streak = self.store.record_run(st["id"], ev["ok"], ev["reason"])
        if not ev["ok"] and streak >= self.pause_after:
            reason = ("%d consecutive failures; last: %s"
                      % (streak, ev["reason"][:200]))
            self.store.pause(st["id"], reason)
            ev["paused"] = reason
        if self.on_event:
            self.on_event(ev)
        return ev

    def run(self, max_ticks: Optional[int] = None,
            run_for: Optional[float] = None) -> Dict[str, Any]:
        """The loop. Bounds (both in supervisor-clock terms) are for tests
        and demos; production runs unbounded until ``stop()``/signal."""
        started = self.clock.now()
        if not self._started:
            self.start()
        events: List[Dict[str, Any]] = []
        tick = 0
        try:
            while not self._stop:
                if max_ticks is not None and tick >= max_ticks:
                    break
                if run_for is not None and \
                        self.clock.now() - started >= run_for:
                    break
                tick += 1
                self._heartbeat(tick)
                events.extend(self.tick())
                if self._stop:
                    break
                self.clock.sleep(self.poll_s)
        finally:
            self._clear_lease()
        return {"ticks": tick, "events": events, "resumed": self.resumed,
                "clock_elapsed": self.clock.now() - started}
