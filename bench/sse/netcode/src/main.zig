//! The ticker of `bench/sse`: an event every TICK_MS to each client of
//! `/ticks`, counted from when it came. No task per client: a handler on
//! the loop opens a `Feed`, and one thread writes to those whose time it
//! is. SCHED=shared or loops picks the server's scheduler.
const std = @import("std");
const http = @import("http");
const quic = @import("quic");

const Ticker = struct {
    gpa: std.mem.Allocator,
    lock: std.atomic.Value(bool) = .init(false),
    /// A slot per millisecond of the period: the clients due then.
    slots: []std.ArrayList(Sub),

    const Sub = struct { feed: *http.Feed, tick: u64 = 0 };

    fn nowMs() u64 {
        return @intCast(@divFloor(quic.sys.nanoTimestamp(), std.time.ns_per_ms));
    }

    fn add(t: *Ticker, feed: *http.Feed) !void {
        while (t.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer t.lock.store(false, .release);
        try t.slots[nowMs() % t.slots.len].append(t.gpa, .{ .feed = feed });
    }

    fn run(t: *Ticker) void {
        var done = nowMs();
        var buf: [20]u8 = undefined;
        while (true) {
            // To the next millisecond's start, so a late wake isn't carried on.
            quic.sys.sleepNs(@intCast(std.time.ns_per_ms - @mod(quic.sys.nanoTimestamp(), std.time.ns_per_ms)));
            const now = nowMs();
            while (done < now) {
                done += 1;
                while (t.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer t.lock.store(false, .release);
                const slot = &t.slots[done % t.slots.len];
                var i: usize = 0;
                while (i < slot.items.len) {
                    const sub = &slot.items[i];
                    if (sub.feed.event("tick", std.fmt.bufPrint(&buf, "{d}", .{sub.tick}) catch unreachable)) {
                        sub.tick += 1;
                        i += 1;
                    } else {
                        sub.feed.release();
                        _ = slot.swapRemove(i);
                    }
                }
            }
        }
    }
};

fn ticks(t: *Ticker, ctx: *http.Context(.{})) !void {
    try ctx.setHeader("Cache-Control", "no-cache");
    const feed = try ctx.feed(200, "text/event-stream");
    t.add(feed) catch feed.release();
}

fn envInt(env: anytype, name: []const u8, default: u32) !u32 {
    return if (env.get(name)) |v| try std.fmt.parseInt(u32, v, 10) else default;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const env = init.environ_map;
    var ticker: Ticker = .{ .gpa = gpa, .slots = try gpa.alloc(std.ArrayList(Ticker.Sub), try envInt(env, "TICK_MS", 100)) };
    @memset(ticker.slots, .empty);

    var router: http.Router = .init(gpa);
    defer router.deinit();
    try router.get("/ticks", &ticker, ticks);

    const sched = env.get("SCHED") orelse "auto";
    const server = try http.Server.create(gpa, &router, .{
        .port = @intCast(try envInt(env, "PORT", 3000)),
        .workers = 0, // every core, as Tokio's default
        .max_connections = 16384,
        .scheduler = std.meta.stringToEnum(http.Server.Options.Scheduler, sched) orelse return error.UnknownScheduler,
    });
    defer server.destroy();
    _ = try std.Thread.spawn(.{}, Ticker.run, .{&ticker});
    while (true) quic.sys.sleepNs(std.time.ns_per_s);
}
