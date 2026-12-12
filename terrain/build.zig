const std = @import("std");
const game_data = @import("game_data");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("terrain", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    inline for (.{ "domains", "world_blocks", "block_properties", "chunks", "deflate", "game_data", "lighting", "lightning_rod", "metrics", "minecraft_java", "minecraft_packets", "occlusion", "players", "records", "sessions", "storage", "worlds", "zstandard" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    module.addImport("protocol_support", b.dependency("protocol_support", .{ .target = target, .optimize = optimize }).module("encoding"));
    module.addImport("wire_1_21_5", b.dependency("protocol_1_21_5", .{ .target = target, .optimize = optimize }).module("wire"));
    module.addImport("wire_26_1", b.dependency("protocol_26_1", .{ .target = target, .optimize = optimize }).module("wire"));
    module.addImport("wire_26_3", b.dependency("protocol_26_3", .{ .target = target, .optimize = optimize }).module("wire"));

    // Standalone development selects every supported release, as a server does by default,
    // so encodings that differ between releases are always compiled and tested. Consumers
    // supply their own selection.
    if (b.dep_prefix.len == 0) {
        const single = b.option(bool, "single-release", "Select only the gameplay baseline release, the smallest catalog a server can run") orelse false;
        const releases = b.option([]const u8, "releases", "Comma-separated protocol releases, every supported one by default") orelse if (single) game_data.minecraft_version else "";
        const selected = if (releases.len == 0)
            b.lazyDependency("protocols", .{ .target = target, .optimize = optimize })
        else
            b.lazyDependency("protocols", .{ .target = target, .optimize = optimize, .releases = releases });
        if (selected) |protocols| b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.module("protocols"));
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
    const movement_tests = b.addRunArtifact(b.addTest(.{ .root_module = lighting_load_module, .filters = &.{"streaming movement"} }));
    b.step("test-streaming-movement", "Verify moving observers while chunk delivery catches up").dependOn(&movement_tests.step);
    test_step.dependOn(&movement_tests.step);
    const view_distance_tests = b.addRunArtifact(b.addTest(.{ .root_module = lighting_load_module, .filters = &.{"view distance it asks for"} }));
    b.step("test-streaming-view-distance", "Verify streams send each player its own view distance").dependOn(&view_distance_tests.step);
    test_step.dependOn(&view_distance_tests.step);
    const cold_tests = b.addRunArtifact(b.addTest(.{ .root_module = lighting_load_module, .filters = &.{"cold lighting streams"} }));
    b.step("test-streaming-cold", "Verify cold lighting progress with separated observers and constrained caches").dependOn(&cold_tests.step);
    test_step.dependOn(&cold_tests.step);
    const edit_tests = b.addRunArtifact(b.addTest(.{ .root_module = lighting_load_module, .filters = &.{"edited light"} }));
    b.step("test-streaming-edits", "Verify light updates after block edits against a client model").dependOn(&edit_tests.step);
    test_step.dependOn(&edit_tests.step);
    const large_tests = b.addRunArtifact(b.addTest(.{ .root_module = lighting_load_module, .filters = &.{"a column larger than a page"} }));
    b.step("test-streaming-large", "Verify a column past a page reaches its player").dependOn(&large_tests.step);
    test_step.dependOn(&large_tests.step);
    const truth_tests = b.addRunArtifact(b.addTest(.{ .root_module = lighting_load_module, .filters = &.{"a column within reach"} }));
    b.step("test-streaming-truth", "Verify a column within reach carries its true blocks").dependOn(&truth_tests.step);
    test_step.dependOn(&truth_tests.step);
    const falling_tests = b.addRunArtifact(b.addTest(.{ .root_module = lighting_load_module, .filters = &.{"a player falling through"} }));
    b.step("test-streaming-falling", "Verify a falling player holds every section around its eyes").dependOn(&falling_tests.step);
    test_step.dependOn(&falling_tests.step);
    const benchmark_lighting = b.step("bench-lighting", "Measure deterministic lighting pipeline operation counts");
    benchmark_lighting.dependOn(&lighting_bench_run.step);
}
