# Marrow v0.1 · Storage design

The bucket contains everything required to discover, validate and read committed batches. RAM holds a rebuildable catalog and bounded request buffers. Marrow never stages telemetry on local disk.

## Current prototype scope

The current evaluation slice includes CLI commands and a loopback HTTP service. CLI `write`, `ready`, and `query` invocations recover commit pages before proceeding. The service starts unready, retries bucket recovery on a one-second tick, and exposes `/ready` as 503 until recovery succeeds. Transient write/query storage failures clear readiness and retry recovery; a detected missing or corrupt committed object permanently clears readiness for that process. A successful write installs its commit in the in-memory catalog before replying. Catalog remains a flat commit vector, not a metric/time index. A fresh process discovers committed data from the bucket without local state. S3 listing parsing validates response envelope, key/content pairs, and truncation/token consistency; malformed pages fail closed. Raw range filtering and stable ordering are implemented. Aggregates, indexed catalog, full failure matrix, and 10M acceptance run remain out of scope. `scripts/minio-roundtrip.sh` checks CLI persistence; `scripts/http-minio-smoke.sh` checks HTTP readiness, write/replay/conflict, and raw query against MinIO.

## First integration test

Pin a Blood compiler revision and record it in the repository. Before building HTTP handlers, prove that the chosen S3 client can create an object conditionally, distinguish an existing key, fetch bytes and list through multiple pages against MinIO. Require atomic create-if-absent and consistent reads and listings. If this test fails, keep working against an in-memory test double and mark remote durability unverified.

## Modules

| Module | Responsibility |
| --- | --- |
| api | Decode bounded JSON batches/queries and OTLP/HTTP protobuf metrics; translate errors into the spec |
| engine | Serialize operations, manage readiness and reconcile retries |
| codec | Encode and validate deterministic v1 blocks |
| store | create_if_absent, get and list_page over a prefix |
| catalog | Map batch IDs to commits and metric names to time ranges |
| query | Prune blocks, filter rows and reduce results |

Keep one active storage operation at a time. The manual `http.App` buffers a bounded request body before handler dispatch, so its 429 lock-busy response cannot reject before body receipt; synchronous dispatch normally serializes handlers and makes this response rare. A lower-level `Handler.check_head` admission path is deferred. API handlers hold the shared state mutex across storage operations, so queries cannot observe a partially installed commit. The API installs a successful commit into the catalog before acknowledging; moving this ownership into the engine is a later cleanup.

## Two objects per batch

All keys are relative to the configured prefix. For JSON writes, compute D as lowercase hex SHA-256 of the original request body. OTLP/HTTP protobuf requests are decoded into one internal batch per supported metric; batch IDs derive from the OTLP request digest and metric position, while each internal batch is hashed for its immutable block identity. Use a deterministic encoder.

- blocks/v1/{batch_id}/{D}.bin holds immutable column data.
- commits/v1/{batch_id}.json publishes one batch. Store version, batch ID, request digest, metric, minimum and maximum timestamp inclusive, row count, byte length and SHA-256 of the block. Derive the block key from the ID and D.

A commit object is the sole publication point. A block without a commit is invisible. Different payloads for a single ID have different block keys, so a losing retry cannot replace published bytes.

### Signal prefix and tested example

Treat the configured S3 prefix as a signal namespace, not an ingest-protocol namespace. For metrics, use bucket `telemetry` and prefix `metrics`; S3 keys then begin `metrics/`, not `telemetry/metrics/` (the bucket name is outside the object key) and not `otlp/` (OTLP is the transport).

The Compose integration test runs Marrow with `--storage s3://telemetry/metrics`, sends 10 generated gauge points through OTLP/HTTP using `telemetrygen`, then queries metric `gen` with `tests/fixtures/query-otlp-generated.json`. The test confirms all 10 points are readable after persistence. Object IDs and SHA-256 digests vary by request, so concrete keys have this shape. `<request-digest-prefix>` is first 40 hex chars of OTLP request SHA-256:

```text
bucket: telemetry
metrics/blocks/v1/otlp-<request-digest-prefix>-<metric-index>/<internal-request-sha256>.bin
metrics/commits/v1/otlp-<request-digest-prefix>-<metric-index>.json
```

The binary block stores normalized samples; the commit JSON stores metadata and points to the block. The incoming protobuf request is not itself stored as an S3 object.

### Block format

Use little-endian fixed-width fields. Write four ASCII bytes MRW1, u32 row count N and u32 series count S. Follow with S label dictionaries in first-seen order. Each dictionary has a u32 pair count and key/value UTF-8 strings sorted by key bytes. Prefix each string with its u32 byte length. Then write three contiguous arrays in input order, N u32 zero-based dictionary IDs, N i64 timestamps and N IEEE 754 float64 values. Metric name lives in the commit.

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

Look up the metric in RAM. Skip blocks with max_ms < start_ms or min_ms >= end_ms. Fetch each candidate once in batch ID order, verify it, select matching series IDs from the dictionary and scan rows in order. Reduce aggregates incrementally. For raw reads retain only matching row references plus required dictionaries up to the result limit. Release unrelated block memory after each scan.

The selective benchmark should fetch one block and zero commit objects after startup. A disjoint range should fetch nothing. Count remote calls and bytes to expose read amplification. Recovery costs one metadata GET per batch plus listing pages. Measure this before adding catalog snapshots.

## Build order

1. Prove MinIO operations and encode a three-row fixture (completed).
2. Publish a batch, recover catalog in a fresh process, and query it (small MinIO fixture completed); stub tests cover ordering, orphan retry, and corrupt blocks. Full failure matrix remains.
3. Add indexed catalog/readiness reconciliation and aggregate operations; the initial HTTP routes and readiness gate are implemented, but admission remains buffered and recovery still scans all commit pages.
4. Run the full fixture and publish measured results alongside pinned build details.
