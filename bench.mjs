// node bench.mjs         alternating baseline/otel runs, then a median summary
// node bench.mjs verify  one otel server, a fixed number of requests, compare to recorded server spans
import { spawn, spawnSync, execFileSync } from 'node:child_process';
import { once } from 'node:events';

const URL = 'http://127.0.0.1:3000/';
const VARIANTS = { baseline: [], otel: ['--require', './otel.js'] };
// Keep the server and the load generator off each other's cores when taskset exists (Linux).
const hasTaskset = !spawnSync('taskset', ['-V']).error;
const pin = (cpus) => (hasTaskset ? ['taskset', '-c', cpus] : []);

async function startServer(variant) {
  const [cmd, ...args] = [...pin('0'), process.execPath, ...VARIANTS[variant], 'server.js'];
  const server = spawn(cmd, args, { env: { ...process.env, PORT: '3000' } });
  let stderr = '';
  server.stderr.on('data', (d) => (stderr += d));
  for await (const line of server.stdout) if (String(line).includes('ready')) break;
  return async () => {
    server.kill('SIGTERM');
    await once(server, 'exit');
    return stderr.trim() ? JSON.parse(stderr) : null;
  };
}

function oha(...args) {
  const [cmd, ...rest] = [...pin('1-3'), 'oha'];
  const out = execFileSync(cmd, [...rest, '-c', '100', '-w', '--no-tui', '--output-format', 'json', ...args, URL]);
  const r = JSON.parse(out);
  const ok = r.statusCodeDistribution['200'] ?? 0;
  const sent = Object.values(r.statusCodeDistribution).concat(Object.values(r.errorDistribution)).reduce((a, b) => a + b, 0);
  return {
    rps: r.summary.requestsPerSec,
    p50: r.latencyPercentiles.p50 * 1000,
    p99: r.latencyPercentiles.p99 * 1000,
    ok,
    errors: sent - ok,
  };
}

const median = (xs) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)];
const fmt = (n, d = 0) => n.toFixed(d);

if (process.argv[2] === 'verify') {
  const n = 20000;
  const stop = await startServer('otel');
  const r = oha('-n', String(n));
  const { serverSpans, sample } = await stop();
  console.log(`requests sent: ${n}, 200 responses: ${r.ok}, errors: ${r.errors}, server spans recorded: ${serverSpans}`);
  console.log('sample span:', JSON.stringify(sample));
  const pass = r.ok === n && serverSpans === n;
  console.log(pass ? 'PASS: one server span per request' : 'FAIL');
  process.exit(pass ? 0 : 1);
}

const runs = { baseline: [], otel: [] };
for (let i = 1; i <= 3; i++) {
  for (const variant of Object.keys(VARIANTS)) {
    const stop = await startServer(variant);
    oha('-z', '5s'); // warm-up, discarded
    const r = oha('-z', '10s');
    await stop();
    runs[variant].push(r);
    console.log(`run ${i} ${variant.padEnd(8)} ${fmt(r.rps)} req/s  p50 ${fmt(r.p50, 2)} ms  p99 ${fmt(r.p99, 2)} ms  errors ${r.errors}`);
  }
}

const summary = Object.fromEntries(
  Object.entries(runs).map(([v, rs]) => [
    v,
    {
      rps: median(rs.map((r) => r.rps)),
      p50: median(rs.map((r) => r.p50)),
      p99: median(rs.map((r) => r.p99)),
      errors: rs.reduce((a, r) => a + r.errors, 0),
    },
  ]),
);
console.log(`\n| variant | median req/s | median p50 (ms) | median p99 (ms) | errors (all runs) |`);
console.log(`|---|---:|---:|---:|---:|`);
for (const [v, s] of Object.entries(summary)) {
  console.log(`| ${v} | ${fmt(s.rps)} | ${fmt(s.p50, 2)} | ${fmt(s.p99, 2)} | ${s.errors} |`);
}
console.log(`\nthroughput reduction: ${fmt((1 - summary.otel.rps / summary.baseline.rps) * 100, 1)}%`);
