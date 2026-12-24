const std = @import("std");
const protocols_build = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const protocols = protocols_build.select(b, target, optimize, protocols_build.option(b));
    const vanilla = b.dependency("vanilla", .{ .target = target, .optimize = optimize });
    b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols);
    const executable = b.addExecutable(.{
        .name = "lightning_rod_embedded",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .imports = &.{
                .{ .name = "connection", .module = b.dependency("connection", .{ .target = target, .optimize = optimize }).module("connection") },
                .{ .name = "players", .module = b.dependency("players", .{ .target = target, .optimize = optimize }).module("players") },
                .{ .name = "records", .module = b.dependency("records", .{ .target = target, .optimize = optimize }).module("records") },
                .{ .name = "protocols", .module = protocols },
                .{ .name = "lightning_rod", .module = b.dependency("lightning_rod", .{ .target = target, .optimize = optimize }).module("lightning_rod") },
                .{ .name = "profile", .module = b.dependency("lightning_rod_server", .{ .target = target, .optimize = optimize }).module("lightning_rod_server") },
                .{ .name = "sessions", .module = b.dependency("sessions", .{ .target = target, .optimize = optimize }).module("sessions") },
                .{ .name = "vanilla", .module = vanilla.module("lightning_rod_vanilla_1_21_6") },
            },
        }),
    });
    b.installArtifact(executable);
    const run = b.addRunArtifact(executable);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("run", "Run all server services on one thread").dependOn(&run.step);
    b.addNamedLazyPath("server", executable.getEmittedBin());
}
