"""Shared LLM gateway for the memlambda agent.

All LLM calls go through the Claude Code CLI in headless mode (`claude -p`),
which uses the local user's existing authentication; no API key required.
Python 3.9 compatible, stdlib only.
"""
import json
import subprocess


class LLMError(RuntimeError):
    pass


def claude_call(prompt, system=None, model=None, timeout=300):
    """Send one prompt to Claude headlessly and return the response text.

    system: optional system-prompt text appended via --append-system-prompt.
    model: optional model override (e.g. "claude-opus-4-8"); defaults to the
           user's configured model.
    """
    cmd = ["claude", "-p", "--output-format", "json"]
    if system:
        cmd += ["--append-system-prompt", system]
    if model:
        cmd += ["--model", model]
    try:
        proc = subprocess.run(
            cmd,
            input=prompt.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        raise LLMError("claude call timed out after %ss" % timeout)
    # The CLI reports most failures as a JSON envelope on stdout with
    # is_error:true and an EMPTY stderr (even with a nonzero exit code), so
    # parse stdout first and fall back to stderr only when it isn't JSON.
    # Depending on CLI version, stdout is either the result envelope itself
    # or an ARRAY of session events whose {"type":"result"} entry is the
    # envelope (usually last).
    try:
        envelope = json.loads(proc.stdout.decode("utf-8"))
    except ValueError:
        envelope = None
    if isinstance(envelope, list):
        results = [e for e in envelope
                   if isinstance(e, dict) and e.get("type") == "result"]
        envelope = results[-1] if results else None
    if not isinstance(envelope, dict):
        stderr = proc.stderr.decode("utf-8", "replace").strip()
        stdout = proc.stdout.decode("utf-8", "replace").strip()
        raise LLMError("claude exited %d: %s"
                       % (proc.returncode, (stderr or stdout or "no output")[:500]))
    if envelope.get("is_error") or proc.returncode != 0:
        raise LLMError("claude returned error result (exit %d): %s"
                       % (proc.returncode, str(envelope.get("result", ""))[:500]))
    return envelope.get("result", "")


def extract_code_block(text, language=None):
    """Return the contents of the first fenced code block in text.

    If language is given, prefer a block fenced with that language tag.
    Falls back to the whole text stripped if no fence is found.
    """
    lines = text.split("\n")
    blocks = []  # (lang, [lines])
    current = None
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("```"):
            if current is None:
                current = (stripped[3:].strip().lower(), [])
            else:
                blocks.append(current)
                current = None
        elif current is not None:
            current[1].append(line)
    if language:
        for lang, body in blocks:
            if lang == language.lower():
                return "\n".join(body)
    if blocks:
        return "\n".join(blocks[0][1])
    return text.strip()


if __name__ == "__main__":
    print(claude_call("Reply with exactly: GATEWAY-OK"))
