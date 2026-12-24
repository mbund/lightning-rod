const std = @import("std");
const builtin = @import("builtin");
const protocols = @import("protocol_catalog");
const artifacts_api = @import("artifacts.zig");
const child = @import("child.zig");
const reload = @import("reload_execve");

pub const Test = struct {
    executable: []const u8,
    replacement: []const u8,
    arguments: [2][]const u8,
    replaced: bool = false,
    released: bool = false,
    /// Whether the server before reads worlds of version 1, and this one's version 4 is refused by
    /// it. True of one commit only: from the next on both are 4, and this goes.
    refused: bool = false,

    pub fn releases(allocator: std.mem.Allocator) ![]const u8 {
        var names: [protocols.versions.len - 1][]const u8 = undefined;
        var count: usize = 0;
        for (protocols.versions) |version| {
            if (version.protocol_number == protocols.latest.protocol_number) continue;
            names[count] = version.minecraft_version;
            count += 1;
        }
        std.debug.assert(count == names.len);
        return std.mem.join(allocator, ",", &names);
    }

    pub fn prepare(init: std.process.Init, current: []const u8, artifacts: []const u8, world: []const u8, revision: []const u8, process_group: *std.atomic.Value(std.posix.pid_t)) !Test {
        const allocator = init.arena.allocator();
        const root = std.mem.trim(u8, try command(init, &.{ "git", "rev-parse", "--show-toplevel" }, null), "\r\n");
        const previous = std.mem.trim(u8, try command(init, &.{ "git", "rev-parse", "--verify", "--end-of-options", try std.fmt.allocPrint(allocator, "{s}^{{commit}}", .{revision}) }, root), "\r\n");
        const head = std.mem.trim(u8, try command(init, &.{ "git", "rev-parse", "HEAD" }, root), "\r\n");
        const selected_releases = try releases(allocator);
        const cwd = std.Io.Dir.cwd();
        const executable_source = if (init.environ_map.get("LIGHTNING_ROD_E2E_PREVIOUS")) |directory|
            try std.fs.path.join(allocator, &.{ directory, previous, "lightning_rod" })
        else source: {
            const cache = try std.fs.path.join(allocator, &.{ root, "e2e/.zig-cache/upgrades", previous });
            const checkout = try std.fs.path.join(allocator, &.{ cache, "source" });
            try cwd.createDirPath(init.io, cache);
            const lock = try cwd.createFile(init.io, try std.fs.path.join(allocator, &.{ cache, "build.lock" }), .{ .truncate = false, .lock = .exclusive });
            defer lock.close(init.io);
            const complete = try std.fs.path.join(allocator, &.{ cache, "checkout.complete" });
            const exists = if (cwd.access(init.io, complete, .{})) |_| true else |err| switch (err) {
                error.FileNotFound => false,
                else => return err,
            };
            if (!exists) {
                try cwd.deleteTree(init.io, checkout);
                try cwd.createDir(init.io, checkout, .default_dir);
                const archive = try std.fs.path.join(allocator, &.{ cache, "source.tar" });
                _ = try command(init, &.{ "git", "archive", "--format=tar", "--output", archive, previous }, root);
                _ = try command(init, &.{ "tar", "-xf", archive, "-C", checkout }, root);
                try cwd.deleteFile(init.io, archive);
                try cwd.writeFile(init.io, .{ .sub_path = complete, .data = previous });
            }
            const prefix = try std.fs.path.join(allocator, &.{ cache, protocols.latest.minecraft_version });
            const log = try cwd.createFile(init.io, try std.fs.path.join(allocator, &.{ artifacts, "previous-build.log" }), .{});
            defer log.close(init.io);
            const toolchain = try std.fs.path.join(allocator, &.{ cache, "zig" });
            _ = try command(init, &.{ "bash", try std.fs.path.join(allocator, &.{ root, ".github/scripts/install-zig.sh" }), toolchain }, checkout);
            const zig = try std.fs.path.join(allocator, &.{ toolchain, "zig" });
            const optimization = switch (builtin.mode) {
                .debug => "--release=off",
                .safe => "--release=safe",
                .fast => "--release=fast",
                .small => "--release=small",
            };
            const argv: []const []const u8 = &.{ zig, "build", optimization, try std.fmt.allocPrint(allocator, "-Dreleases={s}", .{selected_releases}), "--prefix", prefix };
            const build_directory = try std.fs.path.join(allocator, &.{ checkout, "examples/vanilla" });
            const compiler = try std.process.spawn(init.io, .{
                .argv = argv,
                .cwd = .{ .path = build_directory },
                .environ_map = init.environ_map,
                .stdin = .ignore,
                .stdout = .{ .file = log },
                .stderr = .{ .file = log },
                .pgid = 0,
            });
            var build: child.ManagedChild = .{ .child = compiler, .group = compiler.id orelse return error.ProcessIdUnavailable };
            process_group.store(build.group, .release);
            defer {
                build.stop(init.io);
                process_group.store(0, .release);
            }
            const result = try build.child.wait(init.io);
            if (result != .exited or result.exited != 0) return error.PreviousServerBuildFailed;
            break :source try std.fs.path.join(allocator, &.{ prefix, "bin/lightning_rod" });
        };

        const executable = try std.fs.path.join(allocator, &.{ world, "upgrade-server" });
        const replacement = try std.fs.path.join(allocator, &.{ world, "upgrade-next" });
        try cwd.copyFile(executable_source, cwd, executable, init.io, .{});
        try cwd.copyFile(current, cwd, replacement, init.io, .{});
        const evidence = try std.json.Stringify.valueAlloc(allocator, .{
            .previous_revision = previous,
            .current_revision = head,
            .current_worktree_dirty = (try command(init, &.{ "git", "status", "--porcelain" }, root)).len != 0,
            .withheld_version = protocols.latest.minecraft_version,
            .previous_releases = selected_releases,
            .current_executable = current,
        }, .{});
        try cwd.writeFile(init.io, .{ .sub_path = try std.fs.path.join(allocator, &.{ artifacts, "upgrade.json" }), .data = evidence });
        const refused = try readsVersion(allocator, init.io, executable, 1) and try readsVersion(allocator, init.io, replacement, 4);
        if (refused) {
            // Told beforehand, since the players read the refusal in chat before anything else says so.
            try cwd.writeFile(init.io, .{ .sub_path = try std.fs.path.join(allocator, &.{ artifacts, "upgrade.refusal-expected" }), .data = "ready" });
        } else try validateImages(init.io, executable, replacement);
        const key = init.environ_map.get("LIGHTNING_ROD_E2E_KEY") orelse return error.MissingEncryptionKey;
        return .{
            .executable = executable,
            .replacement = replacement,
            .refused = refused,
            .arguments = .{
                try std.fmt.allocPrint(allocator, "--encryption-key={s}", .{key}),
                try std.fmt.allocPrint(allocator, "--metrics-directory={s}", .{artifacts}),
            },
        };
    }

    pub fn poll(self: *Test, init: std.process.Init, artifacts: []const u8, peers: []const []const u8, server: std.posix.pid_t) !void {
        std.debug.assert(peers.len == 3);
        if (!self.replaced and try artifacts_api.allMarkers(init, artifacts, peers[0..2], ".upgrade-before") and
            try artifacts_api.allMarkers(init, artifacts, peers[2..3], ".upgrade-rejected"))
        {
            try std.Io.Dir.cwd().rename(self.replacement, .cwd(), self.executable, init.io);
            try std.posix.kill(server, .USR1);
            self.replaced = true;
        }
        if (!self.replaced or self.released) return;
        const answered = if (self.refused) try wasRejected(init, artifacts) else try artifacts_api.allMarkers(init, artifacts, peers[0..2], ".upgrade-after");
        if (answered) {
            try std.Io.Dir.cwd().writeFile(init.io, .{
                .sub_path = try std.fs.path.join(init.arena.allocator(), &.{ artifacts, if (self.refused) "upgrade.refused" else "upgrade.retry" }),
                .data = "ready",
            });
            self.released = true;
        }
    }

    fn readsVersion(allocator: std.mem.Allocator, io: std.Io, path: []const u8, version: u8) !bool {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
        defer allocator.free(bytes);
        return std.mem.find(u8, bytes, &("LRRESUME".* ++ [_]u8{ version, 0, 0, 0 })) != null;
    }

    /// Whether the running server said it goes on as it is.
    fn wasRejected(init: std.process.Init, artifacts: []const u8) !bool {
        const path = try std.fs.path.join(init.gpa, &.{ artifacts, "server.log" });
        defer init.gpa.free(path);
        const log = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .unlimited);
        defer init.gpa.free(log);
        return std.mem.find(u8, log, "event=reload_rejected reason=IncompatibleResume") != null;
    }
};

fn command(init: std.process.Init, argv: []const []const u8, directory: ?[]const u8) ![]const u8 {
    const result = try std.process.run(init.arena.allocator(), init.io, .{
        .argv = argv,
        .cwd = if (directory) |path| .{ .path = path } else .inherit,
        .environ_map = init.environ_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    if (result.term != .exited or result.term.exited != 0) {
        std.log.err("event=upgrade_command_failed command={s} stderr={s}", .{ argv[0], result.stderr });
        return error.UpgradeCommandFailed;
    }
    return result.stdout;
}

fn validateImages(io: std.Io, previous_path: []const u8, replacement_path: []const u8) !void {
    const previous = reload.Image.open(io, previous_path) catch |err| {
        std.log.err("event=upgrade_incompatible_previous reason={t}", .{err});
        return error.UpgradeHandoffIncompatible;
    };
    defer previous.close(io);
    const next = try reload.Image.open(io, replacement_path);
    defer next.close(io);
    if (previous.supports(protocols.latest.protocol_number, null)) return error.LatestProtocolNotWithheld;
    if (!next.supports(protocols.latest.protocol_number, null)) return error.LatestProtocolNotAdded;
    const existing = protocols.versions[protocols.releaseIndex(protocols.latest.minecraft_version).? - 1];
    if (!previous.supports(existing.protocol_number, null) or !next.supports(existing.protocol_number, null)) return error.ExistingProtocolRemoved;
}
