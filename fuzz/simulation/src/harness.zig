//! The fuzz harness: everything that is not about content. A seed's straight run under the
//! explorers' events, every tick's digest, rows and ground kept, then as the mode says its replay
//! from the first tick, or a crash after chosen ticks: what the run left on disk opened again,
//! its rows held to those the tick committed, and two fresh starts from them held to each other.

const std = @import("std");
const assert = std.debug.assert;
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const sessions = @import("sessions");
const protocols = @import("protocols");
const entities = @import("entities");
const chunks_module = @import("chunks");
const Chunks = chunks_module.Chunks;
const Players = @import("players").players.Players;
const server_module = @import("server.zig");
const Server = server_module.Server;
const Simulation = server_module.Simulation;
const tape_module = @import("tape.zig");
const Tape = tape_module.Tape;
const explorer = @import("explorer.zig");
const Explorer = explorer.Explorer;
const Player = explorer.Player;
const World = explorer.World;

pub const Mode = tape_module.Mode;

pub const Options = struct {
    /// Seeds, first to last.
    seeds: [2]u64 = .{ 1, 4 },
    mode: Mode = .replay,
    /// Ticks of events after the warm ticks.
    ticks: usize = 1000,
};

/// Where a seed's events come from: its own generator, or bytes a coverage guided fuzzer chose,
/// zero once they run out.
pub const Bytes = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn random(self: *Bytes) std.Random {
        return .init(self, fill);
    }

    fn fill(self: *Bytes, output: []u8) void {
        for (output) |*byte| {
            byte.* = if (self.at < self.bytes.len) self.bytes[self.at] else 0;
            self.at += 1;
        }
    }
};

/// Each seed's runs, the explorers' events in every one of them. Whether every run agreed with
/// the one it follows.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: Options, explorers: []const Explorer, writer: *std.Io.Writer) !bool {
    // A replay that agrees proves little of a still path, the simulation checked against itself
    // as it runs does.
    if (!entities.verify) {
        try writer.writeAll("the fuzzer checks every still path against its full tick: build with -Dverify or in Debug\n");
        return error.SimulationUnchecked;
    }
    var agreed = true;
    var seed = options.seeds[0];
    while (seed <= options.seeds[1]) : (seed += 1) {
        var generator: std.Random.DefaultPrng = .init(seed);
        if (!try fuzzSeed(allocator, io, options, explorers, seed, generator.random(), writer)) agreed = false;
    }
    return agreed;
}

/// One run of bytes a coverage guided fuzzer chose, short, crashing after every tick.
pub fn runBytes(allocator: std.mem.Allocator, io: std.Io, bytes: []const u8, explorers: []const Explorer, writer: *std.Io.Writer) !bool {
    var source: Bytes = .{ .bytes = bytes };
    return fuzzSeed(allocator, io, .{ .mode = .sweep, .ticks = 20 }, explorers, 0, source.random(), writer);
}

/// The scene: one player at home in terrain streamed around it on a thread of its own, a second
/// coming and going.
fn setup(mode: Mode) struct { setup: server_module.Setup, warm: usize } {
    var scene: server_module.Setup = .{ .stream = true, .audit = true, .uring = true };
    return switch (mode) {
        .replay => .{ .setup = blk: {
            scene.view_distance = 20;
            scene.simulation_distance = 7;
            break :blk scene;
        }, .warm = 800 },
        .crash, .sweep => .{ .setup = blk: {
            scene.view_distance = 8;
            scene.simulation_distance = 7;
            break :blk scene;
        }, .warm = 60 },
    };
}

/// Where a fuzz run keeps its world, made empty.
fn fuzzWorld(allocator: std.mem.Allocator, io: std.Io, seed: u64, which: []const u8) ![]u8 {
    const directory = try std.fmt.allocPrint(allocator, ".zig-cache/fuzz/{d}-{d}-{s}", .{ std.os.linux.getpid(), seed, which });
    defer allocator.free(directory);
    std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    try std.Io.Dir.cwd().createDirPath(io, directory);
    return std.fmt.allocPrint(allocator, "{s}/world", .{directory});
}

/// Where the straight run leaves what a crash after a tick would, made empty or as it was kept.
fn crashWorld(allocator: std.mem.Allocator, io: std.Io, seed: u64, tick: u64, which: enum { fresh, kept }) ![]u8 {
    var buffer: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "crash-{d}", .{tick});
    if (which == .fresh) return fuzzWorld(allocator, io, seed, name);
    return std.fmt.allocPrint(allocator, ".zig-cache/fuzz/{d}-{d}-{s}/world", .{ std.os.linux.getpid(), seed, name });
}

fn removeWorld(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, std.fs.path.dirname(path).?) catch {};
}

/// The explorers and their players across a run's ticks.
const Events = struct {
    explorers: []const Explorer,
    source: std.Random,
    players: [2]Player,
    /// Each player's connection generation, the last one given.
    generations: [2]u32 = .{ 1, 0 },
    sequence: i32 = 0,
    begun: bool = false,

    /// A fresh world has the host placed in it, a restarted one has it come back as a client does.
    fn init(explorers: []const Explorer, source: std.Random, start: Server.Start) Events {
        return .{ .explorers = explorers, .source = source, .players = .{
            .{ .handle = .{ .index = 0, .generation = 1 }, .present = start == .fresh },
            .{ .handle = .{ .index = 1, .generation = 0 }, .present = false },
        } };
    }
};

const names: [2][16]u8 = .{ .{'p'} ++ @as([15]u8, @splat(0)), .{'q'} ++ @as([15]u8, @splat(0)) };

/// A player comes or goes through the sessions, as a connection does.
fn presence(server: *Server, events: *Events, tape: *Tape, tick: u64, index: usize, change: explorer.Presence) !void {
    const player = &events.players[index];
    if (change == .join) {
        events.generations[index] += 1;
        player.* = .{ .handle = .{ .index = @intCast(index), .generation = events.generations[index] }, .present = true };
    } else player.present = false;
    const what: [2][2][]const u8 = .{ .{ "join", "leave" }, .{ "guest_join", "guest_leave" } };
    try tape.note(tick, "harness", what[index][@backingInt(change)]);
    if (server_module.replaying != null) return;
    // No connection comes in: its slot is taken here, as accepting it would.
    if (change == .join) server.service.occupied[index].store(true, .release);
    const event: sessions.Event = switch (change) {
        .join => .{ .joined = .{ .handle = player.handle, .protocol = protocols.implementations[0].protocol_number, .uuid = index + 1, .name = names[index], .name_len = 1 } },
        .leave => .{ .left = player.handle },
    };
    if (!server.service.push(event)) return error.FuzzInputFull;
}

/// The events before a tick and the tick itself, as the straight run and the runs that follow it
/// meet them: live, the tick's input comes from the players' packets and is recorded. Replayed,
/// it comes from the record, and the players' comings and goings are in it.
fn fuzzTick(server: *Server, events: *Events, tape: *Tape, warm: usize, index: usize, counters: *[3]u64) !void {
    const simulation = server.simulation;
    const tick: u64 = index + 1;
    var lists: [2][]const []const u8 = .{ &.{}, &.{} };
    if (index >= warm) {
        // After a restart the host comes back first.
        if (!events.players[0].present) try presence(server, events, tape, tick, 0, .join);
        // A client confirms the teleport it was sent, and is where it was sent.
        const records = simulation.get(Players).records;
        for (&events.players, records[0..2]) |*player, record| {
            if (!player.present or record.stage != .awaiting_teleport) continue;
            try player.acceptTeleport(record.teleport_id);
            player.position = .{ record.position.x, record.position.y, record.position.z };
        }
        var world: World = .{ .simulation = simulation, .source = events.source, .tape = tape, .tick = tick, .world = try simulation.get(Players).spawnWorld(), .players = &events.players, .sequence = events.sequence };
        for (events.explorers) |each| {
            world.explorer = each.name;
            if (!events.begun) try each.begin(each.context, &world);
            try each.step(each.context, &world);
        }
        events.begun = true;
        events.sequence = world.sequence;
        // The last guest's slot is held until every observer forgot it.
        if (world.presence == .join and server.service.occupied[1].load(.acquire)) world.presence = null;
        if (world.presence) |change| try presence(server, events, tape, tick, 1, change);
        for (&events.players, &lists) |*player, *list| if (player.present) {
            list.* = try player.finish();
        };
    } else lists[0] = &server.payloads[index % 2][0];
    var handles: [2]sessions.Handle = undefined;
    var count: usize = 0;
    for (&events.players, lists) |player, list| {
        if (!player.present) continue;
        handles[count] = player.handle;
        count += 1;
        server.service.credit[player.handle.index].store(@as(u64, player.handle.generation) << 32 | sessions.Service.active, .release);
        if (server_module.replaying != null or list.len == 0) continue;
        server.service.releases[player.handle.index].store(0, .release);
        if (!server.service.push(.{ .input = .{ .handle = player.handle, .protocol = protocols.implementations[0].protocol_number, .packets = .{ .packets = list } } })) return error.FuzzInputFull;
    }
    try server_module.tickOnce(simulation, server.service, handles[0..count], .one_moving, &counters[0], &counters[1], &counters[2]);
}

/// What is under way as a tick ends, as the substrates count it.
const Pending = struct {
    players: usize = 0,
    scheduled: usize = 0,
    block_events: usize = 0,
    moving: usize = 0,
    processing: usize = 0,

    fn of(simulation: *Simulation) Pending {
        var pending: Pending = .{
            .scheduled = simulation.get(vanilla.Ticks).queue.used,
            .block_events = simulation.get(vanilla.WorldBlocks).events.waiting.len,
        };
        for (simulation.get(Players).records) |player| {
            if (player.inWorld()) pending.players += 1;
        }
        const containers = simulation.get(vanilla.Containers);
        for (0..containers.active.len) |index| {
            if (!containers.active.at(index).gone) pending.processing += 1;
        }
        const all = simulation.get(entities.Entities);
        for (0..all.directory.high()) |slot| {
            const body = all.body(@intCast(slot)) orelse continue;
            if (body.velocity[0] != 0 or body.velocity[1] != 0 or body.velocity[2] != 0) pending.moving += 1;
        }
        return pending;
    }
};

/// Why a crash after this tick is hard: something is under way across it, or just came or went.
fn hardReason(simulation: *Simulation, seen: *Pending) ?tape_module.Why {
    const now = Pending.of(simulation);
    defer seen.* = now;
    if (now.players != seen.players) return .players;
    if (simulation.inputs.next_count > 0) return .removed;
    const domains = &simulation.get(vanilla.WorldBlocks).deps.domains.simulation;
    if (domains.started(.readable).len + domains.stopped(.readable).len > 0) return .columns;
    if (now.processing > 0) return .processing;
    if (now.block_events > 0) return .block_events;
    if (now.scheduled > 0) return .scheduled;
    if (now.moving > 0) return .moving;
    return null;
}

/// A seed's straight run: every tick recorded, its digest and the rows each table committed kept,
/// and the ticks a crash is tried after chosen: the first and last, a few at random, the sweep's
/// every one, and some of those with something under way, what a crash then would leave copied.
fn fuzzStraight(allocator: std.mem.Allocator, io: std.Io, options: Options, explorers: []const Explorer, tape: *Tape, source: std.Random) !void {
    const scene = setup(options.mode);
    const path = try fuzzWorld(allocator, io, tape.seed, "straight");
    defer allocator.free(path);
    defer removeWorld(io, path);
    var server: Server = undefined;
    try server.open(allocator, io, scene.setup, 1, .one_moving, path, .fresh, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer {
        open = false;
        server.crash();
    }
    server_module.recording = tape;
    defer server_module.recording = null;
    const total = scene.warm + options.ticks;
    // Drawn apart from the events, so those are the same whichever ticks crash.
    var planner: std.Random.DefaultPrng = .init(tape.seed ^ 0x5eed_7e57_a11);
    const r = planner.random();
    var planned: [3]u64 = undefined;
    for (&planned) |*tick| tick.* = 1 + r.uintLessThan(u64, total);
    var taken: [@typeInfo(tape_module.Why).@"enum".field_names.len]usize = @splat(0);
    var events: Events = .init(explorers, source, .fresh);
    var counters: [3]u64 = @splat(0);
    var seen: Pending = .{};
    for (0..total) |index| {
        const tick: u64 = index + 1;
        fuzzTick(&server, &events, tape, scene.warm, index, &counters) catch |err| {
            std.debug.print("fuzz seed={d} tick={d} in the straight run: {t}\n", .{ tape.seed, tick, err });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            return err;
        };
        try tape.record(server.simulation);
        if (options.mode == .replay) continue;
        try tape.keepRows(server.keeper, io, tick);
        try tape.grounds.append(allocator, try groundOf(&server));
        const hard = hardReason(server.simulation, &seen);
        const why: ?tape_module.Why = why: {
            if (options.mode == .sweep) break :why .sweep;
            if (tick == 1) break :why .first;
            if (tick == total) break :why .last;
            if (std.mem.indexOfScalar(u64, &planned, tick) != null) break :why .random;
            const reason = hard orelse break :why null;
            if (taken[@backingInt(reason)] < 2 and r.float(f64) < 0.2) break :why reason;
            break :why null;
        };
        if (why) |reason| {
            taken[@backingInt(reason)] += 1;
            try tape.crashAfter(tick, reason);
            const image = try crashWorld(allocator, io, tape.seed, tick, .fresh);
            defer allocator.free(image);
            try crashImage(&server, path, image);
        }
    }
    if (options.mode != .replay) try tape.keepTables(server.keeper, &server.store);
}

/// Replays a straight run's first `ticks` ticks in a fresh server at `path`, each held to the
/// straight run's. Whether all agreed.
fn replayTo(allocator: std.mem.Allocator, io: std.Io, options: Options, explorers: []const Explorer, straight: *Tape, source: std.Random, path: []const u8, label: []const u8, writer: *std.Io.Writer) !bool {
    const scene = setup(options.mode);
    var server: Server = undefined;
    try server.open(allocator, io, scene.setup, 1, .one_moving, path, .fresh, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer {
        open = false;
        server.crash();
    }
    server_module.replaying = straight;
    defer server_module.replaying = null;
    straight.replayed = 0;
    // The events again, as the explorers' own changes to the world are made again.
    var events: Events = .init(explorers, source, .fresh);
    var counters: [3]u64 = @splat(0);
    var ignored: Tape = .{ .allocator = allocator, .seed = straight.seed };
    defer ignored.deinit();
    for (0..straight.inputs.items.len) |index| {
        fuzzTick(&server, &events, &ignored, scene.warm, index, &counters) catch |err| {
            try writer.print("fuzz seed={d} tick={d} in {s}: {t}\n", .{ straight.seed, index + 1, label, err });
            return err;
        };
        if (!try straight.agrees(server.simulation, index + 1, label, writer)) return false;
    }
    return true;
}

/// Ticks each fresh start after a crash runs on.
const after_crash_ticks = 40;

/// One crash: what the straight run left on disk after its tick, durable there, with the process
/// state thrown away. The rows the store recovers are held to those the straight run committed at
/// the tick, then two fresh starts from them, one with events of its own recorded and one replaying
/// it, to each other tick by tick. Whether all agreed.
fn fuzzCrash(allocator: std.mem.Allocator, io: std.Io, options: Options, explorers: []const Explorer, straight: *Tape, crash: tape_module.Crash, writer: *std.Io.Writer) !bool {
    const scene = setup(options.mode);
    const path = try crashWorld(allocator, io, straight.seed, crash.tick, .kept);
    defer allocator.free(path);
    if (!try recovered(allocator, io, scene.setup, straight, crash, path, writer)) return false;
    const copy = try fuzzWorld(allocator, io, straight.seed, "copy");
    defer allocator.free(copy);
    defer removeWorld(io, copy);
    try copyWorld(io, path, copy);
    const after_seed = straight.seed ^ (crash.tick *% 0x9e37_79b9_7f4a_7c15);
    var after: Tape = .{ .allocator = allocator, .seed = after_seed };
    defer after.deinit();
    var label_buffer: [128]u8 = undefined;
    {
        var server: Server = undefined;
        try server.open(allocator, io, scene.setup, 1, .one_moving, path, .restart, true);
        var open = true;
        defer if (open) server.close();
        // A run that failed is thrown away as a crash would: closing it would commit what failed.
        errdefer {
            open = false;
            server.crash();
        }
        // Before its first tick, the ground is what the store recovered.
        const ground = try groundOf(&server);
        if (!try straight.groundAgrees(&ground, crash, writer)) return false;
        server_module.recording = &after;
        defer server_module.recording = null;
        var generator: std.Random.DefaultPrng = .init(after_seed);
        var events: Events = .init(explorers, generator.random(), .restart);
        var counters: [3]u64 = @splat(0);
        for (0..after_crash_ticks) |index| {
            fuzzTick(&server, &events, &after, 0, index, &counters) catch |err| {
                try writer.print("fuzz seed={d} tick={d} after a crash after tick {d} ({t}): {t}\n", .{ straight.seed, index + 1, crash.tick, crash.why, err });
                return err;
            };
            try after.record(server.simulation);
        }
    }
    const second = try std.fmt.bufPrint(&label_buffer, "the second fresh start after a crash after tick {d} ({t})", .{ crash.tick, crash.why });
    var server: Server = undefined;
    try server.open(allocator, io, scene.setup, 1, .one_moving, copy, .restart, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer {
        open = false;
        server.crash();
    }
    server_module.replaying = &after;
    defer server_module.replaying = null;
    var generator: std.Random.DefaultPrng = .init(after_seed);
    var events: Events = .init(explorers, generator.random(), .restart);
    var counters: [3]u64 = @splat(0);
    var ignored: Tape = .{ .allocator = allocator, .seed = after_seed };
    defer ignored.deinit();
    for (0..after_crash_ticks) |index| {
        fuzzTick(&server, &events, &ignored, 0, index, &counters) catch |err| {
            try writer.print("fuzz seed={d} tick={d} in {s}: {t}\n", .{ straight.seed, index + 1, second, err });
            return err;
        };
        if (!try after.agrees(server.simulation, index + 1, second, writer)) return false;
    }
    return true;
}

/// Opens the store a crash left, which brings back what its log holds, and holds every table's
/// rows to those the straight run committed at the crash's tick. Whether they agreed.
fn recovered(allocator: std.mem.Allocator, io: std.Io, scene: server_module.Setup, straight: *Tape, crash: tape_module.Crash, path: []const u8, writer: *std.Io.Writer) !bool {
    var store = try lightning_rod.storage.Store.init(allocator, io, .{ .path = path, .io_mode = if (scene.uring) .uring else .standard });
    defer store.deinit();
    const keeper = try lightning_rod.records.Keeper.open(allocator, io, &store, .{});
    defer keeper.close();
    if (store.lastTick() != crash.tick) {
        try writer.print("fuzz seed={d}: a crash after tick {d} ({t}) recovered tick {d}\n", .{ straight.seed, crash.tick, crash.why, store.lastTick() });
        return false;
    }
    return straight.rowsAgree(&store, keeper.resources, crash, writer);
}

/// A section's blocks one by one: how they are packed, and whether its biomes are there yet,
/// go by terrain's timing.
fn blocksHash(bytes: []const u8) !u64 {
    const section = try chunks_module.encoding.Packed.init(bytes);
    var states: [4096]u16 = undefined;
    for (&states, 0..) |*state, index| state.* = section.get(@intCast(index));
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&states));
}

/// The fuzz ground as the chunk store holds it, after a tick's commit or before the first tick.
fn groundOf(server: *Server) !tape_module.Ground {
    const store = &server.simulation.get(Chunks).cache.backend.store;
    const world = try server.simulation.get(Players).spawnWorld();
    const sections = tape_module.ground_sections;
    const half = tape_module.ground_columns / 2;
    var ground: tape_module.Ground = undefined;
    var keys: [sections][16]u8 = undefined;
    var buffers: [sections][chunks_module.encoding.maximum_decoded_bytes]u8 = undefined;
    var requests: [sections]lightning_rod.records.Get = undefined;
    var lengths: [sections]?usize = undefined;
    var at: usize = 0;
    var x: i32 = -half;
    while (x <= half) : (x += 1) {
        var z: i32 = -half;
        while (z <= half) : (z += 1) {
            for (&keys, &buffers, &requests, 0..) |*key, *buffer, *request, section| {
                key.* = chunks_module.encodeKey(.{ .world = world, .x = x, .y = 3 + @as(i32, @intCast(section)), .z = z });
                request.* = .{ .key = key, .destination = buffer };
            }
            try store.decodeBatch(&requests, &lengths);
            for (lengths, &buffers) |length, *buffer| {
                ground[at] = if (length) |bytes| try blocksHash(buffer[0..bytes]) else null;
                at += 1;
            }
        }
    }
    assert(at == ground.len);
    return ground;
}

/// What a crash right after the last tick would leave of a running server's world, copied to
/// `to` from inside its keeper's turn, so no write of the keeper lands part way through: the log
/// through the last commit, durable, and whatever the keeper wrote after it. A page commit or
/// its checkpoint under way is let finish first, since the keeper drives it.
fn crashImage(server: *Server, from: []const u8, to: []const u8) !void {
    try server.store.waitDurable(server.store.lastCommit());
    const Copy = struct {
        server: *Server,
        from: []const u8,
        to: []const u8,
        result: anyerror!void = {},

        fn run(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.server.keeper.settling != null or self.server.store.maintenanceStatus().pending) {
                self.result = error.Busy;
                return;
            }
            self.result = copyWorld(self.server.io, self.from, self.to);
        }
    };
    while (true) {
        var copy: Copy = .{ .server = server, .from = from, .to = to };
        var request: lightning_rod.records.Keeper.Call = .{ .context = &copy, .run = Copy.run };
        server.keeper.call(&request);
        copy.result catch |err| switch (err) {
            error.Busy => {
                try server.io.sleep(.fromMilliseconds(1), .awake);
                continue;
            },
            else => return err,
        };
        return;
    }
}

/// Copies a world's files as a second machine would get them.
fn copyWorld(io: std.Io, from_path: []const u8, to_path: []const u8) !void {
    var from = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(from_path).?, .{ .iterate = true });
    defer from.close(io);
    var to = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(to_path).?, .{});
    defer to.close(io);
    var iterator = from.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) return error.UnexpectedWorldEntry;
        // Terrain's cache is derived and a crash may lose it.
        if (std.mem.endsWith(u8, entry.name, ".cache")) continue;
        try from.copyFile(entry.name, to, entry.name, io, .{});
    }
}

/// Each seed's straight run, then its replay, or a trial for each crash it chose. Whether every
/// trial agreed with its straight run.
fn fuzzSeed(allocator: std.mem.Allocator, io: std.Io, options: Options, explorers: []const Explorer, seed: u64, source: std.Random, writer: *std.Io.Writer) !bool {
    var straight: Tape = .{ .allocator = allocator, .seed = seed };
    defer straight.deinit();
    const started = std.Io.Clock.now(.awake, io).nanoseconds;
    var recorded: std.ArrayList(u8) = .empty;
    defer recorded.deinit(allocator);
    var tee: Tee = .{ .source = source, .kept = &recorded, .allocator = allocator };
    try fuzzStraight(allocator, io, options, explorers, &straight, tee.random());
    if (tee.failed) return error.OutOfMemory;
    var agreed = true;
    var trials: usize = 0;
    switch (options.mode) {
        .replay => {
            trials += 1;
            const path = try fuzzWorld(allocator, io, seed, "replay");
            defer allocator.free(path);
            defer removeWorld(io, path);
            var again: Bytes = .{ .bytes = recorded.items };
            agreed = try replayTo(allocator, io, options, explorers, &straight, again.random(), path, "the replay", writer);
        },
        .crash, .sweep => for (straight.crashes.items) |crash| {
            trials += 1;
            if (!try fuzzCrash(allocator, io, options, explorers, &straight, crash, writer)) {
                agreed = false;
                break;
            }
            try writer.flush();
        },
    }
    for (straight.crashes.items) |crash| {
        const image = try crashWorld(allocator, io, seed, crash.tick, .kept);
        defer allocator.free(image);
        removeWorld(io, image);
    }
    const seconds = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - started)) / std.time.ns_per_s;
    try writer.print("fuzz seed={d} mode={t}: {d} ticks, {d} trials, {s} on {d} parts, {d:.1} s, crashes after", .{ seed, options.mode, straight.inputs.items.len, trials, if (agreed) "every one agrees" else "PARTED", straight.count, seconds });
    for (straight.crashes.items[0..if (options.mode == .replay) 0 else trials]) |crash| try writer.print(" {d}({t})", .{ crash.tick, crash.why });
    try writer.writeAll("\n");
    try writer.flush();
    return agreed;
}

/// The straight run's source, every byte it gave kept, for the replay to meet the same events
/// whatever the source was.
const Tee = struct {
    source: std.Random,
    kept: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    failed: bool = false,

    fn random(self: *Tee) std.Random {
        return .init(self, fill);
    }

    fn fill(self: *Tee, output: []u8) void {
        self.source.bytes(output);
        self.kept.appendSlice(self.allocator, output) catch {
            self.failed = true;
        };
    }
};
