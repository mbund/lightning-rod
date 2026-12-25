//! The fuzz harness: everything that is not about content. A seed's straight run under the
//! explorers' events, every tick's digest and rows kept, then as the mode says its replay from the
//! first tick, or a crash after chosen ticks: the disk the run left opened again, its rows held to
//! those the tick committed, and two fresh starts from them held to each other. Or power cut at
//! chosen I/O operations and after chosen ticks: each disk the cut left opened again and held to a
//! whole commit, at least the last synced one, and as it stops. Every run is one thread on a
//! simulated disk.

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
const Swarm = @import("swarm.zig").Swarm;
const LightWork = @import("light_work.zig").LightWork;
const prepared = @import("prepared.zig");
const tape_module = @import("tape.zig");
const Tape = tape_module.Tape;
const explorer = @import("explorer.zig");
const Explorer = explorer.Explorer;
const Player = explorer.Player;
const Terrain = @import("terrain").terrain.Terrain;
const Streaming = @import("terrain").streaming.Streaming;
const light_tile = @import("terrain").lighting.tile;
const Key = @import("terrain").memory_light.Key;
const MemoryLight = @import("terrain").memory_light.MemoryLight;
/// Frames asked of memory at once.
const requests_max = @import("terrain").lighting.Lighting.delivery_batch_max;
const World = explorer.World;

pub const Mode = tape_module.Mode;

pub const Options = struct {
    /// Seeds, first to last.
    seeds: [2]u64 = .{ 1, 4 },
    mode: Mode = .replay,
    /// Ticks of events after the warm ticks.
    ticks: usize = 1000,
};

/// Where a seed's events come from: its own generator, or bytes a coverage guided fuzzer chose.
/// Once they run out, the generator given, or zeros.
pub const Bytes = struct {
    bytes: []const u8,
    /// Bytes drawn so far, past the end included.
    at: usize = 0,
    /// What comes after the bytes: zeros alone would never end a draw that rejects them, as
    /// `uintLessThan` does.
    rest: ?std.Random.DefaultPrng = null,

    pub fn random(self: *Bytes) std.Random {
        return .init(self, fill);
    }

    fn fill(self: *Bytes, output: []u8) void {
        const left = self.bytes[@min(self.at, self.bytes.len)..];
        const taken = @min(left.len, output.len);
        @memcpy(output[0..taken], left[0..taken]);
        if (self.rest) |*rest| rest.fill(output[taken..]) else @memset(output[taken..], 0);
        self.at += output.len;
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
        // Drawn apart from the events, before the server opens.
        var drawing: std.Random.DefaultPrng = .init(seed ^ 0x5a43_d4a7);
        const swarm: Swarm = .draw(drawing.random(), options.ticks);
        if (!try fuzzSeed(allocator, io, options, explorers, seed, &swarm, generator.random(), writer)) agreed = false;
    }
    return agreed;
}

/// One seed's runs with a draw given, for tests that reach a bound on a fixed seed. Whether every
/// run agreed with the one it follows.
pub fn runDrawn(allocator: std.mem.Allocator, io: std.Io, options: Options, explorers: []const Explorer, seed: u64, swarm: *const Swarm, writer: *std.Io.Writer) !bool {
    var generator: std.Random.DefaultPrng = .init(seed);
    return fuzzSeed(allocator, io, options, explorers, seed, swarm, generator.random(), writer);
}

/// Ticks of events a coverage guided input runs: a short run, so the fuzzer tries many.
pub const bytes_ticks = 20;
/// The bytes a coverage guided input holds, past the 1,100 to 1,500 a run of the registry explorer
/// draws (measured 2026-12-21). A run draws past them from its seed.
pub const input_bytes = 4096;
/// The modes a coverage guided input draws from. A sweep crashes after each of its ticks, 21
/// checks, 7 to 39 s an input in ReleaseSafe against 1 to 4 s for the others: crash mode reaches
/// the same checks at chosen ticks.
const bytes_modes = [_]Mode{ .replay, .crash, .power };

/// One run of bytes a coverage guided fuzzer chose, short: its seed, mode and draw from the first
/// bytes, the events from the rest, and from the seed once they run out. Every check of the mode,
/// as a seed's run has them, a bound reached a stop. Whether every run agreed with the one it
/// follows.
pub fn runBytes(allocator: std.mem.Allocator, io: std.Io, bytes: []const u8, explorers: []const Explorer, writer: *std.Io.Writer) !bool {
    if (!entities.verify) {
        try writer.writeAll("the fuzzer checks every still path against its full tick: build with -Dverify or in Debug\n");
        return error.SimulationUnchecked;
    }
    var source: Bytes = .{ .bytes = bytes };
    const random = source.random();
    // The seed every stream drawn apart from the events comes from: the turns between ticks, the
    // ticks crashed after, the disk's own randomness, the starts after a crash.
    const seed = random.int(u64);
    source.rest = .init(seed);
    const options: Options = .{ .mode = bytes_modes[random.uintLessThan(usize, bytes_modes.len)], .ticks = bytes_ticks };
    const swarm: Swarm = .draw(random, options.ticks);
    const agreed = try fuzzSeed(allocator, io, options, explorers, seed, &swarm, random, writer);
    try writer.print("fuzz bytes: {d} drawn, {d} in the input\n", .{ source.at, bytes.len });
    try writer.flush();
    return agreed;
}

/// The scene: one player at home in terrain streamed around it, a second coming and going. How far
/// players see and columns are simulated is drawn: the fuzzer checks the simulation, which what
/// clients are sent does not change. One thread: the keeper, maintenance, terrain and its
/// generation stepped between ticks as the seed drew, the store on a simulated disk, sized as it
/// drew.
pub fn setup(disk: *SimulatedDisk, swarm: *const Swarm) server_module.Setup {
    // Room for its two players alone: a server is sized by the players it has room for.
    return .{
        .slots = 2,
        .stream = true,
        .audit = true,
        .stepped = true,
        .view_distance = swarm.view_distance,
        .simulation_distance = swarm.simulation_distance,
        .simulated = disk,
        .budgets = .{ .maximum_wal_pages = swarm.wal_pages, .checkpoint_bytes = swarm.checkpoint_bytes },
        .cache_pages = swarm.cache_pages,
        .ring_bytes = swarm.ring_bytes,
        .turns = swarm.turns,
        .entity_memory = swarm.entity_memory,
    };
}

/// Whether an error ends the run where it came: a bound the server has, past which vanilla would
/// have crashed, as `host.boundReached` has it, or a full disk or a tick's pages past the WAL's
/// budget, either of which halts the server.
fn isBound(err: anyerror) bool {
    return switch (err) {
        error.EntitiesFull, error.MemoryExhausted, error.DiskFull, error.WalFull => true,
        else => false,
    };
}

/// The bound a step reached, if it ended the run there. Any other failure is the run's.
fn boundOf(result: anyerror!void) anyerror!?anyerror {
    result catch |err| {
        if (isBound(err)) return @as(?anyerror, err);
        return err;
    };
    return null;
}

/// Ticks a straight run waits at most for its ground to tick: past them terrain stalled.
const warm_max = 4096;

/// The ticks before the explorers begin, as the straight run learns them: until every column of
/// the ground runs entities, which is all the scene needs. Kept on the tape, so the runs that
/// follow begin where it did.
fn warmUntilGround(server: *Server, tape: *Tape, index: usize) !usize {
    if (tape.warm) |warm| return warm;
    const simulation = server.simulation;
    const domains = simulation.get(vanilla.WorldBlocks).deps.domains;
    const world = try simulation.get(Players).spawnWorld();
    const half = tape_module.ground_columns / 2;
    const ground = all: {
        var x: i32 = -half;
        while (x <= half) : (x += 1) {
            var z: i32 = -half;
            while (z <= half) : (z += 1) if (!domains.ticks(.{ .world = world, .x = x, .z = z })) break :all false;
        }
        break :all true;
    };
    if (ground) {
        tape.warm = index;
        return index;
    }
    if (index == warm_max) return error.GroundNeverTicked;
    return std.math.maxInt(usize);
}

/// Where every run keeps its world, on a simulated disk of its own.
pub const world_path = "fuzz/world";
/// A keeper opened to check what a crash or cut left: it recovers and is closed, handed no rows,
/// so its ring is the smallest.
const check_keeper: lightning_rod.records.Keeper.Configuration = .{ .ring_bytes = 1024 * 1024 };

/// Real time a seed spent, for its summary: in all, and in checking its crashes or cuts.
const Clock = struct {
    io: std.Io,
    started: i96,
    checks: usize = 0,
    checking: i96 = 0,

    fn init(io: std.Io) Clock {
        return .{ .io = io, .started = std.Io.Clock.now(.awake, io).nanoseconds };
    }

    fn now(self: *const Clock) i96 {
        return std.Io.Clock.now(.awake, self.io).nanoseconds;
    }

    /// One crash or cut checked, from `since`.
    fn checked(self: *Clock, since: i96) void {
        self.checks += 1;
        self.checking += self.now() - since;
    }

    fn seconds(self: *const Clock) f64 {
        return @as(f64, @floatFromInt(self.now() - self.started)) / std.time.ns_per_s;
    }

    /// Ticks a second outside the checks.
    fn ticksPerSecond(self: *const Clock, ticks: usize) u64 {
        const ticking = @max(1, self.now() - self.started - self.checking);
        return @intCast(@divFloor(@as(i96, @intCast(ticks)) * std.time.ns_per_s, ticking));
    }

    fn microsecondsPerCheck(self: *const Clock) u64 {
        return @intCast(@divFloor(self.checking, @max(1, self.checks) * std.time.ns_per_us));
    }
};

/// The explorers and their players across a run's ticks.
const Events = struct {
    explorers: []const Explorer,
    source: std.Random,
    players: [2]Player,
    /// Each player's connection generation, the last one given.
    generations: [2]u32 = .{ 1, 0 },
    sequence: i32 = 0,
    begun: bool = false,
    /// The run a replay follows: the guest joins when it joined there. The replay's sessions take
    /// no comings and goings, so its own slots never say.
    following: ?*const Tape = null,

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
        const held = if (events.following) |followed| !followed.guestJoined(tick) else server.service.occupied[1].load(.acquire);
        if (world.presence == .join and held) world.presence = null;
        if (world.presence) |change| try presence(server, events, tape, tick, 1, change);
        for (&events.players, &lists, records[0..2]) |*player, *list, record| if (player.present) {
            const sent = try player.finish();
            // A client sends nothing before its login, which waits until its rows are here.
            if (std.meta.eql(record.handle, @as(?sessions.Handle, player.handle))) list.* = sent;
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

/// Terrain steps a gap takes at most: past them it never ran out of work, and the next gap goes on.
const terrain_steps_max = 4096;

/// What a server's threads do between ticks, in an order the seed draws: the keeper's and
/// maintenance's turns, as many as drawn, of those the seed lets take turns, and terrain's steps.
/// Terrain takes passes until one does nothing and no generation is queued, as its thread and the
/// generation workers do between ticks, but some gaps stop it at a drawn step, so a tick comes
/// between any two of them: a tile copied and solved, or light taken and read.
fn interleave(server: *Server, random: std.Random) !void {
    const steps = comptime std.enums.values(Terrain.Step);
    _ = try gap(server, random, if (random.uintLessThan(u8, 4) == 0) random.uintLessThan(usize, 2 * steps.len) else terrain_steps_max, null);
}

/// A gap whose terrain stops after `stop` steps, if it is not quiet before, what it does for light
/// counted in `work`. Whether it is quiet.
fn gap(server: *Server, random: std.Random, stop: usize, work: ?*LightWork) !bool {
    const steps = comptime std.enums.values(Terrain.Step);
    const terrain = server_module.streamed;
    assert(terrain == null or terrain == &server.terrain);
    var turns = random.uintLessThan(usize, 4);
    var quiet: usize = 0;
    var taken: usize = 0;
    while (true) {
        const stepping = terrain != null and !quietTerrain(terrain.?, quiet) and taken < stop;
        if (turns == 0 and !stepping) break;
        if (turns > 0 and (!stepping or random.uintLessThan(u8, 4) == 0)) {
            turns -= 1;
            const keeper = switch (server.turns) {
                .both => random.boolean(),
                .keeper => true,
                .maintenance => false,
            };
            if (keeper) {
                _ = server.keeper.step(1 + random.uintLessThan(usize, 16));
            } else _ = try server.store.maintain();
            continue;
        }
        const step = steps[server.terrain_next];
        const progressed = try terrain.?.step(step);
        if (work) |counted| try counted.stepped(terrain.?.streaming.deps.lighting);
        server.terrain_next = (server.terrain_next + 1) % steps.len;
        quiet = if (progressed) 0 else quiet + 1;
        taken += 1;
    }
    const quieted = terrain == null or quietTerrain(terrain.?, quiet);
    // Terrain stops writing once a write reached a bound, and the server halts at its next poll:
    // a flood may wait for what will not come, which nothing owes it.
    if (terrain != null and quieted and server.haltingBound() == null) try floodWaitsOnWork(terrain.?);
    try server.keeper.check();
    return quieted;
}

/// Whether terrain ran out of work: a pass of steps did nothing, and no generation is queued. A
/// copy queues generation for the tile it could not copy yet and does nothing itself, and workers
/// take that between ticks.
fn quietTerrain(terrain: *Terrain, quiet: usize) bool {
    return quiet >= std.enums.values(Terrain.Step).len and terrain.chunks.generation.queued_count == 0;
}

/// Terrain ran out of work, generation included: a flood that waits, skipping its reads, has
/// nothing to read, and the tile it waits on is in the producer with light handed for it, which the
/// next gap resumes. Its batch is read again for real, as the next read after a lost wakeup would.
/// A flood its next pass reads again is not waiting.
fn floodWaitsOnWork(terrain: *Terrain) !void {
    const streaming = terrain.streaming;
    const floods = &streaming.preparing.floods;
    if (!floods.floodWaits()) return;
    const stalled = floods.stalled.?;
    const geometry = &floods.geometry;
    const batch = geometry.missing[0..geometry.missing_count];
    assert(batch.len > 0);
    if ((try floods.learnTopologies(batch, geometry.active.?)).any) {
        std.log.err("flood stalled with work: tile {d},{d}, batch of {d} from {d},{d}", .{ stalled.at.x, stalled.at.z, batch.len, batch[0].x, batch[0].z });
        return error.FloodStalledWithWork;
    }
    // Held only by light handed for it, which the next gap makes frames of.
    const held = floods.producing orelse floods.named orelse return;
    if (!streaming.deps.lighting.askHandedIn(held.world, held.at.x * light_tile, held.at.z * light_tile)) {
        std.log.err("flood tile {d},{d} waits on nothing queued", .{ held.at.x, held.at.z });
        return error.FloodTileUnresolved;
    }
}

/// Light is a function of the blocks, and nothing waits forever: once events end, ticks go on,
/// terrain running to quiet in each gap as its thread does when nothing stops it, until no
/// player's stream, flood or light waits on anything and every column the tick holds is lit, then
/// the light of each equals light solved again from its blocks. However many ticks real work
/// takes, none is too many: what fails is a gap that ends with terrain quiet while columns wait and
/// nothing is on its way to them, as nothing then ever comes. Its ticks are not the run's: nothing
/// records them, and no wait of them is measured. Whether it held.
fn lightSettles(server: *Server, events: *Events, random: std.Random, seed: u64, writer: *std.Io.Writer) !bool {
    const simulation = server.simulation;
    const streaming = server.terrain.streaming;
    const lighting = streaming.deps.lighting;
    const memory = lighting.memory.?;
    const blocks = simulation.get(vanilla.WorldBlocks);
    const domains = blocks.deps.domains;
    const recording = server_module.recording;
    server_module.recording = null;
    defer server_module.recording = recording;
    const waits = server_module.waits;
    server_module.waits = null;
    defer server_module.waits = waits;
    var handles: [2]sessions.Handle = undefined;
    var count: usize = 0;
    for (events.players) |player| if (player.present) {
        handles[count] = player.handle;
        count += 1;
    };
    var counters: [3]u64 = @splat(0);
    var unlit: usize = 0;
    var settled: usize = 0;
    // Frames asked of memory and not answered, by column, each with the tick it was first seen so.
    var unanswered: [requests_max]Unanswered = undefined;
    var unanswered_count: usize = 0;
    // Ticks in a row that only a frame or view landed for, and that sent nobody anything.
    var landings: usize = 0;
    // What is done for each column's light, which its blocks bound.
    var work: LightWork = undefined;
    try work.begin(lighting, blocks);
    while (true) {
        for (handles[0..count]) |handle| server.service.credit[handle.index].store(@as(u64, handle.generation) << 32 | sessions.Service.active, .release);
        const streams = streamsAt(streaming);
        var taken: [2]u32 = undefined;
        for (handles[0..count], taken[0..count]) |handle, *acknowledged| acknowledged.* = streaming.deps.players.records[handle.index].batches_received;
        try server_module.tickOnce(simulation, server.service, handles[0..count], .one_moving, &counters[0], &counters[1], &counters[2]);
        // What the tick's end answered is no longer unanswered, whatever is asked of it again.
        unanswered_count = keepUnanswered(memory, unanswered[0..unanswered_count], &unanswered, null);
        work.ticked(blocks);
        const quiet = try gap(server, random, terrain_steps_max, &work);
        settled += 1;
        if (work.looping) |entry| {
            try writer.print("fuzz seed={d} light is made again and again {d} ticks after the last: {s} {d},{d} of world {d} {t} {d} times, and the {d} changes near it account for {d}\n", .{ seed, settled, if (entry.kind == .solved) "the tile at" else "column", entry.column.x, entry.column.z, entry.column.world, entry.kind, entry.done, entry.changes, entry.most() });
            return false;
        }
        unanswered_count = keepUnanswered(memory, unanswered[0..unanswered_count], &unanswered, settled);
        unlit = 0;
        var rows = domains.simulation.iterator(.readable);
        while (rows.next()) |change| unlit += @intFromBool(!blocks.thereRow(change.row) or !memory.light.isLit(change.row));
        // A stream is settled by the last answer the tick took, and one made since is of newer blocks:
        // the next tick takes it as it starts.
        if (unlit == 0 and streaming.allSettled() and streaming.preparing.idle() and streaming.lightSettled() and lighting.held == null) break;
        // Terrain still at work after the most steps a gap takes is not waiting on anything.
        if (!quiet) continue;
        if (idleBesideWork(server)) |left| {
            try writer.print("fuzz seed={d} terrain went quiet {d} ticks after the last with {s} it could do\n", .{ seed, settled, left });
            return false;
        }
        // Light under way hides no loop: it is no reason to count anew, and is counted itself.
        const moved = streamsAt(streaming) != streams;
        if (moved) landings = 0;
        if (onItsWay(server, moved, handles[0..count], taken[0..count], unanswered[0..unanswered_count], settled)) continue;
        if (landings < landings_max and streaming.preparing.answersWait()) {
            landings += 1;
            continue;
        }
        try writer.print("fuzz seed={d} light stalled {d} ticks after the last: terrain quiet and nothing on its way, streaming settled {}, preparing idle {}, flood {}, light settled {}, columns unlit {d}, blocks wanted {d}, light wanted {d}\n", .{ seed, settled, streaming.allSettled(), streaming.preparing.idle(), streaming.preparing.floods.geometry.active != null, streaming.lightSettled(), unlit, blocks.waiting, blocks.arrivals.lights });
        try writer.print("fuzz seed={d} {d} ticks in a row a frame or view landed and nobody was sent anything\n", .{ seed, landings });
        try streaming.choosing.explain(writer);
        return false;
    }
    // A tile at a time, the columns of each read from one solve: the first column of a tile met
    // checks every column of it.
    var columns: usize = 0;
    var firsts = domains.simulation.iterator(.readable);
    while (firsts.next()) |first| {
        const tile = tileOf(first.column);
        var earlier = domains.simulation.iterator(.readable);
        const met = while (earlier.next()) |change| {
            if (change.row == first.row) break false;
            if (std.meta.eql(tileOf(change.column), tile)) break true;
        } else unreachable;
        if (met) continue;
        var rows = domains.simulation.iterator(.readable);
        while (rows.next()) |change| {
            const column = change.column;
            if (!std.meta.eql(tileOf(column), tile)) continue;
            columns += 1;
            const exact = for (0..terrain_steps_max) |_| {
                if (try lighting.memoryExact(column.world, column.x, column.z)) |exact| break exact;
                _ = try server.terrain.step(.generate);
                _ = try server.terrain.step(.chunks);
            } else return error.LightNeverSolved;
            if (exact) continue;
            try writer.print("fuzz seed={d} light in memory at column {d},{d} is not its blocks'\n", .{ seed, column.x, column.z });
            return false;
        }
    }
    if (!try prepared.holds(std.heap.page_allocator, streaming, blocks, handles[0..count], seed, writer)) return false;
    try writer.print("fuzz seed={d} light settled {d} ticks after the last, {d} columns lit as their blocks are\n", .{ seed, settled, columns });
    return true;
}

/// Work terrain could do that it left as it went quiet: a column asked for, or light. A pass that
/// did any of it made progress, so none is left once a pass made none.
fn idleBesideWork(server: *Server) ?[]const u8 {
    return if (server.simulation.get(vanilla.WorldBlocks).arrivals.due()) "columns asked for" else null;
}

/// Whether anything the columns wait on is on its way as terrain went quiet. The rule: something is
/// on its way only if a named step will answer it, and by a known tick. Anything else that waits
/// waits on nothing, and that is the stall this check is for. What counts, and what answers it:
/// - columns the blocks asked for: the terrain thread's next steps;
/// - answers memory made: the next tick takes them;
/// - a tile held for light: the next tick hands it;
/// - light handed and ready: the terrain thread makes its frames in its next steps;
/// - frames answered for the terrain thread: its next steps read them;
/// - frames asked of memory since the last tick's end answered them: the next tick's end answers
///   them (one a tick's end left unanswered, even if asked again since, waits on nothing here, and
///   one declined is solved with its tile, and its column asks again, as new, until it is kept);
/// - the tick's own work on light: each tick does its share of it;
/// - a stream that delivered this tick and has more: the next tick, as clients take a batch a tick;
/// - a batch acknowledged: streaming learns of it with the next tick.
/// What the tick wants it asks for as it can, so if nothing is on its way, it could not. Frames and
/// views made for the tick are taken by the next too, but the same one could come for ever, so the
/// caller counts those by `landings_max`.
fn onItsWay(server: *Server, streams_moved: bool, handles: []const sessions.Handle, taken: []const u32, unanswered: []const Unanswered, tick: usize) bool {
    if (acknowledgedUnseen(server.terrain.streaming, handles, taken)) return true;
    const lighting = server.terrain.streaming.deps.lighting;
    const memory = lighting.memory.?;
    if (server.simulation.get(vanilla.WorldBlocks).coming()) return true;
    if (server.simulation.get(vanilla.WorldBlocks).arrivals.arrived() or lighting.held != null) return true;
    for (memory.handover.entries[0..memory.handover.count]) |entry| if (entry.ready) return true;
    for (memory.requests[0..memory.request_count]) |request| if (request.answer != .asked) return true;
    for (unanswered) |entry| if (entry.since == tick) return true;
    if (!server.terrain.streaming.allSettled() and streams_moved) return true;
    return memory.relight_count != 0 or memory.pending.len != 0;
}

/// Ticks in a row a frame or view may land with nobody sent anything. A gap run to quiet reads the
/// disk to the end however slow it is, so what a tick asks for is there for the next. A column waits
/// for a view, a frame, and the frame once more with its light, and each may be overtaken once by a
/// change and come again.
const landings_max = 2 * 3;

/// A frame asked of memory and not answered, and the tick it was first seen so after a gap.
const Unanswered = struct { key: Key, since: usize };

/// The frames asked of memory and unanswered, each keeping the tick it was first seen so. After a
/// tick, `tick` null: those its end answered drop out, and one asked of again later is new, as an
/// answer moved it on. After a gap, those asked since come in at `tick`, and one still asked, or
/// asked again with no answer between, keeps its first tick.
fn keepUnanswered(memory: *const MemoryLight, before: []const Unanswered, into: *[requests_max]Unanswered, tick: ?usize) usize {
    var kept: [requests_max]Unanswered = undefined;
    var count: usize = 0;
    for (memory.requests[0..memory.request_count]) |request| {
        if (request.answer != .asked) continue;
        const since = for (before) |entry| {
            if (std.meta.eql(entry.key, request.key)) break entry.since;
        } else tick orelse continue;
        kept[count] = .{ .key = request.key, .since = since };
        count += 1;
    }
    into.* = kept;
    return count;
}

/// Whether a client acknowledged a batch in this tick that streaming learns of with the next.
/// Clients take what a tick sent once it is over, and the next paces them by it as it starts, so a
/// stream out of grant waits a tick on it. `taken` is what each of `handles` acknowledged before the tick:
/// streaming has seen all of it, or a wake was missed and nothing is on its way.
pub fn acknowledgedUnseen(streaming: *const Streaming, handles: []const sessions.Handle, taken: []const u32) bool {
    assert(handles.len == taken.len);
    var unseen = false;
    for (handles, taken) |handle, acknowledged| {
        const seen = streaming.choosing.senders[handle.index].acknowledged;
        if (seen != acknowledged) return false;
        unseen = unseen or streaming.deps.players.records[handle.index].batches_received != seen;
    }
    return unseen;
}

/// Where every stream is in its delivery, which changes as any delivers.
fn streamsAt(streaming: *const Streaming) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.sliceAsBytes(streaming.choosing.delivered));
    hasher.update(std.mem.sliceAsBytes(streaming.choosing.in_flight));
    return hasher.final();
}

fn tileOf(column: entities.Column) [3]i32 {
    return .{ @intCast(column.world), @divFloor(column.x, light_tile), @divFloor(column.z, light_tile) };
}

/// Turns drawn apart from the events, so those are the same whichever turns are taken.
fn turnsOf(seed: u64) std.Random.DefaultPrng {
    return .init(seed ^ 0x7ac3_5eed);
}

/// A seed's straight run: every tick recorded, its digest and the rows each table committed kept,
/// and a crash tried after chosen ticks: the first and last, a few at random, the sweep's every
/// one, and some of those with something under way. Each crash is checked at its tick, on what
/// the disk then holds. Whether every crash agreed.
fn fuzzStraight(allocator: std.mem.Allocator, options: Options, explorers: []const Explorer, swarm: *const Swarm, tape: *Tape, source: std.Random, clock: *Clock, writer: *std.Io.Writer) !bool {
    // The straight disk, the last tick's crash and the stop after it, and the second disk of each:
    // a crash's first and third starts run on the disks they check, the second and fourth on copies.
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = tape.seed, .bounds = .{ .disks_max = 5 }, .faults = swarm.disk });
    defer deterministic.deinit();
    const scene = setup(deterministic.disk, swarm);
    // What every crash's check opens its store and keeper with.
    var check: Check = try .init(allocator, deterministic.io(), scene, swarm);
    defer check.deinit();
    var server: Server = undefined;
    try server.open(allocator, deterministic.io(), scene, 1, .one_moving, world_path, .fresh, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer if (open) {
        open = false;
        server.crash();
    };
    server_module.recording = tape;
    defer server_module.recording = null;
    // Drawn apart from the events, so those are the same whichever ticks crash.
    var planner: std.Random.DefaultPrng = .init(tape.seed ^ 0x5eed_7e57_a11);
    const r = planner.random();
    var turns = turnsOf(tape.seed);
    var planned: [3]u64 = @splat(0);
    var taken: [@typeInfo(tape_module.Why).@"enum".field_names.len]usize = @splat(0);
    var events: Events = .init(explorers, source, .fresh);
    var counters: [3]u64 = @splat(0);
    var seen: Pending = .{};
    // The disk a crash after the last tick leaves, until the stop after it.
    var last: ?*SimulatedDisk = null;
    defer if (last) |image| image.release();
    // The tick a bound was armed at: the entities' memory from the start.
    var armed: u64 = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        const tick: u64 = index + 1;
        const warm = try warmUntilGround(&server, tape, index);
        const total = warm +| options.ticks;
        if (index == total) break;
        if (index == warm) for (&planned) |*at| {
            at.* = warm + 1 + r.uintLessThan(u64, options.ticks);
        };
        if (swarm.disk.disk_full) |at| if (index == warm +| at) {
            deterministic.disk.fill();
            armed = tick;
        };
        const ticked = boundOf(server.failure(fuzzTick(&server, &events, tape, warm, index, &counters))) catch |err| {
            std.debug.print("fuzz seed={d} tick={d} in the straight run: {t}\n", .{ tape.seed, tick, err });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            return err;
        };
        if (ticked) |reason| {
            tape.bound = .{ .reason = reason, .armed = armed, .reached = tick };
            break;
        }
        try tape.record(server.simulation);
        if (try boundOf(server.failure(interleave(&server, turns.random())))) |reason| {
            tape.bound = .{ .reason = reason, .armed = armed, .reached = tick };
            break;
        }
        try tape.keepLogEnd(server.keeper);
        if (options.mode == .replay) continue;
        // Taking the tick's rows steps the keeper through its commit, which a full disk can fail.
        if (try boundOf(server.failure(tape.keepRows(server.keeper, tick)))) |reason| {
            tape.bound = .{ .reason = reason, .armed = armed, .reached = tick };
            break;
        }
        const hard = hardReason(server.simulation, &seen);
        const why: ?tape_module.Why = why: {
            if (tick == 1) break :why .first;
            if (tick == total) break :why .last;
            // The sweep's short run of events, each tick of it.
            if (options.mode == .sweep) break :why if (index >= warm) .sweep else null;
            if (std.mem.indexOfScalar(u64, &planned, tick) != null) break :why .random;
            const reason = hard orelse break :why null;
            if (taken[@backingInt(reason)] < 2 and r.float(f64) < 0.2) break :why reason;
            break :why null;
        };
        const reason = why orelse continue;
        taken[@backingInt(reason)] += 1;
        const since = clock.now();
        var ground: tape_module.Ground = undefined;
        // Terrain's writes, which the tick does not wait on, can fail the store on a full disk:
        // the crash's reads then meet a bound, as the tick's own steps do.
        if (try boundOf(server.failure(crashPoint(&server, tape, &ground)))) |bound| {
            tape.bound = .{ .reason = bound, .armed = armed, .reached = tick };
            break;
        }
        try tape.crashAfter(tick, reason, ground);
        const image = deterministic.disk.image(.{ .mode = .persist, .power = false });
        // The last tick's crash waits for the stop after it, which the check holds to it.
        if (reason == .last) {
            last = image;
            continue;
        }
        const agreed = try fuzzCrash(allocator, &check, explorers, tape, tape.crashes.items[tape.crashes.items.len - 1], image, null, writer);
        clock.checked(since);
        if (!agreed) return false;
    }
    if (tape.bound != null) {
        open = false;
        return stoppedAtBound(allocator, &check, &server, deterministic.disk, tape, options.mode != .replay, writer);
    }
    if (options.mode == .replay) {
        // A replay takes no rows, so a disk the run filled may first halt the server as light
        // settles, when terrain writes again. It stops there as at a bound, which ends the
        // check: light settles no further, and the replay, which ticks only the run's ticks,
        // reaches no bound to hold to it.
        const settled = lightSettles(&server, &events, turns.random(), tape.seed, writer) catch |err| {
            const reason = (try boundOf(server.failure(err))).?;
            open = false;
            _ = server.stopAtBound(reason);
            deterministic.disk.lift();
            return true;
        };
        if (!settled) return false;
    }
    const image = last orelse return true;
    last = null;
    open = false;
    server.close();
    const since = clock.now();
    // A stop the disk filled under was let go as a crash: the crash after the last tick checks
    // what it left, and no stop anchors it.
    const stopped: ?*SimulatedDisk = if (server.damage.name() == null) deterministic.disk.image(.{ .mode = .persist, .power = false }) else null;
    const agreed = try fuzzCrash(allocator, &check, explorers, tape, tape.crashes.items[tape.crashes.items.len - 1], image, stopped, writer);
    clock.checked(since);
    return agreed;
}

/// Replays a straight run in a fresh server, each tick held to the straight run's. Whether all
/// agreed.
fn replayTo(allocator: std.mem.Allocator, explorers: []const Explorer, swarm: *const Swarm, straight: *Tape, source: std.Random, writer: *std.Io.Writer) !bool {
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = straight.seed, .faults = swarm.disk });
    defer deterministic.deinit();
    const scene = setup(deterministic.disk, swarm);
    var server: Server = undefined;
    try server.open(allocator, deterministic.io(), scene, 1, .one_moving, world_path, .fresh, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer if (open) {
        open = false;
        server.crash();
    };
    server_module.replaying = straight;
    defer server_module.replaying = null;
    straight.replayed = 0;
    // The events again, as the explorers' own changes to the world are made again.
    var events: Events = .init(explorers, source, .fresh);
    events.following = straight;
    var counters: [3]u64 = @splat(0);
    var turns = turnsOf(straight.seed);
    var ignored: Tape = .{ .allocator = allocator, .seed = straight.seed };
    defer ignored.deinit();
    // A bound reached in a tick ended the straight run before the tick was recorded: the replay
    // reaches it there too.
    const ticks = straight.inputs.items.len + @intFromBool(straight.bound != null and straight.bound.?.reached > straight.inputs.items.len);
    // A bound may end the straight run before its ground ticked: then every tick was warm.
    const warm = straight.warm orelse std.math.maxInt(usize);
    for (0..ticks) |index| {
        if (swarm.disk.disk_full) |at| if (index == warm +| at) deterministic.disk.fill();
        // The tick the bound ended the straight run in has no record: it runs live, as it did there,
        // on the same events, so what reaches the bound is what reached it there.
        if (index == straight.inputs.items.len) server_module.replaying = null;
        var reached = boundOf(server.failure(fuzzTick(&server, &events, &ignored, warm, index, &counters))) catch |err| {
            try writer.print("fuzz seed={d} tick={d} in the replay: {t}\n", .{ straight.seed, index + 1, err });
            return err;
        };
        if (reached == null) {
            if (!try straight.agrees(server.simulation, index + 1, "the replay", writer)) return false;
            reached = try boundOf(server.failure(interleave(&server, turns.random())));
            if (reached == null and !try straight.logAgrees(server.keeper, index + 1, "the replay", writer)) return false;
        }
        const reason = reached orelse continue;
        open = false;
        _ = server.stopAtBound(reason);
        return sameBound(straight.seed, straight.bound, reason, index + 1, "the replay", writer);
    }
    return sameBound(straight.seed, straight.bound, null, ticks, "the replay", writer);
}

/// A bound ended the straight run: the server stops as any does. With its rows kept,
/// its disk, opened again with the limit lifted as an operator who freed space would, holds a whole
/// commit, at least the last durable one, with the straight run's rows for it: the stop's own if
/// it stopped cleanly. Whether it did.
fn stoppedAtBound(allocator: std.mem.Allocator, check: *const Check, server: *Server, disk: *SimulatedDisk, tape: *Tape, rows: bool, writer: *std.Io.Writer) !bool {
    const durable = @max(server.keeper.durable_tick.load(.acquire), server.store.durableTick());
    const settled = server.store.published_durable.load(.acquire);
    if (rows) {
        try tape.keepRowsIfCommitted(server.keeper, tape.bound.?.reached);
        if (tape.rows.items.len > 0) try tape.keepTables(server.keeper, &server.store);
    }
    const clean = server.stopAtBound(tape.bound.?.reason);
    disk.lift();
    if (!rows) return true;
    if (clean) return keepStopped(allocator, check, tape, disk, writer);
    return powerCut(allocator, check, tape, .{ .disk = disk.image(.{ .mode = .persist }), .operation = null, .tick = tape.bound.?.reached, .durable = durable, .settled = settled, .committed = tape.rows.items.len, .policy = .{ .mode = .persist }, .stopping = false }, writer);
}

/// Ticks each fresh start after a crash runs on, once its host is back.
const after_crash_ticks = 40;

/// One crash, checked while the straight run waits: the disk it left opened again, which brings
/// back what its log holds, every table's rows held to those the straight run committed at the
/// tick, then two fresh starts from what it recovered, one with events of its own recorded and one
/// replaying it, to each other tick by tick. With the disk a stop after the same tick left, two
/// more starts from it, alike. Takes the disks over. Whether all agreed.
fn fuzzCrash(allocator: std.mem.Allocator, check: *const Check, explorers: []const Explorer, straight: *Tape, crash: tape_module.Crash, image: *SimulatedDisk, stopped_disk: ?*SimulatedDisk, writer: *std.Io.Writer) !bool {
    var stopped = stopped_disk;
    defer if (stopped) |disk| disk.release();
    // After the run ends, by the crash after its last tick and by the stop, the host stays away as
    // long as the seed drew, then comes back to what lay still in memory as it ended.
    const away: usize = if (crash.why == .last) check.swarm.away else 0;
    // The straight run's, put back once its server is the one ticking again.
    const terrain = server_module.streamed;
    const recording = server_module.recording;
    server_module.streamed = null;
    defer {
        server_module.streamed = terrain;
        server_module.recording = recording;
    }
    const after_seed = straight.seed ^ (crash.tick *% 0x9e37_79b9_7f4a_7c15);
    // The two starts begin alike, the same disk latency and clock ahead of each. The recovery's
    // check draws on its own: ahead of the first start alone, it would end that start's syncs at
    // other turns than the second's, and the keeper settles at a commit only once its last settle
    // is durable, so their logs would part.
    const recovered_disk = recovered_disk: {
        var checking: DeterministicIo = try .init(allocator, .{ .seed = after_seed, .disk = image, .faults = check.swarm.disk });
        defer checking.deinit();
        if (!try recovered(allocator, &checking, check, straight, crash, writer)) return false;
        break :recovered_disk checking.disk.image(.{ .mode = .persist, .power = false });
    };
    var first: DeterministicIo = try .init(allocator, .{ .seed = after_seed, .disk = recovered_disk, .faults = check.swarm.disk });
    defer first.deinit();
    var second: DeterministicIo = try .init(allocator, .{ .seed = after_seed, .disk = first.disk.image(.{ .mode = .persist, .power = false }), .faults = check.swarm.disk });
    defer second.deinit();
    assert(first.elapsed == 0 and second.elapsed == 0);
    assert(std.meta.eql(first.prng, second.prng) and std.meta.eql(first.disk.latency_random, second.disk.latency_random));
    var after: Tape = .{ .allocator = allocator, .seed = after_seed };
    defer after.deinit();
    const label = try std.fmt.allocPrint(allocator, "a fresh start after a crash after tick {d} ({t})", .{ crash.tick, crash.why });
    defer allocator.free(label);
    if (!try recordAfter(allocator, check, explorers, &first, straight, crash, away, &after, after_seed, label, writer)) return false;
    const second_label = try std.fmt.allocPrint(allocator, "the second fresh start after a crash after tick {d} ({t})", .{ crash.tick, crash.why });
    defer allocator.free(second_label);
    if (!try replayAfter(allocator, check, explorers, &second, straight, crash, away, &after, after_seed, second_label, writer)) return false;
    const stop = stopped orelse return true;
    stopped = null;
    // A stop after the same tick anchors what lies still at it, as the crash replays its still
    // ticks, and makes frames of the light it had in memory, which the crash lost: light comes to
    // a start from it at other ticks, so it records its own events and the next start replays them.
    var third: DeterministicIo = try .init(allocator, .{ .seed = after_seed, .disk = stop, .faults = check.swarm.disk });
    defer third.deinit();
    var fourth: DeterministicIo = try .init(allocator, .{ .seed = after_seed, .disk = third.disk.image(.{ .mode = .persist, .power = false }), .faults = check.swarm.disk });
    defer fourth.deinit();
    var after_stop: Tape = .{ .allocator = allocator, .seed = after_seed };
    defer after_stop.deinit();
    const stop_label = try std.fmt.allocPrint(allocator, "a fresh start after a stop after tick {d}", .{crash.tick});
    defer allocator.free(stop_label);
    if (!try recordAfter(allocator, check, explorers, &third, straight, crash, away, &after_stop, after_seed, stop_label, writer)) return false;
    const second_stop_label = try std.fmt.allocPrint(allocator, "the second fresh start after a stop after tick {d}", .{crash.tick});
    defer allocator.free(second_stop_label);
    return replayAfter(allocator, check, explorers, &fourth, straight, crash, away, &after_stop, after_seed, second_stop_label, writer);
}

/// A fresh start after a crash or a stop, its ground held to the straight run's as it starts, no
/// player there for its first `away` ticks, its events recorded for a start from the same disk to
/// replay. Whether its ground agreed.
fn recordAfter(allocator: std.mem.Allocator, check: *const Check, explorers: []const Explorer, deterministic: *DeterministicIo, straight: *Tape, crash: tape_module.Crash, away: usize, after: *Tape, after_seed: u64, label: []const u8, writer: *std.Io.Writer) !bool {
    const io = deterministic.io();
    var server: Server = undefined;
    try server.open(allocator, io, setup(deterministic.disk, check.swarm), 1, .one_moving, world_path, .restart, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer if (open) {
        open = false;
        server.crash();
    };
    // Before its first tick, the ground is what the store recovered.
    const ground = try groundOf(&server);
    if (!try straight.groundAgrees(&ground, crash, writer)) return false;
    server_module.recording = after;
    defer server_module.recording = null;
    var generator: std.Random.DefaultPrng = .init(after_seed);
    var events: Events = .init(explorers, generator.random(), .restart);
    var counters: [3]u64 = @splat(0);
    var turns = turnsOf(after_seed);
    for (0..away + after_crash_ticks) |index| {
        var reached = boundOf(server.failure(fuzzTick(&server, &events, after, away, index, &counters))) catch |err| {
            try writer.print("fuzz seed={d} tick={d} in {s}: {t}\n", .{ straight.seed, index + 1, label, err });
            return err;
        };
        if (reached == null) {
            try after.record(server.simulation);
            reached = try boundOf(server.failure(interleave(&server, turns.random())));
            if (reached == null) try after.keepLogEnd(server.keeper);
        }
        if (reached) |reason| {
            after.bound = .{ .reason = reason, .armed = 0, .reached = index + 1 };
            open = false;
            _ = server.stopAtBound(reason);
            return true;
        }
    }
    // The frames of columns edited since they came into memory were behind as it crashed, however long
    // ago that was: none of them may be taken for current.
    if (crash.why == .last) return lightSettles(&server, &events, turns.random(), straight.seed, writer);
    return true;
}

/// A fresh start from the same disk as one recorded, its ground held to the straight run's as it
/// starts, then replaying the recorded start's events, held to it tick by tick. Whether all agreed.
fn replayAfter(allocator: std.mem.Allocator, check: *const Check, explorers: []const Explorer, deterministic: *DeterministicIo, straight: *Tape, crash: tape_module.Crash, away: usize, after: *Tape, after_seed: u64, label: []const u8, writer: *std.Io.Writer) !bool {
    const io = deterministic.io();
    var server: Server = undefined;
    try server.open(allocator, io, setup(deterministic.disk, check.swarm), 1, .one_moving, world_path, .restart, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer if (open) {
        open = false;
        server.crash();
    };
    const ground = try groundOf(&server);
    if (!try straight.groundAgrees(&ground, crash, writer)) return false;
    server_module.replaying = after;
    defer server_module.replaying = null;
    after.replayed = 0;
    var generator: std.Random.DefaultPrng = .init(after_seed);
    var events: Events = .init(explorers, generator.random(), .restart);
    events.following = after;
    var counters: [3]u64 = @splat(0);
    var turns = turnsOf(after_seed);
    var ignored: Tape = .{ .allocator = allocator, .seed = after_seed };
    defer ignored.deinit();
    for (0..away + after_crash_ticks) |index| {
        // The tick a bound ended the recorded start in has no record: it runs live, as it did
        // there, on the same events, so what reaches the bound is what reached it there.
        if (index == after.inputs.items.len) server_module.replaying = null;
        var reached = boundOf(server.failure(fuzzTick(&server, &events, &ignored, away, index, &counters))) catch |err| {
            try writer.print("fuzz seed={d} tick={d} in {s}: {t}\n", .{ straight.seed, index + 1, label, err });
            return err;
        };
        if (reached == null) {
            if (!try after.agrees(server.simulation, index + 1, label, writer)) return false;
            reached = try boundOf(server.failure(interleave(&server, turns.random())));
            if (reached == null and !try after.logAgrees(server.keeper, index + 1, label, writer)) return false;
        }
        const reason = reached orelse continue;
        open = false;
        _ = server.stopAtBound(reason);
        return sameBound(straight.seed, after.bound, reason, index + 1, label, writer);
    }
    return sameBound(straight.seed, after.bound, null, away + after_crash_ticks, label, writer);
}

/// Whether a run that follows another reached the bound it reached, at the same tick, or none if
/// it reached none.
fn sameBound(seed: u64, expected: ?Tape.Bound, reason: ?anyerror, tick: u64, label: []const u8, writer: *std.Io.Writer) !bool {
    const got = reason orelse {
        const bound = expected orelse return true;
        try writer.print("fuzz seed={d} tick={d}: {s} reached nothing, the run it follows {t} at tick {d}\n", .{ seed, tick, label, bound.reason, bound.reached });
        return false;
    };
    const bound = expected orelse {
        try writer.print("fuzz seed={d} tick={d}: {s} reached {t}, the run it follows nothing\n", .{ seed, tick, label, got });
        return false;
    };
    if (got == bound.reason and tick == bound.reached) return true;
    try writer.print("fuzz seed={d} tick={d}: {s} reached {t}, the run it follows {t} at tick {d}\n", .{ seed, tick, label, got, bound.reason, bound.reached });
    return false;
}

/// Opens the store a crash left, which brings back what its log holds, and holds every table's
/// rows to those the straight run committed at the crash's tick. Whether they agreed.
fn recovered(allocator: std.mem.Allocator, deterministic: *DeterministicIo, check: *const Check, straight: *Tape, crash: tape_module.Crash, writer: *std.Io.Writer) !bool {
    const io = deterministic.io();
    check.onDisk(deterministic.disk);
    var store = try lightning_rod.storage.Store.init(allocator, io, check.store);
    defer store.deinit();
    const keeper = try lightning_rod.records.Keeper.open(allocator, io, &store, check.keeper);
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
    var hasher: std.hash.Wyhash = .init(0);
    var states: [64]u16 = undefined;
    var index: u16 = 0;
    while (index < 4096) : (index += states.len) {
        for (&states, index..) |*state, at| state.* = section.get(@intCast(at));
        hasher.update(std.mem.sliceAsBytes(&states));
    }
    return hasher.final();
}

/// What a crash after the tick leaves: the last commit synced, and every write since, as the
/// kernel keeps a process's writes it was handed, the keeper's tables and the ground the store holds.
fn crashPoint(server: *Server, tape: *Tape, ground: *tape_module.Ground) !void {
    try server.store.waitDurable(server.store.lastCommit());
    try tape.keepTables(server.keeper, &server.store);
    ground.* = try groundOf(server);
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

const SimulatedDisk = lightning_rod.storage.system.SimulatedDisk;
const DeterministicIo = lightning_rod.storage.system.DeterministicIo;
const DiskFaults = lightning_rod.storage.system.DiskFaults;

/// The disk a power cut left, kept until every tick it may hold is on the tape.
const Cut = struct {
    disk: *SimulatedDisk,
    /// The operation it came after, none for one after a tick.
    operation: ?u64,
    /// The tick under way, or just ended.
    tick: u64,
    /// What it must hold: the last commit durable by then, less any commits before it with no rows
    /// that were not synced, the store's last durable commit at least, and no commit not yet made.
    durable: u64,
    settled: u64,
    committed: u64,
    policy: SimulatedDisk.Crash,
    /// Cut while the server stops: it may hold the stop's commit of the last tick instead.
    stopping: bool,
};

/// Power cut the straight run's disk at operations drawn at random, and after ticks drawn so.
const Cuts = struct {
    /// Cuts a tick, or the stop, keeps at operations: a uniform sample of those it drew, however
    /// many, by Algorithm R. A tick draws two on average, each operation of the kinds the seed
    /// cuts after with chance two in as many as the tick before had: two cuts at about 250 us
    /// each are half the tick's 1 ms. A stop draws every one.
    const drawn_per_tick = 2;
    const sample_max = 16;
    /// The sample and the cut after the tick or the stop.
    const images_max = sample_max + 1;
    /// The straight disk, the cuts pending and the stop's disk opened again.
    const disks_max = 1 + images_max + 1;

    random: std.Random,
    swarm: *const Swarm,
    server: ?*Server = null,
    tick: u64 = 0,
    stopping: bool = false,
    /// The sample, and the cut after the tick or the stop.
    pending: [sample_max]Cut = undefined,
    count: usize = 0,
    ended: ?Cut = null,
    /// Operations drawn since the tick or the stop began: what its sample is uniform over.
    drawn: u64 = 0,
    /// Operations of the kinds cut after, this tick and the one before.
    eligible: u64 = 0,
    eligible_before: u64 = 0,
    /// Operations drawn and left out of the sample, in all.
    not_taken: u64 = 0,

    fn deinit(self: *Cuts) void {
        while (self.pop()) |cut| cut.disk.release();
    }

    /// A tick's or the stop's sample begins, the cuts before it checked.
    fn begin(self: *Cuts, tick: u64, stopping: bool) void {
        assert(self.count == 0 and self.ended == null);
        self.tick = tick;
        self.stopping = stopping;
        self.drawn = 0;
        self.eligible_before = self.eligible;
        self.eligible = 0;
    }

    /// The cut after the tick or the stop first, then the sample.
    fn pop(self: *Cuts) ?Cut {
        if (self.ended) |cut| {
            self.ended = null;
            return cut;
        }
        if (self.count == 0) return null;
        self.count -= 1;
        return self.pending[self.count];
    }

    fn hook(self: *Cuts) SimulatedDisk.Hook {
        return .{ .context = self, .run = operation };
    }

    /// Algorithm R: the first operations drawn are kept, then the nth in place of a kept one
    /// chosen at random with chance `sample_max` in n, so each drawn is kept alike.
    fn operation(context: *anyopaque, disk: *SimulatedDisk) void {
        const self: *Cuts = @ptrCast(@alignCast(context));
        if (self.server == null or !self.swarm.disk.cuts.contains(disk.last)) return;
        self.eligible += 1;
        if (!self.stopping and self.eligible_before > drawn_per_tick and self.random.uintLessThan(u64, self.eligible_before) >= drawn_per_tick) return;
        self.drawn += 1;
        if (self.drawn <= sample_max) {
            assert(self.count + 1 == self.drawn);
            self.pending[self.count] = self.image(disk, disk.operations);
            self.count += 1;
            return;
        }
        assert(self.count == sample_max);
        self.not_taken += 1;
        const slot = self.random.uintLessThan(u64, self.drawn);
        if (slot >= sample_max) return;
        self.pending[slot].disk.release();
        self.pending[slot] = self.image(disk, disk.operations);
    }

    /// The cut after the tick or the stop, besides its sample.
    fn after(self: *Cuts, disk: *SimulatedDisk) void {
        assert(self.ended == null);
        self.ended = self.image(disk, null);
    }

    /// The disk as a power cut now would leave it, as a policy drawn says.
    fn image(self: *Cuts, disk: *SimulatedDisk, at: ?u64) Cut {
        const server = self.server.?;
        const policy: SimulatedDisk.Crash = .{ .mode = self.swarm.disk.mode(self.random), .seed = self.random.int(u64) };
        // The log's counts or the store's, whichever is further: as the keeper stops, the ticks its
        // log holds are past the store's until it settles them into it.
        const keeper = server.keeper;
        const durable = @max(keeper.durable_tick.load(.acquire), server.store.durableTick());
        const committed = @max(keeper.tick.load(.acquire), server.store.lastTick());
        return .{ .disk = disk.image(policy), .operation = at, .tick = self.tick, .durable = durable, .settled = server.store.published_durable.load(.acquire), .committed = committed, .policy = policy, .stopping = self.stopping };
    }
};

/// What a power cut run checked: its cuts, those at an operation, the operations of the run and
/// the commits of the store's own pages among them, and the operations drawn and left out of the
/// samples.
const Checked = struct { cuts: usize = 0, at_operations: usize = 0, stopping: usize = 0, operations: u64 = 0, settles: u64 = 0, not_taken: u64 = 0 };

/// What every check of a run opens its store and keeper with: the run's own budgets, as a restart
/// opens with its own configuration, and one set of resources for all of them. The seed's draw,
/// which every start after a crash or a stop runs with too.
const Check = struct {
    store: lightning_rod.storage.Store.Options,
    keeper: lightning_rod.records.Keeper.Configuration,
    swarm: *const Swarm,

    fn init(allocator: std.mem.Allocator, io: std.Io, scene: server_module.Setup, swarm: *const Swarm) !Check {
        var store: lightning_rod.storage.Store.Options = .{ .path = world_path, .io_mode = .standard };
        if (scene.budgets) |budgets| {
            store.maximum_wal_pages = budgets.maximum_wal_pages;
            store.checkpoint_bytes = budgets.checkpoint_bytes;
        }
        store.resources = try lightning_rod.storage.Resources.init(allocator, io, .{ .readers = store.readers, .io_mode = store.io_mode, .simulated = scene.simulated, .cache_pages = scene.cache_pages });
        errdefer store.resources.?.deinit();
        var keeper = check_keeper;
        keeper.resources = try lightning_rod.records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 });
        return .{ .store = store, .keeper = keeper, .swarm = swarm };
    }

    fn deinit(self: *Check) void {
        self.keeper.resources.?.deinit();
        self.store.resources.?.deinit();
    }

    /// The disk the next check opens its store on: its batches complete there.
    fn onDisk(self: *const Check, disk: *SimulatedDisk) void {
        self.store.resources.?.simulated = disk;
    }
};

/// A power cut run's tick and what follows it: the turns between ticks, its rows kept.
fn powerTick(server: *Server, events: *Events, tape: *Tape, warm: usize, index: usize, counters: *[3]u64, random: std.Random) !void {
    try fuzzTick(server, events, tape, warm, index, counters);
    try tape.record(server.simulation);
    try interleave(server, random);
    try tape.keepRows(server.keeper, index + 1);
    try interleave(server, random);
}

/// The kernel died under the server, which stopped with an I/O error: it is let go, and its disk,
/// imaged under a crash mode the seed drew, is checked as a power cut. Takes the disk's cuts
/// pending. Whether it held what it must.
fn kernelDied(allocator: std.mem.Allocator, check: *const Check, server: *Server, cuts: *Cuts, disk: *SimulatedDisk, tape: *Tape, writer: *std.Io.Writer) !bool {
    disk.hook = null;
    cuts.server = null;
    // Cuts before it in its tick: its rows may not be kept.
    while (cuts.pop()) |cut| cut.disk.release();
    const bound = tape.bound.?;
    try tape.keepRowsIfCommitted(server.keeper, bound.reached);
    if (tape.rows.items.len > 0) try tape.keepTables(server.keeper, &server.store);
    const durable = @max(server.keeper.durable_tick.load(.acquire), server.store.durableTick());
    const committed = @max(server.keeper.tick.load(.acquire), server.store.lastTick());
    const policy: SimulatedDisk.Crash = .{ .mode = cuts.swarm.disk.mode(cuts.random), .seed = cuts.random.int(u64) };
    const image = disk.image(policy);
    const settled = server.store.published_durable.load(.acquire);
    _ = server.letGo();
    return powerCut(allocator, check, tape, .{ .disk = image, .operation = disk.cut, .tick = bound.reached, .durable = durable, .settled = settled, .committed = committed, .policy = policy, .stopping = false }, writer);
}

/// A seed's straight run, power cut at operations and after ticks as drawn, each disk the cut
/// left checked as soon as every tick it may hold is on the tape. What was checked, or null if a
/// cut parted.
fn fuzzPower(allocator: std.mem.Allocator, options: Options, explorers: []const Explorer, swarm: *const Swarm, tape: *Tape, source: std.Random, clock: *Clock, writer: *std.Io.Writer) !?Checked {
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = tape.seed, .bounds = .{ .disks_max = Cuts.disks_max }, .faults = swarm.disk });
    defer deterministic.deinit();
    const scene = setup(deterministic.disk, swarm);
    const io = deterministic.io();
    var check: Check = try .init(allocator, io, scene, swarm);
    defer check.deinit();
    // Drawn apart from the events, so those are the same wherever power is cut.
    var planner: std.Random.DefaultPrng = .init(tape.seed ^ 0x9043_c07_5eed);
    var cuts: Cuts = .{ .random = planner.random(), .swarm = swarm };
    defer cuts.deinit();
    var checked: Checked = .{};
    var server: Server = undefined;
    // The store makes its directory, durable, as a server's does: none is made for it here.
    try server.open(allocator, io, scene, 1, .one_moving, world_path, .fresh, true);
    var open = true;
    defer if (open) server.close();
    // A run that failed is thrown away as a crash would: closing it would commit what failed.
    errdefer if (open) {
        open = false;
        deterministic.disk.hook = null;
        server.crash();
    };
    server_module.recording = tape;
    defer server_module.recording = null;
    cuts.server = &server;
    deterministic.disk.hook = cuts.hook();
    defer deterministic.disk.hook = null;
    var events: Events = .init(explorers, source, .fresh);
    var counters: [3]u64 = @splat(0);
    // The tick a bound was armed at, the entities' memory from the start, and the operations the
    // last tick began at.
    var armed: u64 = 0;
    var began: u64 = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        const tick: u64 = index + 1;
        const warm = try warmUntilGround(&server, tape, index);
        const total = warm +| options.ticks;
        if (index == total) break;
        const operations = deterministic.disk.operations;
        if (swarm.disk.disk_full) |at| if (index == warm +| at) {
            deterministic.disk.fill();
            armed = tick;
        };
        if (swarm.disk.kernel_death) |death| if (index == warm +| death.at) {
            deterministic.disk.cut = operations + DiskFaults.deathAt(death, operations - began);
            armed = tick;
        };
        began = operations;
        cuts.begin(tick, false);
        const reached = boundOf(server.failure(powerTick(&server, &events, tape, warm, index, &counters, cuts.random))) catch |err| {
            // The kernel died: the server stops with an I/O error, as it must, not a panic.
            if (deterministic.disk.failed) {
                open = false;
                tape.bound = .{ .reason = err, .armed = armed, .reached = tick };
                const agreed = try kernelDied(allocator, &check, &server, &cuts, deterministic.disk, tape, writer);
                checked.operations = deterministic.disk.operations;
                return if (agreed) checked else null;
            }
            std.debug.print("fuzz seed={d} tick={d} in the power cut run: {t}\n", .{ tape.seed, tick, err });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            return err;
        };
        if (reached) |reason| {
            tape.bound = .{ .reason = reason, .armed = armed, .reached = tick };
            open = false;
            deterministic.disk.hook = null;
            cuts.server = null;
            // Cuts in the tick the bound ended: its rows may not be kept.
            while (cuts.pop()) |cut| cut.disk.release();
            if (!try stoppedAtBound(allocator, &check, &server, deterministic.disk, tape, true, writer)) return null;
            checked.operations = deterministic.disk.operations;
            checked.not_taken = cuts.not_taken;
            return checked;
        }
        if (tick == 1 or tick == total or cuts.random.uintLessThan(u8, 16) == 0) cuts.after(deterministic.disk);
        // Every tick a cut so far may hold is on the tape.
        try tape.keepTables(server.keeper, &server.store);
        while (cuts.pop()) |cut| {
            const since = clock.now();
            checked.cuts += 1;
            if (cut.operation != null) checked.at_operations += 1;
            const agreed = try powerCut(allocator, &check, tape, cut, writer);
            clock.checked(since);
            if (!agreed) return null;
        }
    }
    checked.settles = server.keeper.counters.settles.value();
    // Terrain first makes the light the tick had in memory into frames, which writes the derived
    // cache and hands the keeper rows the stop commits: a cut then leaves the last commit, as one
    // between ticks does, so none is drawn there. Then power cut as it stops: the stop's commit
    // of the last tick, what lies still anchored at it, through the log, then the keeper settling
    // what it holds into the store, the last to write. None once the keeper and the store are let
    // go.
    open = false;
    deterministic.disk.hook = null;
    const stopped: anyerror!void = stop: {
        server.leaveLight() catch |err| break :stop err;
        deterministic.disk.hook = cuts.hook();
        cuts.begin(cuts.tick, true);
        server.stopThreads(false);
        server.closeSimulation() catch |err| break :stop err;
        server.stopKeeper() catch |err| break :stop err;
        break :stop {};
    };
    // A disk that fills as it stops halts it, as in a tick, and a kernel that dies as it stops
    // stops it with an I/O error: it is let go as a crash would leave it, its cuts are of a stop
    // that never finished, and no stop anchors the last tick.
    stopped catch |err| {
        if (!deterministic.disk.failed) server.haltedStopping(err);
        deterministic.disk.hook = null;
        cuts.server = null;
        while (cuts.pop()) |cut| cut.disk.release();
        _ = server.letGo();
        checked.operations = deterministic.disk.operations;
        checked.not_taken = cuts.not_taken;
        return checked;
    };
    cuts.after(deterministic.disk);
    cuts.server = null;
    deterministic.disk.hook = null;
    server.release();
    if (!try keepStopped(allocator, &check, tape, deterministic.disk, writer)) return null;
    while (cuts.pop()) |cut| {
        const since = clock.now();
        checked.cuts += 1;
        checked.stopping += 1;
        if (cut.operation != null) checked.at_operations += 1;
        const agreed = try powerCut(allocator, &check, tape, cut, writer);
        clock.checked(since);
        if (!agreed) return null;
    }
    checked.operations = deterministic.disk.operations;
    checked.not_taken = cuts.not_taken;
    return checked;
}

/// The rows the stop left, on its disk opened again: still the last tick, whatever it anchored at
/// it. Whether it held the last tick.
fn keepStopped(allocator: std.mem.Allocator, check: *const Check, tape: *Tape, disk: *SimulatedDisk, writer: *std.Io.Writer) !bool {
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = tape.seed, .disk = disk.image(.{ .mode = .persist, .power = false }), .faults = check.swarm.disk });
    defer deterministic.deinit();
    const io = deterministic.io();
    check.onDisk(deterministic.disk);
    var store = try lightning_rod.storage.Store.init(allocator, io, check.store);
    defer store.deinit();
    const keeper = try lightning_rod.records.Keeper.open(allocator, io, &store, check.keeper);
    defer keeper.close();
    if (store.lastTick() != tape.rows.items.len) {
        try writer.print("fuzz seed={d}: a stop after tick {d} left tick {d}\n", .{ tape.seed, tape.rows.items.len, store.lastTick() });
        return false;
    }
    try tape.keepStopped(&store, keeper.resources);
    return true;
}

/// One power cut: its disk opened again, which brings back what its log holds, held to a commit
/// between the last synced when power was cut and the last made, every table's rows those the
/// straight run committed at it. Those rows are what a server starts from, as one started after
/// a crash after that tick does. Takes the disk over. Whether all agreed.
fn powerCut(allocator: std.mem.Allocator, check: *const Check, straight: *Tape, cut: Cut, writer: *std.Io.Writer) !bool {
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = straight.seed ^ cut.tick, .disk = cut.disk, .faults = check.swarm.disk });
    defer deterministic.deinit();
    const io = deterministic.io();
    check.onDisk(deterministic.disk);
    const where = "fuzz seed={d}: power cut in tick {d} at operation {?d} ({t}, seed {d})";
    const arguments = .{ straight.seed, cut.tick, cut.operation, cut.policy.mode, cut.policy.seed };
    var store = lightning_rod.storage.Store.init(allocator, io, check.store) catch |err| {
        try writer.print(where ++ " could not open the store: {t}\n", arguments ++ .{err});
        return false;
    };
    defer store.deinit();
    const keeper = lightning_rod.records.Keeper.open(allocator, io, &store, check.keeper) catch |err| {
        try writer.print(where ++ " could not recover the log: {t}\n", arguments ++ .{err});
        return false;
    };
    defer keeper.close();
    const held = store.lastTick();
    // The log syncs only commits with rows and the first after each: those past the last such one
    // that a cut takes back changed nothing, so it may go back by them and no further.
    const lowest = @max(straight.mustHold(cut.durable), cut.settled);
    if (held < lowest or held > cut.committed) {
        try writer.print(where ++ " recovered tick {d}, not one of {d} to {d} (durable {d})\n", arguments ++ .{ held, lowest, cut.committed, cut.durable });
        return false;
    }
    if (held != 0 and !try straight.rowsAgree(&store, keeper.resources, .{ .tick = held, .why = if (cut.stopping) .stop else .operation }, writer)) {
        try writer.print(where ++ " parted at tick {d}\n", arguments ++ .{held});
        return false;
    }
    return true;
}

/// Each seed's straight run, then its replay, or a check of each crash or cut it chose. Whether
/// every one agreed with its straight run.
fn fuzzSeed(allocator: std.mem.Allocator, io: std.Io, options: Options, explorers: []const Explorer, seed: u64, swarm: *const Swarm, source: std.Random, writer: *std.Io.Writer) !bool {
    var straight: Tape = .{ .allocator = allocator, .seed = seed };
    defer straight.deinit();
    // A run that fails before its line names the draw it failed under.
    errdefer {
        writer.print("fuzz seed={d} failed", .{seed}) catch {};
        swarm.print(writer) catch {};
        writer.writeAll("\n") catch {};
        writer.flush() catch {};
    }
    var clock: Clock = .init(io);
    var starts: server_module.Starts = .{ .io = io };
    server_module.starts = &starts;
    defer server_module.starts = null;
    var waits: server_module.Waits = .{ .allocator = allocator };
    defer waits.deinit();
    server_module.waits = &waits;
    defer server_module.waits = null;
    if (options.mode == .power) {
        const checked = try fuzzPower(allocator, options, explorers, swarm, &straight, source, &clock, writer);
        const ticks = straight.inputs.items.len;
        if (checked) |counts| {
            try writer.print("fuzz seed={d} mode=power: {d} ticks ({?d} warm) at {d} a second, {d} operations, {d} power cuts ({d} at an operation, {d} as it stopped, {d} of those holding its rows, {d} more drawn and left out of samples of {d}) at {d} us each, {d} settles, every one agrees, {d:.1} s, {d} opens at {d:.1} ms, {d} releases at {d:.1} ms, {d} tile solves in {d} starts, at most {d} in one, {d} wasted, waits at most {d} ticks to deliver and {d} unlit", .{ seed, ticks, straight.warm, clock.ticksPerSecond(ticks), counts.operations, counts.cuts, counts.at_operations, counts.stopping, straight.stops_held, counts.not_taken, Cuts.sample_max, clock.microsecondsPerCheck(), counts.settles, clock.seconds(), starts.opens.count, starts.opens.meanMilliseconds(), starts.releases.count, starts.releases.meanMilliseconds(), starts.tile_solves, starts.restarts, starts.tile_solves_most, starts.tile_wasted, waits.delivery_most, waits.unlit_most });
        } else try writer.print("fuzz seed={d} mode=power: {d} ticks, PARTED, {d:.1} s", .{ seed, ticks, clock.seconds() });
        try swarm.print(writer);
        try printBound(writer, straight.bound);
        try writer.writeAll("\n");
        try writer.flush();
        return checked != null;
    }
    var recorded: std.ArrayList(u8) = .empty;
    defer recorded.deinit(allocator);
    var tee: Tee = .{ .source = source, .kept = &recorded, .allocator = allocator };
    var agreed = try fuzzStraight(allocator, options, explorers, swarm, &straight, tee.random(), &clock, writer);
    if (tee.failed) return error.OutOfMemory;
    var ticks = straight.inputs.items.len;
    if (options.mode == .replay) {
        var again: Bytes = .{ .bytes = recorded.items };
        if (!try replayTo(allocator, explorers, swarm, &straight, again.random(), writer)) agreed = false;
        ticks *= 2;
    }
    try writer.print("fuzz seed={d} mode={t}: {d} ticks ({?d} warm) at {d} a second, {d} crashes at {d} us each, {s} on {d} parts, {d:.1} s, {d} opens at {d:.1} ms, {d} releases at {d:.1} ms, {d} tile solves in {d} starts, at most {d} in one, {d} wasted, waits at most {d} ticks to deliver and {d} unlit, crashes after", .{ seed, options.mode, ticks, straight.warm, clock.ticksPerSecond(ticks), clock.checks, clock.microsecondsPerCheck(), if (agreed) "every one agrees" else "PARTED", straight.count, clock.seconds(), starts.opens.count, starts.opens.meanMilliseconds(), starts.releases.count, starts.releases.meanMilliseconds(), starts.tile_solves, starts.restarts, starts.tile_solves_most, starts.tile_wasted, waits.delivery_most, waits.unlit_most });
    for (straight.crashes.items) |crash| try writer.print(" {d}({t})", .{ crash.tick, crash.why });
    try swarm.print(writer);
    try printBound(writer, straight.bound);
    try writer.writeAll("\n");
    try writer.flush();
    return agreed;
}

/// Where the bound that ended a run was armed and when it was reached, or that none was.
fn printBound(writer: *std.Io.Writer, bound: ?Tape.Bound) !void {
    const reached = bound orelse return writer.writeAll(" bound=none");
    try writer.print(" bound={t} armed@{d} reached@{d}", .{ reached.reason, reached.armed, reached.reached });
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
