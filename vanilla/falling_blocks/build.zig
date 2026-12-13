const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("vanilla_falling_blocks", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "game_data", "lightning_rod", "chunks", "entities", "records", "storage", "inventories", "ticks", "world_blocks", "players", "sessions", "replication", "minecraft_packets", "vanilla_player", "vanilla_world", "vanilla_item_entities", "vanilla_items", "vanilla_content", "vanilla_blocks", "vanilla_bodies" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));

    // Standalone development selects every supported release, as vanilla_containers does.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    const test_step = b.step("test", "Verify falling blocks");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
