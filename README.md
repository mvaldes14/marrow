# Marrow

Marrow v0.1 is a single-process numeric gauge store backed only by an S3-compatible bucket. Project contract: `docs/spec.md`; design: `docs/design.md`.

## Status

Minimal durable vertical slice, pinned to Blood 0.0.27. CLI supports a write batch, durable MRW1 block + commit, same-body replay, different-body conflict, raw range query, label filtering, and deterministic row ordering. Each `write`, `ready`, and `query` recovers remote commit pages first; `ready` reports recovered count, and `query` uses recovered in-memory metadata. No local telemetry state.

Not implemented: HTTP service, aggregate operations, long-running readiness/reconciliation state machine, full failure-injection matrix, 10M acceptance run, or broad S3/TLS support. This is an evaluation prototype, not production-ready. SigV4 uses Blood `std.crypto` SHA-256/HMAC, which is unaudited; use only with synthetic data in trusted lab.

## Local MinIO run

Pre-create bucket `telemetry`. Example MinIO server and credentials:

```sh
MINIO_ROOT_USER=marrow-test MINIO_ROOT_PASSWORD=marrow-test-secret minio server /tmp/marrow-minio
mc alias set local http://127.0.0.1:9000 marrow-test marrow-test-secret
mc mb local/telemetry
```

Build and run one batch. JSON request remains local input only; durable bytes go to MinIO:

```sh
blood build marrow.main -o .build/marrow
export AWS_ACCESS_KEY_ID=marrow-test AWS_SECRET_ACCESS_KEY=marrow-test-secret
.build/marrow write http://127.0.0.1:9000 telemetry eval-prefix tests/fixtures/write-batch.json
.build/marrow write http://127.0.0.1:9000 telemetry eval-prefix tests/fixtures/write-batch.json # identical replay
.build/marrow query http://127.0.0.1:9000 telemetry eval-prefix tests/fixtures/query-raw.json
```

Use a fresh prefix for each run; objects are immutable and not cleaned up. Each CLI operation recovers commit metadata before proceeding. `ready` reports recovered commit count; `query` uses recovered in-memory metadata to select candidate blocks. To exercise write, replay, conflict, readiness, and query from a fresh working directory:

```sh
MARROW_BUCKET=telemetry scripts/minio-roundtrip.sh
```

Commands are `marrow probe`, `marrow ready`, `marrow write`, and `marrow query`; each takes endpoint, bucket, and prefix. Writes and queries are separate process invocations. Query supports `op: "raw"` only. S3 endpoint is HTTP-only here; TLS and general S3 interoperability are not validated.

## Development

Blood toolchain pin lives in `package.blood`; dependencies are pinned in `package.lock`.

```sh
blood check
blood test
blood lint
blood build marrow.main -o .build/marrow
```
