//! /health over HTTP/3 (and HTTP/1.1 over TLS) from `http.Server`, as an
//! app would start it: nothing here but the route.
//!
//!   h3server <port> <workers>     0 workers: one per core
const std = @import("std");
const quic = @import("quic");
const http = @import("http");

fn health(ctx: *http.Context(.{})) !void {
    ctx.sendOwned(200, "text/plain", "ok\n");
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    var args = quic.sys.argsIterator(init.minimal.args);
    _ = args.next();
    const port = try std.fmt.parseInt(u16, args.next() orelse return error.Usage, 10);
    const workers = try std.fmt.parseInt(u32, args.next() orelse "1", 10);
    const certs = "../quic-zig/interop/browser/certs";

    var router: http.Router = .init(gpa);
    try router.get("/health", {}, health);
    const server = try http.Server.create(gpa, &router, .{
        .port = port,
        .workers = workers,
        .tls = .{ .cert_path = certs ++ "/server.crt", .key_path = certs ++ "/server.key" },
    });
    defer server.destroy();
    while (true) quic.sys.sleepNs(std.time.ns_per_s);
}
