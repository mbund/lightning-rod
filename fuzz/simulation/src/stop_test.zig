//! A server stopped cleanly and started again, on the simulation the fuzzer runs and a simulated
//! disk.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const Server = fuzz.Server;
const server = fuzz.server;
const vanilla = fuzz.vanilla;
const entities = fuzz.entities;
const DeterministicIo = @import("lightning_rod").storage.system.DeterministicIo;
const ItemEntities = vanilla.ItemEntities;

const count = 6;
/// The crash fuzzer's view, one thread, the keeper stepped after each tick, the store
/// on the simulated disk.
const setup: server.Setup = .{ .view_distance = 8, .simulation_distance = 7, .stream = true, .stepped = true };
const path = "stop/world";

/// The blocks the simulation waits on brought in, as the terrain thread would, a tick and a pass of
/// terrain, then the keeper's turns until it has taken all it was handed.
fn tick(running: *Server, counters: *[3]u64, index: usize) !void {
    const chunks = running.simulation.get(vanilla.WorldBlocks).deps.chunks;
    while (try chunks.generation.processBatch(running.io) != 0) try chunks.poll();
    try chunks.poll();
    try server.advance(running.simulation, running.service, running.handles, running.payloads[index % 2], .idle, &counters[0], &counters[1], &counters[2]);
    try running.terrain.poll();
    while (running.keeper.step(64)) {}
    try running.keeper.check();
}

/// Ticks until every item is in memory and takes its turns: nothing ticks in a column before the
/// blocks around it are, which come a row a tick. How many ticks that took.
fn untilRunning(running: *Server, counters: *[3]u64, ids: []const entities.Id) !usize {
    const all = running.simulation.get(entities.Entities);
    var index: usize = 0;
    while (for (ids) |id| {
        const at = all.directory.slotOf(id) orelse break true;
        if (!all.runs(at)) break true;
    } else false) : (index += 1) {
        if (index == 400) return error.ItemsNeverRan;
        try tick(running, counters, index);
    }
    return index;
}

test "a stop anchors still items at its tick, and a restart takes none of their still ticks" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var counters: [3]u64 = @splat(0);
    var ids: [count]entities.Id = undefined;
    var ages: [count]i32 = undefined;
    var bodies: [count]entities.Body = undefined;
    var stop: u64 = undefined;
    {
        var running: Server = undefined;
        try running.open(allocator, io, setup, 1, .idle, path, .fresh, false);
        defer running.close();
        const simulation = running.simulation;
        try tick(&running, &counters, 0);
        const items = simulation.get(ItemEntities);
        const cobblestone = try simulation.get(vanilla.Items).define("minecraft:cobblestone");
        var requests: [count]ItemEntities.Spawn = undefined;
        // Apart, so none merge, and where the player never picks them up.
        for (&requests, 0..) |*request, at| request.* = .{
            .world = try simulation.get(fuzz.players.players.Players).spawnWorld(),
            .position = .{ 8.5 + 3 * @as(f64, @floatFromInt(at)), 67, 14.5 },
            .stack = .{ .item = cobblestone, .count = 1 },
            .metadata = .{ .pickup_delay = 32767 },
        };
        try items.createMany(&requests, &ids);
        _ = try untilRunning(&running, &counters, &ids);
        // They land and lie still: their rows stand for the ticks since.
        for (0..120) |index| try tick(&running, &counters, index);
        stop = simulation.completed_tick;
        const all = simulation.get(entities.Entities);
        for (ids, &ages, &bodies) |id, *age, *body| {
            const at = all.directory.slotOf(id).?;
            try std.testing.expect(items.isStill(at));
            var record: ItemEntities.Kept.Record = undefined;
            try std.testing.expect(try ItemEntities.Kept.fetch(items.table, id, all.stored(at).*, &record));
            try std.testing.expect(try ItemEntities.Kept.stillTicks(&record, &all.store_runs, stop + 1) > 50);
            age.* = (try items.get(id)).age;
            body.* = (try all.getById(id)).?;
        }
    }
    var restarted: Server = undefined;
    // Its player placed as before, in the world from the first tick, as a host joining would be.
    try restarted.open(allocator, io, setup, 1, .idle, path, .fresh, false);
    defer restarted.close();
    const simulation = restarted.simulation;
    try std.testing.expectEqual(stop, simulation.completed_tick);
    const items = simulation.get(ItemEntities);
    // Anchored at the stop: a fresh start takes none of their still ticks.
    for (ids, bodies) |id, body| {
        var record: ItemEntities.Kept.Record = undefined;
        const column = entities.space.columnOf(body.world, body.position);
        try std.testing.expect(try ItemEntities.Kept.fetch(items.table, id, .{ .column = column }, &record));
        try std.testing.expectEqual(@as(u64, 0), try ItemEntities.Kept.stillTicks(&record, &simulation.get(entities.Entities).store_runs, stop + 1));
    }
    // Their columns come back as the player's view does. Loaded, an item takes only the still
    // ticks this binary ran since the stop, never those it lay through before it.
    const waited = try untilRunning(&restarted, &counters, &ids);
    const all = simulation.get(entities.Entities);
    for (ids, ages, bodies) |id, age, body| {
        const taken = (try items.get(id)).age - age;
        try std.testing.expect(taken >= 0 and taken <= waited);
        try std.testing.expectEqual(body.position, (try all.getById(id)).?.position);
    }
}

/// Items that lay still until their server ended, and what each was then.
const Left = struct {
    ids: [count]entities.Id = undefined,
    ages: [count]i32 = undefined,
    bodies: [count]entities.Body = undefined,
    /// The last tick the server committed.
    tick: u64 = undefined,
};

/// A server that makes items, lets them lie still past their rows' writing, and stops or crashes.
fn leaveStill(allocator: std.mem.Allocator, io: std.Io, counters: *[3]u64, end: enum { stop, crash }) !Left {
    var left: Left = .{};
    var running: Server = undefined;
    try running.open(allocator, io, setup, 1, .idle, path, .fresh, false);
    errdefer running.crash();
    const simulation = running.simulation;
    try tick(&running, counters, 0);
    const items = simulation.get(ItemEntities);
    const cobblestone = try simulation.get(vanilla.Items).define("minecraft:cobblestone");
    var requests: [count]ItemEntities.Spawn = undefined;
    for (&requests, 0..) |*request, at| request.* = .{
        .world = try simulation.get(fuzz.players.players.Players).spawnWorld(),
        .position = .{ 8.5 + 3 * @as(f64, @floatFromInt(at)), 67, 14.5 },
        .stack = .{ .item = cobblestone, .count = 1 },
        .metadata = .{ .pickup_delay = 32767 },
    };
    try items.createMany(&requests, &left.ids);
    _ = try untilRunning(&running, counters, &left.ids);
    for (0..120) |index| try tick(&running, counters, index);
    left.tick = simulation.completed_tick;
    const all = simulation.get(entities.Entities);
    for (left.ids, &left.ages, &left.bodies) |id, *age, *body| {
        const at = all.directory.slotOf(id).?;
        try std.testing.expect(items.isStill(at));
        // Their rows were written well before the end, and stand for the still ticks since.
        var record: ItemEntities.Kept.Record = undefined;
        try std.testing.expect(try ItemEntities.Kept.fetch(items.table, id, all.stored(at).*, &record));
        try std.testing.expect(try ItemEntities.Kept.stillTicks(&record, &all.store_runs, left.tick + 1) > 50);
        age.* = (try items.get(id)).age;
        body.* = (try all.getById(id)).?;
    }
    switch (end) {
        .stop => running.close(),
        .crash => running.crash(),
    }
    return left;
}

/// A server no player joins, which never brings the items' columns into memory, run for more ticks
/// than any rows stand for, and stopped.
fn runAway(allocator: std.mem.Allocator, io: std.Io, counters: *[3]u64, left: *const Left) !void {
    var running: Server = undefined;
    try running.open(allocator, io, setup, 0, .idle, path, .fresh, false);
    errdefer running.crash();
    for (0..ItemEntities.lifetime + 1) |index| try tick(&running, counters, index);
    const all = running.simulation.get(entities.Entities);
    for (left.ids) |id| try std.testing.expect(all.directory.slotOf(id) == null);
    running.close();
}

/// A server a player joins next to the items: each takes the still ticks its rows stood for when its
/// server ended and the ticks since it came back, none of those it lay out of memory through.
fn comeBack(allocator: std.mem.Allocator, io: std.Io, counters: *[3]u64, left: *const Left) !void {
    var running: Server = undefined;
    try running.open(allocator, io, setup, 1, .idle, path, .fresh, false);
    errdefer running.crash();
    const waited = try untilRunning(&running, counters, &left.ids);
    const items = running.simulation.get(ItemEntities);
    const all = running.simulation.get(entities.Entities);
    for (left.ids, left.ages, left.bodies) |id, age, body| {
        const taken = (try items.get(id)).age - age;
        try std.testing.expect(taken >= 0 and taken <= waited);
        try std.testing.expectEqual(body.position, (try all.getById(id)).?.position);
    }
    running.close();
}

test "rows of a run that stopped stand for none of the ticks their items lay out of memory" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 2 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var counters: [3]u64 = @splat(0);
    const left = try leaveStill(allocator, io, &counters, .stop);
    try runAway(allocator, io, &counters, &left);
    try comeBack(allocator, io, &counters, &left);
}

test "rows of a run that crashed stand for its still ticks up to the crash and none after" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 3 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var counters: [3]u64 = @splat(0);
    const left = try leaveStill(allocator, io, &counters, .crash);
    try runAway(allocator, io, &counters, &left);
    // As old as they were at the crash, though their rows were written before it.
    try comeBack(allocator, io, &counters, &left);
}

test "a server nobody joins has no work for terrain, however much land it holds" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 4 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var counters: [3]u64 = @splat(0);
    {
        // The land around a player is made and kept.
        var running: Server = undefined;
        try running.open(allocator, io, setup, 1, .idle, path, .fresh, false);
        errdefer running.crash();
        for (0..100) |index| try tick(&running, &counters, index);
        running.close();
    }
    var running: Server = undefined;
    try running.open(allocator, io, setup, 0, .idle, path, .fresh, false);
    defer running.close();
    for (0..20) |index| {
        try server.advance(running.simulation, running.service, running.handles, running.payloads[index % 2], .idle, &counters[0], &counters[1], &counters[2]);
        for (std.enums.values(@TypeOf(running.terrain).Step)) |which| {
            // The first tick begins what a server has begun once.
            const worked = try running.terrain.step(which);
            try std.testing.expect(!worked or index == 0);
        }
        while (running.keeper.step(64)) {}
        try running.keeper.check();
    }
}
