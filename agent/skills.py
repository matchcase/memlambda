"""Procedural memory: promote well-typed programs to reusable skills (T1.1).

A synthesized program is the most expensive artifact the agent produces
(typechecked, executed, outcome-scored), and without this module it is
discarded after one use. Promotion turns synthesis into skill acquisition,
uniquely safe here because the artifact carries a machine-checked type and
the reuse gate is the typechecker itself.

Design (docs/plans/IMPROVEMENTS.md T1.1, v1 scope):

* **Promotion.** After a successful episode, commit a ``procedure(skill)``
  proposition whose recallable utterance is the task text; the program
  source, inferred type, and the synthesis prompt's memory-id set (the
  skill's *justification frontier*) live in an fsync'd journal hash-anchored
  by a ``procedureCommitted(skill, sha)`` fluent; the same
  content-cannot-cross-the-wire pattern as resume.py.

* **Nomination is semantic, not exact-match.** The daemon's (LLM-free,
  lexical-embedding) ``recall`` over task text surfaces candidate skills; a
  score threshold nominates one. Empirical score landscape: an identical
  task scores ~0.85, close paraphrases 0.67-0.80, unrelated tasks <0.4;
  the 0.55 default sits in the gap.

* **Justified cache invalidation.** Before reuse, every frontier memory is
  checked against the daemon: a retracted supporting fact invalidates the
  skill, and the retract *reason* (which ``why`` preserves verbatim) becomes
  the receipt. Cache invalidation solved by truth maintenance.

* **Re-typecheck gate.** The stored program is re-typechecked against the
  current prelude on every reuse; a failure is classified as *prelude drift*
  (the tool declarations changed since promotion; the world moved) versus
  a plain stale program, so fallback logic can tell the two apart.

* **Demotion IS retraction.** ``demote`` retracts the procedure memory with
  a reason: the daemon drops its recall binding, so a demoted skill stops
  nominating at all, and ``why(skill_id)`` answers with the verbatim
  demotion reason forever after. (Invalidated-but-live skills; retracted
  support, prelude drift; DO still nominate and are refused with their
  receipt on ``TaskResult.skill_rejected``; never auto-reused.)

v1 reuse is verbatim re-execution (synthesized programs are closed terms);
the LLM argument-binding step for parameterized reuse, and promotion gated
on ``assert``-checked success rather than clean execution, are the plan's
remaining T1.1 work items.

Python 3.9 compatible, standard library only.
"""

import os
import tempfile
import json
from typing import Any, Dict, List, Optional

from neodymem_client import NeodymemClient, NeodymemError
from resume import sha256_json


class SkillVerdict:
    """Outcome of validating a nominated skill for reuse.

    ok       True iff the skill may be executed.
    reason   why not (retracted support / prelude drift / ...), or None.
    kind     "valid" | "demoted" | "support_retracted" | "prelude_drift"
             | "stale_program" | "integrity"
    """

    def __init__(self, ok: bool, kind: str, reason: Optional[str] = None):
        self.ok = ok
        self.kind = kind
        self.reason = reason

    def __repr__(self):
        return "SkillVerdict(ok=%r, kind=%r, reason=%r)" % (
            self.ok, self.kind, self.reason)


class SkillStore:
    """Agent-side registry of promoted skills for one substrate.

    The journal (``<substrate_dir>.skills.json``) is content the daemon's
    wire cannot return; the daemon's fluents and retract records stay the
    source of truth for whether a skill is live. A skill's id IS the memory
    id of its ``procedure`` proposition, so recall hits map straight onto
    skills and demotion is an ordinary retract.
    """

    def __init__(self, journal_path: str, client: NeodymemClient,
                 nominate_threshold: float = 0.55,
                 demote_after_failures: int = 2):
        self.journal_path = journal_path
        self.client = client
        self.nominate_threshold = nominate_threshold
        self.demote_after_failures = demote_after_failures
        self.skills: Dict[str, Dict[str, Any]] = {}
        self._load()

    # -- journal -----------------------------------------------------------

    def _load(self) -> None:
        try:
            with open(self.journal_path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict):
                self.skills = data
        except (OSError, ValueError):
            pass  # fresh store, or corrupt journal: skills just don't reuse

    def _save(self) -> None:
        d = os.path.dirname(self.journal_path) or "."
        fd, tmp = tempfile.mkstemp(dir=d, suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(self.skills, fh)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self.journal_path)
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass

    def is_skill(self, memory_id: str) -> bool:
        return memory_id in self.skills

    # -- promotion -----------------------------------------------------------

    def promote(self, task: str, program: str,
                inferred_type: Optional[str], effects: Optional[List[str]],
                episode_id: Optional[str], frontier: List[str],
                tool_decls: str) -> str:
        """Commit a new skill; returns its id (the procedure memory id).

        ``frontier`` is the exact memory-id set whose utterances went into
        the synthesis prompt; the skill's justification: if any of them is
        later retracted, the skill stops validating (with that retraction's
        reason as the receipt).
        """
        utterance = "learned procedure: %s" % task
        resp = self.client.remember_proposition(
            {"kind": "holds",
             "fluent": {"predicate": "procedure",
                        "args": [{"kind": "string", "value": task[:200]}]}},
            utterance=utterance)
        sid = resp["memory_id"]
        sha = sha256_json(program)
        # Durable hash anchor: on load, journal content is verified against
        # this fluent before the program is trusted.
        self.client.remember_proposition(
            {"kind": "holds",
             "fluent": {"predicate": "procedureCommitted",
                        "args": [{"kind": "id", "value": sid},
                                 {"kind": "string", "value": sha}]}},
            utterance="program checkpoint for skill %s" % sid)
        self.skills[sid] = {
            "task": task,
            "program": program,
            "program_sha": sha,
            "inferred_type": inferred_type,
            "effects": effects,
            "episode_id": episode_id,
            "frontier": list(frontier),
            "tool_decls_sha": sha256_json(tool_decls),
            "uses": 0,
            "failures": 0,
        }
        self._save()
        return sid

    # -- nomination ------------------------------------------------------------

    def nominate(self, recalled: List[Dict[str, Any]]
                 ) -> Optional[Dict[str, Any]]:
        """Pick the best skill from a recall result for the task.

        ``recalled`` is the (memory_id, score) list the agent already fetched
        for synthesis context; the skill entries in it are ours. Returns
        {"skill_id", "score", **skill} for the top-scoring skill above the
        threshold, else None.
        """
        best = None
        for hit in recalled:
            mid = hit.get("memory_id")
            score = hit.get("score") or 0.0
            if mid in self.skills and score >= self.nominate_threshold:
                if best is None or score > best[1]:
                    best = (mid, score)
        if best is None:
            return None
        entry = dict(self.skills[best[0]])
        entry["skill_id"] = best[0]
        entry["score"] = best[1]
        return entry

    # -- validation --------------------------------------------------------------

    def _retract_reason(self, memory_id: str) -> Optional[str]:
        """None if the memory is live; the retract reason (or a generic
        marker) if it has been retracted/forgotten."""
        try:
            tree = self.client.why(memory_id, caller_ctx_kind="Real")
        except NeodymemError:
            return "memory no longer exists (forgotten)"
        root = tree.get("root") or {}
        if root.get("kind") == "redacted_hypo" and \
                root.get("reason") == "Retracted":
            return root.get("retract_reason") or "retracted"
        return None

    def validate(self, skill_id: str, tool_decls: str,
                 typecheck_fn) -> SkillVerdict:
        """Gate a nominated skill: demotion, justification frontier, hash
        integrity, and the current-prelude typecheck; in that order, so the
        returned reason is the most causally-specific one."""
        entry = self.skills.get(skill_id)
        if entry is None:
            return SkillVerdict(False, "integrity", "unknown skill id")

        demoted = self._retract_reason(skill_id)
        if demoted is not None:
            return SkillVerdict(False, "demoted",
                                "skill was demoted: %s" % demoted)

        for mid in entry.get("frontier", []):
            reason = self._retract_reason(mid)
            if reason is not None:
                return SkillVerdict(
                    False, "support_retracted",
                    "a fact this skill was synthesized from has been "
                    "retracted (%s): %s" % (mid, reason))

        program = entry.get("program")
        if not isinstance(program, str) or \
                sha256_json(program) != entry.get("program_sha"):
            return SkillVerdict(False, "integrity",
                                "journal program does not match its "
                                "recorded hash")
        pattern = {"predicate": "procedureCommitted",
                   "args": [{"kind": "id", "value": skill_id},
                            {"kind": "string",
                             "value": entry["program_sha"]}]}
        if self.client.holds_now(pattern).get("value") is None:
            return SkillVerdict(False, "integrity",
                                "no durable hash anchor for this skill's "
                                "program")

        # Prelude drift is its own error class, checked by signature diff
        # rather than by typechecking: synthesized programs embed their own
        # tool declarations, so a stored skill still typechecks after the
        # agent's prelude moved, but running it against changed tools is
        # exactly the blind reuse this gate exists to refuse.
        if sha256_json(tool_decls) != entry.get("tool_decls_sha"):
            return SkillVerdict(
                False, "prelude_drift",
                "the agent's tool declarations changed since this skill "
                "was promoted; refusing to reuse without re-synthesis")

        ok, _detail = typecheck_fn(program)
        if not ok:
            return SkillVerdict(False, "stale_program",
                                "stored program no longer typechecks")
        return SkillVerdict(True, "valid")

    # -- outcome accounting / demotion ------------------------------------------

    def record_use(self, skill_id: str, ok: bool) -> Optional[str]:
        """Update use/failure counts; demote (retract, with the count in the
        reason) after the configured failure streak. Returns the demotion
        reason if this use triggered one."""
        entry = self.skills.get(skill_id)
        if entry is None:
            return None
        entry["uses"] = entry.get("uses", 0) + 1
        if ok:
            entry["failures"] = 0
            self._save()
            return None
        entry["failures"] = entry.get("failures", 0) + 1
        self._save()
        if entry["failures"] >= self.demote_after_failures:
            reason = ("demoted after %d consecutive execution failures"
                      % entry["failures"])
            self.demote(skill_id, reason)
            return reason
        return None

    def demote(self, skill_id: str, reason: str) -> None:
        """Retract the procedure memory: the skill stops surfacing in recall
        and ``why(skill_id)`` preserves the verbatim reason. The journal
        entry stays (listed-with-retraction-reason, never auto-reused)."""
        try:
            self.client.retract(skill_id, reason=reason)
        except NeodymemError:
            pass  # already retracted/forgotten: the goal state holds
