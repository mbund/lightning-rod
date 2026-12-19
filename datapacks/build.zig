const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("datapacks", .{
        .root_source_file = b.path("src/datapacks.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "system", .module = b.dependency("system", .{ .target = target, .optimize = optimize }).module("system") }},
    });
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    b.step("test", "Verify content layering and resource ownership").dependOn(&tests.step);
}
