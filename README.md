# Marrow

Marrow v0.1 is a single-process numeric gauge store backed only by an S3-compatible bucket. See the project specification and design notes in `docs/`.

## Status

Minimal first-gate prototype, pinned to Blood 0.0.27. It implements SigV4 request signing and a CLI probe for conditional PUT, conflict, GET, and paginated LIST against MinIO. Probe leaves three small objects under the supplied prefix. It is not the Marrow HTTP telemetry service; MRW1 decode, commit/recovery, query API, and the 10M restart acceptance run are out of scope for this first gate.

Remote behavior is not yet verified here: no MinIO server is running in the current environment. The probe's tests use Blood's HTTP stub. Do not treat this as bucket-durability evidence until it passes against MinIO.

## Planned layout

- `src/api` — bounded HTTP/JSON boundary
- `src/engine` — serialized operations, readiness, retry reconciliation
- `src/codec` — deterministic MRW1 block codec
- `src/store` — object-store interface and implementations
- `src/catalog` — rebuildable in-memory index
- `src/query` — pruning, filtering, aggregation
- `tests/unit` — codec and catalog tests
- `tests/integration` — MinIO durability and recovery tests

## Contract

Current command is a store probe, not `serve`:

```sh
AWS_ACCESS_KEY_ID=marrow-test AWS_SECRET_ACCESS_KEY=marrow-test-secret \\
  ./marrow probe http://127.0.0.1:9000 telemetry marrow-probe-$(date +%s)
```

Start local MinIO with a disposable data directory and pre-create bucket `telemetry`:

```sh
MINIO_ROOT_USER=marrow-test MINIO_ROOT_PASSWORD=marrow-test-secret minio server /tmp/marrow-minio
mc alias set local http://127.0.0.1:9000 marrow-test marrow-test-secret
mc mb local/telemetry
blood build marrow.main -o ./marrow
AWS_ACCESS_KEY_ID=marrow-test AWS_SECRET_ACCESS_KEY=marrow-test-secret \\
  ./marrow probe http://127.0.0.1:9000 telemetry marrow-probe-$(date +%s)
```

Use a fresh prefix per run; probe objects remain in bucket. Probe is HTTP-only; TLS and general S3 interoperability are not implemented or validated.

## Development

Blood compiler pin lives in `package.blood`; dependencies are pinned in `package.lock`.

```sh
blood check
blood test
blood lint
blood build marrow.main -o ./marrow
```
