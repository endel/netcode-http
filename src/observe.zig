//! Seeing what a server does: an id per request, counts and latencies per
//! route, a line per answer, and whether it's taking traffic.
//!
//! ```zig
//! const ids: http.RequestId = .{};
//! var metrics: http.Metrics = .init(gpa);
//! var ready: http.Readiness = .{};
//! const api = try router.scope("/api").with(&.{ ids.middleware(), metrics.middleware(), http.access_log });
//! try router.get("/metrics", &metrics, http.Metrics.serve);
//! try router.get("/ready", &ready, http.Readiness.serve);
//! ```

const std = @import("std");
const sys = @import("quic").sys;
const context = @import("context.zig");
const Middleware = @import("middleware.zig").Middleware;
const Call = context.Call;

/// When a request's head came, by the first middleware here that asked.
const Started = struct { ns: i64 };

fn stamp(_: ?*const anyopaque, call: *Call) !void {
    if (call.local(Started) == null) try call.setLocal(Started, .{ .ns = sys.nanoTimestamp() });
}

/// Nanoseconds since `stamp`; null when the answer came before it ran.
fn elapsed(call: *const Call) ?u64 {
    const started = call.local(Started) orelse return null;
    return @intCast(@max(0, sys.nanoTimestamp() - started.ns));
}

/// An id per request, echoed on its answer and left for the handler and the
/// log (`ctx.local(http.RequestId.Id)`). A trusted proxy's is kept
/// (`trusted_proxies`), so one id follows a request through both; anyone
/// else's is replaced. First in a scope's middleware: an answer the ones
/// before it send has none.
pub const RequestId = struct {
    /// Read from a trusted proxy's request, and set on every answer.
    header: []const u8 = "X-Request-Id",

    pub const Id = struct { text: []const u8 };

    /// What a proxy's id may be: it goes into logs and a header as it came.
    const max_len = 128;

    pub fn middleware(self: *const RequestId) Middleware {
        return .{ .ctx = self, .before = take, .after = echo };
    }

    fn take(ctx: ?*const anyopaque, call: *Call) !void {
        const self: *const RequestId = @ptrCast(@alignCast(ctx.?));
        const given = if (call.request.from_proxy) call.request.header(self.header) else null;
        try call.setLocal(Id, .{ .text = if (given != null and usable(given.?)) given.? else try fresh(call.response.arena) });
    }

    fn echo(ctx: ?*const anyopaque, call: *Call) void {
        const self: *const RequestId = @ptrCast(@alignCast(ctx.?));
        const id = call.local(Id) orelse return;
        call.response.setHeader(self.header, id.text) catch {};
    }

    fn usable(id: []const u8) bool {
        if (id.len == 0 or id.len > max_len) return false;
        for (id) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', ':', '/', '+', '=' => {},
            else => return false,
        };
        return true;
    }

    /// Random once per process, then counted: unique without a syscall apiece.
    var prefix: std.atomic.Value(u32) = .init(0);
    var count: std.atomic.Value(u64) = .init(0);

    fn fresh(arena: std.mem.Allocator) ![]const u8 {
        var mine = prefix.load(.monotonic);
        if (mine == 0) {
            mine = sys.randomInt(u32) | 1;
            mine = prefix.cmpxchgStrong(0, mine, .monotonic, .monotonic) orelse mine;
        }
        return std.fmt.allocPrint(arena, "{x:0>8}-{x}", .{ mine, count.fetchAdd(1, .monotonic) + 1 });
    }
};

/// Requests answered and how long they took, per route, method and status,
/// for Prometheus to scrape: `try router.get("/metrics", &metrics,
/// http.Metrics.serve)`. A route is its pattern (`/users/:id`), so the
/// series stay as few as the routes. Any thread. It outlives the routers
/// whose scopes have it, and they outlive its last scrape.
///
/// It counts what its scopes' routes answer. A request no route has is the
/// transport's to answer and to count, and one whose client left before
/// its answer isn't counted.
pub const Metrics = struct {
    gpa: std.mem.Allocator,
    locked: std.atomic.Value(bool) = .init(false),
    series: std.ArrayHashMapUnmanaged(Key, Series, KeyContext, true) = .empty,

    /// The histogram's upper bounds, in seconds.
    pub const bounds = [_]f64{ 0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 };

    const Key = struct { route: []const u8, method: context.Method, status: u16 };

    const KeyContext = struct {
        pub fn hash(_: KeyContext, k: Key) u32 {
            return @truncate(std.hash.Wyhash.hash(@as(u64, k.status) << 8 | @backingInt(k.method), k.route));
        }
        pub fn eql(_: KeyContext, a: Key, b: Key, _: usize) bool {
            return a.status == b.status and a.method == b.method and std.mem.eql(u8, a.route, b.route);
        }
    };

    const Series = struct {
        count: u64 = 0,
        sum_ns: u64 = 0,
        /// Answers within each bound and not the one before; the last, past them all.
        within: [bounds.len + 1]u64 = @splat(0),
    };

    pub fn init(gpa: std.mem.Allocator) Metrics {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Metrics) void {
        self.series.deinit(self.gpa);
    }

    pub fn middleware(self: *Metrics) Middleware {
        return .{ .ctx = self, .before = stamp, .after = record };
    }

    fn record(ctx: ?*const anyopaque, call: *Call) void {
        const self: *Metrics = @ptrCast(@alignCast(@constCast(ctx.?)));
        self.add(.{ .route = call.route, .method = call.request.method, .status = call.response.status }, elapsed(call) orelse 0);
    }

    fn add(self: *Metrics, key: Key, ns: u64) void {
        var bucket: usize = bounds.len;
        for (bounds, 0..) |b, i| if (ns <= @as(u64, @intFromFloat(b * std.time.ns_per_s))) {
            bucket = i;
            break;
        };
        self.lock();
        defer self.unlock();
        const s = self.series.getOrPutValue(self.gpa, key, .{}) catch return;
        s.value_ptr.count += 1;
        s.value_ptr.sum_ns += ns;
        s.value_ptr.within[bucket] += 1;
    }

    fn lock(self: *Metrics) void {
        var spins: u32 = 0;
        while (self.locked.swap(true, .acquire)) : (spins += 1) {
            // The holder may be growing the map: let it run.
            if (spins % 64 == 63) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Metrics) void {
        self.locked.store(false, .release);
    }

    /// The route that answers a scrape, in Prometheus' text format.
    pub fn serve(self: *Metrics, ctx: *context.Context(.{})) !void {
        var out: std.Io.Writer.Allocating = .init(ctx.arena);
        self.write(ctx.arena, &out.writer) catch return error.OutOfMemory;
        ctx.sendOwned(200, "text/plain; version=0.0.4; charset=utf-8", out.written());
    }

    /// What `serve` answers with. `arena` holds a copy of the counts while
    /// they're written, so no request waits on `w`.
    pub fn write(self: *Metrics, arena: std.mem.Allocator, w: *std.Io.Writer) !void {
        self.lock();
        const keys = arena.dupe(Key, self.series.keys());
        const all = arena.dupe(Series, self.series.values());
        self.unlock();
        const ks = try keys;
        const vs = try all;

        try w.writeAll("# HELP http_requests_total Requests answered.\n# TYPE http_requests_total counter\n");
        for (ks, vs) |k, s| {
            try w.writeAll("http_requests_total{");
            try labels(w, k);
            try w.print("}} {d}\n", .{s.count});
        }
        try w.writeAll("# HELP http_request_duration_seconds From a request's head to its answer's.\n# TYPE http_request_duration_seconds histogram\n");
        for (ks, vs) |k, s| {
            var below: u64 = 0;
            for (bounds, s.within[0..bounds.len]) |b, n| {
                below += n;
                try w.writeAll("http_request_duration_seconds_bucket{");
                try labels(w, k);
                try w.print(",le=\"{d}\"}} {d}\n", .{ b, below });
            }
            try w.writeAll("http_request_duration_seconds_bucket{");
            try labels(w, k);
            try w.print(",le=\"+Inf\"}} {d}\nhttp_request_duration_seconds_sum{{", .{s.count});
            try labels(w, k);
            try w.print("}} {d}\nhttp_request_duration_seconds_count{{", .{@as(f64, @floatFromInt(s.sum_ns)) / std.time.ns_per_s});
            try labels(w, k);
            try w.print("}} {d}\n", .{s.count});
        }
    }

    fn labels(w: *std.Io.Writer, k: Key) !void {
        try w.writeAll("route=\"");
        for (k.route) |c| switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            else => try w.writeByte(c),
        };
        try w.print("\",method=\"{t}\",status=\"{d}\"", .{ k.method, k.status });
    }
};

/// Whether the server takes traffic, as a route a load balancer asks:
/// `try router.get("/ready", &ready, http.Readiness.serve)` answers 200
/// until `set(false)`, then 503. Any thread.
///
/// On the way out: turn it off, give the balancer its interval to notice,
/// then `Server.drain`. A drain alone closes the idle connections a
/// balancer would have asked over, so it hears a refusal, not a 503.
pub const Readiness = struct {
    ready: std.atomic.Value(bool) = .init(true),

    pub fn set(self: *Readiness, ready: bool) void {
        self.ready.store(ready, .release);
    }

    pub fn serve(self: *Readiness, ctx: *context.Context(.{})) !void {
        if (!self.ready.load(.acquire)) return error.ServiceUnavailable;
        try ctx.text(200, "ready\n");
    }
};

/// A line per answer: client, method, target, status, body length, the
/// time it took and the request's id, if `RequestId` gave it one.
pub const access_log: Middleware = .{ .before = stamp, .after = logLine };

/// `access_log` as a JSON object per line, for a collector that parses them:
/// `client`, `method`, `target`, `status`, `bytes`, `ms`, and `id` if any.
pub const access_log_json: Middleware = .{ .before = stamp, .after = logJson };

const log = std.log.scoped(.http);

fn logLine(_: ?*const anyopaque, call: *Call) void {
    const req = &call.request;
    const id = idOf(call);
    log.info("{f} {t} {s} {d} {d} {d:.3}ms{s}{s}", .{ req.client, req.method, req.target, call.response.status, call.response.body.len, millis(call), if (id.len > 0) " " else "", id });
}

fn logJson(_: ?*const anyopaque, call: *Call) void {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    writeJson(&w, call) catch return log.info("{{\"status\":{d},\"truncated\":true}}", .{call.response.status});
    log.info("{s}", .{w.buffered()});
}

fn writeJson(w: *std.Io.Writer, call: *const Call) !void {
    const req = &call.request;
    try w.print("{{\"client\":\"{f}\",\"method\":\"{t}\",\"target\":{f},\"route\":{f},\"status\":{d},\"bytes\":{d},\"ms\":{d:.3}", .{
        req.client,                    req.method,           std.json.fmt(req.target, .{}),
        std.json.fmt(call.route, .{}), call.response.status, call.response.body.len,
        millis(call),
    });
    if (idOf(call).len > 0) try w.print(",\"id\":{f}", .{std.json.fmt(idOf(call), .{})});
    try w.writeByte('}');
}

fn millis(call: *const Call) f64 {
    return @as(f64, @floatFromInt(elapsed(call) orelse 0)) / std.time.ns_per_ms;
}

fn idOf(call: *const Call) []const u8 {
    return if (call.local(RequestId.Id)) |id| id.text else "";
}

test "a proxy's id is kept if it's one a log can hold" {
    try std.testing.expect(RequestId.usable("9f3a1c2e-1a4"));
    try std.testing.expect(RequestId.usable("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"));
    try std.testing.expect(!RequestId.usable(""));
    try std.testing.expect(!RequestId.usable("a b"));
    try std.testing.expect(!RequestId.usable("a\"b"));
    try std.testing.expect(!RequestId.usable(&@as([129]u8, @splat('x'))));
}

test "ids made here differ, under one prefix" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = try RequestId.fresh(arena.allocator());
    const b = try RequestId.fresh(arena.allocator());
    try std.testing.expect(!std.mem.eql(u8, a, b));
    try std.testing.expectEqualStrings(a[0..9], b[0..9]);
}

test "metrics: each answer in its bucket, written cumulative" {
    var metrics: Metrics = .init(std.testing.allocator);
    defer metrics.deinit();
    const key: Metrics.Key = .{ .route = "/users/:id", .method = .GET, .status = 200 };
    metrics.add(key, 500 * std.time.ns_per_us);
    metrics.add(key, 3 * std.time.ns_per_ms);
    metrics.add(key, 60 * std.time.ns_per_s);
    metrics.add(.{ .route = "/a\"b", .method = .POST, .status = 404 }, 0);

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try metrics.write(arena.allocator(), &out.writer);
    const text = out.written();
    for ([_][]const u8{
        "http_requests_total{route=\"/users/:id\",method=\"GET\",status=\"200\"} 3\n",
        "http_requests_total{route=\"/a\\\"b\",method=\"POST\",status=\"404\"} 1\n",
        "_bucket{route=\"/users/:id\",method=\"GET\",status=\"200\",le=\"0.001\"} 1\n",
        "_bucket{route=\"/users/:id\",method=\"GET\",status=\"200\",le=\"0.005\"} 2\n",
        "_bucket{route=\"/users/:id\",method=\"GET\",status=\"200\",le=\"10\"} 2\n",
        "_bucket{route=\"/users/:id\",method=\"GET\",status=\"200\",le=\"+Inf\"} 3\n",
        "_sum{route=\"/users/:id\",method=\"GET\",status=\"200\"} 60.0035\n",
        "_count{route=\"/users/:id\",method=\"GET\",status=\"200\"} 3\n",
    }) |line| try std.testing.expect(std.mem.indexOf(u8, text, line) != null);
}

test "a JSON log line escapes what the client sent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var call: Call = .{ .request = .{ .method = .GET, .target = "/a\"b" }, .response = .init(arena.allocator()), .route = "/*path" };
    call.response.status = 404;
    try call.setLocal(RequestId.Id, .{ .text = "abc-1" });
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeJson(&w, &call);
    try std.testing.expectEqualStrings("{\"client\":\"::\",\"method\":\"GET\",\"target\":\"/a\\\"b\",\"route\":\"/*path\",\"status\":404,\"bytes\":0,\"ms\":0.000,\"id\":\"abc-1\"}", w.buffered());
}
