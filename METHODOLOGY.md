# Methodology

The benchmark answers one question: **what does OpenTelemetry tracing cost a server in the real world?**

## Rules

- **Always export.** Real services send their spans somewhere, and batching, serializing and sending them costs CPU. Traced variants must use the SDK's batch span processor and OTLP/HTTP exporter, sending to a collector.
- **Count what arrives.** Each run must report how many spans reached the collector. Dropped spans make tracing look cheaper than it is.
- **Change only tracing.** `baseline` and `otel` run the same server under the same load on the same machine. Every request is sampled.
- **Give the server its own physical core.** The load generator and the collector run on others.
- **Compare only runs from the same machine.** Absolute numbers depend heavily on it.

## Measurement

Each round starts a fresh server and collector per variant, warms the server up for 5 seconds, then measures 10 seconds of load with 100 connections. Results are the median of all rounds (`-n`, default 3). Any failed request fails the run.

- **Throughput**, in requests per second at full load, shows how much work each request costs.
- **Latency at full load** is mostly waiting in line. It is not the latency a user would see.

## Scope

A Node.js `node:http` Hello World server, loaded over loopback. The [Dockerfile](Dockerfile) pins the software it runs on. The handler does almost no work, so tracing takes a larger share than in a real service.

## Not yet met

- The collector shares cores with the load generator instead of running on a separate machine.
- Numbers come from a cloud VM, not dedicated hardware.
- CPU time and memory at a fixed request rate are not measured, which the [OpenTelemetry benchmark guidelines](https://opentelemetry.io/docs/specs/otel/performance-benchmark) ask for.
