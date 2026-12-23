# otel-bench

How much does OpenTelemetry tracing cost a server? Each benchmark here is a **workload**, such as HTTP, driven against one or more **runtimes**. Today there is one workload, `http`, and one runtime, `node`. The same Node 24 `node:http` Hello World server ([server.js](benchmarks/http/node/server.js)) runs twice: once plain (`baseline`) and once with [otel.js](benchmarks/http/node/otel.js) preloaded (`otel`).

`otel.js` registers `@opentelemetry/instrumentation-http` with an `AlwaysOnSampler`, so every request is sampled. It exports nothing over the network. Its only span processor counts ended server spans in memory, so the cost covers creating, recording, and ending spans, but not serializing or sending them.

## Setup

You need Bash, [oha](https://github.com/hatoo/oha) and [jq](https://jqlang.org) on `PATH` for any runtime. The Node runtime also needs Node 24 and its own dependencies:

```sh
npm ci --prefix benchmarks/http/node
```

## Run it

```sh
./bench http node verify   # one server span per request, or npm run verify
./bench http node          # the benchmark, about 95 seconds, or npm run bench
```

`./bench <workload> <runtime> [mode]` hands off to `benchmarks/<workload>/run.sh`. For `http`, the benchmark alternates the runtime's variants (`baseline`, `otel`) for three rounds. Each run starts a fresh server, sends 5 seconds of warm-up load (discarded), then measures 10 seconds of load with 100 connections. On Linux, `taskset` pins the server to CPU 0 and oha to CPUs 1 to 3 so they don't compete for a core. `PORT` (default 3000) sets the port.

`verify` sends exactly 20,000 requests to each instrumented variant and fails unless it got 20,000 `200` responses, no errors, and 20,000 recorded server spans.

Every run keeps its raw oha JSON reports, including warm-ups, plus server logs, span counts and `summary.json` in `results/http/<runtime>/<UTC time>-<mode>/`. That directory is git-ignored. Both modes exit non-zero on a failure: a missing tool or dependency, a server that doesn't start (such as when the port is taken), a failed span check, or any request errors in the benchmark. On exit or Ctrl-C the runner stops the server it started.

## Layout

```text
bench                     entry point: ./bench <workload> <runtime> [mode]
benchmarks/
  http/
    run.sh                HTTP runner: oha load, rounds, medians, span check (Bash, oha, jq)
    node/
      run                 adapter: lists and serves the Node variants
      server.js           Hello World server
      otel.js             OTel preload for the otel variant
      package.json        Node dependencies, pinned
OPTIMIZATIONS.md          local experiment notes on reducing OTel's HTTP overhead
```

The HTTP runner doesn't know about Node. Everything specific to the runtime, including dependencies, lives in its directory behind the adapter.

## Adapter contract

The HTTP runner calls `benchmarks/http/<runtime>/run`, an executable, in two ways:

- `run variants` prints the variant names, one per line. `baseline` comes first. It is the uninstrumented server that reductions are computed against.
- `run serve <variant>` serves the workload in the foreground on `$PORT`: `GET /` answers `200` with a small body. It prints a line `ready` to stdout once it accepts connections and exits on `SIGTERM`. An instrumented variant must then write `{"serverSpans": <count>, "sample": <one span>}` to the file `$BENCH_STATS` before exiting. `verify` checks every variant after `baseline` this way.

The runner applies CPU pinning to the adapter's process, so `run` should `exec` the server rather than run it as a child.

## Adding a runtime or a workload

**Another runtime** for the same HTTP workload, such as Go or Python, gets a directory `benchmarks/http/<runtime>/` with its own server, instrumentation, dependencies and a `run` that follows the contract above. `./bench http <runtime>` then drives it with the same oha load and summary, so its numbers compare directly with Node's.

**Another workload** gets its own `benchmarks/<workload>/run.sh`, which `./bench <workload> ...` calls with the remaining arguments. It decides how load is produced. A self-driven workload, where the program generates its own work (for example, creating spans in a loop without a network), would not use oha at all. Its runner would start each variant, collect what the variant reports, and summarize it the same way. Add a workload only together with a real benchmark for it.

## Read the results

The runner prints each run, then the median of the three runs per variant:

- **req/s** is throughput at saturation. With 100 connections, the single-threaded server is CPU bound, so this tracks how much work each request costs.
- **p50 and p99** are latencies under that saturating load. They mostly reflect queueing behind 100 concurrent connections, so read them as relative, not as the latency of a lone request.
- **errors** counts non-`200` responses and connection errors across all three runs. It must be 0; otherwise the numbers are not comparable.
- **throughput reduction** is `1 - otel req/s / baseline req/s`.

The Hello World handler does almost no work, so instrumentation is a large share of each request. Treat the reduction as an upper bound. A more portable figure is the extra time per request at saturation, `1/otel req/s - 1/baseline req/s`, which stays roughly fixed as handlers get heavier. **This benchmark measures throughput, not CPU time.** Extra time per request is inferred from throughput, on the assumption that the pinned server is CPU bound. The CPU figures in [OPTIMIZATIONS.md](OPTIMIZATIONS.md) were measured separately from the server's `/proc` CPU counters with a harness that is not part of this repo. If the three runs of a variant differ by more than a few percent, the machine is noisy; rerun before comparing.

## First result

An Amp orb (4 vCPU, Linux x64) on 2026-12-20, with Node 24.24.0, oha 1.17.0, `@opentelemetry/sdk-trace-node` 2.12.2, and `@opentelemetry/instrumentation-http` 0.223.3:

| variant | median req/s | median p50 (ms) | median p99 (ms) | errors (all runs) |
|---|---:|---:|---:|---:|
| baseline | 51411 | 1.92 | 3.31 | 0 |
| otel | 22998 | 4.18 | 6.22 | 0 |

**Throughput reduction: 55.3%.** That is about 24 µs of extra time per request at saturation (43.5 µs instead of 19.5 µs), inferred from throughput. The runs were consistent: baseline 50,592 to 55,357 req/s, otel 22,476 to 23,166 req/s. `verify` recorded 20,000 server spans for 20,000 requests.

The packages are pinned to the SDK 2.x line because the newest `instrumentation-http` (0.303.x) requires `@opentelemetry/api` 1.10, which the newest published `@opentelemetry/sdk-trace-node` (2.12.x) does not accept.
