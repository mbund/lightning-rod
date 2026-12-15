const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const metrics = b.dependency("metrics", .{ .target = target, .optimize = optimize }).module("metrics");
    const records = b.dependency("records", .{ .target = target, .optimize = optimize });
    const storage = b.dependency("storage", .{ .target = target, .optimize = optimize });
    const lightning_rod = b.dependency("lightning_rod", .{ .target = target, .optimize = optimize }).module("lightning_rod");
    // The simulation checked against itself as it runs, on in Debug: every still path against its
    // full tick. A build that wants it in another mode puts its own options in place of these, as
    // the tick bench's fuzz does.
    const verify = b.addOptions();
    verify.addOption(bool, "verify", optimize == .debug);
    const verify_options = verify.createModule();

    _ = b.addModule("entities", .{
        .root_source_file = b.path("src/entities.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lightning_rod", .module = lightning_rod },
            .{ .name = "metrics", .module = metrics },
            .{ .name = "records", .module = records.module("records") },
            .{ .name = "storage", .module = storage.module("storage") },
            .{ .name = "verify_options", .module = verify_options },
        },
    });

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lightning_rod", .module = lightning_rod },
            .{ .name = "metrics", .module = metrics },
            .{ .name = "records", .module = records.module("records") },
            .{ .name = "storage", .module = storage.module("storage") },
            .{ .name = "verify_options", .module = verify_options },
        },
    }) });
    b.step("test", "Run the entities tests").dependOn(&b.addRunArtifact(tests).step);
}
