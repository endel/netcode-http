const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const xev = b.dependency("libxev", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "rtxev",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "xev", .module = xev.module("xev") }},
        }),
    });
    b.installArtifact(exe);
    b.installArtifact(b.addExecutable(.{
        .name = "udpecho",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/udpecho.zig"), .target = target, .optimize = optimize, .link_libc = true }),
    }));
    b.installArtifact(b.addExecutable(.{
        .name = "rtshared",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/shared.zig"), .target = target, .optimize = optimize, .link_libc = true }),
    }));
}
