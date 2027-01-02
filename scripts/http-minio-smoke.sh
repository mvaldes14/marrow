#!/usr/bin/env bash
set -euo pipefail

: "${AWS_ACCESS_KEY_ID:?set AWS_ACCESS_KEY_ID}"
: "${AWS_SECRET_ACCESS_KEY:?set AWS_SECRET_ACCESS_KEY}"
: "${MARROW_BUCKET:?set MARROW_BUCKET to pre-created bucket}"

endpoint=${MARROW_ENDPOINT:-http://127.0.0.1:9000}
port=${MARROW_HTTP_PORT:-17400}
repo_root=$(cd "$(dirname "$0")/.." && pwd)
binary=${MARROW_BIN:-$repo_root/.build/marrow}
blood_bin=${BLOOD_BIN:-blood}
work=$(mktemp -d)
server_pid=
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

"$binary" serve --listen "127.0.0.1:$port" --storage "s3://$MARROW_BUCKET" --endpoint "$endpoint" >"$work/server.log" 2>&1 &
server_pid=$!
ready=false
for _ in $(seq 1 60); do
  if ! kill -0 "$server_pid" 2>/dev/null; then break; fi
  status=$(curl -sS --max-time 1 -o "$work/ready.json" -w '%{http_code}' "http://127.0.0.1:$port/ready" 2>/dev/null || true)
  if [[ "$status" == "200" ]]; then
    ready=true
    break
  fi
  sleep 0.5
done
if [[ "$ready" != true ]]; then
  printf 'HTTP service did not become ready; response=%s\n' "$(cat "$work/ready.json" 2>/dev/null || true)" >&2
  cat "$work/server.log" >&2
  exit 1
fi

write="$repo_root/tests/fixtures/write-batch.json"
query="$repo_root/tests/fixtures/query-raw.json"
status=$(curl -sS -o "$work/write.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$write" "http://127.0.0.1:$port/v1/write")
[[ "$status" == 201 ]]
status=$(curl -sS -o "$work/replay.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$write" "http://127.0.0.1:$port/v1/write")
[[ "$status" == 200 ]]
status=$(curl -sS -o "$work/conflict.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$repo_root/tests/fixtures/write-conflict.json" "http://127.0.0.1:$port/v1/write")
[[ "$status" == 409 ]]
status=$(curl -sS -o "$work/query.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$query" "http://127.0.0.1:$port/v1/query")
[[ "$status" == 200 ]]
python3 -c 'import json,sys; rows=json.load(open(sys.argv[1]))["samples"]; assert [x["ts_ms"] for x in rows] == [1000,2000,3000], rows' "$work/query.json"
status=$(curl -sS -o "$work/sum.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$repo_root/tests/fixtures/query-sum.json" "http://127.0.0.1:$port/v1/query")
[[ "$status" == 200 ]]
python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r == {"count":3,"value":7.5}, r' "$work/sum.json"
status=$(curl -sS -o "$work/avg.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$repo_root/tests/fixtures/query-avg.json" "http://127.0.0.1:$port/v1/query")
[[ "$status" == 200 ]]
python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r == {"count":2,"value":2.5}, r' "$work/avg.json"
parallel_token="parallel-$(date +%s)-$$"
parallel_metric="$parallel_token.metric"
sed "s/batch-001/${parallel_token}-a/; s/demo.gauge/$parallel_metric/" "$write" >"$work/parallel-a.json"
sed "s/batch-001/${parallel_token}-b/; s/demo.gauge/$parallel_metric/" "$write" >"$work/parallel-b.json"
curl -sS -o "$work/parallel-a-response.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$work/parallel-a.json" "http://127.0.0.1:$port/v1/write" >"$work/parallel-a.status" &
parallel_a_pid=$!
curl -sS -o "$work/parallel-b-response.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$work/parallel-b.json" "http://127.0.0.1:$port/v1/write" >"$work/parallel-b.status" &
parallel_b_pid=$!
wait "$parallel_a_pid"
wait "$parallel_b_pid"
[[ "$(<"$work/parallel-a.status")" == 201 ]]
[[ "$(<"$work/parallel-b.status")" == 201 ]]
printf '{"metric":"%s","labels":{},"start_ms":0,"end_ms":5000,"op":"raw"}' "$parallel_metric" >"$work/parallel-query.json"
status=$(curl -sS -o "$work/parallel-query-response.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$work/parallel-query.json" "http://127.0.0.1:$port/v1/query")
[[ "$status" == 200 ]]
python3 -c 'import json,sys; rows=json.load(open(sys.argv[1]))["samples"]; assert len(rows) == 6, rows' "$work/parallel-query-response.json"
status=$(curl -sS -o "$work/unsupported.json" -w '%{http_code}' -H 'Content-Type: text/plain' --data-binary '{}' "http://127.0.0.1:$port/v1/write")
[[ "$status" == 415 ]]
status=$(curl -sS -o "$work/malformed.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary '{' "http://127.0.0.1:$port/v1/query")
[[ "$status" == 400 ]]
printf 'HTTP MinIO write/replay/conflict/readiness/query passed: bucket=%s signal-prefix=metrics\n' "$MARROW_BUCKET"
