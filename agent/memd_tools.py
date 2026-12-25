"""Starter host tools for memd (referenced from memd.toml entrypoints).

Each tool is a plain callable taking the single decoded λ-RTool argument
(a dict for record-typed tools) and returning a JSON-encodable value that
must satisfy the tool's declared return type; the λ-RTool runtime enforces
declared refinements on these returns at the bridge boundary, exactly as it
does for mocked values.

Write-effect tools accept an ``idempotency_key`` keyword: tools declared
``idempotency = "key"`` in memd.toml receive the intent log's deterministic
key on every (re-)issue and must dedup on it; tools declared "none" may
ignore it (an in-doubt crash-resume step then fails with a receipt instead
of re-issuing; see agent/resume.py).

Paths are resolved inside the memd workspace; reads and writes outside it
are refused. This bounds the STARTER tools to the workspace by policy; it
is not a sandbox, and user-supplied tools run with host authority (see the
honesty constraints in docs/plans/AGENT.md §6).

Python 3.9 compatible, standard library only.
"""

import os

# Set by memd before any tool runs; tools resolve paths against it.
WORKSPACE = os.getcwd()


class ToolRefused(Exception):
    """Policy refusal (path escape etc.); surfaces as the tool's Err arm."""


def _inside_workspace(path):
    root = os.path.realpath(WORKSPACE)
    target = os.path.realpath(os.path.join(root, path))
    if target != root and not target.startswith(root + os.sep):
        raise ToolRefused("path %r escapes the memd workspace" % path)
    return target


def read_file(arg, idempotency_key=None):
    path = _inside_workspace(arg["path"])
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        content = fh.read(65536)
    return {"content": content}


def list_dir(arg, idempotency_key=None):
    path = _inside_workspace(arg["path"])
    return {"entries": sorted(os.listdir(path))}


def append_note(arg, idempotency_key=None):
    """Append one line to a notes file inside the workspace (Write effect).

    With idempotency = "key", a re-issued line carries the same key prefix,
    so readers (and the crash-resume tests) can dedup exactly-once."""
    path = _inside_workspace(arg["path"])
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    prefix = ("[%s] " % idempotency_key) if idempotency_key else ""
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(prefix + str(arg["text"]) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    return {"ok": True}
