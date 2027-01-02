# Marrow v0.1 · Storage design

The bucket contains everything required to discover, validate and read committed batches. RAM holds a rebuildable catalog and bounded request buffers. Marrow never stages telemetry on local disk.

## Current prototype scope

The current evaluation slice includes CLI commands and a loopback HTTP service. CLI `write`, `ready`, and `query` invocations recover commit pages before proceeding. The service recovers metrics/logs/traces catalogs at startup, retries transient recovery on a one-second tick, and exposes `/ready` as 503 until recovery succeeds. Transient write/query storage failures clear readiness and retry recovery; detected committed-data corruption keeps that process unready. Successful writes install commits in the in-memory catalog before replying. Catalogs remain flat commit vectors, not metric/time indexes. A fresh process discovers all committed data from the bucket without local state. S3 listing parsing validates response envelope, key/content pairs, and truncation/token consistency; malformed pages fail closed. Metric raw/aggregate queries and bounded log/span raw queries are implemented. The 10M metrics acceptance script and OTLP logs/traces restart/readback have passed. Indexed catalogs and the full crash/failure matrix remain deferred.

## First integration test

Pin a Blood compiler revision and record it in the repository. Before building HTTP handlers, prove that the chosen S3 client can create an object conditionally, distinguish an existing key, fetch bytes and list through multiple pages against MinIO. Require atomic create-if-absent and consistent reads and listings. If this test fails, keep working against an in-memory test double and mark remote durability unverified.

## Modules

| Module | Responsibility |
| --- | --- |
| api | Decode bounded JSON batches/queries and OTLP/HTTP protobuf metrics, logs, and traces; translate errors into the spec |
| engine | Serialize operations, manage per-signal catalogs/readiness, and reconcile retries |
| codec | Encode and validate MRW1 metrics, MRL1 logs, and MRT1 span blocks |
| store | create_if_absent, get and list_page over a prefix |
| catalog | Map batch IDs to commits and metric names to time ranges |
| query | Prune blocks, filter rows and reduce results |

API handlers hold the shared state mutex only for short snapshots, readiness/accounting updates, and catalog publication. S3 recovery, writes, and query block reads run outside the mutex. Queries use a cloned catalog snapshot; writes merge the durable winning commit into the current catalog under the mutex, so concurrent completions cannot overwrite each other's installs. Conditional S3 object creation and idempotent catalog install reconcile same-ID races. Recovery is single-flight, waits for all writes already in S3 I/O to finish, and uses an epoch token so a stale scan cannot overwrite state after a storage failure or corruption. A successful write whose state became unavailable before catalog publication returns 503; retry is safe because batch IDs are idempotent, and recovery cannot publish a catalog snapshot until that write has either installed or completed. The manual `http.App` buffers a bounded request body before handler dispatch, so its 429 snapshot-busy response cannot reject before body receipt; a lower-level `Handler.check_head` admission path remains deferred.

## Two objects per batch

All keys are relative to the configured prefix. For JSON writes, compute D as lowercase hex SHA-256 of the original request body. OTLP/HTTP protobuf requests are decoded into signal-typed batches; IDs derive from request digest and signal position, while each encoded block gets its own checksum and immutable key. Use deterministic encoding.

- blocks/v1/{batch_id}/{D}.bin holds immutable signal-typed data.
- commits/v1/{batch_id}.json publishes one batch. Store version, batch ID, request digest, signal/metric, minimum and maximum timestamp inclusive, row count, byte length and SHA-256 of the block. Derive the block key from the ID and D.

A commit object is the sole publication point. A block without a commit is invisible. Different payloads for a single ID have different block keys, so a losing retry cannot replace published bytes.

### Signal prefix and tested example

Use the configured bucket only. Marrow selects top-level signal roots: `metrics/`, `logs/`, and `traces/`. The bucket name is outside the object key; `otlp` is the transport, not storage namespace.

The Compose telemetry test starts Marrow with `--storage s3://telemetry`. OpenTelemetry `telemetrygen` sends metric, log, and trace data through OTLP/HTTP. CLI raw queries read each signal from its own root; logs/traces queries also pass after restarting Marrow. Metrics use 10 generated gauge points in the basic smoke. Object IDs and SHA-256 digests vary by request, so metric keys have this shape. `<request-digest-prefix>` is first 40 hex chars of OTLP request SHA-256:

```text
bucket: telemetry
metrics/blocks/v1/otlp-<request-digest-prefix>-<metric-index>/<internal-request-sha256>.bin
metrics/commits/v1/otlp-<request-digest-prefix>-<metric-index>.json
```

MRW1 stores normalized metric samples; MRL1 and MRT1 store versioned JSON-encoded typed records/spans. Log/span models retain each complete record/span protobuf payload and resource/scope protobuf payload as hex, alongside parsed query fields. Commit JSON stores metadata and points to the signal-typed block. Incoming request envelopes are not stored as S3 objects.

### Signal block formats

MRW1 metric blocks use little-endian fixed-width fields: magic, u32 row count N, u32 series count S, S label dictionaries in first-seen order (pairs sorted by key bytes), then N u32 dictionary IDs, N i64 timestamps, and N IEEE 754 float64 values. Metric name lives in the commit.

MRL1 log and MRT1 span blocks use their magic plus JSON-encoded typed records. Typed records retain parsed time/identity/attributes and hex-encoded complete OTLP record/span payloads and resource/scope payloads. This keeps unknown nested OTLP fields available for raw readback while enabling time and attribute filtering.

Verify length and checksum before decoding. Reject unsupported versions, invalid lengths, out-of-range IDs, nonfinite values, mismatched counts or bounds, and trailing bytes. Check arithmetic before allocation. Test round trips and truncated inputs.

## Publication and recovery

1. Validate, hash and check the catalog. Resolve known IDs by digest as specified in Marrow-spec.md.
2. Encode in RAM and conditionally create the block. If it exists, verify its bytes before reuse.
3. Conditionally create the commit. On conflict read the winner and compare digests. On ambiguous completion return 503 and suspend normal service until reconciliation. Retry conditional publication of the same commit after verifying the block, or rebuild on restart.
4. Install the winning commit in RAM exactly once before success. A conflict with a different digest returns 409.
5. At startup list every page under commits/v1/ and fetch each record. Validate schema, ID against key, digest format, counts and time bounds. Build the catalog before reporting ready. Retry transient failures. Fail closed on malformed metadata. Verify data lazily on read.

| Injected failure | Required observation |
| --- | --- |
| Kill before block creation | No rows after restart |
| Kill after block and before commit | No rows until retry publishes once |
| Kill after commit and before response | Rows survive and retry adds zero |
| Drop successful commit response | Same-ID retry converges on one commit |
| Short page with continuation token | Recovery follows token to completion |
| Missing or damaged referenced block | Matching query fails visibly |
| Inaccessible catalog | Readiness remains false |

## Read path

Look up the metric in RAM. Skip blocks with max_ms < start_ms or min_ms >= end_ms. Fetch each candidate once in batch ID order and verify it. For MRW1 blocks, decode columnar arrays, match each label dictionary once, then scan timestamps and values directly; aggregate reads avoid materializing a sample and label map per row. Raw reads materialize only matching samples and sort collected hits once by timestamp, batch ID, and row position. Logs and traces also collect matches and sort once. Enforce the 10,000-result limit and release each block after scanning.

The selective benchmark should fetch one block and zero commit objects after startup. A disjoint range should fetch nothing. Count remote calls and bytes to expose read amplification. Recovery costs one metadata GET per batch plus listing pages. Measure this before adding catalog snapshots.

## Current verification

1. MinIO/Silo persistence, replay/conflict, readiness, and raw metric query smoke pass.
2. Unit suite, lint, and build pass. Metric aggregates `min`, `max`, `sum`, `avg`, and `count` are covered.
3. `scripts/acceptance-10m.sh` verifies 10M metric samples, aggregate expectations, SIGKILL/restart from an empty working directory, and full raw comparison in bounded windows.
4. OpenTelemetry `telemetrygen` log/span requests pass OTLP/HTTP ingest, CLI raw query, process restart, and identical readback.
5. Deferred: indexed catalogs, full crash/failure injection matrix, OTLP/gRPC, metric sums/histograms, general S3/TLS interoperability, and production hardening.
