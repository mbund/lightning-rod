const std = @import("std");
pub const catalog = @import("catalog.zig");

pub fn build(b: *std.Build) void {
    // The releases CI extracts, each with its extractor, as a GitHub Actions matrix.
    const Row = struct { release: []const u8, api: catalog.Api };
    var rows: [catalog.versions.len]Row = undefined;
    for (catalog.versions, &rows) |version, *row| row.* = .{ .release = version.minecraft_version, .api = version.api };
    const matrix = std.json.Stringify.valueAlloc(b.allocator, .{ .include = rows }, .{}) catch @panic("OOM");
    const print = b.addSystemCommand(&.{"cat"});
    print.addFileArg(b.addWriteFiles().add("releases.json", matrix));
    print.has_side_effects = true;
    b.step("releases", "Print the releases to extract as a CI matrix in JSON").dependOn(&print.step);

    const version = b.option([]const u8, "minecraft-version", "Minecraft release to extract") orelse return;
    const api = (catalog.versions[catalog.releaseIndex(version) orelse std.debug.panic("{s} is not in the release catalog", .{version})]).api;
    if (b.graph.environ_map.get("LIGHTNING_ROD_REGISTRIES")) |directory| {
        const snapshot: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ directory, b.fmt("{s}.bin", .{version}) }) };
        b.addNamedLazyPath("snapshot", snapshot);
        b.addNamedLazyPath("lighting", .{ .cwd_relative = b.pathJoin(&.{ directory, b.fmt("{s}-lighting.bin", .{version}) }) });
        if (api != .layered) {
            b.addNamedLazyPath("fuels", .{ .cwd_relative = b.pathJoin(&.{ directory, b.fmt("{s}-fuels.bin", .{version}) }) });
            b.addNamedLazyPath("physics", .{ .cwd_relative = b.pathJoin(&.{ directory, b.fmt("{s}-physics.bin", .{version}) }) });
        }
        b.addNamedLazyPath("protocol", .{ .cwd_relative = b.pathJoin(&.{ directory, b.fmt("{s}-protocol.json", .{version}) }) });
        b.addNamedLazyPath("pack", .{ .cwd_relative = b.pathJoin(&.{ directory, b.fmt("{s}-pack.bin", .{version}) }) });
        b.addNamedLazyPath("data", .{ .cwd_relative = b.pathJoin(&.{ directory, b.fmt("{s}-data.json", .{version}) }) });
        _ = b.step("snapshot", "Use the prepared Minecraft registries");
        return;
    }
    const files = b.addWriteFiles();
    const directory = b.fmt("{s}-{s}", .{ version, @tagName(api) });
    for ([_][]const u8{ "build.gradle", "settings.gradle", "gradle.properties" }) |name|
        _ = files.addCopyFile(b.path(name), b.fmt("{s}/{s}", .{ directory, name }));
    _ = files.addCopyDirectory(b.path("src"), b.fmt("{s}/src", .{directory}), .{});

    const command = std.Build.Step.Run.create(b, b.fmt("extract Minecraft {s} registries", .{version}));
    command.rename_step_with_output_arg = false;
    _ = command.captureStdOut(.{ .basename = "gradle.log" });
    _ = command.captureStdErr(.{ .basename = "gradle-stderr.log" });
    if (b.graph.host.result.os.tag == .linux) {
        command.addArgs(&.{ "flock", "--exclusive" });
        command.addDirectoryArg(b.graph.path(.global_cache, "registry-snapshotter.lock"));
    }
    if (b.graph.host.result.os.tag == .windows) command.addArgs(&.{ "cmd", "/c" });
    command.addFileArg(b.path(if (b.graph.host.result.os.tag == .windows) "gradlew.bat" else "gradlew"));
    command.addFileInput(b.path("gradle/wrapper/gradle-wrapper.jar"));
    command.addFileInput(b.path("gradle/wrapper/gradle-wrapper.properties"));
    command.setCwd(b.path("."));
    command.addArgs(&.{ "--no-daemon", "--project-dir" });
    command.addDirectoryArg(files.getDirectory().path(b, directory));
    command.addArg("--project-cache-dir");
    _ = command.addOutputDirectoryArg("gradle-project-cache");
    command.addArgs(&.{ "registrySnapshot", b.fmt("-Pminecraft_version={s}", .{version}) });
    command.addArg(b.fmt("-Pregistry_api={s}", .{@tagName(api)}));
    const output = command.addPrefixedOutputFileArg("-PsnapshotOutput=", "registries.bin");
    _ = command.addPrefixedOutputDirectoryArg("-PbuildRoot=", "gradle-build");
    command.addArg("lightingSnapshot");
    b.addNamedLazyPath("lighting", command.addPrefixedOutputFileArg("-PlightingOutput=", "lighting.bin"));
    if (api != .layered) {
        b.addNamedLazyPath("fuels", command.addPrefixedOutputFileArg("-PfuelOutput=", "fuels.bin"));
        b.addNamedLazyPath("physics", command.addPrefixedOutputFileArg("-PphysicsOutput=", "physics.bin"));
    }
    b.addNamedLazyPath("protocol", command.addPrefixedOutputFileArg("-PprotocolOutput=", "protocol.json"));
    b.addNamedLazyPath("pack", command.addPrefixedOutputFileArg("-PpackOutput=", "pack.bin"));
    b.addNamedLazyPath("data", command.addPrefixedOutputFileArg("-PdataOutput=", "data.json"));
    b.addNamedLazyPath("snapshot", output);
    b.step("snapshot", "Extract the selected Minecraft registries").dependOn(&command.step);
}

