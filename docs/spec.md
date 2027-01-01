# Marrow v0.1 · MVP specification

**Release gate** — A fresh Marrow process must reproduce all 10 million acknowledged samples from a MinIO bucket alone. No local data directory, persistent volume or external catalog may survive the restart.

One Blood binary serves OTLP metrics, logs, and traces on loopback, plus JSON metric batches. One process owns a dedicated bucket and writes each signal under its root prefix (`metrics/`, `logs/`, or `traces/`). Use synthetic data in a trusted lab. The API has no authentication.

## Run contract

```sh
marrow serve --listen 127.0.0.1:7400 --storage s3://telemetry --endpoint http://127.0.0.1:9000
```

Supply credentials through AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY. Pre-create the bucket. Pass bucket only; Marrow routes signals to root prefixes (`metrics/`, `logs/`, `traces/`) independent of ingest protocol. The bucket name is not an object-key directory. The listener defaults to loopback; `0.0.0.0` is available for an isolated container network. The service remains available while recovering; GET /ready returns 503 until recovery succeeds. Transient storage errors during write/query invalidate readiness and trigger recovery retries. A detected corrupt or missing committed object returns 500 and keeps that process unready. An inaccessible bucket must never appear empty. Current implementation caps request bodies at 8 MiB and supports raw plus `min`, `max`, `sum`, `avg`, and `count` query operations.

## OTLP metrics ingest

POST `/v1/metrics` accepts OTLP/HTTP protobuf (`Content-Type: application/x-protobuf`) ExportMetricsServiceRequest. First supported subset is numeric gauge data points (`as_double` or `as_int`) with point timestamps and stringifiable resource/datapoint attributes. Timestamps convert from Unix nanoseconds to Marrow Unix milliseconds. Each metric’s points are durably committed through the same immutable batch/block path as JSON writes. Successful requests return an empty protobuf ExportMetricsServiceResponse with HTTP 200. OTLP gRPC, sums, histograms, exponential histograms, and nonnumeric points are unsupported.

## OTLP logs and traces ingest

POST `/v1/logs` and `/v1/traces` accept OTLP/HTTP protobuf `ExportLogsServiceRequest` and `ExportTraceServiceRequest`. Log records preserve timestamp/observed timestamp, severity, IDs, stringifiable resource/scope/record attributes, schema URLs, and the complete record protobuf payload in `record_proto_hex`. Spans preserve start/end timestamps, trace/span/parent IDs, trace state, name, kind, stringifiable resource/scope/span attributes, schema URLs, and complete span protobuf payload in `span_proto_hex`; this includes events, links, status, and other span fields. Resource and instrumentation-scope protobuf payloads are retained as hex too. Nanosecond timestamps convert to Unix milliseconds. Typed log/span blocks are versioned separately from MRW1 metrics and use the same immutable block + commit durability path.

Successful requests return empty protobuf `ExportLogsServiceResponse` or `ExportTraceServiceResponse` with HTTP 200. Raw readback returns at most 10,000 records/spans, time-filtered; `labels` query map matches stringified resource, scope, and signal-record attributes. OTLP gRPC is unsupported.

## Write a batch

POST /v1/write with application/json. Each batch contains one metric across one or more series.

```json
{"batch_id":"run1-0001","metric":"cpu.utilization","samples":[
  {"ts_ms":1000,"labels":{"node":"eva01"},"value":0.25},
  {"ts_ms":2000,"labels":{"node":"eva01"},"value":0.75},
  {"ts_ms":2000,"labels":{"node":"eva02"},"value":0.1}
]}
```

- Batch IDs match [a-zA-Z0-9_-]{1,64} and are unique across the prefix. Retry with the same ID and identical body bytes.
- Require 1–50,000 samples and at most 8 MiB per request. Validate the whole batch before storage. Reject duplicate JSON keys.
- Use nonnegative signed 64-bit Unix milliseconds, finite float64 values and a required map of string labels. Metric and label names must be nonempty. Label order has no meaning.
- Accept out-of-order samples. Keep repeated timestamps, including duplicates across distinct batches. A series is a metric plus its complete label set.
- First commit returns 201 with {"batch_id":"run1-0001","count":3}. Identical replay returns 200 with the same result. Reusing an ID with different bytes returns 409.
- Success means the entire batch is durable and queryable. A timeout or 503 leaves the outcome unknown. Retry the original batch. Never invent a new ID for a retry.

## Read a range

POST /v1/query with application/json. `signal` defaults to `metrics`; use `logs` or `traces` for typed raw records. `metric` is required only for metric queries. `labels` filters metric labels or stringified log/span attributes.

```json
{"signal":"traces","labels":{"service.name":"checkout"},"start_ms":1000,"end_ms":3000,"op":"raw"}
```

Match metric exactly and AND all specified label equalities. Extra stored labels are allowed. An empty map matches every series for the metric. Include start and exclude end. Require start_ms < end_ms.

Return 200 with {"count":2,"value":0.5}. Operations min, max, sum, avg and count produce one scalar across all matches. For count, value equals count. Empty aggregates return count zero and null value except count, which returns zero. Reject nonfinite aggregate results with 422.

For metric `op: "raw"`, return `{"samples":[...]}` in write sample format, sorted by timestamp, then batch ID and original row position. For log/trace `op: "raw"`, return `{"records":[...]}` with parsed fields and complete OTLP record/span payload hex. Sort by signal timestamp, batch ID, then original record position. Cap at 10,000 matches. Return 413 if exceeded and advise a narrower range. Never silently truncate.

Malformed input or unknown operations return 400, oversize requests 413, unsupported content types 415, busy server 429 and unavailable storage 503. Corruption returns 500. Errors use {"error":"code","message":"detail"}. Never return partial query results.

## Acceptance run

1. Start with a fresh prefix. Generate 200 batches numbered b = 0…199, each containing 50 consecutive seconds across 1,000 nodes numbered n = 0…999. Use metric test.gauge, label node as a decimal string, second t = 50b…50b+49, ts_ms = 1000t and value = 1000t + n. Use stable IDs and retain expected data in the test harness.
2. Confirm 10,000,000 samples and sum 49,999,995,000,000 across [0,10000000) ms. For node 7 over [50000,60000) expect 10 rows, min 50007, max 59007 and avg 54507.
3. Kill Marrow without shutdown. Start a new process with an empty working directory and the same remote prefix. Repeat step 2. Compare every raw row against the generator in 1,000 ten-second windows. Check boundaries, labels and values.
4. Use `scripts/acceptance-10m.sh` to generate the metrics dataset, verify aggregates, SIGKILL/restart from an empty working directory, and compare all rows in 1,000 windows.
5. Generate OTLP logs and traces with telemetrygen, query raw records, restart Marrow, and verify identical readback. In a separate test bucket exercise the crash/retry matrix in Marrow-design.md.

**Stretch measurements** — Record acknowledged samples/s, peak process RSS, recovery time, GET count and bytes read. Aim for 100k samples/s, under 512 MiB RSS and under one second p95 for the node 7 query over 30 runs. Report hardware, compiler revision, network placement and first-query latency separately. Correctness gates release. Speed does not.

See Marrow-design.md for implementation and Marrow-decisions.md for scope.
