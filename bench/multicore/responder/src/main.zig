//! Loop-per-thread responder on libxev: one acceptor deals fds round-robin.
const std = @import("std");
const builtin = @import("builtin");
const xev_mod = @import("xev");
const xev = if (builtin.target.os.tag == .linux) xev_mod.Epoll else xev_mod;
const c = std.c;
const posix = std.posix;

const send_flags: u32 = if (builtin.target.os.tag == .linux) posix.MSG.NOSIGNAL else 0;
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

const head = "HTTP/1.1 200 OK\r\nContent-Length: 16\r\n\r\n";

const Conn = struct {
    tcp: xev.TCP,
    read_c: xev.Completion = .{},
    close_c: xev.Completion = .{},
    used: usize = 0,
    buf: [4096]u8 = undefined,

    fn onRead(ud: ?*Conn, loop: *xev.Loop, _: *xev.Completion, _: xev.TCP, _: xev.ReadBuffer, r: xev.ReadError!usize) xev.CallbackAction {
        const self = ud.?;
        const n = r catch return self.end(loop);
        if (n == 0) return self.end(loop);
        self.used += n;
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
        if (self.used == self.buf.len) return self.end(loop);
        var sent: usize = 0;
        while (sent < out_len) {
            const rc = c.send(self.tcp.fd, out[sent..].ptr, out_len - sent, send_flags);
            if (rc <= 0) return self.end(loop);
            sent += @intCast(rc);
        }
        self.read_c.op.recv.buffer = .{ .slice = self.buf[self.used..] };
        return .rearm;
    }

    fn end(self: *Conn, loop: *xev.Loop) xev.CallbackAction {
        self.tcp.close(loop, &self.close_c, Conn, self, onClose);
        return .disarm;
    }

    fn onClose(ud: ?*Conn, _: *xev.Loop, _: *xev.Completion, _: xev.TCP, _: xev.CloseError!void) xev.CallbackAction {
        std.heap.c_allocator.destroy(ud.?);
        return .disarm;
    }
};

const Worker = struct {
    loop: xev.Loop = undefined,
    wake: xev.Async = undefined,
    wake_c: xev.Completion = .{},
    ring: [1024]c_int = undefined,
    head: std.atomic.Value(u32) = .init(0),
    tail: std.atomic.Value(u32) = .init(0),

    fn run(self: *Worker) void {
        self.wake.wait(&self.loop, &self.wake_c, Worker, self, onWake);
        self.loop.run(.until_done) catch unreachable;
    }

    fn onWake(ud: ?*Worker, loop: *xev.Loop, _: *xev.Completion, _: xev.Async.WaitError!void) xev.CallbackAction {
        const self = ud.?;
        var h = self.head.load(.monotonic);
        while (h != self.tail.load(.acquire)) : (h +%= 1) {
            const conn = std.heap.c_allocator.create(Conn) catch unreachable;
            conn.* = .{ .tcp = xev.TCP.initFd(self.ring[h % self.ring.len]) };
            conn.tcp.read(loop, &conn.read_c, .{ .slice = &conn.buf }, Conn, conn, Conn.onRead);
        }
        self.head.store(h, .release);
        return .rearm;
    }
};

fn envInt(name: [*:0]const u8, default: u64) u64 {
    const v = c.getenv(name) orelse return default;
    return std.fmt.parseInt(u64, std.mem.span(v), 10) catch default;
}

pub fn main() !void {
    const port: u16 = @intCast(envInt("PORT", 8080));
    const threads: usize = @intCast(envInt("THREADS", 1));
    work_n = envInt("WORK", 0);

    const lfd = c.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    const one: c_int = 1;
    _ = c.setsockopt(lfd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr: posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (c.bind(lfd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0) return error.Bind;
    if (c.listen(lfd, 1024) != 0) return error.Listen;

    const workers = try std.heap.c_allocator.alloc(Worker, threads);
    for (workers) |*w| {
        w.* = .{};
        w.loop = try xev.Loop.init(.{});
        w.wake = try xev.Async.init();
        _ = try std.Thread.spawn(.{}, Worker.run, .{w});
    }

    var next: usize = 0;
    while (true) {
        const fd = c.accept(lfd, null, null);
        if (fd < 0) continue;
        _ = c.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, &one, @sizeOf(c_int));
        if (builtin.target.os.tag.isDarwin()) _ = c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &one, @sizeOf(c_int));
        const fl = c.fcntl(fd, posix.F.GETFL);
        _ = c.fcntl(fd, posix.F.SETFL, fl | @as(c_int, @bitCast(posix.O{ .NONBLOCK = true })));
        const w = &workers[next % workers.len];
        next += 1;
        const t = w.tail.load(.monotonic);
        w.ring[t % w.ring.len] = fd;
        w.tail.store(t +% 1, .release);
        w.wake.notify() catch {};
    }
}
