# Marrow

Marrow v0.1 is a single-process S3-backed telemetry store. It accepts OTLP/HTTP protobuf metrics, logs, and traces, plus JSON metric batches. Project contract: `docs/spec.md`; design: `docs/design.md`.

## Status

Pinned to Blood 0.0.27. The service recovers three signal catalogs at startup and gates traffic on readiness. OTLP gauge points with the same name are grouped into bounded 10,000-sample durable writes; requests containing sums, histograms, exponential histograms, or summaries return 400 without acknowledgment instead of silently dropping those points. Metrics use MRW1 blocks; logs and spans use separate versioned typed blocks, preserving each OTLP record/span protobuf payload in hex for raw readback. All signals use the same immutable block + commit durability path and automatic bucket-root prefixes: `metrics/`, `logs/`, and `traces/`. No local telemetry state.

HTTP surface: `GET /ready`, `GET /debug/timing` (cumulative S3 write-stage nanoseconds, stored samples, and rejected 429 count); JSON `POST /v1/write` and shared JSON `POST /v1/query`; OTLP/HTTP protobuf `POST /v1/metrics`, `/v1/logs`, and `/v1/traces`. Metric queries support raw, min, max, sum, avg, and count; logs/traces support bounded raw readback by time and stringified attributes. Request bodies are capped at 8 MiB. Full failure-injection matrix, broad OTLP field filtering, and general S3/TLS support remain deferred. This is an evaluation prototype, not production-ready. SigV4 uses Blood `std.crypto` SHA-256/HMAC, which is unaudited; use only with synthetic data in trusted lab.

## Local MinIO run

Pre-create bucket `telemetry`. Example MinIO server and credentials:

```sh
MINIO_ROOT_USER=marrow-test MINIO_ROOT_PASSWORD=marrow-test-secret minio server /tmp/marrow-minio
mc alias set local http://127.0.0.1:9000 marrow-test marrow-test-secret
mc mb local/telemetry
```

Build and run one JSON batch. JSON file is request input; Marrow encodes samples into durable MRW1 blocks and writes them to MinIO:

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
MARROW_BUCKET=telemetry scripts/http-minio-smoke.sh
```

Commands are `marrow probe`, `marrow ready`, `marrow write`, `marrow query`, and `marrow serve`. CLI storage commands take endpoint, bucket, and prefix; the server takes a bucket and routes data into signal-specific roots. Query supports raw reads and `min`, `max`, `sum`, `avg`, and `count` aggregates. S3 endpoint is HTTP-only here; TLS and general S3 interoperability are not validated.

Run long-lived HTTP service on loopback:

```sh
.build/marrow serve --listen 127.0.0.1:7400 --storage s3://telemetry --endpoint http://127.0.0.1:9000
curl -i http://127.0.0.1:7400/ready
curl -i -H 'Content-Type: application/json' --data-binary @tests/fixtures/write-batch.json http://127.0.0.1:7400/v1/write
curl -i -H 'Content-Type: application/json' --data-binary @tests/fixtures/query-raw.json http://127.0.0.1:7400/v1/query
```

Listener defaults to loopback; `0.0.0.0` is accepted for explicitly isolated container networks. During recovery or after a storage failure, `/ready` returns 503 and write/query/metrics/logs/traces return 503. First new write returns 201; byte-identical replay returns 200. This endpoint has no authentication; keep it on trusted local interfaces.

## Docker integration and OTLP telemetry

Docker Compose builds Marrow with pinned Blood 0.0.27, starts PGSTY Silo (MinIO-compatible S3), creates `telemetry`, then runs CLI and HTTP integration smoke tests:

```sh
docker compose up --build --abort-on-container-exit integration
docker compose down
```

Silo API/console bind to host loopback on ports 9000/9001. Marrow accepts numeric gauge metrics, logs, and spans over OTLP/HTTP protobuf at `/v1/metrics`, `/v1/logs`, and `/v1/traces`. Bucket-only storage config routes signals to top-level `metrics/`, `logs/`, and `traces/` keys; `otlp` is transport, not storage layout. Run OpenTelemetry `telemetrygen` on demand:

```sh
docker compose --profile telemetry up -d --build marrow-otlp
docker compose --profile telemetry run --rm telemetrygen metrics --otlp-http --otlp-insecure --otlp-endpoint marrow-otlp:7400 --metrics 10
docker compose --profile telemetry exec marrow-otlp marrow query http://minio:9000 telemetry metrics /opt/marrow/tests/fixtures/query-otlp-generated.json
scripts/otlp-signals-smoke.sh # sends logs/spans, restarts Marrow, verifies identical raw readback
docker compose --profile telemetry down
```

Queries return generated metrics, log records, and spans read from Silo after commit. Log and span responses include parsed time/attributes plus the complete per-record OTLP protobuf payload as hex. Use `--metrics 100` for more points. OTLP gRPC, metric sums, histograms, and exponential histograms remain unsupported. The test services stay on Compose’s private network; credentials are fixed test-only values. Keep S3 ports off untrusted networks.

## Benchmark

Run `./benchmark.sh [points-per-run] [measured-runs] [batch-size]`. Script separates Marrow's S3 stage timings from CPU/RSS, checks generator errors and Marrow-side 429s, and verifies stored sample rows on both Marrow and VictoriaMetrics before accepting throughput rows. VictoriaMetrics 429 count comes from visible telemetrygen log entries; keep this distinction in comparisons. Artifacts land under `.benchmark/<run-id>/`.

A local query-path microbenchmark used one MRW1 block with 10,000 raw samples in descending timestamp order and seven alternating API queries per version. Median end-to-end query time fell from 454 ms at `a0fb2f5` to 10.6 ms with the scan/sort changes (42.9×); every response contained the expected 10,000 ordered rows. Timing includes local Silo GET, checksum, decode/filter, sort, JSON serialization, and transfer. Synthetic single-block result; not a general throughput claim.

## Development

Blood toolchain pin lives in `package.blood`; dependencies are pinned in `package.lock`.

```sh
blood check
blood test
blood lint
blood build marrow.main -o .build/marrow
```
