# netcode-http

HTTP routes for servers built on [quic-zig](https://github.com/endel/quic-zig):
a router you embed in a server that already runs an event loop, a game
server say, so its HTTP shares the port, the certificates and the loop.
[netcode](https://github.com/endel/netcode) serves its HTTP with it. Or it
serves on its own: [`http.Server`](#a-listener-of-its-own), plain HTTP/1.1,
or TLS with HTTP/3.

```zig
const http = @import("http");

const Game = struct {
    scores: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn score(game: *Game, ctx: *http.Context(.{ .params = struct { id: u64 } })) !u32 {
        return game.scores.get(ctx.params.id) orelse error.NotFound;
    }

    fn submit(game: *Game, ctx: *http.Context(.{ .body = struct { id: u64, score: u32 } })) !void {
        try game.scores.put(gpa, ctx.body.id, ctx.body.score);
        try ctx.text(201, "saved\n");
    }
};

var router: http.Router = .init(gpa);
defer router.deinit();
try router.get("/scores/:id", &game, Game.score);
try router.post("/scores", &game, Game.submit);
```

## Using it

Zig 0.17.1. Each release says which Zig it needs (`minimum_zig_version`);
no API promise across Zig releases before 1.0.

```sh
zig fetch --save=http git+https://github.com/endel/netcode-http
```

```zig
// build.zig
const http = b.dependency("http", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("http", http.module("http"));
// Code shared with clients takes the contracts alone: std only.
shared.addImport("endpoint", http.module("endpoint"));
```

An app that uses quic-zig too takes it from here. One pinned on its own is
a second copy whose types won't match `http.quic.Host`'s (or, at the same
commit, "file exists in modules"):

```zig
exe.root_module.addImport("quic", http.module("quic"));
// Or one of its own, in place of the pin, if it's API-compatible:
http.module("http").addImport("quic", my_quic);
```

To build against local checkouts instead of the pins:
`zig build --fork=../quic-zig --fork=../http`.

[`examples/notes.zig`](examples/notes.zig) is a whole app: a CRUD API on a
store that blocks like a database, its contracts, OpenAPI, and a listener
of its own (`zig build notes`).

## Handlers

`fn (app: *App, ctx: *http.Context(spec)) !Result`, or without `app`.

- `spec` says what the context decodes: `.params` (a field for each
  `:name` of the pattern, checked at compile time), `.query` (fields with
  defaults are optional) and `.body` (`[]const u8` as it came, any other
  type from JSON). A param that doesn't parse makes the route not found;
  a query or body that doesn't is 400, its detail saying which field and
  why: `query.limit: not an integer`, `body.name: at least 1 byte long`.
- Past its type, a struct holds its fields to its `rules`: `min` and
  `max` for numbers, `min_len` and `max_len` for slices, checked into
  nested structs and slices of them. Its `check` says what's wrong across
  fields:

```zig
const Signup = struct {
    name: []const u8,
    age: u8,
    pub const rules = .{ .name = .{ .min_len = 1, .max_len = 16 }, .age = .{ .min = 13 } };
    pub fn check(s: Signup) ?[]const u8 {
        return if (std.mem.eql(u8, s.name, "admin")) "that name is taken" else null;
    }
};
```

- A `Result` other than `void` is sent as JSON with 200, but an
  `http.Reply`, which is sent as it is: status, type, headers and body.
  With `void` the handler answers through `ctx` (`text`, `json`, `send`,
  `setHeader`); one that doesn't gets 204.
- An error answers with its status: `error.NotFound` 404, `error.Forbidden`
  403, `error.BadRequest` 400… (`http.statusOf`); any other is 500, logged.
  The answer is an RFC 9457 problem, `application/problem+json`:
  `{"title":"Not Found","status":404}`. `return ctx.problem(409, "seat {d}
  taken", .{n})` adds a `detail` the handler words, and a scope's `errors`
  answers the app's own: `scope.errors(&.{.{ .err = error.SeatTaken,
  .status = 409, .detail = "seat taken" }})`, whether the handler or any
  middleware returns it. The first answer stands: one sent before the
  error isn't replaced.
- Handlers run on the event loop's thread: they must not block, unless
  their scope is `blocking` (below).

## Routes

- `router.on(.PUT, pattern, app, handler)`, or `get`, `post`, `put`,
  `patch` and `delete` for short. A method and path added twice is
  `error.DuplicateRoute`.
- `router.scope(prefix)` puts routes under a prefix known at run time,
  from a config file say: `router.scope(opts.api).get("/:id", ...)`.
- `router.addAll(&other)` adds another router's routes.
- A last `*name` takes the rest of the path, slashes and all, as it came:
  `/files/*path` has `/files/a/b%20c` with `path` `a/b%20c`, and `/files`
  with it empty. Static segments win over params (`/items/new` before
  `/items/:id`), params over a catch-all, and a path that leads nowhere
  one way tries the next. A known path with another
  method is 405 with `Allow`, `error.MethodNotAllowed` on its way, so a
  scope's `errors` may word it; HEAD takes GET's route.
- What no route has goes back to the server: a 404, or on HTTP/1.1 its
  `static_dir`. A scope's `fallback(app, handler)` takes what its prefix's
  routes don't, any method: `router.scope("/api").fallback({}, notFound)`
  gives an API its own 404 (`return error.NotFound`).
- A JSON body comes as `application/json` (or none): a cross-site form
  can't post one unasked. Another `Content-Type` is 415, unless the spec
  takes `.form = true` and it's a form: `application/x-www-form-urlencoded`
  read as a query is, or `multipart/form-data`, whose `http.endpoint.File`
  fields take a file part whole (`filename`, `content_type`, `data`).
  `.body = http.endpoint.Multipart` gives the raw parts instead.
- `.body = http.endpoint.BodyStream` reads the body as it arrives:
  `ctx.body.read(&buf)` in a blocking handler, started at the request's
  head, each piece freed once read. It's bounded by `max_body`, and the
  upload counts against the scope's deadline and `max_running`.
- `ctx.request.cookie(name)` reads a cookie; `ctx.setCookie(name, value,
  .{ .max_age = 3600 })` sets one, `Secure`, `HttpOnly` and `SameSite=Lax`
  unless it says otherwise, and `ctx.response.clearCookie` drops it.

## Files

A scope's `static(&files)` serves a directory under its prefix, over
HTTP/1.1 and HTTP/3 alike: a `GET /*path` route like any other, so more
specific routes win and the scope's middleware runs.

```zig
const site: http.Files = .{ .io = io, .root = "web/dist", .headers = &.{
    .{ .name = "Cache-Control", .value = "no-cache" },
} };
try router.static(&site); // or router.scope("/assets").static(&assets)
```

- A directory answers with its `index.html`; one named without its slash
  is redirected to it (301), so the page's relative links hold.
- `..`, a backslash or NUL, and a name starting with a dot are 404, the
  last unless `.dotfiles = true`.
- An `ETag` from the file's size and time: `If-None-Match` gets 304. One
  `Range` gets 206 (`If-Range` checked), past the end 416; several get the
  whole file.
- With `.precompressed = true`, `app.js.br` or `app.js.gz` goes in place of
  `app.js` when it's there and the client takes that encoding.
- The handler opens the file on the loop, with `io`; the transport sends
  it a piece at a time as the client takes them. So not in a blocking
  scope (`error.StaticBlocking`). A `root` that isn't a directory fails at
  `static`.

## Endpoints, declared once

An endpoint's contract (method, path, what crosses it) can live in code a
server and its clients share. `http.endpoint` imports nothing but std, so
shared code built for the browser or a native client holds it too.

```zig
// shared.zig
pub const Api = struct {
    pub const top = http.endpoint.get("/scores/:game", .{
        .params = struct { game: []const u8 },
        .query = struct { limit: u8 = 10 },
        .result = []const Score,
        // What it answers with beside the result, as problems: a
        // handler's `error.NotFound` answers 404 with this `why`.
        .errors = &.{.{ .status = 404, .why = "no such game" }},
    });
};

// server.zig: checked against the contract at compile time.
fn top(game: *Game, ctx: *http.ContextOf(Api.top)) !Api.top.result { ... }
try router.bind(Api.top, &game, top);
```

`http.endpoint.typescript.write(Api, writer, "game")` writes a client for
them: `gameApi(base)` with a typed method per endpoint, its types as
`gameApi.Score`, and `HttpError` for an answer other than 2xx, with the
problem's `title` and `detail` when there is one. netcode's
bindings write it beside a module's glue when its bindings file has
`pub const http = Api;`.

```ts
const api = gameApi("https://game.example");
const best = await api.top({ game: "tanks" }, { limit: 3 });
```

A contract's `errors`, and the 400 and 404 its spec implies
(`endpoint.failures`), become the method's `@throws`. A Zig client reads
an error's problem with `answer.status.problem(arena)`.

`http.endpoint.openapi.write(Api, writer, .{ .title = "game", .version =
"1.0.0" })` writes an OpenAPI 3.1 document of the same contracts: an
operation per endpoint, a schema per named struct with its `rules` as
`minLength`, `maximum` and the like, and each declared error as an
`application/problem+json` answer. A type with its own `jsonStringify`
says what it looks like with `pub const json_schema`, as it does for
TypeScript with `ts_type`.

## Middleware

A scope's `with` runs middleware around its routes:

- `before(ctx, call)` at the request's head, on the loop, ahead of its body.
- `around(ctx, next)` the handler, where it runs: in a blocking scope
  that's its task, so it may block too (`call.io`). `next.run()` runs the
  rest of the way.
- `after(ctx, call)` on every answer they send.

An answer sent, or an error returned (answered with its status), stops the
request where it is. Middleware leaves what it found for the handler, one
value per type:

```zig
fn session(ctx: ?*const anyopaque, next: http.Next) !void {
    const db: *const Db = @ptrCast(@alignCast(ctx.?));
    const call = next.call;
    const token = call.request.header("cookie") orelse return error.Unauthorized;
    try call.setLocal(User, try db.userFor(call.io, token)); // may block, off the loop
    return next.run();
}

fn profile(ctx: *http.Context(.{})) !User {
    return ctx.local(User).?.*;
}

const api = try (try router.scope("/api").blocking(io, .{})).with(&.{.{ .ctx = &db, .around = session }});
try api.get("/me", {}, profile);
```

Middleware with state of its own is a type with the hooks it needs, and
`http.Middleware.init(&v)` hands each its `v`:

```zig
const Session = struct {
    db: *Db,
    pub fn around(self: *const Session, next: http.Next) !void { ... }
};
const session: Session = .{ .db = &db };
const api = try router.scope("/api").with(&.{.init(&session)});
```

The built-ins:

```zig
const auth: http.Bearer = .{ .token = opts.token };
const cors: http.Cors = .{ .origins = &.{"https://game.example"} };
const admin = try router.scope("/admin").with(&.{ auth.middleware(), cors.middleware(), http.access_log });
try admin.get("/stats", app, stats);
```

- `http.Bearer`: `Authorization: Bearer <token>`, or 401.
- `http.Cors`: listed origins read the answers, others get 403, and
  preflights are answered. A known path answers OPTIONS with `Allow`.
- `http.RateLimit`: a token bucket per client, or 429 with `Retry-After`;
  every answer has `X-RateLimit-Limit` and `X-RateLimit-Remaining`.
  `.init(gpa, per_second, burst)`, or `.per(gpa, 100, .fromSeconds(3600))`.
  Two in the list hold a request to both, and the headers are the tighter
  one's. With a `key`, a client is who's signed in, wherever from:
  `limit.key = byUser`, returning `http.RateLimit.keyOf(user.id)` or null
  for the address; it then runs around the handler, after the middleware
  that knows the user. An IPv6 client is its `/64` (`ip6_prefix`); past
  `max_clients` busy at once, a new one is turned away rather than
  everyone's bucket starting over.
- `http.SameOrigin`: only the server's own pages change anything, so
  another site's can't act as a visitor whose cookie it rides on (CSRF).
  No token: a browser says where a request is from (`Sec-Fetch-Site`, or
  `Origin` against the host), and a cross-site POST, PUT, PATCH, DELETE or
  WebSocket upgrade is 403. Requests no browser sent pass. `.origins`
  lists other origins to take, `.same_site` sibling subdomains. After
  `Cors` in the list.
- `http.Signer`: [signed links](#signed-links), below.
- `http.access_log`: a line per answer, the client's address first, then
  what it asked, the status, the time it took and its id. `access_log_json`
  writes the same as a JSON object per line.
- `http.RequestId`, `http.Metrics`: [below](#in-production).

Behind a proxy such as routez, list it in `trusted_proxies` (the `Host`'s,
or `http.Server`'s option): a request from it is the client its
`X-Forwarded-For` names, `Request.client`, which the rate limit and the
log use. Anyone else's `X-Forwarded-For` is ignored.

A scope's `limit(n)` takes bodies up to `n` whatever its routes' `Spec`
says, for a limit known at run time.

### Signed links

A route that acts for someone without asking who they are, a download or
an invite, takes only the links the server wrote:

```zig
const signer: http.Signer = .{ .keys = &.{opts.secret} };
const files = try router.scope("/files").with(&.{signer.middleware()});
try files.bind(Api.download, &app, download);

// "/files/7?expires=…&signature=…", good for half an hour.
const link = try signer.target(ctx.arena, Api.download, .{ .params = .{ .id = 7 } }, .{ .prefix = "/files", .expires_in = 1800 });
```

- `signer.sign(arena, "/files/7?as=a.pdf", .{})` signs a target written
  by hand. Any other, or one past its `expires`, is 403. A WebSocket
  route's upgrade goes through the scope too: a signed target is its ticket.
- The signature (HMAC-SHA256) covers the path and query byte for byte,
  not the host: a link holds on every host sharing the key, and a proxy
  that rewrites paths or queries breaks it. `expires` and `signature` are
  the signer's names.
- The first of `keys` signs and any verifies: put a new key first, drop
  the old one once its links have expired.

## In production

```zig
const ids: http.RequestId = .{};
var metrics: http.Metrics = .init(gpa);
defer metrics.deinit(); // after the router's
var ready: http.Readiness = .{};

const api = try router.scope("/api").with(&.{ ids.middleware(), metrics.middleware(), http.access_log });
try router.get("/metrics", &metrics, http.Metrics.serve);
try router.get("/ready", &ready, http.Readiness.serve);
```

- `http.RequestId` gives each request an id, echoed as `X-Request-Id`,
  logged, and the handler's as `ctx.local(http.RequestId.Id)`. One a
  trusted proxy sent is kept, so a request has one id on both; anyone
  else's is replaced. First in the list, so an answer the others send has
  it too.
- `http.Metrics` counts answers and times them, per route (its pattern,
  `/api/users/:id`), method and status; `Metrics.serve` answers
  Prometheus: `http_requests_total` and the
  `http_request_duration_seconds` histogram. It sees what its scopes'
  routes answer: a path no route has is the transport's.
- `http.Readiness.serve` is 200 until `ready.set(false)`, then 503. On the
  way out, turn it off, wait the balancer's interval, then drain:

```zig
ready.set(false);
try io.sleep(.fromSeconds(5), .awake); // the balancer stops sending
api_server.drain(10_000);
```

`zig build test` feeds each of the package's own parsers (queries, forms,
multipart, cookies, `X-Forwarded-For`, routes, `Range` and static paths)
a few thousand mutated inputs; `zig build test --fuzz` keeps going. The
request's head is quic-zig's to parse, and to fuzz.

## Work that blocks

A handler runs on its event loop's thread. A scope's `blocking(io, ...)` runs
its handlers as tasks on a `std.Io` instead, off the loop, where they may
block: a database query, a file read. They do their I/O with `ctx.io`.

```zig
var threaded: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .limited(64) });
defer threaded.deinit(); // after the router's

const api = try router.scope("/api").blocking(threaded.io(), .{ .deadline = .fromSeconds(10) });
try api.get("/users/:id", &app, user);

fn user(app: *App, ctx: *http.Context(.{ .params = struct { id: u64 } })) !User {
    return app.db.fetchUser(ctx.io, ctx.params.id);
}
```

- Each request in flight is a task until its handler returns. One the `Io`
  refuses is 503: with `std.Io.Threaded`, past its `concurrent_limit`.
- A handler is canceled when its client leaves, or when the scope's
  `deadline` passes, which answers 504. Its next `ctx.io` call fails with
  `error.Canceled`, which it returns. Code that never calls into `ctx.io`
  isn't interrupted: a 504 waits for it to return.
- Over HTTP/1.1, quic-zig reads a client closing its connection the way it
  reads one half-closing it, which still gets its answer. The handler there
  runs to its end; only the deadline cuts it short.
- A handler off the loop shares nothing with it: what the loop owns, a
  game's state say, it reaches through `ctx.onLoop(func, args)`, which runs
  `func` on the loop and waits for what it returns. `around` middleware runs
  with the handler; `before` and `after` stay on the loop.

```zig
fn submit(game: *Game, ctx: *http.Context(.{ .body = Score })) !void {
    try game.db.save(ctx.io, ctx.body); // blocks: off the loop
    _ = try ctx.onLoop(Game.rank, .{ game, ctx.body }); // the game's, on the loop
}
```

- On the loop, `ctx.io` is `std.Io.failing`: I/O fails there rather than
  stall the loop.
- The first blocking scope on an `Io` starts a thread that collects and
  cancels its tasks. `router.deinit()` stops it, so the `Io` outlives the
  router.

A scope's `max_running` runs fewer at once than the `Io` takes, one compile
at a time say: `max_waiting` more wait their turn (64 unless it says), the
rest are 503. A wait is canceled as running would be.

### Handlers that only wait

Most handlers that leave the loop don't block a thread, they wait: a
query, a call to another service. Such a handler asks for `io` in its
context, wherever its route is:

```zig
fn user(app: *App, ctx: *http.Context(.{ .io = true, .params = struct { id: u64 } })) !User {
    return app.db.fetchUser(ctx.io, ctx.params.id);
}

try router.get("/users/:id", &app, user);
const server = try http.Server.create(gpa, &router, .{ .port = 8080, .fibers = true });
```

With `fibers`, experimental, it runs as a fiber on the loop's own thread:
a stack of its own, giving the thread back whenever a `ctx.io` call waits.
It costs what a handler on the loop costs, and no thread per request.
Without, give the router an `Io` and it is a task there, as a `blocking`
scope's are: `try router.useIo(threaded.io(), .{})`, before such a route.
A server with neither is `error.RouterHasNoIo`.

- A fiber that computes, or blocks without `ctx.io`, holds every request
  on its loop: that work belongs in a `blocking` scope, which keeps its
  threads whatever the server.
- One worker's fibers and loop handlers share a thread, and a fiber only
  yields in a `ctx.io` call: state touched between two needs no lock. It
  does when the lock is held across a `ctx.io` call, with `workers`, or
  when the handler may run on threads. Lock with `ctx.io`.
- A client leaving cancels it, as above. `useIo`'s `deadline` isn't
  applied to fibers yet.
- With `workers` each has its own fibers, on loops: not with
  `scheduler = .shared`.
- `http.testing.Client` runs them as fibers too when the router has no
  `Io`.

How it works, and why: [DECISIONS/fibers.md](DECISIONS/fibers.md).

## Streams

A blocking handler can answer as it goes: `ctx.stream(status, type)` sends
the head and the headers set so far, then each `write` a piece, waiting
while the client is behind. It ends when the handler returns. An error
from it, or its deadline, cuts the stream off, so the client can tell.

```zig
fn export_(db: *Db, ctx: *http.Context(.{})) !void {
    const out = try ctx.stream(200, "application/x-ndjson");
    var rows = try db.rows(ctx.io);
    while (try rows.next()) |row| try out.writeAll(&.{ row.json, "\n" });
}
```

`stream.writer(&buf)` is a `std.Io.Writer` over it: `print`s and JSON
gather in `buf` and go in one trip when it fills or on `flush`, cheaper
than a trip per small write.

`ctx.events()` is a stream of server-sent events: `send(name, data)`, a
`data:` line per line of `data`, and `comment(text)` to keep a quiet one
alive through proxies. Each holds a blocking task for as long as it's
open, so it suits a few clients each.

A game pushing to many wants no task per client: `ctx.emitter(status, type)`,
from a handler on the loop, is an answer that outlives its handler. The
handler returns at once; the app keeps the `*http.Emitter` and writes to
it from any thread, with `send` or `event(name, data)`, until it calls
`release`, which ends the stream.

```zig
/// The app's own: who is watching, and how they are told.
const Scores = struct {
    io: std.Io, // the app's: on the loop, `ctx.io` is `std.Io.failing`
    mutex: std.Io.Mutex = .init,
    watchers: std.ArrayList(*http.Emitter) = .empty,

    /// GET /scores: the handler only opens the stream and files it.
    fn watch(scores: *Scores, ctx: *http.Context(.{})) !void {
        const emitter = try ctx.emitter(200, "text/event-stream");
        scores.mutex.lockUncancelable(scores.io);
        defer scores.mutex.unlock(scores.io);
        scores.watchers.append(gpa, emitter) catch emitter.release();
    }

    /// Any thread, whenever there is news: the game's own tick, say.
    fn tell(scores: *Scores, json: []const u8) void {
        scores.mutex.lockUncancelable(scores.io);
        defer scores.mutex.unlock(scores.io);
        var i: usize = 0;
        while (i < scores.watchers.items.len) {
            const emitter = scores.watchers.items[i];
            if (emitter.event("score", json)) {
                i += 1;
            } else { // its client left, or fell behind
                emitter.release();
                _ = scores.watchers.swapRemove(i);
            }
        }
    }
};
```

A write is false once the client has left, or was cut off for being
`Emitter.behind_mark` (256 KiB) behind: an emitter never waits for a slow
client. That false is the only notice the app gets, and each emitter is
`release`d exactly once, by whoever holds it. It is the same over
HTTP/1.1 and HTTP/3. With the `.shared` scheduler the write is made from
the calling thread when the connection is idle, so it is as punctual as
that thread is.

This API is expected to change: keeping the list, noticing who left and
releasing each by hand is what every app above repeats
([TODO/streaming.md](TODO/streaming.md)).

## WebSockets

A scope's `ws(pattern, app, H)` is a WebSocket route. The upgrade goes
through the scope's middleware and `H.open`, an ordinary handler (params,
query, `ctx.call` locals) that accepts by returning and refuses with an
error, its status the answer. Then, on the loop:

```zig
const Chat = struct {
    pub fn open(room: *Room, ctx: *http.Context(.{ .params = struct { id: u32 } })) !void {
        if (!room.has(ctx.params.id)) return error.NotFound;
    }
    pub fn ready(room: *Room, ws: *http.WebSocket, call: *http.Call) void { ... }
    pub fn message(room: *Room, ws: *http.WebSocket, data: []const u8, kind: http.WebSocket.Kind) void { ... }
    pub fn close(room: *Room, ws: *http.WebSocket, code: u16, reason: []const u8) void { ... }
};
try (try router.scope("").with(&.{auth.middleware()})).ws("/rooms/:id", &room, Chat);
```

`ready` and `close` may be left out. `ws.data` holds what the app keeps
per socket; `ws.send`, `sendText` and `close` answer it.

An app embedding the `Host` keeps an `http.Sockets` per loop (its
`host.sockets`) and hands upgrades and messages on. Each says whether it
was a route's, so the app's own sockets go on as before:

```zig
pub fn onWsUpgrade(self: *App, req: *quic.event_loop.WsRequest, path: []const u8) void {
    if (!self.host.upgrade(req, path)) self.ownUpgrade(req, path);
}
pub fn onWsMessage(self: *App, ws: *quic.event_loop.WsConn, data: []const u8, kind: http.WebSocket.Kind) void {
    if (!self.host.message(ws, data, kind)) self.ownMessage(ws, data, kind);
}
pub fn onWsClose(self: *App, ws: *quic.event_loop.WsConn, code: u16, reason: []const u8) void {
    if (!self.host.closed(ws, code, reason)) self.ownClose(ws, code, reason);
}
```

## A listener of its own

`http.Server` serves a router on a thread and loop of its own. Plain, it's
HTTP/1.1: a control or admin port beside a game's. With `tls`, it's
quic-zig's server: HTTP/1.1 over TLS and HTTP/3 on one port, WebSockets
included.

```zig
const admin = try http.Server.create(gpa, &router, .{ .address = "127.0.0.1", .port = 4480 });
defer admin.destroy();

const api = try http.Server.create(gpa, &router, .{ .address = "0.0.0.0", .port = 443, .tls = .{
    .cert_path = "certs/server.crt",
    .key_path = "certs/server.key",
} });
defer api.destroy();
api.drain(10_000); // on the way out: no new connections, and stop once those open are done
```

`workers` serves from several threads, HTTP/3 too with `tls`; 0 is one
per core. Handlers then run on all of them at once, so what they share
must be safe for that, and a WebSocket route reaches only its own thread's
sockets.

`scheduler` says how they divide plain HTTP/1.1 connections. `.loops`
keeps each on the thread that took it. `.shared` gives each request to
whichever thread is free, so a slow handler holds up only its own
request, and parks the threads the load doesn't need; a request's steps
may then run on different threads, and WebSockets are all on one thread
more. The default is `.shared` on macOS and `.loops` on Linux.

```zig
const site = try http.Server.create(gpa, &router, .{ .port = 8080, .workers = 0 });
```

## On quic-zig

The handler of a quic-zig server passes its request callbacks on to a
`http.quic.Host`, and the routes answer over HTTP/1.1 and HTTP/3 alike:

```zig
host: http.quic.Host, // .init(gpa, &router)

pub fn onHttpHead(self: *App, ex: *quic.event_loop.Exchange) void {
    self.host.onHttpHead(ex);
}
pub fn onHttpBody(self: *App, ex: *quic.event_loop.Exchange, data: []const u8) void {
    self.host.onHttpBody(ex, data);
}
pub fn onHttpEnd(self: *App, ex: *quic.event_loop.Exchange) void {
    self.host.onHttpEnd(ex);
}
pub fn onHttpGone(self: *App, ex: *quic.event_loop.Exchange) void {
    self.host.onHttpGone(ex);
}
pub fn onHttpWritable(self: *App, ex: *quic.event_loop.Exchange) void {
    self.host.onHttpWritable(ex); // a stream's client caught up
}
pub fn onLoopTurn(self: *App) void {
    self.host.onLoopTurn(); // with `host.fibers`: they run between the loop's turns
}
```

Fibers need `host.fibers`, an `http.quic.LoopFibers` made on the server's
loop before its thread runs it, and quic-zig to run that loop (`run()` or
a pool): a server driven by `tick()` never calls `onLoopTurn`.

A request gets an arena of its own, freed once it's answered, or with an
`http.quic.Pendings` kept per loop (`host.pendings`, as `http.Server` does)
reset and kept for the next request: no allocation per request. Its body,
sized or chunked, is gathered before the handler runs, up to the route's
`.max_body` (64 KiB unless its `Spec` says more); past that it's 413.

## Tests

`http.testing.Client` calls a router's routes through the same `Host` a
server runs, limits included, without a socket. An answer made off the
loop, a blocking scope's, is waited for:

```zig
var client: http.testing.Client = .init(std.testing.allocator, &router);
defer client.deinit();
try std.testing.expectEqual(404, (try client.get("/scores/7")).status);
```

With `.leave = true` the client leaves once its request is sent, which
cancels a blocking handler still running.

`http.testing.Http3` sends one request over HTTP/3 to a server in the
test. `zig build test` runs the package's own, real quic-zig servers'
among them.

## Benchmarks

`bench/run.ts` serves the same routes from http and from `Bun.serve` and
loads both with [oha](https://github.com/hatoo/oha): HTTP/1.1, TLS, and
HTTP/3 given an oha built with it (`OHA_H3`). It reports the server's CPU
per request beside requests/s, which a busy machine skews.

```sh
zig build bench -Doptimize=ReleaseFast && bun bench/run.ts
```

## License

MIT
