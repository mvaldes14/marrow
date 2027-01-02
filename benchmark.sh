#!/usr/bin/env bash
set -Eeuo pipefail

# End-to-end ingest benchmark. Usage: ./benchmark.sh [points-per-run] [measured-runs] [batch-size]
# Defaults: 10k points, 1 measured run per target, 10k points per request.

COUNT=${1:-10000}
RUNS=${2:-1}
BATCH_SIZE=${3:-10000}
VM_IMAGE=${VM_IMAGE:-victoriametrics/victoria-metrics:v1.110.0}
TELEMETRYGEN_IMAGE=${TELEMETRYGEN_IMAGE:-ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:v0.149.0}
AWS_ACCESS_KEY_ID=${AWS_ACCESS_KEY_ID:-marrow-test}
AWS_SECRET_ACCESS_KEY=${AWS_SECRET_ACCESS_KEY:-marrow-test-secret}
AWS_REGION=${AWS_REGION:-us-east-1}

[[ $COUNT =~ ^[1-9][0-9]*$ ]] || { echo 'point count must be positive integer' >&2; exit 2; }
[[ $RUNS =~ ^[1-9][0-9]*$ ]] || { echo 'run count must be positive integer' >&2; exit 2; }
[[ $BATCH_SIZE =~ ^[1-9][0-9]*$ ]] || { echo 'batch size must be positive integer' >&2; exit 2; }
(( BATCH_SIZE <= 50000 )) || { echo 'batch size must not exceed 50000' >&2; exit 2; }
for cmd in docker curl awk date tee jq grep seq du; do
  command -v "$cmd" >/dev/null || { echo "missing required command: $cmd" >&2; exit 2; }
done
docker compose version >/dev/null

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$ROOT"
RUN_ID=$(date +%Y%m%d-%H%M%S)
ARTIFACT_DIR="$ROOT/.benchmark/$RUN_ID"
PROJECT=${COMPOSE_PROJECT_NAME:-$(basename "$ROOT")}
NETWORK=${MARROW_DOCKER_NETWORK:-${PROJECT}_default}
MARROW_IMAGE=${MARROW_IMAGE:-${PROJECT}-marrow-otlp:latest}
mkdir -p "$ARTIFACT_DIR"
CSV="$ARTIFACT_DIR/results.csv"
TABLE="$ARTIFACT_DIR/results.md"
{
  printf 'run_id=%s\npoints_per_run=%s\nmeasured_runs_per_target=%s\nbatch_size=%s\nnetwork=%s\nmarrow_image=%s\nvm_image=%s\ntelemetrygen_image=%s\n' \
    "$RUN_ID" "$COUNT" "$RUNS" "$BATCH_SIZE" "$NETWORK" "$MARROW_IMAGE" "$VM_IMAGE" "$TELEMETRYGEN_IMAGE"
  printf 'docker_server_version=%s\n' "$(docker info --format '{{.ServerVersion}}' 2>/dev/null || true)"
  printf 'git_commit=%s\n' "$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || printf unknown)"
} > "$ARTIFACT_DIR/run-info.txt"

printf 'target,run,kind,requested_points,elapsed_seconds,points_per_second,mean_cpu_percent,peak_cpu_percent,peak_rss_bytes,vm_storage_bytes,silo_storage_bytes,otlp_requests,decoded_metric_batches,decoded_samples,created_writes,replayed_writes,rejected_429_count,rejected_429_source,stored_rows,s3_preflight_avg_ms,s3_block_get_avg_ms,s3_block_put_avg_ms,s3_commit_get_avg_ms,s3_commit_put_avg_ms,timing_report,silo_storage_report,vm_export_report,log_file\n' > "$CSV"
printf '# Marrow ingest benchmark %s\n\n| Target | Run | Kind | Points | Seconds | Points/sec | Mean CPU %% | Peak CPU %% | Peak RSS bytes | VM storage bytes | Silo storage bytes | OTLP requests | Metric batches | Samples | Created writes | Replayed writes | 429s | 429 source | Stored rows | Preflight ms | Block GET ms | Block PUT ms | Commit GET ms | Commit PUT ms | Timing report | Silo report |\n|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---|---|\n' "$RUN_ID" > "$TABLE"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

log "Artifacts: $ARTIFACT_DIR"
log "Plan: $COUNT points/run, $BATCH_SIZE points/request, 1 warm-up + $RUNS measured runs/target"
log "Estimated requests: $(( (RUNS + 1) * 2 * ((COUNT + BATCH_SIZE - 1) / BATCH_SIZE) )) across both targets"
log 'Starting Silo and building Marrow image'
docker compose up -d minio
docker compose --profile telemetry build marrow-otlp
docker network inspect "$NETWORK" >/dev/null || fail "Docker network missing: $NETWORK"
docker compose exec -T minio mcli alias set local http://127.0.0.1:9000 "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" >/dev/null

cgroup_stats_path() {
  local container=$1 pid relative
  pid=$(docker inspect --format '{{.State.Pid}}' "$container")
  relative=$(awk -F: '$1 == "0" { print $3 }' "/proc/$pid/cgroup")
  [[ -n $relative && -r "/sys/fs/cgroup$relative/cpu.stat" && -r "/sys/fs/cgroup$relative/memory.current" ]] || return 1
  printf '/sys/fs/cgroup%s' "$relative"
}

sample_stats() {
  local cgroup=$1 destination=$2
  (
    while [[ -r "$cgroup/cpu.stat" && -r "$cgroup/memory.current" ]]; do
      printf '%s,%s,%s\n' "$(date +%s%N)" "$(awk '$1 == "usage_usec" { print $2 }' "$cgroup/cpu.stat")" "$(<"$cgroup/memory.current")" >> "$destination"
      sleep 0.05
    done
  ) &
  STATS_PID=$!
}

stop_stats() {
  local pid=$1
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

summarize_stats() {
  local file=$1
  awk -F, '
    NR == 1 { previous_ns=$1; previous_cpu=$2; if ($3>peakrss) peakrss=$3; next }
    {
      delta_ns=$1-previous_ns
      delta_cpu=$2-previous_cpu
      if (delta_ns>0 && delta_cpu>=0) {
        cpu=delta_cpu*100000/delta_ns
        total_cpu+=delta_cpu
        total_ns+=delta_ns
        if (cpu>peak) peak=cpu
      }
      if ($3>peakrss) peakrss=$3
      previous_ns=$1
      previous_cpu=$2
    }
    END { if (total_ns) printf "%.2f,%.2f,%.0f", total_cpu*100000/total_ns, peak, peakrss; else printf ",,%.0f", peakrss }
  ' "$file"
}

run_one() {
  local target=$1 run=$2 kind=$3
  local suffix="$target-$kind-$run"
  local bucket="bench-$RUN_ID-$suffix"
  local container="bench-$RUN_ID-$suffix"
  local vm_dir="$ARTIFACT_DIR/vm-$suffix"
  local endpoint path image stats_file generator_log target_log
  local start end elapsed_ns elapsed cpu_summary mean_cpu peak_cpu peak_rss vm_bytes='' cgroup_dir
  local -a launch

  if [[ $target == marrow ]]; then
    endpoint="$container:7400"
    path=/v1/metrics
    image=$MARROW_IMAGE
    docker compose exec -T minio mcli mb "local/$bucket" >/dev/null
    launch=(docker run -d --name "$container" --network "$NETWORK"
      -e "AWS_ACCESS_KEY_ID=$AWS_ACCESS_KEY_ID"
      -e "AWS_SECRET_ACCESS_KEY=$AWS_SECRET_ACCESS_KEY"
      -e "AWS_REGION=$AWS_REGION" "$image"
      serve --listen 0.0.0.0:7400 --storage "s3://$bucket" --endpoint http://minio:9000)
    target_log="$ARTIFACT_DIR/$suffix-server.log"
  else
    endpoint="$container:8428"
    path=/opentelemetry/v1/metrics
    image=$VM_IMAGE
    mkdir -p "$vm_dir"
    launch=(docker run -d --name "$container" --network "$NETWORK"
      -v "$vm_dir:/victoria-metrics-data" "$image"
      -storageDataPath=/victoria-metrics-data)
    target_log="$ARTIFACT_DIR/$suffix-server.log"
  fi

  log "$target $kind run $run/$RUNS: starting isolated target"
  "${launch[@]}" >/dev/null
  docker logs -f "$container" >"$target_log" 2>&1 &
  local log_pid=$!
  local ready=0
  if [[ $target == marrow ]]; then
    for _ in $(seq 1 90); do
      if docker exec "$container" curl -fsS http://127.0.0.1:7400/ready >/dev/null 2>&1; then ready=1; break; fi
      sleep 1
    done
  else
    if docker run --rm --network "$NETWORK" curlimages/curl:8.12.1 -fsS \
        --retry 89 --retry-delay 1 --retry-connrefused --max-time 90 \
        "http://$container:8428/-/healthy" >/dev/null 2>&1; then ready=1; fi
  fi
  [[ $ready == 1 ]] || { docker logs "$container" >&2 || true; fail "$target failed readiness check"; }

  stats_file="$ARTIFACT_DIR/$suffix-stats.csv"
  generator_log="$ARTIFACT_DIR/$suffix-telemetrygen.log"
  cgroup_dir=$(cgroup_stats_path "$container") || fail "cannot read cgroup CPU/RSS for $container"
  sample_stats "$cgroup_dir" "$stats_file"
  start=$(date +%s%N)
  log "$target $kind run $run/$RUNS: sending $COUNT points"
  if ! docker run --rm --network "$NETWORK" "$TELEMETRYGEN_IMAGE" \
      metrics --otlp-http --otlp-insecure --otlp-endpoint "$endpoint" \
      --otlp-http-url-path "$path" --metrics "$COUNT" --batch-size "$BATCH_SIZE" --workers 1 --rate 0 \
      2>&1 | tee "$generator_log"; then
    stop_stats "$STATS_PID"
    docker logs "$container" > "$target_log" 2>&1 || true
    docker rm -f "$container" >/dev/null 2>&1 || true
    fail "$target telemetrygen failed; see $generator_log"
  fi
  if grep -Eq 'ERROR|failed to export batch|exporter error' "$generator_log"; then
    stop_stats "$STATS_PID"
    docker logs "$container" > "$target_log" 2>&1 || true
    docker rm -f "$container" >/dev/null 2>&1 || true
    fail "$target telemetrygen reported export errors; run rejected; see $generator_log"
  fi
  end=$(date +%s%N)
  stop_stats "$STATS_PID"
  elapsed_ns=$((end - start))
  elapsed=$(awk -v ns="$elapsed_ns" 'BEGIN { printf "%.3f", ns/1000000000 }')
  cpu_summary=$(summarize_stats "$stats_file")
  IFS=, read -r mean_cpu peak_cpu peak_rss <<< "$cpu_summary"
  local pps
  pps=$(awk -v n="$COUNT" -v ns="$elapsed_ns" 'BEGIN { printf "%.1f", n/(ns/1000000000) }')
  local silo_report='' silo_bytes='' timing_report='' vm_export_report=''
  local preflight_ms='' block_get_ms='' block_put_ms='' commit_get_ms='' commit_put_ms='' metric_requests='' metric_batches='' metric_samples='' created_writes='' replayed_writes='' rejected_429_count='' rejected_429_source='' stored_rows=''
  if [[ $target == victoria ]]; then
    vm_export_report="$ARTIFACT_DIR/$suffix-vm-export.jsonl"
    for _ in $(seq 1 15); do
      docker run --rm --network "$NETWORK" curlimages/curl:8.12.1 -fsS -G "http://$container:8428/api/v1/export" \
        --data-urlencode 'match[]={__name__="gen"}' --data-urlencode 'start=0' --data-urlencode "end=$(($(date +%s) + 60))" > "$vm_export_report"
      stored_rows=$(jq -s '[.[].values[]?] | length' "$vm_export_report")
      [[ $stored_rows == "$COUNT" ]] && break
      sleep 1
    done
    vm_bytes=$(du -sb "$vm_dir" | awk '{print $1}')
    rejected_429_count=$(grep -Eic '429|Too Many Requests' "$generator_log" || true)
    rejected_429_source=telemetrygen-log
  else
    silo_report="$ARTIFACT_DIR/$suffix-storage.json"
    timing_report="$ARTIFACT_DIR/$suffix-write-timing.json"
    docker compose exec -T minio mcli du --json "local/$bucket" > "$silo_report" 2>&1 || true
    docker exec "$container" curl -fsS http://127.0.0.1:7400/debug/timing > "$timing_report"
    silo_bytes=$(jq -r '.size // empty' "$silo_report" 2>/dev/null || true)
    preflight_ms=$(jq -r 'if .write_count > 0 then (.preflight_get_ns / .write_count / 1000000) else empty end' "$timing_report")
    block_get_ms=$(jq -r 'if .write_count > 0 then (.block_get_ns / .write_count / 1000000) else empty end' "$timing_report")
    commit_get_ms=$(jq -r 'if .write_count > 0 then (.commit_get_ns / .write_count / 1000000) else empty end' "$timing_report")
    block_put_ms=$(jq -r 'if .write_count > 0 then (.block_put_ns / .write_count / 1000000) else empty end' "$timing_report")
    commit_put_ms=$(jq -r 'if .write_count > 0 then (.commit_put_ns / .write_count / 1000000) else empty end' "$timing_report")
    metric_requests=$(jq -r '.metric_request_count' "$timing_report")
    metric_batches=$(jq -r '.metric_batch_count' "$timing_report")
    metric_samples=$(jq -r '.metric_sample_count' "$timing_report")
    created_writes=$(jq -r '.created_writes' "$timing_report")
    replayed_writes=$(jq -r '.replayed_writes' "$timing_report")
    rejected_429_count=$(jq -r '.rejected_429_count' "$timing_report")
    rejected_429_source=server-counter
    stored_rows=$(jq -r '.stored_sample_count' "$timing_report")
  fi
  [[ $stored_rows == "$COUNT" ]] || fail "$target stored $stored_rows rows; expected $COUNT; run rejected"
  log "$target stored rows: $stored_rows/$COUNT; HTTP 429s: ${rejected_429_count:-not-exposed}"

  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$target" "$run" "$kind" "$COUNT" "$elapsed" "$pps" "${mean_cpu:-}" "${peak_cpu:-}" "${peak_rss:-}" "$vm_bytes" "$silo_bytes" "$metric_requests" "$metric_batches" "$metric_samples" "$created_writes" "$replayed_writes" "$rejected_429_count" "$rejected_429_source" "$stored_rows" "$preflight_ms" "$block_get_ms" "$block_put_ms" "$commit_get_ms" "$commit_put_ms" "$timing_report" "$silo_report" "$vm_export_report" "$generator_log" >> "$CSV"
  printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' \
    "$target" "$run" "$kind" "$COUNT" "$elapsed" "$pps" "${mean_cpu:-—}" "${peak_cpu:-—}" "${peak_rss:-—}" "${vm_bytes:-—}" "${silo_bytes:-—}" "${metric_requests:-—}" "${metric_batches:-—}" "${metric_samples:-—}" "${created_writes:-—}" "${replayed_writes:-—}" "${rejected_429_count:-—}" "${rejected_429_source:-—}" "${stored_rows:-—}" "${preflight_ms:-—}" "${block_get_ms:-—}" "${block_put_ms:-—}" "${commit_get_ms:-—}" "${commit_put_ms:-—}" "${timing_report:-—}" "${silo_report:-—}" >> "$TABLE"

  kill "$log_pid" 2>/dev/null || true
  wait "$log_pid" 2>/dev/null || true
  docker logs "$container" > "$target_log" 2>&1 || true
  docker rm -f "$container" >/dev/null
  log "$target $kind run $run/$RUNS done: ${pps} points/s, ${elapsed}s"
}

# Warm each target once, then alternate measured runs. Every run uses fresh storage.
run_one marrow 0 warmup
run_one victoria 0 warmup
for run in $(seq 1 "$RUNS"); do
  run_one marrow "$run" measured
  run_one victoria "$run" measured
done

# Write measured-run summaries separately from warm-up rows.
SUMMARY_CSV="$ARTIFACT_DIR/summary.csv"
printf 'target,measured_runs,median_points_per_second,min_points_per_second,max_points_per_second,mean_points_per_second\n' > "$SUMMARY_CSV"
printf '\n## Measured-run summary\n\n| Target | Runs | Median points/sec | Min | Max | Mean |\n|---|---:|---:|---:|---:|---:|\n' >> "$TABLE"
for target in marrow victoria; do
  summary=$(awk -F, -v target="$target" '
    NR>1 && $1==target && $3=="measured" { value[++n]=$6; sum+=$6; if (n==1 || $6<min) min=$6; if (n==1 || $6>max) max=$6 }
    END {
      for (i=2; i<=n; i++) { v=value[i]; j=i-1; while (j>0 && value[j]>v) { value[j+1]=value[j]; j-- } value[j+1]=v }
      if (n%2) median=value[(n+1)/2]; else median=(value[n/2]+value[n/2+1])/2
      if (n) printf "%d,%.1f,%.1f,%.1f,%.1f", n, median, min, max, sum/n
    }
  ' "$CSV")
  [[ -n $summary ]] || fail "no measured result rows for $target"
  IFS=, read -r n median min max mean <<< "$summary"
  printf '%s,%s\n' "$target" "$summary" >> "$SUMMARY_CSV"
  printf '| %s | %s | %.1f | %.1f | %.1f | %.1f |\n' "$target" "$n" "$median" "$min" "$max" "$mean" >> "$TABLE"
done

log "CSV: $CSV"
log "Summary CSV: $SUMMARY_CSV"
log "Markdown table: $TABLE"
log "Raw logs, stats, VM data, and Silo storage reports: $ARTIFACT_DIR"
