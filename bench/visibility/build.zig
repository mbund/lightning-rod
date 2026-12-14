const std = @import("std");
const game_data = @import("game_data");
const protocols_build = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const protocols = protocols_build.select(b, target, optimize, game_data.minecraft_version);
    const packets = b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets");
    packets.addImport("protocols", protocols);
    const occlusion = b.dependency("occlusion", .{ .target = target, .optimize = optimize }).module("occlusion");
    const root = b.createModule(.{ .root_source_file = b.path("src/visibility_bench.zig"), .target = target, .optimize = optimize });
    inline for (.{ "chunks", "game_data", "lighting", "metrics", "records", "sessions", "storage", "terrain", "worlds" }) |name|
        root.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    root.addImport("minecraft_packets", packets);
    root.addImport("occlusion", occlusion);
    for ([_][]const u8{ "oracle", "topology" }) |name| root.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})) });
    const executable = b.addExecutable(.{ .name = "visibility-bench", .root_module = root });
    b.installArtifact(executable);
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step("bench", "Compare section disclosure with exact opaque voxel visibility").dependOn(&run.step);
    const cave_run = b.addRunArtifact(executable);
    cave_run.addArg("--caves");
    cave_run.addPassthruArgs();
    b.step("caves", "Compare imported underground cave visibility with the exact oracle").dependOn(&cave_run.step);
    const test_step = b.step("test", "Verify the independent visibility oracle and topology diagnostics");
    for ([_][]const u8{ "oracle.zig", "topology.zig" }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}", .{source})), .target = target, .optimize = optimize }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const safety = b.createModule(.{ .root_source_file = b.path("src/occlusion_reference_test.zig"), .target = target, .optimize = optimize });
    for (root.import_table.keys(), root.import_table.values()) |name, dependency| safety.addImport(name, dependency);
    const safety_run = b.addRunArtifact(b.addTest(.{ .root_module = safety }));
    test_step.dependOn(&safety_run.step);
    b.step("test-disclosure", "Verify production disclosure against independent ray witnesses").dependOn(&safety_run.step);
    b.step("test-incremental", "Verify incremental visibility against fresh solves").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = occlusion, .filters = &.{"incremental edits"} })).step);
}
