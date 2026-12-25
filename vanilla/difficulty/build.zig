const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("vanilla_difficulty", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "chat", "commands", "domains", "entities", "lightning_rod", "players", "records", "storage", "vanilla_player", "vanilla_world" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    module.addImport("wire_1_21_5", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_5"));
    module.addImport("wire_1_21_6", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_6"));

    // Standalone development selects every supported release, as vanilla_world does.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    const test_step = b.step("test", "Verify difficulty and local difficulty");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
