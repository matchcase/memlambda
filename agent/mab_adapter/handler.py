"""The `memlambda` agent type for MemoryAgentBench's AgentWrapper.

MemoryAgentBench drives every memory system through one method:

    agent.send_message(text, memorizing=True,  ...)   # stream a context chunk
    agent.send_message(text, memorizing=False, query_id=..., context_id=...)
        -> {"output", "input_len", "output_len",
            "memory_construction_time", "query_time_len"}

This class implements that surface for memlambda. Memorize buffers the streamed
pool, drains complete serial-numbered fact lines (a chunk may split a line, so
a trailing partial stays buffered), and ingests them in batches through the
REAL store (recency supersession keyed on (subject, relation)). The first query
finalises: it flushes the buffer and snapshots the live belief set once, then
every query resolves its parsed relation chain over that snapshot.

Wiring (overlay, not vendored: clone MemoryAgentBench externally). In their
AgentWrapper, add:

    from mab_adapter.handler import MemlambdaAgent
    ...
    elif self.agent_type == "memlambda":
        self.agent = MemlambdaAgent(workdir=<per-context dir>)

and dispatch send_message to it. One agent instance per context (a fresh store
per pool); call reset() to reuse one instance across contexts.
"""
import os
import re
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from backbone import Backbone  # noqa: E402
from extract import (extract_facts, make_hop_repair,  # noqa: E402
                     parse_question)
from store import FactStore  # noqa: E402

_SERIAL_LINE = re.compile(r"^\s*(\d+)\.\s+(.*\S)\s*$")


def _drain_complete_lines(buf):
    """Split buffered text into (complete_lines, trailing_partial). The text
    after the last newline has no terminator yet, so it stays buffered until
    the next chunk (or the finalise flush) completes it."""
    parts = buf.split("\n")
    return parts[:-1], parts[-1]


def _serial_sentence(line):
    """A serial-numbered fact line -> its sentence, or None for preamble."""
    m = _SERIAL_LINE.match(line)
    return m.group(2) if m else None


class MemlambdaAgent:
    def __init__(self, backbone=None, workdir=None, extract_batch=40):
        self.backbone = backbone or Backbone()
        self.extract_batch = extract_batch
        self._repair = make_hop_repair(self.backbone)
        self._owns_workdir = workdir is None
        self.workdir = workdir or tempfile.mkdtemp(prefix="mab-memlambda-")
        self.store = FactStore(os.path.join(self.workdir, "substrate"))
        self._buf = ""
        self._pending = []          # complete sentences awaiting a full batch
        self._cur = None            # live-belief snapshot, built at finalise
        self._vocab = None          # live relation vocabulary, ditto
        self._last_finalize_dt = 0.0
        self.construction_time = 0.0

    # -- lifecycle -------------------------------------------------------

    def reset(self):
        """Drop the current pool and start a fresh store (reuse across
        contexts). The old substrate dir is left for the harness to clean."""
        self.store.close()
        self.workdir = tempfile.mkdtemp(prefix="mab-memlambda-")
        self._owns_workdir = True
        self.store = FactStore(os.path.join(self.workdir, "substrate"))
        self._buf = ""
        self._pending = []
        self._cur = None
        self._vocab = None
        self._last_finalize_dt = 0.0
        self.construction_time = 0.0
        self._repair = make_hop_repair(self.backbone)  # fresh cache per pool

    def close(self):
        self.store.close()

    # -- ingest ----------------------------------------------------------

    def _flush_pending(self, force=False):
        """Extract + ingest whole batches of buffered sentences. With
        ``force``, ingest the remainder even if it is a short final batch."""
        while len(self._pending) >= self.extract_batch or \
                (force and self._pending):
            take = self._pending[:self.extract_batch]
            self._pending = self._pending[self.extract_batch:]
            triples = extract_facts(take, self.backbone,
                                    batch=self.extract_batch,
                                    vocab=self.store.relation_vocab())
            self.store.ingest_triples(triples)

    def _memorize(self, chunk):
        t0 = time.time()
        # A memorize after the pool was already snapshotted (the harness never
        # interleaves, but be safe) invalidates the snapshot so the next query
        # re-finalises and the trailing facts are not silently dropped.
        self._cur = None
        self._buf += chunk
        complete, self._buf = _drain_complete_lines(self._buf)
        for line in complete:
            sent = _serial_sentence(line)
            if sent:
                self._pending.append(sent)
        self._flush_pending(force=False)
        dt = time.time() - t0
        self.construction_time += dt
        return {"output": "", "input_len": len(chunk), "output_len": 0,
                "memory_construction_time": dt, "query_time_len": 0.0}

    def _finalize(self):
        """Complete ingest and snapshot the live belief set once. Records the
        elapsed cost in ``_last_finalize_dt`` so the query that triggered it
        can report exactly the construction work done in that call (no double
        counting against the per-memorize deltas)."""
        t0 = time.time()
        tail = self._buf.strip()
        if tail:
            sent = _serial_sentence(tail)
            if sent:
                self._pending.append(sent)
            self._buf = ""
        self._flush_pending(force=True)
        self._cur = self.store.current_map()
        self._vocab = self.store.relation_vocab(cur=self._cur)
        self._last_finalize_dt = time.time() - t0
        self.construction_time += self._last_finalize_dt

    # -- query -----------------------------------------------------------

    def _query(self, question):
        construction = 0.0
        if self._cur is None:
            self._finalize()
            construction = self._last_finalize_dt  # attributed to THIS call
        t0 = time.time()
        pq = parse_question(question, self.backbone, vocab=self._vocab)
        if pq is None:
            output = ""
        else:
            ans, _trace = self.store.resolve(pq["entity"], pq["chain"],
                                             cur=self._cur,
                                             repair=self._repair)
            output = ans or ""
        qt = time.time() - t0
        # Each call reports only the construction work done IN that call, so
        # summing memory_construction_time across all send_message calls gives
        # the true total exactly once. memlambda never puts the pool in a
        # prompt, so input_len is just the question; lengths are char proxies
        # (documented); the scored field is `output`.
        return {"output": output, "input_len": len(question),
                "output_len": len(output),
                "memory_construction_time": construction,
                "query_time_len": qt}

    # -- harness surface -------------------------------------------------

    def send_message(self, message, memorizing=False, query_id=None,
                     context_id=None, **_kw):
        if memorizing:
            return self._memorize(message)
        return self._query(message)
