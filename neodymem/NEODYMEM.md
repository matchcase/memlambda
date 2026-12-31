# neodymem: As-Built Architecture & Implementation Status

**neodymem** is a single-process OCaml library and Unix-socket JSON-RPC daemon providing persistent, revisable, justification-tracked memory for `memlambda`. It combines an Assumption-Based Truth Maintenance System (ATMS), an Event Calculus (EC) timeline, an ALC Description Logic (DL) classifier, brand-distinct hypothetical contexts, and `lambda_rtool` skill invocation over an append-only binary log and LMDB index.

For the exact wire protocol and empirically captured JSON-RPC payloads, see [PROTOCOL.md](PROTOCOL.md). For the broader joint research design, see [SPEC.md](SPEC.md). For verified test counts and open proof obligations, see [docs/CLAIM_LEDGER.md](../docs/CLAIM_LEDGER.md).

## Implementation Status Matrix

| Subsystem | Location | As-Built Status | Notes and Current Scope |
|---|---|---|---|
| Append-only log & LMDB store | `lib/store/` (`log.ml`, `lmdb_env.ml`, `store.ml`, `writer.ml`, `snapshot.ml`) | Shipped | Durable append + `fsync` before live publication for memory, retraction, and episode paths (`lib/api/api.ml`); MVCC read snapshots via `Api.Snapshot.with_snapshot`. Handle fences with `storage_commit_indeterminate` / `storage_unavailable` on indeterminate write/publication failures. |
| ATMS engine | `lib/atms/` (`atms.ml`, `atms_label.ml`, `atms_nogood.ml`, `atms_consequents.ml`, `atms_deferred.ml`, `atms_drain_worker.ml`) | Shipped | Focused worlds, minimal assumption-set labels (`Atms_label`), nogood propagation, and deferred retraction drain worker. `Atms_types.{label_subsumes,label_join}` in `lib/core/atms_types.ml` are uncalled type-layer stubs; live code uses `Atms_label`. |
| Event Calculus timeline | `lib/ec/` (`ec.ml`, `fluent_pattern.ml`) | Shipped | `holds_now`, `valid_range`, and additive `query_truth` returning explicit statuses (`supported`, `terminated`, `unknown`, `unknown_context`, `demoted_context`, `inconsistent_context`, `incomplete`) with context visibility filtering applied before scan budgets. |
| Description Logic classifier | `lib/dl/`, `ontology/top.dl` | Shipped | Pinned 13-concept top ontology (`ontology/top.dl`, embedded in `bin/neodymem.ml`) plus ALC tableau classifier (`dl_tableau.ml`) and runtime specialization via `extend-tbox`. |
| Canonical entity store | `lib/entity/` | Shipped | Entity identity tables and surface-form indexes backed by LMDB DBIs. |
| Defaults | `lib/defaults/`, `seed/defaults/*.sexp` | Shipped | Four authored Reiter-style default files (`most_recent_referent.sexp`, `persist_unless_terminated.sexp`, `tool_failure_is_transient.sexp`, `user_assertions_are_true.sexp`). |
| Retrieval & embeddings | `lib/retrieve/` (`ann.ml`, `embedding.ml`, `spread.ml`, `struct_.ml`) | Shipped (pure-OCaml linear scan) | `ann.ml` performs a pure-OCaml linear scan over cosine similarity (deterministic tie-breaking by `belief_id`), behind a swappable `Embedding.embed` ref. Default embedder is a deterministic 256-dim feature-hashing lexical embedder (word uni/bigrams + intra-word character trigrams, TF-weighted, L2-normalized). No HNSWlib FFI or FAISS sidecar is vendored. |
| Natural-language extraction | `lib/extract/` (`extract.ml`, `amr_driver.ml`, `amr_types.ml`) | Structured wire path shipped; AMR sidecar optional | `remember_proposition` is the primary shipped ingest RPC. `remember` (raw NL text) expects an attached `Amr_driver.t` sidecar; no AMR sidecar process is bundled in this repository, so `remember` returns `extraction_failed` unless a driver is attached. In `memlambda`, NL extraction runs in `agent/extractor.py` and commits via `remember_proposition`. |
| Hypothetical contexts | `lib/hypo/` (`context.ml`, `hypo.ml`) | Shipped | `assume`, `holds_in`, `would_conflict_on_commit`, `commit`, `commit_with_recheck`, and `diff`, with source-tag rewrite on promotion and Real-caller redaction (`redacted_hypo`) in `why`. |
| Episodes & skills | `lib/procedural/`, `lib/skill/` | Shipped (skills + episodes; no bundled MOP seed corpus) | Durable episodes (`begin_episode`, `end_episode`, `list_open_episodes` rehydrated on restart) and `invoke_skill` wired to `lambda_rtool` (`>= 0.2.1`) with runtime refinement checks. |
| JSON-RPC wire & server | `lib/api/` (`api.ml`, `server.ml`, `wire.ml`, `client.ml`, `api_gate.ml`, `remember_log.ml`) | Shipped | JSON-RPC 2.0 over Unix domain sockets (NDJSON framing, protocol v1, namespace `neodymem.v1.*`), one OS thread per connection behind a process-wide mutex, bounded by `--max-connections`, `--idle-timeout-s`, and `--rpc-max-message-bytes`. |
| Config, metrics, tracing | `lib/config/`, `lib/metrics/`, `lib/tracing/` | Shipped | Configuration helpers, in-process counters, trace sampling (`--tracing-sample-pct`), and OTLP/HTTP span export (`lib/tracing/otlp_http.ml`, `--tracing-otlp-endpoint`). |
| Microbenchmarks | `bench/`, `bin/bench_cli.ml`, `bin/bench_compare.ml`, `bench/results/*-small.json` | Shipped | Reproducible synthetic workloads (`neodymem-bench`) and regression comparison (`neodymem-bench-compare`). |

## Shipped Repository Layout

```text
neodymem/
  bin/
    neodymem.ml              CLI and daemon entrypoint (`neodymem`)
    bench_cli.ml             Benchmark runner (`neodymem-bench`)
    bench_compare.ml         Benchmark diff tool (`neodymem-bench-compare`)
  lib/
    core/                    IDs, Time, Neo_d, Refinement, Justification, Audit, errors
    store/                   Append-only log, LMDB env, writer queue, snapshots
    atms/                    Focused worlds, labels, nogoods, deferred drain worker
    ec/                      Event Calculus timeline, fluent patterns, query_truth
    dl/                      ALC DL parser, sexp codec, tableau classifier
    entity/                  Entity and surface-form LMDB tables
    extract/                 AMR sidecar driver protocol and sanitization helpers
    defaults/                Authored Reiter-style defaults engine
    retrieve/                Linear-scan ANN, lexical embedder, spreading activation, structural filter
    hypo/                    Hypothetical contexts, conflict check, commit/recheck, diff
    procedural/              Episodes and procedural bindings
    skill/                   λ-RTool bridge, skill registry, refinement-checked invocation
    api/                     Public OCaml API (`api.mli`), wire codec (`wire.ml`), threaded server (`server.ml`), client (`client.ml`)
    config/                  Configuration parser and runtime tunables
    metrics/                 In-process metrics registry
    tracing/                 Trace spans and OTLP/HTTP exporter
    *_testing/               Test-only helpers excluded from production executables
  ontology/top.dl            Pinned 13-concept top ontology
  seed/defaults/             Authored default rules (.sexp)
  bench/                     Benchmark library and committed 10k-event (`small`) reference snapshots
  test/
    unit/                    348 unit tests across 18 suites
    falsifier/               65 named invariant falsifiers (`I-*`)
    corpus/                  Extraction role and retrieval test corpora
  tool/
    check_release_link.sh    CI gate: verifies no production target links `*_testing` libraries
    check_audit_kinds.sh     CI gate: verifies every emitted audit kind is in `lib/core/audit.ml`
  tools/probe.sh             Quick local daemon smoke probe
  PROTOCOL.md                Empirically captured JSON-RPC 2.0 wire contract
  SPEC.md                    Joint design overview for λ-RTool + neodymem
  NEODYMEM.md                This document
```

## Shipped CLI (`neodymem`)

Built via `opam exec -- dune build` from the repository root (`_build/default/neodymem/bin/neodymem.exe`).

### Initialization and Daemon

```bash
# Create a new substrate directory (writes log.bin, idx/, ontology/top.dl)
neodymem init /path/to/substrate

# Run the JSON-RPC 2.0 Unix-socket daemon
neodymem daemon \
  --dir /path/to/substrate \
  --socket /tmp/neodymem.sock \
  --lmdb-map-size-gib 64 \
  --rpc-max-message-bytes 16777216 \
  --max-connections 64 \
  --idle-timeout-s 300 \
  --tracing-sample-pct 1
```

Optional daemon flag `--tracing-otlp-endpoint URL` enables OTLP/HTTP span export (empty disables).

### Local Inspection and RPC Client Subcommands

- **Direct substrate subcommands:** `inspect`, `extend-tbox`, `recall`.
- **RPC client subcommands (via `--socket PATH`):** `holds-now`, `valid-range`, `recall-rpc`, `remember`, `forget`, `retract`, `begin-episode`, `end-episode`, `assume`, `holds-in`, `would-conflict-on-commit`, `commit`, `commit-with-recheck`, `invoke-skill`, `conflicts-with`, `expand-conflicts`, `diff`, `why`.

Offline maintenance subcommands such as `compact`, `migrate`, or `rebuild-indexes` are not implemented in the shipped CLI; on daemon reopen, in-memory ATMS, timeline, episode, and retrieval state is rebuilt by replaying `log.bin`.

## Persistence, Replay, and Boundaries

1. **Durability contract:** The API's main `remember_proposition`, `forget`, `retract`, `begin_episode`, and `end_episode` paths append to `log.bin` and `fsync` before publishing live state and returning success. See [PROTOCOL.md §6](PROTOCOL.md#6-persistence-note) for fencing semantics (`storage_commit_indeterminate`, `storage_unavailable`) and current boundaries.
2. **Retraction clipping:** `retract` records a singleton nogood for the memory's assumption and persists an `L_retract` record with the verbatim reason string. Event Calculus visibility filtering drops the unsupported initiation without synthesizing a fake termination event, preserving multi-support semantics and keeping the reason queryable via `why` across restarts.
3. **Brand re-attestation and sink stripping:** `lib/api/wire.ml` is the sole wire decoder for `Neo_d` values (auto-derived Yojson decoders are intentionally avoided). Inbound wire values pass through `Brand_attestation.Internal.from_wire`, and inbound `Final`-position SQL sink annotations are stripped on ingestion.
4. **Known limitations:**
   - Single-process, single-writer daemon serialized behind a process-wide mutex.
   - Linear-scan retrieval in `lib/retrieve/ann.ml` with the 256-dim lexical embedder by default; swap via `Embedding.set_embedder` for dense semantic retrieval.
   - `Time.of_iso` (`lib/core/time.ml`) returns `None`; wire timestamps use `{ns, seq}` records.
   - Client-supplied idempotency/request IDs and log revision receipts in public RPC responses remain open work (see [docs/CLAIM_LEDGER.md](../docs/CLAIM_LEDGER.md)).

## Testing, Benchmarks, and Static Gates

From the repository root:

```bash
# Run all neodymem unit tests (348) and invariant falsifiers (65)
opam exec -- dune runtest --force neodymem

# Run static CI gates
bash neodymem/tool/check_release_link.sh
bash neodymem/tool/check_audit_kinds.sh
```

The committed `bench/results/*-small.json` files are 10,000-event reference snapshots captured on a single developer workstation (with anonymized hostname `"local-workstation"` and historical commit metadata). Use `neodymem-bench` and `neodymem-bench-compare` to measure relative changes on your own hardware rather than treating those files as cross-machine latency guarantees.

## Related Documentation

- [PROTOCOL.md](PROTOCOL.md): JSON-RPC 2.0 wire format, method schemas, and error codes.
- [SPEC.md](SPEC.md): joint design summary for λ-RTool and neodymem.
- [λ-RTool README](../lambda-rtool/README.md) and [λ-RTool Calculus Spec](../lambda-rtool/paper/SPEC.md).
- [Claim and Conformance Ledger](../docs/CLAIM_LEDGER.md): separation of implemented tests from open proof obligations.
