const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const server = b.dependency("server", .{ .target = target, .optimize = optimize }).module("lightning_rod_server");
    const core = b.dependency("lightning_rod", .{ .target = target, .optimize = optimize });
    _ = b.addModule("e2e_profile", .{
        .root_source_file = b.path("src/profile.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "profile", .module = server },
            .{ .name = "lightning_rod", .module = core.module("lightning_rod") },
        },
    });
}
