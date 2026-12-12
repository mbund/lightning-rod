const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const chunks = b.dependency("chunks", .{ .target = target, .optimize = optimize }).module("chunks");
    const records = b.dependency("records", .{ .target = target, .optimize = optimize }).module("records");
    const storage = b.dependency("storage", .{ .target = target, .optimize = optimize }).module("storage");
    const metrics = b.dependency("metrics", .{ .target = target, .optimize = optimize }).module("metrics");
    const fragments = b.addExecutable(.{ .name = "fragment-table", .root_module = b.createModule(.{
        .root_source_file = b.path("src/fragment_table.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "chunks", .module = chunks }, .{ .name = "storage", .module = storage }, .{ .name = "metrics", .module = metrics }, .{ .name = "records", .module = records }, .{ .name = "deflate", .module = chunks.import_table.get("deflate").? } },
    }) });
    const run_fragments = b.addRunArtifact(fragments);
    run_fragments.addPassthruArgs();
    b.step("fragment-table", "Fit the shared fragment table to a world's cached fragments and write its source").dependOn(&run_fragments.step);
}
