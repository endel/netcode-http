//! Handlers that ask for `io`, as fibers on the server's threads
//! (`Server.Options.fibers`): beside each other, canceled, streaming,
//! calling out, over HTTP/3, with workers.

const std = @import("std");
const quic = @import("quic");
const http = @import("../http.zig");
const sys = quic.sys;
const expectEqualStrings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;
const io = std.testing.io;
const support = @import("support.zig");
const fetch = support.fetch;
const bodyOf = support.bodyOf;

const Io = http.Context(.{ .io = true });

const App = struct {
    port: u16 = 0,
    loop_thread: std.atomic.Value(std.Thread.Id) = .init(0),
    fiber_thread: std.atomic.Value(std.Thread.Id) = .init(0),
    started: std.atomic.Value(u32) = .init(0),
    canceled: std.atomic.Value(u32) = .init(0),
    /// The thread each `waits` ran on.
    ran_on: [64]std.atomic.Value(std.Thread.Id) = @splat(.init(0)),
    ran: std.atomic.Value(u32) = .init(0),

    fn onLoop(app: *App, ctx: *http.Context(.{})) !void {
        app.loop_thread.store(std.Thread.getCurrentId(), .release);
        try ctx.text(200, "loop");
    }

    fn waits(app: *App, ctx: *Io) !void {
        try ctx.io.sleep(.fromMilliseconds(100), .awake);
        app.fiber_thread.store(std.Thread.getCurrentId(), .release);
        app.ran_on[app.ran.fetchAdd(1, .acq_rel)].store(std.Thread.getCurrentId(), .release);
        try ctx.text(200, "waited");
    }

    /// Ticks until its client is gone or it's canceled: over HTTP/1.1 a
    /// client that left after its request is only missed at a write.
    fn forever(app: *App, ctx: *Io) !void {
        const s = try ctx.stream(200, "text/plain");
        _ = app.started.fetchAdd(1, .release);
        errdefer _ = app.canceled.fetchAdd(1, .release);
        while (true) {
            try s.write("tick\n");
            try ctx.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    /// Waits without a word: only a cancel ends it.
    fn parked(app: *App, ctx: *Io) !void {
        errdefer _ = app.canceled.fetchAdd(1, .release);
        try ctx.io.sleep(.fromSeconds(60), .awake);
    }

    fn pieces(_: *App, ctx: *Io) !void {
        const s = try ctx.stream(200, "text/plain");
        try s.write("one ");
        try ctx.io.sleep(.fromMilliseconds(5), .awake);
        try s.write("two");
    }

    /// A request of its own to the server it runs in, with `ctx.io`.
    fn calls(app: *App, ctx: *Io) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(app.port) };
        const stream = try address.connect(ctx.io, .{ .mode = .stream });
        defer stream.close(ctx.io);
        var wb: [128]u8 = undefined;
        var w = stream.writer(ctx.io, &wb);
        w.interface.writeAll("GET /loop HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n") catch return w.err.?;
        w.interface.flush() catch return w.err.?;
        var rb: [512]u8 = undefined;
        var r = stream.reader(ctx.io, &rb);
        var got: [512]u8 = undefined;
        const n = r.interface.readSliceShort(&got) catch return r.err.?;
        try ctx.text(200, bodyOf(got[0..n]));
    }

    fn serve(app: *App, router: *http.Router, opts: http.Server.Options) !*http.Server {
        try router.get("/loop", app, onLoop);
        try router.get("/waits", app, waits);
        try router.get("/forever", app, forever);
        try router.get("/pieces", app, pieces);
        try router.get("/calls", app, calls);
        var with = opts;
        with.fibers = true;
        const server = try http.Server.create(gpa, router, with);
        app.port = server.port();
        return server;
    }

    /// How many threads `waits` has run on.
    fn threads(app: *App) usize {
        var n: usize = 0;
        const ran = app.ran.load(.acquire);
        for (app.ran_on[0..ran], 0..) |*id, i| {
            for (app.ran_on[0..i]) |*other| {
                if (other.load(.acquire) == id.load(.acquire)) break;
            } else n += 1;
        }
        return n;
    }
};

const certs: http.Server.Options.Tls = .{
    .cert_path = "../quic-zig/interop/browser/certs/server.crt",
    .key_path = "../quic-zig/interop/browser/certs/server.key",
};

/// `n` requests for `/waits` at once: every one answered, in less than they'd take in turn.
fn waitTogether(port: u16, comptime n: usize) !void {
    var bufs: [n][256]u8 = undefined;
    var lens: [n]usize = @splat(0);
    var threads: [n]std.Thread = undefined;
    const before = sys.nanoTimestamp();
    for (&threads, &bufs, &lens) |*t, *buf, *len| t.* = try std.Thread.spawn(.{}, support.fetchInto, .{ port, get("/waits"), buf, len });
    for (threads) |t| t.join();
    const took_ms = @divFloor(sys.nanoTimestamp() - before, std.time.ns_per_ms);
    for (&bufs, lens) |*buf, len| try expectEqualStrings("waited", bodyOf(buf[0..len]));
    try std.testing.expect(took_ms < n * 100 / 2);
}

fn get(comptime path: []const u8) []const u8 {
    return "GET " ++ path ++ " HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
}

/// Until `value` is `want`, for two seconds at most.
fn reaches(value: *const std.atomic.Value(u32), want: u32) bool {
    for (0..2000) |_| {
        if (value.load(.acquire) == want) return true;
        sys.sleepNs(std.time.ns_per_ms);
    }
    return false;
}

test "fibers: handlers that ask for io wait beside each other, on the server's own thread" {
    var app: App = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const server = try app.serve(&router, .{ .max_connections = 64 });
    defer server.destroy();

    try waitTogether(server.port(), 16);
    try std.testing.expectEqual(1, app.threads());

    var buf: [256]u8 = undefined;
    try expectEqualStrings("loop", bodyOf(try fetch(server.port(), get("/loop"), &buf)));
    try std.testing.expectEqual(app.loop_thread.load(.acquire), app.fiber_thread.load(.acquire));
}

test "fibers: a handler is canceled when its client leaves, and when the server stops" {
    var app: App = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const server = try app.serve(&router, .{});
    var destroyed = false;
    defer if (!destroyed) server.destroy();

    const gone = try support.dial(server.port());
    try (sys.File{ .fd = gone }).writeAll(get("/forever"));
    try std.testing.expect(reaches(&app.started, 1));
    // Reset, not closed: a client that only ends its side still waits for its answer.
    const linger: std.posix.linger = .{ .onoff = 1, .linger = 0 };
    _ = std.c.setsockopt(gone, std.posix.SOL.SOCKET, std.posix.SO.LINGER, &linger, @sizeOf(std.posix.linger));
    sys.close(gone);
    try std.testing.expect(reaches(&app.canceled, 1));

    // The loop went on meanwhile.
    var buf: [256]u8 = undefined;
    try expectEqualStrings("loop", bodyOf(try fetch(server.port(), get("/loop"), &buf)));

    const held = try support.dial(server.port());
    defer sys.close(held);
    try (sys.File{ .fd = held }).writeAll(get("/forever"));
    try std.testing.expect(reaches(&app.started, 2));
    server.destroy();
    destroyed = true;
    try std.testing.expectEqual(2, app.canceled.load(.acquire));
}

test "fibers: a handler streams its answer, and calls out with its io" {
    var app: App = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const server = try app.serve(&router, .{});
    defer server.destroy();

    var buf: [512]u8 = undefined;
    const streamed = try fetch(server.port(), get("/pieces"), &buf);
    try std.testing.expect(std.mem.indexOf(u8, streamed, "one ") != null);
    try std.testing.expect(std.mem.indexOf(u8, streamed, "two") != null);
    try expectEqualStrings("loop", bodyOf(try fetch(server.port(), get("/calls"), &buf)));
}

test "fibers: the testing client runs them too, on its own thread, for a router with no io" {
    var app: App = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/loop", &app, App.onLoop);
    try router.get("/waits", &app, App.waits);
    try router.get("/parked", &app, App.parked);
    try router.get("/pieces", &app, App.pieces);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    try expectEqualStrings("waited", (try c.get("/waits")).body);
    try std.testing.expectEqual(std.Thread.getCurrentId(), app.fiber_thread.load(.acquire));
    try expectEqualStrings("one two", (try c.get("/pieces")).body);
    try expectEqualStrings("loop", (try c.get("/loop")).body);

    try std.testing.expectEqual(null, (try c.request(.GET, "/parked", .{ .leave = true })).status);
    try std.testing.expectEqual(1, app.canceled.load(.acquire));
}

const ClientLoop = struct {
    loop: quic.event_loop.Xev.Loop,
    /// Destroyed once `app` has a handler running, the client still there.
    stops: ?struct { server: *http.Server, app: *App } = null,

    pub fn step(self: *ClientLoop) !void {
        try self.loop.run(.no_wait);
        if (self.stops) |s| if (s.app.started.load(.acquire) == 1) {
            self.stops = null;
            s.server.destroy();
            return error.ServerStopped;
        };
        sys.sleepNs(50 * std.time.ns_per_us);
    }
};

test "fibers: over HTTP/3, canceled when its client leaves and when the server stops" {
    var app: App = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const server = try app.serve(&router, .{ .tls = certs });
    var destroyed = false;
    defer if (!destroyed) server.destroy();
    var client: ClientLoop = .{ .loop = try .init(.{}) };
    defer client.loop.deinit();

    var h3: http.testing.Http3 = .{ .path = "/waits" };
    try h3.fetch(gpa, &client.loop, server.port(), &client);
    try expectEqualStrings("200", &h3.status);
    try expectEqualStrings("waited", h3.text());

    var left: http.testing.Http3 = .{ .path = "/forever", .head_only = true };
    try left.fetch(gpa, &client.loop, server.port(), &client);
    try std.testing.expect(reaches(&app.canceled, 1));

    app.started.store(0, .release);
    client.stops = .{ .server = server, .app = &app };
    destroyed = true;
    var held: http.testing.Http3 = .{ .path = "/forever" };
    held.fetch(gpa, &client.loop, server.port(), &client) catch {};
    try std.testing.expectEqual(null, client.stops);
    try std.testing.expectEqual(2, app.canceled.load(.acquire));
}

test "fibers: with workers, each handler on the loop that took its connection" {
    var app: App = .{};
    var router: http.Router = .init(gpa);
    defer router.deinit();
    {
        const server = try app.serve(&router, .{ .workers = 2, .max_connections = 64 });
        defer server.destroy();
        try waitTogether(server.port(), 16);
        // 16 tasks of a threaded `Io` would be 16 threads.
        try std.testing.expect(app.threads() <= 2);

        var buf: [512]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, try fetch(server.port(), get("/pieces"), &buf), "two") != null);
    }
    {
        const server = try http.Server.create(gpa, &router, .{ .workers = 2, .fibers = true, .tls = certs });
        defer server.destroy();
        var client: ClientLoop = .{ .loop = try .init(.{}) };
        defer client.loop.deinit();
        var h3: http.testing.Http3 = .{ .path = "/waits" };
        try h3.fetch(gpa, &client.loop, server.port(), &client);
        try expectEqualStrings("waited", h3.text());
        try std.testing.expect(app.threads() <= 4);
    }
    try std.testing.expectError(error.FibersNeedLoops, http.Server.create(gpa, &router, .{ .workers = 2, .fibers = true, .scheduler = .shared }));
}
