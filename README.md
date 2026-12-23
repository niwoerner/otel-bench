# otel-bench

**What does OpenTelemetry tracing cost a server?** On a Node.js Hello World server, tracing every request **cuts throughput by 55%**, from about 51,000 to 23,000 requests per second.

## Results

| | without tracing | with tracing | difference |
|---|---:|---:|---:|
| Requests per second (higher is better) | 51,411 | 22,998 | **55% fewer** |
| Median latency, p50 (lower is better) | 1.92 ms | 4.18 ms | 2.2× as long |
| Slowest 1% start at, p99 (lower is better) | 3.31 ms | 6.22 ms | 1.9× as long |
| Failed requests | 0 | 0 | |

Each figure is the median of three runs; failed requests are the total. The runs agreed well: 50,592 to 55,357 req/s without tracing and 22,476 to 23,166 req/s with it.

**Read 55% as a worst case.** A Hello World handler does almost no work, so tracing is a large share of each request. The extra time per request, **about 24 µs** (19.5 µs without tracing, 43.5 µs with it), carries over better to real handlers because it stays roughly fixed as they get heavier.

Measured on 2026-12-20 on an Amp orb (4 vCPU, Linux x64) with Node 24.24.0, oha 1.17.0, `@opentelemetry/sdk-trace-node` 2.12.2 and `@opentelemetry/instrumentation-http` 0.223.3. For experiments that try to lower this cost, see [OPTIMIZATIONS.md](OPTIMIZATIONS.md).

## Run it yourself

You need Bash, [oha](https://github.com/hatoo/oha), [jq](https://jqlang.org) and Node 24. Install the server's dependencies once:

```sh
npm ci --prefix benchmarks/http/node
```

Then:

```sh
./bench http node verify   # check that each request records one span (or: npm run verify)
./bench http node          # run the benchmark, 3 rounds, about 95 seconds (or: npm run bench)
./bench http node -n 10    # run 10 rounds, about 5 minutes (or: npm run bench -- -n 10)
```

**To check that a result reproduces, raise `-n`.** Each round measures the server without and then with tracing, and takes about 30 seconds. The summary reports the median of all rounds. `-n` applies to the benchmark only, not to `verify`.

The server uses port 3000. Set `PORT` to change it.

## Read the output

The benchmark prints one line per run, then a summary table and the throughput reduction.

| column | meaning |
|---|---|
| req/s | How many requests the server handles per second when fully loaded. |
| p50, p99 | Half of the requests finish within p50, and 99% within p99. They are measured under full load, so they mostly reflect waiting in line behind 100 concurrent connections. Compare them with each other; a single request on an idle server is faster. |
| errors | Non-`200` responses and connection errors, added up over all rounds. It must be 0, or the numbers can't be compared. |
| throughput reduction | `1 - otel req/s / baseline req/s` |

In the output, `baseline` is the server without tracing and `otel` is the server with it.

If the runs of one variant differ by more than a few percent, the machine is busy with something else. Rerun before comparing.

**The benchmark measures throughput, not CPU time.** The extra time per request is `1/otel req/s - 1/baseline req/s`, which assumes the server's CPU is the bottleneck. The CPU figures in [OPTIMIZATIONS.md](OPTIMIZATIONS.md) come from a separate harness that is not in this repo.

## How it works

The same `node:http` server ([server.js](benchmarks/http/node/server.js)) runs twice: once plain (`baseline`) and once with [otel.js](benchmarks/http/node/otel.js) preloaded (`otel`).

`otel.js` traces every request (`AlwaysOnSampler` with `@opentelemetry/instrumentation-http`) and only counts the finished spans in memory. The cost therefore covers creating, recording and ending spans, **but not serializing or sending them**.

Each run starts a fresh server, warms it up for 5 seconds (discarded), then measures 10 seconds of load with 100 connections. On Linux, `taskset` pins the server to CPU 0 and oha to CPUs 1 to 3 so they don't compete for a core.

`verify` sends exactly 20,000 requests to the traced server and fails unless it gets 20,000 `200` responses, no errors and 20,000 recorded server spans.

Every run saves its raw oha reports (warm-ups included), server logs and span counts to `results/http/<runtime>/<UTC time>-<mode>/`, plus `summary.json` for benchmarks. Git ignores that directory. Both commands exit non-zero on failure, such as a missing tool, a taken port, a failed span check or any failed request. On exit or Ctrl-C, the runner stops the server it started.

The packages are pinned to the SDK 2.x line because the newest `instrumentation-http` (0.303.x) requires `@opentelemetry/api` 1.10, which the newest published `@opentelemetry/sdk-trace-node` (2.12.x) does not accept.

## Repository layout

A **workload** is a kind of benchmark, such as HTTP. A **runtime** is what it runs against, such as Node. Today there is one of each, and the command is `./bench <workload> <runtime>`.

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
