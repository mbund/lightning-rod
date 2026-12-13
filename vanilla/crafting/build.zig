const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("vanilla_crafting", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "game_data", "inventories", "lightning_rod", "minecraft_model", "minecraft_packets", "vanilla_content", "vanilla_items" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    module.addImport("wire_1_21_11", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_11"));
    module.addImport("wire_1_21_5", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_5"));
    module.addImport("wire_1_21_6", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_6"));
    module.addImport("wire_1_21_8", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_8"));
    module.addImport("wire_1_21_9", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_9"));
    module.addImport("wire_26_1", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_26_1"));
    module.addImport("wire_26_2", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_26_2"));
    module.addImport("wire_26_3", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_26_3"));

    // Standalone development selects every supported release, as a server does by default,
    // so encodings that differ between releases are always compiled and tested. Consumers
    // supply their own selection.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    const test_step = b.step("test", "Verify recipes, smelting and the recipe book's data");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // EXTRAS
}
