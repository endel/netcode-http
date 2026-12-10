# Changelog

## Unreleased

- A handler asks for `io` in its context, `http.Context(.{ .io = true })`,
  and does its I/O with `ctx.io` wherever its route is: on the router's
  `Io` (`router.useIo`), with no `blocking` scope to put it in.
- `http.Server` takes `fibers`, experimental: those handlers run as fibers
  on the server's own threads, waiting without holding one, and the router
  needs no `useIo`. A third of the CPU per request of the same handler on
  threads. With `workers` too, though not `scheduler = .shared`.
  `http.testing.Client` runs them the same way.
  [How it works](DECISIONS/fibers.md).
- `http.Server` takes `quic`: HTTP/3's idle timeout, and how many
  handshakes one address may have in progress.
- A handler's answer over 64 KiB is sent in pieces as the client takes them, and a
  request body up to 2 MiB reuses its memory: a 1 MiB upload over HTTP/1.1
  costs a fifth of the CPU it did.
- `ctx.emitter(status, type)` answers with a stream that outlives its handler:
  the app keeps the `http.Emitter` and writes to it from any thread, so
  server-sent events reach many clients with no task held for each. Over
  HTTP/1.1 and HTTP/3. Its API is expected to change.
- `http.Server` takes `workers`: served from several threads, each with an
  event loop and its share of the connections, HTTP/3 ones with `tls`; 0 is
  one per core. Handlers then run on all of them at once.
- `http.Server` takes `scheduler`: with `.shared`, the default on macOS,
  `workers` share plain HTTP/1.1 connections and each request goes to
  whichever is free, so a slow handler no longer holds up the requests
  that happened to be on its thread.
- A request whose handler needs more than 8 KiB of `ctx.arena`, a page of
  HTML say, no longer has that memory mapped and unmapped by the system
  every time: 2.5 times the requests per second on a 9 KiB page.
- `http.Signer`: links signed with a key, optionally expiring, and the
  middleware that answers 403 to any other.
- `http.SameOrigin`: cross-site requests that change something are 403,
  from `Sec-Fetch-Site` or `Origin`. CSRF protection without a token.
- `http.RateLimit` answers carry `X-RateLimit-Limit` and
  `X-RateLimit-Remaining`, and a 429's `Retry-After` is the real wait: it
  was always `1`. `RateLimit.per(gpa, count, window)` for limits per
  minute or day, and a `key` to count by user rather than address.
- `http.Middleware.init(&v)` builds a middleware from `v`'s `before`,
  `around` and `after`, with no casts to write.
- `Request.host()`: `:authority` or `Host`.
- `http.RequestId`: an id per request, echoed as `X-Request-Id` and left
  for the handler and the log. A trusted proxy's is kept.
- `http.Metrics`: answers and their latency per route, method and status,
  served in Prometheus' text format.
- `http.Readiness`: a route that answers 200 until the app turns it off
  ahead of a drain, then 503.
- `http.access_log` lines end with the time the request took and its id,
  and `http.access_log_json` writes them as JSON.
- `Call.route` is the matched route's pattern, and `Request.from_proxy`
  says the request came through a trusted proxy, for middleware of your
  own.
