const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("domains", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    module.addImport("lightning_rod", b.dependency("lightning_rod", .{ .target = target, .optimize = optimize }).module("lightning_rod"));
    module.addImport("players", b.dependency("players", .{ .target = target, .optimize = optimize }).module("players"));
    module.addImport("entities", b.dependency("entities", .{ .target = target, .optimize = optimize }).module("entities"));

    // Standalone development selects every supported release, as a server does by default.
    // Consumers supply their own selection.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    b.step("test", "Verify the ticking and view domains").dependOn(&b.addRunArtifact(tests).step);
}
