const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const metrics = b.dependency("metrics", .{ .target = target, .optimize = optimize }).module("metrics");
    const storage = b.dependency("storage", .{ .target = target, .optimize = optimize });
    const module = b.addModule("records", .{
        .root_source_file = b.path("src/cache.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "metrics", .module = metrics }, .{ .name = "storage", .module = storage.module("storage") } },
    });
    const log_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/log.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "metrics", .module = metrics }, .{ .name = "storage", .module = storage.module("storage") } } }) });
    const filter = b.option([]const u8, "test-filter", "Run matching record tests");
    const test_step = b.step("test", "Verify cached records and persistent indexes");
    test_step.dependOn(&b.addRunArtifact(log_tests).step);
    for ([_][]const u8{ "src/keeper_test.zig", "src/arrivals_test.zig", "src/cache_test.zig", "src/model_test.zig", "src/table_test.zig" }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "records", .module = module }, .{ .name = "metrics", .module = metrics }, .{ .name = "storage", .module = storage.module("storage") } },
        }), .filters = if (filter) |value| &.{value} else &.{} });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    // The roll's cases, one per disk operation, dealt to binaries that run side by side.
    const roll_shards = 4;
    for (0..roll_shards) |shard| {
        const options = b.addOptions();
        options.addOption(u32, "shard", @intCast(shard));
        options.addOption(u32, "shards", roll_shards);
        const tests = b.addTest(.{ .name = b.fmt("roll_test_{d}", .{shard}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/roll_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "records", .module = module }, .{ .name = "storage", .module = storage.module("storage") }, .{ .name = "roll", .module = options.createModule() } },
        }), .filters = if (filter) |value| &.{value} else &.{} });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
