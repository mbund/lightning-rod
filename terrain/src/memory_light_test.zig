const std = @import("std");
const lightning_rod = @import("lightning_rod");
const chunks = @import("chunks");
const game_data = @import("game_data");
const lighting = @import("lighting");
const metrics = @import("metrics");
const records = @import("records");
const storage = @import("storage");
const worlds = @import("worlds");
const Domains = @import("domains").domains.Domains;
const none = @import("domains").domains.none;
const Players = @import("players").players.Players;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const lighting_module = @import("lighting.zig");
const memory_light = @import("memory_light.zig");
const test_blocks = @import("test_blocks.zig");
const Lighting = lighting_module.Lighting;
const Workspace = lighting_module.Workspace;

const testing = std.testing;

/// A world of three sections over a floor of stone, a player in it, and a terrain thread played here.
const Fixture = struct {
    const count = 3;
    const Ground = struct {
        stone: u16,

        fn read(self: *Ground, _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(if (request.section.y == 0) self.stone else 0, request.output);
        }
    };

    deterministic: storage.system.DeterministicIo,
    arena: std.heap.ArenaAllocator,
    registry: metrics.Registry,
    database: storage.Store,
    terrain: *chunks.Chunks,
    dimension: worlds.Worlds.Dimension,
    players: Players,
    /// As many players as the many-player test places, the rest of the tests placing the first.
    records: [16]Players.Player = @splat(.{}),
    domains: *Domains,
    blocks: *WorldBlocks,
    digests: lightning_rod.Digests = .{},
    inputs: lightning_rod.Inputs = .{},
    service: *Lighting,
    reference: *Workspace,
    ground: Ground,
    commits: u64 = 0,
    /// Columns whose changed light the sink took, and what of it, by layer.
    patched: usize = 0,
    taken: [2]u32 = .{ 0, 0 },
    unlit: usize = 0,
    /// Columns the sink refuses before it takes any, as a full mail does.
    refusals: usize = 0,
    /// Whether the terrain thread prepares the tiles the tick waits on for light.
    producing: bool = true,
    /// Columns whose frames were made from the light handed as they went, since last emptied.
    handed: [256]chunks.Light.Column = undefined,
    handed_count: usize = 0,
    /// Whether the terrain thread makes frames from handed light as it comes.
    baking: bool = true,

    fn init(self: *Fixture, patch_steps: u64) !void {
        self.* = .{ .deterministic = try .init(testing.allocator, .{}), .arena = .init(testing.allocator), .registry = undefined, .database = undefined, .terrain = undefined, .dimension = undefined, .players = undefined, .domains = undefined, .blocks = undefined, .service = undefined, .reference = undefined, .ground = undefined };
        const allocator = self.arena.allocator();
        const io = self.deterministic.io();
        self.registry = try metrics.Registry.init(testing.allocator, io, .{ .enabled = false });
        self.database = try storage.Store.init(testing.allocator, io, .{ .path = "memory-light", .io_mode = .standard });
        self.terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 1, .cache_sections = 160 }, .{
            .metrics = &self.registry,
            .storage = try self.database.openSpace("chunks"),
            .record_workspaces = try records.Workspaces.init(allocator, io, .{}),
        });
        self.ground = .{ .stone = @intCast(game_data.registry.blockStateId("minecraft:stone").?) };
        self.terrain.setSource(chunks.Source.init(&self.ground, Ground.read));
        const catalog = try worlds.Worlds.allocate(allocator, .{});
        self.dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = count, .skylight = true };
        std.debug.assert(try catalog.create(.{ .name = "test:lit", .dimension = self.dimension }) == 0);
        self.players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = 0, .records = &self.records, .dig_handlers = &.{} };
        try self.players.initIndexes(allocator);
        self.domains = try Domains.init(allocator, .{ .forced = 1 }, .{ .players = &self.players });
        self.blocks = try WorldBlocks.init(allocator, .{ .memory = 24 * 1024 * 1024, .loads = 8, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = self.terrain, .domains = self.domains, .worlds = catalog, .digests = &self.digests, .inputs = &self.inputs });
        const properties = try test_blocks.vanilla(allocator);
        self.service = try Lighting.init(allocator, .{ .chunk_sections = 48, .patch_cells = 1 << 18, .patch_steps = patch_steps }, .{ .metrics = &self.registry, .blocks = properties, .chunks = self.terrain, .worlds = catalog, .world_blocks = self.blocks });
        self.service.setSink(.{ .context = self, .patched = onPatched, .unlit = onUnlit });
        self.reference = try Workspace.init(allocator, try self.terrain.client(.{ .name = "reference", .sections = 48 }), properties.light);
    }

    fn deinit(self: *Fixture) void {
        self.database.deinit();
        self.registry.deinit();
        self.arena.deinit();
        self.deterministic.deinit();
    }

    fn onPatched(raw: *anyopaque, _: u32, _: i32, _: i32, sections: [2]u32, _: [4]u32, _: bool) bool {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        if (self.refusals > 0) {
            self.refusals -= 1;
            return false;
        }
        self.patched += 1;
        self.taken[0] |= sections[0];
        self.taken[1] |= sections[1];
        return true;
    }

    fn onUnlit(raw: *anyopaque, _: u32, _: i32, _: i32) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.unlit += 1;
    }

    fn memory(self: *Fixture) *memory_light.MemoryLight {
        return self.service.memory.?;
    }

    fn place(self: *Fixture, x: i32, z: i32) void {
        self.placePlayer(0, x, z);
    }

    fn placePlayer(self: *Fixture, slot: u32, x: i32, z: i32) void {
        self.domains.simulation.move(slot, .{ .world = 0, .x = x, .z = z, .radius = 1 });
    }

    /// A tick, then what the terrain thread does before the next.
    fn tick(self: *Fixture) !void {
        self.domains.update();
        try self.blocks.tick();
        self.service.finishTick();
        for (0..8) |_| {
            _ = try self.terrain.generation.processBatch(self.database.io);
            try self.terrain.poll();
            _ = self.service.readColumns();
        }
        if (self.baking) try self.bakeHanded();
        if (self.producing) try self.prepareWaiting();
    }

    /// Makes frames from the light handed as columns went, as the producer does before any tile.
    fn bakeHanded(self: *Fixture) !void {
        for (0..1024) |_| switch (try self.service.copyHanded()) {
            .none => return,
            .waiting => {
                while (try self.terrain.generation.processOne(self.database.io)) {}
                try self.terrain.poll();
            },
            .dropped => {},
            .copied => if ((try self.service.publishHeld()).?.handed) |baked| if (baked.kept and self.handed_count < self.handed.len) {
                self.handed[self.handed_count] = baked.column;
                self.handed_count += 1;
            },
        };
        return error.TestHandedDidNotSettle;
    }

    /// Checks every frame made from handed light equals the one its tile solves. Answers how many.
    fn expectHandedSolved(self: *Fixture, allocator: std.mem.Allocator, read: *chunks.Light.Workspace) !usize {
        // Read first: a solve keeps the frames of every column of its tile.
        const made = try allocator.alloc([]const u8, self.handed_count);
        for (made, self.handed[0..self.handed_count]) |*bytes, column| bytes.* = try allocator.dupe(u8, try self.frameOf(read, column.x, column.z));
        for (made, self.handed[0..self.handed_count]) |bytes, column| {
            try testing.expect(try self.bake(column.x, column.z));
            const solved = try self.frameOf(read, column.x, column.z);
            try testing.expectEqual(try chunks.Light.Prefix.revisions(solved), try chunks.Light.Prefix.revisions(bytes));
            try testing.expectEqualSlices(u8, solved, bytes);
        }
        return self.handed_count;
    }

    /// The bytes of the frame kept for a column, in the workspace given.
    fn frameOf(self: *Fixture, workspace: *chunks.Light.Workspace, x: i32, z: i32) ![]const u8 {
        var frames: [1]?[]const u8 = undefined;
        var complete: [1]bool = undefined;
        var clean: [1]bool = undefined;
        var batch: chunks.Light.FrameBatch = .{ .bytes = workspace.raw, .frames = &frames, .complete = &complete, .clean = &clean };
        try self.terrain.lightFrames(&.{.{ .column = .{ .world = 0, .x = x, .z = z }, .minimum = 0, .count = count }}, &batch);
        return frames[0] orelse error.TestMissingFrame;
    }

    /// Prepares the tiles the tick waits on for light, as the producer does first. They are read
    /// again at the next tick.
    fn prepareWaiting(self: *Fixture) !void {
        for (0..64) |_| {
            const waiting = (try self.service.waitingTile()) orelse return;
            _ = try self.bake(waiting.x, waiting.z);
        }
        return error.TestTilesDidNotSettle;
    }

    /// Ticks until nothing is asked for, on its way or waiting.
    fn settle(self: *Fixture) !void {
        for (0..800) |_| {
            try self.tick();
            if (self.service.memoryIdle() and self.allThere()) return;
        }
        return error.TestLightDidNotSettle;
    }

    fn allThere(self: *Fixture) bool {
        var rows = self.domains.simulation.iterator(.readable);
        while (rows.next()) |change| if (!self.blocks.thereRow(change.row) or !self.memory().light.isLit(change.row)) return false;
        return true;
    }

    fn checkpoint(self: *Fixture) !void {
        try self.terrain.checkpoint(try self.database.openSpace("chunks"));
        self.commits += 1;
        try self.database.waitDurable(try self.database.commit(self.commits));
    }

    fn solve(self: *Fixture, workspace: *Workspace, x: i32, z: i32) !void {
        for (0..256) |_| {
            if (try workspace.prepare(self.terrain, 0, x, z, self.dimension, 0)) return;
            while (try self.terrain.generation.processOne(self.database.io)) {}
            try self.terrain.poll();
        }
        return error.TestSolveDidNotFinish;
    }

    /// Prepares the tile of a column and keeps its frames, as the producer does. Answers whether
    /// they were kept.
    fn bake(self: *Fixture, x: i32, z: i32) !bool {
        for (0..256) |_| {
            switch (try self.service.prepareTile(0, x - @mod(x, lighting_module.tile), z - @mod(z, lighting_module.tile), self.dimension, .{})) {
                .kept => return true,
                .dirty => return false,
                .pending, .generating => {},
            }
            while (try self.terrain.generation.processOne(self.database.io)) {}
            try self.terrain.poll();
        }
        return error.TestSolveDidNotFinish;
    }

    fn expectExact(self: *Fixture, x: i32, z: i32) !void {
        try self.solve(self.reference, x, z);
        var held: memory_light.Sections = .{};
        try testing.expect(self.service.storedLight(0, x, z, &held));
        var truth: [2048]u8 = undefined;
        inline for (.{ lighting.Layer.block, lighting.Layer.sky }, 0..) |layer, index| for (0..count + 2) |section| {
            self.reference.engine.packSection(layer, self.reference.targetSection(section), &truth);
            const same = switch (held.light[index][section]) {
                .dense => |levels| std.mem.eql(u8, &truth, levels),
                .uniform => |value| std.mem.allEqual(u8, &truth, @as(u8, value) * 17),
            };
            if (same) continue;
            std.debug.print("light differs column={d},{d} layer={d} section={d}\n", .{ x, z, index, section });
            return error.TestUnexpectedResult;
        };
    }

    /// Every column lit must be exact. Answers how many there were.
    fn expectAllExact(self: *Fixture) !usize {
        var seen: usize = 0;
        var rows = self.domains.simulation.iterator(.readable);
        while (rows.next()) |change| {
            if (!self.memory().light.isLit(change.row)) continue;
            try self.expectExact(change.column.x, change.column.z);
            seen += 1;
        }
        return seen;
    }
};

fn state(name: []const u8) u16 {
    return @intCast(game_data.registry.blockStateId(name).?);
}

test "light in memory is the blocks' through edits, saves, baked frames and columns coming and going" {
    // Some columns come back before those beside them went, with the light they went with.
    for ([_]u64{ 1, 2, 3 }) |seed| {
        var fixture: Fixture = undefined;
        try fixture.init(1 << 15);
        defer fixture.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const kinds = [_]u16{ 0, state("minecraft:stone"), state("minecraft:glowstone"), state("minecraft:oak_leaves[distance=7,persistent=false,waterlogged=false]"), state("minecraft:torch"), state("minecraft:oak_slab[type=bottom,waterlogged=false]"), state("minecraft:water[level=0]") };
        var at: [2]i32 = .{ 0, 0 };
        fixture.place(0, 0);
        try fixture.settle();
        try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
        for (0..24) |_| {
            for (0..random.uintLessThan(usize, 12)) |_| {
                // Some beyond what is in memory.
                const x = at[0] * 16 + random.intRangeAtMost(i32, -72, 87);
                const z = at[1] * 16 + random.intRangeAtMost(i32, -72, 87);
                try fixture.terrain.setBlock(0, .{ .x = x, .y = random.intRangeAtMost(i32, 8, 40), .z = z }, kinds[random.uintLessThan(usize, kinds.len)]);
            }
            switch (random.uintLessThan(u8, 8)) {
                0 => try fixture.checkpoint(),
                1 => _ = try fixture.bake(at[0] + random.intRangeAtMost(i32, -3, 3), at[1] + random.intRangeAtMost(i32, -3, 3)),
                2 => {
                    for (&at) |*axis| axis.* += random.intRangeAtMost(i32, -2, 2);
                    fixture.place(at[0], at[1]);
                },
                else => {},
            }
            // Sometimes the next edits come before these are done with.
            if (random.boolean()) {
                try fixture.tick();
                continue;
            }
            try fixture.settle();
            try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
        }
        try fixture.settle();
        try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
        try testing.expect(fixture.patched > 10);
        // Nobody left, no light is kept.
        fixture.domains.simulation.move(0, null);
        for (0..40) |_| try fixture.tick();
        try testing.expectEqual(@as(usize, 0), fixture.memory().light.dense.values.len);
    }
}

test "patched light the sink has no room for waits, and comes whole with what changed since" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    const unlit = fixture.unlit;
    const patched = fixture.patched;
    // The sink refuses every column for two ticks: nothing is offered past the first refusal.
    fixture.refusals = 2;
    fixture.taken = .{ 0, 0 };
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    try fixture.tick();
    try testing.expectEqual(patched, fixture.patched);
    try testing.expectEqual(@as(usize, 1), fixture.refusals);
    try testing.expect(!fixture.service.memoryIdle());
    // Another edit while it waits: its light comes with the first.
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 40, .z = 8 }, state("minecraft:glowstone"));
    try fixture.tick();
    try testing.expectEqual(patched, fixture.patched);
    try fixture.tick();
    try testing.expect(fixture.patched > patched);
    // Both edits' sections of the edited column, in one offer, and never lost to a solve.
    try testing.expect(fixture.taken[0] & (1 << 2) != 0 and fixture.taken[0] & (1 << 3) != 0);
    try testing.expectEqual(unlit, fixture.unlit);
    try fixture.settle();
    try testing.expect(fixture.service.memoryIdle());
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "a frame made from the light a column had as it went equals one solved from its blocks" {
    var compared: usize = 0;
    var asked: usize = 0;
    for ([_]u64{ 1, 2, 3, 4 }) |seed| {
        var fixture: Fixture = undefined;
        try fixture.init(1 << 15);
        defer fixture.deinit();
        const allocator = fixture.arena.allocator();
        var read = try chunks.Light.Workspace.init(allocator);
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const kinds = [_]u16{ 0, state("minecraft:stone"), state("minecraft:glowstone"), state("minecraft:oak_leaves[distance=7,persistent=false,waterlogged=false]"), state("minecraft:torch"), state("minecraft:oak_slab[type=bottom,waterlogged=false]"), state("minecraft:water[level=0]") };
        var at: [2]i32 = .{ 0, 0 };
        fixture.place(0, 0);
        try fixture.settle();
        for (0..12) |_| {
            // As gameplay sets them, some where nothing is in memory.
            for (0..random.intRangeAtMost(usize, 1, 16)) |_| {
                const x = at[0] * 16 + random.intRangeAtMost(i32, -56, 71);
                const z = at[1] * 16 + random.intRangeAtMost(i32, -56, 71);
                try fixture.blocks.set(0, &.{.{ .position = .{ .x = x, .y = random.intRangeAtMost(i32, 8, 40), .z = z }, .state = kinds[random.uintLessThan(usize, kinds.len)] }}, .{});
            }
            try fixture.settle();
            for (&at) |*axis| axis.* += random.intRangeAtMost(i32, -4, 4);
            fixture.place(at[0], at[1]);
            fixture.handed_count = 0;
            // Sometimes edits come between light handed and its frame made: it is let go.
            if (random.boolean()) {
                fixture.baking = false;
                try fixture.tick();
                for (0..random.intRangeAtMost(usize, 1, 8)) |_| {
                    const x = at[0] * 16 + random.intRangeAtMost(i32, -120, 135);
                    const z = at[1] * 16 + random.intRangeAtMost(i32, -120, 135);
                    try fixture.blocks.set(0, &.{.{ .position = .{ .x = x, .y = random.intRangeAtMost(i32, 8, 40), .z = z }, .state = kinds[random.uintLessThan(usize, kinds.len)] }}, .{});
                }
                fixture.baking = true;
            }
            try fixture.settle();
            compared += try fixture.expectHandedSolved(allocator, &read);
            // A read that found no frame asks for one made from the light in memory as it is now.
            fixture.handed_count = 0;
            var keys: [3]memory_light.Key = undefined;
            for (&keys) |*key| {
                key.* = .{ .world = 0, .x = at[0] + random.intRangeAtMost(i32, -1, 1), .z = at[1] + random.intRangeAtMost(i32, -1, 1) };
                _ = fixture.memory().askFrame(key.*);
            }
            try expectAwaitedListed(allocator, fixture.memory(), &keys);
            try fixture.settle();
            asked += try fixture.expectHandedSolved(allocator, &read);
        }
    }
    try testing.expect(compared > 0 and asked > 0);
}

test "the light of columns many players' edits left frames stale goes to frames once quiet, none solved, and none again as they all leave" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();
    var read = try chunks.Light.Workspace.init(allocator);
    const players = fixture.records.len;
    try testing.expect(players >= 16);
    // Apart, each in its own columns.
    for (0..players) |slot| fixture.placePlayer(@intCast(slot), @intCast(slot * 10), 0);
    try fixture.settle();
    // Every column the simulation reads ticks, its blocks and light here, as the pool has room.
    try testing.expectEqual(players * 49, fixture.domains.simulation.count());
    try testing.expectEqual(fixture.domains.simulation.count(), fixture.memory().light.lit);
    try testing.expectEqual(@as(u64, 0), fixture.memory().ticking.short_ticks);
    // A section first written changes what the frames beside it read: each is written once
    // before, as a world's sections are.
    for (0..players) |slot| {
        const x: i32 = @intCast(slot * 10 * 16 + 8);
        try fixture.blocks.set(0, &.{.{ .position = .{ .x = x, .y = 20, .z = 8 }, .state = state("minecraft:stone") }}, .{});
    }
    try fixture.settle();
    // Each lights the middle of its column, which leaves the frames of the nine around it stale.
    fixture.handed_count = 0;
    const handed = fixture.memory().counters.handed;
    const spliced = fixture.service.frames_spliced;
    for (0..players) |slot| {
        const x: i32 = @intCast(slot * 10 * 16 + 8);
        try fixture.blocks.set(0, &.{.{ .position = .{ .x = x, .y = 20, .z = 8 }, .state = state("minecraft:glowstone") }}, .{});
    }
    try fixture.settle();
    try testing.expectEqual(players * 49, try fixture.expectAllExact());
    const counters = fixture.memory().counters;
    try testing.expectEqual(@as(u64, 0), counters.slots_full);
    try testing.expectEqual(@as(u64, 0), counters.memory_full);
    try testing.expect(counters.handed - handed >= players * 9);
    // The frame of every column around an edit was made from the light it had once quiet, not
    // solved.
    for (0..players) |slot| for (0..9) |index| {
        const x: i32 = @as(i32, @intCast(slot * 10 + index % 3)) - 1;
        const z: i32 = @as(i32, @intCast(index / 3)) - 1;
        for (fixture.handed[0..fixture.handed_count]) |column| {
            if (column.x == x and column.z == z) break;
        } else {
            std.debug.print("no frame made from handed light column={d},{d}\n", .{ x, z });
            return error.TestUnexpectedResult;
        }
    };
    // The eight around each edit had only their light changed: their frames are the frames kept,
    // the light new, nothing baked. And each is the frame its tile solved from blocks makes.
    try testing.expect(fixture.service.frames_spliced - spliced >= players * 8);
    try testing.expect(try fixture.expectHandedSolved(allocator, &read) >= players * 9);
    // All of them go in one tick: their frames are made already, and stay those of their blocks.
    for (0..players) |slot| fixture.placePlayer(@intCast(slot), @intCast(slot * 10), 40);
    try fixture.settle();
    try testing.expectEqual(@as(u64, 0), fixture.memory().counters.slots_full);
    try testing.expectEqual(players * 49, try fixture.expectAllExact());
    for (0..players) |slot| for (0..9) |index| {
        const x: i32 = @as(i32, @intCast(slot * 10 + index % 3)) - 1;
        const z: i32 = @as(i32, @intCast(index / 3)) - 1;
        _ = try fixture.frameOf(&read, x, z);
    };
}

/// The columns listed as awaited are sorted, each awaited, and these keys listed when awaited.
fn expectAwaitedListed(allocator: std.mem.Allocator, memory: *memory_light.MemoryLight, keys: []const memory_light.Key) !void {
    const listed = memory.awaitedKeys(try allocator.alloc(memory_light.Key, memory.awaitedCapacity()));
    for (listed, 0..) |key, at| {
        try testing.expect(memory.awaited(key));
        if (at != 0) try testing.expectEqual(std.math.Order.lt, listed[at - 1].order(key));
    }
    for (keys) |key| try testing.expectEqual(memory.awaited(key), std.sort.binarySearch(memory_light.Key, listed, key, memory_light.Key.order) != null);
}

/// Every light section of a column, both layers, as levels.
const ColumnLight = [2][count_sections][2048]u8;
const count_sections = Fixture.count + 2;

/// The light memory holds for a column.
fn heldLight(fixture: *Fixture, x: i32, z: i32, output: *ColumnLight) !void {
    var held: memory_light.Sections = .{};
    try testing.expect(fixture.service.storedLight(0, x, z, &held));
    for (output, held.light) |*layer, sections| for (layer, sections[0..count_sections]) |*levels, section| switch (section) {
        .dense => |bytes| levels.* = bytes.*,
        .uniform => |value| @memset(levels, @as(u8, value) * 17),
    };
}

/// A column's light solved from its blocks alone, in its tile's window.
fn solvedLight(fixture: *Fixture, x: i32, z: i32, output: *ColumnLight) !void {
    try fixture.solve(fixture.reference, x, z);
    inline for (.{ lighting.Layer.block, lighting.Layer.sky }, 0..) |layer, index| for (0..count_sections) |section| {
        fixture.reference.engine.packSection(layer, fixture.reference.targetSection(section), &output[index][section]);
    };
}

test "a column's light is its blocks' alone, whichever columns around it are in memory" {
    // The columns at x = 3: the edge of what a player at 0, 0 holds, the middle of what one at
    // 3, 0 does. Column 4 beside them is out of memory for the first.
    const targets = 7;
    const lights = try testing.allocator.alloc([targets]ColumnLight, 4);
    defer testing.allocator.free(lights);
    for ([_]u64{ 1, 2, 3 }) |seed| {
        // 0: edited held from 0, 0. 1: edited held from 3, 0. 2: edited held from 0, 0, then held
        // from 3, 0. 3: edited with nothing in memory and solved.
        for (lights, 0..) |*light, way| {
            var fixture: Fixture = undefined;
            try fixture.init(1 << 15);
            defer fixture.deinit();
            if (way != 3) {
                fixture.place(if (way == 1) 3 else 0, 0);
                try fixture.settle();
            }
            // The same blocks every way: sources, shade and water about the border of columns 3
            // and 4, as gameplay sets them.
            var prng: std.Random.DefaultPrng = .init(seed);
            const random = prng.random();
            const kinds = [_]u16{ 0, state("minecraft:stone"), state("minecraft:glowstone"), state("minecraft:oak_leaves[distance=7,persistent=false,waterlogged=false]"), state("minecraft:torch"), state("minecraft:oak_slab[type=bottom,waterlogged=false]"), state("minecraft:water[level=0]") };
            for (0..240) |_| {
                const x = random.intRangeAtMost(i32, 2 * 16, 5 * 16 - 1);
                const z = random.intRangeAtMost(i32, -4 * 16, 4 * 16 - 1);
                try fixture.blocks.set(0, &.{.{ .position = .{ .x = x, .y = random.intRangeAtMost(i32, 8, 40), .z = z }, .state = kinds[random.uintLessThan(usize, kinds.len)] }}, .{});
            }
            if (way == 2) {
                try fixture.settle();
                fixture.place(3, 0);
            }
            if (way != 3) try fixture.settle();
            for (light, 0..) |*column, at| {
                const z = @as(i32, @intCast(at)) - 3;
                if (way == 3) try solvedLight(&fixture, 3, z, column) else try heldLight(&fixture, 3, z, column);
            }
        }
        // The blocks light some of them.
        var glowing: usize = 0;
        for (lights[3]) |column| for (column[0]) |levels| {
            glowing += levels.len - std.mem.count(u8, &levels, &.{0});
        };
        try testing.expect(glowing > 0);
        for (lights[0..3], 0..) |light, way| for (light, lights[3], 0..) |column, solved, at| {
            for (column, solved, 0..) |layer, solved_layer, index| for (layer, solved_layer, 0..) |levels, solved_levels, section| {
                if (std.mem.eql(u8, &levels, &solved_levels)) continue;
                std.debug.print("seed {d} way {d}: light of column 3,{d} differs from its blocks' in layer {d} section {d}\n", .{ seed, way, @as(i32, @intCast(at)) - 3, index, section });
                return error.TestUnexpectedResult;
            };
        };
    }
}

test "a delivery for a column whose light is on its way waits for it, and its frame is of its blocks" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();
    var read = try chunks.Light.Workspace.init(allocator);
    // No tile is prepared: the light of every column in memory is on its way, and stays so.
    fixture.producing = false;
    fixture.place(0, 0);
    const key: memory_light.Key = .{ .world = 0, .x = 1, .z = -1 };
    var asked: usize = 0;
    for (0..16) |_| {
        try fixture.tick();
        const row = fixture.domains.simulation.find(.{ .world = key.world, .x = key.x, .z = key.z });
        if (row == none) continue;
        if (!fixture.domains.simulation.reachedRow(row, .readable)) continue;
        try testing.expect(!fixture.memory().light.isLit(row));
        // A delivery that found no frame is told it comes, never to solve the tile.
        try testing.expectEqual(memory_light.Coming.coming, fixture.memory().askFrame(key));
        try expectAwaitedListed(allocator, fixture.memory(), &.{key});
        asked += 1;
    }
    try testing.expect(asked > 8);
    // Its light comes, and the frame is made from it, as it is when the delivery reads again.
    fixture.producing = true;
    fixture.handed_count = 0;
    try fixture.settle();
    var found = false;
    for (fixture.handed[0..fixture.handed_count]) |column| found = found or (column.x == key.x and column.z == key.z);
    try testing.expect(found);
    try testing.expect(try fixture.expectHandedSolved(allocator, &read) > 0);
}

test "light that comes beside an edit whose patch was put off waits for the patch" {
    var fixture: Fixture = undefined;
    // One patch a tick: an edit behind others waits its turn.
    try fixture.init(1);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    // Walls of stone, but for a corridor at y = 20: from a lamp in column 3, 0 east into column
    // 4, 0, south along it, and west back into 3, 0, where walls part it from the lamp. Column 4
    // is out of memory yet.
    const stone = state("minecraft:stone");
    var placements: [12 * 9 * 3]@import("world_blocks").Edit = undefined;
    var count: usize = 0;
    for (19..22) |y| for (2..11) |z| for (56..68) |x| {
        placements[count] = .{ .position = .{ .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) }, .state = stone };
        count += 1;
    };
    try fixture.blocks.set(0, placements[0..count], .{});
    try fixture.settle();
    count = 0;
    for ([_][2]i32{ .{ 62, 4 }, .{ 63, 4 }, .{ 64, 4 }, .{ 64, 5 }, .{ 64, 6 }, .{ 64, 7 }, .{ 64, 8 }, .{ 63, 8 }, .{ 62, 8 }, .{ 61, 8 }, .{ 60, 8 }, .{ 59, 8 }, .{ 58, 8 } }) |cell| {
        placements[count] = .{ .position = .{ .x = cell[0], .y = 20, .z = cell[1] }, .state = 0 };
        count += 1;
    }
    placements[count] = .{ .position = .{ .x = 61, .y = 20, .z = 4 }, .state = state("minecraft:glowstone") };
    count += 1;
    try fixture.blocks.set(0, placements[0..count], .{});
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    // Column 4, 0 comes into memory, its tile not prepared: its light waits for it.
    fixture.producing = false;
    fixture.place(1, 0);
    for (0..8) |_| try fixture.tick();
    const beside = fixture.domains.simulation.find(.{ .world = 0, .x = 4, .z = 0 });
    const lamp = fixture.domains.simulation.find(.{ .world = 0, .x = 3, .z = 0 });
    try testing.expect(beside != none and lamp != none);
    try testing.expect(!fixture.memory().light.isLit(beside) and fixture.memory().light.isLit(lamp));
    // Edits in five columns far off, then the lamp put out: its patch waits five ticks, while the
    // tile of column 4, 0 is prepared, after the edit, and its light comes. Each lights only columns
    // in memory and lit, so each patch spends its tick and none is solved again.
    count = 0;
    for ([_][2]i32{ .{ -8, -24 }, .{ -8, 40 }, .{ 24, -24 }, .{ 24, 40 }, .{ -8, 8 } }) |at| {
        placements[count] = .{ .position = .{ .x = at[0], .y = 30, .z = at[1] }, .state = state("minecraft:glowstone") };
        count += 1;
    }
    placements[count] = .{ .position = .{ .x = 61, .y = 20, .z = 4 }, .state = stone };
    count += 1;
    try fixture.blocks.set(0, placements[0..count], .{});
    fixture.producing = true;
    var lit_before_patched = false;
    var put_off: usize = 0;
    for (0..6) |_| {
        try fixture.tick();
        const lamp_pending = fixture.memory().pending_counts[lamp] != 0;
        put_off += @intFromBool(lamp_pending);
        if (lamp_pending and fixture.memory().light.isLit(beside)) lit_before_patched = true;
    }
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    // The case is met: the lamp's patch was put off past the ticks its neighbour's light came in.
    try testing.expect(put_off >= 3 and !lit_before_patched);
}

test "light read before an edit near its column is loaded in the edit's tick, the edit patched over it" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    // The tiles column 4 reads are prepared before it comes, so its light is read at once.
    for ([_]i32{ -4, 0, 4 }) |z| try testing.expect(try fixture.bake(4, z));
    fixture.place(1, 0);
    // Ticks until its light is read, and waits for the next tick to take it.
    const beside = for (0..8) |_| {
        try fixture.tick();
        const row = fixture.domains.simulation.find(.{ .world = 0, .x = 4, .z = 0 });
        const batch = fixture.blocks.arrivals.batch;
        if (for (batch.all()) |arrival| {
            if (arrival.row == row and arrival.lit) break true;
        } else false) break row;
    } else return error.TestLightNeverRead;
    try testing.expect(beside != none and !fixture.memory().light.isLit(beside));
    // Its light is read, of the blocks before this edit beside it, set as a tick sets blocks.
    fixture.domains.update();
    try fixture.blocks.tick();
    try fixture.blocks.set(0, &.{.{ .position = .{ .x = 63, .y = 30, .z = 8 }, .state = state("minecraft:glowstone") }}, .{});
    fixture.service.finishTick();
    try testing.expect(fixture.memory().light.isLit(beside));
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "a tile the tick waits on is passed over while its window generates" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 20);
    defer fixture.deinit();
    fixture.producing = false;
    fixture.place(0, 0);
    fixture.placePlayer(1, 40, 0);
    for (0..16) |_| try fixture.tick();
    // Its blocks are here, those around its tile not: solving it asks for them.
    const first = (try fixture.service.waitingTile()) orelse return error.TestNothingWaits;
    for (0..8) |_| {
        if (try fixture.service.prepareTile(0, first.x, first.z, fixture.dimension, .{}) == .generating) break;
    } else return error.TestNotGenerating;
    const next = (try fixture.service.waitingTile()) orelse return error.TestNothingWaits;
    try testing.expect(!std.meta.eql(first, next));
    // Its turn comes back once they are.
    while (try fixture.terrain.generation.processOne(fixture.database.io)) {}
    try fixture.terrain.poll();
    try testing.expectEqual(first, (try fixture.service.waitingTile()).?);
}

/// Walls of stone, but for a corridor at y = 20: from a lamp's cell in column 3, 0 east into
/// column 4, 0, south along it, and west back into 3, 0, where walls part it from the lamp. The
/// lamp is lit if `lamp` is. Built with the player at 0, 0, so column 4 is out of memory.
fn buildCorridor(fixture: *Fixture, lamp: bool) !void {
    fixture.place(0, 0);
    try fixture.settle();
    const stone = state("minecraft:stone");
    var placements: [12 * 9 * 3]@import("world_blocks").Edit = undefined;
    var count: usize = 0;
    for (19..22) |y| for (2..11) |z| for (56..68) |x| {
        placements[count] = .{ .position = .{ .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) }, .state = stone };
        count += 1;
    };
    try fixture.blocks.set(0, placements[0..count], .{});
    try fixture.settle();
    count = 0;
    for ([_][2]i32{ .{ 61, 4 }, .{ 62, 4 }, .{ 63, 4 }, .{ 64, 4 }, .{ 64, 5 }, .{ 64, 6 }, .{ 64, 7 }, .{ 64, 8 }, .{ 63, 8 }, .{ 62, 8 }, .{ 61, 8 }, .{ 60, 8 }, .{ 59, 8 }, .{ 58, 8 } }) |cell| {
        placements[count] = .{ .position = .{ .x = cell[0], .y = 20, .z = cell[1] }, .state = 0 };
        count += 1;
    }
    if (lamp) {
        placements[0].state = state("minecraft:glowstone");
    }
    try fixture.blocks.set(0, placements[0..count], .{});
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

/// Brings column 4, 0 and those beyond it into memory with no tile prepared, so their light does
/// not come. Answers the rows of columns 3, 0 and 4, 0.
fn bringUnlit(fixture: *Fixture) ![2]u32 {
    fixture.producing = false;
    fixture.place(2, 0);
    for (0..8) |_| try fixture.tick();
    const lamp = fixture.domains.simulation.find(.{ .world = 0, .x = 3, .z = 0 });
    const beside = fixture.domains.simulation.find(.{ .world = 0, .x = 4, .z = 0 });
    try testing.expect(beside != none and lamp != none);
    try testing.expect(fixture.blocks.thereRow(beside) and !fixture.memory().light.isLit(beside) and fixture.memory().light.isLit(lamp));
    return .{ lamp, beside };
}

test "a relight is solved on the tick from the blocks in memory, exact where light leaves and comes back" {
    // The lamp put out, then lit: the edit's patch reaches column 4, 0, which has no light, so the
    // columns around the lamp are solved again, with the light the corridor brings back into 3, 0.
    for ([_]bool{ true, false }) |lit_before| {
        var fixture: Fixture = undefined;
        try fixture.init(1 << 15);
        defer fixture.deinit();
        try buildCorridor(&fixture, lit_before);
        const rows = try bringUnlit(&fixture);
        const solved = fixture.service.tiles_solved;
        const relit = fixture.memory().counters.solved;
        const lamp = if (lit_before) state("minecraft:stone") else state("minecraft:glowstone");
        try fixture.blocks.set(0, &.{.{ .position = .{ .x = 61, .y = 20, .z = 4 }, .state = lamp }}, .{});
        try fixture.tick();
        // Solved in the tick of the edit, with no tile prepared: the column that had no light has
        // it, and the nine around the lamp are their blocks'.
        try testing.expectEqual(relit + 1, fixture.memory().counters.solved);
        try testing.expectEqual(solved, fixture.service.tiles_solved);
        try testing.expect(fixture.memory().light.isLit(rows[1]) and !fixture.memory().relighting.isSet(rows[0]));
        for (2..5) |x| for (0..3) |z| try fixture.expectExact(@intCast(x), @as(i32, @intCast(z)) - 1);
        fixture.producing = true;
        try fixture.settle();
        try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    }
}

test "a relight on the tick takes in the edits waiting beside it, and the columns they reach" {
    var fixture: Fixture = undefined;
    // One patch a tick: the second edit waits behind the first.
    try fixture.init(1);
    defer fixture.deinit();
    try buildCorridor(&fixture, true);
    _ = try bringUnlit(&fixture);
    const relit = fixture.memory().counters.solved;
    // The lamp put out first, so its patch runs first and relights. A lamp in column 2, 0 by its
    // border with column 1, 0 waits: its light reaches column 1, outside the nine around the first.
    try fixture.blocks.set(0, &.{
        .{ .position = .{ .x = 61, .y = 20, .z = 4 }, .state = state("minecraft:stone") },
        .{ .position = .{ .x = 32, .y = 20, .z = 0 }, .state = state("minecraft:glowstone") },
    }, .{});
    const waiting = fixture.domains.simulation.find(.{ .world = 0, .x = 2, .z = 0 });
    try testing.expect(waiting != none);
    // The first patch spends the tick, so the solve comes in the next, before any patch.
    for (0..2) |_| try fixture.tick();
    // Both were taken into the one solve: nothing of either waits, and the light of the second
    // reaches column 1, 0 as it does from the blocks.
    try testing.expectEqual(relit + 1, fixture.memory().counters.solved);
    try testing.expectEqual(@as(u32, 0), fixture.memory().pending_counts[waiting]);
    try fixture.expectExact(1, 0);
    try fixture.expectExact(2, 0);
    fixture.producing = true;
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "a lamp clock beside a column that came back costs one relight, not a tile every few ticks" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    try buildCorridor(&fixture, false);
    // Column 4, 0 came with no light, and no tile is prepared for it: only the tick can light it.
    _ = try bringUnlit(&fixture);
    const solved = fixture.service.tiles_solved;
    const relit = fixture.memory().counters.relit;
    const before = fixture.memory().counters.solved;
    // A lamp by the border of columns 3 and 4 goes on and off every other tick.
    const lamp: chunks.Position = .{ .x = 63, .y = 30, .z = 0 };
    for (0..40) |tick| {
        if (tick % 2 == 0) try fixture.blocks.set(0, &.{.{ .position = lamp, .state = if (tick % 4 == 0) state("minecraft:glowstone") else 0 }}, .{});
        try fixture.tick();
    }
    // The first edit relit the columns around it on the tick. Every later one was patched.
    try testing.expectEqual(before + 1, fixture.memory().counters.solved);
    try testing.expectEqual(relit, fixture.memory().counters.relit);
    try testing.expectEqual(solved, fixture.service.tiles_solved);
    for (2..5) |x| for (0..3) |z| try fixture.expectExact(@intCast(x), @as(i32, @intCast(z)) - 1);
    fixture.producing = true;
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "a read that finds no frame for a column edited every tick is handed its light as the tick ends, the blocks holding the pool" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    const spot: chunks.Position = .{ .x = 8, .y = 20, .z = 8 };
    // Written once before, as a world's sections are, so the edits after take no page for blocks.
    try fixture.blocks.set(0, &.{.{ .position = spot, .state = state("minecraft:stone") }}, .{});
    try fixture.settle();
    // The blocks hold every page but those they keep to ask for a column and those light keeps for
    // columns on their way: none is left that light handed for frames could take.
    const pool = &fixture.blocks.pool;
    while (pool.freeCount() > fixture.blocks.keptPages() + memory_light.asks * memory_light.column_pages + 1) _ = try pool.take();
    fixture.handed_count = 0;
    var answered: ?usize = null;
    for (0..8) |tick| {
        try fixture.blocks.set(0, &.{.{ .position = spot, .state = state(if (tick % 2 == 0) "minecraft:glowstone" else "minecraft:stone") }}, .{});
        // A delivery's read found no frame.
        if (tick == 0) try testing.expect(fixture.service.frameComing(0, 0, 0));
        try fixture.tick();
        for (fixture.handed[0..fixture.handed_count]) |column| {
            if (column.x == 0 and column.z == 0 and answered == null) answered = tick;
        }
    }
    // Handed as the tick it was asked in ends, and made into a frame before the next.
    try testing.expectEqual(@as(?usize, 0), answered);
    try testing.expect(!fixture.service.frameAwaited(0, 0, 0));
}

test "a column and its light come in one answer, and light read before an edit or after is of the blocks" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    // Every tile about is kept, and the columns leave.
    fixture.domains.simulation.move(0, null);
    for (0..4) |_| try fixture.tick();
    fixture.place(0, 0);
    // The tick wants them, terrain reads them once, and the next tick has them whole.
    try fixture.tick();
    try fixture.tick();
    try testing.expect(fixture.allThere());
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    // They leave with edits and come back within a few ticks, terrain reading before the edits, between
    // them and after, and a lamp by a border going on and off meanwhile.
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    for (0..12) |_| {
        for (0..random.uintLessThan(usize, 12)) |_| {
            switch (random.uintLessThan(u8, 4)) {
                0 => fixture.domains.simulation.move(0, null),
                1 => fixture.place(random.intRangeAtMost(i32, -1, 1), 0),
                else => {},
            }
            fixture.domains.update();
            try fixture.blocks.tick();
            for (0..random.uintLessThan(usize, 4)) |_| {
                if (random.boolean()) _ = fixture.service.readColumns();
                try fixture.blocks.set(0, &.{.{ .position = .{ .x = random.intRangeAtMost(i32, 14, 18), .y = 30, .z = random.intRangeAtMost(i32, 0, 3) }, .state = if (random.boolean()) state("minecraft:glowstone") else 0 }}, .{});
            }
            if (random.boolean()) _ = fixture.service.readColumns();
            fixture.service.finishTick();
            if (random.boolean()) {
                try fixture.terrain.poll();
                _ = fixture.service.readColumns();
                try fixture.bakeHanded();
                try fixture.prepareWaiting();
            }
        }
        fixture.place(0, 0);
        try fixture.settle();
        try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    }
}
