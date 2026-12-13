const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("vanilla_items", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "game_data", "inventories", "lightning_rod", "minecraft_model", "minecraft_packets", "players", "records", "sessions", "vanilla_content", "vanilla_player" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    module.addImport("protocol_support", b.dependency("protocol_support", .{ .target = target, .optimize = optimize }).module("encoding"));
    module.addImport("wire_1_21_5", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_5"));
    module.addImport("wire_26_1", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_26_1"));

    // Standalone development selects every supported release, as a server does by default,
    // so encodings that differ between releases are always compiled and tested. Consumers
    // supply their own selection.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    const test_step = b.step("test", "Verify item data, registries, enchantments and loot");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // EXTRAS
}
