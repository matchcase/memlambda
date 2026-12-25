"""Backbone LLM gateway for the MemoryAgentBench adapter.

MemoryAgentBench holds the backbone model constant and varies the memory
scaffold. The SAME backbone must therefore drive (a) memlambda's open-vocab
extraction, (b) memlambda's question parsing, and (c) every baseline
(mem0, embedding-RAG) we compare against; otherwise the comparison is not
scaffold-vs-scaffold. This module is the one place that names the backbone.

Config (same convention as agent/bench_competitors.py):
  BENCH_LLM_URL       OpenAI-compatible base url  (default local llama-server)
  BENCH_LLM_MODEL     model id                    (default "local")
  BENCH_LLM_KEY       api key                     (default "sk-local")
  BENCH_LLM_TEMP      sampling temperature        (default "0"); set EMPTY
                      (or "none") to omit the field entirely. Some reasoning
                      models pin their sampling params and 400 on any explicit
                      temperature; kimi-k3 via the opencode-go gateway accepts
                      temperature=1 and NOTHING else, including 0. Omitting is
                      the portable way to say "whatever the model insists on".
                      Cells run without temperature 0 are not deterministic and
                      must be reported as such.
  BENCH_LLM_THINKING  "off" disables hybrid-reasoner thinking (DeepSeek v4
                      convention: extra_body {"thinking":{"type":"disabled"}};
                      kimi-k3 honours the same knob). Extraction/parsing are
                      mechanical; reasoning tokens only burn budget and can
                      truncate the JSON reply.

For the headline DeepSeek row, set these three env vars to the DeepSeek
endpoint; nothing else in the adapter changes.

The real gateway imports openai lazily so the pure-logic modules (extract,
canonicalisation) stay importable under plain stdlib for tests. Tests inject
a MockBackbone instead of hitting a network.
"""
import json
import os
import re

DEFAULT_URL = os.environ.get("BENCH_LLM_URL", "http://127.0.0.1:8090/v1")
DEFAULT_MODEL = os.environ.get("BENCH_LLM_MODEL", "local")
DEFAULT_KEY = os.environ.get("BENCH_LLM_KEY", "sk-local")
_TEMP_RAW = os.environ.get("BENCH_LLM_TEMP", "0").strip()
DEFAULT_TEMP = None if _TEMP_RAW.lower() in ("", "none", "default") \
    else float(_TEMP_RAW)
DEFAULT_THINKING = os.environ.get("BENCH_LLM_THINKING", "")

_JSON_OBJ_RE = re.compile(r"\{.*\}", re.S)
_JSON_ARR_RE = re.compile(r"\[.*\]", re.S)


class BackboneError(RuntimeError):
    pass


class Backbone:
    """Thin OpenAI-compatible chat wrapper, temperature 0 by default.

    ``self.temperature is None`` means the field is left out of the request
    altogether (see BENCH_LLM_TEMP above)."""

    def __init__(self, url=None, model=None, key=None, temperature=None):
        self.url = url or DEFAULT_URL
        self.model = model or DEFAULT_MODEL
        self.key = key or DEFAULT_KEY
        self.temperature = DEFAULT_TEMP if temperature is None else temperature
        self.extra_body = ({"thinking": {"type": "disabled"}}
                           if DEFAULT_THINKING.lower() in ("off", "disabled")
                           else None)
        self._client = None

    def _lazy(self):
        if self._client is None:
            try:
                from openai import OpenAI
            except ImportError as e:  # pragma: no cover - env dependent
                raise BackboneError(
                    "openai package not installed in this interpreter; "
                    "run under the bench venv (.venv-bench)") from e
            self._client = OpenAI(base_url=self.url, api_key=self.key)
        return self._client

    def chat(self, system, user, max_tokens=1024):
        """One turn; returns the assistant text (never None)."""
        client = self._lazy()
        kwargs = {}
        if self.extra_body:
            kwargs["extra_body"] = self.extra_body
        if self.temperature is not None:
            kwargs["temperature"] = self.temperature
        try:
            r = client.chat.completions.create(
                model=self.model, max_tokens=max_tokens,
                messages=[{"role": "system", "content": system},
                          {"role": "user", "content": user}], **kwargs)
        except Exception as e:  # noqa: BLE001 - surface transport failures
            raise BackboneError("backbone chat failed: %s" % e) from e
        return (r.choices[0].message.content or "")


class MockBackbone:
    """Deterministic stand-in for tests: a caller registers exact-match or
    predicate responders. Raises if nothing matches, so a test can never
    silently pass on an unstubbed prompt."""

    def __init__(self):
        self.rules = []  # (predicate(system,user)->bool, response_str)
        self.calls = []

    def on(self, needle, response):
        """Respond with ``response`` when ``needle`` (str) is in the user msg."""
        self.rules.append((lambda s, u, n=needle: n in u, response))
        return self

    def on_match(self, pred, response):
        self.rules.append((pred, response))
        return self

    def chat(self, system, user, max_tokens=1024):
        self.calls.append((system, user))
        for pred, resp in self.rules:
            if pred(system, user):
                return resp
        raise AssertionError("MockBackbone: no rule for user prompt:\n%s"
                             % user[:500])


def first_json_object(text):
    """Best-effort: the first {...} object in a model reply, or None."""
    m = _JSON_OBJ_RE.search(text or "")
    if not m:
        return None
    try:
        return json.loads(m.group(0))
    except ValueError:
        return None


def first_json_array(text):
    """Best-effort: the first [...] array in a model reply, or None."""
    m = _JSON_ARR_RE.search(text or "")
    if not m:
        return None
    try:
        return json.loads(m.group(0))
    except ValueError:
        return None


def json_objects(text):
    """Every individually parseable flat {...} object in a reply, in order.

    Salvage path for a truncated array reply (max_tokens cut mid-array): the
    objects before the cut are intact, so a truncated batch loses only its
    tail instead of everything. Flat-object regex is enough; extraction and
    parsing replies never nest objects."""
    out = []
    for m in re.finditer(r"\{[^{}]*\}", text or ""):
        try:
            out.append(json.loads(m.group(0)))
        except ValueError:
            pass
    return out
