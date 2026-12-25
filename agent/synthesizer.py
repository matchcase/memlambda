"""Program-synthesis layer for the memlambda agent.

Synthesizes λ-RTool (lambda-rtool) programs from a natural-language task plus
caller-provided tool declarations, typechecks them with the prebuilt CLI, and
runs a repair loop that feeds the FULL typechecker error back to Claude until
the program is well-typed or the repair budget is exhausted.

Python 3.9 compatible, stdlib only.
"""
import json
import os
import subprocess
from typing import Dict, List, Optional, Tuple

import llm

# --- Paths --------------------------------------------------------------

_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.dirname(_HERE)
CLI = os.path.join(_ROOT, "_build", "default", "lambda-rtool", "bin", "main.exe")
SKILL_MD = os.path.join(_ROOT, "lambda-rtool", "skill.md")

# Synthesis model: pinned (like extractor._EXTRACTION_MODEL) so synthesis does
# not silently depend on the user's default Claude CLI model; overridable via
# the MEMLAMBDA_SYNTH_MODEL environment variable.
DEFAULT_SYNTH_MODEL = os.environ.get("MEMLAMBDA_SYNTH_MODEL", "claude-opus-4-8")


def _read_skill() -> str:
    with open(SKILL_MD, "r", encoding="utf-8") as fh:
        return fh.read()


# --- Result container ---------------------------------------------------

class SynthesisResult:
    """Outcome of a synthesize() call.

    program        final λ-RTool source (str) or None if synthesis never
                   produced any extractable program.
    well_typed     True iff the final program typechecks.
    attempts       list of {"program": str, "error": str|None}; one entry per
                   generation round, in order. error is the typechecker detail
                   for that attempt (None when it typechecked).
    inferred_type  the CLI's inferred "type" string for the final well-typed
                   program, or None.
    effects        the CLI's inferred effect list for the final program, or None.
    """

    def __init__(self, program, well_typed, attempts, inferred_type=None,
                 effects=None):
        self.program = program
        self.well_typed = well_typed
        self.attempts = attempts
        self.inferred_type = inferred_type
        self.effects = effects

    def __repr__(self):
        return ("SynthesisResult(well_typed=%r, attempts=%d, type=%r)"
                % (self.well_typed, len(self.attempts), self.inferred_type))


# --- Typechecking via the CLI ------------------------------------------

def typecheck(program: str) -> Tuple[bool, Dict]:
    """Typecheck a λ-RTool program with `main.exe --json --typecheck`.

    Pipes the source on stdin (no temp file needed for typechecking).
    Returns (ok, detail) where detail is the parsed CLI JSON:
      success: {"ok": true,  "type": "<ty>", "effects": [...]}
      failure: {"ok": false, "errors": ["<msg>", ...]}
    On a non-JSON / process failure, returns (False, {"ok": False,
    "errors": [<message>]}).
    """
    try:
        proc = subprocess.run(
            [CLI, "--json", "--typecheck"],
            input=program.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, {"ok": False, "errors": ["CLI invocation failed: %s" % e]}

    out = proc.stdout.decode("utf-8", "replace").strip()
    try:
        detail = json.loads(out)
    except ValueError:
        stderr = proc.stderr.decode("utf-8", "replace").strip()
        return False, {"ok": False,
                       "errors": ["Unparseable CLI output: %s%s"
                                  % (out[:400], (" / " + stderr[:400]) if stderr else "")]}
    if proc.returncode != 0:
        # The CLI exits 0 even on type errors (the JSON carries ok:false), so a
        # nonzero exit means the process itself failed; never trust its output.
        errs = detail.get("errors") if isinstance(detail, dict) else None
        return False, {"ok": False,
                       "errors": (errs or []) + ["CLI exited %d" % proc.returncode]}
    return bool(detail.get("ok")), detail


def _errors_text(detail: Dict) -> str:
    """Join the CLI's error list into a single block of text."""
    errs = detail.get("errors") or []
    if isinstance(errs, list):
        return "\n".join(str(e) for e in errs)
    return str(errs)


# --- Prompt construction ------------------------------------------------

_OUTPUT_RULES = """
# OUTPUT RULES (follow exactly)

- Emit EXACTLY ONE fenced code block tagged ```ltool containing a COMPLETE,
  self-contained λ-RTool program: the supplied tool/sanitizer/source
  declarations followed by exactly one body term.
- Use ONLY the tools, sanitizers, coercions, brands and trusted_sources that
  are declared in the TOOL DECLARATIONS block below. Do not invent tools.
- The executor rejects inline trusted literals, dangerously_assert_sink
  and brand-to-brand coercions. For SQL, use the supplied template or
  query builder. Match the Result of template_sql on a host template.
- Re-state the supplied declarations verbatim at the top of your program (the
  program must be complete on its own), then write the body.
- The program body MUST NOT be a Result: match every exec / sanitizer /
  overflow-lifted arithmetic down to a non-Result value.
- Decide up front whether the program is in taint mode (any <raw>/<plaintext>/
  <sink=...> anywhere). If so, EVERY String tool parameter needs a taint
  annotation and you cannot brand a String parameter.
- No prose outside the single code block. No explanation. Just the program.
"""


def _build_prompt(task: str, tool_decls: str, context: str,
                  history: List[Dict]) -> str:
    """Build the user prompt for one generation round.

    history is the list of prior attempts ({"program","error"}); when non-empty
    the prompt carries the previous attempt and its full typechecker error so
    the model repairs in-context.
    """
    parts = []
    parts.append("# TASK\n%s" % task.strip())
    parts.append("# TOOL DECLARATIONS (the only tools/sanitizers/sources available)\n"
                 "```ltool\n%s\n```" % tool_decls.strip())
    if context and context.strip():
        parts.append("# REMEMBERED CONTEXT (use if helpful)\n%s" % context.strip())

    if history:
        # Repair round: include the most recent failed attempt + its error,
        # plus a one-line note of how many prior rounds failed.
        last = history[-1]
        prior = ""
        if len(history) > 1:
            prior = ("\n(This is repair round %d; %d earlier attempts also "
                     "failed to typecheck.)" % (len(history), len(history) - 1))
        parts.append(
            "# YOUR PREVIOUS ATTEMPT (it did NOT typecheck)%s\n```ltool\n%s\n```"
            % (prior, last["program"]))
        parts.append(
            "# TYPECHECKER ERROR (verbatim; fix exactly this)\n```\n%s\n```\n"
            "Consult the skill's \"Common type errors and how to repair them\" "
            "table. Match the error prefix, apply the concrete repair, and emit "
            "the corrected COMPLETE program in one ```ltool block."
            % last["error"])

    parts.append(_OUTPUT_RULES)
    return "\n\n".join(parts)


# --- The synthesis loop -------------------------------------------------

def synthesize(task: str, tool_decls: str, context: str = "",
               max_repairs: int = 4, model: Optional[str] = None) -> SynthesisResult:
    """Synthesize a well-typed λ-RTool program for `task`.

    Pipeline: prompt Claude (system = skill.md + firm output rules) -> extract
    program -> typecheck via the CLI -> on a type error, feed the FULL error
    plus the prior attempt back and re-prompt, preserving context across repair
    rounds -> up to `max_repairs` repair rounds (so at most max_repairs+1
    generations total).

    Returns a SynthesisResult.
    """
    system = _read_skill() + "\n\n" + _OUTPUT_RULES
    if model is None:
        model = DEFAULT_SYNTH_MODEL
    attempts: List[Dict] = []
    last_program: Optional[str] = None

    # Total generations = 1 initial + max_repairs repairs.
    for _ in range(max_repairs + 1):
        prompt = _build_prompt(task, tool_decls, context, attempts)
        raw = llm.claude_call(prompt, system=system, model=model)
        program = llm.extract_code_block(raw, "ltool")
        last_program = program

        ok, detail = typecheck(program)
        if ok:
            attempts.append({"program": program, "error": None})
            return SynthesisResult(
                program=program,
                well_typed=True,
                attempts=attempts,
                inferred_type=detail.get("type"),
                effects=detail.get("effects"),
            )
        attempts.append({"program": program, "error": _errors_text(detail)})

    # Budget exhausted: return the last (ill-typed) program.
    return SynthesisResult(
        program=last_program,
        well_typed=False,
        attempts=attempts,
        inferred_type=None,
        effects=None,
    )
