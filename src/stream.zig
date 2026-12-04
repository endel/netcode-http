//! A blocking handler's streams: its answer as it's made (`Stream`), and
//! events over it (`Events`); a request's body as it arrives (`BodyReader`).

const std = @import("std");
const Mailbox = @import("quic").Mailbox;
const Call = @import("context.zig").Call;

/// A blocking handler's answer as it's made (`Context.stream`): its head,
/// then each `write`, one trip to the loop, waiting while the client is
/// behind. It ends when the handler returns; an error from it, or a
/// deadline passed, cuts it off, so the client can tell.
pub const Stream = struct {
    call: *Call,
    /// Run on the loop by the transport (`Host`): takes `pieces`, then sets
    /// `taken`, and `room` once the client can take more.
    post: Mailbox.Post,
    pieces: []const []const u8 = &.{},
    taken: std.Io.Event = .unset,
    room: std.Io.Event = .unset,
    /// The client left, or the head couldn't go: set before either event.
    closed: bool = false,
    /// A wait was canceled: the stream is done for.
    broken: bool = false,
    /// The loop's own: the client is behind, and `onHttpWritable` will say when it isn't.
    room_owed: bool = false,
    /// What a `writer`'s `error.WriteFailed` was.
    err: ?anyerror = null,

    pub fn write(self: *Stream, bytes: []const u8) !void {
        return self.writeAll(&.{bytes});
    }

    /// `pieces` in one trip to the loop.
    pub fn writeAll(self: *Stream, pieces: []const []const u8) !void {
        if (self.broken) return error.Canceled;
        self.pieces = pieces;
        self.taken = .unset;
        self.room = .unset;
        const loop = self.call.loop.?;
        loop.expect(); // off the loop: see `Call.loop`
        loop.post(&self.post);
        self.taken.waitUncancelable(self.call.io); // a loop turn: `pieces` are the caller's till then
        self.room.wait(self.call.io) catch |err| {
            self.broken = true;
            return err;
        };
        if (self.closed) return error.Closed;
    }

    /// `print`, JSON and the like gather in `buf`, and go in a trip when it
    /// fills or on `flush`. Its `error.WriteFailed` is `err`.
    pub fn writer(self: *Stream, buf: []u8) Writer {
        return .{ .stream = self, .interface = .{ .vtable = &.{ .drain = Writer.drain }, .buffer = buf } };
    }

    pub const Writer = struct {
        stream: *Stream,
        interface: std.Io.Writer,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Writer = @alignCast(@fieldParentPtr("interface", w));
            var pieces: [16][]const u8 = undefined;
            pieces[0] = w.buffered();
            var n: usize = 1;
            var taken: usize = 0;
            const head = data[0 .. data.len - 1];
            for (head) |d| {
                if (n == pieces.len) break;
                pieces[n] = d;
                n += 1;
                taken += d.len;
            } else for (0..splat) |_| {
                if (n == pieces.len) break;
                pieces[n] = data[data.len - 1];
                n += 1;
                taken += data[data.len - 1].len;
            }
            self.stream.writeAll(pieces[0..n]) catch |err| {
                self.stream.err = err;
                return error.WriteFailed;
            };
            w.end = 0;
            return taken;
        }
    };
};

/// A body as it arrives (`endpoint.BodyStream`): the loop queues its
/// pieces, a blocking handler reads them. Each is its own allocation, freed
/// once read, so a reader that keeps up holds little of a large upload.
pub const BodyReader = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    head: ?*Piece = null,
    tail: ?*Piece = null,
    /// Into `head`, read so far.
    at: usize = 0,
    ended: bool = false,
    failed: ?anyerror = null,

    /// Its bytes follow it in the same allocation, from `smp_allocator`:
    /// queued on the loop, freed on the reader's thread.
    const Piece = struct {
        next: ?*Piece = null,
        len: usize,

        fn bytes(p: *Piece) []u8 {
            const base: [*]u8 = @ptrCast(p);
            return (base + @sizeOf(Piece))[0..p.len];
        }

        fn free(p: *Piece) void {
            const base: [*]align(@alignOf(Piece)) u8 = @ptrCast(p);
            std.heap.smp_allocator.free(base[0 .. @sizeOf(Piece) + p.len]);
        }
    };

    /// Up to `buf.len` bytes, waiting for some; 0 once the body has ended.
    /// The client leaving or the deadline cancels the wait.
    pub fn read(self: *BodyReader, buf: []u8) !usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.head == null) {
            if (self.failed) |err| return err;
            if (self.ended) return 0;
            try self.cond.wait(self.io, &self.mutex);
        }
        const p = self.head.?;
        const n = @min(buf.len, p.len - self.at);
        @memcpy(buf[0..n], p.bytes()[self.at..][0..n]);
        self.at += n;
        if (self.at == p.len) {
            self.head = p.next;
            if (self.head == null) self.tail = null;
            self.at = 0;
            p.free();
        }
        return n;
    }

    /// On the loop: `data` queued for the reader.
    pub fn push(self: *BodyReader, data: []const u8) !void {
        const raw = try std.heap.smp_allocator.alignedAlloc(u8, .of(Piece), @sizeOf(Piece) + data.len);
        const p: *Piece = @ptrCast(raw.ptr);
        p.* = .{ .len = data.len };
        @memcpy(p.bytes(), data);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.tail) |t| t.next = p else self.head = p;
        self.tail = p;
        self.cond.signal(self.io);
    }

    /// On the loop: the body ended, or failed with `err`.
    pub fn end(self: *BodyReader, err: ?anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.ended = true;
        if (self.failed == null) self.failed = err;
        self.cond.signal(self.io);
    }

    /// Once nothing reads it: what's left freed.
    pub fn deinit(self: *BodyReader) void {
        while (self.head) |p| {
            self.head = p.next;
            p.free();
        }
    }
};

/// An answer that outlives its handler (`Context.emitter`): the handler, on
/// the loop, hands it to the app, and any thread writes to it from then
/// on, a server-sent event to each of a game's watchers say, with no task
/// held per client. Each `send` is copied, and written from the sending
/// thread where the transport can, on the client's loop otherwise. A
/// client that is `behind_mark` behind is cut off rather than waited for,
/// as is one whose write fails; `send` is false from then on, and once the
/// client has left. `release` it exactly once.
pub const Emitter = struct {
    gpa: std.mem.Allocator,
    mailbox: *Mailbox,
    /// The transport's, on the loop: the request, until the client is gone.
    owner: ?*anyopaque,
    on_loop: *const fn (*Mailbox.Post) void,
    /// The holder's, the loop's, and one per message on its way.
    refs: std.atomic.Value(u32) = .init(2),
    lock: std.atomic.Value(bool) = .init(false),
    /// Under `lock`: nothing more is posted.
    closed: bool = false,
    /// A message's memory kept for the next, so a steady emitter allocates nothing.
    spare: std.atomic.Value(?*Msg) = .init(null),

    /// What a client may leave unread before it is cut off.
    pub const behind_mark = 256 * 1024;
    /// The spare is at least this, and nothing larger is kept as one.
    const spare_min = 64;
    const spare_max = 1024;

    pub const Msg = struct {
        post: Mailbox.Post,
        emitter: *Emitter,
        len: usize,
        cap: usize,
        /// The holder let go: the stream ends whole.
        finish: bool,

        pub fn bytes(m: *Msg) []const u8 {
            return m.room()[0..m.len];
        }

        fn room(m: *Msg) []u8 {
            return m.raw()[@sizeOf(Msg)..];
        }

        /// The allocation: this, then `cap` bytes.
        fn raw(m: *Msg) []align(@alignOf(Msg)) u8 {
            return @as([*]align(@alignOf(Msg)) u8, @ptrCast(m))[0 .. @sizeOf(Msg) + m.cap];
        }
    };

    /// The transport's, in the handler: an emitter over `mailbox`'s client,
    /// its messages run by `on_loop`.
    pub fn open(gpa: std.mem.Allocator, mailbox: *Mailbox, owner: *anyopaque, on_loop: *const fn (*Mailbox.Post) void) !*Emitter {
        const f = try gpa.create(Emitter);
        f.* = .{ .gpa = gpa, .mailbox = mailbox, .owner = owner, .on_loop = on_loop };
        mailbox.expect(); // watched for as long as it's open, whatever is owed
        return f;
    }

    /// The transport's, on the loop, once the client is done with or
    /// gone: no `send` posts after this.
    pub fn close(self: *Emitter) void {
        self.owner = null;
        self.acquire();
        self.closed = true;
        self.lock.store(false, .release);
        self.mailbox.forget();
        self.unref();
    }

    fn acquire(self: *Emitter) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    /// Any thread: `pieces` as one write. False when the client is gone.
    pub fn send(self: *Emitter, pieces: []const []const u8) bool {
        return self.post(pieces, false);
    }

    /// A server-sent event of one line of `data`; `name` null for a plain message.
    pub fn event(self: *Emitter, name: ?[]const u8, data: []const u8) bool {
        if (name) |n| return self.post(&.{ "event: ", n, "\ndata: ", data, "\n\n" }, false);
        return self.post(&.{ "data: ", data, "\n\n" }, false);
    }

    /// The holder is done: the stream ends, unless it already has.
    pub fn release(self: *Emitter) void {
        _ = self.post(&.{}, true);
        self.unref();
    }

    fn post(self: *Emitter, pieces: []const []const u8, finish: bool) bool {
        var len: usize = 0;
        for (pieces) |piece| len += piece.len;
        const m = self.take(len) orelse return false;
        m.post = .{ .run = self.on_loop };
        m.emitter = self;
        m.len = len;
        m.finish = finish;
        var at: usize = 0;
        for (pieces) |piece| {
            @memcpy(m.room()[at..][0..piece.len], piece);
            at += piece.len;
        }
        {
            self.acquire();
            defer self.lock.store(false, .release);
            if (self.closed) {
                self.give(m);
                return false;
            }
            if (finish) self.closed = true;
            _ = self.refs.fetchAdd(1, .monotonic);
            self.mailbox.expect(); // off the loop: it is watched while this is open
        }
        // Written from here where the transport can, with no thread woken,
        // and outside the lock: that write may `close` the emitter.
        self.mailbox.deliver(&m.post);
        return true;
    }

    /// The transport's, once a message has run.
    pub fn drop(self: *Emitter, m: *Msg) void {
        self.give(m);
        self.unref();
    }

    fn unref(self: *Emitter) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.spare.swap(null, .acquire)) |m| self.free(m);
        self.gpa.destroy(self);
    }

    /// The spare if it fits. Allocating each on the writer's thread and
    /// freeing it on the loop's would hand the allocator's memory from
    /// one to the other for good.
    fn take(self: *Emitter, len: usize) ?*Msg {
        if (self.spare.swap(null, .acquire)) |m| {
            if (m.cap >= len) return m;
            self.free(m);
        }
        // A size class, so messages that vary a little share a spare.
        const cap = if (len > spare_max) len else std.math.ceilPowerOfTwoAssert(usize, @max(len, spare_min));
        const bytes = self.gpa.alignedAlloc(u8, .of(Msg), @sizeOf(Msg) + cap) catch return null;
        const m: *Msg = @ptrCast(bytes.ptr);
        m.cap = cap;
        return m;
    }

    fn give(self: *Emitter, m: *Msg) void {
        if (m.cap > spare_max) return self.free(m);
        if (self.spare.swap(m, .acq_rel)) |old| self.free(old);
    }

    fn free(self: *Emitter, m: *Msg) void {
        self.gpa.free(m.raw());
    }
};

/// Server-sent events (`text/event-stream`), from a blocking handler (`Context.events`).
pub const Events = struct {
    stream: *Stream,

    /// An event, `name` null for a plain message; each line of `data` its
    /// own `data:`. One trip, unless it has more than 20 lines.
    pub fn send(self: Events, name: ?[]const u8, data: []const u8) !void {
        var pieces: [64][]const u8 = undefined;
        var n: usize = 0;
        if (name) |e| {
            pieces[0..3].* = .{ "event: ", e, "\n" };
            n = 3;
        }
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (n + 4 > pieces.len) {
                try self.stream.writeAll(pieces[0..n]);
                n = 0;
            }
            pieces[n..][0..3].* = .{ "data: ", line, "\n" };
            n += 3;
        }
        pieces[n] = "\n";
        try self.stream.writeAll(pieces[0 .. n + 1]);
    }

    /// `: text`, which events' readers skip: keeps a quiet stream from
    /// looking dead to a proxy.
    pub fn comment(self: Events, text: []const u8) !void {
        return self.stream.writeAll(&.{ ": ", text, "\n\n" });
    }
};
