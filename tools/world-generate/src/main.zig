//! Generates a square of vanilla terrain with a vanilla server: chunks from -side/2 to side/2 - 1
//! on both axes. Areas of 16 x 16 chunks are force loaded a few at a time over RCON, which
//! generates them in full, and let go once every chunk of them is saved full. Run again with the
//! same arguments, it goes on where it stopped. The world it leaves is what world-import reads.
//!
//! Gameplay that would change the terrain or fill it with mobs while it is loaded is off: random
//! ticks, mob spawning, fire, weather. What generation itself places (structures, animals) stays.

const std = @import("std");
const anvil = @import("anvil");

const password = "lightning-rod-generate";
const area_side = 16;
const flight_max = 32;
/// Twenty minutes of checks three seconds apart: an area takes seconds.
const checks_max = 400;

const Options = struct {
    server: ?[]const u8 = null,
    output: ?[]const u8 = null,
    seed: i64 = 20261202,
    side: u32 = 1024,
    port: u16 = 25590,
    /// Areas force loaded at once: more keeps more of the server's generation threads busy.
    flight: u32 = 6,
    heap: []const u8 = "5G",
    /// Areas a server generates before it is stopped and a fresh one started.
    restart: u32 = 48,
    /// The world version of the server's release, 4440 for 1.21.8: chunks of any other are refused.
    data_version: i32 = 4440,
};

const usage =
    \\Usage: world-generate --server SERVER.jar --output DIRECTORY [options]
    \\
    \\  --seed N          Level seed (default 20261202).
    \\  --side CHUNKS     Chunks a side, a multiple of 16 (default 1024).
    \\  --port PORT       Server port, RCON on the next (default 25590).
    \\  --flight AREAS    16 x 16 chunk areas loaded at once (default 6).
    \\  --heap SIZE       Java heap, as -Xmx takes it (default 5G).
    \\  --restart AREAS   Areas a server generates before a fresh one goes on (default 48).
    \\  --data-version N  World version of the server's release (default 4440, 1.21.8).
    \\
    \\The world is DIRECTORY/world. Running again with the same seed and side goes on.
    \\
;

const Rcon = struct {
    stream: std.Io.net.Stream,
    sequence: i32 = 0,

    fn command(self: *Rcon, io: std.Io, kind: i32, text: []const u8) !void {
        self.sequence += 1;
        var send: [4096]u8 = undefined;
        if (text.len > send.len - 14) return error.CommandTooLong;
        std.mem.writeInt(i32, send[0..4], @intCast(text.len + 10), .little);
        std.mem.writeInt(i32, send[4..8], self.sequence, .little);
        std.mem.writeInt(i32, send[8..12], kind, .little);
        @memcpy(send[12..][0..text.len], text);
        @memset(send[12 + text.len ..][0..2], 0);
        var writer = self.stream.writer(io, &.{});
        try writer.interface.writeAll(send[0 .. text.len + 14]);
        var receive: [4096]u8 = undefined;
        var reader = self.stream.reader(io, &receive);
        const size = try reader.interface.takeInt(i32, .little);
        if (size < 10 or size > 1024 * 1024) return error.InvalidRconResponse;
        if (try reader.interface.takeInt(i32, .little) != self.sequence) return error.RconRequestFailed;
        _ = try reader.interface.discardAll(@intCast(size - 4));
    }

    fn run(self: *Rcon, io: std.Io, comptime format: []const u8, args: anytype) !void {
        var buffer: [256]u8 = undefined;
        try self.command(io, 2, try std.fmt.bufPrint(&buffer, format, args));
    }
};

/// An area in flight: which of its chunks are known saved full.
const Area = struct {
    index: usize,
    /// Checks it has had while in flight: past `checks_max` something is wrong with it.
    checks: u32 = 0,
    ready: std.StaticBitSet(area_side * area_side) = .empty,
};

const Square = struct {
    side: u32,

    fn count(self: Square) usize {
        const areas = self.side / area_side;
        return areas * areas;
    }

    /// Its lowest chunk, areas in rows from the north west.
    fn origin(self: Square, index: usize) [2]i32 {
        const areas = self.side / area_side;
        const half: i32 = @intCast(self.side / 2);
        return .{ @as(i32, @intCast(index % areas)) * area_side - half, @as(i32, @intCast(index / areas)) * area_side - half };
    }
};

/// Reads the chunks of an area not yet known full, marking those that are. Whether all are.
fn check(reader: *anvil.Reader, square: Square, area: *Area) !bool {
    const origin = square.origin(area.index);
    for (0..area_side * area_side) |at| {
        if (area.ready.isSet(at)) continue;
        const x = origin[0] + @as(i32, @intCast(at % area_side));
        const z = origin[1] + @as(i32, @intCast(at / area_side));
        _ = reader.load(x, z) catch |err| switch (err) {
            // Saving goes on while it is read: a region read as it grows is not ready yet.
            error.FileNotFound, error.ChunkNotGenerated, error.TruncatedRegion, error.InvalidRegionLength => continue,
            else => return err,
        };
        area.ready.set(at);
    }
    return area.ready.count() == area_side * area_side;
}

fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(allocator);
    var options: Options = .{};
    var at: usize = 1;
    while (at < args.len) : (at += 2) {
        const flag = args[at];
        if (std.mem.eql(u8, flag, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        if (at + 1 == args.len) return error.MissingArgument;
        const value = args[at + 1];
        if (std.mem.eql(u8, flag, "--server")) {
            options.server = value;
        } else if (std.mem.eql(u8, flag, "--output")) {
            options.output = value;
        } else if (std.mem.eql(u8, flag, "--seed")) {
            options.seed = try std.fmt.parseInt(i64, value, 10);
        } else if (std.mem.eql(u8, flag, "--side")) {
            options.side = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, flag, "--port")) {
            options.port = try std.fmt.parseInt(u16, value, 10);
        } else if (std.mem.eql(u8, flag, "--flight")) {
            options.flight = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, flag, "--heap")) {
            options.heap = value;
        } else if (std.mem.eql(u8, flag, "--restart")) {
            options.restart = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, flag, "--data-version")) {
            options.data_version = try std.fmt.parseInt(i32, value, 10);
        } else {
            std.debug.print("{s}", .{usage});
            return error.UnknownArgument;
        }
    }
    const server = try std.fs.path.resolve(allocator, &.{options.server orelse {
        std.debug.print("{s}", .{usage});
        return error.MissingServer;
    }});
    const output = try std.fs.path.resolve(allocator, &.{options.output orelse {
        std.debug.print("{s}", .{usage});
        return error.MissingOutput;
    }});
    if (options.side == 0 or options.side % area_side != 0 or options.side > 1 << 16) return error.InvalidSide;
    if (options.flight == 0 or options.flight > flight_max) return error.InvalidFlight;
    if (options.restart == 0) return error.InvalidRestart;
    if (options.port < 1024 or options.port == 65535) return error.InvalidPort;
    const square: Square = .{ .side = options.side };

    try std.Io.Dir.cwd().createDirPath(io, output);
    // The same world is only ever gone on with: another seed or side starts in another directory.
    const identity_path = try std.fs.path.join(allocator, &.{ output, "identity.json" });
    const identity = try std.json.Stringify.valueAlloc(allocator, .{ .seed = options.seed, .side = options.side, .data_version = options.data_version }, .{});
    if (try readFile(allocator, io, identity_path)) |previous| if (!std.mem.eql(u8, previous, identity)) return error.GeneratorIdentityChanged;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = identity_path, .data = identity });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ output, "eula.txt" }), .data = "eula=true\n" });
    const properties = try std.fmt.allocPrint(allocator,
        \\server-ip=127.0.0.1
        \\server-port={d}
        \\online-mode=false
        \\enable-rcon=true
        \\rcon.port={d}
        \\rcon.password={s}
        \\level-seed={d}
        \\level-name=world
        \\view-distance=2
        \\simulation-distance=2
        \\spawn-protection=0
        \\max-tick-time=-1
        \\sync-chunk-writes=false
        \\
    , .{ options.port, options.port + 1, password, options.seed });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ output, "server.properties" }), .data = properties });

    const log = try std.Io.Dir.cwd().createFile(io, try std.fs.path.join(allocator, &.{ output, "server.log" }), .{});
    defer log.close(io);
    const heap = try std.fmt.allocPrint(allocator, "-Xmx{s}", .{options.heap});
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", options.port + 1);
    const world = try std.fs.path.join(allocator, &.{ output, "world" });
    var reader = try anvil.Reader.init(allocator, io, world, options.data_version);
    defer reader.deinit();

    const total = square.count();
    var flight: [flight_max]?Area = @splat(null);
    var next: usize = 0;
    var done: usize = 0;
    var resumed: usize = 0;
    const started = std.Io.Clock.awake.now(io);
    while (done < total) {
        // A server that has generated for long falls behind and runs out of heap (1.21.8 did at
        // 182 areas with 5 GB): each one generates `restart` areas and stops, and a fresh one goes
        // on. What was in flight is force loaded again.
        var child = try std.process.spawn(io, .{ .argv = &.{ "java", "-Xms1G", heap, "-jar", server, "nogui" }, .cwd = .{ .path = output }, .environ_map = init.environ_map, .stdin = .pipe, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
        errdefer if (child.id != null) child.kill(io);
        var rcon: Rcon = for (0..1440) |_| {
            const stream = address.connect(io, .{ .mode = .stream }) catch {
                try std.Io.sleep(io, .fromMilliseconds(250), .awake);
                continue;
            };
            break .{ .stream = stream };
        } else return error.ServerStartupTimeout;
        defer rcon.stream.close(io);
        try rcon.command(io, 3, password);
        try rcon.command(io, 2, "forceload remove all");
        inline for (.{ "randomTickSpeed 0", "doMobSpawning false", "doFireTick false", "doWeatherCycle false", "doDaylightCycle false", "doPatrolSpawning false", "doTraderSpawning false", "doInsomnia false", "doWardenSpawning false", "mobGriefing false", "spawnChunkRadius 0" }) |rule| {
            try rcon.run(io, "gamerule {s}", .{rule});
        }
        for (flight[0..options.flight]) |*slot| if (slot.*) |*area| {
            area.checks = 0;
            const origin = square.origin(area.index);
            try rcon.run(io, "forceload add {d} {d} {d} {d}", .{ origin[0] * 16, origin[1] * 16, (origin[0] + area_side - 1) * 16, (origin[1] + area_side - 1) * 16 });
        };
        var finished: usize = 0;
        while (done < total and finished < options.restart) {
            // Start areas until as many are in flight as asked, passing those a run before finished.
            for (flight[0..options.flight]) |*slot| {
                if (slot.* != null) continue;
                while (next < total) {
                    var area: Area = .{ .index = next };
                    next += 1;
                    if (try check(&reader, square, &area)) {
                        done += 1;
                        resumed += 1;
                        continue;
                    }
                    const origin = square.origin(area.index);
                    try rcon.run(io, "forceload add {d} {d} {d} {d}", .{ origin[0] * 16, origin[1] * 16, (origin[0] + area_side - 1) * 16, (origin[1] + area_side - 1) * 16 });
                    slot.* = area;
                    break;
                }
            }
            try std.Io.sleep(io, .fromSeconds(3), .awake);
            try rcon.command(io, 2, "save-all flush");
            for (flight[0..options.flight]) |*slot| {
                const area = if (slot.*) |*value| value else continue;
                area.checks += 1;
                if (!try check(&reader, square, area)) {
                    if (area.checks == checks_max) {
                        const origin = square.origin(area.index);
                        std.debug.print("area at chunk {d},{d} not generated after {d} checks: {d} of 256 chunks\n", .{ origin[0], origin[1], checks_max, area.ready.count() });
                        return error.AreaTimeout;
                    }
                    continue;
                }
                const origin = square.origin(area.index);
                try rcon.run(io, "forceload remove {d} {d} {d} {d}", .{ origin[0] * 16, origin[1] * 16, (origin[0] + area_side - 1) * 16, (origin[1] + area_side - 1) * 16 });
                slot.* = null;
                done += 1;
                finished += 1;
            }
            const seconds = @as(f64, @floatFromInt(started.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds())) / std.time.ns_per_s;
            const generated: f64 = @floatFromInt((done - resumed) * area_side * area_side);
            const rate = generated / @max(seconds, 1);
            const left: f64 = @floatFromInt((total - done) * area_side * area_side);
            std.debug.print("areas {d}/{d} chunks_per_second={d:.1} eta_minutes={d:.0}\n", .{ done, total, rate, if (rate > 0) left / rate / 60 else 0 });
        }
        try rcon.command(io, 2, "forceload remove all");
        try rcon.command(io, 2, "save-all flush");
        // Stdin, as the stop's answer may be lost when the RCON listener closes.
        try child.stdin.?.writeStreamingAll(io, "stop\n");
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) return error.ServerShutdownFailed;
    }
    std.debug.print("generated {d} x {d} chunks into {s}\n", .{ options.side, options.side, world });
}
