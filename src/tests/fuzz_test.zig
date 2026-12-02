//! What this package parses of a request, fed bytes nobody meant: the
//! decoders, the router and the static files. Each target gets its seeds,
//! mutations of them from a fixed PRNG on every `zig build test`, and the
//! fuzzer's own under `zig build test --fuzz`.
//!
//! The request's head is quic-zig's to parse, and to fuzz: a target or a
//! header here holds only what its parser lets through.

const std = @import("std");
const http = @import("../http.zig");
const endpoint = http.endpoint;

/// Mutations of the seeds per target, on a plain test run.
const rounds = 3000;
const max_input = 512;

fn feed(comptime seeds: []const []const u8, comptime check: fn (input: []const u8) anyerror!void) !void {
    for (seeds) |s| try check(s);
    var prng: std.Random.DefaultPrng = .init(0x6e65_7463_6f64_65);
    const random = prng.random();
    var buf: [max_input]u8 = undefined;
    for (0..rounds) |i| try check(mutate(random, seeds[i % seeds.len], &buf));
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var bytes: [max_input]u8 = undefined;
            try check(bytes[0..smith.slice(&bytes)]);
        }
    }.one, .{});
}

/// `seed` with a few bytes flipped, dropped, doubled or swapped for ones parsers trip on.
fn mutate(random: std.Random, seed: []const u8, buf: []u8) []const u8 {
    const spice = "%&=+;,\"/\\.-:*? \r\n\x00\xff0123456789";
    var len = @min(seed.len, buf.len);
    @memcpy(buf[0..len], seed[0..len]);
    for (0..random.intRangeAtMost(u8, 1, 6)) |_| {
        const at = if (len == 0) 0 else random.uintLessThan(usize, len);
        switch (random.uintLessThan(u8, 5)) {
            0 => if (len > 0) {
                buf[at] = random.int(u8);
            },
            1 => if (len > 0) {
                buf[at] = spice[random.uintLessThan(usize, spice.len)];
            },
            2 => if (len > 0) {
                std.mem.copyForwards(u8, buf[at .. len - 1], buf[at + 1 .. len]);
                len -= 1;
            },
            3 => if (len < buf.len) {
                std.mem.copyBackwards(u8, buf[at + 1 .. len + 1], buf[at..len]);
                buf[at] = spice[random.uintLessThan(usize, spice.len)];
                len += 1;
            },
            else => if (len > 0) {
                // A run of it again: lengths and counts that no longer agree.
                const n = @min(random.uintLessThan(usize, len - at) + 1, buf.len - len);
                std.mem.copyBackwards(u8, buf[at + n .. len + n], buf[at..len]);
                len += n;
            },
        }
    }
    return buf[0..len];
}

fn within(outer: []const u8, inner: []const u8) bool {
    if (inner.len == 0) return true;
    return @intFromPtr(inner.ptr) >= @intFromPtr(outer.ptr) and @intFromPtr(inner.ptr) + inner.len <= @intFromPtr(outer.ptr) + outer.len;
}

/// `input` as a transport hands a target or a header's value on: quic-zig
/// refuses the bytes this replaces.
fn sanitized(a: std.mem.Allocator, prefix: []const u8, input: []const u8) ![]const u8 {
    const out = try std.mem.concat(a, u8, &.{ prefix, input });
    for (out) |*c| if (c.* <= 0x20 or c.* == 0x7f) {
        c.* = '_';
    };
    return out;
}

const Signup = struct {
    name: []const u8,
    age: u8 = 20,
    ratio: ?f32 = null,
    plan: enum { free, paid } = .free,
    on: bool = false,
    pub const rules = .{ .name = .{ .min_len = 1, .max_len = 16 }, .age = .{ .min = 13 } };
};

test "fuzz: a query or a form decodes or is refused with a reason" {
    try feed(&.{
        "name=ann+lee%21&age=30&ratio=0.5&plan=paid&on=1",
        "name=&age=&&=&%zz=%1",
        "age=999999999999999999999&name=a",
        "name=%00%ff%2f..&plan=other",
    }, struct {
        fn check(input: []const u8) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            for ([_]bool{ true, false }) |query| {
                var why: []const u8 = "";
                const got = (if (query) endpoint.decodeQuery(Signup, input, arena.allocator(), &why) else endpoint.decodeForm(Signup, input, arena.allocator(), &why)) catch |err| {
                    try std.testing.expectEqual(error.BadRequest, err);
                    try std.testing.expect(why.len > 0);
                    continue;
                };
                try std.testing.expect(got.name.len >= 1 and got.name.len <= 16 and got.age >= 13);
            }
        }
    }.check);
}

test "fuzz: a multipart body's parts lie inside it" {
    try feed(&.{
        "xyz\npre\r\n--xyz\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nvalue\r\n--xyz\r\nContent-Disposition: form-data; name=\"f\"; filename=\"f.bin\"\r\nContent-Type: x/y\r\n\r\n\x00\r\n--xyz--\r\n",
        "b\n--b\r\n\r\n\r\n\r\n--b--",
        "\"q\"\n--q--",
        "-\n----\r\nContent-Disposition: ;name=\r\n\r\n\r\n----",
    }, struct {
        fn check(input: []const u8) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            // The boundary, then the body.
            const split = std.mem.indexOfScalar(u8, input, '\n') orelse input.len;
            const body = input[@min(split + 1, input.len)..];
            const content_type = try std.mem.concat(a, u8, &.{ "multipart/form-data; boundary=", input[0..split] });
            var why: []const u8 = "";
            const m = endpoint.Multipart.parse(a, content_type, body, &why) catch |err| {
                try std.testing.expectEqual(error.BadRequest, err);
                try std.testing.expect(why.len > 0);
                return;
            };
            for (m.parts) |p| {
                try std.testing.expect(within(content_type, p.name) or within(body, p.name));
                try std.testing.expect(within(body, p.file.data));
                if (p.file.filename) |f| try std.testing.expect(within(body, f));
                if (p.file.content_type) |t| try std.testing.expect(within(body, t));
            }
            const Upload = struct { a: []const u8 = "", f: ?endpoint.File = null, n: u8 = 0 };
            _ = endpoint.decodeMultipart(Upload, content_type, body, a, &why) catch |err| try std.testing.expectEqual(error.BadRequest, err);
        }
    }.check);
}

test "fuzz: a cookie, a header's param and a media type are slices of their header" {
    try feed(&.{
        "sid=abc; theme=\"dark\"; =; ;x",
        "multipart/form-data; boundary=\"a b\"; charset = utf-8",
        "a=\"; b=\"\"; sid",
    }, struct {
        fn check(input: []const u8) !void {
            const req: http.Request = .{ .method = .GET, .target = "/", .headers = &.{.{ .name = "Cookie", .value = input }} };
            for ([_][]const u8{ "sid", "theme", "a", "b", "" }) |name| {
                if (req.cookie(name)) |v| try std.testing.expect(within(input, v));
                if (endpoint.param(input, name)) |v| try std.testing.expect(within(input, v));
            }
            try std.testing.expect(within(input, endpoint.mediaType(input)));
        }
    }.check);
}

test "fuzz: X-Forwarded-For names a client only to a trusted proxy" {
    try feed(&.{
        "6.6.6.6, 203.0.113.7, 10.1.1.1",
        "2001:db8::7,::1, junk ,",
        ",,,10.0.0.1,",
    }, struct {
        fn check(input: []const u8) !void {
            const trusted = [_]http.address.Network{ try .parse("10.0.0.0/8"), try .parse("::1") };
            const headers = [_]http.Header{.{ .name = "X-Forwarded-For", .value = input }};
            var sa: std.posix.sockaddr.storage = undefined;
            const in: *std.posix.sockaddr.in = @ptrCast(@alignCast(&sa));
            // A stranger's header is its own invention.
            in.* = .{ .port = 0, .addr = @bitCast([4]u8{ 198, 51, 100, 9 }) };
            try std.testing.expectEqual(http.Address.fromSockaddr(&sa), http.address.clientOf(&sa, &headers, &trusted));
            // A proxy's names one of its entries, or the proxy itself.
            in.* = .{ .port = 0, .addr = @bitCast([4]u8{ 10, 0, 0, 1 }) };
            const client = http.address.clientOf(&sa, &headers, &trusted);
            var named = std.meta.eql(client, http.Address.fromSockaddr(&sa));
            var entries = std.mem.splitScalar(u8, input, ',');
            while (entries.next()) |e| {
                if (http.Address.parse(std.mem.trim(u8, e, " \t"))) |addr| named = named or std.meta.eql(client, addr);
            }
            try std.testing.expect(named);
            _ = http.address.Network.parse(input) catch {};
        }
    }.check);
}

const Api = struct {
    fn item(ctx: *http.Context(.{ .params = struct { id: u32 }, .query = struct { limit: u8 = 10, q: []const u8 = "" } })) !u32 {
        return ctx.params.id +| ctx.query.limit;
    }
    fn named(ctx: *http.Context(.{ .params = struct { kind: enum { cat, dog }, name: []const u8 } })) ![]const u8 {
        return ctx.params.name;
    }
    fn rest(ctx: *http.Context(.{ .params = struct { path: []const u8 } })) ![]const u8 {
        return ctx.params.path;
    }
    fn signup(ctx: *http.Context(.{ .body = Signup, .form = true })) !u8 {
        return ctx.body.age;
    }
    fn nested(ctx: *http.Context(.{ .body = struct { tags: []const []const u8 = &.{}, at: ?struct { x: f64, y: f64 } = null } })) !usize {
        return ctx.body.tags.len;
    }
};

test "fuzz: only a target as signed verifies" {
    const signer: http.Signer = .{ .keys = &.{"fuzz-key"} };
    try feed(&.{
        "/files/7?signature=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "/files/7?as=a.pdf&expires=99&signature=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "/invite?signature=",
        "?&signature=",
    }, struct {
        fn check(input: []const u8) !void {
            const s: http.Signer = .{ .keys = &.{"fuzz-key"} };
            try std.testing.expect(!s.verify(input, 0));
        }
    }.check);
    var buf: [max_input + 128]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    try std.testing.expect(signer.verify(try signer.sign(fba.allocator(), "/files/7?as=a.pdf", .{}), 0));
}

fn apiRouter(gpa: std.mem.Allocator) !http.Router {
    var router: http.Router = .init(gpa);
    errdefer router.deinit();
    try router.get("/items/:id", {}, Api.item);
    try router.get("/items/new", {}, support.hello);
    try router.get("/pets/:kind/:name", {}, Api.named);
    try router.get("/files/*path", {}, Api.rest);
    try router.post("/signup", {}, Api.signup);
    try router.post("/nested", {}, Api.nested);
    return router;
}

const support = @import("support.zig");

/// Refused or answered, never a 500: that's a decoder's error nobody mapped.
fn expectHandled(answer: http.testing.Answer) !void {
    const status = answer.status orelse return;
    try std.testing.expect(status < 500);
}

test "fuzz: a target finds its route or none, and its params and query decode or refuse" {
    try Served.start(try apiRouter(kept));
    defer Served.stop();
    try feed(&.{
        "/items/7?limit=3&q=a+b",
        "/items/new",
        "/pets/cat/tom%20cat",
        "/files/a/b%2f../c?x",
        "//items//4294967296/?limit=256",
        "/pets/%64og/%",
        "?",
    }, struct {
        fn check(input: []const u8) !void {
            const client = &served.?.client;
            const target = try sanitized(client.arena.allocator(), "", input);
            for ([_]http.Method{ .GET, .HEAD, .POST, .OPTIONS }) |method| try expectHandled(try client.request(method, target, .{}));
        }
    }.check);
}

test "fuzz: a body decodes by its Content-Type or is refused" {
    try Served.start(try apiRouter(kept));
    defer Served.stop();
    try feed(&.{
        "application/json\n{\"name\":\"ann\",\"age\":30,\"plan\":\"paid\",\"tags\":[\"a\"],\"at\":{\"x\":1,\"y\":2e308}}",
        "application/x-www-form-urlencoded\nname=ann&age=30",
        "multipart/form-data; boundary=b\n--b\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\nann\r\n--b--",
        "application/problem+json; charset=utf-8\n{\"name\":\"\\ud800\",\"age\":-1,\"age\":2}",
        "\n[[[[[[[[[[[[[[[[{\"tags\":[1,null,{}]}",
        "text/plain\nname=ann",
    }, struct {
        fn check(input: []const u8) !void {
            const client = &served.?.client;
            const split = std.mem.indexOfScalar(u8, input, '\n') orelse input.len;
            const body = input[@min(split + 1, input.len)..];
            const content_type = try sanitized(client.arena.allocator(), "", input[0..split]);
            for ([_][]const u8{ "/signup", "/nested" }) |target| {
                try expectHandled(try client.request(.POST, target, .{ .body = body, .headers = &.{.{ .name = "Content-Type", .value = content_type }} }));
                try expectHandled(try client.request(.POST, target, .{ .body = body }));
            }
        }
    }.check);
}

const secret = "outside the root";

test "fuzz: static files answer from their root, whatever the path, Range and tags say" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "site/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = secret });
    try tmp.dir.writeFile(io, .{ .sub_path = "site/.env", .data = secret });
    try tmp.dir.writeFile(io, .{ .sub_path = "site/index.html", .data = "<p>index</p>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "site/sub/app.js", .data = "let app = 0123456789;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "site/sub/app.js.gz", .data = "gzipped" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPathFile(io, "site", &root_buf);
    const files: http.Files = .{ .io = io, .root = root_buf[0..root_len], .precompressed = true };
    var router: http.Router = .init(kept);
    try router.static(&files);
    try Served.start(router);
    defer Served.stop();

    try feed(&.{
        "/sub/app.js\nbytes=2-5\n",
        "/sub/app.js\nbytes=2-5\n\"x\"",
        "/index.html\nbytes=40-\n",
        "/../secret.txt\nbytes=-3\n*",
        "/sub/..%2f..%2fsecret.txt\nbytes=0-0,2-3\n",
        "/.env\nbytes=99999999999999999999-\n",
        "/sub\n\n",
        "/%2e%2e/%2e%2e/secret.txt\nbytes=5-2\nW/\"0-0\"",
        "/sub/app.js\\..\\..\\secret.txt\nbytes=-\n",
    }, struct {
        fn check(input: []const u8) !void {
            const client = &served.?.client;
            const a = client.arena.allocator();
            var lines = std.mem.splitScalar(u8, input, '\n');
            const target = try sanitized(a, "/", lines.first());
            const range = try sanitized(a, "", lines.next() orelse "");
            const tags = try sanitized(a, "", lines.next() orelse "");
            for ([_][]const u8{ "gzip", "" }) |coding| {
                var headers: std.ArrayList(http.Header) = .empty;
                try headers.append(a, .{ .name = "Accept-Encoding", .value = coding });
                if (range.len > 0) try headers.append(a, .{ .name = "Range", .value = range });
                if (tags.len > 0) try headers.append(a, .{ .name = "If-None-Match", .value = tags });
                if (tags.len > 0) try headers.append(a, .{ .name = "If-Range", .value = tags });
                const answer = try client.request(.GET, target, .{ .headers = headers.items });
                try expectHandled(answer);
                try std.testing.expect(std.mem.indexOf(u8, answer.body, secret) == null);
            }
        }
    }.check);
}

/// A target's router and client, kept across its inputs: a loop apiece
/// would cost more than the parsing. Not `std.testing.allocator`'s, which
/// the fuzzer starts over for each input.
var served: ?Served = null;

const kept = std.heap.smp_allocator;

const Served = struct {
    router: http.Router,
    client: http.testing.Client,

    fn start(router: http.Router) !void {
        served = .{ .router = router, .client = undefined };
        served.?.client = .init(kept, &served.?.router);
    }

    fn stop() void {
        served.?.client.deinit();
        served.?.router.deinit();
        served = null;
    }
};
