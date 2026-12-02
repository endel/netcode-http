# Serving on its own

## A standalone server for real use

**In:** `http.Server` with `tls`: quic-zig's server on a thread of its
own, HTTP/1.1 over TLS and HTTP/3 on one port, WebSockets included; and
for either mode `drain(grace_ms)`, which stops once the open connections
are done. Left over:

- Every core: `workers` is quic-zig's `http1.Pool`, or with `tls` its
  `event_loop.Pool`. What's left is in `multicore.md`.
- With `workers`, a WebSocket route reaches only its own thread's sockets:
  nothing sends to one on another loop.
- With `workers` on a machine its clients share (a benchmark's load
  generator), a loop that waits for a core holds up every connection it
  has: p99 rises with the loop count where a work-stealing runtime's
  doesn't (Harbor Market's listing on an M1 Pro, 64 connections: 3 ms at
  4 loops, 12 ms at 10, at the same requests per second).
- Certificates reloaded without a restart.
- `drain` carries itself to the loop with an `xev.Async` of the server's
  own and checks with a timer: quic-zig's `requestDrain` runs no pass,
  so `onPass` never sees it. A `DrainOptions.grace` in quic-zig, stopping
  by itself, would drop both, and netcode would use it too.

## Timeouts

**In:** quic-zig bounds an HTTP/1.1 head (`handshake_timeout_ms`, then
`keepalive_timeout_ms`), holds a body still arriving to `min_body_rate`
over each `stall_timeout_ms` on HTTP/1.1 and HTTP/3, and cuts off a file
or a streamed answer its client leaves unread that long. A blocking
scope's `deadline` bounds its handlers. Left over:

- An HTTP/3 HEADERS frame trickled in holds a QUIC stream, up to the
  connection's stream limit.
- An answer read slowly but steadily is never cut off: answers have no
  rate floor, as `websocket.min_receive_rate` gives WebSocket output.

## Options

`http.Server.Options` names `address`, `port`, `max_connections`,
`trusted_proxies` and `tls`; quic-zig's timeouts and limits run at their
defaults. Left: pass its `http1.Config` and server options through whole,
rather than name them again here one at a time.

## Static files

**In:** `Scope.static(&files)` (README, Files): over HTTP/1.1 and HTTP/3,
ETag and 304, one Range, precompressed `.br` and `.gz`, headers of the
app's choosing, under any prefix. Left over:

- No Last-Modified or If-Modified-Since: the ETag covers what browsers send.
- No sendfile: each piece is read into a buffer and copied out.
- Files are opened and read on the loop, as most servers do. A cold disk
  or a network filesystem stalls the loop meanwhile.
- quic-zig's `static_dir` is still there, HTTP/1.1 only, for apps not on
  this router.

## HTTP/2

Browsers start on HTTP/1.1 until Alt-Svc points them at HTTP/3, and stay
there on networks that block UDP. gRPC needs HTTP/2. Less pressing behind a
proxy that speaks it.
