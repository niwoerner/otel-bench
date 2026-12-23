#!/usr/bin/env bash
# HTTP workload runner. Drives a runtime adapter's servers with oha and summarizes oha's JSON with jq.
#   run.sh <runtime> [-n N]   alternate the adapter's variants for N rounds (default 3), print medians
#   run.sh <runtime> verify   20,000 requests per instrumented variant, require one server span each
# Raw oha JSON, server logs and span stats stay in results/http/<runtime>/<timestamp>-<mode>/.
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
for tool in oha jq; do command -v "$tool" >/dev/null || die "$tool not found on PATH"; done

variants=$("$adapter" variants)
[[ $(head -n 1 <<<"$variants") == baseline ]] || die "$adapter variants must list baseline first"

# Keep the server and the load generator off each other's cores when taskset exists (Linux).
server_pin=() oha_pin=()
if command -v taskset >/dev/null; then server_pin=(taskset -c 0) oha_pin=(taskset -c 1-3); fi

out=$root/results/http/$runtime/$(date -u +%Y%m%dT%H%M%SZ)-$mode
mkdir -p "$out"

server_pid=
stop_server() {
  [[ -n $server_pid ]] || return 0
  kill -TERM "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=
}
trap stop_server EXIT
trap 'exit 130' INT TERM

# start_server <variant> <name>: start a fresh server and wait for its "ready" line.
start_server() {
  local log=$out/$2.server.log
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
  ${oha_pin[@]+"${oha_pin[@]}"} oha -c "$connections" -w --no-tui --output-format json "$@" "$url" >"$file" ||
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
    echo "$variant: requests sent $verify_requests, 200 responses $ok, errors $errors, server spans recorded $spans"
    [[ $spans != missing ]] && echo "sample span: $(jq -c '.sample' "$out/verify-$variant.stats.json")"
    if [[ $ok == "$verify_requests" && $errors == 0 && $spans == "$verify_requests" ]]; then
      echo "PASS: one server span per request"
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
    jq -r --arg label "run $round $variant" "$fixed $stats"' |
      "\($label)  \(.rps | round) req/s  p50 \(.p50 | fixed(2)) ms  p99 \(.p99 | fixed(2)) ms  errors \(.errors)"' \
      "$out/round$round-$variant.json"
  done
done

# Medians over the rounds per variant, then each variant's throughput reduction against baseline.
for variant in $variants; do
  for ((round = 1; round <= rounds; round++)); do
    jq -c --arg variant "$variant" "$stats"' | .variant = $variant' "$out/round$round-$variant.json"
  done
done | jq -s 'def median: sort | (.[(length - 1) / 2 | floor] + .[length / 2 | floor]) / 2;
  group_by(.variant) | map({
    variant: .[0].variant,
    rps: (map(.rps) | median), p50: (map(.p50) | median), p99: (map(.p99) | median),
    errors: (map(.errors) | add)
  })' >"$out/summary.json"

jq -r --arg order "$variants" "$fixed"'
  ($order | split("\n")) as $names
  | (map({(.variant): .}) | add) as $by
  | "\n| variant | median req/s | median p50 (ms) | median p99 (ms) | errors (all runs) |",
    "|---|---:|---:|---:|---:|",
    ($names[] | $by[.] | "| \(.variant) | \(.rps | round) | \(.p50 | fixed(2)) | \(.p99 | fixed(2)) | \(.errors) |"),
    "",
    ($names[1:][] | "throughput reduction, \(.): \((1 - $by[.].rps / $by.baseline.rps) * 100 | fixed(1))%")
' "$out/summary.json"
echo "raw results: $out"

total_errors=$(jq 'map(.errors) | add' "$out/summary.json")
[[ $total_errors == 0 ]] || die "$total_errors requests failed, so the runs are not comparable"
