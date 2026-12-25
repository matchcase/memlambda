"""Python client for the neodymem JSON-RPC daemon.

neodymem is a neuro-symbolic memory substrate (OCaml) that speaks JSON-RPC
2.0 over a Unix domain stream socket, framed as newline-delimited JSON
(NDJSON: one JSON value per line, terminated by ``\\n``). This module is a
thin, typed-dict-in / dict-out wrapper over that wire contract; the shapes
mirror neodymem/PROTOCOL.md verbatim.

Connection model
-----------------
One ``NeodymemClient`` owns exactly one socket connection. The client is
**not** thread-safe: do not share a single instance across threads. The
daemon itself serves one OS thread per connection and serializes mutations
behind a process-wide mutex, so spin up one client per worker thread if you
need concurrency.

Handshake
---------
Every connection is gated until a successful ``neodymem.hello``. The
constructor performs that handshake automatically and stores the agreed
protocol version and namespace prefix. ``hello`` is the bare method name;
every other method is ``namespace_prefix + name`` (e.g. ``neodymem.v1.recall``).

Errors
------
- A JSON-RPC ``error`` response raises :class:`NeodymemError` carrying the
  numeric ``code``, symbolic ``message``, and structured ``data``.
- Transport-level problems (socket dead, EOF mid-stream, unparseable frame,
  protocol-version mismatch on handshake) raise :class:`NeodymemTransportError`.

Both derive from :class:`NeodymemClientError` for convenient catch-all.

Python 3.9 compatible, standard library only.
"""

import json
import socket
from typing import Any, Dict, List, Optional, Union

# A JSON-RPC id is an int or string on the wire; we always use ints.
JsonId = Union[int, str]

# Shape aliases (documentation only; these are plain dicts at runtime).
Value = Dict[str, Any]        # {"kind": "id"|"string"|"int"|"bool", "value": ...}
Fluent = Dict[str, Any]       # {"predicate": str, "args": [Value, ...]}
Proposition = Dict[str, Any]  # {"kind": "holds"|"not_holds", "fluent": Fluent}

# The Real (committed) context id: all-zeros, 26 chars.
REAL_CONTEXT_ID = "00000000000000000000000000"

# Wire protocol version this client negotiates.
CLIENT_MIN_VERSION = 1
CLIENT_MAX_VERSION = 1


class NeodymemClientError(Exception):
    """Base class for all errors raised by NeodymemClient."""


class NeodymemError(NeodymemClientError):
    """A JSON-RPC ``error`` response from the daemon.

    Attributes:
        code:    negative integer error code (e.g. -32311).
        message: symbolic error name (e.g. "unknown_memory_id").
        data:    structured per-error payload (dict), or None.
    """

    def __init__(self, code: int, message: str, data: Optional[Any] = None):
        self.code = code
        self.message = message
        self.data = data
        super().__init__("neodymem error %s (%s): %r" % (message, code, data))


class NeodymemTransportError(NeodymemClientError):
    """A transport / framing / handshake failure (no usable JSON-RPC reply)."""


class NeodymemClient:
    """A single connection to a neodymem daemon over its Unix socket.

    Usage:
        with NeodymemClient("/tmp/neodymem.sock") as client:
            mid = client.remember_proposition(prop, confidence=0.9,
                                              utterance="...")["memory_id"]
            hits = client.recall("kitchen light", k=5)
    """

    def __init__(self, socket_path: str, connect_timeout: float = 10.0,
                 request_timeout: Optional[float] = 60.0):
        self.socket_path = socket_path
        self.agreed_version: Optional[int] = None
        self.namespace_prefix: str = "neodymem.v1."
        self.server_min_version: Optional[int] = None
        self.server_max_version: Optional[int] = None
        self._next_id = 0
        self._sock: Optional[socket.socket] = None
        self._rfile = None
        self._wfile = None
        try:
            self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self._sock.settimeout(connect_timeout)
            self._sock.connect(socket_path)
            # Per-operation deadline for the request/response loop (None
            # disables it and restores fully blocking I/O).
            self._sock.settimeout(request_timeout)
            self._rfile = self._sock.makefile("rb")
            self._wfile = self._sock.makefile("wb")
        except OSError as e:
            self.close()
            raise NeodymemTransportError(
                "cannot connect to neodymem socket %r: %s" % (socket_path, e)
            )
        try:
            self._handshake()
        except Exception:
            self.close()
            raise

    # -- low-level wire --------------------------------------------------

    def _handshake(self) -> None:
        """Perform the required neodymem.hello and store the negotiated version."""
        result = self._request(
            "neodymem.hello",
            {"client_min_version": CLIENT_MIN_VERSION,
             "client_max_version": CLIENT_MAX_VERSION},
        )
        self.server_min_version = result.get("server_min_version")
        self.server_max_version = result.get("server_max_version")
        self.agreed_version = result.get("agreed_version")
        prefix = result.get("namespace_prefix", "neodymem.v1.")
        if not prefix or not isinstance(prefix, str):
            raise NeodymemTransportError(
                "handshake returned malformed namespace_prefix: %r" % (prefix,)
            )
        self.namespace_prefix = prefix

    def _request(self, method: str, params: Optional[Dict[str, Any]]) -> Any:
        """Send one framed request and return its ``result`` (or raise)."""
        if self._wfile is None or self._rfile is None:
            raise NeodymemTransportError("client is closed")
        self._next_id += 1
        rid = self._next_id
        frame = {"jsonrpc": "2.0", "method": method,
                 "params": params if params is not None else {}, "id": rid}
        payload = json.dumps(frame, separators=(",", ":"))
        if "\n" in payload:
            # json.dumps of valid data never emits a raw newline, but guard
            # against future encodings: the wire forbids embedded newlines.
            raise NeodymemTransportError("request frame contains a newline")
        try:
            self._wfile.write(payload.encode("utf-8"))
            self._wfile.write(b"\n")
            self._wfile.flush()
        except OSError as e:
            self.close()
            raise NeodymemTransportError("write failed: %s" % e)
        try:
            line = self._rfile.readline()
        except OSError as e:
            # After a failed/timed-out read the stream may sit mid-frame, so
            # the connection can never be trusted again: close it.
            self.close()
            raise NeodymemTransportError("read failed: %s" % e)
        if not line:
            raise NeodymemTransportError(
                "connection closed by daemon before responding to %r" % method
            )
        try:
            response = json.loads(line.decode("utf-8"))
        except ValueError as e:
            raise NeodymemTransportError("unparseable response frame: %s" % e)
        if not isinstance(response, dict):
            raise NeodymemTransportError("response is not a JSON object: %r" % response)
        if response.get("id") != rid:
            raise NeodymemTransportError(
                "response id %r does not match request id %r"
                % (response.get("id"), rid)
            )
        if "error" in response:
            err = response["error"]
            if not isinstance(err, dict):
                # A malformed (non-object) error field is a daemon bug; surface
                # it as a transport error rather than crashing on err.get().
                raise NeodymemTransportError(
                    "malformed error field in response: %r" % (err,)
                )
            raise NeodymemError(
                err.get("code", 0), err.get("message", "unknown"), err.get("data")
            )
        if "result" not in response:
            raise NeodymemTransportError("response has neither result nor error: %r" % response)
        return response["result"]

    def call(self, method: str, params: Optional[Dict[str, Any]] = None) -> Any:
        """Generic escape hatch: call any v1 method by its bare name.

        ``method`` is the bare name (e.g. "recall"); the negotiated namespace
        prefix is prepended automatically. Returns the raw ``result`` value.
        Raises NeodymemError on a JSON-RPC error, NeodymemTransportError on a
        transport failure.
        """
        return self._request(self.namespace_prefix + method, params)

    # -- typed method wrappers ------------------------------------------

    def remember_proposition(self, proposition: Proposition,
                             confidence: Optional[float] = None,
                             utterance: Optional[str] = None) -> Dict[str, Any]:
        """Commit a pre-extracted proposition to the Real context.

        Returns {"memory_id": <ULID str>}.
        """
        params: Dict[str, Any] = {"proposition": proposition}
        if confidence is not None:
            params["confidence"] = confidence
        if utterance is not None:
            params["utterance"] = utterance
        return self.call("remember_proposition", params)

    def recall(self, query: str, k: int = 8) -> List[Dict[str, Any]]:
        """Embedding retrieval. Returns a list of {"memory_id", "score"}."""
        return self.call("recall", {"query": query, "k": k})

    def why(self, memory_id: str,
            caller_ctx_kind: str = "Real") -> Dict[str, Any]:
        """Return the justification tree for a memory.

        ``caller_ctx_kind`` is "Real" (default) or "Hypothetical".
        Unknown memory_id raises NeodymemError(unknown_memory_id).
        """
        return self.call("why", {"memory_id": memory_id,
                                  "caller_ctx_kind": caller_ctx_kind})

    def holds_now(self, pattern: Fluent,
                  context_id: Optional[str] = None) -> Dict[str, Any]:
        """Current truth of a fluent pattern. Returns {"value": <read value>|None}."""
        params: Dict[str, Any] = {"pattern": pattern}
        if context_id is not None:
            params["context_id"] = context_id
        return self.call("holds_now", params)

    def valid_range(self, pattern: Fluent,
                    context_id: Optional[str] = None) -> List[Dict[str, Any]]:
        """Maximal {lo, hi} intervals where the fluent was continuously holding."""
        params: Dict[str, Any] = {"pattern": pattern}
        if context_id is not None:
            params["context_id"] = context_id
        return self.call("valid_range", params)

    def assume(self, proposition: Proposition,
               confidence: Optional[float] = None,
               utterance: Optional[str] = None,
               parent: Optional[str] = None) -> Dict[str, Any]:
        """Fork a hypothetical context holding the proposition (not committed).

        Returns {"context_id": "C...", "kind": "Hypothetical"}.
        """
        params: Dict[str, Any] = {"proposition": proposition}
        if confidence is not None:
            params["confidence"] = confidence
        if utterance is not None:
            params["utterance"] = utterance
        if parent is not None:
            params["parent"] = parent
        return self.call("assume", params)

    def holds_in(self, context_id: str, pattern: Fluent) -> Dict[str, Any]:
        """Truth of a fluent in a specific context. Returns {"value": ...|None}."""
        return self.call("holds_in", {"context_id": context_id, "pattern": pattern})

    def would_conflict_on_commit(self, context_id: str) -> List[Any]:
        """Dry-run: conflicts that committing this hypothetical would surface."""
        return self.call("would_conflict_on_commit", {"context_id": context_id})

    def diff(self, ctx_a: str, ctx_b: str) -> Dict[str, Any]:
        """Symmetric focus diff of two contexts.

        Returns {"ctx_a", "ctx_b", "added_in_b": [aid...], "removed_in_b": [aid...]}.
        """
        return self.call("diff", {"ctx_a": ctx_a, "ctx_b": ctx_b})

    def commit(self, context_id: str, on_conflict: str) -> Dict[str, Any]:
        """Promote a hypothetical context to Real.

        ``on_conflict`` in {"retract", "fail", "defer"} (case-insensitive).
        """
        return self.call("commit", {"context_id": context_id,
                                     "on_conflict": on_conflict})

    def commit_with_recheck(self, context_id: str, on_conflict: str,
                            conflicts_observed: Optional[List[Any]] = None
                            ) -> Dict[str, Any]:
        """TOCTOU-safe commit: re-checks the live conflict set before promoting."""
        return self.call("commit_with_recheck", {
            "context_id": context_id,
            "on_conflict": on_conflict,
            "conflicts_observed": conflicts_observed if conflicts_observed is not None else [],
        })

    def retract(self, memory_id: str, reason: str) -> Dict[str, Any]:
        """Drop a memory with a reason. Errors on unknown memory_id."""
        return self.call("retract", {"memory_id": memory_id, "reason": reason})

    def forget(self, memory_id: str) -> Dict[str, Any]:
        """Idempotent drop (no reason). Forgetting an absent id still returns Ok."""
        return self.call("forget", {"memory_id": memory_id})

    def begin_episode(self, name: str) -> Dict[str, Any]:
        """Open a procedural episode. Returns {"episode_id": <ULID str>}."""
        return self.call("begin_episode", {"name": name})

    def end_episode(self, episode_id: str, outcome_kind: str = "Success",
                    reason: Optional[str] = None) -> Dict[str, Any]:
        """Close an episode.

        ``outcome_kind`` in {"Success", "Failure", "Partial", "Aborted"}
        (default "Success"; anything else maps to Unknown server-side).
        """
        params: Dict[str, Any] = {"episode_id": episode_id, "outcome_kind": outcome_kind}
        if reason is not None:
            params["reason"] = reason
        return self.call("end_episode", params)

    def list_episodes(self) -> List[Dict[str, Any]]:
        """Open (begun, not yet ended) episodes, oldest first.

        Each entry is {"episode_id", "name", "started": {"ns", "seq"}}.
        Includes episodes rehydrated from the log after a daemon restart;
        the crash-resume discovery surface: an episode listed here after a
        process death is work a previous incarnation left interrupted.
        """
        return self.call("list_episodes", {})

    def expand(self, seeds: List[str], budget: int = 64) -> List[Any]:
        """Spreading-activation expansion from seed ids. Returns scored ids."""
        return self.call("expand", {"seeds": seeds, "budget": budget})

    def conflicts_with(self, memory_id: str) -> Dict[str, Any]:
        """Direct nogood neighbors. Returns {"conflicts": [...]}."""
        return self.call("conflicts_with", {"memory_id": memory_id})

    def expand_conflicts(self, seeds: List[str], budget: int = 64) -> Dict[str, Any]:
        """BFS over the nogood graph from seed ids. Returns {"conflicts": [...]}."""
        return self.call("expand_conflicts", {"seeds": seeds, "budget": budget})

    def invoke_skill(self, skill_id: str, args: List[Value],
                     slot_refinements: Optional[Dict[str, Any]] = None,
                     slot_names: Optional[List[str]] = None) -> Any:
        """Invoke a registered skill. Unknown skill_id raises NeodymemError."""
        params: Dict[str, Any] = {"skill_id": skill_id, "args": args}
        if slot_refinements is not None:
            params["slot_refinements"] = slot_refinements
        if slot_names is not None:
            params["slot_names"] = slot_names
        return self.call("invoke_skill", params)

    # -- lifecycle -------------------------------------------------------

    def close(self) -> None:
        """Close the connection. Idempotent."""
        for handle in (self._rfile, self._wfile):
            if handle is not None:
                try:
                    handle.close()
                except OSError:
                    pass
        self._rfile = None
        self._wfile = None
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None

    def __enter__(self) -> "NeodymemClient":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()
