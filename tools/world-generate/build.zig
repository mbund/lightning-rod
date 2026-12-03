const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    module.addImport("anvil", b.dependency("anvil", .{ .target = target, .optimize = optimize }).module("anvil"));
    const executable = b.addExecutable(.{ .name = "world-generate", .root_module = module });
    b.installArtifact(executable);
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step("run", "Generate a square of vanilla terrain with a vanilla server").dependOn(&run.step);
}
