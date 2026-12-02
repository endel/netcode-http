//! What runs around a scope's routes: `before` at the request's head, ahead
//! of its body; `around` the handler, where it runs; and `after` on every
//! answer the routes send, theirs or one a `before` sent.
//!
//! ```zig
//! const auth: http.Bearer = .{ .token = opts.token };
//! const admin = try router.scope("/admin").with(&.{auth.middleware()});
//! try admin.get("/stats", app, stats);
//! ```

const std = @import("std");
const sys = @import("quic").sys;
const context = @import("context.zig");
const Address = @import("address.zig").Address;
const Call = context.Call;

pub const Middleware = struct {
    ctx: ?*const anyopaque = null,
    /// At the request's head, on the loop, before its body arrives. An
    /// answer sent or an error returned (with its status) stops the request.
    before: ?*const fn (ctx: ?*const anyopaque, call: *Call) anyerror!void = null,
    /// Around the handler, where it runs: in a blocking scope that's its
    /// task, so this may block too (`next.call.io`). `next.run()` runs the rest
    /// of the way, handler included; not calling it stops the request here.
    around: ?*const fn (ctx: ?*const anyopaque, next: Next) anyerror!void = null,
    /// On every answer, on the loop.
    after: ?*const fn (ctx: ?*const anyopaque, call: *Call) void = null,

    /// `v`'s hooks: those of `before(v, call)`, `around(v, next)` and
    /// `after(v, call)` its type declares, `pub` outside this file. `v` is a
    /// pointer, and outlives the routes.
    pub fn init(v: anytype) Middleware {
        const P = @TypeOf(v);
        const T = @typeInfo(P).pointer.child;
        const hooks = struct {
            fn self(ctx: ?*const anyopaque) P {
                return @ptrCast(@alignCast(@constCast(ctx.?)));
            }
            fn before(ctx: ?*const anyopaque, call: *Call) anyerror!void {
                return T.before(self(ctx), call);
            }
            fn around(ctx: ?*const anyopaque, next: Next) anyerror!void {
                return T.around(self(ctx), next);
            }
            fn after(ctx: ?*const anyopaque, call: *Call) void {
                T.after(self(ctx), call);
            }
        };
        return .{
            .ctx = v,
            .before = if (@hasDecl(T, "before")) hooks.before else null,
            .around = if (@hasDecl(T, "around")) hooks.around else null,
            .after = if (@hasDecl(T, "after")) hooks.after else null,
        };
    }
};

/// The rest of the way to a route's handler, for `around` middleware.
pub const Next = struct {
    call: *Call,
    /// The router's: what's left of the way.
    rest: *const anyopaque,
    run_rest: *const fn (rest: *const anyopaque, call: *Call) anyerror!void,

    /// The `around` middleware left, then the handler.
    pub fn run(self: Next) anyerror!void {
        return self.run_rest(self.rest, self.call);
    }
};

/// `Authorization: Bearer <token>`, or 401.
pub const Bearer = struct {
    token: []const u8,

    pub fn middleware(self: *const Bearer) Middleware {
        return .init(self);
    }

    pub fn before(self: *const Bearer, call: *Call) !void {
        const given = call.request.header("authorization") orelse "";
        const token = if (std.ascii.startsWithIgnoreCase(given, "Bearer ")) given["Bearer ".len..] else "";
        if (sameSecret(token, self.token)) return;
        try call.response.setHeader("WWW-Authenticate", "Bearer");
        return error.Unauthorized;
    }
};

/// Tells nothing of how much of `given` was right, nor its length: the
/// digests are compared, in constant time. An empty `expected` takes none.
fn sameSecret(given: []const u8, expected: []const u8) bool {
    if (expected.len == 0) return false;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var a: [Sha256.digest_length]u8 = undefined;
    var b: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(given, &a, .{});
    Sha256.hash(expected, &b, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, a, b);
}

/// Pages from other origins: those listed may read the answers, and a
/// request from any other page (by its `Origin`) is refused with 403. A
/// preflight (OPTIONS) is answered here.
pub const Cors = struct {
    /// As browsers send them, scheme and port included; matched ignoring
    /// case. Null takes any origin.
    origins: ?[]const []const u8 = null,

    pub fn middleware(self: *const Cors) Middleware {
        return .init(self);
    }

    pub fn allows(self: *const Cors, origin: ?[]const u8) bool {
        const list = self.origins orelse return true;
        const o = origin orelse return true; // a native client sends none
        return listed(list, o);
    }

    pub fn before(self: *const Cors, call: *Call) !void {
        const req = &call.request;
        const res = &call.response;
        if (!self.allows(req.header("origin"))) return res.send(403, "text/plain", "origin not allowed\n");
        if (req.method != .OPTIONS or req.header("access-control-request-method") == null) return;
        try res.setHeader("Access-Control-Allow-Methods", "GET, HEAD, POST, PUT, PATCH, DELETE");
        if (req.header("access-control-request-headers")) |h| try res.setHeader("Access-Control-Allow-Headers", h);
        try res.setHeader("Access-Control-Max-Age", "600");
        try res.send(204, "text/plain", "");
    }

    pub fn after(self: *const Cors, call: *Call) void {
        const req = &call.request;
        const res = &call.response;
        if (self.origins == null) return res.setHeader("Access-Control-Allow-Origin", "*") catch {};
        const origin = req.header("origin") orelse return;
        if (!self.allows(origin)) return;
        res.setHeader("Access-Control-Allow-Origin", origin) catch {};
        res.setHeader("Vary", "Origin") catch {};
    }
};

fn listed(origins: []const []const u8, origin: []const u8) bool {
    for (origins) |entry| if (std.ascii.eqlIgnoreCase(entry, origin)) return true;
    return false;
}

/// Requests that change something, from the server's own pages only: what
/// keeps another site's page from acting as a visitor it has a cookie of
/// (CSRF), with no token to carry. GET, HEAD and OPTIONS pass, but a
/// WebSocket's upgrade; so does a request no browser sent (it has neither
/// `Sec-Fetch-Site` nor `Origin`), which carries no visitor's cookies.
///
/// A browser says where a request is from: `Sec-Fetch-Site`, or without it
/// (plain HTTP, an old one) an `Origin` that must name the request's host.
/// Any other page's is 403. After `Cors` in a scope's list, which answers
/// the preflights.
pub const SameOrigin = struct {
    /// Other origins whose pages may, as browsers send them: `https://app.example`.
    origins: []const []const u8 = &.{},
    /// Pages of the same site at another origin too, a sibling subdomain's say.
    same_site: bool = false,

    pub fn middleware(self: *const SameOrigin) Middleware {
        return .init(self);
    }

    pub fn before(self: *const SameOrigin, call: *Call) !void {
        const req = &call.request;
        const upgrade = req.header("upgrade") != null or req.header(":protocol") != null;
        switch (req.method) {
            .GET, .HEAD, .OPTIONS => if (!upgrade) return,
            else => {},
        }
        const origin = req.header("origin");
        if (origin) |o| if (listed(self.origins, o)) return;
        if (req.header("sec-fetch-site")) |site| {
            if (std.mem.eql(u8, site, "same-origin") or std.mem.eql(u8, site, "none")) return;
            if (self.same_site and std.mem.eql(u8, site, "same-site")) return;
            return error.Forbidden;
        }
        const o = origin orelse return; // not a browser
        const sep = std.mem.indexOf(u8, o, "://") orelse return error.Forbidden; // `null`: a sandboxed page
        const host = req.host() orelse return error.Forbidden;
        if (!std.ascii.eqlIgnoreCase(o[sep + 3 ..], host)) return error.Forbidden;
    }
};

/// Requests per client (`Request.client`, so behind a trusted proxy each
/// client has its own): `per_second` on average, `burst` at once; past it,
/// 429 with `Retry-After`. Every answer says where its client stands:
/// `X-RateLimit-Limit` and `X-RateLimit-Remaining`. GCRA, as routez's
/// `limit_req`: each client keeps only when its bucket is next full. Any
/// thread.
///
/// An IPv6 client is its `/64` (`ip6_prefix`): one host holds a whole one,
/// and would have a bucket per address otherwise. Past `max_clients` busy at
/// once, a new client is 429 until one's bucket is full again; a client
/// stays in the table for as long as its bucket takes to fill, a day for a
/// limit per day.
///
/// Two in a scope's list hold a request to both, 10 a minute and 100 a day
/// say; the headers are those of whichever leaves less. A request the
/// second refuses has still taken from the first.
pub const RateLimit = struct {
    gpa: std.mem.Allocator,
    /// Between two requests at the average rate.
    interval_ns: i64,
    /// How far ahead of the average a client may run: the burst.
    tolerance_ns: i64,
    /// Leading bits of an IPv6 address that name its client.
    ip6_prefix: u8 = 64,
    max_clients: u32 = 16 * 1024,
    /// Whose bucket a request takes from, in place of its client's address:
    /// a signed-in user's, by `keyOf(id)`, so theirs follows them across
    /// addresses. Null from it is the address after all. With one, the limit
    /// runs around the handler rather than at the head, where the middleware
    /// before it in the list, blocking ones too, have said who's asking.
    key: ?*const fn (call: *Call) ?Key = null,
    locked: std.atomic.Value(bool) = .init(false),
    full_at: std.AutoHashMapUnmanaged(Key, i64) = .empty,
    swept_at_ns: ?i64 = null,

    pub const Key = [16]u8;

    /// How often a full table looks for clients to forget, at most: a flood
    /// of new addresses costs a pass per this, not per request.
    const sweep_every_ns = 100 * std.time.ns_per_ms;

    pub fn init(gpa: std.mem.Allocator, per_second: f64, burst: u32) RateLimit {
        const interval: i64 = @intFromFloat(std.time.ns_per_s / per_second);
        return .{ .gpa = gpa, .interval_ns = interval, .tolerance_ns = interval * @max(burst, 1) };
    }

    /// `count` requests each `window`, all of them at once if the client
    /// likes: `.per(gpa, 100, .fromSeconds(24 * 3600))`.
    pub fn per(gpa: std.mem.Allocator, count: u32, window: std.Io.Duration) RateLimit {
        const n = @max(count, 1);
        const interval: i64 = @intCast(@max(@divTrunc(window.nanoseconds, n), 1));
        return .{ .gpa = gpa, .interval_ns = interval, .tolerance_ns = interval * n };
    }

    pub fn deinit(self: *RateLimit) void {
        self.full_at.deinit(self.gpa);
    }

    pub fn middleware(self: *RateLimit) Middleware {
        var m: Middleware = .init(self);
        if (self.key == null) m.around = null else m.before = null;
        return m;
    }

    /// A key for `id`, a user's or a token's, for `key` to return.
    pub fn keyOf(id: []const u8) Key {
        var key: Key = undefined;
        std.crypto.hash.Blake3.hash(id, &key, .{});
        return key;
    }

    pub fn before(self: *RateLimit, call: *Call) !void {
        return self.check(call);
    }

    pub fn around(self: *RateLimit, next: Next) !void {
        try self.check(next.call);
        return next.run();
    }

    pub fn after(_: *RateLimit, call: *Call) void {
        const quota = call.local(Quota) orelse return;
        if (quota.written) return;
        quota.written = true;
        var buf: [2][10]u8 = undefined;
        const res = &call.response;
        res.setHeader("X-RateLimit-Limit", std.fmt.bufPrint(&buf[0], "{d}", .{quota.limit}) catch return) catch {};
        res.setHeader("X-RateLimit-Remaining", std.fmt.bufPrint(&buf[1], "{d}", .{quota.remaining}) catch return) catch {};
    }

    /// Where the request stands with the limit that leaves it least.
    const Quota = struct { limit: u32, remaining: u32, written: bool = false };

    const Taken = struct {
        allowed: bool,
        remaining: u32 = 0,
        /// Refused: until a request would be let in.
        retry_ns: i64 = 0,
    };

    fn check(self: *RateLimit, call: *Call) !void {
        const key = (if (self.key) |of| of(call) else null) orelse self.clientKey(call.request.client);
        const taken = self.take(key, sys.nanoTimestamp());
        const tightest = call.local(Quota);
        if (tightest == null or taken.remaining < tightest.?.remaining) {
            try call.setLocal(Quota, .{ .limit = @intCast(@divTrunc(self.tolerance_ns, self.interval_ns)), .remaining = taken.remaining });
        }
        if (taken.allowed) return;
        var buf: [20]u8 = undefined;
        const seconds = @max(1, std.math.divCeil(i64, taken.retry_ns, std.time.ns_per_s) catch 1);
        try call.response.setHeader("Retry-After", try std.fmt.bufPrint(&buf, "{d}", .{seconds}));
        return error.TooManyRequests;
    }

    fn take(self: *RateLimit, key: Key, now_ns: i64) Taken {
        var spins: u32 = 0;
        while (self.locked.swap(true, .acquire)) : (spins += 1) {
            // The holder may be growing the map: let it run.
            if (spins % 64 == 63) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
        defer self.locked.store(false, .release);
        if (self.full_at.getPtr(key)) |at| return self.admit(at, now_ns);
        // Full of busy clients: when one leaves isn't this one's to know.
        if (self.full_at.count() >= self.max_clients and !self.sweep(now_ns)) return .{ .allowed = false, .retry_ns = self.interval_ns };
        const at = self.full_at.getOrPutValue(self.gpa, key, now_ns) catch return .{ .allowed = true };
        return self.admit(at.value_ptr, now_ns);
    }

    fn admit(self: *const RateLimit, full_at: *i64, now_ns: i64) Taken {
        const full = @max(full_at.*, now_ns);
        const ahead = full + self.interval_ns - now_ns;
        if (ahead > self.tolerance_ns) return .{ .allowed = false, .retry_ns = ahead - self.tolerance_ns };
        full_at.* = full + self.interval_ns;
        return .{ .allowed = true, .remaining = @intCast(@divTrunc(self.tolerance_ns - ahead, self.interval_ns)) };
    }

    /// Forgets the clients whose bucket is full again, as a new one's is:
    /// whether that made room.
    fn sweep(self: *RateLimit, now_ns: i64) bool {
        if (self.swept_at_ns == null or now_ns - self.swept_at_ns.? >= sweep_every_ns) {
            self.swept_at_ns = now_ns;
            var it = self.full_at.iterator();
            while (it.next()) |e| if (e.value_ptr.* <= now_ns) self.full_at.removeByPtr(e.key_ptr);
        }
        return self.full_at.count() < self.max_clients;
    }

    /// `client`, an IPv6 one cut to its first `ip6_prefix` bits.
    fn clientKey(self: *const RateLimit, client: Address) Key {
        var key = client.bytes;
        if (client.isIp4()) return key;
        const bits = @min(self.ip6_prefix, 128);
        const whole = bits / 8;
        if (whole == 16) return key;
        key[whole] &= ~(@as(u8, 0xff) >> @intCast(bits % 8));
        @memset(key[whole + 1 ..], 0);
        return key;
    }
};

test "a bucket empties, refills with time, and each client has its own" {
    var limit: RateLimit = .init(std.testing.allocator, 2, 2);
    defer limit.deinit();
    const a = Address.parse("203.0.113.1").?;
    const b = Address.parse("203.0.113.2").?;
    try std.testing.expect(limit.take(limit.clientKey(a), 0).allowed);
    try std.testing.expect(limit.take(limit.clientKey(a), 0).allowed);
    try std.testing.expect(!limit.take(limit.clientKey(a), 0).allowed);
    try std.testing.expect(limit.take(limit.clientKey(b), 0).allowed);
    try std.testing.expect(limit.take(limit.clientKey(a), std.time.ns_per_s / 2).allowed);
    try std.testing.expect(!limit.take(limit.clientKey(a), std.time.ns_per_s / 2).allowed);
}

test "an IPv6 client is its /64, whatever address in it it sends from" {
    var limit: RateLimit = .init(std.testing.allocator, 1, 1);
    defer limit.deinit();
    try std.testing.expect(limit.take(limit.clientKey(Address.parse("2001:db8:1:2::1").?), 0).allowed);
    try std.testing.expect(!limit.take(limit.clientKey(Address.parse("2001:db8:1:2:ffff::9").?), 0).allowed);
    try std.testing.expect(limit.take(limit.clientKey(Address.parse("2001:db8:1:3::1").?), 0).allowed);
    limit.ip6_prefix = 60;
    try std.testing.expect(limit.take(limit.clientKey(Address.parse("2001:db8:2:1::1").?), 0).allowed);
    try std.testing.expect(!limit.take(limit.clientKey(Address.parse("2001:db8:2:f::1").?), 0).allowed);
    try std.testing.expect(limit.take(limit.clientKey(Address.parse("2001:db8:2:10::1").?), 0).allowed);
}

test "a full table turns new clients away, not the ones it has, until buckets refill" {
    var limit: RateLimit = .init(std.testing.allocator, 1, 1);
    defer limit.deinit();
    limit.max_clients = 2;
    const a = Address.parse("203.0.113.1").?;
    try std.testing.expect(limit.take(limit.clientKey(a), 0).allowed);
    try std.testing.expect(limit.take(limit.clientKey(Address.parse("203.0.113.2").?), 0).allowed);
    try std.testing.expect(!limit.take(limit.clientKey(Address.parse("203.0.113.3").?), 0).allowed);
    // The table didn't forget `a` to let the newcomer in.
    try std.testing.expect(!limit.take(limit.clientKey(a), 0).allowed);
    // A second on, the buckets are full again: forgotten, with room for more.
    try std.testing.expect(limit.take(limit.clientKey(Address.parse("203.0.113.3").?), std.time.ns_per_s).allowed);
    try std.testing.expect(limit.take(limit.clientKey(Address.parse("203.0.113.4").?), std.time.ns_per_s).allowed);
}

test "a secret compares whole, and an empty one takes nothing" {
    try std.testing.expect(sameSecret("secret", "secret"));
    try std.testing.expect(!sameSecret("secreT", "secret"));
    try std.testing.expect(!sameSecret("", ""));
}
