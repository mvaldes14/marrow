#!/usr/bin/env bash
set -euo pipefail

: "${AWS_ACCESS_KEY_ID:?set AWS_ACCESS_KEY_ID}"
: "${AWS_SECRET_ACCESS_KEY:?set AWS_SECRET_ACCESS_KEY}"
: "${MARROW_BUCKET:?set MARROW_BUCKET to pre-created bucket}"

endpoint=${MARROW_ENDPOINT:-http://127.0.0.1:9000}
prefix=${MARROW_PREFIX:-marrow-mvp-$(date +%s)-${RANDOM}}
repo_root=$(cd "$(dirname "$0")/.." && pwd)
binary=${MARROW_BIN:-$repo_root/.build/marrow}
blood_bin=${BLOOD_BIN:-blood}

if [[ ! -x "$binary" ]]; then
  mkdir -p "$(dirname "$binary")"
  "$blood_bin" build marrow.main -o "$binary"
fi

write_body="$repo_root/tests/fixtures/write-batch.json"
query_body="$repo_root/tests/fixtures/query-raw.json"
filter_body="$repo_root/tests/fixtures/query-filter.json"
conflict_body="$repo_root/tests/fixtures/write-conflict.json"
"$binary" write "$endpoint" "$MARROW_BUCKET" "$prefix" "$write_body"
"$binary" write "$endpoint" "$MARROW_BUCKET" "$prefix" "$write_body"
set +e
conflict_output=$("$binary" write "$endpoint" "$MARROW_BUCKET" "$prefix" "$conflict_body" 2>&1)
conflict_status=$?
set -e
if [[ $conflict_status -ne 1 || "$conflict_output" != "blood failure: marrow.engine.Conflict" ]]; then
  printf 'expected Conflict, got exit=%s output=%s\n' "$conflict_status" "$conflict_output" >&2
  exit 1
fi
ready=$("$binary" ready "$endpoint" "$MARROW_BUCKET" "$prefix")
python3 -c 'import json,sys; result=json.loads(sys.argv[1]); assert result == {"ready":True,"commit_count":1}, result' "$ready"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
result=$(cd "$work" && "$binary" query "$endpoint" "$MARROW_BUCKET" "$prefix" "$query_body")
python3 -c 'import json,sys; rows=json.loads(sys.argv[1])["samples"]; assert [x["ts_ms"] for x in rows] == [1000,2000,3000], rows; assert [x["value"] for x in rows] == [1.5,2.5,3.5], rows' "$result"
filtered=$(cd "$work" && "$binary" query "$endpoint" "$MARROW_BUCKET" "$prefix" "$filter_body")
python3 -c 'import json,sys; rows=json.loads(sys.argv[1])["samples"]; assert [x["ts_ms"] for x in rows] == [1000], rows; assert rows[0]["labels"] == {"node":"a"}, rows' "$filtered"
printf 'MinIO write/replay/conflict/recovery/readiness/query passed: %s\n' "$prefix"
