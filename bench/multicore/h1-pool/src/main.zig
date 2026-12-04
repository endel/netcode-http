//! The responders' request on quic-zig's `http1.Pool`, the real one: PORT,
//! THREADS and WORK as theirs, BALANCE one of the pool's (`deal`, `kernel`,
//! `shared`), FOLLOW=0 to keep every worker of a shared queue awake.
const std = @import("std");
const quic = @import("quic");
const http1 = quic.http1;

var work_n: u64 = 0;

fn work(n: u64) u64 {
    var h: u64 = 0xcbf29ce484222325;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        h ^= i;
        h *%= 0x100000001b3;
        h ^= h >> 29;
    }
    return h;
}

const Handler = struct {
    pub fn onHttpRequest(_: *Handler, req: *http1.HttpRequest, _: []const u8) void {
        var body: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&body, "{x:0>16}", .{work(work_n)}) catch unreachable;
        req.respond(200, "text/plain", &body);
    }
};

fn envInt(name: [*:0]const u8, default: u64) u64 {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(u64, std.mem.span(v), 10) catch default;
}

pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    work_n = envInt("WORK", 0);
    const name = if (std.c.getenv("BALANCE")) |v| std.mem.span(v) else "auto";
    const balance = std.meta.stringToEnum(http1.Pool.Balance, name) orelse return error.UnknownBalance;
    var opts: http1.Pool.Options = .{ .workers = @intCast(envInt("THREADS", 1)), .balance = balance };
    // No WebSockets here: a shared queue needs no loops beside it.
    if (@hasField(http1.Pool.Options, "loops")) opts.loops = 0;
    if (@hasField(http1.Pool.Options, "follow_load")) opts.follow_load = envInt("FOLLOW", 1) != 0;
    const pool = try http1.Pool.create(gpa, .{ .tls = false, .alt_svc = false, .port = @intCast(envInt("PORT", 8080)) }, .{ .quic_port = 0 }, opts);
    defer pool.destroy();

    var handler: Handler = .{};
    const handlers = try gpa.alloc(http1.Handlers, pool.count());
    for (handlers) |*h| h.* = http1.handlersFor(Handler, &handler);
    try pool.start(handlers);
    while (true) quic.sys.sleepNs(std.time.ns_per_s);
}
