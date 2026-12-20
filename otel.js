// Preloaded with `node --require ./otel.js server.js`.
// Samples every span and exports nothing: a local processor only counts ended server spans.
const { SpanKind } = require('@opentelemetry/api');
const { NodeTracerProvider, AlwaysOnSampler } = require('@opentelemetry/sdk-trace-node');
const { registerInstrumentations } = require('@opentelemetry/instrumentation');
const { HttpInstrumentation } = require('@opentelemetry/instrumentation-http');

let serverSpans = 0;
let sample;

new NodeTracerProvider({
  sampler: new AlwaysOnSampler(),
  spanProcessors: [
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
}).register();

registerInstrumentations({ instrumentations: [new HttpInstrumentation()] });

process.on('SIGTERM', () => {
  process.stderr.write(JSON.stringify({ serverSpans, sample }) + '\n');
  process.exit(0);
});
