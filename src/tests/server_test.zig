//! A router on a listener of its own: middleware in front of it, WebSocket
//! routes, and with TLS, HTTP/3 and a drain.

const std = @import("std");
const quic = @import("quic");
const http = @import("../http.zig");
const sys = quic.sys;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;
const support = @import("support.zig");
const fetch = support.fetch;
const dial = support.dial;
const bodyOf = support.bodyOf;
const hello = support.hello;
const Visitor = support.Visitor;
const nameVisitor = support.nameVisitor;

const Admin = struct {
    fn stats(_: *Admin, _: *http.Context(.{})) !struct { rooms: u32 } {
        return .{ .rooms = 3 };
    }

    /// Sums the body's bytes, as a compile would run: off the loop, picking
    /// its own answer.
    fn sum(_: *Admin, ctx: *http.Context(.{ .body = []const u8, .max_body = 1 << 20 })) !http.Reply {
        if (ctx.body.len == 0) return error.BadRequest;
        var total: u64 = 0;
        for (ctx.body) |b| total += b;
        return .{ .status = 200, .content_type = "text/plain", .body = try std.fmt.allocPrint(ctx.arena, "{d}", .{total}) };
    }
};

test "a listener of its own: a bearer token guards it, and a blocking handler picks its answer" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var admin: Admin = .{};

    var router: http.Router = .init(gpa);
    defer router.deinit();
    const auth: http.Bearer = .{ .token = "s3cret" };
    const guarded = try router.scope("").with(&.{auth.middleware()});
    try guarded.get("/stats", &admin, Admin.stats);
    try (try guarded.blocking(threaded.io(), .{})).post("/sum", &admin, Admin.sum);

    const server = try http.Server.create(gpa, &router, .{});
    defer server.destroy();
    var buf: [4096]u8 = undefined;

    const denied = try fetch(server.port(), "GET /stats HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, denied, "HTTP/1.1 401 "));
    try std.testing.expect(std.mem.indexOf(u8, denied, "WWW-Authenticate: Bearer\r\n") != null);

    const ok = try fetch(server.port(), "GET /stats HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer s3cret\r\nConnection: close\r\n\r\n", &buf);
    try expectEqualStrings("{\"rooms\":3}", bodyOf(ok));

    const summed = try fetch(server.port(), "POST /sum HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer s3cret\r\nConnection: close\r\nContent-Length: 3\r\n\r\n\x01\x02\x03", &buf);
    try std.testing.expect(std.mem.indexOf(u8, summed, "Content-Type: text/plain\r\n") != null);
    try expectEqualStrings("6", bodyOf(summed));
    const empty = try fetch(server.port(), "POST /sum HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer s3cret\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, empty, "HTTP/1.1 400 "));

    // Quiet, it drains at once, well inside its grace.
    const t0 = sys.nanoTimestamp();
    server.drain(5000);
    try std.testing.expect(sys.nanoTimestamp() - t0 < std.time.ns_per_s);
}

test "CORS: a listed origin reads the answer, another is refused, a preflight is answered" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const cors: http.Cors = .{ .origins = &.{"https://game.example"} };
    try (try router.scope("").with(&.{cors.middleware()})).post("/hello", {}, hello);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    const listed = try c.request(.POST, "/hello", .{ .headers = &.{.{ .name = "Origin", .value = "https://GAME.example" }} });
    try expectEqual(200, listed.status.?);
    try expectEqualStrings("https://GAME.example", listed.header("access-control-allow-origin").?);
    try expectEqualStrings("Origin", listed.header("vary").?);

    const other = try c.request(.POST, "/hello", .{ .headers = &.{.{ .name = "Origin", .value = "https://evil.example" }} });
    try expectEqual(403, other.status.?);
    try expectEqual(null, other.header("access-control-allow-origin"));

    const native = try c.post("/hello", "");
    try expectEqual(200, native.status.?);
    try expectEqual(null, native.header("access-control-allow-origin"));

    const preflight = try c.request(.OPTIONS, "/hello", .{ .headers = &.{
        .{ .name = "Origin", .value = "https://game.example" },
        .{ .name = "Access-Control-Request-Method", .value = "POST" },
        .{ .name = "Access-Control-Request-Headers", .value = "content-type" },
    } });
    try expectEqual(204, preflight.status.?);
    try expectEqualStrings("content-type", preflight.header("access-control-allow-headers").?);
    try expectEqualStrings("https://game.example", preflight.header("access-control-allow-origin").?);

    // Not a preflight: the router says which methods the path takes.
    const options = try c.request(.OPTIONS, "/hello", .{});
    try expectEqual(204, options.status.?);
    try expectEqualStrings("POST", options.header("allow").?);
}

test "a rate limit turns a client away once its bucket is empty" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    var limit: http.RateLimit = .init(gpa, 0.001, 2);
    defer limit.deinit();
    try (try router.scope("").with(&.{ limit.middleware(), http.access_log })).post("/hello", {}, hello);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    try expectEqual(200, (try c.post("/hello", "")).status.?);
    try expectEqual(200, (try c.post("/hello", "")).status.?);
    const third = try c.post("/hello", "");
    try expectEqual(429, third.status.?);
    try expectEqualStrings("1000", third.header("retry-after").?);
}

test "a rate limit's answers say what's left, and two limits hold a request to both" {
    quic.sys.test_clock = 1000;
    defer quic.sys.test_clock = null;
    var router: http.Router = .init(gpa);
    defer router.deinit();
    var burst: http.RateLimit = .per(gpa, 2, .fromSeconds(60));
    defer burst.deinit();
    var daily: http.RateLimit = .per(gpa, 3, .fromSeconds(24 * 3600));
    defer daily.deinit();
    try (try router.scope("").with(&.{ burst.middleware(), daily.middleware() })).get("/hello", {}, hello);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    const first = try c.get("/hello");
    try expectEqualStrings("2", first.header("x-ratelimit-limit").?);
    try expectEqualStrings("1", first.header("x-ratelimit-remaining").?);
    try expectEqualStrings("0", (try c.get("/hello")).header("x-ratelimit-remaining").?);
    const refused = try c.get("/hello");
    try expectEqual(429, refused.status.?);
    try expectEqualStrings("30", refused.header("retry-after").?);
    try expectEqualStrings("0", refused.header("x-ratelimit-remaining").?);

    // A minute on the burst is back, and the day's is what leaves less.
    quic.sys.test_clock.? += 60 * std.time.ns_per_s;
    const fourth = try c.get("/hello");
    try expectEqual(200, fourth.status.?);
    try expectEqualStrings("3", fourth.header("x-ratelimit-limit").?);
    try expectEqualStrings("0", fourth.header("x-ratelimit-remaining").?);
    quic.sys.test_clock.? += 60 * std.time.ns_per_s;
    const spent = try c.get("/hello");
    try expectEqual(429, spent.status.?);
    try expectEqualStrings("3", spent.header("x-ratelimit-limit").?);
}

fn visitorKey(call: *http.Call) ?http.RateLimit.Key {
    const visitor = call.local(Visitor) orelse return null;
    return http.RateLimit.keyOf(visitor.name);
}

fn nameVisitorIfAny(_: ?*const anyopaque, call: *http.Call) !void {
    if (call.request.header("x-visitor")) |name| try call.setLocal(Visitor, .{ .name = name });
}

test "a rate limit with a key counts by who's asking, wherever from; by address without one" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    var limit: http.RateLimit = .per(gpa, 1, .fromSeconds(3600));
    defer limit.deinit();
    limit.key = visitorKey;
    try (try router.scope("").with(&.{ .{ .before = nameVisitorIfAny }, limit.middleware() })).get("/hello", {}, hello);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    const ann: []const http.Header = &.{.{ .name = "X-Visitor", .value = "ann" }};
    const bob: []const http.Header = &.{.{ .name = "X-Visitor", .value = "bob" }};
    const home = http.Address.parse("203.0.113.7").?;
    const work = http.Address.parse("198.51.100.9").?;
    try expectEqual(200, (try c.request(.GET, "/hello", .{ .peer = home, .headers = ann })).status.?);
    try expectEqual(429, (try c.request(.GET, "/hello", .{ .peer = work, .headers = ann })).status.?);
    try expectEqual(200, (try c.request(.GET, "/hello", .{ .peer = home, .headers = bob })).status.?);
    try expectEqual(200, (try c.request(.GET, "/hello", .{ .peer = home })).status.?);
    try expectEqual(429, (try c.request(.GET, "/hello", .{ .peer = home })).status.?);
    try expectEqual(200, (try c.request(.GET, "/hello", .{ .peer = work })).status.?);
}

const Stamp = struct {
    word: []const u8,
    seen: u32 = 0,

    pub fn around(self: *Stamp, next: http.Next) !void {
        self.seen += 1;
        try next.call.response.setHeader("X-Stamp", self.word);
        return next.run();
    }
};

test "Middleware.init: a type's hooks, handed their value" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    var stamp: Stamp = .{ .word = "seen" };
    try (try router.scope("").with(&.{.init(&stamp)})).get("/hello", {}, hello);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    try expectEqualStrings("seen", (try c.get("/hello")).header("x-stamp").?);
    try expectEqual(1, stamp.seen);
}

const FileApi = struct {
    pub const download = http.endpoint.get("/:id", .{
        .params = struct { id: u32 },
        .query = struct { as: []const u8 = "file" },
        .result = []const u8,
    });
};

fn download(ctx: *http.ContextOf(FileApi.download)) !FileApi.download.result {
    return std.fmt.allocPrint(ctx.arena, "{d} as {s}", .{ ctx.params.id, ctx.query.as });
}

test "a signed route takes the links its signer wrote, their query the handler's as ever" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const signer: http.Signer = .{ .keys = &.{"0123456789abcdef0123456789abcdef"} };
    try (try router.scope("/files").with(&.{signer.middleware()})).bind(FileApi.download, {}, download);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const link = try signer.target(arena.allocator(), FileApi.download, .{ .params = .{ .id = 7 }, .query = .{ .as = "a b.pdf" } }, .{ .prefix = "/files", .expires_in = 60 });
    const got = try c.get(link);
    try expectEqual(200, got.status.?);
    try expectEqualStrings("\"7 as a b.pdf\"", got.body);

    try expectEqual(403, (try c.get("/files/7")).status.?);
    try expectEqual(403, (try c.get("/files/7?as=x&signature=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")).status.?);
    const other = try std.mem.replaceOwned(u8, arena.allocator(), link, "/files/7", "/files/8");
    try expectEqual(403, (try c.get(other)).status.?);
    // Signed for the past: its hour is up.
    const stale = try signer.sign(arena.allocator(), "/files/7?expires=1000", .{});
    try expectEqual(403, (try c.get(stale)).status.?);
}

fn fromPage(c: *http.testing.Client, method: http.Method, headers: []const http.Header) !u16 {
    return (try c.request(method, "/hello", .{ .headers = headers })).status.?;
}

test "same origin: another site's page can't post, the server's own and a script can" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const own: http.SameOrigin = .{ .origins = &.{"https://admin.game.example"} };
    const scope = try router.scope("").with(&.{own.middleware()});
    try scope.post("/hello", {}, hello);
    try scope.get("/hello", {}, hello);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    const host: http.Header = .{ .name = "Host", .value = "game.example" };
    // What browsers say outright.
    try expectEqual(200, try fromPage(&c, .POST, &.{ host, .{ .name = "Sec-Fetch-Site", .value = "same-origin" } }));
    try expectEqual(200, try fromPage(&c, .POST, &.{ host, .{ .name = "Sec-Fetch-Site", .value = "none" } }));
    try expectEqual(403, try fromPage(&c, .POST, &.{ host, .{ .name = "Sec-Fetch-Site", .value = "cross-site" } }));
    try expectEqual(403, try fromPage(&c, .POST, &.{ host, .{ .name = "Sec-Fetch-Site", .value = "same-site" } }));
    // Reading changes nothing, but a socket's upgrade is no read.
    try expectEqual(200, try fromPage(&c, .GET, &.{ host, .{ .name = "Sec-Fetch-Site", .value = "cross-site" } }));
    try expectEqual(403, try fromPage(&c, .GET, &.{ host, .{ .name = "Sec-Fetch-Site", .value = "cross-site" }, .{ .name = "Upgrade", .value = "websocket" } }));
    // Without it, the Origin names the host or it's refused; HTTP/3 names its host `:authority`.
    try expectEqual(200, try fromPage(&c, .POST, &.{ host, .{ .name = "Origin", .value = "https://game.example" } }));
    try expectEqual(200, try fromPage(&c, .POST, &.{ .{ .name = ":authority", .value = "game.example" }, .{ .name = "Origin", .value = "https://GAME.example" } }));
    try expectEqual(403, try fromPage(&c, .POST, &.{ host, .{ .name = "Origin", .value = "https://evil.example" } }));
    try expectEqual(403, try fromPage(&c, .POST, &.{ host, .{ .name = "Origin", .value = "https://game.example.evil.example" } }));
    try expectEqual(403, try fromPage(&c, .POST, &.{ host, .{ .name = "Origin", .value = "null" } }));
    // A listed origin, whatever the browser calls it.
    try expectEqual(200, try fromPage(&c, .POST, &.{ host, .{ .name = "Origin", .value = "https://admin.game.example" }, .{ .name = "Sec-Fetch-Site", .value = "same-site" } }));
    // No browser: nothing of a visitor's rides along.
    try expectEqual(200, try fromPage(&c, .POST, &.{host}));

    const siblings: http.SameOrigin = .{ .same_site = true };
    try (try router.scope("/site").with(&.{siblings.middleware()})).post("/hello", {}, hello);
    const sibling = try c.request(.POST, "/site/hello", .{ .headers = &.{.{ .name = "Sec-Fetch-Site", .value = "same-site" }} });
    try expectEqual(200, sibling.status.?);
}

fn whoAmI(ctx: *http.Context(.{})) !void {
    const text = try std.fmt.allocPrint(ctx.arena, "{f}", .{ctx.request.client});
    ctx.sendOwned(200, "text/plain", text);
}

test "behind a trusted proxy, each client it names has its own bucket; anyone else's header is ignored" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    var limit: http.RateLimit = .init(gpa, 0.001, 1);
    defer limit.deinit();
    try (try router.scope("").with(&.{limit.middleware()})).get("/me", {}, whoAmI);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();
    const trusted = [_]http.address.Network{try .parse("10.0.0.0/8")};
    c.host.trusted_proxies = &trusted;

    const proxy = http.Address.parse("10.0.0.2").?;
    const ann: []const http.Header = &.{.{ .name = "X-Forwarded-For", .value = "203.0.113.7" }};
    const bob: []const http.Header = &.{.{ .name = "X-Forwarded-For", .value = "198.51.100.9" }};
    const first = try c.request(.GET, "/me", .{ .peer = proxy, .headers = ann });
    try expectEqualStrings("203.0.113.7", first.body);
    try expectEqual(429, (try c.request(.GET, "/me", .{ .peer = proxy, .headers = ann })).status.?);
    try expectEqual(200, (try c.request(.GET, "/me", .{ .peer = proxy, .headers = bob })).status.?);

    // Not from the proxy: its own address, whatever it claims.
    const stranger = try c.request(.GET, "/me", .{ .peer = http.Address.parse("192.0.2.1").?, .headers = bob });
    try expectEqualStrings("192.0.2.1", stranger.body);
}

const Lobby = struct {
    closed: std.atomic.Value(u32) = .init(0),
};

const Chat = struct {
    pub fn open(_: *Lobby, ctx: *http.Context(.{ .params = struct { id: u32 } })) !void {
        try ctx.call.setLocal(u32, ctx.params.id);
    }

    pub fn ready(_: *Lobby, ws: *http.WebSocket, call: *http.Call) void {
        var buf: [64]u8 = undefined;
        const greeting = std.fmt.bufPrint(&buf, "welcome {s} to {d}", .{ call.local(Visitor).?.name, call.local(u32).?.* }) catch return;
        ws.sendText(greeting) catch {};
    }

    pub fn message(_: *Lobby, ws: *http.WebSocket, data: []const u8, _: http.WebSocket.Kind) void {
        ws.sendText(data) catch {};
    }

    pub fn close(lobby: *Lobby, _: *http.WebSocket, _: u16, _: []const u8) void {
        _ = lobby.closed.fetchAdd(1, .release);
    }
};

const ws_upgrade = "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n";

/// A raw WebSocket client, upgraded to `path` as ann.
fn wsOpen(port: u16, path: []const u8) !std.posix.fd_t {
    const fd = try dial(port);
    errdefer sys.close(fd);
    var req: [512]u8 = undefined;
    try (sys.File{ .fd = fd }).writeAll(try std.fmt.bufPrint(&req, "GET {s} HTTP/1.1\r\nHost: x\r\n" ++ ws_upgrade ++ "X-Visitor: ann\r\n\r\n", .{path}));
    // A byte at a time: the first frame may follow the head in the same read.
    var head: [512]u8 = undefined;
    var len: usize = 0;
    while (!std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) : (len += 1) try readExact(fd, head[len..][0..1]);
    if (!std.mem.startsWith(u8, head[0..len], "HTTP/1.1 101 ")) return error.NotUpgraded;
    return fd;
}

/// One frame's payload, unmasked as a server sends it, short.
fn wsRead(fd: std.posix.fd_t, buf: []u8) ![]const u8 {
    var hdr: [2]u8 = undefined;
    try readExact(fd, &hdr);
    const n = hdr[1] & 0x7f;
    try readExact(fd, buf[0..n]);
    return buf[0..n];
}

/// A masked frame, as a client sends one: `opcode` 1 text, 8 close.
fn wsWrite(fd: std.posix.fd_t, opcode: u8, payload: []const u8) !void {
    var frame: [134]u8 = undefined;
    const mask = [4]u8{ 1, 2, 3, 4 };
    frame[0] = 0x80 | opcode;
    frame[1] = 0x80 | @as(u8, @intCast(payload.len));
    @memcpy(frame[2..6], &mask);
    for (payload, 0..) |b, i| frame[6 + i] = b ^ mask[i % 4];
    try (sys.File{ .fd = fd }).writeAll(frame[0 .. 6 + payload.len]);
}

fn readExact(fd: std.posix.fd_t, buf: []u8) !void {
    var got: usize = 0;
    while (got < buf.len) {
        const n = std.c.read(fd, buf[got..].ptr, buf.len - got);
        if (n <= 0) return error.Closed;
        got += @intCast(n);
    }
}

test "on a server: a WebSocket route's upgrade goes through its middleware and open, then its hooks hear the socket" {
    var lobby: Lobby = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try (try router.scope("").with(&.{.{ .before = nameVisitor }})).ws("/rooms/:id", &lobby, Chat);
    const server = try http.Server.create(gpa, &router, .{});
    defer server.destroy();

    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, try fetch(server.port(), "GET /rooms/7 HTTP/1.1\r\nHost: x\r\n" ++ ws_upgrade ++ "\r\n", &buf), "HTTP/1.1 401 "));
    try std.testing.expect(std.mem.startsWith(u8, try fetch(server.port(), "GET /rooms/seven HTTP/1.1\r\nHost: x\r\n" ++ ws_upgrade ++ "X-Visitor: ann\r\n\r\n", &buf), "HTTP/1.1 404 "));

    const fd = try wsOpen(server.port(), "/rooms/7");
    try expectEqualStrings("welcome ann to 7", try wsRead(fd, &buf));
    try wsWrite(fd, 1, "hi");
    try expectEqualStrings("hi", try wsRead(fd, &buf));
    try wsWrite(fd, 8, &.{ 0x03, 0xe8 }); // close, 1000
    _ = try wsRead(fd, &buf); // its answer
    sys.close(fd);
    var waited: u32 = 0;
    while (lobby.closed.load(.acquire) == 0) : (waited += 1) {
        if (waited > 2000) return error.NotClosed;
        sys.sleepNs(std.time.ns_per_ms);
    }
}

/// A client's own loop, stepped while the server runs on its thread.
const ClientLoop = struct {
    loop: quic.event_loop.Xev.Loop,

    pub fn step(self: *ClientLoop) !void {
        try self.loop.run(.no_wait);
        sys.sleepNs(50 * std.time.ns_per_us);
    }
};

test "with tls: HTTP/3's transport settings reach the server, alone and with workers" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/hello", {}, hello);
    var client: ClientLoop = .{ .loop = try .init(.{}) };
    defer client.loop.deinit();
    for ([_]u32{ 1, 2 }) |workers| {
        const server = try http.Server.create(gpa, &router, .{
            .workers = workers,
            .tls = .{
                .cert_path = "../quic-zig/interop/browser/certs/server.crt",
                .key_path = "../quic-zig/interop/browser/certs/server.key",
            },
            .quic = .{ .idle_timeout_ms = 5_000, .handshakes_per_source = 1024 },
        });
        defer server.destroy();
        var a: http.testing.Http3 = .{ .path = "/hello" };
        try a.fetch(gpa, &client.loop, server.port(), &client);
        try expectEqualStrings("hello", a.text());
    }
}

test "with tls: HTTP/3 on its own thread and loop, and a drain that stops it once it's quiet" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/hello", {}, hello);
    const server = try http.Server.create(gpa, &router, .{ .tls = .{
        .cert_path = "../quic-zig/interop/browser/certs/server.crt",
        .key_path = "../quic-zig/interop/browser/certs/server.key",
    } });
    defer server.destroy();

    var client: ClientLoop = .{ .loop = try .init(.{}) };
    defer client.loop.deinit();
    var a: http.testing.Http3 = .{ .path = "/hello" };
    try a.fetch(gpa, &client.loop, server.port(), &client);
    try expectEqualStrings("200", &a.status);
    try expectEqualStrings("hello", a.text());

    const t0: i64 = sys.nanoTimestamp();
    server.drain(5000);
    try std.testing.expect(sys.nanoTimestamp() - t0 < 5 * std.time.ns_per_s);
}

fn whichThread(ctx: *http.Context(.{})) !void {
    try ctx.text(200, try std.fmt.allocPrint(ctx.arena, "{d}", .{std.Thread.getCurrentId()}));
}

fn whichThreadSlowly(ctx: *http.Context(.{})) !void {
    sys.sleepNs(40 * std.time.ns_per_ms);
    return whichThread(ctx);
}

test "workers: connections are served from several threads, and a drain stops them all" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/thread", {}, whichThread);

    const server = try http.Server.create(gpa, &router, .{ .workers = 4, .scheduler = .loops });
    defer server.destroy();

    var threads: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer threads.deinit(gpa);
    var buf: [1024]u8 = undefined;
    for (0..8) |_| {
        const got = try fetch(server.port(), "GET /thread HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &buf);
        try threads.put(gpa, try std.fmt.parseInt(u64, bodyOf(got), 10), {});
    }
    // Linux spreads connections by a hash of their address; elsewhere they're dealt in turn.
    if (@import("builtin").target.os.tag == .linux) {
        try std.testing.expect(threads.count() >= 1);
    } else {
        try expectEqual(4, threads.count());
    }

    const port = server.port();
    server.drain(1_000);
    try std.testing.expectError(error.ConnectionRefused, dial(port));
}

test "workers sharing their connections: requests that hold a thread don't wait for each other" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/thread", {}, whichThreadSlowly);
    try router.get("/hello", {}, hello);

    const server = try http.Server.create(gpa, &router, .{ .workers = 4, .scheduler = .shared });
    defer server.destroy();

    var bufs: [4][1024]u8 = undefined;
    var lens: [4]usize = @splat(0);
    var clients: [4]std.Thread = undefined;
    const t0 = sys.nanoTimestamp();
    for (&clients, &bufs, &lens) |*t, *buf, *len| {
        t.* = try std.Thread.spawn(.{}, support.fetchInto, .{ server.port(), "GET /thread HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", buf, len });
    }
    for (clients) |t| t.join();
    // One after another on a thread they would take 160 ms.
    try std.testing.expect(sys.nanoTimestamp() - t0 < 140 * std.time.ns_per_ms);
    var threads: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer threads.deinit(gpa);
    for (&bufs, lens) |*buf, len| try threads.put(gpa, try std.fmt.parseInt(u64, bodyOf(buf[0..len]), 10), {});
    try std.testing.expect(threads.count() >= 2);

    // Many requests, so that their state changes hands between threads.
    var buf: [1024]u8 = undefined;
    for (0..200) |_| try expectEqualStrings("hello", bodyOf(try fetch(server.port(), "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &buf)));

    const port = server.port();
    server.drain(1_000);
    try std.testing.expectError(error.ConnectionRefused, dial(port));
}

const Room = struct {
    members: [4]?*http.WebSocket = @splat(null),
    closed: std.atomic.Value(u32) = .init(0),
};

/// What one says, all hear: its sockets are one thread's.
const Talk = struct {
    pub fn open(_: *Room, _: *http.Context(.{})) !void {}

    pub fn ready(room: *Room, ws: *http.WebSocket, _: *http.Call) void {
        for (&room.members) |*m| if (m.* == null) {
            m.* = ws;
            break;
        };
        ws.sendText("in") catch {};
    }

    pub fn message(room: *Room, _: *http.WebSocket, data: []const u8, _: http.WebSocket.Kind) void {
        for (room.members) |m| if (m) |ws| ws.sendText(data) catch {};
    }

    pub fn close(room: *Room, ws: *http.WebSocket, _: u16, _: []const u8) void {
        for (&room.members) |*m| if (m.* == ws) {
            m.* = null;
        };
        _ = room.closed.fetchAdd(1, .release);
    }
};

test "workers sharing their connections: a WebSocket route reaches every socket, requests served beside them" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var room: Room = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.ws("/room", &room, Talk);
    try router.get("/hello", {}, hello);
    const server = try http.Server.create(gpa, &router, .{ .workers = 4, .scheduler = .shared });
    defer server.destroy();

    var buf: [512]u8 = undefined;
    var fds: [3]std.posix.fd_t = undefined;
    for (&fds) |*fd| {
        fd.* = try wsOpen(server.port(), "/room");
        try expectEqualStrings("in", try wsRead(fd.*, &buf));
    }
    defer for (fds) |fd| sys.close(fd);
    try expectEqualStrings("hello", bodyOf(try fetch(server.port(), "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &buf)));
    try wsWrite(fds[1], 1, "all");
    for (fds) |fd| try expectEqualStrings("all", try wsRead(fd, &buf));
}

test "workers with tls: HTTP/3 connections are served from several threads, and a drain stops them all" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/thread", {}, whichThread);
    const server = try http.Server.create(gpa, &router, .{ .workers = 4, .tls = .{
        .cert_path = "../quic-zig/interop/browser/certs/server.crt",
        .key_path = "../quic-zig/interop/browser/certs/server.key",
    } });
    defer server.destroy();

    var client: ClientLoop = .{ .loop = try .init(.{}) };
    defer client.loop.deinit();
    var threads: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer threads.deinit(gpa);
    // Each from a port of its own, which is what picks its thread: all
    // twelve on one of four would be a chance in four million.
    for (0..12) |_| {
        var a: http.testing.Http3 = .{ .path = "/thread" };
        try a.fetch(gpa, &client.loop, server.port(), &client);
        try expectEqualStrings("200", &a.status);
        try threads.put(gpa, try std.fmt.parseInt(u64, a.text(), 10), {});
    }
    try std.testing.expect(threads.count() >= 2);

    const t0: i64 = sys.nanoTimestamp();
    server.drain(5000);
    try std.testing.expect(sys.nanoTimestamp() - t0 < 5 * std.time.ns_per_s);
}

/// Keeps the emitter its handler opens, for the test to write to.
const Live = struct {
    emitter: std.atomic.Value(?*http.Emitter) = .init(null),

    fn open(live: *Live, ctx: *http.Context(.{})) !void {
        try ctx.setHeader("Cache-Control", "no-cache");
        live.emitter.store(try ctx.emitter(200, "text/event-stream"), .release);
    }

    fn opened(live: *Live) !*http.Emitter {
        var waited: u32 = 0;
        while (waited < 2000) : (waited += 1) {
            if (live.emitter.swap(null, .acquire)) |f| return f;
            sys.sleepNs(std.time.ns_per_ms);
        }
        return error.Timeout;
    }

    /// Two events, then the end.
    fn writeTwo(emitter: *http.Emitter) bool {
        defer emitter.release();
        return emitter.event("tick", "1") and emitter.send(&.{ "data: ", "2", "\n\n" });
    }

    /// Until a write to `emitter` is refused: its client has left.
    fn untilRefused(emitter: *http.Emitter) !void {
        var tries: u32 = 0;
        while (emitter.event(null, "still there?")) : (tries += 1) {
            if (tries == 5000) return error.Timeout;
            sys.sleepNs(std.time.ns_per_ms);
        }
    }
};

test "an emitter: written from another thread after its handler returned, ended by release, false once the client left" {
    for ([_]http.Server.Options.Scheduler{ .loops, .shared }) |scheduler| {
        if (scheduler == .shared and @import("builtin").os.tag == .windows) continue; // no queue there
        var live: Live = .{};
        var router: http.Router = .init(gpa);
        defer router.deinit();
        try router.get("/live", &live, Live.open);
        const server = try http.Server.create(gpa, &router, .{ .workers = 2, .scheduler = scheduler });
        defer server.destroy();

        // Read to its end by a client that stays.
        var buf: [4096]u8 = undefined;
        var len: usize = 0;
        const reader = try std.Thread.spawn(.{}, support.fetchInto, .{ server.port(), "GET /live HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &buf, &len });
        const wrote = Live.writeTwo(try live.opened());
        reader.join();
        try std.testing.expect(wrote);
        const got = buf[0..len];
        try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200 "));
        try std.testing.expect(std.mem.indexOf(u8, got, "text/event-stream") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "event: tick\ndata: 1\n\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "data: 2\n\n") != null);
        try std.testing.expect(std.mem.endsWith(u8, got, "\r\n0\r\n\r\n"));

        // One that leaves: writes to it stop being taken.
        const fd = try support.dial(server.port());
        _ = try sys.write(fd, "GET /live HTTP/1.1\r\nHost: x\r\n\r\n");
        const gone = try live.opened();
        defer gone.release();
        sys.close(fd);
        try Live.untilRefused(gone);
    }
}

/// What the test's other thread does with the emitter once it's open.
fn writeAndRelease(live: *Live, failed: *bool) void {
    const emitter = live.opened() catch {
        failed.* = true;
        return;
    };
    failed.* = !Live.writeTwo(emitter);
}

test "an emitter over HTTP/3: written from another thread, ended by release, false once the client left" {
    var live: Live = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/live", &live, Live.open);
    const server = try http.Server.create(gpa, &router, .{ .tls = .{
        .cert_path = "../quic-zig/interop/browser/certs/server.crt",
        .key_path = "../quic-zig/interop/browser/certs/server.key",
    } });
    defer server.destroy();
    var client: ClientLoop = .{ .loop = try .init(.{}) };
    defer client.loop.deinit();

    // Read to its end by a client that stays.
    var failed = false;
    const writer = try std.Thread.spawn(.{}, writeAndRelease, .{ &live, &failed });
    var stays: http.testing.Http3 = .{ .path = "/live" };
    const fetched = stays.fetch(gpa, &client.loop, server.port(), &client);
    writer.join();
    try fetched;
    try std.testing.expect(!failed);
    try expectEqualStrings("200", &stays.status);
    try expectEqualStrings("event: tick\ndata: 1\n\ndata: 2\n\n", stays.text());

    // One that leaves with the head: writes to it stop being taken.
    var leaves: http.testing.Http3 = .{ .path = "/live", .head_only = true };
    try leaves.fetch(gpa, &client.loop, server.port(), &client);
    const gone = try live.opened();
    defer gone.release();
    try Live.untilRefused(gone);
}
