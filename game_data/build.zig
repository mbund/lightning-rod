const std = @import("std");
const protocol_codegen = @import("protocol_codegen");

pub const minecraft_version = std.mem.trim(u8, @embedFile("baseline"), " \t\r\n");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const support = b.dependency("encoding", .{ .target = target, .optimize = optimize }).module("encoding");
    const snapshotter = b.dependency("registry_snapshotter", .{ .@"minecraft-version" = minecraft_version });
    const snapshot = snapshotter.namedLazyPath("snapshot");
    b.addNamedLazyPath("snapshot", snapshot);
    const generator = protocol_codegen.Codegen.init(b, .{
        .tools = b.dependency("protocol_codegen", .{}),
        .target = target,
        .optimize = optimize,
        .support = support,
    });
    // The packets as the baseline's own encoders write them.
    const protocol = snapshotter.namedLazyPath("protocol");
    b.addNamedLazyPath("protocol", protocol);
    const schema = generator.schema(.{ .input = protocol, .output = "item_schema.zig" });
    const extracted = snapshotter.namedLazyPath("data");
    b.addNamedLazyPath("extracted", extracted);
    const registry = generator.registry(.{ .data = extracted, .snapshot = snapshot, .canonical_data = extracted, .canonical_snapshot = snapshot, .output = "registry.zig" });
    b.modules.put(b.allocator, "schema", schema) catch @panic("out of memory");
    b.modules.put(b.allocator, "registry", registry) catch @panic("out of memory");
    const module = b.addModule("game_data", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lighting", .module = b.dependency("lighting", .{ .target = target, .optimize = optimize }).module("lighting") },
            .{ .name = "schema", .module = schema },
            .{ .name = "registry", .module = registry },
            .{ .name = "support", .module = support },
        },
    });
    const version = b.addOptions();
    version.addOption([]const u8, "value", minecraft_version);
    module.addOptions("canonical_version", version);
    module.addAnonymousImport("canonical_identity", .{ .root_source_file = identity(b, registry, minecraft_version) });
    module.addAnonymousImport("lighting_snapshot", .{ .root_source_file = snapshotter.namedLazyPath("lighting") });
    module.addAnonymousImport("physics_snapshot", .{ .root_source_file = snapshotter.namedLazyPath("physics") });
    module.addAnonymousImport("registry_snapshot", .{ .root_source_file = snapshot });
    module.addAnonymousImport("fuel_snapshot", .{ .root_source_file = snapshotter.namedLazyPath("fuels") });
    module.addAnonymousImport("vanilla_pack", .{ .root_source_file = snapshotter.namedLazyPath("pack") });
    b.step("check", "Check the generated gameplay data module").dependOn(&b.addLibrary(.{
        .name = "game_data",
        .root_module = module,
    }).step);
    b.step("test", "Verify the gameplay data read from the game").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
}

pub fn identity(b: *std.Build, registry: *std.Build.Module, version_name: []const u8) std.Build.LazyPath {
    const version = b.addOptions();
    version.addOption([]const u8, "value", version_name);
    const executable = b.addExecutable(.{
        .name = "registry-identity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/identity.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .imports = &.{.{ .name = "registry", .module = b.createModule(.{ .root_source_file = registry.root_source_file }) }},
        }),
    });
    executable.root_module.addOptions("canonical_version", version);
    return b.addRunArtifact(executable).addOutputFileArg("identity.bin");
}
