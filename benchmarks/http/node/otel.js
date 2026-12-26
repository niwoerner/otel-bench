// Preloaded with `node --require ./otel.js server.js`.
// Samples every span and exports over OTLP/HTTP with the SDK's default batch settings.
// On SIGTERM it flushes, then writes the number of ended server spans to $BENCH_STATS
// (see the adapter contract in the README).
const fs = require('node:fs');
const { context, propagation, trace, SpanKind } = require('@opentelemetry/api');
const { TracerProvider, AlwaysOnSampler, BatchSpanProcessor } = require('@opentelemetry/sdk-trace');
const { AsyncLocalStorageContextManager } = require('@opentelemetry/context-async-hooks');
const { CompositePropagator, W3CTraceContextPropagator, W3CBaggagePropagator } = require('@opentelemetry/core');
const { OTLPTraceExporter } = require('@opentelemetry/exporter-trace-otlp-proto');
const { registerInstrumentations } = require('@opentelemetry/instrumentation');
const { HttpInstrumentation } = require('@opentelemetry/instrumentation-http');

let serverSpans = 0;
let sample;

const provider = new TracerProvider({
  sampler: new AlwaysOnSampler(),
  spanProcessors: [
    new BatchSpanProcessor({ exporter: new OTLPTraceExporter({ url: 'http://127.0.0.1:4318/v1/traces' }) }),
    {
      onStart() {},
      onEnd(span) {
        if (span.kind !== SpanKind.SERVER) return;
        serverSpans++;
        sample ??= { name: span.name, attributes: span.attributes };
      },
      forceFlush: async () => {},
      shutdown: async () => {},
    },
  ],
});
context.setGlobalContextManager(new AsyncLocalStorageContextManager());
propagation.setGlobalPropagator(
  new CompositePropagator({ propagators: [new W3CTraceContextPropagator(), new W3CBaggagePropagator()] }),
);
trace.setGlobalTracerProvider(provider);

registerInstrumentations({ instrumentations: [new HttpInstrumentation()] });

process.on('SIGTERM', async () => {
  await provider.shutdown();
  if (process.env.BENCH_STATS) fs.writeFileSync(process.env.BENCH_STATS, JSON.stringify({ serverSpans, sample }) + '\n');
  process.exit(0);
});
