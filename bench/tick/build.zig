const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The server the bench measures is the fuzz library's, with the modules it was built with.
    const releases = b.option([]const u8, "releases", "Comma-separated protocol releases, every supported one by default") orelse "";
    const library = b.dependency("simulation_fuzz", .{ .target = target, .optimize = optimize, .releases = releases });
    const fuzz = library.module("simulation_fuzz");
    var imports: std.ArrayList(std.Build.Module.Import) = .empty;
    imports.append(b.allocator, .{ .name = "simulation_fuzz", .module = fuzz }) catch @panic("OOM");
    for ([_][]const u8{ "chunks", "inventories", "players", "replication", "lightning_rod", "vanilla", "game_data", "entities", "terrain", "sessions", "networking", "protocols", "tps" }) |name| {
        imports.append(b.allocator, .{ .name = name, .module = fuzz.import_table.get(name).? }) catch @panic("OOM");
    }
    const executable = b.addExecutable(.{
        .name = "tick-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports.items,
        }),
    });
    executable.root_module.addObjectFile(library.namedLazyPath("runtime"));
    b.installArtifact(executable);
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step("bench", "Measure vanilla simulation ticks across player counts and audiences").dependOn(&run.step);
}
