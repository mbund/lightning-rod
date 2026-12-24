const std = @import("std");
const protocols_build = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The release the bench's client speaks.
    const protocols = protocols_build.select(b, target, optimize, "26.2");
    b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols);
    const tests = b.createModule(.{ .root_source_file = b.path("src/test.zig"), .target = target, .optimize = optimize });
    tests.addImport("protocols", protocols);
    inline for (.{ "host", "reload", "sessions", "connection", "players" }) |name| tests.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    tests.addImport("vanilla", b.dependency("vanilla", .{ .target = target, .optimize = optimize }).module("lightning_rod_vanilla_1_21_6"));
    const core = b.dependency("lightning_rod", .{ .target = target, .optimize = optimize });
    tests.addImport("lightning_rod", core.module("lightning_rod"));
    tests.addObjectFile(core.namedLazyPath("runtime"));
    tests.addImport("client", b.createModule(.{ .root_source_file = b.dependency("bench_stress", .{ .target = target, .optimize = optimize }).path("src/client.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "protocols", .module = protocols },
        .{ .name = "minecraft_java", .module = b.dependency("minecraft_java", .{ .target = target, .optimize = optimize }).module("minecraft_java") },
    } }));
    b.step("test", "Run whole servers, on threads and on one loop").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tests })).step);
}
