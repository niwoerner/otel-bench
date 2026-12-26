# otel-bench

**What does OpenTelemetry tracing cost a server?** On a Node.js Hello World server, tracing and exporting every request **cuts throughput by 58%**, from about 33,000 to 14,000 requests per second.

## Results

| | without tracing | with tracing and export | difference |
|---|---:|---:|---:|
| Requests per second (higher is better) | 32,934 | 13,766 | **58% fewer** |
| Failed requests | 0 | 0 | |
| Spans that reached the collector | | 100% | |

Throughput is the median of 10 runs. The runs ranged from 27,709 to 37,748 req/s without tracing and from 11,168 to 14,805 with it.

A Hello World handler does almost no work, so tracing is a large share of each request. Expect a smaller percentage from a server that does more. **The absolute numbers depend on the machine**, so measure on your own hardware before relying on them.

Measured on 2026-12-26 in the repo's Docker image on an Amp orb (4 vCPU x86-64 virtual machine): Node 26.15.1, OpenTelemetry Collector 0.167.0, oha 1.17.0, `@opentelemetry/sdk-trace` 3.2.0, and `instrumentation-http` and `exporter-trace-otlp-proto` 0.303.0. For experiments that try to lower this cost, see [OPTIMIZATIONS.md](OPTIMIZATIONS.md).

## Run it yourself

You need Docker on an x86-64 machine, and npm for these shortcuts:

```sh
npm run verify            # check that each request's span reaches the collector
npm run bench             # run the benchmark, 3 rounds, about 2 minutes
npm run bench -- -n 10    # run 10 rounds, about 6 minutes
```

Each command builds the image from the [Dockerfile](Dockerfile) and runs the benchmark inside it, with no network access. The image pins Node, the OpenTelemetry Collector, oha and jq by digest or checksum, and npm packages by lockfile, so **every machine runs the same software**. Speed still depends on the hardware, so compare only runs from the same machine.

**To check that a result reproduces, raise `-n`.** Each round measures the server without and then with tracing. The summary reports the median of all rounds. `-n` applies to the benchmark only, not to `verify`.

## Read the output

The benchmark prints one line per run, then a summary table and the throughput reduction.

| column | meaning |
|---|---|
| req/s | How many requests the server handles per second when fully loaded. |
| p50, p99 | Half of the requests finish within p50, and 99% within p99. Under full load they mostly reflect waiting in line behind 100 concurrent connections, so a single request on an idle server is faster. |
| errors | Non-`200` responses and connection errors, added up over all rounds. It must be 0, or the numbers can't be compared. |
| spans delivered | Share of ended spans that reached the collector. Below 100%, the SDK dropped spans and tracing looks cheaper than it is. |
| throughput reduction | `1 - otel req/s / baseline req/s` |

In the output, `baseline` is the server without tracing and `otel` is the server with it.

If the runs of one variant differ by more than a few percent, the machine is noisy. Run more rounds before comparing.

## How it works

[METHODOLOGY.md](METHODOLOGY.md) has the rules the benchmark follows and where it still falls short of them.

The same `node:http` server ([server.js](benchmarks/http/node/server.js)) runs twice: once plain (`baseline`) and once with [otel.js](benchmarks/http/node/otel.js) preloaded (`otel`).

`otel.js` traces every request (`AlwaysOnSampler` with `@opentelemetry/instrumentation-http`) and exports the spans with the SDK's default batch processor over OTLP/HTTP (protobuf). A [collector](benchmarks/http/collector.yaml) on the same machine receives, counts and discards them.

Each run starts a fresh collector and server, warms the server up for 5 seconds (discarded), then measures 10 seconds of load with 100 connections. `taskset` gives the server one physical core to itself (CPU 0, with its hyperthread sibling idle), and oha and the collector share the others.

`verify` sends exactly 20,000 requests to the traced server and fails unless it gets 20,000 `200` responses, no errors, 20,000 ended server spans and 20,000 spans at the collector.

Every run saves its raw oha reports (warm-ups included), server and collector logs, span counts and the CPU description to `results/http/<runtime>/<UTC time>-<mode>/`, plus `summary.json` for benchmarks. Git ignores that directory. Both commands exit non-zero on failure, such as a failed request, a traced run whose span count doesn't match its requests, or no spans at the collector.

`./bench http node` also runs directly on Linux if `otelcol`, `oha`, `jq` and Node are on `PATH` and you ran `npm ci --prefix benchmarks/http/node`, but then the versions are your own. `PORT` (default 3000) sets the server's port.

## Repository layout

A **workload** is a kind of benchmark, such as HTTP. A **runtime** is what it runs against, such as Node. Today there is one of each, and the command is `./bench <workload> <runtime>`.

```text
bench                     entry point: ./bench <workload> <runtime> [mode]
Dockerfile                pinned environment the benchmark runs in
benchmarks/
  http/
    run.sh                HTTP runner: oha load, rounds, medians, span check (Bash, oha, jq)
    collector.yaml        OpenTelemetry Collector that receives the spans
    node/
      run                 adapter: lists and serves the Node variants
      server.js           Hello World server
      otel.js             OTel preload for the otel variant
      package.json        Node dependencies, pinned
METHODOLOGY.md            rules the benchmark follows
OPTIMIZATIONS.md          local experiment notes on reducing OTel's HTTP overhead
```

The HTTP runner doesn't know about Node. Everything specific to the runtime, including dependencies, lives in its directory behind the adapter.

## Adapter contract

The HTTP runner calls `benchmarks/http/<runtime>/run`, an executable, in two ways:

- `run variants` prints the variant names, one per line. `baseline` comes first. It is the uninstrumented server that reductions are computed against.
- `run serve <variant>` serves the workload in the foreground on `$PORT`: `GET /` answers `200` with a small body. It prints a line `ready` to stdout once it accepts connections and exits on `SIGTERM`. An instrumented variant exports its spans over OTLP/HTTP to `http://127.0.0.1:4318/v1/traces`. On `SIGTERM` it flushes them, then writes `{"serverSpans": <ended spans>, "sample": <one span>}` to the file `$BENCH_STATS` before exiting. The runner checks every variant after `baseline` this way.

The runner applies CPU pinning to the adapter's process, so `run` should `exec` the server rather than run it as a child.

## Adding a runtime or a workload

**Another runtime** for the same HTTP workload, such as Go or Python, gets a directory `benchmarks/http/<runtime>/` with its own server, instrumentation, dependencies and a `run` that follows the contract above, and adds its toolchain to the [Dockerfile](Dockerfile). `./bench http <runtime>` then drives it with the same oha load and summary, so its numbers compare directly with Node's.

**Another workload** gets its own `benchmarks/<workload>/run.sh`, which `./bench <workload> ...` calls with the remaining arguments. It decides how load is produced. A self-driven workload, where the program generates its own work (for example, creating spans in a loop without a network), would not use oha at all. Its runner would start each variant, collect what the variant reports, and summarize it the same way. Add a workload only together with a real benchmark for it.
