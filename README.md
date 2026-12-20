# otel-bench

How much does OpenTelemetry HTTP tracing cost a Node.js server? The first benchmark answers that for the smallest possible case. The same Node 24 `node:http` Hello World server ([server.js](server.js)) runs twice: once plain (`baseline`) and once with [otel.js](otel.js) preloaded (`otel`).

`otel.js` registers `@opentelemetry/instrumentation-http` with an `AlwaysOnSampler`, so every request is sampled. It exports nothing over the network. Its only span processor counts ended server spans in memory, so the cost covers creating, recording, and ending spans, but not serializing or sending them.

## Run it

You need Node 24 and [oha](https://github.com/hatoo/oha) on `PATH`.

```sh
npm install
npm run verify   # checks that the otel server records one server span per request
npm run bench    # takes about 95 seconds
```

`npm run bench` alternates `baseline` and `otel` three times. Each run starts a fresh server, sends 5 seconds of warm-up load (discarded), then measures 10 seconds of load with 100 connections. On Linux, `taskset` pins the server to CPU 0 and oha to CPUs 1 to 3 so they don't compete for a core.

`npm run verify` sends exactly 20,000 requests to the `otel` server and fails unless it got 20,000 `200` responses and 20,000 recorded server spans.

## Read the results

The script prints each run, then the median of the three runs per variant:

- **req/s** is throughput at saturation. With 100 connections, the single-threaded server is CPU bound, so this measures how much CPU each request costs.
- **p50 and p99** are latencies under that saturating load. They mostly reflect queueing behind 100 concurrent connections, so read them as relative, not as the latency of a lone request.
- **errors** counts non-`200` responses and connection errors across all three runs. It should be 0; otherwise the numbers are not comparable.
- **throughput reduction** is `1 - otel req/s / baseline req/s`.

The Hello World handler does almost no work, so instrumentation is a large share of each request. Treat the reduction as an upper bound. The more useful figure is the added CPU per request, `1/otel - 1/baseline`, which stays roughly fixed as handlers get heavier. If the three runs of a variant differ by more than a few percent, the machine is noisy; rerun before comparing.

## First result

An Amp orb (4 vCPU, Linux x64) on 2026-12-20, with Node 24.24.0, oha 1.17.0, `@opentelemetry/sdk-trace-node` 2.12.2, and `@opentelemetry/instrumentation-http` 0.223.3:

| variant | median req/s | median p50 (ms) | median p99 (ms) | errors (all runs) |
|---|---:|---:|---:|---:|
| baseline | 51411 | 1.92 | 3.31 | 0 |
| otel | 22998 | 4.18 | 6.22 | 0 |

**Throughput reduction: 55.3%**, about 24 µs of added CPU per request (43.5 µs instead of 19.5 µs). The runs were consistent: baseline 50,592 to 55,357 req/s, otel 22,476 to 23,166 req/s. `npm run verify` recorded 20,000 server spans for 20,000 requests.

The packages are pinned to the SDK 2.x line because the newest `instrumentation-http` (0.303.x) requires `@opentelemetry/api` 1.10, which the newest published `@opentelemetry/sdk-trace-node` (2.12.x) does not accept.
