const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("terrain", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "domains", "world_blocks", "block_properties", "chunks", "deflate", "game_data", "lighting", "lightning_rod", "metrics", "minecraft_java", "minecraft_packets", "occlusion", "players", "records", "sessions", "storage", "worlds", "zstandard" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    module.addImport("protocol_support", b.dependency("protocol_support", .{ .target = target, .optimize = optimize }).module("encoding"));
    module.addImport("wire_1_21_5", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_5"));
    module.addImport("wire_26_1", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_26_1"));
    module.addImport("wire_26_3", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_26_3"));

    // Standalone development selects every supported release, as a server does by default,
    // so encodings that differ between releases are always compiled and tested. Consumers
    // supply their own selection.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const tests = b.addTest(.{ .root_module = module, .filters = if (filter) |value| &.{value} else &.{} });
    const test_step = b.step("test", "Verify lighting, chunk encoding, delivery and streaming");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const networking = b.dependency("sessions", .{ .target = target, .optimize = optimize }).module("sessions").import_table.get("networking").?;
    const lighting_bench_module = b.createModule(.{ .root_source_file = b.path("src/lighting_bench.zig"), .target = target, .optimize = optimize });
    for (module.import_table.keys(), module.import_table.values()) |name, dependency| lighting_bench_module.addImport(name, dependency);
    lighting_bench_module.addImport("networking", networking);
    const lighting_bench = b.addTest(.{ .root_module = lighting_bench_module, .filters = if (filter) |value| &.{value} else &.{"lighting pipeline"} });
    const lighting_bench_run = std.Build.Step.Run.create(b, "lighting pipeline operations");
    lighting_bench_run.addArtifactArg(lighting_bench);
    test_step.dependOn(&lighting_bench_run.step);
    const lighting_load_module = b.createModule(.{ .root_source_file = b.path("src/lighting_load.zig"), .target = target, .optimize = optimize });
    for (lighting_bench_module.import_table.keys(), lighting_bench_module.import_table.values()) |name, dependency| lighting_load_module.addImport(name, dependency);
    // The streaming tests over a client model, apart from the tests of the files they import.
    const streaming_tests = b.addTest(.{ .root_module = lighting_load_module, .filters = if (filter) |value| &.{value} else &.{ "cold lighting streams", "edited light", "a column larger than a page", "a stalled flood", "players due a view", "a flood goes on", "a player walled in", "a long pass has many floods", "land nobody made yet", "one player's asks", "a player joining where", "a player joining beside", "64 who join", "a section shown a player", "a block changed on a column border", "columns that leave memory", "a player who joins while a block changes" } });
    test_step.dependOn(&b.addRunArtifact(streaming_tests).step);
    // Of what a fuzzer holds preparing to, apart as well.
    const drift_module = b.createModule(.{ .root_source_file = b.path("src/drift_test.zig"), .target = target, .optimize = optimize });
    for (lighting_bench_module.import_table.keys(), lighting_bench_module.import_table.values()) |name, dependency| drift_module.addImport(name, dependency);
    const drift_tests = b.addTest(.{ .root_module = drift_module, .filters = if (filter) |value| &.{value} else &.{ "what is prepared is of", "one change nobody", "a frame repaired of", "a frame there is", "a frame of handed light" } });
    test_step.dependOn(&b.addRunArtifact(drift_tests).step);
    const benchmark_lighting = b.step("bench-lighting", "Measure deterministic lighting pipeline operation counts");
    benchmark_lighting.dependOn(&lighting_bench_run.step);
}
