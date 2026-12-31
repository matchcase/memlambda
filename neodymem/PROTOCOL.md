# neodymem JSON-RPC protocol (integration contract)

This is the wire contract for the neodymem daemon: the surface a host
orchestrator (e.g. a Python supervisor) speaks to over the substrate's
Unix domain socket. Every request/response example below was **captured
empirically** by running the built daemon
(`_build/default/neodymem/bin/neodymem.exe daemon`) and talking to it
over the socket; the JSON is verbatim daemon output, not hand-written.

Wire protocol version at time of capture: **1** (server_min = server_max
= 1). Server build: OCaml 5.4.1 (per-connection threaded JSON-RPC dispatcher).

---

## 1. Transport & framing

- **Socket.** A Unix domain stream socket. The daemon binds the path
  passed via `--socket` (default `/tmp/neodymem.sock`) and listens with
  backlog 8. Start it against an initialized substrate directory:

  ```sh
  neodymem init /path/to/substrate            # one-time: creates the dir
  neodymem daemon --dir /path/to/substrate --socket /tmp/neodymem.sock
  ```

- **Concurrency.** The daemon spawns **one OS thread per accepted
  connection**, so multiple clients are served concurrently; a slow or
  idle client never blocks others. Mutating substrate state is
  serialized behind a single process-wide mutex, so calls are
  linearizable across connections.

- **Frame format.** Each frame is **one JSON value on a single line,
  terminated by `\n`** (newline-delimited JSON / NDJSON). The JSON value
  itself MUST NOT contain a raw newline. Requests and responses are both
  framed this way. Per-frame size is bounded by
  `--rpc-max-message-bytes` (default 16 MiB); an over-cap frame is
  answered with a `wire_message_too_large` error and the connection is
  dropped.

- **Request shape (JSON-RPC 2.0).**
  ```json
  {"jsonrpc": "2.0", "method": "<method>", "params": {…}, "id": <int|string>}
  ```
  - `jsonrpc` MUST be exactly `"2.0"`.
  - `method` is required.
  - `params` is an object (omitted ⇒ treated as empty object `{}`).
  - `id` int or string. **Omitting `id` makes the request a
    notification:** the server executes it for side effects but sends
    **no response**, even on error. (Don't omit `id` unless you really
    want fire-and-forget.)

- **Response shape.**
  - Success: `{"jsonrpc":"2.0","id":<id>,"result":<value>}`
  - Error:   `{"jsonrpc":"2.0","id":<id>,"error":{"code":<int>,"message":"<symbol>","data":{…}}}`

- **Pipelining** within a connection is allowed: send N requests, then
  read N responses in submission order.

---

## 2. Handshake (required first call)

Every connection is **gated**: until a successful `neodymem.hello`, the
only method the server will dispatch is `neodymem.hello` itself; any
other method returns `wire_method_unknown` with
`supported: ["neodymem.hello"]`. A *failed* hello (version mismatch)
leaves the connection ungated so you can re-hello with a compatible
range.

The handshake response carries the agreed protocol version and the
**namespace prefix** (`"neodymem.v1."`) that all non-hello method names
use. `method` for `hello` is the bare `"neodymem.hello"` (no prefix);
every other method is `"neodymem.v1." + name`.

### `neodymem.hello`

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.hello",
 "params": {"client_min_version": 1, "client_max_version": 1}, "id": 1}
```
Response:
```json
{"jsonrpc": "2.0", "id": 1,
 "result": {"server_min_version": 1, "server_max_version": 1,
            "agreed_version": 1, "namespace_prefix": "neodymem.v1.",
            "method_capabilities": {}}}
```
On no overlap between `[client_min,client_max]` and
`[server_min,server_max]`, returns a `wire_version_mismatch` error
instead of a result.

---

## 3. Shared value encodings

These shapes recur across methods:

- **Fluent pattern** (predicate + typed args), used by `holds_now`,
  `valid_range`, `holds_in`:
  ```json
  {"predicate": "lightOn", "args": [{"kind": "id", "value": "kitchen"}]}
  ```
  Arg `kind` is one of `"string"`, `"int"` (value is a decimal *string*,
  e.g. `"42"`), or `"id"` (entity id string).

- **Proposition**, used by `remember_proposition` and `assume`. Only the
  truth-shape forms are accepted on the wire today:
  ```json
  {"kind": "holds",     "fluent": {…}}     // also accepts "P_holds"
  {"kind": "not_holds", "fluent": {…}}     // also accepts "P_not_holds"
  ```
  A fluent's `args` here are full **values** (same encoding as
  `invoke_skill` args): `{"kind":"id","value":"kitchen"}`,
  `{"kind":"string","value":"…"}`, `{"kind":"int","value":"42"}`,
  `{"kind":"bool","value":true}`, optional `"refinements"` object, etc.
  Event-shape propositions (`P_happens` / `P_not_happens`) are not yet
  wire-reachable.

- **Read value** (returned by `holds_now` / `holds_in`):
  `{"kind":"bool","value":true}` | `{"kind":"int","value":"42"}` |
  `{"kind":"string","value":"…"}`, or `null` when the fluent is not
  holding.

- **Time** is `{"ns": "<int64-as-string>", "seq": <int>}`.

- **Context id.** The Real (committed) context is the all-zeros id
  `"00000000000000000000000000"`. Hypothetical contexts forked by
  `assume` have a `"C…"`-prefixed id, e.g. `"C0000000000000000000000001"`.

---

## 4. Methods

Unless marked illustrative, examples below were captured live. `memory_id` / `episode_id` are
ULIDs and will differ per run; assumption ids (`aid`) are small ints.

### `neodymem.v1.remember_proposition`: direct symbolic commit

The primary ingest path: commit a pre-extracted proposition (no NL
extraction). `confidence` optional (default 1.0); `utterance` optional
(stored as the text embedded for `recall`).

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.remember_proposition",
 "params": {"proposition": {"kind": "holds",
                            "fluent": {"predicate": "lightOn",
                                       "args": [{"kind": "id", "value": "kitchen"}]}},
            "confidence": 0.9,
            "utterance": "the kitchen light is on"},
 "id": 2}
```
Response:
```json
{"jsonrpc": "2.0", "id": 2,
 "result": {"memory_id": "06FBD4WNJB8ACVG4HF8DS8W724"}}
```

### `neodymem.v1.recall`: embedding retrieval

`query` (text), `k` (top-K, default 8, clamped to 1024). Searches THIS
substrate's ANN index, which is populated by `remember_proposition` and
rebuilt on reopen.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.recall",
 "params": {"query": "kitchen light", "k": 5}, "id": 3}
```
Response:
```json
{"jsonrpc": "2.0", "id": 3,
 "result": [{"memory_id": "06FBD4WNJB8ACVG4HF8DS8W724",
             "score": 0.06834626051236828}]}
```
(Result is a possibly-empty list of `{memory_id, score}`, score = cosine
similarity, descending.)

### `neodymem.v1.why`: justification

`memory_id` required; `caller_ctx_kind` optional (`"Real"` default or
`"Hypothetical"`). Real callers see Hypothetical-sourced subtrees
redacted (`kind: "redacted_hypo"`).

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.why",
 "params": {"memory_id": "06FBD4WNJB8ACVG4HF8DS8W724",
            "caller_ctx_kind": "Real"}, "id": 4}
```
Response:
```json
{"jsonrpc": "2.0", "id": 4,
 "result": {"root": {"kind": "assumption", "aid": 1, "confidence": 0.9,
                     "introduced_at": {"ns": "1781179585938950912", "seq": 0},
                     "source_kind": "Extraction"},
            "table": [{"hash": "989bd49a13d0b79a611450d133418eae",
                       "view": {"kind": "assumption", "aid": 1, "confidence": 0.9,
                                "introduced_at": {"ns": "1781179585938950912", "seq": 0},
                                "source_kind": "Extraction"}}]}}
```
Unknown `memory_id` ⇒ `unknown_memory_id` error.

### `neodymem.v1.holds_now`: current truth (Real context)

`pattern` required; optional `context_id` (default Real).

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.holds_now",
 "params": {"pattern": {"predicate": "lightOn",
                        "args": [{"kind": "id", "value": "kitchen"}]}}, "id": 5}
```
Response:
```json
{"jsonrpc": "2.0", "id": 5, "result": {"value": {"kind": "bool", "value": true}}}
```
Not holding ⇒ `{"result": {"value": null}}`.

### `neodymem.v1.valid_range`: holding intervals

`pattern` required; optional `context_id`. Returns maximal `{lo, hi}`
intervals where the fluent was continuously holding.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.valid_range",
 "params": {"pattern": {"predicate": "online",
                        "args": [{"kind": "id", "value": "svc1"}]}}, "id": 3}
```
Response:
```json
{"jsonrpc": "2.0", "id": 3,
 "result": [{"lo": {"ns": "1781179719383784960", "seq": 0},
             "hi": {"ns": "1781179719383896064", "seq": 0}}]}
```

### `neodymem.v1.query_truth`: explicit truth-query outcome

Accepts `pattern`, optional `context_id` (defaults to Real), and optional
integer `scan_budget`. Unlike the legacy nullable `holds_now` response,
the result distinguishes `supported`, `terminated`, `unknown`,
`unknown_context`, `demoted_context`, `inconsistent_context`, and `incomplete`.
Only `supported` carries a `value`. Termination does not itself establish an
explicit negative proposition.

Illustrative request and response:

```json
{"jsonrpc":"2.0","method":"neodymem.v1.query_truth","params":{"pattern":{"predicate":"lightOn","args":[{"kind":"id","value":"kitchen"}]},"scan_budget":256},"id":10}
{"jsonrpc":"2.0","id":10,"result":{"status":"supported","value":{"kind":"bool","value":true}}}
```

Visibility filtering precedes the candidate budget, so unrelated hypothetical
events cannot evict a Real event from a bounded newest-event window. The budget
bounds admitted visible candidates rather than total scan time; a negative
budget yields `incomplete`, and a non-integer is invalid. These responses are
not revision certificates for later actions.

| Status | Interpretation |
|---|---|
| `supported` | A latest visible initiation has a value (returned in `value`). |
| `terminated` | The latest visible event terminates the fluent (not automatically an explicit negative proposition). |
| `unknown` | No sufficient visible event or value is available. |
| `unknown_context` | The requested context does not exist. |
| `demoted_context` | The context is not a live query context. |
| `inconsistent_context` | The active context is inconsistent under the selected policy. |
| `incomplete` | The query could not complete within its declared candidate budget. |

### `neodymem.v1.assume`: fork a hypothetical context

Mints a Hypothetical context holding the proposition, without committing
it to Real. `proposition` required; optional `confidence`, `utterance`,
and `parent` (a context_id to stack the new hypothetical on).

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.assume",
 "params": {"proposition": {"kind": "holds",
                            "fluent": {"predicate": "doorOpen",
                                       "args": [{"kind": "id", "value": "front"}]}},
            "confidence": 1.0}, "id": 6}
```
Response:
```json
{"jsonrpc": "2.0", "id": 6,
 "result": {"context_id": "C0000000000000000000000001", "kind": "Hypothetical"}}
```

### `neodymem.v1.holds_in`: truth in a specific context

`context_id` + `pattern` required.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.holds_in",
 "params": {"context_id": "C0000000000000000000000001",
            "pattern": {"predicate": "maint",
                        "args": [{"kind": "id", "value": "svc1"}]}}, "id": 6}
```
Response (fluent has no truthy value yet in that ctx):
```json
{"jsonrpc": "2.0", "id": 6, "result": {"value": null}}
```

### `neodymem.v1.would_conflict_on_commit`: dry-run conflict check

`context_id` required. Returns the conflicts that committing this
hypothetical context would surface (empty list = clean).

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.would_conflict_on_commit",
 "params": {"context_id": "C0000000000000000000000001"}, "id": 7}
```
Response:
```json
{"jsonrpc": "2.0", "id": 7, "result": []}
```

### `neodymem.v1.diff`: focus diff of two contexts

`ctx_a` + `ctx_b` required.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.diff",
 "params": {"ctx_a": "00000000000000000000000000",
            "ctx_b": "C0000000000000000000000001"}, "id": 3}
```
Response:
```json
{"jsonrpc": "2.0", "id": 3,
 "result": {"ctx_a": "00000000000000000000000000",
            "ctx_b": "C0000000000000000000000001",
            "added_in_b": [1], "removed_in_b": []}}
```
Unknown context id ⇒ `unknown_context_id` error (`{"data":{"cid":…}}`).

### `neodymem.v1.commit`: promote a hypothetical context to Real

`context_id` + `on_conflict` required. `on_conflict` ∈
`"retract" | "fail" | "defer"` (case-insensitive).

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.commit",
 "params": {"context_id": "C0000000000000000000000001",
            "on_conflict": "retract"}, "id": 4}
```
Response:
```json
{"jsonrpc": "2.0", "id": 4,
 "result": {"ctx": "C0000000000000000000000001",
            "outcome": {"kind": "promoted", "promoted_assumptions": [1],
                        "retracted_parent": []},
            "at": {"ns": "1781179755594516992", "seq": 0}}}
```

### `neodymem.v1.commit_with_recheck`: TOCTOU-safe commit

Same as `commit` plus `conflicts_observed` (a list of conflict objects
the caller observed via an earlier `would_conflict_on_commit`); the
server re-checks and rejects if reality diverged. `context_id`,
`on_conflict` required.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.commit_with_recheck",
 "params": {"context_id": "C0000000000000000000000001",
            "on_conflict": "fail", "conflicts_observed": []}, "id": 9}
```
Response shape is identical to `commit`. Omitting `on_conflict` returns
`extraction_invalid_schema` with `{"detail": "missing field: on_conflict"}`.

### `neodymem.v1.retract`: drop a memory with a reason

`memory_id` + `reason` required. Drops the memory's `recall` binding
(so it no longer surfaces in `recall`) and persists the retract.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.retract",
 "params": {"memory_id": "06FBD4WNJCXG0FCDVC5ZTC438M",
            "reason": "sensor recalibrated"}, "id": 10}
```
Response:
```json
{"jsonrpc": "2.0", "id": 10, "result": {}}
```

**Timeline semantics (Event Calculus clipping).** Retract terminates
the retracted memory's contribution to the EC timeline *natively*; no
compensating `not_holds` write is needed. A `remember_proposition`
installs an `Init` event under a fresh single-assumption label; retract
records a singleton nogood for that assumption, and the EC visibility
filter then drops the `Init` event because its label has no remaining
live support. Concretely, after a retract:

- `holds_now` on the fluent the retracted memory initiated reads
  `{"value": null}`, **unless** the same fluent is independently
  initiated by another, non-retracted memory. The substrate respects
  ATMS multi-support: a fluent backed by two memories keeps holding
  until *both* are retracted (retract one ⇒ still holds; retract both ⇒
  no longer holds).
- `valid_range` reflects the clipping: the interval contributed solely
  by the retracted memory's `Init` disappears from the result.

The clip is chosen by *removing the initiation event's support* (via the
nogood) rather than appending a termination event, so the retracted
assertion simply stops standing; there is no spurious `Term` at
retract-time and the timeline reads as if the assertion's support was
withdrawn.

**Reason stays queryable via `why`.** Unlike `forget` (a hard,
reason-less drop), retract keeps the reason reachable. A `why` on a
retracted `memory_id` no longer errors with `unknown_memory_id`; it
returns a `redacted_hypo` root carrying `reason: "Retracted"` plus a
`retract_reason` field with the verbatim reason text:
```json
{"jsonrpc": "2.0", "id": 11,
 "result": {"root": {"kind": "redacted_hypo",
                     "ctx_id": "00000000000000000000000000",
                     "reason": "Retracted",
                     "retract_reason": "sensor recalibrated"}, "table": [...]}}
```

**Persistence.** The retract survives a daemon restart. On reopen, the
replay path re-installs the `Init` event from the remember log *and*
re-records the retract's nogood from the `L_retract` payload, so
`holds_now` stays `null` after replay; the reason is rebuilt too, so
post-restart `why` still returns the `retract_reason`.

### `neodymem.v1.forget`: idempotent drop (no reason)

`memory_id` required. Idempotent: forgetting an absent id is still `Ok`.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.forget",
 "params": {"memory_id": "06FBD4WNJCXG0FCDVC5ZTC4390"}, "id": 12}
```
Response:
```json
{"jsonrpc": "2.0", "id": 12, "result": {}}
```

### `neodymem.v1.begin_episode`: open a procedural episode

`name` required.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.begin_episode",
 "params": {"name": "demo-episode"}, "id": 7}
```
Response:
```json
{"jsonrpc": "2.0", "id": 7, "result": {"episode_id": "06FBD4WNJCXG0FCDVC5ZTC438C"}}
```

### `neodymem.v1.end_episode`: close an episode

`episode_id` required; optional `outcome_kind` ∈
`"Success" | "Failure" | "Partial" | "Aborted"` (default `"Success"`;
anything else ⇒ `Unknown`) and optional `reason`.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.end_episode",
 "params": {"episode_id": "06FBD4WNJCXG0FCDVC5ZTC438C",
            "outcome_kind": "Success", "reason": "done"}, "id": 8}
```
Response:
```json
{"jsonrpc": "2.0", "id": 8, "result": {}}
```

### `neodymem.v1.list_episodes`: open episodes (crash-resume discovery)

No params. Returns episodes that were begun but not yet ended, oldest
first, **including episodes rehydrated from the log after a daemon
restart**, so a resuming supervisor can discover work a previous
incarnation left interrupted. `started` is reconstructed on replay from
the episode ULID's embedded millisecond timestamp (the begin log record
carries no clock value), so post-restart it is millisecond- rather than
nanosecond-accurate.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.list_episodes", "params": {}, "id": 9}
```
Response:
```json
{"jsonrpc": "2.0", "id": 9,
 "result": [{"episode_id": "06FKT17WKXX7X0M6DCTYW1MYSC",
             "name": "task: will be interrupted",
             "started": {"ns": "1783435164831883008", "seq": 0}}]}
```
(Captured live; after a SIGKILL + restart the same episode is still
listed, with `started` = `{"ns": "1783435164831000000", "seq": 0}`.)

### `neodymem.v1.expand`: spreading-activation expansion

`seeds` (list of memory/belief id strings, scored 1.0) + `budget`
(default 64, clamped to 8192). Returns scored ids.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.expand",
 "params": {"seeds": [], "budget": 16}, "id": 4}
```
Response:
```json
{"jsonrpc": "2.0", "id": 4, "result": []}
```

### `neodymem.v1.conflicts_with`: direct nogood neighbors

`memory_id` required. Memory ids whose assumptions are nogood-incident
with this memory's.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.conflicts_with",
 "params": {"memory_id": "06FBD5CYTZ2WKZ3268X9PKED98"}, "id": 10}
```
Response:
```json
{"jsonrpc": "2.0", "id": 10, "result": {"conflicts": []}}
```

### `neodymem.v1.expand_conflicts`: BFS over the nogood graph

`seeds` (memory id list) + `budget` (cap on new ids visited).

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.expand_conflicts",
 "params": {"seeds": ["06FBD5CYTZ2WKZ3268X9PKED98"], "budget": 8}, "id": 11}
```
Response:
```json
{"jsonrpc": "2.0", "id": 11, "result": {"conflicts": []}}
```

### `neodymem.v1.remember`: utterance ingest (requires AMR sidecar)

NL-utterance ingest that routes through an attached AMR extraction
sidecar. No AMR sidecar is bundled in this repository; with no driver
attached the call errors. Use `remember_proposition` for structured
ingest.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.remember",
 "params": {"utterance": "some english sentence"}, "id": 12}
```
Response (no driver attached):
```json
{"jsonrpc": "2.0", "id": 12,
 "error": {"code": -32100, "message": "extraction_failed",
           "data": {"reason": "Api.remember: no AMR sidecar attached; call [attach_amr_driver] first or use [remember_proposition] for structured input"}}}
```

### `neodymem.v1.invoke_skill`: call a registered skill

`skill_id` + `args` (value list) required; optional `slot_refinements`,
`slot_names`.

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.invoke_skill",
 "params": {"skill_id": "nope", "args": []}, "id": 13}
```
Response (unknown skill):
```json
{"jsonrpc": "2.0", "id": 13,
 "error": {"code": -32312, "message": "unknown_skill_id", "data": {"sid": "nope"}}}
```

---

## 5. Errors

Error responses carry `error.code` (negative int), `error.message` (a
symbolic name), and `error.data` (structured per error kind). Observed
codes in this contract:

| code    | message                    | data                              |
|---------|----------------------------|-----------------------------------|
| -32100  | `extraction_failed`        | `{reason}`                        |
| -32103  | `extraction_invalid_schema`| `{detail}`                        |
| -32310  | `unknown_context_id`       | `{cid}`                           |
| -32311  | `unknown_memory_id`        | `{mid}`                           |
| -32312  | `unknown_skill_id`         | `{sid}`                           |
| -32801  | `wire_method_unknown`      | `{method, supported: [...]}`      |

(`unknown_memory_id` code `-32311` / data `{mid}` confirmed empirically via
`why` on an absent id; it was previously only named, not tabulated.)

Other documented codes the dispatcher can emit include
`wire_version_mismatch` and
`wire_message_too_large` (`{observed_bytes, cap}`).

### Unknown method (and the live supported-method list)

Calling an unknown method returns the authoritative supported list,
useful for capability discovery:

Request:
```json
{"jsonrpc": "2.0", "method": "neodymem.v1.does_not_exist", "params": {}, "id": 13}
```
Response:
```json
{"jsonrpc": "2.0", "id": 13,
 "error": {"code": -32801, "message": "wire_method_unknown",
           "data": {"method": "neodymem.v1.does_not_exist",
                    "supported": ["neodymem.hello",
                                  "neodymem.v1.holds_now", "neodymem.v1.valid_range",
                                  "neodymem.v1.recall", "neodymem.v1.expand",
                                  "neodymem.v1.remember", "neodymem.v1.remember_proposition",
                                  "neodymem.v1.forget", "neodymem.v1.retract",
                                  "neodymem.v1.begin_episode", "neodymem.v1.end_episode",
                                  "neodymem.v1.list_episodes",
                                  "neodymem.v1.assume", "neodymem.v1.holds_in",
                                  "neodymem.v1.would_conflict_on_commit",
                                  "neodymem.v1.commit", "neodymem.v1.commit_with_recheck",
                                  "neodymem.v1.diff", "neodymem.v1.why",
                                  "neodymem.v1.invoke_skill", "neodymem.v1.conflicts_with",
                                  "neodymem.v1.expand_conflicts"]}}}
```

---

## 6. Persistence note

The API's main memory, retraction, and episode begin/end paths wait for an
authoritative log append and `fsync` before publishing their live effects and
returning success. The API handle serializes those publications with reads.
Legacy `Writer.submit` producers retain queue-only acknowledgement. Skill
records, hypothetical-context promotion, and external-effect checkpoints are
not automatically covered by the main memory contract.

An accepted write or publication failure returns
`storage_commit_indeterminate` (`-32404`) with `operation_id` and `detail`;
the affected handle then rejects reads and writes with `storage_unavailable`
(`-32405`) until reopened. The identity is the memory/episode ID, not a
client-supplied deduplication key. Public successes do not yet include log
revision receipts, and a lost response may leave the caller without the ID.
Do not blindly retry an uncertain operation. See the
[claim ledger](../docs/CLAIM_LEDGER.md) for verified test scope and remaining
retry, migration, and fault-matrix obligations.

Mutating calls (`remember_proposition`, `forget`, `retract`, episode
begin/end) are written through the append-only log and fsynced. After a
daemon restart against the same `--dir`, the replay path rebuilds the
ATMS assumptions, event-calculus timeline, memory bindings, retract
nogoods, the open-episode tracker (`list_episodes` still reports an
episode begun-but-not-ended before the restart), and the ANN index, so `recall` / `why` / `holds_now` return
the same answers for previously-remembered memories, and forgotten
memories stay gone. A *retracted* memory stays clipped on the timeline
(`holds_now` remains `null` after replay, multi-support honored) and its
reason stays queryable via `why` (the `L_retract` reason is rebuilt into
the retract index on reopen). (Verified end-to-end: remember → daemon
shutdown → fresh daemon on the same dir → `recall` returns the identical
`memory_id`; remember → retract → restart → `holds_now` is still
`null`.)
