const std = @import("std");
const protocols_build = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const protocols = protocols_build.select(b, target, optimize, protocols_build.option(b));
    const vanilla = b.dependency("vanilla", .{ .target = target, .optimize = optimize }).module("lightning_rod_vanilla_1_21_6");
    b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols);
    const sessions = b.dependency("sessions", .{ .target = target, .optimize = optimize }).module("sessions");
    // The fuzz step's checks of the simulation against itself, in any mode: the entities every
    // package shares take these options in place of their own.
    const entities = vanilla.import_table.get("entities").?;
    if (b.option(bool, "verify", "Check every still path against its full tick and every checkpoint against the tick digest, as Debug does") orelse false) {
        const verify = b.addOptions();
        verify.addOption(bool, "verify", true);
        entities.addImport("verify_options", verify.createModule());
    }
    const executable = b.addExecutable(.{
        .name = "tick-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "chunks", .module = b.dependency("chunks", .{ .target = target, .optimize = optimize }).module("chunks") },
                .{ .name = "inventories", .module = b.dependency("inventories", .{ .target = target, .optimize = optimize }).module("inventories") },
                .{ .name = "players", .module = b.dependency("players", .{ .target = target, .optimize = optimize }).module("players") },
                .{ .name = "replication", .module = b.dependency("replication", .{ .target = target, .optimize = optimize }).module("replication") },
                .{ .name = "lightning_rod", .module = b.dependency("lightning_rod", .{ .target = target, .optimize = optimize }).module("lightning_rod") },
                .{ .name = "vanilla", .module = vanilla },
                .{ .name = "game_data", .module = vanilla.import_table.get("game_data").? },
                .{ .name = "entities", .module = entities },
                .{ .name = "terrain", .module = vanilla.import_table.get("terrain").? },
                .{ .name = "sessions", .module = sessions },
                .{ .name = "networking", .module = sessions.import_table.get("networking").? },
                .{ .name = "protocols", .module = protocols },
                .{ .name = "tps", .module = b.dependency("tps", .{ .target = target, .optimize = optimize }).module("tps") },
            },
        }),
    });
    executable.root_module.addObjectFile(b.dependency("lightning_rod", .{ .target = target, .optimize = optimize }).namedLazyPath("runtime"));
    b.installArtifact(executable);
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step("bench", "Measure vanilla simulation ticks across player counts and audiences").dependOn(&run.step);
    // Seeds, as first-last, each run and then replayed from what reached its ticks, the two held to
    // each other tick by tick.
    const seeds = b.option([]const u8, "fuzz-seeds", "Seeds the fuzz step runs, as first-last") orelse "1-4";
    const mode = b.option([]const u8, "fuzz-mode", "replay: the straight run replayed from its start, restarts: restarted from each checkpoint of a long run, sweep: from every tick of a short one") orelse "replay";
    const fuzz_ticks = b.option([]const u8, "fuzz-ticks", "Ticks of events after the warm ticks") orelse "1000";
    const fuzz = b.addRunArtifact(executable);
    fuzz.addArgs(&.{ b.fmt("--fuzz={s}", .{seeds}), b.fmt("--fuzz-mode={s}", .{mode}), b.fmt("--ticks={s}", .{fuzz_ticks}) });
    fuzz.addPassthruArgs();
    fuzz.has_side_effects = true;
    b.step("fuzz", "Hold a run under random events and its replay to each other, tick by tick").dependOn(&fuzz.step);
}
