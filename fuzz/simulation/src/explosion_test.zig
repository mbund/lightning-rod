//! An explosion on a server whose store failed under it, as a kernel that dies fails it: on the
//! simulation the fuzzer runs and a simulated disk.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const Server = fuzz.Server;
const server = fuzz.server;
const vanilla = fuzz.vanilla;
const entities = fuzz.entities;
const DeterministicIo = @import("lightning_rod").storage.system.DeterministicIo;

/// The crash fuzzer's view, one thread, the keeper stepped after each tick, the store on the
/// simulated disk.
const setup: server.Setup = .{ .view_distance = 8, .simulation_distance = 7, .stream = true, .stepped = true };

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

const Position = @FieldType(vanilla.BlockEdit, "position");
const Inventories = @typeInfo(@FieldType(vanilla.ItemEntities.Dependencies, "inventories")).pointer.child;

/// A block whose breaking fails the store the explosion's drops are kept in, as a kernel that dies
/// under the server fails it: after every drop is gathered, before any is made.
const Failing = struct {
    inventories: *Inventories,

    fn exploded(context: *anyopaque, _: u32, _: Position, _: u16, _: ?u128) anyerror!void {
        const self: *Failing = @ptrCast(@alignCast(context));
        self.inventories.cache.failed = true;
    }
};

test "an explosion whose drops meet a failed store fails, its blocks let go once" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    var counters: [3]u64 = @splat(0);
    var running: Server = undefined;
    try running.open(allocator, deterministic.io(), setup, 1, .idle, "explosion/world", .fresh, false);
    // A failed store is thrown away as a crash would: closing would commit what failed.
    var failed = false;
    defer if (failed) running.crash() else running.close();
    const simulation = running.simulation;
    const blocks = simulation.get(vanilla.WorldBlocks);
    const all = simulation.get(entities.Entities);
    const world = try simulation.get(fuzz.players.players.Players).spawnWorld();
    var failing: Failing = .{ .inventories = simulation.get(vanilla.ItemEntities).deps.inventories };
    try simulation.get(vanilla.Explosions).registerExploded(&.{"minecraft:sponge"}, .{ .context = &failing, .run = Failing.exploded }, true);
    // TNT on a fuse no run reaches marks when the column beside the player ticks its entities.
    const tnt = simulation.get(vanilla.Tnt);
    const probe = try tnt.spawn(.{ .world = world, .position = .{ 16.5, fuzz.explorer.ground + 1, 8.5 }, .fuse = std.math.maxInt(i16) });
    var index: usize = 0;
    while (!all.runs(all.directory.slotOf(probe).?)) : (index += 1) {
        if (index == 400) return error.TntNeverRan;
        try tick(&running, &counters, index);
    }
    const ground: Position = .{ .x = 20, .y = fuzz.explorer.ground, .z = 8 };
    const sponge: Position = .{ .x = 21, .y = fuzz.explorer.ground + 1, .z = 8 };
    try blocks.set(world, &.{.{ .position = sponge, .state = @intCast(fuzz.game_data.registry.blockStateId("minecraft:sponge").?) }}, .{});
    const air = fuzz.game_data.registry.block_air_default_state;
    try std.testing.expect((try blocks.read(1, world, .{ground}))[0] != air);
    // TNT's explosion beside the sponge, as PrimedTnt.explode asks it: the ground and the sponge
    // go, and the drops meet the store the sponge failed.
    failed = true;
    const explosions = simulation.get(vanilla.Explosions);
    try std.testing.expectError(error.FailedTransaction, explosions.explode(.{ .world = world, .center = .{ 20.5, fuzz.explorer.ground + 1.06125, 8.5 }, .radius = 4, .interaction = .destroy }));
    try std.testing.expect(failing.inventories.cache.failed);
    try std.testing.expectEqual(air, (try blocks.read(1, world, .{ground}))[0]);
    try std.testing.expectEqual(air, (try blocks.read(1, world, .{sponge}))[0]);
    // The run of blocks the explosion held is over, let go once.
    try std.testing.expectEqual(0, blocks.held);
}
