//! A stepped server's waits take the turns of the threads beside its tick: a replay whose terrain
//! lags the run it replays steps it until what its record names comes, and agrees. What clients
//! acknowledge after a tick reaches streaming with the next.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const Server = fuzz.Server;
const server = fuzz.server;
const Tape = fuzz.tape.Tape;
const DeterministicIo = @import("lightning_rod").storage.system.DeterministicIo;

const setup: server.Setup = .{ .view_distance = 4, .simulation_distance = 3, .stream = true, .stepped = true };
const path = "stepper/world";
const ticks = 60;

/// The blocks the simulation waits on brought in and a tick, then a pass of terrain, unless terrain
/// lags, and the keeper's turns.
fn tick(running: *Server, counters: *[3]u64, index: usize, terrain: bool) !void {
    const chunks = running.simulation.get(fuzz.vanilla.WorldBlocks).deps.chunks;
    if (terrain) while (try chunks.generation.processBatch(running.io) != 0) try chunks.poll();
    try server.advance(running.simulation, running.service, running.handles[0..1], running.payloads[index % 2], .one_moving, &counters[0], &counters[1], &counters[2]);
    if (terrain) try running.terrain.poll();
    while (running.keeper.step(64)) {}
    try running.keeper.check();
}

/// Columns whose light is in memory.
fn lit(running: *Server) usize {
    const memory = running.terrain.streaming.deps.lighting.memory.?;
    var count: usize = 0;
    var rows = memory.domains.simulation.iterator(.readable);
    while (rows.next()) |change| count += @intFromBool(memory.light.isLit(change.row));
    return count;
}

test "a batch acknowledged after a tick reaches streaming with the next, and is seen on its way until then" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    var running: Server = undefined;
    try running.open(allocator, deterministic.io(), setup, 1, .one_moving, "acknowledged/world", .fresh, true);
    defer running.close();
    var counters: [3]u64 = @splat(0);
    const streaming = running.terrain.streaming;
    const handles = running.handles[0..1];
    const player = &streaming.deps.players.records[handles[0].index];
    var unseen: usize = 0;
    for (0..ticks) |index| {
        const taken = player.batches_received;
        try tick(&running, &counters, index, true);
        const acknowledged = streaming.choosing.senders[handles[0].index].acknowledged;
        // What the clients took before this tick, and nothing they took after it.
        try std.testing.expectEqual(taken, acknowledged);
        const fresh = player.batches_received != acknowledged;
        try std.testing.expectEqual(fresh, fuzz.harness.acknowledgedUnseen(streaming, handles, &.{taken}));
        // Taken a tick earlier and still unseen, it is a wake missed, not one on its way.
        if (fresh) try std.testing.expect(!fuzz.harness.acknowledgedUnseen(streaming, handles, &.{player.batches_received}));
        unseen += @intFromBool(fresh);
    }
    try std.testing.expect(unseen > 0);
}

test "a stepped replay whose terrain lags takes its turns while it waits, and agrees" {
    const allocator = std.testing.allocator;
    var tape: Tape = .{ .allocator = allocator, .seed = 1 };
    defer tape.deinit();
    var counters: [3]u64 = @splat(0);
    // The replay's terrain takes no turns of its own until past the tick light first came.
    var lagging: usize = ticks;
    {
        var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 1 });
        defer deterministic.deinit();
        var running: Server = undefined;
        try running.open(allocator, deterministic.io(), setup, 1, .one_moving, path, .fresh, true);
        defer running.close();
        server.recording = &tape;
        defer server.recording = null;
        for (0..ticks) |index| {
            try tick(&running, &counters, index, true);
            try tape.record(running.simulation);
            if (lagging == ticks and lit(&running) > 0) lagging = index + 3;
        }
    }
    try std.testing.expect(lagging < ticks);
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    var running: Server = undefined;
    try running.open(allocator, deterministic.io(), setup, 1, .one_moving, path, .fresh, true);
    defer running.close();
    server.replaying = &tape;
    defer server.replaying = null;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var came: usize = 0;
    for (0..ticks) |index| {
        try tick(&running, &counters, index, index >= lagging);
        if (!try tape.agrees(running.simulation, index + 1, "the replay", &output.writer)) {
            std.debug.print("{s}", .{output.written()});
            return error.TestReplayParted;
        }
        if (index + 1 == lagging) came = lit(&running);
    }
    // What the record names came in the lagging ticks only as the replay waited.
    try std.testing.expect(came > 0);
}
