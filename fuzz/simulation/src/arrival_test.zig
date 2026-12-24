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
const setup: server.Setup = .{ .slots = 4, .view_distance = 2, .simulation_distance = 2, .stream = true, .stepped = true, .herd = false };

/// A tick, then terrain to quiet, as its thread gets there between ticks, and the keeper's turns.
/// How many passes of terrain that took.
fn tick(running: *Server, index: usize) !usize {
    var counters: [3]u64 = @splat(0);
    try server.advance(running.simulation, running.service, running.handles, running.payloads[index % 2], .idle, &counters[0], &counters[1], &counters[2]);
    const generation = running.terrain.chunks.generation;
    var passes: usize = 1;
    while (true) : (passes += 1) {
        var progressed = try generation.processBatch(running.io) != 0;
        for (std.enums.values(@TypeOf(running.terrain).Step)) |step| {
            if (step != .count) progressed = try running.terrain.step(step) or progressed;
        }
        if (!progressed and generation.queued_count == 0) break;
    }
    while (running.keeper.step(64)) {}
    try running.keeper.check();
    return passes;
}

/// What it took until every column the players simulate ran.
const Arrival = struct { ticks: usize = 0, passes: usize = 0, columns: usize = 0 };

fn arrive(running: *Server) !Arrival {
    const simulated = &running.simulation.get(vanilla.WorldBlocks).deps.domains.simulation;
    const memory = running.terrain.streaming.deps.lighting.memory.?;
    var took: Arrival = .{};
    while (simulated.count() == 0 or memory.light.lit != simulated.count()) : (took.ticks += 1) {
        if (took.ticks == 256) return error.LandNeverRuns;
        took.passes += try tick(running, took.ticks);
    }
    took.columns = simulated.count();
    return took;
}

test "all land runs in as many ticks and no more passes a column however many players arrive together, warm and cold" {
    // Cold, no world there yet, then warm, the world as the first server left it.
    var alone: [2]Arrival = undefined;
    for ([_]usize{ 1, 4 }) |players| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 1 });
        defer deterministic.deinit();
        for (&alone, [_]usize{ 3, 2 }) |*first, ticks| {
            var running: Server = undefined;
            try running.open(std.testing.allocator, deterministic.io(), setup, players, .spread, path, .fresh, false);
            defer running.close();
            const took = try arrive(&running);
            if (players == 1) first.* = took;
            // More of them than are read together, so what is done a batch at a time shows.
            if (players > 1) try std.testing.expect(took.columns == players * first.columns and took.columns > 256);
            // One tick asks for columns and the next takes them, and one more takes the light of those
            // whose tile was not made yet.
            try std.testing.expectEqual(ticks, took.ticks);
            try std.testing.expect(took.passes * first.columns <= first.passes * took.columns);
        }
    }
}

test "a player is sent all their land where the pool has no room for it to run, edited while it waits" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    var options = setup;
    options.slots = 1;
    options.view_distance = 6;
    options.simulation_distance = 6;
    // What light handed to reads keeps, and room for the blocks of a part of the land beside it.
    options.block_memory = 6 * 1024 * 1024;
    var running: Server = undefined;
    try running.open(std.testing.allocator, deterministic.io(), options, 1, .spread, path, .fresh, false);
    defer running.close();
    const streaming = running.terrain.streaming;
    const memory = streaming.deps.lighting.memory.?;
    const blocks = running.simulation.get(vanilla.WorldBlocks);
    const simulated = &blocks.deps.domains.simulation;
    const land = @TypeOf(streaming.*).Horizon.count(streaming.deliveryRadius());
    const edited = 16;
    for (0..256) |index| {
        _ = try tick(&running, index);
        if (index < edited) {
            // No frame of these is current, and none has light in memory to make one of.
            var count: usize = 0;
            var held = simulated.iterator(.readable);
            while (held.next()) |waiting| {
                if (blocks.thereRow(waiting.row)) continue;
                try blocks.set(waiting.column.world, &.{.{ .position = .{ .x = waiting.column.x * 16 + 8, .y = 100, .z = waiting.column.z * 16 + 8 }, .state = @intCast((index + 1) % 2) }}, .{});
                count += 1;
            }
            // More than reads ask the light in memory for at once.
            if (index == 0) try std.testing.expect(count > vanilla.WorldBlocks.light_asks);
            continue;
        }
        const stream = &streaming.streams[0];
        if (stream.setup == .streaming and stream.cursor >= land and !streaming.pending) break;
    } else return error.LandNeverSent;
    // The case is met: some of it does not run.
    try std.testing.expect(memory.light.lit < simulated.count());
}
