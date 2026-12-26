#!/usr/bin/env bash
# HTTP workload runner. Drives a runtime adapter's servers with oha and summarizes oha's JSON with jq.
#   run.sh <runtime> [-n N]   alternate the adapter's variants for N rounds (default 3), print medians
#   run.sh <runtime> verify   20,000 requests per instrumented variant, require one server span each
# Instrumented servers export to a local OpenTelemetry Collector, which counts what arrives.
# Raw oha JSON, server and collector logs and span stats stay in results/http/<runtime>/<timestamp>-<mode>/.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
runtime=${1:-}
mode=bench
port=${PORT:-3000}
url=http://127.0.0.1:$port/
rounds= connections=100 warmup=5s duration=10s verify_requests=20000

die() { echo "error: $*" >&2; exit 1; }

shift $(($# > 0))
while (($#)); do
  case $1 in
    -n)
      [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die "-n needs a whole number of rounds, 1 or more"
      rounds=$2
      shift 2
      ;;
    *) mode=$1; shift ;;
  esac
done

adapter=$here/$runtime/run
if [[ -z $runtime || ! -x $adapter ]]; then
  die "usage: $0 <runtime> [bench|verify] [-n N]; runtimes: $(cd "$here" && ls -d */ | tr -d / | tr '\n' ' ')"
fi
[[ $mode == bench || $mode == verify ]] || die "unknown mode '$mode'; use bench or verify"
[[ $mode == bench || -z $rounds ]] || die "-n only applies to the benchmark, not verify"
rounds=${rounds:-3}
for tool in oha jq otelcol; do command -v "$tool" >/dev/null || die "$tool not found on PATH"; done

variants=$("$adapter" variants)
[[ $(head -n 1 <<<"$variants") == baseline ]] || die "$adapter variants must list baseline first"

# Give the server its own physical core when taskset exists (Linux): it runs on CPU 0, whose
# hyperthread sibling stays idle, and oha and the collector share the other cores.
server_pin=() other_pin=()
if command -v taskset >/dev/null; then
  others=$(lscpu -p=CPU,CORE | awk -F, '!/^#/ { if ($1 == 0) first = $2; if ($2 != first) print $1 }' | paste -sd, -)
  [[ -n $others ]] || die "need at least 2 physical cores"
  server_pin=(taskset -c 0) other_pin=(taskset -c "$others")
fi

out=$root/results/http/$runtime/$(date -u +%Y%m%dT%H%M%SZ)-$mode
mkdir -p "$out"
! command -v lscpu >/dev/null || lscpu >"$out/cpu.txt"

server_pid= collector_pid= delivered=
# Stop the server, which flushes its spans, then set $delivered to what the collector received.
stop_server() {
  if [[ -n $server_pid ]]; then
    kill -TERM "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=
  fi
  [[ -n $collector_pid ]] || return 0
  delivered=$(exec 3<>/dev/tcp/127.0.0.1/8888 && printf 'GET /metrics HTTP/1.0\r\n\r\n' >&3 &&
    awk '/^otelcol_receiver_accepted_spans/ { n += $NF } END { printf "%.0f", n }' <&3) || delivered=missing
  kill -TERM "$collector_pid" 2>/dev/null || true
  wait "$collector_pid" 2>/dev/null || true
  collector_pid=
}
trap stop_server EXIT
trap 'exit 130' INT TERM

# start_server <variant> <name>: start a fresh collector and server and wait until both are ready.
start_server() {
  local log=$out/$2.server.log collector_log=$out/$2.collector.log
  ${other_pin[@]+"${other_pin[@]}"} otelcol --config "$here/collector.yaml" >"$collector_log" 2>&1 &
  collector_pid=$!
  for ((i = 0; ; i++)); do
    grep -q 'Everything is ready' "$collector_log" && break
    if ((i == 200)) || ! kill -0 "$collector_pid" 2>/dev/null; then
      cat "$collector_log" >&2
      die "collector did not start (log: $collector_log)"
    fi
    sleep 0.05
  done
  BENCH_STATS=$out/$2.stats.json PORT=$port ${server_pin[@]+"${server_pin[@]}"} "$adapter" serve "$1" >"$log" 2>&1 &
  server_pid=$!
  for ((i = 0; i < 200; i++)); do
    grep -qx ready "$log" && return 0
    if ! kill -0 "$server_pid" 2>/dev/null; then
      server_pid=
      cat "$log" >&2
      die "$1 server exited before it was ready (log: $log)"
    fi
    sleep 0.05
  done
  die "$1 server was not ready after 10 s (log: $log)"
}

# load <name> <oha args...>: run oha against the server and keep its JSON report.
load() {
  local file=$out/$1.json
  shift
  ${other_pin[@]+"${other_pin[@]}"} oha -c "$connections" -w --no-tui --output-format json "$@" "$url" >"$file" ||
    die "oha failed (output: $file)"
}

# Per-run figures from one oha report. Errors are non-200 responses plus connection errors.
stats='{
  rps: .summary.requestsPerSec,
  p50: (.latencyPercentiles.p50 * 1000),
  p99: (.latencyPercentiles.p99 * 1000),
  ok: (.statusCodeDistribution["200"] // 0),
  sent: ([.statusCodeDistribution[], .errorDistribution[]] | add // 0)
} | .errors = .sent - .ok'
# fixed(d): a number as text with exactly d decimals.
fixed='def fixed(d): pow(10; d) as $p | (. * $p | round) as $n | ($n % $p | tostring) as $f
  | "\($n / $p | floor).\("0" * (d - ($f | length)) + $f)";'

if [[ $mode == verify ]]; then
  failed=0
  for variant in $(tail -n +2 <<<"$variants"); do
    start_server "$variant" "verify-$variant"
    load "verify-$variant" -n "$verify_requests"
    stop_server
    spans=$(jq '.serverSpans' "$out/verify-$variant.stats.json" 2>/dev/null) || spans=missing
    read -r ok errors < <(jq -r "$stats | \"\(.ok) \(.errors)\"" "$out/verify-$variant.json")
    echo "$variant: requests sent $verify_requests, 200 responses $ok, errors $errors, server spans recorded $spans, received by collector $delivered"
    [[ $spans != missing ]] && echo "sample span: $(jq -c '.sample' "$out/verify-$variant.stats.json")"
    if [[ $ok == "$verify_requests" && $errors == 0 && $spans == "$verify_requests" && $delivered == "$verify_requests" ]]; then
      echo "PASS: one server span per request, all received by the collector"
    else
      echo "FAIL"
      failed=1
    fi
  done
  echo "raw results: $out"
  exit "$failed"
fi

for ((round = 1; round <= rounds; round++)); do
  for variant in $variants; do
    start_server "$variant" "round$round-$variant"
    load "round$round-$variant.warmup" -z "$warmup" # discarded from the summary
    load "round$round-$variant" -z "$duration"
    stop_server
    run=$out/round$round-$variant
    # A traced run counts only if every request, warm-up included, ended a span and spans arrived.
    # The SDK drops spans when its export queue is full, so report the share that arrived.
    created=0
    if [[ $variant != baseline ]]; then
      created=$(jq '.serverSpans' "$run.stats.json") || created=missing
      requests=$(jq -s 'map([.statusCodeDistribution[]] | add) | add' "$run.warmup.json" "$run.json")
      [[ $created == "$requests" && $delivered =~ ^[1-9][0-9]*$ ]] && ((delivered <= created)) ||
        die "$variant: $requests requests, $created spans ended, $delivered received by the collector"
    fi
    echo "{\"created\": $created, \"delivered\": $delivered}" >"$run.spans.json"
    jq -r --arg label "run $round $variant" --slurpfile spans "$run.spans.json" "$fixed $stats"' |
      "\($label)  \(.rps | round) req/s  p50 \(.p50 | fixed(2)) ms  p99 \(.p99 | fixed(2)) ms  errors \(.errors)" +
      ($spans[0] | if .created > 0 then "  spans delivered \(.delivered / .created * 100 | fixed(1))%" else "" end)' \
      "$run.json"
  done
done

# Medians over the rounds per variant, then each variant's throughput reduction against baseline.
for variant in $variants; do
  for ((round = 1; round <= rounds; round++)); do
    jq -c --arg variant "$variant" --slurpfile spans "$out/round$round-$variant.spans.json" \
      "$stats"' | .variant = $variant | . + $spans[0]' "$out/round$round-$variant.json"
  done
done | jq -s 'def median: sort | (.[(length - 1) / 2 | floor] + .[length / 2 | floor]) / 2;
  group_by(.variant) | map({
    variant: .[0].variant,
    rps: (map(.rps) | median), p50: (map(.p50) | median), p99: (map(.p99) | median),
    errors: (map(.errors) | add),
    created: (map(.created) | add), delivered: (map(.delivered) | add)
  })' >"$out/summary.json"

jq -r --arg order "$variants" "$fixed"'
  ($order | split("\n")) as $names
  | (map({(.variant): .}) | add) as $by
  | "\n| variant | median req/s | median p50 (ms) | median p99 (ms) | errors (all runs) | spans delivered |",
    "|---|---:|---:|---:|---:|---:|",
    ($names[] | $by[.] | "| \(.variant) | \(.rps | round) | \(.p50 | fixed(2)) | \(.p99 | fixed(2)) | \(.errors) | \(if .created > 0 then "\(.delivered / .created * 100 | fixed(1))%" else "-" end) |"),
    "",
    ($names[1:][] | "throughput reduction, \(.): \((1 - $by[.].rps / $by.baseline.rps) * 100 | fixed(1))%")
' "$out/summary.json"
echo "raw results: $out"

total_errors=$(jq 'map(.errors) | add' "$out/summary.json")
[[ $total_errors == 0 ]] || die "$total_errors requests failed, so the runs are not comparable"
