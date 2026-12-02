//! Request ids, metrics, readiness and the log's lines, through the `Host`
//! a server runs.

const std = @import("std");
const quic = @import("quic");
const http = @import("../http.zig");
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;
const support = @import("support.zig");

fn whoAsked(ctx: *http.Context(.{ .params = struct { id: u32 } })) ![]const u8 {
    return ctx.local(http.RequestId.Id).?.text;
}

test "a request's id: made here, or a trusted proxy's; a stranger's is replaced" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const ids: http.RequestId = .{};
    const auth: http.Bearer = .{ .token = "s3cret" };
    try (try router.scope("").with(&.{ids.middleware()})).get("/users/:id", {}, whoAsked);
    try (try router.scope("/admin").with(&.{ ids.middleware(), auth.middleware() })).get("/users/:id", {}, whoAsked);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();
    const trusted = [_]http.address.Network{try .parse("10.0.0.0/8")};
    c.host.trusted_proxies = &trusted;
    const given: []const http.Header = &.{.{ .name = "X-Request-Id", .value = "edge-42" }};

    const made = try c.get("/users/7");
    const id = made.header("x-request-id").?;
    try std.testing.expect(id.len > 9);
    // The handler saw the one the answer carries.
    try expectEqualStrings(id, std.mem.trim(u8, made.body, "\""));
    try std.testing.expect(!std.mem.eql(u8, id, (try c.get("/users/7")).header("x-request-id").?));

    const proxied = try c.request(.GET, "/users/7", .{ .peer = http.Address.parse("10.0.0.2").?, .headers = given });
    try expectEqualStrings("edge-42", proxied.header("x-request-id").?);
    const stranger = try c.request(.GET, "/users/7", .{ .peer = http.Address.parse("192.0.2.1").?, .headers = given });
    try std.testing.expect(!std.mem.eql(u8, "edge-42", stranger.header("x-request-id").?));
    // One a log couldn't hold is replaced, even a proxy's.
    const odd = try c.request(.GET, "/users/7", .{ .peer = http.Address.parse("10.0.0.2").?, .headers = &.{.{ .name = "X-Request-Id", .value = "a b" }} });
    try std.testing.expect(!std.mem.eql(u8, "a b", odd.header("x-request-id").?));

    // An answer middleware after it sends has it too.
    const refused = try c.get("/admin/users/7");
    try expectEqual(401, refused.status.?);
    try std.testing.expect(refused.header("x-request-id") != null);
}

fn slow(ctx: *http.Context(.{ .params = struct { id: u32 } })) !u32 {
    if (ctx.params.id == 0) return error.NotFound;
    quic.sys.test_clock.? += 3 * std.time.ns_per_ms;
    return ctx.params.id;
}

test "metrics: a series per route, method and status, with the time each took" {
    quic.sys.test_clock = 1000;
    defer quic.sys.test_clock = null;
    var router: http.Router = .init(gpa);
    defer router.deinit();
    var metrics: http.Metrics = .init(gpa);
    defer metrics.deinit();
    const api = try router.scope("/api").with(&.{metrics.middleware()});
    try api.get("/users/:id", {}, slow);
    try router.get("/metrics", &metrics, http.Metrics.serve);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    try expectEqual(200, (try c.get("/api/users/7")).status.?);
    try expectEqual(200, (try c.get("/api/users/8")).status.?);
    try expectEqual(404, (try c.get("/api/users/0")).status.?);
    try expectEqual(404, (try c.get("/api/users/x")).status.?);
    try expectEqual(405, (try c.post("/api/users/7", "")).status.?);
    // Not a route's: the transport's 404, and count.
    try expectEqual(null, (try c.get("/api/none")).status);

    const scrape = try c.get("/metrics");
    try expectEqual(200, scrape.status.?);
    try expectEqualStrings("text/plain; version=0.0.4; charset=utf-8", scrape.header("content-type").?);
    for ([_][]const u8{
        "http_requests_total{route=\"/api/users/:id\",method=\"GET\",status=\"200\"} 2\n",
        "http_requests_total{route=\"/api/users/:id\",method=\"GET\",status=\"404\"} 2\n",
        // No route takes the method: counted, under no route.
        "http_requests_total{route=\"\",method=\"POST\",status=\"405\"} 1\n",
        "_bucket{route=\"/api/users/:id\",method=\"GET\",status=\"200\",le=\"0.001\"} 0\n",
        "_bucket{route=\"/api/users/:id\",method=\"GET\",status=\"200\",le=\"0.005\"} 2\n",
        "_sum{route=\"/api/users/:id\",method=\"GET\",status=\"200\"} 0.006\n",
    }) |line| std.testing.expect(std.mem.indexOf(u8, scrape.body, line) != null) catch |err| {
        std.debug.print("missing: {s}in:\n{s}\n", .{ line, scrape.body });
        return err;
    };
    // The scrape's own route is outside the scope: not counted.
    try std.testing.expect(std.mem.indexOf(u8, scrape.body, "/metrics") == null);
}

test "readiness: 200 until it's turned off, then 503" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    var ready: http.Readiness = .{};
    try router.get("/ready", &ready, http.Readiness.serve);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();

    try expectEqual(200, (try c.get("/ready")).status.?);
    ready.set(false);
    const down = try c.get("/ready");
    try expectEqual(503, down.status.?);
    try expectEqualStrings("application/problem+json", down.header("content-type").?);
    ready.set(true);
    try expectEqual(200, (try c.get("/ready")).status.?);
}

test "the access logs run with ids and metrics on one scope" {
    var router: http.Router = .init(gpa);
    defer router.deinit();
    const ids: http.RequestId = .{};
    var metrics: http.Metrics = .init(gpa);
    defer metrics.deinit();
    try (try router.scope("").with(&.{ ids.middleware(), metrics.middleware(), http.access_log, http.access_log_json })).get("/hello", {}, support.hello);
    var c: http.testing.Client = .init(gpa, &router);
    defer c.deinit();
    try expectEqual(200, (try c.get("/hello?x=\"1\"")).status.?);
}
