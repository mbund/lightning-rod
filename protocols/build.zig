const std = @import("std");
const game_data = @import("game_data");
const Codegen = @import("protocol_codegen").Codegen;
pub const catalog = @import("registry_snapshotter").catalog;

/// Every release in the catalog as modules, `wire_<release>` (its packets) and `protocol_<release>`
/// (its registries and connection), with dots in the release name as underscores. Which releases a
/// server speaks is chosen once, by the root build, with `select`.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    for (catalog.versions) |version| addRelease(b, target, optimize, version);
    _ = b.addModule("catalog", .{ .root_source_file = b.dependency("registry_snapshotter", .{}).path("catalog.zig") });
    if (b.dep_prefix.len != 0) return;

    const module = aggregate(b, target, optimize, option(b));
    // What changed on the wire between two releases, by default the newest two, each extracted from
    // its own jar.
    const after = b.option([]const u8, "after", "Release whose packets schema-diff compares") orelse catalog.latest.minecraft_version;
    const before = b.option([]const u8, "before", "Release schema-diff compares against") orelse catalog.versions[catalog.versions.len - 2].minecraft_version;
    const diff = b.addRunArtifact(b.dependency("protocol_codegen", .{}).artifact("schema-diff"));
    diff.addFileArg(b.dependency("registry_snapshotter", .{ .@"minecraft-version" = before }).namedLazyPath("protocol"));
    diff.addFileArg(b.dependency("registry_snapshotter", .{ .@"minecraft-version" = after }).namedLazyPath("protocol"));
    b.step("schema-diff", "Print the packets that changed between -Dbefore and -Dafter").dependOn(&diff.step);
    b.step("test", "Verify registry translations across the selected protocols").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    b.getInstallStep().dependOn(&b.addLibrary(.{ .name = "protocols", .root_module = module }).step);
}

/// The releases a root build's options name: `-Dreleases`, `-Dsingle-release` for the gameplay
/// baseline alone, or by default none, which `select` reads as the catalog's defaults.
pub fn option(b: *std.Build) []const u8 {
    const single = b.option(bool, "single-release", "Select only the gameplay baseline release, the smallest catalog a server can run") orelse false;
    return b.option([]const u8, "releases", "Comma-separated protocol releases, every supported one by default") orelse if (single) game_data.minecraft_version else "";
}

/// The protocols module over the releases a server speaks, `names` comma separated, or every
/// release from `catalog.default_minimum` on when empty. A root build calls this once and gives
/// the module to everything that reads the selection, which is why no package below a root does.
pub fn select(root: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, names: []const u8) *std.Build.Module {
    return aggregate(root.dependency("protocols", .{ .target = target, .optimize = optimize }).builder, target, optimize, names);
}

fn aggregate(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, names: []const u8) *std.Build.Module {
    var selected: std.ArrayList(catalog.Version) = .empty;
    if (names.len == 0) {
        selected.appendSlice(b.allocator, catalog.versions[catalog.releaseIndex(catalog.default_minimum).?..]) catch @panic("OOM");
    } else {
        var releases = std.mem.splitScalar(u8, names, ',');
        while (releases.next()) |name| {
            const version = catalog.versions[catalog.releaseIndex(name) orelse std.debug.panic("unknown protocol release '{s}'", .{name})];
            for (selected.items) |previous| {
                if (previous.protocol_number == version.protocol_number) break;
            } else selected.append(b.allocator, version) catch @panic("OOM");
        }
    }
    var source: std.Io.Writer.Allocating = .init(b.allocator);
    source.writer.writeAll("pub const entries = .{\n") catch @panic("OOM");
    for (0..selected.items.len) |index| source.writer.print("    @import(\"version_{}\"),\n", .{index}) catch @panic("OOM");
    source.writer.writeAll("};\n") catch @panic("OOM");
    const entries = b.createModule(.{ .root_source_file = b.addWriteFiles().add("selected_protocols.zig", source.written()) });
    for (selected.items, 0..) |version, index|
        entries.addImport(b.fmt("version_{}", .{index}), b.modules.get(b.fmt("protocol_{s}", .{suffix(b, version)})).?);
    const gameplay = b.dependency("game_data", .{ .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "minecraft_java", .module = b.dependency("minecraft_java", .{ .target = target, .optimize = optimize }).module("minecraft_java") },
            .{ .name = "sessions", .module = b.dependency("sessions", .{ .target = target, .optimize = optimize }).module("sessions") },
            .{ .name = "wire", .module = gameplay.module("schema") },
            .{ .name = "catalog", .module = entries },
            .{ .name = "registry", .module = gameplay.module("registry") },
            .{ .name = "support", .module = b.dependency("encoding", .{ .target = target, .optimize = optimize }).module("encoding") },
            .{ .name = "nbt", .module = b.dependency("nbt", .{ .target = target, .optimize = optimize }).module("nbt") },
        },
    });
}

/// One release's modules. Its packets and registry tables are generated from what
/// registry_snapshotter extracted from its jar, except the gameplay baseline's, which are
/// game_data's own.
fn addRelease(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, version: catalog.Version) void {
    const name = suffix(b, version);
    const gameplay = b.dependency("game_data", .{ .target = target, .optimize = optimize });
    const java = b.dependency("minecraft_java", .{ .target = target, .optimize = optimize });
    const generator = Codegen.init(b, .{
        .tools = b.dependency("protocol_codegen", .{}),
        .target = target,
        .optimize = optimize,
        .support = b.dependency("encoding", .{ .target = target, .optimize = optimize }).module("encoding"),
    });
    const snapshotter = b.dependency("registry_snapshotter", .{ .@"minecraft-version" = version.minecraft_version });
    const snapshot = snapshotter.namedLazyPath("snapshot");
    const baseline = std.mem.eql(u8, version.minecraft_version, game_data.minecraft_version);
    // Outputs named by release: under --fuzz every run reruns into a directory hashed from its
    // arguments alone, not its input files, so runs alike but for their inputs would share it.
    const wire = if (baseline) gameplay.module("schema") else generator.schema(.{ .input = snapshotter.namedLazyPath("protocol"), .output = b.fmt("schema_{s}.zig", .{name}) });
    const registry = if (baseline) gameplay.module("registry") else generator.registry(.{
        .data = snapshotter.namedLazyPath("data"),
        .snapshot = snapshot,
        .canonical_data = gameplay.namedLazyPath("extracted"),
        .canonical_snapshot = gameplay.namedLazyPath("snapshot"),
        .output = b.fmt("registry_{s}.zig", .{name}),
    });
    // The registry packets are encoded once, at build time, by a host program over the same
    // packets.
    const host_support = b.dependency("encoding", .{ .target = b.graph.host, .optimize = .debug }).module("encoding");
    const prepare = b.addExecutable(.{
        .name = "prepare-registries",
        .root_module = b.createModule(.{
            .root_source_file = java.path("src/prepare_registries.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .imports = &.{
                .{ .name = "wire", .module = b.createModule(.{
                    .root_source_file = wire.root_source_file,
                    .target = b.graph.host,
                    .optimize = .debug,
                    .imports = &.{.{ .name = "protocol_support", .module = host_support }},
                }) },
                .{ .name = "support", .module = host_support },
                .{ .name = "sessions", .module = java.builder.dependency("sessions", .{ .target = b.graph.host, .optimize = .debug }).module("sessions") },
            },
        }),
    });
    const command = b.addRunArtifact(prepare);
    command.addFileArg(snapshot);
    command.addArg(version.minecraft_version);
    const prepared = b.createModule(.{
        .root_source_file = command.addOutputFileArg("registry_packets.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "minecraft_java", .module = java.module("minecraft_java") }},
    });
    prepared.addAnonymousImport("registry_packet_bytes", .{ .root_source_file = command.addOutputFileArg("registry_packets.bin") });
    const facts = b.addOptions();
    facts.addOption(i32, "protocol_number", version.protocol_number);
    facts.addOption([]const u8, "minecraft_name", version.minecraft_version);
    facts.addOption([]const []const u8, "releases", version.accepted_names);
    // Each release's module needs a root file of its own.
    const module = b.addModule(b.fmt("protocol_{s}", .{name}), .{
        .root_source_file = b.addWriteFiles().addCopyFile(b.path("src/release.zig"), b.fmt("protocol_{s}.zig", .{name})),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "minecraft_java", .module = java.module("minecraft_java") },
            .{ .name = "wire", .module = wire },
            .{ .name = "registry", .module = registry },
            .{ .name = "registry_packets", .module = prepared },
            .{ .name = "release", .module = facts.createModule() },
        },
    });
    module.addAnonymousImport("registry_snapshot", .{ .root_source_file = snapshot });
    b.modules.put(b.allocator, b.fmt("wire_{s}", .{name}), wire) catch @panic("OOM");
}

/// A release's name as it appears in module names: 1.21.8 is 1_21_8.
fn suffix(b: *std.Build, version: catalog.Version) []const u8 {
    return std.mem.replaceOwned(u8, b.allocator, version.minecraft_version, ".", "_") catch @panic("OOM");
}
