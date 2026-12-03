const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const dep = b.dependency("http", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "sse-netcode",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "http", .module = dep.module("http") },
                .{ .name = "quic", .module = dep.module("quic") },
            },
        }),
    });
    b.installArtifact(exe);
}
