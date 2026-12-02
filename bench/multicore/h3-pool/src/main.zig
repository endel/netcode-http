//! /health over HTTP/3 on several loops, with what quic-zig exports today:
//! a drained server takes every packet the kernel delivers and hands each
//! on, new connections in turn and the rest by the server id in their CID.
//!
//!   h3pool <port> <workers>     0 workers: one plain server
const std = @import("std");
const posix = std.posix;
const quic = @import("quic");
const http = @import("http");
const event_loop = quic.event_loop;
const xev = event_loop.Xev;

const App = struct {
    pub const protocol: event_loop.Protocol = .webtransport;
    router: http.Router,
    host: http.quic.Host,

    pub fn onHttpHead(self: *App, ex: *event_loop.Exchange) void {
        self.host.onHttpHead(ex);
    }
    pub fn onHttpBody(self: *App, ex: *event_loop.Exchange, data: []const u8) void {
        self.host.onHttpBody(ex, data);
    }
    pub fn onHttpEnd(self: *App, ex: *event_loop.Exchange) void {
        self.host.onHttpEnd(ex);
    }
    pub fn onHttpGone(self: *App, ex: *event_loop.Exchange) void {
        self.host.onHttpGone(ex);
    }
    fn health(_: *App, ctx: *http.Context(.{})) !void {
        ctx.sendOwned(200, "text/plain", "ok\n");
    }
    fn create(gpa: std.mem.Allocator) !*App {
        const self = try gpa.create(App);
        self.* = .{ .router = .init(gpa), .host = undefined };
        self.host = .init(gpa, &self.router);
        try self.router.get("/health", self, health);
        return self;
    }
};

const Handed = struct { len: usize, peer: posix.sockaddr.storage, local: posix.sockaddr.storage, ecn: u2, buf: [1500]u8 };

const Worker = struct {
    server: event_loop.Server(App),
    wakeup: xev.Async,
    wakeup_c: xev.Completion = .{},
    inbox: []Handed,
    head: std.atomic.Value(usize) = .init(0),
    tail: std.atomic.Value(usize) = .init(0),
    drain_first: bool = false,

    fn run(self: *Worker) void {
        self.server.start();
        if (self.drain_first) self.server.drain(.{});
        self.wakeup.wait(self.server.eventLoop(), &self.wakeup_c, Worker, self, onWakeup);
        self.server.eventLoop().run(.until_done) catch {};
    }

    fn onWakeup(self_opt: ?*Worker, _: *xev.Loop, _: *xev.Completion, r: xev.Async.WaitError!void) xev.CallbackAction {
        const self = self_opt.?;
        _ = r catch return .rearm;
        var h = self.head.load(.monotonic);
        while (h != self.tail.load(.acquire)) : (h +%= 1) {
            const item = &self.inbox[h % self.inbox.len];
            self.server.injectDatagram(item.buf[0..item.len], item.peer, item.local, item.ecn);
            self.head.store(h +% 1, .release);
        }
        return .rearm;
    }

    /// The router's thread only.
    fn hand(self: *Worker, dg: *const event_loop.ForeignDatagram) void {
        if (dg.bytes.len > 1500) return;
        const t = self.tail.load(.monotonic);
        const h = self.head.load(.acquire);
        if (t -% h == self.inbox.len) return; // full: dropped, as a socket buffer would
        const slot = &self.inbox[t % self.inbox.len];
        @memcpy(slot.buf[0..dg.bytes.len], dg.bytes);
        slot.len = dg.bytes.len;
        slot.peer = dg.peer;
        slot.local = dg.local;
        slot.ecn = dg.ecn;
        self.tail.store(t +% 1, .release);
        // Read again: the worker may have emptied the queue and gone to sleep since.
        self.wakeup.notify() catch {};
    }
};

const Router = struct {
    workers: []*Worker, // [0] is the drained one
    next: usize = 0,
    new: usize = 0,
    foreign: usize = 0,
    bad: usize = 0,

    fn onNew(ctx: ?*anyopaque, dg: *const event_loop.ForeignDatagram) bool {
        const self: *Router = @ptrCast(@alignCast(ctx.?));
        // By peer, so every datagram of one handshake reaches one worker.
        self.new += 1;
        const h = std.hash.Wyhash.hash(0, std.mem.asBytes(&dg.peer)[0..16]);
        self.workers[1 + h % (self.workers.len - 1)].hand(dg);
        return true;
    }

    fn onForeign(ctx: ?*anyopaque, dg: *const event_loop.ForeignDatagram) void {
        const self: *Router = @ptrCast(@alignCast(ctx.?));
        const id = dg.server_id[0];
        self.foreign += 1;
        if (id < 2 or id > self.workers.len) {
            self.bad += 1;
            return;
        }
        self.workers[id - 1].hand(dg);
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var args = quic.sys.argsIterator(init.minimal.args);
    _ = args.next();
    const port = try std.fmt.parseInt(u16, args.next() orelse return error.Usage, 10);
    const n = try std.fmt.parseInt(usize, args.next() orelse "0", 10);
    const cert = "../quic-zig/interop/browser/certs/server.crt";
    const key = "../quic-zig/interop/browser/certs/server.key";

    if (n == 0) {
        var server = try event_loop.Server(App).init(gpa, try App.create(gpa), .{
            .address = "127.0.0.1",
            .port = port,
            .cert_path = cert,
            .key_path = key,
            .max_idle_timeout = 5_000,
            .max_connections = 4096,
            .max_handshakes_per_source = 1024,
        });
        return server.run();
    }

    var router: Router = .{ .workers = try gpa.alloc(*Worker, n + 1) };
    // The kernel delivers to the socket bound last: the router's.
    var id: usize = n + 1;
    while (id >= 1) : (id -= 1) {
        var lb: quic.quic_lb.Config = .{ .config_id = 0, .server_id_len = 1, .nonce_len = 6 };
        lb.server_id[0] = @intCast(id);
        const w = try gpa.create(Worker);
        w.* = .{
            .server = try event_loop.Server(App).init(gpa, try App.create(gpa), .{
                .address = "127.0.0.1",
                .port = port,
                .reuse_port = true,
                .cert_path = cert,
                .key_path = key,
                .max_idle_timeout = 5_000,
                .max_connections = 4096,
                .max_handshakes_per_source = 1024,
                .quic_lb = lb,
                .foreign_datagram = .{ .ctx = &router, .func = Router.onForeign },
                .new_while_draining = .{ .ctx = &router, .func = Router.onNew },
            }),
            .wakeup = try xev.Async.init(),
            .inbox = try gpa.alloc(Handed, 4096),
            .drain_first = id == 1,
        };
        router.workers[id - 1] = w;
    }
    for (router.workers) |w| _ = try std.Thread.spawn(.{}, Worker.run, .{w});
    while (true) {
        quic.sys.sleepNs(std.time.ns_per_s);
        if (std.c.getenv("DEBUG") == null) continue;
        std.debug.print("new={d} foreign={d} bad={d} |", .{ router.new, router.foreign, router.bad });
        for (router.workers) |w| std.debug.print(" conns={d} in={d}/{d}", .{ w.server.conn_mgr.connectionCount(), w.head.load(.monotonic), w.tail.load(.monotonic) });
        std.debug.print("\n", .{});
    }
}
