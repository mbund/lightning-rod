const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("vanilla_bodies", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "chunks", "entities", "game_data", "lightning_rod", "players", "terrain", "vanilla_content", "vanilla_world", "world_blocks", "worlds" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    module.addAnonymousImport("body_states", .{ .root_source_file = stateTable(b, b.dependency("game_data", .{ .target = b.graph.host, .optimize = .debug }).module("game_data")) });

    // Standalone development selects every supported release, as a server does by default,
    // so encodings that differ between releases are always compiled and tested. Consumers
    // supply their own selection.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    const test_step = b.step("test", "Verify bodies");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// What game data alone decides about each block state for mobs, derived by the host at build
/// time with the given game data. A server built for other game data derives it with that data.
pub fn stateTable(b: *std.Build, gameplay: *std.Build.Module) std.Build.LazyPath {
    const module = b.createModule(.{ .root_source_file = b.path("src/generate_states.zig"), .target = b.graph.host, .optimize = .debug });
    module.addImport("game_data", gameplay);
    const generator = b.addExecutable(.{ .name = "generate-body-states", .root_module = module });
    return b.addRunArtifact(generator).addOutputFileArg("body_states.bin");
}
