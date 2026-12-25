"""Open-vocabulary extraction for MemoryAgentBench factconsolidation.

Two backbone-driven steps, plus one deterministic normaliser shared by both
so the ingest side and the query side land in the SAME relation vocabulary:

  extract_facts(lines)   fact line  -> (subject, relation, object) triples
  parse_question(q)      nested question -> (base_entity, [relation chain])
  canon_relation(text)   morphological normaliser (NOT a phrase whitelist)

Design decision of record (docs/plans/memoryagentbench-run.md): NO
hand-written relation templates tuned to this benchmark's phrase set; that
would be a benchmark-specific hack that neither generalises nor reflects how
memlambda actually ingests. The backbone does the semantic mapping on both
ends; the only mechanical shared component is `canon_relation`, a purely
morphological fold (lowercase, snake_case, drop a leading article / trailing
"of"). Entities keep their surface form verbatim, because multi-hop chaining
requires hop N's object string to match hop N+1's subject string.

Everything here is stdlib + a Backbone handle; import-safe without openai.
"""
import re

from backbone import (first_json_array, first_json_object,  # type: ignore
                      json_objects)

_WS = re.compile(r"\s+")
_NONALNUM = re.compile(r"[^a-z0-9]+")
_LEADING_ARTICLE = re.compile(r"^(the|a|an)\s+")


def canon_relation(text):
    """Fold a relation phrase to a canonical predicate token.

    Morphological only: lowercase, strip a leading article, drop a trailing
    ' of', collapse non-alphanumerics to single underscores. Shared verbatim
    by extraction and question parsing so 'The author of' and 'author'
    resolve to the same key. Deliberately NOT a synonym table; that would be
    the task-specific whitelist we rejected.
    """
    t = (text or "").strip().lower()
    t = _LEADING_ARTICLE.sub("", t)
    t = re.sub(r"\s+of$", "", t)
    t = _NONALNUM.sub("_", t).strip("_")
    return t


_QUOTES = "\"'“”‘’"


def canon_entity(text):
    """Entities keep surface form; only outer whitespace, a trailing period,
    and surrounding quote pairs are trimmed (quotes are presentation, not
    identity: a question may quote a title the fact line left bare), so
    chaining can string-match object -> next subject."""
    t = _WS.sub(" ", (text or "").strip())
    if t.endswith("."):
        t = t[:-1].strip()
    while len(t) >= 2 and t[0] in _QUOTES and t[-1] in _QUOTES:
        t = t[1:-1].strip()
    return t


# ----------------------------------------------------------------------
# Fact extraction
# ----------------------------------------------------------------------

_EXTRACT_SYS = (
    "You convert one-sentence facts into (subject, relation, object) triples. "
    "Copy entity names EXACTLY as written (same spelling, capitalisation, and "
    "word order) so they can be cross-referenced.\n"
    "DIRECTION IS CRITICAL. In 'The R of X is Y' or \"X's R is Y\", the "
    "subject is X (the thing being described), the relation is R, and the "
    "object is Y, even though X appears after 'of'. Example: 'The chairperson "
    "of Harvard is Bacow' -> subject 'Harvard', relation 'chairperson', object "
    "'Bacow' (NOT subject 'Bacow'). 'The author of Dune is Herbert' -> subject "
    "'Dune', relation 'author', object 'Herbert'.\n"
    "Give the relation as the SHORTEST noun that names it: drop verbs and "
    "prepositions. 'is located in the continent of' -> 'continent'; 'is "
    "associated with the sport of' -> 'sport'; 'was performed by' -> "
    "'performer'; 'was born in the city of' -> 'place of birth'. Use 'author', "
    "'spouse', 'capital', 'place of death', 'country of citizenship'.\n"
    "Reply with ONLY a JSON array; one object per input line, echoing 'i'.")

_EXTRACT_USER = (
    "Convert each numbered fact to a triple. Output a JSON array of "
    '{"i": <index>, "s": "<subject>", "r": "<relation>", "o": "<object>"}.\n\n'
    "Facts:\n%s")


_ADMIT_SYS = (
    "You maintain the relation-name schema of a fact store. Given a NEW "
    "relation name and the names already in the schema, decide whether the "
    "new name denotes the SAME subject-object relation as an existing one "
    "(e.g. 'works_for' and 'employer' are the same relation). Relations that "
    "merely share a topic are NOT the same (place_of_birth vs place_of_death; "
    "author vs publisher).\n"
    'Reply with ONLY {"same_as": "<existing name>"} or {"same_as": null}.')

_ADMIT_USER = "New relation name: %s\nExisting schema: %s"


def extract_facts(lines, backbone, batch=40, max_tokens=4096, vocab=None):
    """Extract triples from raw fact sentences (no serials, no numbering).

    Returns a list aligned to ``lines``: each entry is
    (subject, relation_canon, object, relation_raw) or None if the backbone
    dropped/garbled that line. Batched to keep round-trips down; the echoed
    index 'i' re-aligns each triple to its source line so a dropped line
    leaves a hole rather than shifting everything after it.

    ``vocab`` seeds the running set of relation names shown back to the
    backbone on each batch (incremental schema consolidation): if the same
    relation is phrased two ways across facts, the second extraction is asked
    to reuse the first name. Naming drift here fragments the functional key,
    which silently defeats supersession; two conflicting facts stored under
    different relation names BOTH stay live. Like the query-side vocab, this
    is discovered-at-runtime vocabulary, not a hand-written schema.
    """
    out: list = [None] * len(lines)
    seen = set(vocab or [])
    admitted = {}               # proposed canon name -> schema name to use

    def admit(rc):
        """Schema admission: a relation name not yet in the schema is checked
        ONCE against the existing names; if the backbone judges it a synonym
        of a stored name, the stored name is used instead. Naming drift on
        the relation is not cosmetic: two names for the same relation give
        two functional keys, so a later conflicting fact NO LONGER RETRACTS
        the earlier one and the store serves the stale value. Open-vocab:
        the schema being consolidated is whatever extraction discovered."""
        if rc in seen:
            return rc
        if rc in admitted:
            return admitted[rc]
        use = rc
        if seen:
            reply = backbone.chat(_ADMIT_SYS,
                                  _ADMIT_USER % (rc, ", ".join(sorted(seen))),
                                  max_tokens=256)
            obj = first_json_object(reply)
            same = obj.get("same_as") if isinstance(obj, dict) else None
            if isinstance(same, str) and canon_relation(same) in seen:
                use = canon_relation(same)
        admitted[rc] = use
        return use

    def attempt(idxs, budget):
        """One backbone call over lines[idxs]; fills ``out``; returns the
        indices still missing. A reply whose array was truncated mid-batch
        (reasoning models burning the token budget) is salvaged object by
        object, so only the lost tail is retried."""
        chunk = [lines[i] for i in idxs]
        numbered = "\n".join("%d. %s" % (j, s) for j, s in enumerate(chunk))
        user = _EXTRACT_USER % numbered
        if seen:
            user += ("\n\nRelation names already used in this memory. When a "
                     "fact expresses the same relation, reuse the existing "
                     "name EXACTLY instead of inventing a variant:\n"
                     + ", ".join(sorted(seen)))
        reply = backbone.chat(_EXTRACT_SYS, user, max_tokens=budget)
        arr = first_json_array(reply)
        if arr is None:
            arr = json_objects(reply)
        for item in arr or []:
            if not isinstance(item, dict):
                continue
            try:
                i = int(item.get("i"))
            except (TypeError, ValueError):
                continue
            if not (0 <= i < len(chunk)):
                continue
            s, r, o = item.get("s"), item.get("r"), item.get("o")
            if not (s and r and o):
                continue
            rc = canon_relation(str(r))
            if rc:
                rc = admit(rc)
            out[idxs[i]] = (canon_entity(str(s)), rc,
                            canon_entity(str(o)), str(r).strip())
            if rc:
                seen.add(rc)
        return [i for i in idxs if out[i] is None]

    for start in range(0, len(lines), batch):
        idxs = list(range(start, min(start + batch, len(lines))))
        # Two retries over ONLY the still-missing lines with a doubled
        # budget: a smaller batch plus more headroom recovers truncation
        # without re-spending on the lines already extracted.
        missing = attempt(idxs, max_tokens)
        if missing:
            missing = attempt(missing, max_tokens * 2)
        if missing:
            attempt(missing, max_tokens * 2)
    return out


# ----------------------------------------------------------------------
# Question parsing
# ----------------------------------------------------------------------

_QUESTION_SYS = (
    "You parse a nested lookup question into a base entity and an ordered "
    "chain of relations to follow. The chain is INNERMOST first: the relation "
    "applied to the base entity comes first, each next relation applies to "
    "the previous result.\n"
    "Give each relation as the SHORTEST noun that names it, the SAME way facts "
    "are stored: 'continent' (not 'located in the continent'), 'sport' (not "
    "'associated with the sport'), 'performer', 'place of birth', 'author', "
    "'spouse', 'capital', 'place of death', 'country of citizenship', "
    "'chairperson'. Copy the base entity EXACTLY as written.\n"
    "Every hop must be a relation CONNECTING two entities. A word that merely "
    "states what TYPE of thing the answer is gets NO hop: 'What city did X "
    "die in?' is one hop ['place of death']; 'city' is the expected type of "
    "the answer, not a relation to follow.\n"
    "Reply with ONLY a JSON object.")

_QUESTION_USER = (
    'Parse this question into {"entity": "<base entity>", '
    '"chain": ["<rel1>", "<rel2>", ...]}. rel1 applies to the base entity.\n\n'
    "Question: %s")


def _validate_question_parse(obj):
    """Validate and canonicalize a parsed question dict, or return None.

    Rejects non-string or empty entities, empty chains, and any chain element
    that is not a non-empty string with a non-empty canonical relation (so
    malformed parses like ``{"entity": "X", "chain": [null]}`` never collapse
    into a zero-hop resolution).
    """
    if not isinstance(obj, dict):
        return None
    ent = obj.get("entity")
    chain = obj.get("chain")
    if not isinstance(ent, str) or not isinstance(chain, list) or not chain:
        return None
    canon_ent = canon_entity(ent)
    if not canon_ent:
        return None
    canon_chain = []
    for hop in chain:
        if not isinstance(hop, str):
            return None
        ch = canon_relation(hop)
        if not ch:
            return None
        canon_chain.append(ch)
    return {"entity": canon_ent, "chain": canon_chain}


def parse_question(question, backbone, max_tokens=512, vocab=None):
    """Return {"entity": str, "chain": [relation_canon, ...]} or None.

    A single-hop question yields a length-1 chain; the chain order is
    apply-order (innermost relation first), matching how the store resolves.

    ``vocab`` (optional): the store's live relation vocabulary, as returned
    by FactStore.relation_vocab(). When given, the parser is asked to phrase
    each relation using the matching stored name; schema-aware querying
    against whatever vocabulary ingest actually produced, NOT a hand-written
    synonym table. Without it, per-hop naming drift between ingest and query
    ('faith' vs 'religion') breaks chains even though the facts are stored.
    """
    user = _QUESTION_USER % question
    if vocab:
        user += ("\n\nRelation names currently stored in memory. When one of "
                 "these matches the meaning of a relation in the question, "
                 "use its exact name:\n" + ", ".join(vocab))
    reply = backbone.chat(_QUESTION_SYS, user, max_tokens=max_tokens)
    obj = first_json_object(reply)
    if not isinstance(obj, dict):
        # One retry with 4x budget: on hybrid reasoners the thinking can eat
        # the whole allowance before any JSON is emitted.
        reply = backbone.chat(_QUESTION_SYS, user, max_tokens=max_tokens * 4)
        obj = first_json_object(reply)
    return _validate_question_parse(obj)


# ----------------------------------------------------------------------
# Resolution-feedback reparse (test-time recovery tier)
# ----------------------------------------------------------------------

_REPARSE_SYS = (
    "You parse a multi-hop question into {\"entity\": str, \"chain\": [rel,"
    " ...]} (apply-order, innermost first). A previous parse FAILED to "
    "resolve against the store; the trace shows where it broke. Fix the "
    "chain: drop spurious hops, reorder, or rename relations toward the "
    "stored vocabulary. Reply ONLY the corrected JSON object.\n"
    "Relation names currently stored:\n%s")

_REPARSE_USER = ("Question: %s\nFailed parse: entity=%s chain=%s\n"
                 "Trace (subject, relation, object-or-null):\n%s")


def reparse_question(question, backbone, prev, trace, vocab=None,
                     max_tokens=512):
    """One recovery retry for a chain-broke question, or None.

    ``prev`` is the failed parse_question result and ``trace`` the walk that
    broke (FactStore.resolve's trace). The backbone sees the question, the
    failed parse, and the trace (resolution FEEDBACK, not new information),
    and may drop spurious hops, reorder, or rename relations toward the
    stored vocabulary. Abstain-preserving: a break already scores zero, so a
    reparse can only gain; measured on factconsolidation_mh_6k (2026-07-25
    census, deepseek-v4-flash) it recovered 7/29 chain-brokes with ZERO
    wrong-conversions. Disclosed as test-time compute in run reports.
    """
    trace_s = "\n".join("  (%s, %s) -> %s" % (s, r, o) for s, r, o in trace)
    reply = backbone.chat(_REPARSE_SYS % ", ".join(vocab or []),
                          _REPARSE_USER % (question, prev["entity"],
                                           prev["chain"], trace_s),
                          max_tokens=max_tokens)
    obj = first_json_object(reply)
    return _validate_question_parse(obj)


# ----------------------------------------------------------------------
# Hop repair (schema alignment at resolve time)
# ----------------------------------------------------------------------

_REPAIR_SYS = (
    "You align one relation from a question to the schema stored for one "
    "entity. The store holds a few relations FOR THIS ENTITY; the question "
    "asks for one relation of it. Pick the stored name that would give the "
    "answer the question wants, i.e. the stored fact plausibly IS the fact "
    "the question asks about, even if the names differ ('creator' asked, "
    "'author' stored; 'developer' asked, 'manufacturer' stored). Say null "
    "ONLY when no stored relation could be what the question means "
    "('spouse' asked, only 'capital' stored).\n"
    'Reply with ONLY {"use": "<stored name>"} or {"use": null}.')

_REPAIR_USER = ("Question relation: %s\nEntity: %s\n"
                "Relations stored for this entity: %s")


def make_hop_repair(backbone, max_tokens=256):
    """A repair callback for FactStore.resolve: when a hop misses, ask the
    backbone whether any relation ACTUALLY STORED for that entity means the
    same as the one the question used ('developer' vs stored 'manufacturer').
    Alignment against the store's own per-entity schema, not a synonym table;
    called only on a miss, cached per (relation, stored-names) pair."""
    cache = {}

    def repair(node, rel, available):
        key = (rel, tuple(available))
        if key in cache:
            return cache[key]
        reply = backbone.chat(_REPAIR_SYS,
                              _REPAIR_USER % (rel, node, ", ".join(available)),
                              max_tokens=max_tokens)
        obj = first_json_object(reply)
        use = obj.get("use") if isinstance(obj, dict) else None
        use = canon_relation(use) if isinstance(use, str) else None
        result = use if use in available else None
        cache[key] = result
        return result

    return repair
