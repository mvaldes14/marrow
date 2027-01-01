# Marrow v0.1 · Decision record

These decisions define the weekend prototype. Revisit them against measured results from Marrow-spec.md. The implementation contract is in Marrow-design.md.

## 01 · Bucket-only durability

A committed batch must survive losing the machine. Publish remote data and metadata before acknowledging a write. This eliminates a persistent WAL, disk cache and migration between storage tiers. A storage outage stops ingestion. Clients retain unacknowledged batches for retry.

Revisit buffering if measured commit latency makes clients fall behind. Any earlier acknowledgment requires an explicit durability contract.

## 02 · One writer and one active request

A single process owns the prefix. Serialize reads and writes to keep visibility and recovery easy to test. A long query can block ingestion. Track 429 responses before introducing concurrency. Multiple replicas sharing the prefix are unsupported.

## 03 · One immutable block and one commit per batch

A small commit record lets startup discover data without downloading every block. Conditional creation makes a lost response recoverable. Client IDs identify retries, and identical request bytes define replay. Two serial uploads add latency and tiny batches create many objects. Batch at the client for v0.1.

Unpublished blocks can remain after crashes. Leave them alone during the experiment. Use a dedicated disposable prefix. Automated deletion, compaction and retention need a separate safe reclamation design.

## 04 · Three OTLP signals, bounded scope

Support OTLP/HTTP protobuf for numeric gauge points, log records, and spans. Keep signal-specific versioned blocks (`MRW1`, `MRL1`, `MRT1`) and share commit/recovery mechanics. Preserve complete log-record/span and resource/scope protobuf payloads for raw readback. Metrics support raw and scalar aggregates; logs/traces support bounded time/attribute-filtered raw reads. Defer OTLP/gRPC, metric sums/histograms, cross-signal correlation, advanced search, and broad S3/TLS claims.

## 05 · Measure full-block reads first

Use an in-memory catalog and full candidate GETs. This keeps the first decoder small and reveals how much data a selective query wastes. If bytes fetched dominate latency, evaluate row groups, range reads and label indexes. If startup dominates, evaluate metadata snapshots. Defer compression and caching until a baseline exists.

## 06 · Keep the experiment reproducible

Use Blood for the engine and MinIO as the first integration target. A memory store supports fault injection only. A filesystem backend is deferred because it cannot prove bucket-only recovery. Do not claim general S3 interoperability until tested separately.

Keep SQL, PromQL, dashboards, distributed execution, replication, multi-tenancy, public network access and production deployment outside this milestone. The first demo is a clean restart with exact data verification.

## 07 · Recover metadata per CLI invocation

Each CLI command lists every commit page and validates metadata before proceeding. Query uses the recovered flat catalog in memory for candidate selection; `ready` reports only after full recovery succeeds. The long-lived service recovers once at startup, maintains in-memory per-signal catalogs, and gates readiness on recovery. This proves fresh-process discovery without local durable state. Flat catalogs are not a scale strategy; indexed metadata remains deferred.
