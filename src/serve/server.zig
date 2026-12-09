//! A router on a listener of its own, on a thread and event loop of their
//! own: plain HTTP/1.1, an admin port beside a server's public one; or with
//! `tls`, HTTP/1.1 over TLS and HTTP/3 on one port, from quic-zig's server.
//! Its handlers may block that thread only as long as its other requests
//! can wait; longer work goes to a `blocking` scope.
//!
//! `workers` serves from several threads, over either: handlers then run
//! on all of them at once. How the threads divide the connections is
//! quic-zig's (`Options.scheduler`).
//!
//! ```zig
//! const admin = try http.Server.create(gpa, &router, .{ .port = 4480 });
//! defer admin.destroy();
//! ```

const std = @import("std");
const quic = @import("quic");
const http1 = quic.http1;
const event_loop = quic.event_loop;
const xev = event_loop.Xev;
const Router = @import("../router.zig").Router;
const Host = @import("host.zig").Host;
const Pendings = @import("host.zig").Pendings;
const Fibers = @import("host.zig").LoopFibers;
const address = @import("../address.zig");
const Sockets = @import("../websocket.zig").Sockets;

pub const Server = struct {
    gpa: std.mem.Allocator,
    host: Host,
    /// Its WebSocket routes' sockets.
    sockets: Sockets = .{},
    /// Its requests' state, between them.
    pendings: Pendings = .{},
    /// The latest a drain may run to, in nanoseconds: `drain`'s grace, or
    /// the past for `destroy`'s stop.
    drain_until: std.atomic.Value(i64) = .init(0),
    /// Carries a drain to the loop's thread.
    wake: xev.Async,
    wake_c: xev.Completion = .{},
    /// Checks a drain until it's done.
    timer: xev.Timer,
    timer_c: xev.Completion = .{},
    /// Null once it has stopped.
    thread: ?std.Thread = null,
    fibers: ?*Fibers = null,
    mode: union(enum) {
        plain: struct { loop: xev.Loop, http: http1.Server },
        pool: struct { pool: Pool, workers: []Worker },
        tls: struct { app: App, server: event_loop.Server(App) },
    },

    /// quic-zig's, a server per thread: HTTP/1.1 alone, or with `tls` both.
    const Pool = union(enum) {
        plain: *http1.Pool,
        tls: *event_loop.Pool(App),
    };

    /// What one of a pool's threads keeps to itself.
    const Worker = struct {
        host: Host,
        sockets: Sockets = .{},
        pendings: Pendings = .{},
        app: App = undefined,
        fibers: ?*Fibers = null,
    };

    pub const Options = struct {
        address: []const u8 = "127.0.0.1",
        /// 0 asks the system for one: `Server.port`.
        port: u16 = 0,
        /// Connections served at once; the rest wait in the listen backlog.
        max_connections: u32 = 64,
        /// Threads serving (`max_connections` each); 0 is one per core.
        /// Past one, handlers run on several threads at once, so what they
        /// share must be safe for that, and a request's next step may run
        /// on another thread than its last: `ctx.onLoop` runs on whichever
        /// has the request then. A WebSocket route reaches only the
        /// sockets of its own thread.
        workers: u32 = 1,
        /// How `workers` divide plain HTTP/1.1 connections. HTTP/3 ones,
        /// and with `tls` HTTP/1.1 ones too, stay with the thread that
        /// took them.
        scheduler: Scheduler = .auto,
        /// `Host.trusted_proxies`: addresses, or networks as `"10.0.0.0/8"`.
        /// `create` fails with `error.InvalidNetwork` on an entry that's neither.
        trusted_proxies: []const []const u8 = &.{},
        /// HTTP/1.1 over TLS and HTTP/3 on one port (TCP and UDP), these
        /// certificates' (PEM). Null: plain HTTP/1.1.
        tls: ?Tls = null,
        /// Unsettled. Handlers whose context asks for `io` run as fibers
        /// on the server's thread, with an `Io` of its own on its loop,
        /// where they'd be tasks of the router's: waiting costs them no
        /// thread, and no trip off the loop and back. One that computes,
        /// or blocks without `ctx.io`, holds every other request: that is
        /// a `blocking` scope's work, which keeps its threads. The router
        /// needs no `useIo` then; its options still gate them if given. With
        /// `workers` each has its own, on loops: not `scheduler.shared`.
        /// `useIo`'s deadline isn't applied.
        fibers: bool = false,

        /// HTTP/3's transport, with `tls`.
        quic: Quic = .{},

        pub const Tls = struct { cert_path: []const u8, key_path: []const u8 };

        pub const Quic = struct {
            /// A connection neither side has sent on for this long is closed.
            idle_timeout_ms: u32 = 30_000,
            /// Handshakes one address may have in progress; its new ones
            /// past that are dropped until one ends. Null: quic-zig's
            /// share of all. Raise it for a load generator, or many
            /// clients behind one NAT.
            handshakes_per_source: ?usize = null,
        };

        pub const Scheduler = enum {
            /// What quic-zig prefers on this system
            /// (`http1.Pool.Balance.preferred`).
            auto,
            /// A connection stays with the thread that took it, each on
            /// an event loop of its own.
            loops,
            /// The threads share the connections, each request going to
            /// whichever is free: a slow handler holds up no request but
            /// its own. Threads the load doesn't need are parked.
            /// WebSockets are all on one thread more, so their routes
            /// reach every socket.
            shared,
        };
    };

    /// Binds, then serves from a thread of its own until `destroy`.
    pub fn create(gpa: std.mem.Allocator, router: *const Router, opts: Options) !*Server {
        if (router.needs_fibers and !opts.fibers) return error.RouterHasNoIo;
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        const trusted = try address.parseNetworks(gpa, opts.trusted_proxies);
        errdefer gpa.free(trusted);
        self.* = .{
            .gpa = gpa,
            .host = .{ .gpa = gpa, .router = router, .trusted_proxies = trusted },
            .wake = try xev.Async.init(),
            .timer = try xev.Timer.init(),
            .mode = undefined,
        };
        errdefer self.wake.deinit();
        self.host.sockets = &self.sockets;
        self.host.pendings = &self.pendings;
        if (opts.workers != 1) {
            try self.startPool(opts);
            return self;
        }
        const loop = if (opts.tls) |tls| tls: {
            self.mode = .{ .tls = .{ .app = .{ .host = &self.host }, .server = undefined } };
            const t = &self.mode.tls;
            t.server = try .init(gpa, &t.app, .{
                .address = opts.address,
                .port = opts.port,
                .cert_path = tls.cert_path,
                .key_path = tls.key_path,
                .max_idle_timeout = opts.quic.idle_timeout_ms,
                .max_handshakes_per_source = opts.quic.handshakes_per_source,
                .http1 = .{ .tls = true, .max_connections = opts.max_connections },
            });
            break :tls &t.server.own_loop;
        } else plain: {
            self.mode = .{ .plain = .{ .loop = try xev.Loop.init(.{}), .http = undefined } };
            const p = &self.mode.plain;
            errdefer p.loop.deinit();
            p.http = try http1.Server.init(gpa, .{
                .tls = false,
                .port = opts.port,
                .alt_svc = false,
                .max_connections = opts.max_connections,
            }, .{ .address = opts.address, .quic_port = opts.port });
            errdefer p.http.deinit();
            try p.http.start(&p.loop, http1.handlersFor(Host, &self.host), null);
            break :plain &p.loop;
        };
        errdefer self.stopped();
        // Before its thread starts: the loop is this thread's till then.
        if (opts.fibers) {
            self.fibers = try .create(gpa, loop);
            self.host.fibers = &self.fibers.?.host;
        }
        self.wake.wait(loop, &self.wake_c, Server, self, onWake);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    fn startPool(self: *Server, opts: Options) !void {
        const gpa = self.gpa;
        const pool: Pool = if (opts.tls) |tls| .{ .tls = try .create(gpa, .{
            .address = opts.address,
            .port = opts.port,
            .cert_path = tls.cert_path,
            .key_path = tls.key_path,
            .max_idle_timeout = opts.quic.idle_timeout_ms,
            .max_handshakes_per_source = opts.quic.handshakes_per_source,
            .http1 = .{ .tls = true, .max_connections = opts.max_connections },
        }, .{ .workers = opts.workers }) } else .{
            .plain = try .create(gpa, .{
                .tls = false,
                .port = opts.port,
                .alt_svc = false,
                .max_connections = opts.max_connections,
            }, .{ .address = opts.address, .quic_port = opts.port }, .{
                .workers = opts.workers,
                .balance = switch (opts.scheduler) {
                    // A fiber needs a loop under it, which the queue's workers lack.
                    .auto => if (opts.fibers) .auto else http1.Pool.Balance.preferred,
                    .loops => .auto,
                    .shared => if (opts.fibers) return error.FibersNeedLoops else .shared,
                },
                // Beside a shared queue, which serves no WebSocket.
                .loops = if (self.host.router.hasUpgrades()) 1 else 0,
            }),
        };
        errdefer switch (pool) {
            inline else => |p| p.destroy(),
        };
        const workers = try gpa.alloc(Worker, switch (pool) {
            inline else => |p| p.count(),
        });
        errdefer gpa.free(workers);
        for (workers) |*w| {
            w.* = .{ .host = self.host };
            w.host.sockets = &w.sockets;
            w.host.pendings = &w.pendings;
            w.app = .{ .host = &w.host };
        }
        self.mode = .{ .pool = .{ .pool = pool, .workers = workers } };
        errdefer for (workers) |*w| if (w.fibers) |f| f.destroy(gpa);
        if (opts.fibers) for (workers, 0..) |*w, i| {
            w.fibers = try .create(gpa, switch (pool) {
                .plain => |p| p.eventLoop(i),
                .tls => |p| p.server(i).eventLoop(),
            });
            w.host.fibers = &w.fibers.?.host;
        };
        switch (pool) {
            .plain => |p| {
                const handlers = try gpa.alloc(http1.Handlers, workers.len);
                defer gpa.free(handlers);
                // A shared queue's workers come first, and take no upgrade.
                for (workers, handlers, 0..) |*w, *h, i| {
                    h.* = http1.handlersFor(Host, &w.host);
                    if (i < p.queued()) h.upgrade = null;
                }
                try p.start(handlers);
            },
            .tls => |p| {
                const apps = try gpa.alloc(*App, workers.len);
                defer gpa.free(apps);
                for (workers, apps) |*w, *a| a.* = &w.app;
                try p.start(apps);
            },
        }
    }

    /// Any thread: stops taking connections, and stops once those open are
    /// done, or `grace_ms` has passed. Then `destroy`.
    pub fn drain(self: *Server, grace_ms: u32) void {
        if (self.mode == .pool) return switch (self.mode.pool.pool) {
            inline else => |p| p.drain(grace_ms),
        };
        const thread = self.thread orelse return;
        self.drain_until.store(quic.sys.nanoTimestamp() + @as(i64, grace_ms) * std.time.ns_per_ms, .release);
        self.wake.notify() catch {};
        thread.join();
        self.thread = null;
    }

    /// Any thread: stops now, unless drained already. Blocking handlers
    /// still running are canceled, their clients gone, and waited for: one
    /// that never reaches a cancelation point holds it until it returns.
    pub fn destroy(self: *Server) void {
        self.drain(0);
        self.stopped();
        self.gpa.free(self.host.trusted_proxies);
        self.gpa.destroy(self);
    }

    pub fn port(self: *const Server) u16 {
        return switch (self.mode) {
            .plain => |*p| p.http.port(),
            .pool => |*p| switch (p.pool) {
                inline else => |pool| pool.port(),
            },
            .tls => |*t| t.server.port(),
        };
    }

    /// What the mode holds, freed once its loop is done.
    fn stopped(self: *Server) void {
        switch (self.mode) {
            .plain => |*p| {
                p.http.deinit();
                p.loop.deinit();
            },
            .tls => |*t| t.server.deinit(),
            .pool => |*p| {
                switch (p.pool) {
                    inline else => |pool| pool.destroy(),
                }
                for (p.workers) |*w| {
                    if (w.fibers) |f| f.destroy(self.gpa);
                    w.sockets.deinit(self.gpa);
                    w.pendings.deinit();
                }
                self.gpa.free(p.workers);
            },
        }
        // After what may still tell the host a request is gone.
        if (self.fibers) |f| f.destroy(self.gpa);
        self.sockets.deinit(self.gpa);
        self.pendings.deinit();
        self.timer.deinit();
        self.wake.deinit();
    }

    fn run(self: *Server) void {
        switch (self.mode) {
            .plain => |*p| p.http.run() catch {},
            .tls => |*t| t.server.run() catch |err| std.log.scoped(.http).err("server: {t}", .{err}),
            .pool => unreachable, // its threads are the pool's
        }
    }

    fn onWake(self_opt: ?*Server, loop: *xev.Loop, _: *xev.Completion, r: xev.Async.WaitError!void) xev.CallbackAction {
        const self = self_opt orelse return .disarm;
        _ = r catch {};
        switch (self.mode) {
            .plain => |*p| p.http.drain(),
            .tls => |*t| t.server.drain(.{}),
            .pool => unreachable,
        }
        self.check(loop);
        return .rearm; // a stopped loop ends armed or not
    }

    /// Stops a drain that's done, or past its time; else looks again soon.
    fn check(self: *Server, loop: *xev.Loop) void {
        const drained = switch (self.mode) {
            .plain => |*p| p.http.isDrained(),
            .tls => |*t| t.server.isDrained(),
            .pool => unreachable,
        };
        if (drained or quic.sys.nanoTimestamp() >= self.drain_until.load(.acquire)) return switch (self.mode) {
            .plain => |*p| p.http.stop(),
            .tls => |*t| t.server.stop(),
            .pool => unreachable,
        };
        self.timer.run(loop, &self.timer_c, 20, Server, self, onTimer);
    }

    fn onTimer(self_opt: ?*Server, loop: *xev.Loop, _: *xev.Completion, r: xev.Timer.RunError!void) xev.CallbackAction {
        _ = r catch {};
        self_opt.?.check(loop);
        return .disarm;
    }
};

/// The `tls` mode's handler: quic-zig's callbacks handed to the server's `Host`.
const App = struct {
    pub const protocol: event_loop.Protocol = .h3;

    host: *Host,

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
    pub fn onHttpWritable(self: *App, ex: *event_loop.Exchange) void {
        self.host.onHttpWritable(ex);
    }
    pub fn onLoopTurn(self: *App) void {
        self.host.onLoopTurn();
    }
    pub fn onWsUpgrade(self: *App, req: *event_loop.WsRequest, path: []const u8) void {
        self.host.onWsUpgrade(req, path);
    }
    pub fn onWsMessage(self: *App, ws: *event_loop.WsConn, data: []const u8, kind: event_loop.WsMessageKind) void {
        self.host.onWsMessage(ws, data, kind);
    }
    pub fn onWsClose(self: *App, ws: *event_loop.WsConn, code: u16, reason: []const u8) void {
        self.host.onWsClose(ws, code, reason);
    }
};
