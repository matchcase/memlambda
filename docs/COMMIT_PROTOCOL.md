# Durable memory commits and explicit query outcomes

Status: implementation contract for the PLAN P1/P3 integration; full protocol receipts and the complete recovery fault matrix remain open. The [September 13 review](PLAN_PROGRESS.md#final-review-findings) also records unresolved cold-publication, shutdown, snapshot-lifetime, and episode-publication exception paths. Treat the guarantees below as scoped to the implemented and tested paths, not a completed P1 contract.

## Commit path

For API paths that use `Writer.submit_and_wait`, execution proceeds through:

1. Validate/prepare the operation under the API handle's publication gate.
2. Submit the authoritative log record. Queue rejection is a rejection before commit.
3. Wait for append and successful `fsync`. An internal receipt identifies the record's log offset.
4. Publish the operation to the ATMS, event/query views, and API bookkeeping while holding the same gate.
5. Return the existing public success result.

The log record is authoritative for reconstruction. A record may survive even if the caller never receives success. LMDB index updates and the log are not a single atomic transaction; replay and explicit recovery fencing handle the gap. Successful flushing alone is not permission to expose a partly published live view.

`Writer.submit` retains its queue-only meaning for legacy producers. `Sync_never` is incompatible with a durable wait and must not produce a durable success. Batch mode must flush completion-bearing requests without waiting for an indefinitely busy queue to empty. Worker failure must settle affected waiters; stopping a failed writer must expose that failure while resource cleanup still runs.

## Failure meanings

| Outcome | Meaning | Caller action |
|---|---|---|
| Backpressure rejection | This submission was refused before acceptance. | Retry under ordinary admission policy; do not report success. |
| `storage_unavailable` (`-32405`) | No durable writer is available, the handle is closed, or recovery is required. | Reopen/recover before depending on the affected state. |
| `storage_commit_indeterminate` (`-32404`) | An accepted append/flush or post-flush publication failed; the operation may be present in the recovery log. | Preserve the reported identity and recover/inspect before deciding whether to retry. |
| Success | The opted-in operation was flushed and its live publication completed. | Subsequent calls through that API gate see its published effects. |

The indeterminate error contains `operation_id` and `detail`. For the initial memory integration the identity is the affected memory ID; for episode integration it is the episode ID. These are diagnostic/recovery identities, **not** a general client-supplied deduplication-key protocol. Existing public success shapes do not yet return durable revision receipts. A disconnect may happen before the client learns a newly generated ID. A future request-ID/status protocol must resolve that case before claiming general safe retry.

After an uncertain operation, reads and mutations through the affected API handle are rejected until authoritative recovery. Non-Result snapshot/list helpers must raise an explicit recovery error rather than return an apparently valid empty answer. Direct mutation of exposed subsystem records is outside the API serialization contract. Audit/debug access is not a current-state factual query.

A clean reopen test establishes reconstruction for its recorded schedule. Process-kill tests establish the tested process-crash behavior. Neither alone proves power-loss durability, endpoint exactly-once effects, all concurrent schedules, or survival of arbitrary filesystem corruption.

## Additive truth query

`neodymem.v1.query_truth` takes the existing `pattern`, optional `context_id`, and optional integer `scan_budget`. It returns a `status`, plus `value` when supported:

| Status | Interpretation |
|---|---|
| `supported` | A latest visible initiation has a value. |
| `terminated` | The latest visible event terminates the fluent. This is not automatically an explicit negative proposition. |
| `unknown` | No sufficient visible event/value is available. |
| `unknown_context` | The requested context does not exist. |
| `demoted_context` | The context is not a live query context. |
| `inconsistent_context` | The active context is inconsistent under the selected policy. |
| `incomplete` | The query cannot complete within its declared candidate budget. |

Context visibility is applied before the candidate budget, so unrelated hypothetical events cannot evict a Real event from a fixed newest-event window. The budget is a bound on admitted visible candidates, not a guarantee of bounded total scanning time: an index/continuation design is still required for that stronger operating limit. Negative budgets produce `incomplete`; non-integer budgets are invalid requests.

Legacy `holds_now` keeps its existing nullable response shape. Clients requiring the distinctions above should use `query_truth`. No result here is a revision-bound proof certificate for a later prompt or external action; PLAN P3's evidence handoff and external precondition checks remain separate work.

## Derived-memory integration boundary

The new ATMS justification registry is an in-memory engine capability.
`Api.remember_derived` still calls the ordinary remember path and stores
`rule`/`premise_mids` in an explanatory table. That does not bind the remembered
proposition's support to those premises, and the explanatory table is not a
durable justification record. Withdrawing a premise therefore must not be
assumed to withdraw the derived API memory through this registry.

PLAN P2 still requires durable rule applications, replay, and EC/API support
integration before that end-to-end claim is available. Default prerequisite
tracking and defeat remain separate obligations. A durable acknowledgement
of the proposition does not certify the derivation that produced it.

ATMS cold-index publication uses a separate failure policy. The pluggable
backend exposes individual `put` and `delete` operations, with no shared
transaction or reliable undo contract. A failure during publication fences
the engine; this is not a successful rollback of the cold store. Recovery
must reconstruct accepted state from its authoritative inputs before the
engine can serve reads again. The in-memory justification registry is not
itself such a durable authority: discarding an engine cannot recover unlogged
rule applications automatically.

## Verification obligations

Keep writer blocking/failure tests distinct from API publication/recovery tests. Cover flush-before-success, stop while a waiter is blocked, a trailing non-log command, accepted failure and handle fencing, post-flush publication failure, process death immediately after acknowledged remember/retract/episode operations, and concurrent readers. Record the final commands and results in [PLAN_PROGRESS.md](PLAN_PROGRESS.md), including any uncovered cases.
