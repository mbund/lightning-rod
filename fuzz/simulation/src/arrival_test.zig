//! Players arriving together, each on land of their own, on the simulation the fuzzer runs and a
//! simulated disk. Terrain runs to quiet between ticks, and what is counted is ticks and not time,
//! so it is the same on every machine.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const Server = fuzz.Server;
const server = fuzz.server;
const vanilla = fuzz.vanilla;
const DeterministicIo = @import("lightning_rod").storage.system.DeterministicIo;

const path = "arrival/world";
/// The same server for any number of players, so its pool is.
const setup: server.Setup = .{ .slots = 64, .view_distance = 2, .simulation_distance = 2, .stream = true, .stepped = true, .herd = false };

/// A tick, then terrain to quiet, as its thread gets there between ticks, and the keeper's turns.
fn tick(running: *Server, index: usize) !void {
    var counters: [3]u64 = @splat(0);
    try server.advance(running.simulation, running.service, running.handles, running.payloads[index % 2], .idle, &counters[0], &counters[1], &counters[2]);
    const generation = running.terrain.chunks.generation;
    while (true) {
        var progressed = try generation.processBatch(running.io) != 0;
        for (std.enums.values(@TypeOf(running.terrain).Step)) |step| {
            if (step != .count) progressed = try running.terrain.step(step) or progressed;
        }
        if (!progressed and generation.queued_count == 0) break;
    }
    while (running.keeper.step(64)) {}
    try running.keeper.check();
}

/// Every column the players simulate runs as many ticks after they arrive as it takes to ask for
/// the blocks of all of them, as many a tick as may be on their way at once, and two more: one for
/// the last blocks to come in, and one for their light. So the ticks a column takes stay the same
/// however many players arrive, warm and cold.
fn arrive(running: *Server) !void {
    const blocks = running.simulation.get(vanilla.WorldBlocks);
    const simulated = &blocks.deps.domains.simulation;
    const memory = running.terrain.streaming.deps.lighting.memory.?;
    var ticks: usize = 0;
    while (simulated.count() == 0 or memory.light.lit != simulated.count()) : (ticks += 1) {
        if (ticks > 0) try std.testing.expect(ticks < try std.math.divCeil(usize, simulated.count(), blocks.asked.len) + 2);
        try tick(running, ticks);
    }
}

test "all land runs in as many ticks a column however many players arrive together, warm and cold" {
    for ([_]usize{ 1, 4, 16, 64 }) |players| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 1 });
        defer deterministic.deinit();
        // Cold, no world there yet, then warm, the world as the first server left it.
        for (0..2) |_| {
            var running: Server = undefined;
            try running.open(std.testing.allocator, deterministic.io(), setup, players, .spread, path, .fresh, false);
            defer running.close();
            try arrive(&running);
        }
    }
}

test "players are sent all their land where the pool has no room for all of it to run" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    const players = 4;
    var options = setup;
    // What light handed to reads keeps, and room for the blocks of a part of the land beside it.
    options.block_memory = 8 * 1024 * 1024;
    var running: Server = undefined;
    try running.open(std.testing.allocator, deterministic.io(), options, players, .spread, path, .fresh, false);
    defer running.close();
    const streaming = running.terrain.streaming;
    const memory = streaming.deps.lighting.memory.?;
    const land = @TypeOf(streaming.*).Horizon.count(streaming.deliveryRadius());
    for (0..256) |index| {
        try tick(&running, index);
        const sent = for (streaming.streams[0..players]) |stream| {
            if (stream.setup != .streaming or stream.cursor != land) break false;
        } else true;
        if (sent and !streaming.pending) break;
    } else return error.LandNeverSent;
    // The case is met: some of it does not run.
    try std.testing.expect(memory.light.lit < memory.domains.simulation.count());
}
