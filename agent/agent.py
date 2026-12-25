"""MemLambdaAgent: the integration layer tying memlambda's two halves together.

The model emits λ-RTool programs. Before execution, the checker compares
refinements and taint labels against declared tool signatures. For example,
it rejects passing String<raw> directly to a String<sink=SQL[Final]> parameter.
The executor audits selected trust introductions. This relies on host review
of declarations and sanitizer implementations. Tool values also undergo
runtime checks. See docs/CLAIM_LEDGER.md for the scope of the evidence.

neodymem records beliefs, justifications and retractions. The agent can
reopen a store, explain a belief and revise conflicting facts.

This module owns the daemon lifecycle and stitches the existing layers,
``extractor`` (NL -> propositions), ``synthesizer`` (NL -> typed program +
repair loop), ``executor`` (typed program -> result), and ``neodymem_client``
(the memory wire), into a single agent with four verbs: ``teach``,
``handle_task``, ``explain``, and ``revise``.

Persistence note. The neodymem wire ``why`` projection returns only a *hash* of
each remembered utterance (by design, for privacy), so the literal source text
is not recoverable from the daemon alone. To keep ``handle_task`` context and
``explain`` headers readable across process death, the agent maintains a tiny
JSON sidecar index (``<substrate_dir>.index.json``) mapping memory_id ->
{utterance, proposition}. It is rebuilt-on-attach and is purely cosmetic /
bookkeeping; the daemon remains the source of truth for what is believed.

Python 3.9 compatible, standard library only.
"""

import fcntl
import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from typing import Any, Dict, List, Optional

# Flat sibling imports (run with agent/ on sys.path).
import extractor
import synthesizer as syn
import executor as ex
import resume as rz
import skills as sk
from neodymem_client import (
    NeodymemClient,
    NeodymemClientError,
    NeodymemError,
    NeodymemTransportError,
)

# The prebuilt daemon binary lives in the workspace _build tree.
_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.dirname(_HERE)
NEODYMEM_BIN = os.path.join(_ROOT, "_build", "default", "neodymem", "bin",
                            "neodymem.exe")


# ----------------------------------------------------------------------
# Result containers
# ----------------------------------------------------------------------

class TaskResult:
    """Everything that happened while handling one task.

    task            the natural-language task string.
    episode_id      the neodymem episode opened for this task (or None).
    recalled        list of {"memory_id","score","utterance"} the recall step
                    surfaced as context for synthesis.
    attempts        the synthesizer's per-round [{"program","error"}] log.
    program         the final λ-RTool program (well-typed or last ill-typed).
    well_typed      True iff synthesis produced a well-typed program.
    inferred_type   the typechecker's inferred type string, or None.
    effects         the inferred effect list, or None.
    exec_result     the ExecResult of running the program (None if never run).
    value           the program's return value, or None.
    ok              True iff the whole task succeeded (typed + executed cleanly).
    memory_ids      memory ids written while recording the outcome.
    prompt_memory_ids  the EXACT memory-id set the assembler placed into the
                    synthesis prompt (after skill/no-utterance filtering);
                    the decision-input record behind the T0.2 contamination
                    metric. For a skill reuse, the skill id plus its
                    justification frontier (what validation actually checked).
    skill_used      id of the reused skill, if the task ran from procedural
                    memory (zero synthesis LLM calls), else None.
    skill_rejected  {"skill_id","kind","reason"} when a nominated skill was
                    refused (retracted support / prelude drift / ...) and the
                    agent fell back to fresh synthesis, else None.
    promoted_skill_id  id of the skill this task's success minted, or None.
    """

    def __init__(self):
        self.task: Optional[str] = None
        self.episode_id: Optional[str] = None
        self.recalled: List[Dict[str, Any]] = []
        self.attempts: List[Dict[str, Any]] = []
        self.program: Optional[str] = None
        self.well_typed = False
        self.inferred_type: Optional[str] = None
        self.effects: Optional[List[str]] = None
        self.exec_result: Optional[ex.ExecResult] = None
        self.value: Any = None
        self.ok = False
        self.memory_ids: List[str] = []
        self.prompt_memory_ids: List[str] = []
        self.skill_used: Optional[str] = None
        self.skill_rejected: Optional[Dict[str, Any]] = None
        self.promoted_skill_id: Optional[str] = None

    def __repr__(self):
        return ("TaskResult(ok=%r, well_typed=%r, value=%r, attempts=%d, "
                "recalled=%d)" % (self.ok, self.well_typed, self.value,
                                  len(self.attempts), len(self.recalled)))


# ----------------------------------------------------------------------
# The agent
# ----------------------------------------------------------------------

class MemLambdaAgent:
    """An agent whose tool calls are statically safe and whose memory is
    justified, persistent, and revisable.

    Owns the neodymem daemon subprocess for the lifetime of the agent. Use as
    a context manager (recommended) or call ``close()`` explicitly::

        with MemLambdaAgent(sub_dir, tool_decls=decls, mocks=mocks) as agent:
            agent.teach("The staging database is read-only since June.")
            result = agent.handle_task("...")

    Reattaching to an existing substrate dir works (that is the persistence
    story): construct a fresh agent on the same ``substrate_dir`` and previously
    taught facts are recalled again after the original process died.
    """

    def __init__(self, substrate_dir: str, socket_path: Optional[str] = None,
                 tool_decls: str = "", mocks: Optional[Dict[str, Any]] = None,
                 mutex_predicates: Optional[List[List[str]]] = None,
                 functional_predicates: Optional[List[str]] = None,
                 daemon_log: Optional[str] = None, startup_timeout: float = 20.0):
        self.substrate_dir = os.path.abspath(substrate_dir)
        self.socket_path = socket_path or (self.substrate_dir + ".sock")
        self.tool_decls = tool_decls
        self.mocks = mocks or {}
        # Sets of predicate names that are mutually exclusive about the SAME
        # entity (e.g. ["readOnly", "writable"]). This is agent-declared domain
        # knowledge: the substrate has no built-in antonym lexicon, so revise()
        # uses these groups to recognize a state that contradicts a prior belief
        # even when the two facts use different predicates.
        self.mutex_groups: List[set] = [set(g) for g in (mutex_predicates or [])]
        # Predicates declared FUNCTIONAL in their first argument (one value
        # per subject, e.g. ownedBy(db1, alice)): asserting the predicate
        # again for the same subject with different remaining args
        # contradicts (and supersedes) the earlier assertion.
        self.functional_preds: set = set(functional_predicates or [])
        self.daemon_log = daemon_log or (self.substrate_dir + ".daemon.log")
        self._index_path = self.substrate_dir + ".index.json"
        # Content journal for crash-resumable episodes (program source and
        # step results, hash-anchored to daemon-committed fluents).
        self.journal_dir = self.substrate_dir + ".journal"
        self._proc: Optional[subprocess.Popen] = None
        self.client: Optional[NeodymemClient] = None
        self.skills: Optional[sk.SkillStore] = None

        # Cosmetic sidecar: memory_id -> {"utterance": str, "proposition": dict}.
        # Loaded on attach so a reopened agent recovers readable text.
        self._index: Dict[str, Dict[str, Any]] = self._load_index()

        if not os.path.exists(NEODYMEM_BIN):
            raise RuntimeError("neodymem binary not found at %s "
                               "(was the workspace built?)" % NEODYMEM_BIN)

        # init is one-time and REQUIRES a non-existent dir; skip it on reattach.
        if not os.path.exists(self.substrate_dir):
            self._init_substrate()
        self._start_daemon(startup_timeout)
        self.client = NeodymemClient(self.socket_path)
        # Procedural memory: skills promoted from successful episodes,
        # journaled beside the substrate and anchored in the daemon.
        self.skills = sk.SkillStore(self.substrate_dir + ".skills.json",
                                    self.client)

    # -- sidecar index ---------------------------------------------------

    def _load_index(self) -> Dict[str, Dict[str, Any]]:
        try:
            with open(self._index_path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict):
                return data
        except OSError:
            pass  # no sidecar yet: fresh substrate or never saved
        except ValueError:
            # A corrupt sidecar (e.g. crash mid-save) is recoverable; the
            # daemon stays the source of truth, but say so, or the loss of
            # every readable utterance looks identical to a fresh substrate.
            print("warning: sidecar index %s is corrupt; starting empty"
                  % self._index_path, file=sys.stderr)
        return {}

    def _save_index(self) -> None:
        # Atomic + fsync'd, like the clarifications sidecar: a torn write
        # here (open() truncates first) would lose the WHOLE index; every
        # readable utterance and the liveness filter that keeps retracted
        # beliefs out of assembled context, not just the entry in flight.
        try:
            d = os.path.dirname(self._index_path) or "."
            fd, tmp = tempfile.mkstemp(dir=d, suffix=".tmp")
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    json.dump(self._index, fh)
                    fh.flush()
                    os.fsync(fh.fileno())
                os.replace(tmp, self._index_path)
            finally:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
        except OSError:
            pass  # never fail a task over the sidecar

    # Trust order for source-ranked revision (T2.4 prerequisite): what the
    # user taught outranks what a tool observed outranks what an LLM
    # inferred. Recency only breaks ties WITHIN a rank.
    SOURCE_RANK = {"user-taught": 3, "tool-observed": 2, "llm-inferred": 1}

    def _record_index(self, memory_id: str, utterance: str,
                      proposition: Dict[str, Any],
                      source: str = "user-taught") -> None:
        self._index[memory_id] = {"utterance": utterance,
                                  "proposition": proposition,
                                  "source": source}
        self._save_index()

    def _source_rank(self, memory_id: str) -> int:
        src = (self._index.get(memory_id) or {}).get("source", "user-taught")
        return self.SOURCE_RANK.get(src, 3)

    # Scheduler bookkeeping fluents (supervisor.py): real beliefs with
    # receipts, but schedule metadata rather than facts a program should
    # be synthesized from; the prompt assembler skips them.
    SCHEDULER_PREDICATES = {"standingTask", "standingDue", "standingPaused"}

    def _is_scheduler_meta(self, memory_id: str) -> bool:
        prop = (self._index.get(memory_id) or {}).get("proposition") or {}
        return ((prop.get("fluent") or {}).get("predicate")
                in self.SCHEDULER_PREDICATES)

    # -- daemon lifecycle ------------------------------------------------

    def _init_substrate(self) -> None:
        proc = subprocess.run([NEODYMEM_BIN, "init", self.substrate_dir],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if proc.returncode != 0:
            raise RuntimeError(
                "neodymem init failed (rc=%d): %s"
                % (proc.returncode, proc.stdout.decode("utf-8", "replace")))

    def _start_daemon(self, timeout: float) -> None:
        with open(self.daemon_log, "ab") as logf:
            # The child inherits the fd; the parent's handle can close at once.
            # --idle-timeout-s 0: this daemon is private to the agent and
            # serves one long-lived connection that legitimately sits idle
            # for minutes while LLM synthesis runs; the daemon's default
            # idle drop (which protects shared daemons from silent
            # clients) would sever it mid-task.
            self._proc = subprocess.Popen(
                [NEODYMEM_BIN, "daemon", "--dir", self.substrate_dir,
                 "--socket", self.socket_path, "--idle-timeout-s", "0"],
                stdout=logf, stderr=subprocess.STDOUT)
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self._proc.poll() is not None:
                raise RuntimeError(
                    "neodymem daemon exited early (rc=%s); see %s"
                    % (self._proc.returncode, self.daemon_log))
            if os.path.exists(self.socket_path):
                # Socket node exists; confirm the listener accepts + handshakes.
                try:
                    probe = NeodymemClient(self.socket_path)
                    probe.close()
                    return
                except NeodymemTransportError:
                    pass
            time.sleep(0.1)
        raise RuntimeError("neodymem socket %s never became ready"
                           % self.socket_path)

    def close(self) -> None:
        """Disconnect the client and stop the daemon cleanly. Idempotent."""
        if self.client is not None:
            try:
                self.client.close()
            except Exception:  # noqa: BLE001 - best effort on teardown
                pass
            self.client = None
        proc, self._proc = self._proc, None
        if proc is not None and proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    pass

    def __enter__(self) -> "MemLambdaAgent":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    # -- teach -----------------------------------------------------------

    def teach(self, text: str,
              provenance: Optional[str] = None) -> List[Dict[str, Any]]:
        """Extract propositions from ``text`` and commit them to memory.

        One LLM call (the extractor). Returns the list of committed records,
        each ``{"memory_id","proposition","utterance"}``. Each is also written
        to the cosmetic sidecar index so reopened agents render readable text.
        """
        records = extractor.remember_text(self.client, text,
                                          provenance=provenance)
        for rec in records:
            self._record_index(rec["memory_id"], rec["utterance"],
                               rec["proposition"])
        return records

    # -- handle_task -----------------------------------------------------

    def _render_context(self, recalled: List[Dict[str, Any]]):
        """Render recalled memories as bullet text for the synthesis prompt.

        Skill (procedure) memories are excluded: they are programs, not
        facts, and have their own reuse path ahead of synthesis.

        Returns ``(context_text, memory_ids)`` where ``memory_ids`` is the
        EXACT id set whose utterances made it into the prompt; recorded as
        prompt provenance, so "did a retracted belief reach a decision?" is
        machine-checkable later (the T0.2 contamination metric). Presence in
        recall results that were NOT assembled does not count.
        """
        chosen = [(r["memory_id"], r["utterance"]) for r in recalled
                  if r.get("utterance")
                  and not self.skills.is_skill(r["memory_id"])
                  and not self._is_scheduler_meta(r["memory_id"])]
        if not chosen:
            return "", []
        lines = ["Known facts (from memory, may inform the program):"]
        lines.extend("- %s" % u for _, u in chosen)
        return "\n".join(lines), [m for m, _ in chosen]

    def _log_provenance(self, episode_id: Optional[str], task: str,
                        kind: str, memory_ids: List[str]) -> None:
        """Append one prompt-provenance record (fsync'd JSONL sidecar)."""
        rec = {"ts": time.time(), "episode_id": episode_id, "task": task,
               "kind": kind, "memory_ids": memory_ids}
        try:
            with open(self.substrate_dir + ".provenance.jsonl", "a",
                      encoding="utf-8") as fh:
                fh.write(json.dumps(rec) + "\n")
                fh.flush()
                os.fsync(fh.fileno())
        except OSError:
            pass  # provenance is measurement, never a task failure

    def _recall_with_utterances(self, query: str, k: int) -> List[Dict[str, Any]]:
        """recall() returns {memory_id,score}; enrich each with its utterance
        from the sidecar index (None on a miss)."""
        hits = self.client.recall(query, k=k)
        enriched: List[Dict[str, Any]] = []
        for h in hits:
            mid = h["memory_id"]
            enriched.append({
                "memory_id": mid,
                "score": h.get("score"),
                "utterance": (self._index.get(mid) or {}).get("utterance"),
            })
        return enriched

    def handle_task(self, task: str, recall_k: int = 6,
                    tools: Optional[Dict[str, Any]] = None,
                    write_tools: Optional[Dict[str, str]] = None,
                    reuse_skills: bool = True,
                    auto_promote: bool = True) -> TaskResult:
        """Run the full agent loop for one task.

        Steps: begin_episode -> recall(task) for context -> synthesize a typed
        program with that context -> if well-typed, execute -> record a compact
        outcome memory -> end_episode Success/Failure. Returns a
        fully-populated TaskResult.

        Execution mode: with ``tools`` (name -> callable) the program runs
        against REAL tools over the --serve-tools bridge, crash-resumably:
        the program source is durably checkpointed before execution and every
        tool named in ``write_tools`` (name -> idempotency "key"|"none") is
        bracketed by the resume module's intent log, so an interrupted run is
        recoverable via :meth:`resume_interrupted`. Without ``tools`` the
        program runs against the agent's mocks (no checkpointing: mocked runs
        have no external effects to protect).
        """
        result = TaskResult()
        result.task = task

        # (1) Open an episode for this task.
        ep = self.client.begin_episode("task: %s" % task[:80])
        result.episode_id = ep["episode_id"]

        try:
            # (2) Gather remembered context (and its provenance: the exact
            # id set the prompt assembler chose).
            result.recalled = self._recall_with_utterances(task, k=recall_k)
            context, result.prompt_memory_ids = \
                self._render_context(result.recalled)

            # (2b) Procedural memory: a recalled skill above the nomination
            # threshold short-circuits synthesis entirely (zero LLM calls),
            # but only if it survives the validation gate (not demoted,
            # justification frontier intact, hash anchor holds, still
            # typechecks against the CURRENT prelude). A refused skill is
            # surfaced with its receipt and the task falls through to
            # fresh synthesis; it is never auto-reused.
            if reuse_skills:
                nom = self.skills.nominate(result.recalled)
                if nom is not None:
                    verdict = self.skills.validate(nom["skill_id"],
                                                   self.tool_decls,
                                                   syn.typecheck)
                    if verdict.ok:
                        return self._run_skill(result, task, nom,
                                               tools, write_tools)
                    result.skill_rejected = {"skill_id": nom["skill_id"],
                                             "kind": verdict.kind,
                                             "reason": verdict.reason}

            # (3) Synthesize a well-typed program (repair loop inside).
            self._log_provenance(result.episode_id, task, "synthesis",
                                 result.prompt_memory_ids)
            synth = syn.synthesize(task, self.tool_decls, context=context)
            result.attempts = synth.attempts
            result.program = synth.program
            result.well_typed = synth.well_typed
            result.inferred_type = synth.inferred_type
            result.effects = synth.effects

            # (4) Execute iff well-typed.
            if synth.well_typed and synth.program:
                if tools is not None:
                    exec_res = self._execute_real(result.episode_id, task,
                                                  synth.program, tools,
                                                  write_tools or {})
                else:
                    exec_res = ex.run(synth.program, self.mocks)
                result.exec_result = exec_res
                result.value = exec_res.value
                result.ok = exec_res.ok

            # (4b) Promotion: a program that typechecked and executed
            # cleanly becomes a skill, justified by the memory ids whose
            # utterances shaped its synthesis prompt (retract any of them
            # and the skill stops validating, with that retraction's
            # reason as the receipt).
            if auto_promote and result.ok:
                frontier = [r["memory_id"] for r in result.recalled
                            if r.get("utterance")
                            and not self.skills.is_skill(r["memory_id"])
                            and not self._is_scheduler_meta(r["memory_id"])]
                result.promoted_skill_id = self.skills.promote(
                    task, synth.program, synth.inferred_type, synth.effects,
                    result.episode_id, frontier, self.tool_decls)

            # (5) Record a compact, recallable outcome memory (LLM-free).
            result.memory_ids = self._record_outcome(task, result)

            # (6) Close the episode with the right outcome kind.
            outcome_kind = "Success" if result.ok else "Failure"
            if result.ok:
                reason = ("value=%r type=%s"
                          % (result.value, result.inferred_type))
            elif result.exec_result is not None:
                reason = "execution failed: %s" % result.exec_result.error
            else:
                reason = ("synthesis did not converge (well_typed=%s)"
                          % result.well_typed)
            self.client.end_episode(result.episode_id,
                                    outcome_kind=outcome_kind, reason=reason)
        except Exception:
            # Make sure the episode is closed even on an unexpected error.
            try:
                self.client.end_episode(result.episode_id,
                                        outcome_kind="Aborted",
                                        reason="exception during handle_task")
            except Exception:  # noqa: BLE001
                pass
            raise

        return result

    def _record_outcome(self, task: str, result: TaskResult) -> List[str]:
        """Commit one compact, recallable proposition describing the outcome.

        Cheap and LLM-free: mint a symbolic fluent
        ``episodeOutcome(<episode_id>, <Success|Failure>)`` plus a
        human-readable utterance for recall, recorded in the sidecar too.
        """
        status = "Success" if result.ok else "Failure"
        value_repr = repr(result.value)
        if len(value_repr) > 500:
            # Keep the recallable utterance compact: a huge program value must
            # not bloat recall text or blow the daemon's wire frame limit.
            value_repr = value_repr[:500] + "...<truncated>"
        utterance = ("episode completed: %s -> %s (value=%s)"
                     % (task, status, value_repr))
        prop = {
            "kind": "holds",
            "fluent": {
                "predicate": "episodeOutcome",
                "args": [
                    {"kind": "id", "value": result.episode_id},
                    {"kind": "string", "value": status},
                ],
            },
        }
        resp = self.client.remember_proposition(prop, utterance=utterance)
        mid = resp["memory_id"]
        self._record_index(mid, utterance, prop)
        return [mid]

    def _run_skill(self, result: TaskResult, task: str,
                   nom: Dict[str, Any], tools: Optional[Dict[str, Any]],
                   write_tools: Optional[Dict[str, str]]) -> TaskResult:
        """Execute a validated skill in place of synthesis and close out the
        episode exactly as the synthesis path would (outcome memory, use
        accounting with the demotion policy, episode end)."""
        result.skill_used = nom["skill_id"]
        result.program = nom["program"]
        result.well_typed = True  # gated by validate()'s re-typecheck
        # Decision inputs for a reuse: the skill itself plus the
        # justification frontier validate() just checked live.
        result.prompt_memory_ids = [nom["skill_id"]] + \
            list(nom.get("frontier", []))
        self._log_provenance(result.episode_id, task, "skill_reuse",
                             result.prompt_memory_ids)
        result.inferred_type = nom.get("inferred_type")
        result.effects = nom.get("effects")

        if tools is not None:
            exec_res = self._execute_real(result.episode_id, task,
                                          nom["program"], tools,
                                          write_tools or {})
        else:
            exec_res = ex.run(nom["program"], self.mocks)
        result.exec_result = exec_res
        result.value = exec_res.value
        result.ok = exec_res.ok

        demotion = self.skills.record_use(nom["skill_id"], exec_res.ok)
        result.memory_ids = self._record_outcome(task, result)
        if result.ok:
            reason = ("skill %s reused: value=%r type=%s"
                      % (nom["skill_id"], result.value, result.inferred_type))
            outcome_kind = "Success"
        else:
            reason = ("skill %s execution failed: %s%s"
                      % (nom["skill_id"], exec_res.error,
                         ("; " + demotion) if demotion else ""))
            outcome_kind = "Failure"
        self.client.end_episode(result.episode_id,
                                outcome_kind=outcome_kind, reason=reason)
        return result

    # -- crash-resumable real execution -----------------------------------

    def _execute_real(self, episode_id: str, task: str, program: str,
                      tools: Dict[str, Any],
                      write_tools: Dict[str, str]) -> ex.ExecResult:
        """Run ``program`` against real tools under the intent log.

        Checkpoints the program durably (journal + hash fluent) BEFORE any
        tool can run, wraps Write-effect tools with the write barrier, and
        converts a ledger safety abort into a failed ExecResult carrying
        the receipt (a ResumeAbort surfaces to the program as an ordinary
        tool Err, which a well-typed program may swallow; the ledger's
        verdict must win over the program's).
        """
        journal = rz.Journal.load(self.journal_dir, episode_id)
        ledger = rz.StepLedger(self.socket_path, episode_id, journal,
                               write_tools)
        try:
            ledger.checkpoint_program(task, program)
            exec_res = ex.run_real(program, ledger.wrap_tools(tools))
            if ledger.abort_reason is not None:
                return ex.ExecResult(False, error=ledger.abort_reason,
                                     raw={"ok": False,
                                          "errors": [ledger.abort_reason]})
            return exec_res
        finally:
            ledger.close()

    def resume_interrupted(self, tools: Dict[str, Any],
                           write_tools: Optional[Dict[str, str]] = None
                           ) -> List[Dict[str, Any]]:
        """Recover every episode a previous incarnation left open.

        For each open episode (daemon-listed, so discovery survives crashes
        of both agent and daemon):

        * no durable program checkpoint -> the write barrier proves no tool
          ever ran; close the episode Aborted (safe to re-submit as a new
          task); never re-synthesize a half-executed task.
        * checkpoint present -> re-typecheck the SAME program verbatim
          against the current prelude, then re-execute it under the intent
          log: completed steps are skipped (their recorded results fed back),
          an in-doubt step is re-issued with its original idempotency key iff
          the tool declares support, and anything unresolvable fails with a
          receipt naming the exact step.

        Returns one report per open episode:
        ``{"episode_id","action","reason","task","exec_result"}`` where
        action is "completed" | "failed" | "closed_unstarted" |
        "prelude_drift".
        """
        write_tools = write_tools or {}
        reports: List[Dict[str, Any]] = []
        for entry in self.client.list_episodes():
            eid = entry["episode_id"]
            journal = rz.Journal.load(self.journal_dir, eid)
            task = journal.data.get("task")
            program = journal.data.get("program")
            sha = journal.data.get("program_sha")

            # Verify the checkpoint against the daemon's durable record.
            committed = False
            if program is not None and sha == rz.sha256_json(program):
                ledger = rz.StepLedger(self.socket_path, eid, journal,
                                       write_tools)
                try:
                    committed = ledger.program_committed(sha)
                finally:
                    ledger.close()
            if not committed:
                # Execution provably never began (the checkpoint ack is the
                # barrier before the first tool can run).
                reason = ("no durable program checkpoint: execution never "
                          "began; safe to re-submit as a new task")
                self.client.end_episode(eid, outcome_kind="Aborted",
                                        reason=reason)
                reports.append({"episode_id": eid, "action": "closed_unstarted",
                                "reason": reason, "task": task,
                                "exec_result": None})
                continue

            ok, _detail = syn.typecheck(program)
            if not ok:
                reason = ("checkpointed program no longer typechecks against "
                          "the current prelude (prelude drift); not executed")
                self.client.end_episode(eid, outcome_kind="Failure",
                                        reason=reason)
                reports.append({"episode_id": eid, "action": "prelude_drift",
                                "reason": reason, "task": task,
                                "exec_result": None})
                continue

            exec_res = self._execute_real(eid, task or "", program, tools,
                                          write_tools)
            outcome_kind = "Success" if exec_res.ok else "Failure"
            reason = ("resumed to completion: value=%r" % (exec_res.value,)
                      if exec_res.ok else
                      "resume failed: %s" % exec_res.error)
            self.client.end_episode(eid, outcome_kind=outcome_kind,
                                    reason=reason[:500])
            reports.append({"episode_id": eid,
                            "action": "completed" if exec_res.ok else "failed",
                            "reason": reason, "task": task,
                            "exec_result": exec_res})
        return reports

    # -- explain ---------------------------------------------------------

    def explain(self, memory_id: str) -> str:
        """Render the justification chain for a memory as an indented tree.

        Pure formatting: no LLM. Walks the ``why`` graph: the response carries
        a ``root`` node plus a ``table`` of ``{hash, view}`` nodes; derived
        nodes name their ``premises`` by hash and default nodes their
        ``children`` by hash, both indexing back into the table. We follow those
        edges recursively to produce a readable derivation chain.
        """
        try:
            tree = self.client.why(memory_id, caller_ctx_kind="Real")
        except NeodymemError as e:
            return "why(%s): error %s" % (memory_id, e.message)

        by_hash: Dict[str, Dict[str, Any]] = {
            entry["hash"]: entry["view"] for entry in tree.get("table", [])
        }

        utt = (self._index.get(memory_id) or {}).get("utterance")
        header = "why(%s)" % memory_id
        if utt:
            header += "  --  " + utt
        lines: List[str] = [header]
        seen: set = set()

        def render(node: Dict[str, Any], depth: int) -> None:
            indent = "  " * (depth + 1)
            kind = node.get("kind")
            if kind == "assumption":
                lines.append(
                    "%s- assumption aid=%s confidence=%.3f source=%s"
                    % (indent, node.get("aid"), node.get("confidence", 0.0),
                       node.get("source_kind")))
            elif kind == "extraction":
                lines.append(
                    "%s- extraction (confidence=%.3f, utterance hash %s)"
                    % (indent, node.get("conf", 0.0),
                       (node.get("utterance_hash") or "")[:12]))
            elif kind == "derived":
                lines.append("%s- derived via rule %r, because:"
                             % (indent, node.get("rule")))
                render_edges(node.get("premises", []), depth + 1)
            elif kind == "default":
                lines.append("%s- default assumption (%s), assuming:"
                             % (indent, node.get("def_kind")))
                render_edges(node.get("children", []), depth + 1)
            elif kind == "redacted_hypo":
                detail = node.get("reason")
                if node.get("retract_reason"):
                    detail = "%s: %s" % (detail, node["retract_reason"])
                lines.append("%s- [%s]" % (indent, detail))
            else:
                lines.append("%s- %s" % (indent, kind))

        def render_edges(hashes: List[str], depth: int) -> None:
            for h in hashes:
                indent = "  " * (depth + 1)
                if h in seen:
                    lines.append("%s- (node %s already shown)" % (indent, h[:12]))
                    continue
                seen.add(h)
                child = by_hash.get(h)
                if child is None:
                    lines.append("%s- <unresolved node %s>" % (indent, h[:12]))
                else:
                    render(child, depth)

        render(tree.get("root", {}), 0)
        return "\n".join(lines)

    # -- revise ----------------------------------------------------------

    def _opposite_kind(self, kind: str) -> str:
        return "not_holds" if kind == "holds" else "holds"

    def _mutex_with(self, predicate: str) -> set:
        """All predicates declared mutually exclusive with ``predicate``."""
        out: set = set()
        for group in self.mutex_groups:
            if predicate in group:
                out |= group
        out.discard(predicate)
        return out

    def _find_conflicting_beliefs(self, kind: str,
                                  fluent: Dict[str, Any]) -> List[str]:
        """Indexed memory ids whose committed belief contradicts ``kind`` /
        ``fluent`` over the same entity arguments. Three sources of conflict:

          1. The SAME fluent asserted with the opposite truth value
             (holds vs not_holds).
          2. A different but mutually-exclusive predicate over the SAME args
             asserted as holding (e.g. readOnly vs writable on stagingDb);
             per the agent's declared ``mutex_predicates``.
          3. A declared FUNCTIONAL predicate re-asserted for the same subject
             (first arg) with a different value (e.g. ownedBy(db1, alice) vs
             ownedBy(db1, bob)); per ``functional_predicates``.

        The substrate exposes no by-fluent lookup, so we match against the
        propositions this agent committed (tracked in the sidecar index).
        """
        pred = fluent.get("predicate")
        args = fluent.get("args")
        opposite = self._opposite_kind(kind)
        mutex_preds = self._mutex_with(pred) if kind == "holds" else set()
        functional = (kind == "holds" and pred in self.functional_preds
                      and isinstance(args, list) and args)

        hits: List[str] = []
        for mid, rec in list(self._index.items()):
            prop = rec.get("proposition") or {}
            f = prop.get("fluent") or {}
            f_args = f.get("args")
            if f_args == args:
                # (1) same predicate, opposite truth.
                if f.get("predicate") == pred and prop.get("kind") == opposite:
                    hits.append(mid)
                # (2) a mutually-exclusive predicate, asserted as holding.
                elif (f.get("predicate") in mutex_preds
                      and prop.get("kind") == "holds"):
                    hits.append(mid)
            # (3) functional predicate, same subject, different value.
            elif (functional and f.get("predicate") == pred
                  and prop.get("kind") == "holds"
                  and isinstance(f_args, list) and f_args
                  and f_args[0] == args[0]):
                hits.append(mid)
        return hits

    # -- clarification flow (T2.4) ----------------------------------------

    def _clar_path(self) -> str:
        return self.substrate_dir + ".clarifications.json"

    @contextmanager
    def _clar_lock(self):
        """Serialize load-modify-save of the clarifications sidecar across
        processes: two concurrent resolves of DIFFERENT questions would
        otherwise clobber each other's pop, resurrecting an already-
        resolved question whose daemon side effects already applied."""
        fh = open(self._clar_path() + ".lock", "w")
        try:
            fcntl.flock(fh, fcntl.LOCK_EX)
            yield
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)
            fh.close()

    def _load_clarifications(self) -> Dict[str, Dict[str, Any]]:
        try:
            with open(self._clar_path(), "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict):
                return data
        except OSError:
            pass  # no sidecar yet: nothing has been pended
        except ValueError:
            # A corrupt sidecar silently read as "no pending questions"
            # would strand every unresolved contradiction with zero trace,
            # and the next save would overwrite the evidence. Say so.
            print("warning: clarifications sidecar %s is corrupt; "
                  "pending questions are unreadable" % self._clar_path(),
                  file=sys.stderr)
        return {}

    def _save_clarifications(self, pend: Dict[str, Dict[str, Any]]) -> None:
        d = os.path.dirname(self._clar_path()) or "."
        fd, tmp = tempfile.mkstemp(dir=d, suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(pend, fh)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self._clar_path())
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass

    def _stakes_for(self, memory_id: str) -> List[Dict[str, Any]]:
        """Skills whose justification frontier includes this memory: they
        stop validating (with the retraction as the receipt) if it goes."""
        out: List[Dict[str, Any]] = []
        if self.skills is None:
            return out
        for sid, e in self.skills.skills.items():
            if memory_id in (e.get("frontier") or []):
                out.append({"skill_id": sid, "task": e.get("task")})
        return out

    def _pend_clarification(self, wire_prop: Dict[str, Any], utterance: str,
                            source: str,
                            incumbent_mids: List[str]) -> Dict[str, Any]:
        """Record a same-rank contradiction as a pending question instead
        of resolving it. Nothing is committed or retracted; the durable
        record carries the proposed resolutions and their stakes."""
        incs = []
        for mid in incumbent_mids:
            rec = self._index.get(mid) or {}
            incs.append({"memory_id": mid,
                         "utterance": rec.get("utterance"),
                         "source": rec.get("source", "user-taught"),
                         "stakes": self._stakes_for(mid)})
        digest = hashlib.sha256(
            json.dumps([wire_prop, utterance, time.time()],
                       sort_keys=True, default=str).encode()).hexdigest()
        at_stake = sum(len(i["stakes"]) for i in incs)
        question = (
            "You taught me %r, but you also taught me %s and they cannot "
            "both hold. adopt the new statement (the old belief retracts "
            "with a receipt%s), or keep the old one (the new statement is "
            "recorded as evidence only)?"
            % (utterance,
               " and ".join(repr(i["utterance"]) for i in incs),
               "; %d promoted skill(s) justified by it stop validating"
               % at_stake if at_stake else ""))
        rec = {"proposition": wire_prop, "utterance": utterance,
               "source": source, "incumbents": incs, "question": question,
               "created": time.time()}
        with self._clar_lock():
            pend = self._load_clarifications()
            # 8 hex chars is the human-facing id; a collision with a
            # DIFFERENT pending question must not overwrite it, so take
            # more of the digest until the id is free.
            width = 8
            clar_id = "q_" + digest[:width]
            while clar_id in pend and pend[clar_id] != rec:
                width += 4
                clar_id = "q_" + digest[:width]
            pend[clar_id] = rec
            self._save_clarifications(pend)
        out = dict(rec)
        out["clarification_id"] = clar_id
        return out

    def resolve_clarification(self, clar_id: str,
                              adopt: bool) -> Dict[str, Any]:
        """Answer a pending clarification.

        ``adopt=True``: the answer IS a new taught fact; it goes through
        the ordinary revision path, so the incumbent retracts with a
        receipt. ``adopt=False`` (keep): the newcomer is committed as
        evidence and immediately retracted with a receipt naming the user's
        decision, exactly like an outranked lower-trust arrival."""
        with self._clar_lock():
            pend = self._load_clarifications()
            rec = pend.get(clar_id)
            if rec is None:
                raise KeyError("no pending clarification %r" % clar_id)
            if adopt:
                prop = dict(rec["proposition"])
                prop["utterance"] = rec["utterance"]
                report = self.revise_propositions(
                    [prop], source=rec.get("source", "user-taught"))
            else:
                resp = self.client.remember_proposition(
                    {"kind": rec["proposition"]["kind"],
                     "fluent": rec["proposition"]["fluent"]},
                    utterance=rec["utterance"])
                mid = resp["memory_id"]
                keepers = [i["memory_id"] for i in rec["incumbents"]]
                keeper = ", ".join(keepers)
                reason = ("user kept incumbent%s %s on clarification %s"
                          % ("s" if len(keepers) > 1 else "", keeper,
                             clar_id))
                # If this retract fails the exception propagates BEFORE
                # the question is popped below, so --keep can simply be
                # retried (the evidence copy stays live until a retract
                # lands).
                self.client.retract(mid, reason=reason)
                report = {"added": [], "retracted": [], "conflicts": [],
                          "outranked": [{"memory_id": mid, "kept": keeper,
                                         "reason": reason,
                                         "utterance": rec["utterance"]}]}
            pend.pop(clar_id, None)
            self._save_clarifications(pend)
        report["clarification"] = clar_id
        return report

    def revise(self, text: str, clarify: bool = False) -> Dict[str, Any]:
        """Commit new information that may contradict existing beliefs.

        For each proposition extracted from ``text`` we use the daemon's
        hypothetical machinery as a dry run: ``assume`` the new proposition into
        a forked context, then ``would_conflict_on_commit`` to see whether
        promoting it would clash with Real. We also check directly whether a
        belief asserting the *opposite* truth of the same fluent already exists.

        Resolution policy: **newer wins.** On a detected contradiction we retract
        the losing (older, opposite-truth) belief with a reason, then commit the
        new one. The new proposition is always committed to Real.

        Returns a report::

            {"added":     [{"memory_id","proposition","utterance"}, ...],
             "retracted": [{"memory_id","reason","fluent"}, ...],
             "conflicts": [{"new_fluent","conflicting_memory_id","detail"}, ...]}
        """
        propositions = extractor.extract_propositions(text)
        return self.revise_propositions(propositions, default_utterance=text,
                                        clarify=clarify)

    def revise_propositions(self, propositions: List[Dict[str, Any]],
                            default_utterance: Optional[str] = None,
                            source: str = "user-taught",
                            clarify: bool = False) -> Dict[str, Any]:
        """The LLM-free core of :meth:`revise`: commit pre-extracted
        propositions with contradiction detection and SOURCE-RANKED
        resolution; trust order (user-taught > tool-observed >
        llm-inferred) decides; recency only breaks ties within a rank.
        A newcomer outranked by a live incumbent is committed as evidence
        and immediately retracted with a receipt naming the incumbent
        (reported under ``"outranked"``), so a tool observation can never
        silently overwrite what the user taught. Scripted workloads (the
        T0.2 benchmark's extraction mode) and supervisors with structured
        inputs call this directly.

        With ``clarify=True``, a contradiction between SAME-RANK beliefs is
        not resolved by recency: nothing is committed or retracted, and the
        report carries a pending question (durable, answerable later via
        :meth:`resolve_clarification`) proposing both resolutions with
        their stakes; the T2.4 clarification flow.

        Propositions are committed IN LIST ORDER, and each sees its
        predecessors as live incumbents. A batch that contradicts itself
        therefore resolves exactly like two sequential calls: the later
        item is the newer belief (it wins a same-rank tie, or pends a
        question under ``clarify=True``). Callers whose input order is
        not a recency signal should not put contradicting facts in one
        batch."""
        added: List[Dict[str, Any]] = []
        retracted: List[Dict[str, Any]] = []
        conflicts: List[Dict[str, Any]] = []
        outranked: List[Dict[str, Any]] = []
        clarifications: List[Dict[str, Any]] = []
        new_rank = self.SOURCE_RANK.get(source, 3)

        for prop in propositions:
            kind = prop["kind"]
            fluent = prop["fluent"]
            utterance = prop.get("utterance") or default_utterance or ""
            wire_prop = {"kind": kind, "fluent": fluent}

            # (a) Dry-run via a hypothetical fork: would committing clash?
            hypo_detail = None
            try:
                hypo = self.client.assume(wire_prop, utterance=utterance)
                ctx_id = hypo.get("context_id")
                if ctx_id:
                    wc = self.client.would_conflict_on_commit(ctx_id)
                    if wc:
                        hypo_detail = wc
            except NeodymemError:
                hypo_detail = None

            # (b) Direct contradiction: an opposite-truth, mutually-exclusive,
            #     or functional-predicate belief over the same entity.
            #     Resolution is SOURCE-RANKED: if any live incumbent outranks
            #     the newcomer, the newcomer loses (committed as evidence,
            #     immediately retracted with a receipt); otherwise recency
            #     wins within/downward across ranks and the incumbents go.
            losers = self._find_conflicting_beliefs(kind, fluent)
            same_rank = [m for m in losers
                         if self._source_rank(m) == new_rank]
            incumbents_above = [m for m in losers
                                if self._source_rank(m) > new_rank]
            # Same-rank ties with clarify: ask, don't resolve. The pending
            # question is durable; nothing is committed or retracted. But a
            # higher-rank incumbent decides outright; asking about only the
            # same-rank tie would hide the belief that actually wins, and an
            # --adopt answer would then silently lose to it.
            if clarify and same_rank and not incumbents_above:
                clarifications.append(self._pend_clarification(
                    wire_prop, utterance, source, same_rank))
                continue
            if incumbents_above:
                resp = self.client.remember_proposition(wire_prop,
                                                        utterance=utterance)
                new_mid = resp["memory_id"]
                keeper = incumbents_above[0]
                keeper_src = (self._index.get(keeper) or {}).get("source")
                reason = ("outranked by existing %s belief %s (%s beats %s)"
                          % (keeper_src, keeper, keeper_src, source))
                try:
                    self.client.retract(new_mid, reason=reason)
                except NeodymemClientError as e:
                    conflicts.append({
                        "new_fluent": fluent,
                        "conflicting_memory_id": keeper,
                        "detail": ("retract of outranked newcomer %s FAILED"
                                   " (%s); it is still live" % (new_mid, e)),
                    })
                    continue
                outranked.append({"memory_id": new_mid, "kept": keeper,
                                  "reason": reason, "utterance": utterance})
                conflicts.append({"new_fluent": fluent,
                                  "conflicting_memory_id": keeper,
                                  "detail": reason})
                continue
            for losing_mid in losers:
                reason = ("superseded by newer %s belief: %s"
                          % (source, utterance)
                          if self._source_rank(losing_mid) == new_rank else
                          "overridden by higher-trust %s belief: %s"
                          % (source, utterance))
                loser_fluent = (self._index.get(losing_mid, {})
                                .get("proposition", {}).get("fluent"))
                try:
                    self.client.retract(losing_mid, reason=reason)
                    self._index.pop(losing_mid, None)
                    self._save_index()
                    # Retract now natively clips the event-calculus timeline:
                    # the daemon records a singleton nogood for the retracted
                    # memory's assumption, so the Init event it installed is no
                    # longer visible to holds_now / valid_range (respecting
                    # ATMS multi-support: a fluent independently supported by
                    # another live memory keeps holding). No compensating
                    # not_holds assertion is needed to make "newer wins"
                    # visible.
                    retracted.append({"memory_id": losing_mid,
                                      "reason": reason,
                                      "fluent": loser_fluent})
                    conflicts.append({
                        "new_fluent": fluent,
                        "conflicting_memory_id": losing_mid,
                        "detail": ("contradicts prior belief over the same "
                                   "entity; retracted (newer wins)"),
                    })
                except NeodymemClientError as e:
                    conflicts.append({
                        "new_fluent": fluent,
                        "conflicting_memory_id": losing_mid,
                        "detail": "retract failed: %s" % e,
                    })
            if not losers and hypo_detail is not None:
                conflicts.append({
                    "new_fluent": fluent,
                    "conflicting_memory_id": None,
                    "detail": hypo_detail,
                })

            # (c) Commit the new belief to Real.
            resp = self.client.remember_proposition(wire_prop,
                                                     utterance=utterance)
            mid = resp["memory_id"]
            self._record_index(mid, utterance, wire_prop, source=source)
            added.append({"memory_id": mid, "proposition": wire_prop,
                          "utterance": utterance, "source": source})

        return {"added": added, "retracted": retracted,
                "conflicts": conflicts, "outranked": outranked,
                "clarifications": clarifications}
