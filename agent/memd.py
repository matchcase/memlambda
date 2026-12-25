#!/usr/bin/env python3
"""memd: a long-running workspace custodian you can audit afterwards.

The demonstration agent from docs/plans/AGENT.md (packaging A1 + A2): every
action is a typechecked λ-RTool program, every belief has a ``why``, tasks
survive process death (intent-log crash resume), and successful programs
become reusable skills. This module is the CLI; the machinery lives in
agent.py / resume.py / skills.py.

Usage (every verb accepts --json for machine-readable output):

  memd -C DIR init                      scaffold memd.toml in a workspace
  memd -C DIR doctor                    config/prelude/daemon health checks
  memd -C DIR teach "<text>"            LLM extraction -> justified memories
  memd -C DIR teach --fact "pred(a,b)"  structured teach, no LLM
                                        (prefix ! for not_holds)
  memd -C DIR revise "<text>"           contradiction-aware update
                                        (--fact works here too; --clarify
                                        turns a same-rank contradiction
                                        into a durable pending QUESTION
                                        instead of resolving by recency)
  memd -C DIR clarify [<id> --adopt|--keep]
                                        list pending questions, or answer
                                        one (adopt = old belief retracts
                                        with a receipt; keep = the new
                                        statement stays evidence only)
  memd -C DIR ask "<question>"          answer FROM MEMORY ONLY, with
                                        citations; refuses when nothing
                                        justified is recalled
  memd -C DIR task "<natural language>" synthesize + typecheck + execute
                                        against the configured tools,
                                        crash-resumably
  memd -C DIR resume                    recover episodes a dead process left
  memd -C DIR episodes                  open episodes (daemon-listed)
  memd -C DIR why <memory-id>           the justification chain, verbatim
  memd -C DIR beliefs                   live taught/derived memories
  memd -C DIR skills [--demote ID --reason R]
  memd -C DIR log                       prompt-provenance tail (what reached
                                        which decision)
  memd -C DIR standing add "<task>" --every 5m
                                        commit a standing task (a BELIEF:
                                        durable, receipted, listed in
                                        beliefs) due immediately
  memd -C DIR standing list|rm ID|resume ID
  memd -C DIR run [--accel N] [--ticks N] [--for SECS]
                                        the supervisor: recover interrupted
                                        episodes, then run standing tasks
                                        when due until stopped (SIGINT/
                                        SIGTERM stop it gracefully);
                                        --accel speeds up ONLY the
                                        supervisor's clock (demo mode)

Configuration is ``memd.toml`` in the workspace. Tool ``type`` strings are
validated by the ACTUAL λ-RTool typechecker at load (assembled into a
prelude and checked), so nothing in the TOML can drift from the type
system; a small lint pass warns about weak signatures. Parsed with stdlib
tomllib on Python 3.11+, else with a built-in reader covering the schema
subset memd uses (tables, string/int/bool values, arrays of strings).

Each invocation owns the daemon for its lifetime (start, verb, clean stop),
so run ONE memd process per workspace at a time; a running supervisor
(``memd run``) writes a heartbeat lease naming its pid, and ``memd
doctor`` uses it to tell live supervision from orphaned episodes.

Python 3.9 compatible, standard library only.
"""

import argparse
import importlib
import json
import os
import re
import signal
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from agent import MemLambdaAgent  # noqa: E402
from neodymem_client import NeodymemClientError  # noqa: E402
import synthesizer as syn  # noqa: E402

STARTER_TOML = '''\
# memd workspace configuration (see: python3 memd.py --help)

[limits]
repair_rounds = 4
repair_tokens = 20000
pause_after = 3

[memory]
# Predicate pairs that cannot both hold for the same entity, and
# predicates functional in their first argument: this is where the
# contradiction taxonomy is DECLARED (stores without such a place
# cannot express it -- see agent/bench_consistency.py).
mutex = ["readOnly writable", "online offline"]
functional = ["ownedBy"]

# Tools. `type` is real lambda-rtool syntax, validated by the actual
# typechecker at load. `idempotency = "key"` means the implementation
# dedups on the idempotency_key it is passed, which lets crash resume
# re-issue an in-doubt call safely; "none" means an in-doubt call fails
# the resume with a receipt instead.

[tool.read_file]
entrypoint = "memd_tools:read_file"
type = "{path: String} -{Read}-> {content: String}"
idempotency = "none"

[tool.list_dir]
entrypoint = "memd_tools:list_dir"
type = "{path: String} -{Read}-> {entries: List String}"
idempotency = "none"

[tool.append_note]
entrypoint = "memd_tools:append_note"
type = "{path: String, text: String} -{Write}-> {ok: Bool}"
idempotency = "key"
'''


# ----------------------------------------------------------------------
# memd.toml loading (tomllib when available, schema-subset reader else)
# ----------------------------------------------------------------------

def _mini_toml(text):
    """Reader for the memd.toml schema subset: [dotted.tables],
    key = "string" | int | true/false | ["array", "of", "strings"]."""
    root = {}
    table = root
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("[") and line.endswith("]"):
            table = root
            for part in line[1:-1].strip().split("."):
                table = table.setdefault(part.strip(), {})
            continue
        if "=" not in line:
            raise ValueError("memd.toml line %d: expected key = value" % lineno)
        key, _, val = line.partition("=")
        key, val = key.strip(), val.strip()
        if val.startswith('"') and val.endswith('"'):
            table[key] = val[1:-1]
        elif val.startswith("[") and val.endswith("]"):
            items = re.findall(r'"((?:[^"\\]|\\.)*)"', val)
            table[key] = items
        elif val in ("true", "false"):
            table[key] = val == "true"
        else:
            try:
                table[key] = int(val)
            except ValueError:
                raise ValueError("memd.toml line %d: unsupported value %r"
                                 % (lineno, val))
    return root


def load_config(workdir):
    path = os.path.join(workdir, "memd.toml")
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
    try:
        import tomllib  # Python 3.11+
        return tomllib.loads(text)
    except ImportError:
        return _mini_toml(text)


# ----------------------------------------------------------------------
# Config -> prelude, lint, tools
# ----------------------------------------------------------------------

def build_prelude(config):
    """Assemble the tool prelude from config; returns (prelude_text, decls)
    where decls is {name: {"type","idempotency","entrypoint","effects"}}."""
    decls = {}
    lines = []
    for name, spec in (config.get("tool") or {}).items():
        if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", name):
            raise ValueError("tool name %r is not a valid identifier" % name)
        tsig = spec.get("type")
        if not tsig:
            raise ValueError("tool %r has no type" % name)
        m = re.search(r"-\{([^}]*)\}->", tsig)
        effects = [e.strip() for e in m.group(1).split(",")] if m else []
        decls[name] = {"type": tsig,
                       "idempotency": spec.get("idempotency", "none"),
                       "entrypoint": spec.get("entrypoint"),
                       "effects": effects}
        lines.append("tool %s : %s;" % (name, tsig))
    return "\n".join(lines), decls


def validate_prelude(prelude):
    """Typecheck the assembled prelude with the ACTUAL λ-RTool checker
    (declarations + a trivial body). Returns (ok, errors_text)."""
    if not prelude.strip():
        return True, ""
    ok, detail = syn.typecheck(prelude + "\n0\n")
    if ok:
        return True, ""
    errs = detail.get("errors") or ["unknown error"]
    return False, "; ".join(str(e) for e in errs)


def lint_prelude(decls):
    """The AGENT.md lint catalog, v1 subset. Returns a list of warnings."""
    warnings = []
    for name, d in decls.items():
        if not re.search(r"-\{[^}]*\}->", d["type"]):
            warnings.append("tool %s: no effect annotation (-{...}->); "
                            "effects default to nothing being declared"
                            % name)
        ret = d["type"].split("->")[-1]
        if re.search(r"\bString\b(?!<)", ret):
            warnings.append("tool %s: returns a raw String (no refinement); "
                            "hostile content in it reaches sinks as far as "
                            "the taint discipline allows" % name)
        if "Write" in d["effects"] and d["idempotency"] not in ("key", "none"):
            warnings.append("tool %s: Write effect with unknown idempotency "
                            "%r" % (name, d["idempotency"]))
    return warnings


def resolve_tools(decls):
    """Import each tool's entrypoint ('module:function'). Returns
    (tools, write_tools) as handle_task expects them."""
    tools = {}
    write_tools = {}
    for name, d in decls.items():
        ep = d.get("entrypoint")
        if not ep or ":" not in ep:
            raise ValueError("tool %r: entrypoint must be 'module:function'"
                             % name)
        mod_name, _, fn_name = ep.partition(":")
        mod = importlib.import_module(mod_name)
        tools[name] = getattr(mod, fn_name)
        if "Write" in d["effects"]:
            write_tools[name] = d["idempotency"]
    return tools, write_tools


# ----------------------------------------------------------------------
# Structured facts (teach/revise --fact, no LLM)
# ----------------------------------------------------------------------

FACT_RE = re.compile(r"^(!?)\s*([A-Za-z_][A-Za-z0-9_]*)\s*"
                     r"\(\s*([^)]*?)\s*\)$")


def parse_fact(text):
    """'pred(a)' / 'pred(a, b)' / '!pred(a)' -> a wire proposition."""
    m = FACT_RE.match(text.strip())
    if not m:
        raise ValueError("--fact expects pred(arg[, arg...]) or "
                         "!pred(...), got %r" % text)
    neg, pred, argstr = m.groups()
    args = [a.strip() for a in argstr.split(",")] if argstr.strip() else []
    return {"kind": "not_holds" if neg else "holds",
            "fluent": {"predicate": pred,
                       "args": [{"kind": "id", "value": a} for a in args]},
            "utterance": text.strip()}


# ----------------------------------------------------------------------
# Agent context
# ----------------------------------------------------------------------

def open_agent(workdir, config):
    mem = config.get("memory") or {}
    mutex = [g.split() for g in mem.get("mutex", [])]
    functional = mem.get("functional", [])
    prelude, decls = build_prelude(config)
    ok, errs = validate_prelude(prelude)
    if not ok:
        raise SystemExit("memd: prelude does not typecheck: %s" % errs)
    import memd_tools
    memd_tools.WORKSPACE = os.path.abspath(workdir)
    # neodymem init requires the PARENT to exist (and the substrate dir
    # itself not to); .memd/ holds substrate + sidecars + journals.
    os.makedirs(os.path.join(workdir, ".memd"), exist_ok=True)
    agent = MemLambdaAgent(os.path.join(workdir, ".memd", "substrate"),
                           tool_decls=prelude,
                           mutex_predicates=mutex,
                           functional_predicates=functional)
    return agent, decls


def emit(args, human_lines, payload):
    if args.json:
        print(json.dumps(payload, indent=2, default=str))
    else:
        for line in human_lines:
            print(line)


# ----------------------------------------------------------------------
# Verbs
# ----------------------------------------------------------------------

def cmd_init(args):
    path = os.path.join(args.workdir, "memd.toml")
    if os.path.exists(path):
        print("memd: %s already exists; not overwriting" % path)
        return 1
    os.makedirs(args.workdir, exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(STARTER_TOML)
    print("initialized memd workspace: %s" % path)
    print("next: memd -C %s doctor" % args.workdir)
    return 0


def cmd_doctor(args):
    checks = []

    def check(name, ok, detail=""):
        checks.append({"check": name, "ok": bool(ok), "detail": detail})

    from agent import NEODYMEM_BIN
    check("daemon binary", os.path.exists(NEODYMEM_BIN), NEODYMEM_BIN)
    check("typechecker binary", os.path.exists(syn.CLI), syn.CLI)
    config = None
    try:
        config = load_config(args.workdir)
        check("memd.toml parses", True)
    except (OSError, ValueError) as e:
        check("memd.toml parses", False, str(e))
    warnings = []
    if config is not None:
        try:
            prelude, decls = build_prelude(config)
            ok, errs = validate_prelude(prelude)
            check("prelude typechecks (real λ-RTool checker)", ok, errs)
            warnings = lint_prelude(decls)
            try:
                resolve_tools(decls)
                check("tool entrypoints import", True)
            except Exception as e:  # noqa: BLE001 - report, don't crash
                check("tool entrypoints import", False, str(e))
        except ValueError as e:
            check("prelude assembles", False, str(e))
        # Supervisor lease (A6): a live supervisor owns the workspace's
        # daemon; don't start a second one under it; a stale lease (pid
        # gone, or heartbeat old enough that a live pid is probably a
        # recycled one) means a supervisor died uncleanly (its episodes
        # are orphans until the next run/resume recovers them).
        import supervisor as sup
        lease_path = os.path.join(args.workdir, ".memd", "substrate.lease")
        lease_pid, lease_st = sup.lease_state(lease_path)
        if lease_st == "live":
            check("supervisor lease", True,
                  "live supervisor pid %s owns this workspace; its open "
                  "episodes are in flight, not orphaned" % lease_pid)
        else:
            if lease_st == "stale":
                warnings.append("stale supervisor lease (pid %s is gone "
                                "or its heartbeat stopped): a supervisor "
                                "died without cleanup; open episodes will "
                                "be recovered on the next memd run / "
                                "memd resume" % lease_pid)
            try:
                agent, _decls = open_agent(args.workdir, config)
                open_eps = agent.client.list_episodes()
                check("daemon starts + handshake", True)
                check("no orphaned episodes", not open_eps,
                      "%d open (run: memd resume)" % len(open_eps))
                agent.close()
            except Exception as e:  # noqa: BLE001
                check("daemon starts + handshake", False, str(e))
    bad = [c for c in checks if not c["ok"]]
    lines = ["%s %s%s" % ("ok " if c["ok"] else "FAIL", c["check"],
                          (": " + c["detail"]) if c["detail"] else "")
             for c in checks]
    lines += ["warn %s" % w for w in warnings]
    lines.append("doctor: %s" % ("healthy" if not bad
                                 else "%d problem(s)" % len(bad)))
    emit(args, lines, {"checks": checks, "warnings": warnings,
                       "healthy": not bad})
    return 0 if not bad else 1


def _with_agent(args, fn):
    config = load_config(args.workdir)
    agent, decls = open_agent(args.workdir, config)
    try:
        return fn(agent, config, decls)
    finally:
        agent.close()


def _revision_lines(report, verb="remembered"):
    lines = ["%s %s  %s" % (verb, r["memory_id"], r.get("utterance") or "")
             for r in report["added"]]
    lines += ["retracted %s  (%s)" % (r["memory_id"], r["reason"])
              for r in report["retracted"]]
    lines += ["NOT adopted: %s  (%s)" % (r["utterance"], r["reason"])
              for r in report.get("outranked", [])]
    lines += ["NEEDS CLARIFICATION %s: %s" % (c["clarification_id"],
                                              c["question"])
              for c in report.get("clarifications", [])]
    if report.get("clarifications"):
        lines.append("(answer with: memd clarify <id> --adopt | --keep)")
    return lines


def cmd_teach(args):
    def run(agent, _config, _decls):
        if args.fact:
            prop = parse_fact(args.text)
            report = agent.revise_propositions([prop], source=args.source,
                                               clarify=args.clarify)
        else:
            records = agent.teach(args.text)
            report = {"added": records, "retracted": [], "conflicts": [],
                      "outranked": [], "clarifications": []}
        emit(args, _revision_lines(report), report)
        return 4 if report.get("clarifications") else 0
    return _with_agent(args, run)


def cmd_revise(args):
    def run(agent, _config, _decls):
        if args.fact:
            report = agent.revise_propositions([parse_fact(args.text)],
                                               source=args.source,
                                               clarify=args.clarify)
        else:
            report = agent.revise(args.text, clarify=args.clarify)
        lines = _revision_lines(report, verb="added")
        if not report["retracted"] and not report["conflicts"] \
                and not report.get("clarifications"):
            lines.append("no contradictions detected")
        emit(args, lines, report)
        return 4 if report.get("clarifications") else 0
    return _with_agent(args, run)


def cmd_clarify(args):
    def run(agent, _config, _decls):
        if not args.id:
            pend = agent._load_clarifications()
            rows = [dict(rec, id=cid) for cid, rec in sorted(pend.items())]
            lines = ["%s  %s" % (r["id"], r["question"]) for r in rows] \
                or ["no pending clarifications"]
            emit(args, lines, {"pending": rows})
            return 0
        if args.adopt == args.keep:
            print("memd: answer with exactly one of --adopt / --keep")
            return 2
        try:
            report = agent.resolve_clarification(args.id, adopt=args.adopt)
        except KeyError as e:
            emit(args, ["memd: %s" % e], {"error": str(e)})
            return 1
        except NeodymemClientError as e:
            emit(args, ["memd: resolving %s failed (%s); the question is "
                        "still pending; retry" % (args.id, e)],
                 {"error": str(e), "pending": args.id})
            return 1
        emit(args, _revision_lines(report, verb="added"), report)
        return 0
    return _with_agent(args, run)


def cmd_ask(args):
    def run(agent, _config, _decls):
        hits = agent._recall_with_utterances(args.text, k=args.k)
        cited = [h for h in hits if h.get("utterance")
                 and not agent.skills.is_skill(h["memory_id"])
                 and not agent._is_scheduler_meta(h["memory_id"])
                 and (h.get("score") or 0) >= 0.15]
        if not cited:
            payload = {"answer": None, "reason": "no-justified-belief",
                       "needed": [args.text]}
            emit(args, ["I hold no justified belief about that.",
                        "(teach me: memd teach \"...\")"], payload)
            return 3
        lines = ["From memory (with receipts):"]
        lines += ["  - %s  [%s, score %.2f]"
                  % (h["utterance"], h["memory_id"], h.get("score") or 0)
                  for h in cited]
        lines.append("(justify any line: memd why <memory-id>)")
        emit(args, lines, {"answer": [h["utterance"] for h in cited],
                           "citations": cited})
        return 0
    return _with_agent(args, run)


def cmd_task(args):
    def run(agent, _config, decls):
        tools, write_tools = resolve_tools(decls)
        result = agent.handle_task(args.text, tools=tools,
                                   write_tools=write_tools)
        lines = []
        if result.skill_used:
            lines.append("reused skill %s (zero synthesis calls)"
                         % result.skill_used)
        if result.skill_rejected:
            lines.append("skill %(skill_id)s refused (%(kind)s): %(reason)s"
                         % result.skill_rejected)
        lines.append("episode  %s" % result.episode_id)
        lines.append("typed    %s%s" % (result.well_typed,
                                        "  :: %s" % result.inferred_type
                                        if result.inferred_type else ""))
        if result.program:
            lines.append("program  |")
            lines += ["         | " + ln
                      for ln in result.program.splitlines()]
        lines.append("ok       %s" % result.ok)
        lines.append("value    %r" % (result.value,))
        if result.exec_result is not None and result.exec_result.error:
            lines.append("error    %s" % result.exec_result.error)
        if result.promoted_skill_id:
            lines.append("promoted skill %s" % result.promoted_skill_id)
        payload = {"episode_id": result.episode_id, "ok": result.ok,
                   "well_typed": result.well_typed, "value": result.value,
                   "inferred_type": result.inferred_type,
                   "program": result.program,
                   "attempts": len(result.attempts),
                   "error": result.exec_result.error
                   if result.exec_result else None,
                   "skill_used": result.skill_used,
                   "skill_rejected": result.skill_rejected,
                   "promoted_skill_id": result.promoted_skill_id,
                   "prompt_memory_ids": result.prompt_memory_ids}
        emit(args, lines, payload)
        return 0 if result.ok else 1
    return _with_agent(args, run)


def cmd_resume(args):
    def run(agent, _config, decls):
        tools, write_tools = resolve_tools(decls)
        reports = agent.resume_interrupted(tools, write_tools=write_tools)
        if not reports:
            emit(args, ["nothing to resume"], {"resumed": []})
            return 0
        lines = []
        for r in reports:
            lines.append("%s  %s: %s" % (r["episode_id"], r["action"],
                                         r["reason"]))
        payload = {"resumed": [{k: v for k, v in r.items()
                                if k != "exec_result"} for r in reports]}
        emit(args, lines, payload)
        return 0 if all(r["action"] in ("completed", "closed_unstarted")
                        for r in reports) else 1
    return _with_agent(args, run)


def cmd_episodes(args):
    def run(agent, _config, _decls):
        eps = agent.client.list_episodes()
        lines = ["%s  %s" % (e["episode_id"], e["name"]) for e in eps] \
            or ["no open episodes"]
        emit(args, lines, {"open": eps})
        return 0
    return _with_agent(args, run)


def cmd_why(args):
    def run(agent, _config, _decls):
        text = agent.explain(args.memory_id)
        emit(args, [text], {"memory_id": args.memory_id, "why": text})
        return 0
    return _with_agent(args, run)


def cmd_beliefs(args):
    def run(agent, _config, _decls):
        rows = [{"memory_id": mid, "utterance": rec.get("utterance")}
                for mid, rec in sorted(agent._index.items())]
        lines = ["%s  %s" % (r["memory_id"], r["utterance"])
                 for r in rows] or ["no beliefs recorded"]
        emit(args, lines, {"beliefs": rows})
        return 0
    return _with_agent(args, run)


def cmd_skills(args):
    def run(agent, _config, _decls):
        if args.demote:
            agent.skills.demote(args.demote,
                                args.reason or "demoted via memd skills")
            emit(args, ["demoted %s" % args.demote],
                 {"demoted": args.demote})
            return 0
        rows = []
        for sid, e in sorted(agent.skills.skills.items()):
            demoted = agent.skills._retract_reason(sid)
            rows.append({"skill_id": sid, "task": e.get("task"),
                         "uses": e.get("uses"), "failures": e.get("failures"),
                         "demoted": demoted})
        lines = ["%s  uses=%s%s  %s"
                 % (r["skill_id"], r["uses"],
                    "  DEMOTED(%s)" % r["demoted"] if r["demoted"] else "",
                    r["task"]) for r in rows] or ["no skills promoted yet"]
        emit(args, lines, {"skills": rows})
        return 0
    return _with_agent(args, run)


def cmd_standing(args):
    import supervisor as sup

    def run(agent, _config, _decls):
        store = sup.StandingStore(agent)
        if args.action == "add":
            if not args.arg or not args.every:
                print("usage: memd standing add \"<task>\" --every 5m")
                return 2
            try:
                every = sup.parse_every(args.every)
                slug = store.add(args.arg, every, time.time())
            except ValueError as e:
                emit(args, ["memd: %s" % e], {"error": str(e)})
                return 1
            emit(args, ["standing %s  every %ds  %s"
                        % (slug, every, args.arg)],
                 {"id": slug, "every_s": every, "task": args.arg})
            return 0
        if args.action == "list":
            rows = store.list()
            lines = []
            for r in rows:
                state = ("PAUSED: %s" % r["paused"]["reason"]
                         if r["paused"] else "active")
                lines.append("%s  every %ds  runs=%d streak=%d  [%s]  %s"
                             % (r["id"], r["every_s"], r["runs"],
                                r["streak"], state, r["task"]))
            emit(args, lines or ["no standing tasks"], {"standing": rows})
            return 0
        if not args.arg:
            print("usage: memd standing %s <id>" % args.action)
            return 2
        if args.action == "rm":
            found = store.remove(args.arg, args.reason
                                 or "removed via memd standing rm")
            emit(args, ["removed %s" % args.arg if found
                        else "no standing task %s" % args.arg],
                 {"removed": args.arg if found else None})
            return 0 if found else 1
        # action == "resume": lift a failure-policy pause (receipt survives).
        found = store.resume(args.arg)
        emit(args, ["resumed %s" % args.arg if found
                    else "%s is not paused" % args.arg],
             {"resumed": args.arg if found else None})
        return 0 if found else 1
    return _with_agent(args, run)


def cmd_run(args):
    import supervisor as sup

    def run(agent, config, decls):
        # One supervisor per workspace, enforced: a second one would fire
        # the same due tasks (duplicate real side effects; episode ids
        # differ, so idempotency keys do not dedupe across processes) and
        # clobber the run counters. A stale lease is fine: it means the
        # owner died and this run is the recovery.
        lease_pid, lease_st = sup.lease_state(agent.substrate_dir + ".lease")
        if lease_st == "live":
            emit(args, ["memd: supervisor pid %s already owns this "
                        "workspace (lease heartbeat is fresh); refusing "
                        "to start a second one" % lease_pid],
                 {"error": "lease-held", "pid": lease_pid})
            return 1
        tools, write_tools = resolve_tools(decls)
        clock = sup.AccelClock(args.accel) if args.accel != 1.0 \
            else sup.Clock()
        limits = config.get("limits") or {}

        def on_event(ev):
            if args.json:
                return
            print("%s %s  ep=%s  %s" % ("ok  " if ev["ok"] else "FAIL",
                                        ev["id"], ev["episode_id"] or "-",
                                        ev["reason"]))
            if ev["paused"]:
                print("     %s PAUSED: %s" % (ev["id"], ev["paused"]))

        supv = sup.Supervisor(agent, tools, write_tools, clock=clock,
                              pause_after=int(limits.get("pause_after", 3)),
                              poll_s=args.poll, on_event=on_event)
        prev_int = signal.signal(signal.SIGINT, lambda *_a: supv.stop())
        prev_term = signal.signal(signal.SIGTERM, lambda *_a: supv.stop())
        try:
            resumed = supv.start()
            if not args.json:
                for r in resumed:
                    print("resumed %s  %s: %s" % (r["episode_id"],
                                                  r["action"], r["reason"]))
            report = supv.run(max_ticks=args.ticks, run_for=args.run_for)
        finally:
            signal.signal(signal.SIGINT, prev_int)
            signal.signal(signal.SIGTERM, prev_term)
        payload = {"ticks": report["ticks"], "events": report["events"],
                   "clock_elapsed": report["clock_elapsed"],
                   "resumed": [{k: v for k, v in r.items()
                                if k != "exec_result"}
                               for r in report["resumed"]]}
        emit(args, ["supervisor: %d tick(s), %d run(s), clock elapsed %.0fs"
                    % (report["ticks"], len(report["events"]),
                       report["clock_elapsed"])], payload)
        return 0
    return _with_agent(args, run)


def cmd_demo(args):
    import demo_memd
    return demo_memd.demo(live=args.live, show_rejected=args.show_rejected)


def cmd_log(args):
    sub = os.path.join(args.workdir, ".memd", "substrate")
    path = sub + ".provenance.jsonl"
    rows = []
    try:
        with open(path, "r", encoding="utf-8") as fh:
            rows = [json.loads(ln) for ln in fh if ln.strip()]
    except OSError:
        pass
    rows = rows[-args.n:]
    lines = ["%s  %-12s %-40s inputs=%d"
             % (r.get("episode_id"), r.get("kind"),
                (r.get("task") or "")[:40], len(r.get("memory_ids") or []))
             for r in rows] or ["no provenance records yet"]
    emit(args, lines, {"provenance": rows})
    return 0


# ----------------------------------------------------------------------

def main(argv=None):
    ap = argparse.ArgumentParser(
        prog="memd", description="a workspace custodian with receipts")
    ap.add_argument("-C", dest="workdir", default=".",
                    help="memd workspace directory (default: .)")
    sub = ap.add_subparsers(dest="verb", required=True)

    sub.add_parser("init")
    sub.add_parser("doctor").add_argument("--json", action="store_true")
    for name in ("teach", "revise"):
        p = sub.add_parser(name)
        p.add_argument("text")
        p.add_argument("--fact", action="store_true",
                       help="structured pred(args) form, no LLM")
        p.add_argument("--source", default="user-taught",
                       choices=["user-taught", "tool-observed",
                                "llm-inferred"],
                       help="trust rank of this information (revision "
                            "resolves contradictions by trust order)")
        p.add_argument("--clarify", action="store_true",
                       help="on a SAME-RANK contradiction, ask instead of "
                            "resolving by recency (exit 4; answer with "
                            "memd clarify)")
        p.add_argument("--json", action="store_true")
    p = sub.add_parser("clarify")
    p.add_argument("id", nargs="?",
                   help="pending question id (omit to list)")
    p.add_argument("--adopt", action="store_true",
                   help="believe the new statement; the old belief "
                        "retracts with a receipt")
    p.add_argument("--keep", action="store_true",
                   help="keep the old belief; the new statement is "
                        "recorded as evidence only")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("ask")
    p.add_argument("text")
    p.add_argument("-k", type=int, default=6)
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("task")
    p.add_argument("text")
    p.add_argument("--json", action="store_true")
    sub.add_parser("resume").add_argument("--json", action="store_true")
    sub.add_parser("episodes").add_argument("--json", action="store_true")
    p = sub.add_parser("why")
    p.add_argument("memory_id")
    p.add_argument("--json", action="store_true")
    sub.add_parser("beliefs").add_argument("--json", action="store_true")
    p = sub.add_parser("skills")
    p.add_argument("--demote", metavar="SKILL_ID")
    p.add_argument("--reason")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("log")
    p.add_argument("-n", type=int, default=20)
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("standing")
    p.add_argument("action", choices=["add", "list", "rm", "resume"])
    p.add_argument("arg", nargs="?",
                   help="task text (add) or standing-task id (rm/resume)")
    p.add_argument("--every", help="interval: 30s / 5m / 2h (add)")
    p.add_argument("--reason")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("run")
    p.add_argument("--accel", type=float, default=1.0,
                   help="speed up the supervisor's clock only (demo mode)")
    p.add_argument("--ticks", type=int,
                   help="stop after N supervisor ticks (tests/demos)")
    p.add_argument("--for", dest="run_for", type=float,
                   help="stop after this many supervisor-clock seconds")
    p.add_argument("--poll", type=float, default=2.0,
                   help="poll interval in supervisor-clock seconds")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("demo",
                       help="the scripted five-beat demo (fresh scratch "
                            "workspace; -C is ignored)")
    p.add_argument("--live", action="store_true")
    p.add_argument("--show-rejected", action="store_true",
                   dest="show_rejected")

    args = ap.parse_args(argv)
    handlers = {"init": cmd_init, "doctor": cmd_doctor, "teach": cmd_teach,
                "revise": cmd_revise, "ask": cmd_ask, "task": cmd_task,
                "resume": cmd_resume, "episodes": cmd_episodes,
                "why": cmd_why, "beliefs": cmd_beliefs,
                "skills": cmd_skills, "log": cmd_log,
                "standing": cmd_standing, "run": cmd_run,
                "demo": cmd_demo, "clarify": cmd_clarify}
    return handlers[args.verb](args)


if __name__ == "__main__":
    sys.exit(main())
