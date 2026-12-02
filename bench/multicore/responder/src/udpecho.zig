//! UDP echo on one kqueue loop, 64 peers: one shared socket against a
//! connected socket per peer. MODE=shared|connected
const std = @import("std");
const c = std.c;
const posix = std.posix;

var port: u16 = 0;
var connected = false;
var count: std.atomic.Value(u64) = .init(0);

fn udp(bind_port: u16) c_int {
    const fd = c.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
    const one: c_int = 1;
    _ = c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, &one, @sizeOf(c_int));
    var addr: posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, bind_port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    _ = c.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    const fl = c.fcntl(fd, posix.F.GETFL);
    _ = c.fcntl(fd, posix.F.SETFL, fl | @as(c_int, @bitCast(posix.O{ .NONBLOCK = true })));
    return fd;
}

fn watch(kq: c_int, fd: c_int) void {
    var ch = [1]c.Kevent{.{ .ident = @intCast(fd), .filter = c.EVFILT.READ, .flags = c.EV.ADD, .fflags = 0, .data = 0, .udata = 0 }};
    _ = c.kevent(kq, &ch, 1, &ch, 0, null);
}

fn server(listener: c_int) void {
    const kq = c.kqueue();
    watch(kq, listener);
    var events: [256]c.Kevent = undefined;
    var buf: [1500]u8 = undefined;
    while (true) {
        const n = c.kevent(kq, &events, 0, &events, events.len, null);
        if (n <= 0) continue;
        for (events[0..@intCast(n)]) |e| {
            const fd: c_int = @intCast(e.ident);
            if (fd != listener) {
                const len = c.recv(fd, &buf, buf.len, 0);
                if (len > 0) _ = c.send(fd, &buf, @intCast(len), 0);
                continue;
            }
            while (true) {
                var from: posix.sockaddr.in = undefined;
                var from_len: c.socklen_t = @sizeOf(posix.sockaddr.in);
                const len = c.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &from_len);
                if (len <= 0) break;
                _ = c.sendto(fd, &buf, @intCast(len), 0, @ptrCast(&from), from_len);
                if (connected) {
                    const per = udp(port);
                    _ = c.connect(per, @ptrCast(&from), from_len);
                    watch(kq, per);
                }
            }
        }
    }
}

fn client() void {
    const kq = c.kqueue();
    var to: posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var payload: [64]u8 = @splat(7);
    for (0..64) |_| {
        const fd = c.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
        _ = c.connect(fd, @ptrCast(&to), @sizeOf(posix.sockaddr.in));
        watch(kq, fd);
        _ = c.send(fd, &payload, payload.len, 0);
    }
    var events: [256]c.Kevent = undefined;
    while (true) {
        const n = c.kevent(kq, &events, 0, &events, events.len, null);
        if (n <= 0) continue;
        for (events[0..@intCast(n)]) |e| {
            const fd: c_int = @intCast(e.ident);
            const len = c.recv(fd, &payload, payload.len, 0);
            if (len <= 0) continue;
            _ = count.fetchAdd(1, .monotonic);
            _ = c.send(fd, &payload, @intCast(len), 0);
        }
    }
}

pub fn main() !void {
    connected = if (c.getenv("MODE")) |m| std.mem.eql(u8, std.mem.span(m), "connected") else false;
    const listener = udp(0);
    var addr: posix.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(posix.sockaddr.in);
    _ = c.getsockname(listener, @ptrCast(&addr), &len);
    port = std.mem.bigToNative(u16, addr.port);
    _ = try std.Thread.spawn(.{}, server, .{listener});
    _ = try std.Thread.spawn(.{}, client, .{});
    const one_s: c.timespec = .{ .sec = 1, .nsec = 0 };
    _ = c.nanosleep(&one_s, null);
    const a = count.load(.monotonic);
    for (0..3) |_| _ = c.nanosleep(&one_s, null);
    std.debug.print("{s}: {d} round trips/s\n", .{ if (connected) "connected" else "shared", (count.load(.monotonic) - a) / 3 });
}
