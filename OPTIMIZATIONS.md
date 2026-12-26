# OTel HTTP overhead optimizations (local experiment)

A local patch to the official OpenTelemetry JS packages, called v3, removes **36–43% of the server CPU that HTTP tracing adds at a fixed 10k req/s and 28–31% at saturation**, without changing any recorded span or listener behavior. It falls short of the 50% goal at both loads. The patch is not published or proposed anywhere. It exists only as scratch work in the benchmark orb.

This page covers what each change saves and what it costs to maintain, and which numbers come from isolated prototypes versus whole-server runs. It also covers v3 against stock, a smaller subset that hasn't been measured yet, and the limits of the verification.

## Two separate harnesses

`./bench http node` (or `npm run bench`, see the [README](README.md)) is the repo's benchmark. It compares `baseline` and `otel` with the stock packages from [benchmarks/http/node/package.json](benchmarks/http/node/package.json) and reports req/s, p50/p99, errors and throughput reduction. Its runner, [benchmarks/http/run.sh](benchmarks/http/run.sh), exports spans to an OpenTelemetry Collector and runs in the repo's Docker image. It does not measure CPU and does not use the patch.

The CPU numbers below come from a separate scratch harness that is not in this repo. It uses the same server and oha settings (100 connections, 5 s warm-up), pins the server to CPU 0 and oha to CPUs 1–3, and does not export spans. Each round starts a fresh server per variant and alternates variants. It measures 10 s at saturation and 10 s at a fixed 10k req/s, and reads server CPU (user + system, all threads) from `/proc/<pid>/stat` without profiling. "Added CPU" is variant minus baseline in the same round. The reduction is `1 - (v3 - baseline) / (stock - baseline)`, computed per round.

## v3 against stock

Three separate five-round runs, each with its own baseline and stock (Node 24.24.0, `sdk-trace-node` 2.12.2, `instrumentation-http` 0.223.3):

| run | added CPU removed, 10k req/s (mean ± 95% CI, median) | added CPU removed, saturation | throughput loss vs baseline, stock → v3 | errors |
|---|---:|---:|---:|---:|
| 1 | 42.8 ± 12.7%, 41.4% | 27.7 ± 10.3%, 23.3% | 55.9% → 47.9% | 0 |
| 2 | 36.2 ± 8.7%, 35.8% | 31.4 ± 1.9%, 31.7% | 60.5% → 51.2% | 0 |
| 3 | 39.4 ± 15.3%, 45.5% | 30.0 ± 11.1%, 24.8% | 55.7% → 48.3% | 0 |

Server CPU per request, min–max over all 15 rounds:

| variant | saturation | 10k req/s | p99 at saturation |
|---|---:|---:|---:|
| baseline | 17.99–21.94 µs | 17.8–20.8 µs | |
| stock | 43.08–49.10 µs | 39.0–48.9 µs | 6.3–14.2 ms |
| v3 | 36.32–39.19 µs | 31.2–40.7 µs | 5.5–6.6 ms |

At saturation v3 never overlaps stock. At 10k req/s v3 and stock never overlap within one run, but the pooled ranges do (one v3 round at 40.7 µs, one stock round at 39.0 µs). Sampled heap profiles show 17.7 KB allocated per request for stock and 14.4 KB for v3.

## Each change: what it saves and what it costs

"Isolated" numbers come from microbenchmarks or single-change prototypes outside the HTTP server. They show how much work a change removes, not how much server CPU it saves. Only the combined rows are whole-server measurements.

| change | how it saves work | isolated measurement | maintenance cost |
|---|---|---|---|
| URL fast path (instrumentation-http `utils.ts`, +31/−5) | Skips `new URL()` when the request target matches a regex of plain paths that `new URL()` returns unchanged. A one-entry cache remembers the last Host header that parsed, so a valid Host is checked once. Anything with dots, `%`, `?`, `#`, `\` or characters URL would encode takes the full parse. | 485 ns → 29 ns per request for `/` | Medium to high. The regex must stay a strict subset of what WHATWG URL leaves unchanged. Fuzzing 300,000 targets against `new URL()` found no mismatch. |
| Redaction list (instrumentation-http `http.ts`, about 4 lines) | Stops copying the default redacted query parameter list on every request. The attribute code already falls back to the same default list. | 20 ns → 5 ns per request | Low. It depends on that fallback staying in place. |
| Ignore-hook check (`http.ts`, about 4 lines) | Calls `ignoreIncomingRequestHook` through `safeExecuteInTheMiddle` only when a hook is configured, which skips two closures per request. | Below microbenchmark resolution (5 ns both ways; V8 likely optimizes the stock closures away) | Low |
| Clock origin (core `time.ts`, +11/−1) | `hrTime()` converts `performance.timeOrigin` once and rechecks it on every call. | 156 ns → 115 ns per `hrTime()` call, a few calls per request | Low |
| Span self-metrics (sdk-trace `TracerMetrics.ts`, +33/−12) | Reuses one attribute object, and one end callback, per parent origin and sampling result instead of allocating them per span. | None alone. Clock and metrics together against stock in one five-round run: median 44.5 vs 46.6 µs (saturation), 43.8 vs 45.4 µs (10k/s), with fully overlapping ranges, so not distinguishable | Low to medium: caches keyed by enum values |
| Emitter binding (context-async-hooks, +226/−108) | Binding `req` and `res` creates one closure scope instead of eight. Bound listeners get their `length` from declared parameters instead of `Object.defineProperty`. | Prototype: 3.40 µs → 2.32 µs per request for binding two emitters and their listeners | High. It is the largest diff, with eight hand-inlined methods and an arity switch, in subtle emitter semantics (borrowed methods, removal, `once`). |
| Unbound instrumentation listeners (`http.ts`, about 40 lines, mostly reindented) | Adds the instrumentation's own `close` and `errorMonitor` listeners with the `on` method from before binding, and runs them in the span context with `context.with`. That drops two bound wrappers and two WeakMaps per request, while listener order stays the same as stock. | v3 against v2, paired over five rounds: 1.4 ± 1.7 µs (10k/s), 0.45 ± 1.6 µs (saturation), so not significant | Medium. It depends on capturing `response.on` before binding and on listener order. |

Combined whole-server steps, each a matched run against stock:

- **v1** (binding, clock, metrics; binding without the arity change), 10 rounds, no baseline in that run: median 45.3 → 43.8 µs at saturation and 44.4 → 40.7 µs at 10k/s.
- **v2** (v1 plus URL fast path, redaction and bound-listener arity), five rounds: 46.4 → 37.9 µs at saturation and 43.6 → 33.5 µs at 10k/s.
- **v3** (v2 plus hook check, Host cache and unbound instrumentation listeners): the tables above.

**The whole-server gains are larger than the isolated savings add up to.** The URL, redaction and arity changes save under 1.2 µs in microbenchmarks, yet v2 saves several µs more than v1. Most of the extra per-request cost under tracing shows up in the kernel socket write path (`writev`), not in OTel functions, and it tracks the amount of JavaScript work and allocation. GC pauses (at most 0.6 µs per request) and CPU pinning (about 2–4 µs, single runs) do not explain it. The cause is not verified. Per-change attribution is therefore unreliable. Only a matched run of a given combination shows what it saves.

## Suggested minimal subset (unmeasured)

The URL fast path, the clock origin, the redaction list and the hook check are small and low risk, apart from the URL regex, and they don't touch emitter binding. Their isolated savings add up to well under 1 µs per request. **This subset has not been measured as a whole-server variant**, and given the gap above, its real gain can't be estimated from the microbenchmarks. It needs its own matched run against baseline, stock and v3 before anyone relies on it.

## Rejected candidates

- **v4** (call the request listener directly, Host parsing without `split`) and **v5** (allocate the emitter listener map lazily) passed every check but did not beat v3. Their paired differences were −0.1 ± 11.2 and 1.6 ± 11.2 points at 10k/s.
- **Two ceiling variants break behavior and were used only for sizing.** Removing `req`/`res` binding entirely saves 0.8 µs at saturation and 4.4 µs at 10k/s. A minimal context object saves about 2 and 4 µs. Neither closes the roughly 6 µs still needed for 50%.
- **Skipping the second attribute sanitize pass** diverged from stock when a sampler mutates attributes and the value length limit is ≤ 0.
- **Registering listeners before the hooks** changed listener order.

## Verification and its limits

- Upstream tests pass with unchanged counts: context-async-hooks 72, core 251, sdk-trace 226, sdk-trace-base 21, sdk-trace-node 17, instrumentation-http 216. An unpatched build of the tag matches the npm JavaScript byte for byte.
- **Five stock-parity probes match stock exactly.** They cover emitter binding, raw HTTP requests (16 targets × 6 Host headers, every span field), a mutating sampler under 7 span-limit configurations, listener order and context, and thrown handler errors. Deliberately broken copies fail them, including several mutants that pass the upstream tests.
- Every measured round recorded one server span per request, and a 20,000-request check gave 20,000 spans with the span active in the handler.
- **Limits:**
  - The probes, harness and patches are scratch files, not in this repo, and the tests cover only what they exercise.
  - Only inbound `node:http` server spans were benchmarked. HTTPS, client spans, hooks and header capture went through tests and probes, not load.
  - Everything ran on one 4 vCPU orb VM with Node 24 and a Hello World handler, without export.
  - Five rounds give wide intervals (up to ±15 points at 10k/s).
  - The patch targets `v2.12.2` / `experimental/v0.223.3` and would need rebasing and rechecking for every release. The repo's benchmark now runs SDK 3.2.0 / 0.303.0, where the patch has not been applied or measured.
