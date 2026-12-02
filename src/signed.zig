//! Links that prove the server made them: a target with a `signature` only
//! the holder of the key could have written, for a route that acts for
//! someone without asking who they are. A download, an invite, a socket's
//! ticket.
//!
//! ```zig
//! const signer: http.Signer = .{ .keys = &.{opts.secret} };
//! const files = try router.scope("/files").with(&.{signer.middleware()});
//! try files.bind(Api.download, &app, download);
//!
//! // "/files/7?expires=1767225600&signature=…", good for half an hour.
//! const link = try signer.target(ctx.arena, Api.download, .{ .params = .{ .id = 7 } }, .{ .prefix = "/files", .expires_in = 1800 });
//! ```

const std = @import("std");
const sys = @import("quic").sys;
const endpoint = @import("endpoint");
const context = @import("context.zig");
const Middleware = @import("middleware.zig").Middleware;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.url_safe_no_pad;

/// Signs targets, and as a scope's middleware answers 403 to one that
/// isn't as signed, or is past its `expires`.
///
/// What's signed is the target, byte for byte as the client sends it: path,
/// prefix and all, and query. Not the host, which a server behind a proxy
/// doesn't know: a link holds on every host that shares the key. A proxy
/// that rewrites paths or queries breaks them. `expires` and `signature`
/// are the signer's, not names for a route's own query.
pub const Signer = struct {
    /// The first signs and any of them verifies, so a key is replaced by
    /// putting the new one first, and dropped once its links have expired.
    /// As long as a secret should be, 32 random bytes say; an empty one is
    /// no key.
    keys: []const []const u8,

    pub const Options = struct {
        /// Where the endpoint's routes are mounted (`target`).
        prefix: []const u8 = "",
        /// Seconds the link holds; null: for as long as its key.
        expires_in: ?u32 = null,
    };

    const mark = "signature=";
    const signature_len = base64.Encoder.calcSize(Hmac.mac_length);

    pub fn middleware(self: *const Signer) Middleware {
        return .init(self);
    }

    pub fn before(self: *const Signer, call: *context.Call) !void {
        if (!self.verify(call.request.target, sys.realtimeSeconds())) return error.Forbidden;
    }

    /// `e`'s target for `args`, signed.
    pub fn target(self: *const Signer, arena: std.mem.Allocator, comptime e: endpoint.Endpoint, args: endpoint.Args(e), opts: Options) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        out.writer.writeAll(opts.prefix) catch return error.OutOfMemory;
        endpoint.writeTarget(e, args, &out.writer) catch return error.OutOfMemory;
        return self.sign(arena, out.written(), opts);
    }

    /// `path_and_query` as the client will ask it, signed. `opts.prefix` isn't added.
    pub fn sign(self: *const Signer, arena: std.mem.Allocator, path_and_query: []const u8, opts: Options) ![]const u8 {
        const key = self.signingKey() orelse return error.NoSigningKey;
        var sep: u8 = if (std.mem.indexOfScalar(u8, path_and_query, '?') == null) '?' else '&';
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, path_and_query);
        if (opts.expires_in) |s| {
            try out.print(arena, "{c}expires={d}", .{ sep, sys.realtimeSeconds() + s });
            sep = '&';
        }
        var mac: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&mac, out.items, key);
        var text: [signature_len]u8 = undefined;
        try out.print(arena, "{c}" ++ mark ++ "{s}", .{ sep, base64.Encoder.encode(&text, &mac) });
        return out.items;
    }

    /// Whether `signed` is a target one of the keys signed, and at
    /// `now_s` (seconds since 1970) not past its `expires`.
    pub fn verify(self: *const Signer, signed: []const u8, now_s: i64) bool {
        // Last, so what it covers is everything before it.
        if (signed.len < mark.len + signature_len + 1) return false;
        const at = signed.len - signature_len - mark.len;
        if (!std.mem.eql(u8, signed[at..][0..mark.len], mark)) return false;
        if (signed[at - 1] != '?' and signed[at - 1] != '&') return false;
        var given: [Hmac.mac_length]u8 = undefined;
        base64.Decoder.decode(&given, signed[at + mark.len ..]) catch return false;
        const covered = signed[0 .. at - 1];

        var ok = false;
        for (self.keys) |key| {
            if (key.len == 0) continue;
            var mac: [Hmac.mac_length]u8 = undefined;
            Hmac.create(&mac, covered, key);
            ok = std.crypto.timing_safe.eql([Hmac.mac_length]u8, mac, given) or ok;
        }
        if (!ok) return false;

        const q = std.mem.indexOfScalar(u8, covered, '?') orelse return true;
        var until: ?i64 = null;
        var pairs = std.mem.splitScalar(u8, covered[q + 1 ..], '&');
        while (pairs.next()) |pair| if (std.mem.startsWith(u8, pair, "expires=")) {
            until = std.fmt.parseInt(i64, pair["expires=".len..], 10) catch return false;
        };
        return if (until) |t| now_s <= t else true;
    }

    fn signingKey(self: *const Signer) ?[]const u8 {
        for (self.keys) |key| if (key.len > 0) return key;
        return null;
    }
};

const testing = std.testing;

test "a signed target verifies as it was written, and not a byte off" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signer: Signer = .{ .keys = &.{"k1"} };

    const plain = try signer.sign(a, "/files/7", .{});
    try testing.expect(std.mem.startsWith(u8, plain, "/files/7?signature="));
    try testing.expect(signer.verify(plain, 0));
    const with_query = try signer.sign(a, "/files/7?as=report.pdf", .{});
    try testing.expect(std.mem.startsWith(u8, with_query, "/files/7?as=report.pdf&signature="));
    try testing.expect(signer.verify(with_query, 0));

    // Another file, another query, more query after it, or none of it.
    const other = try std.mem.replaceOwned(u8, a, plain, "/files/7", "/files/8");
    try testing.expect(!signer.verify(other, 0));
    try testing.expect(!signer.verify(try std.mem.replaceOwned(u8, a, with_query, "report", "secret"), 0));
    try testing.expect(!signer.verify(try std.fmt.allocPrint(a, "{s}&admin=1", .{plain}), 0));
    try testing.expect(!signer.verify("/files/7", 0));
    try testing.expect(!signer.verify("/files/7?signature=", 0));
    try testing.expect(!signer.verify(plain[0 .. plain.len - 1], 0));
    // A signature for one target, sent after another.
    const stolen = plain[std.mem.indexOf(u8, plain, "signature=").?..];
    try testing.expect(!signer.verify(try std.fmt.allocPrint(a, "/files/8?{s}", .{stolen}), 0));
}

test "a signed target expires, and its expiry is signed too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signer: Signer = .{ .keys = &.{"k1"} };
    const now = sys.realtimeSeconds();

    const link = try signer.sign(a, "/files/7?as=a.pdf", .{ .expires_in = 60 });
    try testing.expect(std.mem.indexOf(u8, link, "?as=a.pdf&expires=") != null);
    try testing.expect(signer.verify(link, now));
    try testing.expect(signer.verify(link, now + 59));
    try testing.expect(!signer.verify(link, now + 120));

    const q = std.mem.indexOf(u8, link, "expires=").? + "expires=".len;
    const later = try std.fmt.allocPrint(a, "{s}9{s}", .{ link[0..q], link[q..] });
    try testing.expect(!signer.verify(later, now));
}

test "any key verifies, the first signs, and no key signs nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old: Signer = .{ .keys = &.{"old"} };
    const both: Signer = .{ .keys = &.{ "new", "old" } };
    const new: Signer = .{ .keys = &.{"new"} };

    const kept = try old.sign(a, "/invite/9", .{});
    try testing.expect(both.verify(kept, 0));
    try testing.expect(!new.verify(kept, 0));
    try testing.expect(new.verify(try both.sign(a, "/invite/9", .{}), 0));

    const none: Signer = .{ .keys = &.{""} };
    try testing.expectError(error.NoSigningKey, none.sign(a, "/invite/9", .{}));
    try testing.expect(!none.verify(kept, 0));
}
