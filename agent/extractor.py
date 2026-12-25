"""Neural -> symbolic bridge: English text into neodymem propositions.

This module replaces the never-built AMR sidecar. Instead of routing an
utterance through the daemon's ``remember`` path (which requires an attached
AMR driver), we extract atomic propositions client-side with one LLM call,
then commit each via ``remember_proposition``.

Proposition shape
-----------------
Every extracted proposition is exactly the object ``remember_proposition``
expects on the wire (see neodymem/PROTOCOL.md sec.3):

    {"kind": "holds" | "not_holds",
     "fluent": {"predicate": <str>,
                "args": [<value>, ...]}}

where each value is one of:

    {"kind": "id",     "value": "<entity_id>"}   # an entity / individual
    {"kind": "string", "value": "<text>"}        # an opaque string literal
    {"kind": "int",    "value": "<decimal-str>"} # integer, encoded as a string
    {"kind": "bool",   "value": true|false}      # boolean literal

NAMING CONVENTION (stable, deterministic, documented so re-extractions of the
same fact collide on the same predicate/entity names):

  Predicates
    - lowerCamelCase, derived from the core relation/state verb or adjective.
    - Drop tense, auxiliaries, and negation (negation is carried by ``kind``).
      "is read-only"      -> predicate "readOnly"
      "owns"              -> predicate "owns"
      "is deployed to"    -> predicate "deployedTo"
    - Unary state/property: predicate(subject).      e.g. readOnly(stagingDb)
    - Binary relation:      predicate(subject, object). e.g. owns(alice, deployPipeline)
    - Prefer a small stable vocabulary over inventing synonyms.

  Entity ids  (kind "id")
    - lowerCamelCase canonical slug of the entity's real-world identity, with
      qualifiers folded in: "the staging database" -> "stagingDb",
      "the deploy pipeline" -> "deployPipeline", "Alice" -> "alice".
    - Strip articles ("the", "a"). Singularize obvious plurals. Use the most
      specific stable name available so the same entity always maps to the
      same id across sentences.

  String / int / bool values
    - Use kind "id" for named things that participate in relations.
    - Use kind "string" only for free-form literal text (quotes, messages).
    - Use kind "int" for integer quantities (value is the decimal as a STRING).
    - Use kind "bool" for explicit true/false literals.

  Temporal qualifiers ("since June", "as of Q3") are NOT first-class here:
    fold the salient ones into the predicate or entity name if they change
    the fact's identity, otherwise drop them. (The substrate timestamps every
    commit, so wall-clock "when" is recorded automatically.)

The ``utterance`` carried alongside each proposition is the original source
text (or the clause it came from), which is what ``recall`` embeds and
searches over.

Python 3.9 compatible, standard library only. One LLM call per
``extract_propositions`` (plus at most one retry if the JSON fails to parse).
"""

import json
from typing import Any, Dict, List, Optional

import llm

Proposition = Dict[str, Any]

_EXTRACTION_MODEL = "claude-opus-4-8"

_SYSTEM_PROMPT = """\
You are a precise semantic parser that decomposes English into ATOMIC \
symbolic propositions for a neuro-symbolic memory substrate. You output \
STRICT JSON and nothing else.

Decompose the input text into the smallest factual propositions. Each \
proposition asserts one predicate over its arguments. Split conjunctions and \
relative clauses into separate propositions. Carry negation in the "kind" \
field, never in the predicate.

OUTPUT FORMAT. Reply with a single fenced ```json code block containing an \
OBJECT with one key "propositions" whose value is a JSON array. Each array \
element is:
  {
    "kind": "holds" | "not_holds",
    "fluent": {
      "predicate": "<lowerCamelCase>",
      "args": [ <value>, ... ]
    },
    "utterance": "<the source clause this proposition came from>"
  }
A <value> is exactly one of:
  {"kind": "id",     "value": "<lowerCamelCaseEntityId>"}
  {"kind": "string", "value": "<literal text>"}
  {"kind": "int",    "value": "<integer as a decimal string>"}
  {"kind": "bool",   "value": true|false}

NAMING CONVENTION (follow exactly; be deterministic so the same fact always \
yields the same names):
- Predicates: lowerCamelCase from the relation/state word, tense/auxiliaries \
and negation stripped. "is read-only" -> "readOnly"; "owns" -> "owns"; \
"is deployed to" -> "deployedTo".
- Unary property: predicate(subject). Binary relation: predicate(subject, object).
- Entity ids (kind "id"): lowerCamelCase canonical slug, articles stripped, \
qualifiers folded in. "the staging database" -> "stagingDb"; "the deploy \
pipeline" -> "deployPipeline"; "Alice" -> "alice".
- Use kind "id" for named things in relations; kind "string" only for \
free-form literal text; kind "int" for integer quantities (value is a string); \
kind "bool" for explicit booleans.
- Drop non-identifying temporal qualifiers ("since June"); the substrate \
timestamps commits itself. Fold a qualifier into a name only if it changes the \
fact's identity.

Output ONLY the ```json block. No prose, no explanation."""

_USER_TEMPLATE = """\
Extract atomic propositions from the following text. Output the strict JSON \
object described in your instructions.

TEXT:
{text}"""


def _parse_propositions(raw: str) -> List[Proposition]:
    """Parse the model's fenced JSON into a validated proposition list.

    Raises ValueError with a human-readable message on any structural problem
    (the message is fed back to the model on retry).
    """
    block = llm.extract_code_block(raw, "json")
    try:
        parsed = json.loads(block)
    except ValueError as e:
        raise ValueError("output was not valid JSON: %s" % e)

    if isinstance(parsed, dict) and "propositions" in parsed:
        items = parsed["propositions"]
    elif isinstance(parsed, list):
        items = parsed  # tolerate a bare array
    else:
        raise ValueError(
            'JSON must be an object with a "propositions" array (or a bare array)'
        )
    if not isinstance(items, list):
        raise ValueError('"propositions" must be a JSON array')

    props: List[Proposition] = []
    for i, item in enumerate(items):
        _validate_item(i, item)
        props.append(item)
    return props


def _validate_item(i: int, item: Any) -> None:
    """Structurally validate one proposition, raising ValueError on failure."""
    where = "proposition[%d]" % i
    if not isinstance(item, dict):
        raise ValueError("%s is not an object" % where)
    kind = item.get("kind")
    if kind not in ("holds", "not_holds"):
        raise ValueError('%s.kind must be "holds" or "not_holds", got %r' % (where, kind))
    fluent = item.get("fluent")
    if not isinstance(fluent, dict):
        raise ValueError("%s.fluent must be an object" % where)
    pred = fluent.get("predicate")
    if not isinstance(pred, str) or not pred:
        raise ValueError("%s.fluent.predicate must be a non-empty string" % where)
    args = fluent.get("args")
    if not isinstance(args, list):
        raise ValueError("%s.fluent.args must be an array" % where)
    for j, val in enumerate(args):
        vwhere = "%s.fluent.args[%d]" % (where, j)
        if not isinstance(val, dict):
            raise ValueError("%s must be a value object" % vwhere)
        vkind = val.get("kind")
        if vkind not in ("id", "string", "int", "bool"):
            raise ValueError(
                '%s.kind must be one of id/string/int/bool, got %r' % (vwhere, vkind)
            )
        if "value" not in val:
            raise ValueError("%s missing 'value'" % vwhere)
        if vkind in ("id", "string", "int") and not isinstance(val["value"], str):
            raise ValueError(
                "%s.value must be a string for kind %r (ints are decimal strings)"
                % (vwhere, vkind)
            )
        if vkind == "bool" and not isinstance(val["value"], bool):
            raise ValueError("%s.value must be a JSON boolean for kind 'bool'" % vwhere)


def extract_propositions(text: str) -> List[Proposition]:
    """Decompose English ``text`` into a list of neodymem propositions.

    Each returned dict is exactly the ``proposition`` payload that
    ``NeodymemClient.remember_proposition`` expects (kind + fluent), plus an
    extra "utterance" key carrying the source clause (callers may pop it).

    Uses one ``llm.claude_call`` with a strict-JSON system prompt; on a parse
    or validation failure, retries exactly once with the error appended.
    Raises ValueError if extraction still fails to produce valid JSON.
    """
    if not text or not text.strip():
        return []

    prompt = _USER_TEMPLATE.format(text=text)
    raw = llm.claude_call(prompt, system=_SYSTEM_PROMPT, model=_EXTRACTION_MODEL)
    try:
        return _parse_propositions(raw)
    except ValueError as first_error:
        # One retry: hand the model its own broken output plus the parse error.
        retry_prompt = (
            prompt
            + "\n\nYour previous reply could not be parsed. Error:\n"
            + str(first_error)
            + "\n\nPrevious reply:\n"
            + raw
            + "\n\nReturn ONLY a corrected strict ```json block."
        )
        raw2 = llm.claude_call(retry_prompt, system=_SYSTEM_PROMPT,
                               model=_EXTRACTION_MODEL)
        try:
            return _parse_propositions(raw2)
        except ValueError as second_error:
            raise ValueError(
                "extraction failed after one retry: %s" % second_error
            )


def remember_text(client, text: str,
                  provenance: Optional[str] = None) -> List[Dict[str, Any]]:
    """Extract propositions from ``text`` and commit each to ``client``.

    For each extracted proposition we call ``remember_proposition``. The
    ``utterance`` stored (and thus embedded for ``recall``) is the
    proposition's source clause if the extractor supplied one, otherwise the
    full input ``text``. ``provenance`` is prepended to the utterance when
    given, so recall can match on the source too.

    Returns a list of records, one per committed proposition:
        {"memory_id": <str>, "proposition": <proposition dict>, "utterance": <str>}
    """
    propositions = extract_propositions(text)
    results: List[Dict[str, Any]] = []
    for prop in propositions:
        # Separate the wire proposition (kind + fluent) from our utterance hint.
        utterance = prop.get("utterance") or text
        if provenance:
            utterance = "[%s] %s" % (provenance, utterance)
        wire_prop = {"kind": prop["kind"], "fluent": prop["fluent"]}
        resp = client.remember_proposition(wire_prop, utterance=utterance)
        results.append({
            "memory_id": resp["memory_id"],
            "proposition": wire_prop,
            "utterance": utterance,
        })
    return results
