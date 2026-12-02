//! Workers share one kqueue: a ready connection goes to whichever thread is
//! waiting, and is disabled (EV_DISPATCH) until that thread re-enables it.
const std = @import("std");
const c = std.c;
const posix = std.posix;
const linux = std.os.linux;
const is_linux = @import("builtin").target.os.tag == .linux;
const send_flags: u32 = if (is_linux) posix.MSG.NOSIGNAL else 0;

/// One ready connection per entry, already disabled until `rearm`.
const Queue = struct {
    fd: c_int,

    fn init() Queue {
        return .{ .fd = if (is_linux) @intCast(linux.epoll_create1(linux.EPOLL.CLOEXEC)) else c.kqueue() };
    }

    fn add(q: Queue, conn: *Conn) void {
        if (is_linux) {
            var e: linux.epoll_event = .{ .events = linux.EPOLL.IN | linux.EPOLL.RDHUP | linux.EPOLL.ONESHOT, .data = .{ .ptr = @intFromPtr(conn) } };
            _ = linux.epoll_ctl(q.fd, linux.EPOLL.CTL_ADD, conn.fd, &e);
        } else {
            var ch = [1]c.Kevent{ev(conn.fd, c.EV.ADD | c.EV.DISPATCH, conn)};
            _ = c.kevent(q.fd, &ch, 1, &ch, 0, null);
        }
    }
};

const Waiter = struct {
    q: Queue,
    kev: if (is_linux) void else [64]c.Kevent = undefined,
    changes: if (is_linux) void else [64]c.Kevent = undefined,
    nch: usize = 0,
    eev: if (is_linux) [64]linux.epoll_event else void = undefined,
    ready: [64]*Conn = undefined,

    /// `timeout_ms` -1 waits. Returns how many of `ready` are set.
    fn wait(w: *Waiter, max: usize, timeout_ms: i32) usize {
        if (is_linux) {
            const rc = linux.epoll_wait(w.q.fd, &w.eev, @intCast(max), timeout_ms);
            const n: isize = @bitCast(rc);
            if (n <= 0) return 0;
            for (w.eev[0..@intCast(n)], 0..) |e, i| w.ready[i] = @ptrFromInt(e.data.ptr);
            return @intCast(n);
        }
        const zero: c.timespec = .{ .sec = 0, .nsec = 0 };
        const n = c.kevent(w.q.fd, &w.changes, @intCast(w.nch), &w.kev, @intCast(max), if (timeout_ms < 0) null else &zero);
        w.nch = 0;
        if (n <= 0) return 0;
        for (w.kev[0..@intCast(n)], 0..) |e, i| w.ready[i] = @ptrFromInt(e.udata);
        return @intCast(n);
    }

    fn rearm(w: *Waiter, conn: *Conn) void {
        if (is_linux) {
            var e: linux.epoll_event = .{ .events = linux.EPOLL.IN | linux.EPOLL.RDHUP | linux.EPOLL.ONESHOT, .data = .{ .ptr = @intFromPtr(conn) } };
            _ = linux.epoll_ctl(w.q.fd, linux.EPOLL.CTL_MOD, conn.fd, &e);
        } else {
            w.changes[w.nch] = ev(conn.fd, c.EV.ENABLE | c.EV.DISPATCH, conn);
            w.nch += 1;
        }
    }
};

var work_n: u64 = 0;
var batch: usize = 1;
var queue: Queue = undefined;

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

const head = "HTTP/1.1 200 OK\r\nContent-Length: 16\r\n\r\n";

const Conn = struct {
    fd: c_int,
    used: usize = 0,
    buf: [4096]u8 = undefined,

    /// False once the connection is gone.
    fn readable(self: *Conn) bool {
        const n = c.recv(self.fd, self.buf[self.used..].ptr, self.buf.len - self.used, 0);
        if (n <= 0) return false;
        self.used += @intCast(n);
        var out: [64 * (head.len + 16)]u8 = undefined;
        var out_len: usize = 0;
        var start: usize = 0;
        while (std.mem.indexOfPos(u8, self.buf[0..self.used], start, "\r\n\r\n")) |i| {
            start = i + 4;
            const h = work(work_n);
            if (out_len + head.len + 16 > out.len) break;
            @memcpy(out[out_len..][0..head.len], head);
            _ = std.fmt.bufPrint(out[out_len + head.len ..][0..16], "{x:0>16}", .{h}) catch unreachable;
            out_len += head.len + 16;
        }
        std.mem.copyForwards(u8, &self.buf, self.buf[start..self.used]);
        self.used -= start;
        if (self.used == self.buf.len) return false;
        var sent: usize = 0;
        while (sent < out_len) {
            const rc = c.send(self.fd, out[sent..].ptr, out_len - sent, send_flags);
            if (rc <= 0) return false;
            sent += @intCast(rc);
        }
        return true;
    }
};

fn ev(fd: c_int, flags: u16, conn: *Conn) c.Kevent {
    return .{ .ident = @intCast(fd), .filter = c.EVFILT.READ, .flags = flags, .fflags = 0, .data = 0, .udata = @intFromPtr(conn) };
}

var baton: bool = false;
var elastic: bool = false;
var target_util: u64 = 60;
var active: std.atomic.Value(u32) = .init(1);
var busy_ns: [64]std.atomic.Value(u64) = @splat(.init(0));
var parked: [64]std.atomic.Value(u32) = @splat(.init(0));
var nthreads: u32 = 1;

fn nowNs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Keeps as many threads awake as the last window's work needs.
fn controller() void {
    var last: u64 = 0;
    var low: u32 = 0;
    const win_ns: u64 = 10_000_000;
    while (true) {
        const ts: c.timespec = .{ .sec = 0, .nsec = @intCast(win_ns) };
        _ = c.nanosleep(&ts, null);
        var total: u64 = 0;
        for (busy_ns[0..nthreads]) |*b| total += b.load(.monotonic);
        const d = total - last;
        last = total;
        const want: u32 = @intCast(@min(nthreads, 1 + d * 100 / (win_ns * target_util)));
        var a = active.load(.monotonic);
        if (want > a) {
            a = want;
            low = 0;
        } else if (want < a) {
            low += 1;
            if (low >= 5) {
                a -= 1;
                low = 0;
            }
        } else low = 0;
        active.store(a, .release);
        for (0..a) |i| if (parked[i].load(.acquire) != 0) {
            _ = c.write(pipes[i][1], "x", 1);
        };
    }
}

var waiter: std.atomic.Value(u32) = .init(0);
var lock: std.atomic.Value(u32) = .init(0);
var stack: [64]u32 = undefined;
var stack_len: usize = 0;
var pipes: [64][2]c_int = undefined;

fn lockStack() void {
    while (lock.swap(1, .acquire) != 0) std.atomic.spinLoopHint();
}

/// Wake the thread that parked last: the one most likely still warm.
fn unparkOne() void {
    lockStack();
    const id: ?u32 = if (stack_len > 0) blk: {
        stack_len -= 1;
        break :blk stack[stack_len];
    } else null;
    lock.store(0, .release);
    if (id) |i| _ = c.write(pipes[i][1], "x", 1);
}

fn park(id: u32) void {
    lockStack();
    stack[stack_len] = id;
    stack_len += 1;
    lock.store(0, .release);
    // Nobody waits on the queue: don't sleep through what arrives.
    if (waiter.load(.acquire) == 0) {
        lockStack();
        var found = false;
        for (stack[0..stack_len], 0..) |v, i| if (v == id) {
            std.mem.copyForwards(u32, stack[i .. stack_len - 1], stack[i + 1 .. stack_len]);
            stack_len -= 1;
            found = true;
            break;
        };
        lock.store(0, .release);
        if (found) return;
    }
    var b: [1]u8 = undefined;
    _ = c.read(pipes[id][0], &b, 1);
}

fn worker(id: u32) void {
    var w: Waiter = .{ .q = queue };
    while (true) {
        var n: usize = 0;
        if (elastic and id >= active.load(.acquire)) {
            _ = w.wait(0, 0);
            parked[id].store(1, .release);
            if (id >= active.load(.acquire)) {
                var b: [8]u8 = undefined;
                _ = c.read(pipes[id][0], &b, 8);
            }
            parked[id].store(0, .release);
            continue;
        }
        if (!baton) {
            n = w.wait(batch, -1);
        } else if (waiter.swap(1, .acq_rel) == 0) {
            n = w.wait(batch, -1);
            waiter.store(0, .release);
            if (n > 0) unparkOne();
        } else {
            n = w.wait(batch, 0);
            if (n == 0) {
                park(id);
                continue;
            }
        }
        if (n == 0) continue;
        const t0 = if (elastic) nowNs() else 0;
        defer if (elastic) {
            _ = busy_ns[id].fetchAdd(nowNs() - t0, .monotonic);
        };
        for (w.ready[0..n]) |conn| {
            if (conn.readable()) {
                w.rearm(conn);
            } else {
                _ = c.close(conn.fd);
                std.heap.c_allocator.destroy(conn);
            }
        }
    }
}

fn envInt(name: [*:0]const u8, default: u64) u64 {
    const v = c.getenv(name) orelse return default;
    return std.fmt.parseInt(u64, std.mem.span(v), 10) catch default;
}

pub fn main() !void {
    const port: u16 = @intCast(envInt("PORT", 8080));
    const threads: usize = @intCast(envInt("THREADS", 1));
    work_n = envInt("WORK", 0);
    batch = @intCast(envInt("BATCH", 1));
    baton = envInt("BATON", 0) != 0;
    elastic = envInt("ELASTIC", 0) != 0;
    target_util = envInt("UTIL", 60);
    nthreads = @intCast(threads);
    queue = .init();

    const lfd = c.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    const one: c_int = 1;
    _ = c.setsockopt(lfd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr: posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (c.bind(lfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0) return error.Bind;
    if (c.listen(lfd, 1024) != 0) return error.Listen;

    for (0..threads) |i| {
        _ = c.pipe(&pipes[i]);
        _ = try std.Thread.spawn(.{}, worker, .{@as(u32, @intCast(i))});
    }

    if (elastic) _ = try std.Thread.spawn(.{}, controller, .{});
    while (true) {
        const fd = c.accept(lfd, null, null);
        if (fd < 0) continue;
        _ = c.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, &one, @sizeOf(c_int));
        if (!is_linux) _ = c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &one, @sizeOf(c_int));
        const fl = c.fcntl(fd, posix.F.GETFL);
        _ = c.fcntl(fd, posix.F.SETFL, fl | @as(c_int, @bitCast(posix.O{ .NONBLOCK = true })));
        const conn = try std.heap.c_allocator.create(Conn);
        conn.* = .{ .fd = fd };
        queue.add(conn);
    }
}
