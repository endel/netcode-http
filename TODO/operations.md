# Running it in production

- **Request IDs.** **In:** `http.RequestId` keeps a trusted proxy's
  `X-Request-Id` or makes one, echoes it, leaves it for the handler and
  the log.
- **Logs.** **In:** `access_log` has the time taken and the id;
  `access_log_json` writes the line as JSON. Both go through `std.log`,
  so an app that wants bare JSON lines sets its `logFn`. Left: fields of
  the app's choosing, and a stream's body length (`after` runs when its
  head goes, `streaming.md`).
- **Metrics.** **In:** `http.Metrics`, answers and latency per route,
  method and status, in Prometheus' text format. Left: requests in flight
  (`after` doesn't run for a client that left, so a gauge would leak), a
  blocking scope's running and waiting counts, and what no route has,
  which quic-zig answers and would have to count.
- **Readiness.** **In:** `http.Readiness`, a route that turns 503 when
  the app says so, ahead of a drain.
- **Rate limits.** **In:** per address or a key of the app's, the
  `X-RateLimit-*` headers, limits stacked. Left: a request the second of
  two refuses has spent a token of the first; one table shared by several
  servers.
- **Tracing:** read and pass on `traceparent`, with OpenTelemetry export as
  an option rather than a dependency.
- **Auth built-ins:** `Bearer` compares against one fixed token. Wanted:
  Basic auth, JWT verification (HS256 and ES256 from std.crypto), and a
  token lookup that can block, as `around` middleware.
- **Fuzzing.** **In:** `src/tests/fuzz_test.zig` feeds this package's
  parsers seeded mutations on every test run, and the fuzzer's inputs
  under `--fuzz`. Left: a scheduled CI job that runs `--fuzz` for a while;
  the tests run on Linux and macOS only.
