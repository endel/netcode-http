//! The ticker of `bench/sse`: an event every TICK_MS to each client of
//! `/ticks`, counted from when it came. No task per client: a handler on
//! the loop opens a `Emitter`, and one thread writes to those whose time it
//! is. SCHED=shared or loops picks the server's scheduler.
const std = @import("std");
const http = @import("http");
const quic = @import("quic");

const Ticker = struct {
    gpa: std.mem.Allocator,
    lock: std.atomic.Value(bool) = .init(false),
    /// A slot per millisecond of the period: the clients due then.
    slots: []std.ArrayList(Sub),

    const Sub = struct { emitter: *http.Emitter, tick: u64 = 0 };

    fn nowMs() u64 {
        return @intCast(@divFloor(quic.sys.nanoTimestamp(), std.time.ns_per_ms));
    }

    fn add(t: *Ticker, emitter: *http.Emitter) !void {
        while (t.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer t.lock.store(false, .release);
        try t.slots[nowMs() % t.slots.len].append(t.gpa, .{ .emitter = emitter });
    }

    /// macOS wakes an ordinary thread's sleep milliseconds late a few times
    /// a second, which every client due then sees. A thread that says it
    /// keeps time, as an audio or a game loop does, is woken on it.
    fn keepTime() void {
        if (comptime !@import("builtin").os.tag.isDarwin()) return;
        if (std.c.getenv("PLAIN_TICKER") != null) return;
        const mach = struct {
            extern "c" fn mach_thread_self() c_uint;
            extern "c" fn thread_policy_set(thread: c_uint, flavor: c_uint, info: [*]const u32, count: c_uint) c_int;
            extern "c" fn mach_timebase_info(info: *[2]u32) c_int;
        };
        var base: [2]u32 = undefined;
        _ = mach.mach_timebase_info(&base);
        const us: u64 = @as(u64, std.time.ns_per_us) * base[1] / base[0];
        // THREAD_TIME_CONSTRAINT_POLICY: every millisecond, 100 us of work, done within 300.
        const policy = [4]u32{ @intCast(1000 * us), @intCast(100 * us), @intCast(300 * us), 1 };
        _ = mach.thread_policy_set(mach.mach_thread_self(), 2, &policy, policy.len);
    }

    fn run(t: *Ticker) void {
        keepTime();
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
                    if (sub.emitter.event("tick", std.fmt.bufPrint(&buf, "{d}", .{sub.tick}) catch unreachable)) {
                        sub.tick += 1;
                        i += 1;
                    } else {
                        sub.emitter.release();
                        _ = slot.swapRemove(i);
                    }
                }
            }
        }
    }
};

fn ticks(t: *Ticker, ctx: *http.Context(.{})) !void {
    try ctx.setHeader("Cache-Control", "no-cache");
    const emitter = try ctx.emitter(200, "text/event-stream");
    t.add(emitter) catch emitter.release();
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
