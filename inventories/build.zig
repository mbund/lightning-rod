const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const module = b.addModule("inventories", .{
        .root_source_file = b.path("src/inventories.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tested = b.createModule(.{
        .root_source_file = b.path("src/test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "inventories", .module = module }},
    });
    for ([_][]const u8{ "domains", "entities", "lightning_rod", "players", "records", "sessions", "storage" }) |name| {
        const imported = b.dependency(name, .{ .target = target, .optimize = optimize }).module(name);
        module.addImport(name, imported);
        tested.addImport(name, imported);
    }
    b.step("test", "Verify that no item is lost or doubled as its holders come, go and restart").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tested })).step);
}
