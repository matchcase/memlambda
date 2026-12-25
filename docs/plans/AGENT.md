# Demonstration Agent Plan: "memd"

v3; after two review rounds (kimi-k2.7-code on v1, deepseek-v4-pro on v2).
v3 additions: the crash-resume protocol summarized inline (§2.5) so this doc
stands alone; the memd.toml schema and lint catalog specified; pi-spike
contingency; linear-token runtime semantics; falsifiable dogfood milestone;
clock design for simulated time; defaults for every named limit.

## 1. What it is

**memd = a long-running workspace custodian.** It sits on a directory,
accepts taught facts and standing tasks, executes every action as a
typechecked λ-RTool program, remembers everything with receipts, survives
crashes mid-task, and revises beliefs out loud. Pitch: *an agent you can
leave running, and audit afterwards.*

## 2. Core design

- **Standing tasks as beliefs.** `memd task add "<NL>" --every <trigger>`
  commits the task and schedule as propositions; next-due is a fluent
  updated through the normal event API. **Scheduler state is durable**; the
  supervisor holds only reconstructible runtime state (connections,
  counters); anything lost with the process is rebuilt from neodymem on
  start. (v2 said "stateless"; that was wrong as stated.)
- **Verbs.** `teach` / `ask` / `why` / `task` / `log` / `beliefs` /
  `audit` / `replay`; `--json` everywhere. `ask` answers only from recalled
  justified beliefs with citations; empty recall → structured refusal
  `{"answer": null, "reason": "no-justified-belief", "needed": [...]}`.
- **Failure policies (defaults in `[limits]` of memd.toml).** Repair budget
  R = 4 rounds / 20k tokens; consecutive-failure pause threshold N = 3;
  backpressure → backoff ×3 then episode Failure with the verbatim error;
  LLM unavailable → Failure("llm-unavailable"), retry next trigger. Nothing
  is silently dropped; every give-up is an episode outcome with a reason.
- **Linear-token runtime semantics** (v2 gap): the executor mints one fresh
  token per Write-capable tool per episode at episode open; the interpreter
  tracks consumption (base λ-Tool semantics); each consumption is committed
  as an episode event BEFORE the external call (this is the intent log;
  §2.5), so a resumed episode knows which tokens are spent.

### 2.5 Crash-resume protocol (summary; source of truth: IMPROVEMENTS T2.1)

1. At synthesis: full λ-RTool source committed as an episode-scoped memory;
   execution starts only after the daemon acks (fsync barrier).
2. Before each Write-effect call: commit intent {episode, step-id,
   idempotency-key, args-hash, program-memory-id}; **wait for ack, then
   call** (write barrier ⇒ intent absent = call never issued).
3. After each call: commit outcome.
4. On startup: query open episodes (new protocol method); for each, load
   the checkpointed program by memory id (hash-verified, re-typechecked;
   structured `prelude-drift` error class), skip steps with outcomes,
   re-issue intent-without-outcome steps iff the tool declares idempotency
   (same key), else close-as-Failure citing the exact step.

## 3. Packaging A: standalone CLI (the paper artifact)

A0  **Distribution**: reproducible builds of both OCaml binaries; Docker as
    the guaranteed path; version handshake enforced; on mismatch the
    daemon refuses with a structured error (no negotiation) and
    `memd doctor` explains it.
A1  CLI skeleton (argparse, subcommands, --json).
    **Status 2026-07-08: A1 + A2 SHIPPED**; `agent/memd.py` (verbs: init /
    doctor / teach [--fact, LLM-free] / revise / ask [citations +
    structured refusal] / task [crash-resumable, skill-reusing] / resume /
    episodes / why / beliefs / skills [--demote] / log [provenance];
    --json everywhere), `agent/memd_tools.py` starter tools
    (workspace-bounded by policy), `agent/test_memd.py` in CI. memd.toml
    type strings ARE validated by the actual λ-RTool checker; lint v1 =
    {raw String return, missing effect annotation}. Per-invocation daemon
    lifecycle; the always-on supervisor is A3.
A2  **memd.toml → prelude** (specified, v2 gap):
    ```toml
    [limits]  repair_rounds = 4  repair_tokens = 20000  pause_after = 3
    [tool.sqlite_query]
    entrypoint = "memd_tools.sqlite:query"
    type = "String<sink=SQL[Final]> -{Read}-> {rows: List String}"
    idempotency = "none"          # or "key"; tool accepts idem. key
    timeout_s = 30
    ```
    The `type` string is parsed by the **actual λ-RTool parser**; no
    custom TOML↔type mapping to drift. Loader assembles the prelude,
    typechecks it, runs the audit command. **Lint catalog**: raw String
    return reachable from any sink argument; missing effect annotation;
    parameter named `*_id` without a Brand; unbounded Int where [limits]
    declares a domain; sink-typed binder outside the closed keyword family.
    Starter tools ship as a default TOML users extend (read_file, list_dir,
    sqlite_query, http_get taint-source, write_report Write+linear, notify).
A3  Supervisor + durable triggers. **Clock design** (v2 gap): triggers
    consult a Clock abstraction; demo mode accelerates the supervisor's
    clock only; fluent updates flow through the normal event API with real
    daemon timestamps (append order unaffected); next-due stores absolute
    times computed via the Clock. File-watch = stat-poll first; inotify
    only if a demo needs it (decision recorded).
    **Status 2026-07-08: A3 SHIPPED, plus the A5 pause policy and the A6
    lease**; `agent/supervisor.py` (Clock/AccelClock per the spec;
    `StandingStore`: standingTask/standingDue/standingPaused propositions,
    schedule changes retract-with-reason; `Supervisor`: resume-then-run,
    graceful SIGINT/SIGTERM, heartbeat lease, exceptions out of a run are
    recorded failures feeding the pause_after policy; nothing silently
    dropped). memd verbs: `standing add/list/rm/resume`, `run [--accel]
    [--ticks] [--for]`; `doctor` now warns on a stale lease and defers to
    a live one. `agent/test_standing.py` in CI (25 checks, incl. the full
    fail→demote→llm-unavailable→pause cascade under a 600× clock).
    Remaining from §2: repair budget R, backpressure backoff (needs live
    LLM in the loop); file-watch triggers (interval-only today).
A4  Crash-resume integration per §2.5.                 [needs IMPROVEMENTS T2.1]
A5  Failure policies per §2.                            [needs A3]
A6  `memd doctor`: daemon socket, binary versions, LLM driver availability,
    prelude validity, disk space, **orphaned episodes** = open marker with
    no close AND no live supervisor lease (lease = heartbeat fluent).
A7  `memd demo`: deterministic scripted demo; `--show-rejected` replays a
    canned naive injection program through the LIVE typechecker (real
    rejection, reproducible); live-synthesis mode behind a flag.
    [needs A3; beat 3 additionally needs A4: edge was missing in v2]
    **Status 2026-07-08: SHIPPED**; `agent/demo_memd.py` (also `memd
    demo`), all five beats of §5, each asserted (exit 0 = all held), in
    CI. Canned program text, everything else live: beat 2's naive
    injection is rejected by the real typechecker verbatim (`String<raw>
    is not a subtype of String<sink=SQL[Final]>`) while the safe template
    runs the HOSTILE input against a real sqlite; beat 3 SIGKILLs a child
    after the external write lands and resumes exactly-once (2 physical
    lines, 1 idempotency key); beat 5 runs ~60 episodes at 600× with a
    flaky tool absorbed by policy (fail, fail, resynthesize, recover,
    reuse). `--live` swaps in real synthesis. The demo workspace is kept
    for post-hoc audit. Remaining: `beliefs --diff` nicety (beat 4 shows
    before/after lists instead).
A8  Quickstart: 10-minute stranger-proof script.

## 4. Packaging B: pi harness (the daily-driver proof)

B0  **pi spike** with contingency (v2 gap): validate extension API, custom
    tool registration, structured JSON returns. **If pi cannot support
    this**: fall back to a wrapper CLI (`memd exec "<NL action>"`) callable
    from any agent's bash tool, plus a documented recipe; Packaging B
    degrades gracefully and the demo (Packaging A) is unaffected.
B1  Extension manifest + tool schemas.                  [needs B0]
B2  Passthrough tools memd_teach/ask/why.               [needs B1, A2]
B3  Typed-exec tool: NL action → synthesize → typecheck → execute; on
    rejection the type error goes back to pi visibly.   [needs B1, A2]
B4  **Dogfood milestone, falsifiable** (v2 gap): 50 daemon-logged episodes
    (begin/end pairs) across ≥3 distinct standing tasks on this repo with
    **zero manual state repair** = zero operations outside memd verbs
    (direct DB/log/file edits of memd state, unexplained restarts).
    `teach` corrections are normal operation, not repair. Verdict is
    computable from `memd log --json` + shell history.

## 5. The scripted demo (beats ↔ paper claims)

1. teach + ask + `why` receipts                                  ↔ C3
2. standing task; `--show-rejected` naive variant rejected with verbatim
   type error; safe template runs                                ↔ C1
3. `kill -9` mid-task; restart; resume-or-abort with reason; report line
   exactly once                                                  ↔ C2
4. contradicting teach (the staging-db readOnly↔writable pair; same
   worked example as the paper) → retraction with reason →
   `memd beliefs --diff`                                         ↔ C3
5. accelerated-clock overnight: N episodes, failures handled per policy,
   zero babysitting; real elapsed-time evidence comes from B4    ↔ thesis

## 6. Honesty constraints (README verbatim)

- Host tools run with host authority; memd bounds data flow into declared
  sinks; it is not a sandbox.
- Ill-typed programs never run; well-typed is not wise. Steering picks
  among audit-clean well-typed programs; the audit log is the mitigation.
- Tool signatures: value refinements are boundary-verified; provenance
  declarations (sanitizers, brands) are the audited trust base.

## 7. Work-item graph (A4→A7 edge fixed)

```
A0 ─► A1 ─► A2 ─┬─► A3 ─► A5 ─► A7 ─► A8
                │        A4 ───┘ (beat 3)   A4 ◄── IMPROVEMENTS T2.1
                ├─► B0 ─► B1 ─► B2/B3 ─► B4
                └─► A6
demo beats 1,2,4 need A1–A3; beat 3 needs A4; beat 5 needs A5 + Clock
```
