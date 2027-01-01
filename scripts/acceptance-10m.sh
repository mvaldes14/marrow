#!/usr/bin/env bash
set -euo pipefail

: "${AWS_ACCESS_KEY_ID:?set AWS_ACCESS_KEY_ID}"
: "${AWS_SECRET_ACCESS_KEY:?set AWS_SECRET_ACCESS_KEY}"
: "${MARROW_BUCKET:?set MARROW_BUCKET to an empty or test-only S3 bucket}"

endpoint=${MARROW_ENDPOINT:-http://127.0.0.1:9000}
port=${MARROW_HTTP_PORT:-17401}
repo_root=$(cd "$(dirname "$0")/.." && pwd)
binary=${MARROW_BIN:-$repo_root/.build/marrow}
blood_bin=${BLOOD_BIN:-blood}
work=$(mktemp -d)
server_pid=
run_id="$(date +%s)-${RANDOM}"
metric="acceptance.gauge.$run_id"
base_url="http://127.0.0.1:$port"

cleanup() {
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

if [[ ! -x "$binary" ]]; then
  mkdir -p "$(dirname "$binary")"
  "$blood_bin" build marrow.main -o "$binary"
fi
binary=$(realpath "$binary")

start_server() {
  local cwd=$1
  (
    cd "$cwd"
    "$binary" serve --listen "127.0.0.1:$port" --storage "s3://$MARROW_BUCKET" --endpoint "$endpoint"
  ) >"$work/server-$2.log" 2>&1 &
  server_pid=$!
  for _ in $(seq 1 120); do
    if ! kill -0 "$server_pid" 2>/dev/null; then break; fi
    local status
    status=$(curl -sS --max-time 1 -o "$work/ready.json" -w '%{http_code}' "$base_url/ready" 2>/dev/null || true)
    if [[ "$status" == 200 ]]; then return 0; fi
    sleep 0.5
  done
  printf 'Marrow did not become ready after start %s\n' "$2" >&2
  cat "$work/server-$2.log" >&2
  return 1
}

mkdir -p "$work/initial-cwd"
start_server "$work/initial-cwd" before-ingest

python3 - "$base_url" "$metric" <<'PY'
import json
import sys
import urllib.request

url, metric = sys.argv[1:]
for batch_index in range(200):
    samples = []
    first_second = batch_index * 50
    for second in range(first_second, first_second + 50):
        ts_ms = second * 1000
        for node in range(1000):
            samples.append({
                "ts_ms": ts_ms,
                "labels": {"node": str(node)},
                "value": 1000 * second + node,
            })
    batch = {
        "batch_id": f"accept-{metric.rsplit('.', 1)[-1]}-{batch_index:03d}",
        "metric": metric,
        "samples": samples,
    }
    body = json.dumps(batch, separators=(",", ":")).encode()
    request = urllib.request.Request(
        url + "/v1/write", data=body,
        headers={"Content-Type": "application/json"}, method="POST",
    )
    with urllib.request.urlopen(request, timeout=180) as response:
        result = json.load(response)
        assert result["count"] == 50_000, (batch_index, result)
        assert response.status == 201, (batch_index, response.status)
    if (batch_index + 1) % 20 == 0:
        print(f"ingested {batch_index + 1}/200 batches", flush=True)
PY

query() {
  local file=$1 output=$2
  curl -fsS -H 'Content-Type: application/json' --data-binary "@$file" "$base_url/v1/query" >"$output"
}

make_query() {
  python3 - "$metric" "$1" "$2" "$3" "$4" <<'PY'
import json
import sys
metric, op, start, end, node = sys.argv[1:]
query = {"metric": metric, "labels": {}, "start_ms": int(start), "end_ms": int(end), "op": op}
if node != "-":
    query["labels"] = {"node": node}
print(json.dumps(query, separators=(",", ":")))
PY
}

check_aggregates() {
  local phase=$1
  make_query sum 0 10000000 - >"$work/sum-query.json"
  query "$work/sum-query.json" "$work/sum-$phase.json"
  python3 - "$work/sum-$phase.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
assert result == {"count": 10_000_000, "value": 49_999_995_000_000.0}, result
PY
  make_query count 0 10000000 - >"$work/count-query.json"
  query "$work/count-query.json" "$work/count-$phase.json"
  python3 - "$work/count-$phase.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
assert result == {"count": 10_000_000, "value": 10_000_000.0}, result
PY
  for op in min max avg; do
    make_query "$op" 50000 60000 7 >"$work/$op-query.json"
    query "$work/$op-query.json" "$work/$op-$phase.json"
  done
  python3 - "$work/min-$phase.json" "$work/max-$phase.json" "$work/avg-$phase.json" <<'PY'
import json, sys
minimum, maximum, average = [json.load(open(path)) for path in sys.argv[1:]]
assert minimum == {"count": 10, "value": 50007.0}, minimum
assert maximum == {"count": 10, "value": 59007.0}, maximum
assert average == {"count": 10, "value": 54507.0}, average
PY
}

check_aggregates before-restart
kill -9 "$server_pid"
wait "$server_pid" 2>/dev/null || true
server_pid=
mkdir -p "$work/empty-restart-cwd"
start_server "$work/empty-restart-cwd" after-restart
check_aggregates after-restart

python3 - "$base_url" "$metric" <<'PY'
import json
import sys
import urllib.request

url, metric = sys.argv[1:]
for start_second in range(0, 10_000, 10):
    query = {
        "metric": metric,
        "labels": {},
        "start_ms": start_second * 1000,
        "end_ms": (start_second + 10) * 1000,
        "op": "raw",
    }
    body = json.dumps(query, separators=(",", ":")).encode()
    request = urllib.request.Request(
        url + "/v1/query", data=body,
        headers={"Content-Type": "application/json"}, method="POST",
    )
    with urllib.request.urlopen(request, timeout=120) as response:
        rows = json.load(response)["samples"]
    expected = [
        {"ts_ms": second * 1000, "labels": {"node": str(node)}, "value": 1000 * second + node}
        for second in range(start_second, start_second + 10)
        for node in range(1000)
    ]
    assert rows == expected, f"raw rows mismatch at seconds [{start_second},{start_second + 10})"
    if (start_second + 10) % 500 == 0:
        print(f"verified raw {start_second + 10}/10000 seconds", flush=True)
PY

printf '10M acceptance passed: metric=%s, bucket=%s, restart recovery and raw verification succeeded\n' "$metric" "$MARROW_BUCKET"
