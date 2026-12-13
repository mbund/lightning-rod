const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("vanilla_furnaces", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "game_data", "lightning_rod", "chunks", "storage", "records", "metrics", "inventories", "world_blocks", "players", "vanilla_items", "vanilla_player", "vanilla_inventory", "vanilla_blocks", "vanilla_content", "vanilla_crafting", "vanilla_survival", "vanilla_containers" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));

    // Standalone development selects every supported release, as vanilla_containers does.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    const test_step = b.step("test", "Verify furnaces, their recipes and fuels");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
