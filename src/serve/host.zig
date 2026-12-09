//! A `Router` served from quic-zig's `onHttpHead` callbacks: HTTP/1.1 on the
//! TCP listener and HTTP/3 on QUIC alike. `Host` takes the callbacks' names,
//! so a server built on `http1.handlersFor` takes it as its handler, and an
//! embedding one passes its own on (README).
//!
//! A request no route has is passed on inside its head's callback: on
//! HTTP/1.1 to the static files or a 404, on HTTP/3 to a 404.

const std = @import("std");
const event_loop = @import("quic").event_loop;
const Exchange = event_loop.Exchange;
const websocket = @import("../websocket.zig");
const WebSocket = websocket.WebSocket;
const Mailbox = @import("quic").Mailbox;
const reaper_mod = @import("reaper.zig");
const Reaper = reaper_mod.Reaper;
const context = @import("../context.zig");
const Stream = @import("../stream.zig").Stream;
const FiberIo = @import("../fiber_io.zig");
const Emitter = @import("../stream.zig").Emitter;
const BodyReader = @import("../stream.zig").BodyReader;
const router_mod = @import("../router.zig");
const Router = router_mod.Router;
const address = @import("../address.zig");

/// A body of known length is reserved up to this much at its head.
const eager_body = 1 << 20;

/// A loop's fibers (`Server.Options.fibers`): their `Io`, what it hops to,
/// and the host's requests on them.
pub const LoopFibers = struct {
    base: std.Io.Threaded,
    io: FiberIo,
    host: Host.Fibers,

    /// On `loop`, before its thread runs it.
    pub fn create(gpa: std.mem.Allocator, loop: *FiberIo.xev.Loop) !*LoopFibers {
        const f = try gpa.create(LoopFibers);
        errdefer gpa.destroy(f);
        f.base = .init(gpa, .{});
        errdefer f.base.deinit();
        try f.io.init(gpa, loop, f.base.io(), 2);
        f.host = .{ .io = &f.io };
        return f;
    }

    /// Once the loop's thread is done, and nothing calls the host.
    pub fn destroy(f: *LoopFibers, gpa: std.mem.Allocator) void {
        f.io.deinit();
        f.base.deinit();
        gpa.destroy(f);
    }
};

pub const Host = struct {
    router: *const Router,
    gpa: std.mem.Allocator,
    /// The proxies in front, such as routez: a request from one is the
    /// client its `X-Forwarded-For` names (`Request.client`). List every
    /// proxy on the way in, not just the nearest (`address.parseNetworks`).
    trusted_proxies: []const address.Network = &.{},
    /// Where WebSocket routes' sockets are kept: the app's, one per loop,
    /// since a `Host` may live no longer than a callback. Without one, an
    /// upgrade is declined.
    sockets: ?*websocket.Sockets = null,
    /// Where requests' state is kept between them: the app's, one per loop,
    /// as `sockets` is. Without one, each request's is allocated and freed.
    pendings: ?*Pendings = null,
    /// Handlers that asked for `io` run as its fibers, on this loop's
    /// thread, where they'd be tasks of the router's `Io`.
    fibers: ?*Fibers = null,

    /// A request's own, from its head to its answer.
    const Pending = struct {
        arena: std.heap.ArenaAllocator,
        /// Where `release` returns it.
        pool: ?*Pendings,
        next: ?*Pending = null,
        /// What its arena holds of its pool's `large` while kept there.
        kept: usize = 0,
        /// Null once the client is gone, while a blocking handler still holds it.
        ex: ?*Exchange,
        call: context.Call,
        found: router_mod.Found,
        body: std.ArrayList(u8) = .empty,
        content_length: ?u64,
        /// A blocking handler's, once it's started.
        off: ?*OffLoop = null,
        /// Its handler, when it runs as a fiber.
        fiber: ?*OnFiber = null,
        /// What is left to send of a body past `writable_mark`.
        rest: []const u8 = "",
        /// The answer, once the handler made it one: the request lives as long.
        emitter: ?*Emitter = null,
        /// A streamed body's bytes so far, against `max_body`.
        streamed_len: usize = 0,

        fn destroy(p: *Pending) void {
            const gpa = p.arena.child_allocator;
            p.arena.deinit();
            gpa.destroy(p);
        }
    };

    comptime {
        std.debug.assert(@sizeOf(Pending) <= 512); // smp_allocator's 512 B class, one per request in flight
    }

    /// From here quic-zig's HTTP/1.1 and HTTP/3 alike owe `onHttpWritable`:
    /// their own marks, copied (TODO/streaming.md).
    const writable_mark = 64 * 1024;
    /// What a file's answer reads at a time.
    const file_chunk = 16 * 1024;

    /// A blocking handler's task, in its request's arena. It posts `done`
    /// when the handler returns, and the reaper `task.reaped` once it's
    /// collected, which frees the request.
    const OffLoop = struct {
        p: *Pending,
        reaper: *Reaper,
        task: reaper_mod.Task,
        done: Mailbox.Post = .{ .run = doneOffLoop },
        /// The handler returned an error: a stream it started is cut off.
        failed: bool = false,
        stream: Stream,
    };

    const OnFiber = struct {
        future: std.Io.Future(void) = undefined,
        state: enum { running, finished, leaving } = .running,
        /// In `Fibers.done`.
        next: ?*Pending = null,
        stream: Stream,
    };

    /// The requests whose handlers are fibers of one loop's `Io`. A fiber
    /// answers where it is; its request is freed between the loop's turns
    /// (`onLoopTurn`): awaiting or canceling a fiber runs the others, and
    /// the loop, which a callback must not.
    pub const Fibers = struct {
        io: *FiberIo,
        /// To free: returned and answered (`finished`), or its client
        /// left while it ran, to cancel first (`leaving`).
        done: ?*Pending = null,
        /// Requests whose fiber isn't freed yet, running or done.
        unfreed: usize = 0,

        /// Whether there was any to free.
        fn collect(self: *Fibers) bool {
            const io = self.io.io();
            var any = false;
            while (self.done) |p| : (any = true) {
                const on = p.fiber.?;
                self.done = on.next;
                if (on.state == .leaving) on.future.cancel(io) else on.future.await(io);
                self.unfreed -= 1;
                release(p);
            }
            return any;
        }

        fn push(self: *Fibers, p: *Pending, state: @FieldType(OnFiber, "state")) void {
            const on = p.fiber.?;
            on.state = state;
            on.next = self.done;
            self.done = p;
        }
    };

    pub fn init(gpa: std.mem.Allocator, router: *const Router) Host {
        return .{ .router = router, .gpa = gpa };
    }

    /// An upgrade to a WebSocket route (`Scope.ws`): its scope's middleware
    /// and `open` decide, then `ready` hears of the socket. False when no
    /// route takes it, `req` left for the caller: an app's own sockets.
    pub fn upgrade(self: *Host, req: *event_loop.WsRequest, path: []const u8) bool {
        const sockets = self.sockets orelse return false;
        const head: context.Request = .{ .method = .GET, .target = path, .headers = req.headers() };
        const found = self.router.findUpgrade(&head) orelse return false;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var call: context.Call = .{ .request = head, .response = .init(arena.allocator()), .route = found.target.?.pattern };
        call.request.client = address.clientOf(req.peerAddress(), head.headers, self.trusted_proxies);
        call.request.from_proxy = address.isProxy(req.peerAddress(), self.trusted_proxies);
        if (!found.before(&call)) found.run(&call);
        // Answered, or refused with an error: no socket.
        if (call.response.answered) {
            req.reject(call.response.status);
            return true;
        }
        const conn = req.accept(.{ .headers = call.response.headers.items }) catch return true;
        const target = found.target.?;
        const ws = self.gpa.create(WebSocket) catch {
            conn.close(1011, "");
            return true;
        };
        ws.* = .{ .conn = conn, .app = target.app, .hooks = target.ws_hooks.? };
        sockets.map.put(self.gpa, conn.id(), ws) catch {
            self.gpa.destroy(ws);
            conn.close(1011, "");
            return true;
        };
        if (ws.hooks.ready) |ready| ready(ws, &call);
        return true;
    }

    /// A message for a route's socket: false when `conn` isn't one.
    pub fn message(self: *Host, conn: *event_loop.WsConn, data: []const u8, kind: WebSocket.Kind) bool {
        const ws = (self.sockets orelse return false).map.get(conn.id()) orelse return false;
        ws.hooks.message(ws, data, kind);
        return true;
    }

    /// A route's socket closed: false when `conn` isn't one.
    pub fn closed(self: *Host, conn: *event_loop.WsConn, code: u16, reason: []const u8) bool {
        const ws = ((self.sockets orelse return false).map.fetchSwapRemove(conn.id()) orelse return false).value;
        if (ws.hooks.close) |close| close(ws, code, reason);
        self.gpa.destroy(ws);
        return true;
    }

    /// `upgrade`, with no app's own sockets to leave a request to.
    pub fn onWsUpgrade(self: *Host, req: *event_loop.WsRequest, path: []const u8) void {
        if (!self.upgrade(req, path)) req.reject(404);
    }

    pub fn onWsMessage(self: *Host, conn: *event_loop.WsConn, data: []const u8, kind: WebSocket.Kind) void {
        _ = self.message(conn, data, kind);
    }

    pub fn onWsClose(self: *Host, conn: *event_loop.WsConn, code: u16, reason: []const u8) void {
        _ = self.closed(conn, code, reason);
    }

    pub fn onHttpHead(self: *Host, ex: *Exchange) void {
        const method = std.meta.stringToEnum(context.Method, ex.method) orelse return ex.pass();
        // Routed on the head's own slices: a request no route has costs nothing.
        const head: context.Request = .{ .method = method, .target = ex.target, .headers = ex.headers };
        const found = self.router.find(&head) orelse return ex.pass();
        const p = self.acquire() catch return ex.abort();
        const arena = p.arena;
        p.* = .{ .arena = arena, .pool = self.pendings, .ex = ex, .call = .{ .request = head, .response = undefined, .route = if (found.target) |t| t.pattern else "", .emitter_opener = openEmitter }, .found = found, .content_length = ex.content_length };
        const a = p.arena.allocator();
        p.call.response = .init(a);
        p.call.request = copyHead(a, &head) catch return fail(p, 500);
        p.call.request.client = address.clientOf(ex.peerAddress(), head.headers, self.trusted_proxies);
        p.call.request.from_proxy = address.isProxy(ex.peerAddress(), self.trusted_proxies);
        ex.user_data = p;
        if (p.found.before(&p.call)) return answer(p);
        const target = found.target orelse {
            found.run(&p.call);
            return answer(p);
        };
        if ((ex.content_length orelse 0) > target.max_body) return fail(p, 413);
        if (target.streams_body) {
            const io = self.ioFor(target) orelse return fail(p, 500);
            const reader = a.create(BodyReader) catch return fail(p, 500);
            reader.* = .{ .io = io };
            p.call.body = reader;
            return self.start(p);
        }
        if (ex.content_length) |n| p.body.ensureTotalCapacityPrecise(a, @min(n, eager_body)) catch return fail(p, 500);
    }

    pub fn onHttpBody(_: *Host, ex: *Exchange, data: []const u8) void {
        const p = pendingOf(ex) orelse return;
        if (p.call.body) |reader| {
            if (reader.ended) return;
            p.streamed_len += data.len;
            if (p.streamed_len > p.found.target.?.max_body) return reader.end(error.PayloadTooLarge);
            reader.push(data) catch reader.end(error.OutOfMemory);
            return;
        }
        const a = p.arena.allocator();
        const len = p.body.items.len + data.len;
        if (len > p.found.target.?.max_body) return fail(p, 413);
        // Past what the head reserved: once to its whole length, not by halves in the arena.
        if (len > p.body.capacity) if (p.content_length) |n| p.body.ensureTotalCapacityPrecise(a, @max(n, len)) catch return fail(p, 500);
        p.body.appendSlice(a, data) catch fail(p, 500);
    }

    pub fn onHttpEnd(self: *Host, ex: *Exchange) void {
        const p = pendingOf(ex) orelse return;
        if (p.call.body) |reader| return reader.end(null);
        p.call.request.body = p.body.items;
        if (p.found.target.?.offLoop()) return self.start(p);
        p.found.run(&p.call);
        answer(p);
    }

    /// quic-zig's, on the loop's thread between the loop's turns: the
    /// fibers that can run do, and those done with are freed.
    pub fn onLoopTurn(self: *Host) void {
        const f = self.fibers orelse return;
        while (true) {
            f.io.runReady();
            if (!f.collect()) return;
        }
    }

    /// Off the loop's callbacks: a fiber, or a task of its scope's `Io`.
    fn start(self: *Host, p: *Pending) void {
        const target = p.found.target.?;
        if (self.fibersFor(target)) |f| return spawnFiber(p, f);
        spawn(p, target.runs_on orelse return fail(p, 500)); // as `ioFor`
    }

    /// What its handler does its I/O with, off the loop. None when it
    /// asked for `io` and there are no fibers here nor an `Io` of the
    /// router's: `Server.create` refuses that.
    fn ioFor(self: *const Host, target: *const Router.Target) ?std.Io {
        if (self.fibersFor(target)) |f| return f.io.io();
        return if (target.runs_on) |r| r.io else null;
    }

    /// A `blocking` scope's handlers stay its `Io`'s: they may block a thread.
    fn fibersFor(self: *const Host, target: *const Router.Target) ?*Fibers {
        return if (target.asks_io) self.fibers else null;
    }

    fn spawnFiber(p: *Pending, fibers: *Fibers) void {
        const mailbox = p.ex.?.mailbox orelse return fail(p, 503);
        const target = p.found.target.?;
        if (target.gate) |g| if (!g.enter()) return fail(p, 503);
        const on = p.arena.allocator().create(OnFiber) catch return fail(p, 500);
        on.* = .{ .stream = .{ .call = &p.call, .post = .{ .run = streamOnLoop } } };
        const io = fibers.io.io();
        attach(p, io, mailbox, &on.stream);
        p.fiber = on;
        on.future = io.concurrent(runFiber, .{ p, fibers }) catch {
            detach(p);
            p.fiber = null;
            if (target.gate) |g| g.leave();
            return fail(p, 503);
        };
        fibers.unfreed += 1;
    }

    /// On the loop's thread, a stack of its own, outside the loop's
    /// callbacks: it answers where it is.
    fn runFiber(p: *Pending, fibers: *Fibers) void {
        const on = p.fiber.?;
        const gate = p.found.target.?.gate;
        const result = if (gate) |g| gated(g, p) else p.found.call(&p.call);
        if (gate) |g| g.leave();
        p.call.io = .failing; // `after` runs here
        p.call.loop = null;
        if (on.state == .leaving) return; // its client left: `collect` frees it
        var failed = false;
        result catch |err| {
            failed = true;
            p.found.failWith(&p.call, err);
        };
        if (p.call.response.streamed) endStreamed(p, !failed) else respond(p);
        fibers.push(p, .finished);
    }

    /// What a handler off the loop's callbacks reaches the loop with.
    fn attach(p: *Pending, io: std.Io, mailbox: *Mailbox, stream: *Stream) void {
        p.call.io = io;
        p.call.loop = mailbox;
        p.call.stream = stream;
    }

    fn detach(p: *Pending) void {
        p.call.io = .failing;
        p.call.loop = null;
        p.call.stream = null;
    }

    /// Its head is out: finished whole, or cut off so the client can tell.
    fn endStreamed(p: *Pending, whole: bool) void {
        const ex = p.ex orelse return;
        ex.user_data = null;
        if (whole) ex.finish() else ex.abort();
    }

    /// What was written has been read: a file's answer, or a blocking
    /// handler's stream, may write more.
    pub fn onHttpWritable(_: *Host, ex: *Exchange) void {
        const p = pendingOf(ex) orelse return;
        if (p.call.response.file != null) return pump(p);
        if (p.rest.len > 0) return pumpLarge(p);
        giveRoom(p, false);
    }

    pub fn onHttpGone(self: *Host, ex: *Exchange) void {
        const p = pendingOf(ex) orelse return;
        p.ex = null;
        if (p.emitter != null) return endEmitter(p);
        giveRoom(p, true);
        if (p.call.body) |reader| reader.end(error.Closed);
        if (p.fiber) |on| {
            if (on.state == .running) self.fibers.?.push(p, .leaving);
            return;
        }
        // Still running: cancel it. Otherwise its `done` is on the way.
        if (p.off) |off| {
            if (off.task.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) == null) off.reaper.end(&off.task);
            return;
        }
        release(p);
    }

    /// The handler as a task on `r.io`. Two posts come back: `done` when it
    /// returns, `task.reaped` when the reaper has collected it.
    fn spawn(p: *Pending, r: *Reaper) void {
        const mailbox = p.ex.?.mailbox orelse return fail(p, 503);
        const target = p.found.target.?;
        if (target.gate) |g| if (!g.enter()) return fail(p, 503);
        const off = p.arena.allocator().create(OffLoop) catch return fail(p, 500);
        off.* = .{ .p = p, .reaper = r, .stream = .{ .call = &p.call, .post = .{ .run = streamOnLoop } }, .task = .{
            .mailbox = mailbox,
            .reaped = .{ .run = reapedOffLoop },
            .deadline = if (target.deadline_ns) |ns| .fromNow(r.io, .{ .raw = .fromNanoseconds(ns), .clock = .awake }) else null,
        } };
        mailbox.expect(); // done
        mailbox.expect(); // task.reaped
        attach(p, r.io, mailbox, &off.stream);
        // Not `io.async`: with no thread free, Threaded runs that here, on the loop.
        off.task.future = r.io.concurrent(runOffLoop, .{off}) catch {
            mailbox.forget();
            mailbox.forget();
            detach(p);
            if (target.gate) |g| g.leave();
            return fail(p, 503);
        };
        p.off = off;
        if (off.task.deadline != null) r.arm(&off.task);
    }

    fn runOffLoop(off: *OffLoop) void {
        const p = off.p;
        const gate = p.found.target.?.gate;
        const result = if (gate) |g| gated(g, p) else p.found.call(&p.call);
        if (gate) |g| g.leave();
        // Lost to the deadline or the client: the answer is the reaper's, or nobody's.
        if (off.task.state.cmpxchgStrong(.running, .finished, .acq_rel, .acquire) == null) {
            result catch |err| {
                off.failed = true;
                p.found.failWith(&p.call, err);
            };
        }
        off.task.mailbox.post(&off.done);
    }

    /// The handler, once one of the gate's runs is free; waiting, it's canceled as it would be running.
    fn gated(g: *router_mod.Gate, p: *Pending) anyerror!void {
        try g.running.wait(p.call.io);
        defer g.running.post(p.call.io);
        return p.found.call(&p.call);
    }

    fn doneOffLoop(post: *Mailbox.Post) void {
        const off: *OffLoop = @alignCast(@fieldParentPtr("done", post));
        const p = off.p;
        p.call.io = .failing; // `after` runs here, on the loop
        p.call.loop = null;
        const state = off.task.state.load(.acquire);
        if (p.call.response.streamed) {
            endStreamed(p, state == .finished and !off.failed);
            if (state == .finished) off.reaper.end(&off.task);
            return;
        }
        switch (state) {
            .running => unreachable,
            .finished => {
                respond(p);
                off.reaper.end(&off.task);
            },
            .timed_out => {
                p.call.response.reset();
                p.call.response.fail(504);
                respond(p);
            },
            .abandoned => {},
        }
    }

    /// A stream's trip: its head the first time, then its pieces, on the loop.
    fn streamOnLoop(post: *Mailbox.Post) void {
        const s: *Stream = @alignCast(@fieldParentPtr("post", post));
        const p: *Pending = @alignCast(@fieldParentPtr("call", s.call));
        defer s.taken.set(p.call.io);
        pour(p, s) catch {
            s.closed = true;
        };
        if (!s.closed and p.ex.?.bufferedAmount() >= writable_mark) s.room_owed = true else s.room.set(p.call.io);
    }

    fn pour(p: *Pending, s: *Stream) !void {
        const ex = p.ex orelse return error.Closed;
        const res = &p.call.response;
        if (!res.streamed) {
            res.streamed = true;
            res.answered = true;
            var one: [1]context.Header = undefined;
            try ex.sendHead(res.status, try headOf(p, &one), null);
        }
        // One write, one chunk, for what fits here: an event is a handful of pieces.
        var buf: [4096]u8 = undefined;
        var len: usize = 0;
        for (s.pieces) |piece| {
            if (len + piece.len > buf.len) {
                if (len > 0) try ex.write(buf[0..len]);
                len = 0;
                if (piece.len > buf.len) {
                    try ex.write(piece);
                    continue;
                }
            }
            @memcpy(buf[len..][0..piece.len], piece);
            len += piece.len;
        }
        if (len > 0) try ex.write(buf[0..len]);
    }

    fn openEmitter(call: *context.Call) anyerror!*Emitter {
        const p: *Pending = @alignCast(@fieldParentPtr("call", call));
        if (p.off != null or call.loop != null) return error.NotOnLoop;
        if (call.response.answered) return error.Answered; // an emitter's included
        const ex = p.ex orelse return error.Closed;
        const mailbox = ex.mailbox orelse return error.NotStreamable;
        var one: [1]context.Header = undefined;
        const head = try headOf(p, &one);
        const f = try Emitter.open(p.arena.child_allocator, mailbox, p, emitterOnLoop);
        errdefer {
            f.close();
            f.release(); // the holder's, which the handler never got
        }
        try ex.sendHead(call.response.status, head, null);
        call.response.streamed = true;
        call.response.answered = true;
        p.emitter = f;
        return f;
    }

    /// An emitter's message, on its client's loop.
    fn emitterOnLoop(post: *Mailbox.Post) void {
        const m: *Emitter.Msg = @alignCast(@fieldParentPtr("post", post));
        const f = m.emitter;
        defer f.drop(m);
        const p: *Pending = @ptrCast(@alignCast(f.owner orelse return));
        const ex = p.ex.?;
        if (!m.finish and ex.bufferedAmount() < Emitter.behind_mark) {
            if (ex.write(m.bytes())) |_| return else |_| {}
        }
        ex.user_data = null;
        if (m.finish) ex.finish() else ex.abort();
        endEmitter(p);
    }

    fn endEmitter(p: *Pending) void {
        const f = p.emitter.?;
        p.emitter = null;
        f.close();
        release(p);
    }

    /// The stream's client caught up, or left: its writer goes on.
    fn giveRoom(p: *Pending, gone: bool) void {
        const s = p.call.stream orelse return;
        if (!s.room_owed) return;
        s.room_owed = false;
        s.closed = gone;
        s.room.set(p.call.io);
    }

    fn reapedOffLoop(post: *Mailbox.Post) void {
        const t: *reaper_mod.Task = @alignCast(@fieldParentPtr("reaped", post));
        const off: *OffLoop = @alignCast(@fieldParentPtr("task", t));
        release(off.p);
    }

    fn pendingOf(ex: *Exchange) ?*Pending {
        return @ptrCast(@alignCast(ex.user_data orelse return null));
    }

    fn fail(p: *Pending, status: u16) void {
        p.call.response.fail(status);
        answer(p);
    }

    /// Sends the answer, then frees the request; a file's once it's all out.
    fn answer(p: *Pending) void {
        if (p.emitter != null) return; // its answer is the emitter's, as it comes
        if (p.call.response.file != null and p.ex != null) return sendFile(p);
        if (p.call.response.body.len > writable_mark and p.ex != null) return sendLarge(p);
        respond(p);
        release(p);
    }

    /// A body past the mark, in pieces as the client takes them: given
    /// whole, the transport copies what the kernel won't take at once.
    fn sendLarge(p: *Pending) void {
        const body = p.call.response.body;
        if (!sendHead(p, body.len)) return;
        p.rest = body;
        pumpLarge(p);
    }

    fn pumpLarge(p: *Pending) void {
        const ex = p.ex.?;
        while (p.rest.len > 0 and ex.answer == .body) {
            // No more than brings it to the mark: what waits there is a copy.
            const room = writable_mark -| ex.bufferedAmount();
            if (room == 0) return;
            const n = @min(p.rest.len, room);
            ex.write(p.rest[0..n]) catch break;
            p.rest = p.rest[n..];
        }
        if (p.rest.len > 0 and ex.answer == .body) return;
        finish(p);
    }

    fn sendFile(p: *Pending) void {
        if (sendHead(p, p.call.response.file.?.len)) pump(p);
    }

    /// The head of an answer whose body follows in pieces. False when it
    /// couldn't go: the request is released.
    fn sendHead(p: *Pending, len: u64) bool {
        const ex = p.ex.?;
        var one: [1]context.Header = undefined;
        const headers = headOf(p, &one) catch {
            ex.user_data = null;
            ex.abort();
            release(p);
            return false;
        };
        ex.sendHead(p.call.response.status, headers, len) catch {
            ex.user_data = null;
            release(p);
            return false;
        };
        return true;
    }

    /// The last piece is out, or the client left.
    fn finish(p: *Pending) void {
        const ex = p.ex.?;
        ex.user_data = null;
        ex.finish();
        release(p);
    }

    /// A file's next pieces, while the client keeps up: `onHttpWritable`
    /// brings it back for the rest.
    fn pump(p: *Pending) void {
        const ex = p.ex.?;
        const f = p.call.response.file.?;
        var buf: [file_chunk]u8 = undefined;
        while (f.len > 0 and ex.answer == .body and ex.bufferedAmount() < writable_mark) {
            const n = f.file.readPositional(f.io, &.{buf[0..@min(buf.len, f.len)]}, f.offset) catch 0;
            if (n == 0) {
                ex.abort(); // shrank or failed: its length went out already, so cut it off
                break;
            }
            ex.write(buf[0..n]) catch break;
            f.offset += n;
            f.len -= n;
        }
        if (f.len > 0 and ex.answer == .body) return;
        finish(p);
    }

    /// Sends the answer, its middleware's `after` first, unless the client left.
    fn respond(p: *Pending) void {
        const ex = p.ex orelse return;
        ex.user_data = null;
        const res = &p.call.response;
        var one: [1]context.Header = undefined;
        ex.respond(res.status, headOf(p, &one) catch return ex.abort(), res.body);
    }

    /// The answer's headers, `after` middleware's included, its Content-Type
    /// first when it has one. Only Content-Type: in `one`, which the
    /// transport encodes before returning, as it does all of them.
    fn headOf(p: *Pending, one: *[1]context.Header) ![]const context.Header {
        for (p.found.middleware()) |m| if (m.after) |after| after(m.ctx, &p.call);
        const res = &p.call.response;
        if (res.headers.items.len == 0) {
            one[0] = .{ .name = "Content-Type", .value = res.content_type orelse return &.{} };
            return one;
        }
        const headers = try p.arena.allocator().alloc(context.Header, res.headers.items.len + 1);
        headers[0] = .{ .name = "Content-Type", .value = res.content_type orelse "" };
        @memcpy(headers[1..], res.headers.items);
        return if (res.content_type == null) headers[1..] else headers;
    }

    /// A request's state: one released before, its arena kept, or a new one.
    fn acquire(self: *Host) !*Pending {
        if (self.pendings) |pool| if (pool.pop()) |p| return p;
        const p = try self.gpa.create(Pending);
        p.arena = .init(self.gpa);
        return p;
    }

    /// Only once nothing holds it: a blocking handler's task is reaped first.
    fn release(p: *Pending) void {
        if (p.call.body) |reader| reader.deinit();
        if (p.call.response.file) |f| f.close();
        if (p.pool) |pool| if (pool.keep(p)) return;
        p.destroy();
    }
};

/// Requests' state, kept between them so a request costs no allocation
/// (`Host.pendings`). The app keeps it, one per loop: a `Host` may live no
/// longer than a callback. The Hosts sharing one share their `gpa`.
///
/// A request goes back to the one it came from, from whichever thread
/// ends it: with workers sharing their connections that isn't the one
/// that began it.
pub const Pendings = struct {
    lock: std.atomic.Value(bool) = .init(false),
    free: ?*Host.Pending = null,
    len: u32 = 0,
    /// At most this many kept; past it, a request's state is freed.
    max: u32 = 256,

    /// Bytes its requests keep past `kept_bytes` each.
    large: usize = 0,

    /// What each keeps of its arena whatever the others do.
    const kept_bytes = 8 * 1024 - 64; // with the arena's header, inside smp_allocator's 8 KiB class
    /// What one may keep when its request needed more, a page of HTML
    /// or an upload: past smp_allocator's classes every allocation is a mapping
    /// asked of the system and given back, a request at a time.
    const large_bytes = 2 * 1024 * 1024;
    /// And all of a pool's together, so a burst of large requests
    /// doesn't stay in memory for good.
    const large_budget = 32 * 1024 * 1024;

    /// Once its server has stopped, every request released.
    pub fn deinit(self: *Pendings) void {
        while (self.pop()) |p| p.destroy();
    }

    fn take(self: *Pendings) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn pop(self: *Pendings) ?*Host.Pending {
        self.take();
        defer self.lock.store(false, .release);
        const p = self.free orelse return null;
        self.free = p.next;
        self.len -= 1;
        self.large -= p.kept;
        p.kept = 0;
        return p;
    }

    /// A place in the pool, or null when it's full; and `bytes` of the
    /// budget, or 0 when they're small or it has no room.
    fn claim(self: *Pendings, bytes: usize) ?usize {
        self.take();
        defer self.lock.store(false, .release);
        if (self.len == self.max) return null;
        self.len += 1;
        if (bytes <= kept_bytes or self.large + bytes > large_budget) return 0;
        self.large += bytes;
        return bytes;
    }

    /// False when it's full: the caller frees `p`.
    fn keep(self: *Pendings, p: *Host.Pending) bool {
        p.kept = self.claim(@min(p.arena.queryCapacity(), large_bytes)) orelse return false;
        // As one block: the next request's buffer grows in place.
        _ = p.arena.reset(.{ .retain_with_limit = @max(p.kept, kept_bytes) });
        self.take();
        defer self.lock.store(false, .release);
        p.next = self.free;
        self.free = p;
        return true;
    }
};

/// `head`'s target and headers, copied into one allocation of `a`.
fn copyHead(a: std.mem.Allocator, head: *const context.Request) !context.Request {
    var size = head.target.len;
    for (head.headers) |h| size += h.name.len + h.value.len;
    const array = head.headers.len * @sizeOf(context.Header);
    const block = try a.alignedAlloc(u8, .of(context.Header), array + size);
    const headers = std.mem.bytesAsSlice(context.Header, block[0..array]);
    var bytes: []u8 = block[array..];
    const target = take(&bytes, head.target);
    for (head.headers, headers) |h, *out| out.* = .{ .name = take(&bytes, h.name), .value = take(&bytes, h.value) };
    return .{ .method = head.method, .target = target, .headers = headers };
}

fn take(bytes: *[]u8, s: []const u8) []const u8 {
    @memcpy(bytes.*[0..s.len], s);
    defer bytes.* = bytes.*[s.len..];
    return bytes.*[0..s.len];
}
