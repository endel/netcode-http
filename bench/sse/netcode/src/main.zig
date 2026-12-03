//! The ticker of `bench/sse`: an event every TICK_MS to each client of
//! `/ticks`. A stream is a blocking task, so STREAMS caps how many.
const std = @import("std");
const http = @import("http");
const quic = @import("quic");

var tick_ms: u32 = 100;

fn ticks(ctx: *http.Context(.{})) !void {
    const events = try ctx.events();
    var buf: [20]u8 = undefined;
    var tick: u64 = 0;
    while (true) : (tick += 1) {
        try ctx.io.sleep(.fromMilliseconds(tick_ms), .awake);
        try events.send("tick", std.fmt.bufPrint(&buf, "{d}", .{tick}) catch unreachable);
    }
}

fn envInt(env: anytype, name: []const u8, default: u32) !u32 {
    return if (env.get(name)) |v| try std.fmt.parseInt(u32, v, 10) else default;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const env = init.environ_map;
    tick_ms = try envInt(env, "TICK_MS", 100);
    const streams = try envInt(env, "STREAMS", 16384);

    var threaded: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .limited(streams) });
    defer threaded.deinit();
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const live = try router.scope("").blocking(threaded.io(), .{});
    try live.get("/ticks", {}, ticks);

    const server = try http.Server.create(gpa, &router, .{
        .port = @intCast(try envInt(env, "PORT", 3000)),
        .max_connections = streams,
    });
    defer server.destroy();
    while (true) quic.sys.sleepNs(std.time.ns_per_s);
}
