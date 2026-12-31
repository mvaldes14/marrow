# Marrow v0.1 · MVP specification

**Release gate** — A fresh Marrow process must reproduce all 10 million acknowledged samples from a MinIO bucket alone. No local data directory, persistent volume or external catalog may survive the restart.

One Blood binary serves numeric gauge samples on loopback. One process owns a dedicated bucket prefix. Use synthetic data in a trusted lab. The API has no authentication.

## Run contract

```sh
marrow serve --listen 127.0.0.1:7400 --storage s3://telemetry/marrow-test --endpoint http://127.0.0.1:9000
```

Supply credentials through AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY. Pre-create the bucket. For signal-specific storage, use the signal name as prefix (for example, `metrics`), independent of ingest protocol; OTLP metrics use keys such as `metrics/blocks/...` and `metrics/commits/...`. The bucket name is not an object-key directory. The listener defaults to loopback; `0.0.0.0` is available for an isolated container network. The service remains available while recovering; GET /ready returns 503 until recovery succeeds. Transient storage errors during write/query invalidate readiness and trigger recovery retries. A detected corrupt or missing committed object returns 500 and keeps that process unready. An inaccessible bucket must never appear empty. Current implementation caps JSON bodies at 8 MiB and supports only the raw query operation; aggregates remain release-gate work.

## OTLP metrics ingest

POST `/v1/metrics` accepts OTLP/HTTP protobuf (`Content-Type: application/x-protobuf`) ExportMetricsServiceRequest. First supported subset is numeric gauge data points (`as_double` or `as_int`) with point timestamps and stringifiable resource/datapoint attributes. Timestamps convert from Unix nanoseconds to Marrow Unix milliseconds. Each metric’s points are durably committed through the same immutable batch/block path as JSON writes. Successful requests return an empty protobuf ExportMetricsServiceResponse with HTTP 200. OTLP gRPC, sums, histograms, exponential histograms, and nonnumeric points are unsupported.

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

POST /v1/query with application/json.

```json
{"metric":"cpu.utilization","labels":{"node":"eva01"},"start_ms":1000,"end_ms":3000,"op":"raw"}
```

**Current implementation limit:** only `op: "raw"` is available. Aggregate operations below remain part of the v0.1 target, not this minimal service slice.

Match metric exactly and AND all specified label equalities. Extra stored labels are allowed. An empty map matches every series for the metric. Include start and exclude end. Require start_ms < end_ms.

Return 200 with {"count":2,"value":0.5}. Operations min, max, sum, avg and count produce one scalar across all matches. For count, value equals count. Empty aggregates return count zero and null value except count, which returns zero. Reject nonfinite aggregate results with 422.

For op raw return {"samples":[...]} in write sample format, sorted by timestamp, then batch ID and original row position. Cap at 10,000 matches. Return 413 if exceeded and advise a narrower range. Never silently truncate.

Malformed input or unknown operations return 400, oversize requests 413, unsupported content types 415, busy server 429 and unavailable storage 503. Corruption returns 500. Errors use {"error":"code","message":"detail"}. Never return partial query results.

## Acceptance run

1. Start with a fresh prefix. Generate 200 batches numbered b = 0…199, each containing 50 consecutive seconds across 1,000 nodes numbered n = 0…999. Use metric test.gauge, label node as a decimal string, second t = 50b…50b+49, ts_ms = 1000t and value = 1000t + n. Use stable IDs and retain expected data in the test harness.
2. Confirm 10,000,000 samples and sum 49,999,995,000,000 across [0,10000000) ms. For node 7 over [50000,60000) expect 10 rows, min 50007, max 59007 and avg 54507.
3. Kill Marrow without shutdown. Start a new process with an empty working directory and the same remote prefix. Repeat step 2. Compare every raw row against the generator in 1,000 ten-second windows. Check boundaries, labels and values.
4. In a separate prefix exercise the crash and retry matrix in Marrow-design.md. Confirm invalid batches commit zero rows. Test empty queries, label order, duplicate timestamps and missing labels.

**Stretch measurements** — Record acknowledged samples/s, peak process RSS, recovery time, GET count and bytes read. Aim for 100k samples/s, under 512 MiB RSS and under one second p95 for the node 7 query over 30 runs. Report hardware, compiler revision, network placement and first-query latency separately. Correctness gates release. Speed does not.

See Marrow-design.md for implementation and Marrow-decisions.md for scope.
