#!/usr/bin/env bash
set -euo pipefail

run_id="marrow-smoke-$(date +%s)-$$"
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

# Requires the telemetry Compose profile and Silo to be running.
docker compose --profile telemetry run --rm telemetrygen logs \
  --otlp-http --otlp-insecure --otlp-endpoint marrow-otlp:7400 \
  --otlp-attributes "marrow_smoke=\"$run_id\"" --logs 10 --rate 0
docker compose --profile telemetry run --rm telemetrygen traces \
  --otlp-http --otlp-insecure --otlp-endpoint marrow-otlp:7400 \
  --otlp-attributes "marrow_smoke=\"$run_id\"" --traces 5 --rate 0

query() {
  docker compose --profile telemetry exec -T marrow-otlp marrow query \
    http://minio:9000 telemetry "$1" "/opt/marrow/tests/fixtures/query-$2-raw.json"
}
query logs logs > "$tmp_dir/logs-before.json"
query traces traces > "$tmp_dir/traces-before.json"

docker compose --profile telemetry restart marrow-otlp >/dev/null
for _ in $(seq 1 60); do
  if docker compose --profile telemetry exec -T marrow-otlp curl -fsS http://127.0.0.1:7400/ready >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
query logs logs > "$tmp_dir/logs-after.json"
query traces traces > "$tmp_dir/traces-after.json"

python3 - "$run_id" "$tmp_dir" <<'PY'
import json
from pathlib import Path
import sys

run_id, root = sys.argv[1:]
root = Path(root)
for signal, expected in (("logs", 10), ("traces", 10)):
    before = json.loads((root / f"{signal}-before.json").read_text())["records"]
    after = json.loads((root / f"{signal}-after.json").read_text())["records"]
    select = lambda rows: [row for row in rows if any(attrs.get("marrow_smoke") == run_id for attrs in (row.get("resource_attributes", {}), row.get("scope_attributes", {}), row.get("attributes", {})))]
    before, after = select(before), select(after)
    assert len(before) == expected, f"{signal}: expected {expected} records, got {len(before)}"
    assert before == after, f"{signal}: raw records changed after restart"
    print(f"{signal}: {len(after)} durable raw records verified after restart")
PY
