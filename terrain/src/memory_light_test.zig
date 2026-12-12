const std = @import("std");
const chunks = @import("chunks");
const game_data = @import("game_data");
const lighting = @import("lighting");
const metrics = @import("metrics");
const records = @import("records");
const storage = @import("storage");
const worlds = @import("worlds");
const Domains = @import("domains").domains.Domains;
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

    directory: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    registry: metrics.Registry,
    database: storage.Store,
    terrain: *chunks.Chunks,
    dimension: worlds.Worlds.Dimension,
    players: Players,
    records: [1]Players.Player = @splat(.{}),
    domains: *Domains,
    blocks: *WorldBlocks,
    service: *Lighting,
    reference: *Workspace,
    ground: Ground,
    commits: u64 = 0,
    path: [256]u8 = undefined,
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
        const io = testing.io;
        self.* = .{ .directory = testing.tmpDir(.{}), .arena = .init(testing.allocator), .registry = undefined, .database = undefined, .terrain = undefined, .dimension = undefined, .players = undefined, .domains = undefined, .blocks = undefined, .service = undefined, .reference = undefined, .ground = undefined };
        const allocator = self.arena.allocator();
        self.registry = try metrics.Registry.init(testing.allocator, io, .{ .enabled = false });
        self.database = try storage.Store.init(testing.allocator, io, .{ .path = try std.fmt.bufPrint(&self.path, ".zig-cache/tmp/{s}/memory-light", .{self.directory.sub_path}) });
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
        self.blocks = try WorldBlocks.init(allocator, .{ .memory = 24 * 1024 * 1024, .loads = 8, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = self.terrain, .domains = self.domains, .worlds = catalog });
        const properties = try test_blocks.vanilla(allocator);
        self.service = try Lighting.init(allocator, .{ .chunk_sections = 48, .patch_cells = 1 << 18, .patch_steps = patch_steps }, .{ .metrics = &self.registry, .blocks = properties, .chunks = self.terrain, .worlds = catalog, .world_blocks = self.blocks });
        self.service.setSink(.{ .context = self, .patched = onPatched, .unlit = onUnlit });
        self.reference = try Workspace.init(allocator, try self.terrain.client(.{ .name = "reference", .sections = 48 }), properties.light);
    }

    fn deinit(self: *Fixture) void {
        self.database.deinit();
        self.registry.deinit();
        self.arena.deinit();
        self.directory.cleanup();
    }

    fn onPatched(raw: *anyopaque, _: u32, _: i32, _: i32, sections: [2]u32) bool {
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
        self.domains.simulation.move(0, .{ .world = 0, .x = x, .z = z, .radius = 1 });
    }

    /// A tick, then what the terrain thread does before the next.
    fn tick(self: *Fixture) !void {
        self.domains.update();
        try self.blocks.tick();
        self.service.finishTick();
        for (0..8) |_| {
            _ = try self.terrain.generation.processBatch(testing.io);
            try self.terrain.poll();
        }
        _ = try self.service.pollMemory();
        if (self.baking) try self.bakeHanded();
        if (self.producing) try self.prepareWaiting();
    }

    /// Makes frames from the light handed as columns went, as the producer does before any tile.
    fn bakeHanded(self: *Fixture) !void {
        for (0..1024) |_| switch (try self.service.bakeHanded()) {
            .none => return,
            .waiting => {
                while (try self.terrain.generation.processOne(testing.io)) {}
                try self.terrain.poll();
            },
            .done => |baked| if (baked.kept and self.handed_count < self.handed.len) {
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
            while (try self.terrain.generation.processOne(testing.io)) {}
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
            while (try self.terrain.generation.processOne(testing.io)) {}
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

    /// Every column lit and not waiting to be lit again must be exact: light lags an edit no patch
    /// could follow until its columns are lit again. Answers how many there were.
    fn expectSettledExact(self: *Fixture) !usize {
        var seen: usize = 0;
        var rows = self.domains.simulation.iterator(.readable);
        while (rows.next()) |change| {
            if (!self.memory().light.isLit(change.row) or self.memory().relighting.isSet(change.row)) continue;
            try self.expectExact(change.column.x, change.column.z);
            seen += 1;
        }
        return seen;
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
    var taken_back: u64 = 0;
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
        taken_back += fixture.memory().counters.taken_back;
        // Nobody left, no light is kept.
        fixture.domains.simulation.move(0, null);
        for (0..40) |_| try fixture.tick();
        try testing.expectEqual(@as(usize, 0), fixture.memory().light.dense.len);
    }
    try testing.expect(taken_back > 0);
}

test "light comes from frames baked for the blocks as saved, and never from one an edit made stale" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    for (0..2) |pass| {
        for (0..9) |x| for (0..9) |z| {
            const baked = try fixture.bake(@as(i32, @intCast(x)) - 4, @as(i32, @intCast(z)) - 4);
            if (pass == 1) try testing.expect(baked);
        };
        if (pass == 0) try fixture.checkpoint();
    }
    fixture.place(0, 0);
    try fixture.settle();
    try testing.expectEqual(@as(u64, 49), fixture.memory().counters.frames);
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    // Gone, edited while gone, unsaved and then saved: read both times from its tile prepared again.
    for ([_]bool{ false, true }) |saved| {
        fixture.domains.simulation.move(0, null);
        for (0..20) |_| try fixture.tick();
        const frames = fixture.memory().counters.frames;
        const tiles = fixture.service.tiles_kept.load(.acquire);
        try fixture.terrain.setBlock(0, .{ .x = 8, .y = 20, .z = 8 }, state(if (saved) "minecraft:torch" else "minecraft:glowstone"));
        if (saved) try fixture.checkpoint();
        fixture.place(0, 0);
        try fixture.settle();
        try testing.expect(fixture.service.tiles_kept.load(.acquire) > tiles);
        try testing.expectEqual(frames + 49, fixture.memory().counters.frames);
        try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    }
}

test "light on its way as a block near it changes is asked for again" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    fixture.place(0, 0);
    fixture.producing = false;
    // What is asked for is read, as of now, and then a lamp is set before the tick takes it.
    for (0..60) |_| try fixture.tick();
    try testing.expect((try fixture.service.waitingTile()) != null);
    try fixture.prepareWaiting();
    try testing.expect((try fixture.service.waitingTile()) == null);
    try fixture.tick();
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    fixture.producing = true;
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "a tile prepared before an edit and read after it is not light of other blocks" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    fixture.place(0, 0);
    fixture.producing = false;
    for (0..60) |_| try fixture.tick();
    // Prepared and read, and taken only once a lamp is set beside it.
    try testing.expect(try fixture.bake(0, 0));
    try fixture.tick();
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    // What is taken is the light of the blocks it was read for, and the lamp is patched or lit
    // into it: never light of other blocks, at any tick on the way.
    for (0..4) |_| {
        try fixture.tick();
        _ = try fixture.expectSettledExact();
    }
    fixture.producing = true;
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "a tick patches its share, and the rest follow oldest first" {
    var fixture: Fixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    const before = fixture.memory().counters.patched;
    for ([_][2]i32{ .{ 24, 8 }, .{ 8, 8 }, .{ -8, 8 } }) |at| try fixture.terrain.setBlock(0, .{ .x = at[0], .y = 20, .z = at[1] }, state("minecraft:glowstone"));
    for (1..4) |ticks| {
        try fixture.tick();
        try testing.expectEqual(before + ticks, fixture.memory().counters.patched);
        // The first edit's column first, whatever order columns sort in.
        var samples: [3]?lighting_module.Sample = undefined;
        try fixture.service.sampleMany(0, &.{ .{ .x = 24, .y = 20, .z = 8 }, .{ .x = 8, .y = 20, .z = 8 }, .{ .x = -8, .y = 20, .z = 8 } }, &samples);
        for (samples, 0..) |sample, index| try testing.expectEqual(@as(u4, if (index < ticks) 15 else 0), sample.?.block);
    }
    try testing.expect(fixture.service.memoryIdle());
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "samples answer from memory, and nothing for what has no light" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    var samples: [2]?lighting_module.Sample = undefined;
    const positions = [_]chunks.Position{ .{ .x = 5, .y = 20, .z = 5 }, .{ .x = 900, .y = 20, .z = 5 } };
    try fixture.service.sampleMany(0, &positions, &samples);
    try testing.expectEqual([2]?lighting_module.Sample{ null, null }, samples);
    fixture.place(0, 0);
    try fixture.settle();
    const acquired = fixture.terrain.cache.metrics.acquired.value();
    try fixture.service.sampleMany(0, &positions, &samples);
    try testing.expectEqual([2]?lighting_module.Sample{ .{ .block = 0, .sky = 15 }, null }, samples);
    try testing.expectEqual(acquired, fixture.terrain.cache.metrics.acquired.value());
    try testing.expectError(error.InvalidLightingPosition, fixture.service.sampleMany(0, &.{.{ .x = 0, .y = 48, .z = 0 }}, samples[0..1]));
    try testing.expectError(error.UnknownWorld, fixture.service.sampleMany(9, &positions, &samples));
}

test "when the light rules change all light comes again by the new ones" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    const glowstone = state("minecraft:glowstone");
    fixture.place(0, 0);
    try fixture.settle();
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 20, .z = 8 }, glowstone);
    try fixture.settle();
    var rules = fixture.service.deps.blocks.light;
    const states = try fixture.arena.allocator().dupe(lighting.Properties, rules.states);
    states[glowstone].emission = 7;
    rules.states = states;
    fixture.service.deps.blocks.changeLight(rules);
    fixture.reference.forget(rules);
    try fixture.terrain.setBlock(0, .{ .x = 9, .y = 20, .z = 8 }, glowstone);
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    var samples: [1]?lighting_module.Sample = undefined;
    try fixture.service.sampleMany(0, &.{.{ .x = 9, .y = 20, .z = 8 }}, &samples);
    try testing.expectEqual(@as(u4, 7), samples[0].?.block);
}

test "edits nobody has light in memory for are told of, so clients get theirs from frames made again" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 15);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    const unlit = fixture.unlit;
    try fixture.terrain.setBlock(0, .{ .x = 400, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    // Glass lets light through as air does: no light changes.
    try fixture.terrain.setBlock(0, .{ .x = 404, .y = 20, .z = 8 }, state("minecraft:glass"));
    try fixture.tick();
    try testing.expectEqual(unlit + 1, fixture.unlit);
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

test "many edits at once are patched a share a tick, and solved once that did as much as a solve" {
    var fixture: Fixture = undefined;
    try fixture.init(1 << 12);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    const memory = fixture.memory();
    const lamp = state("minecraft:glowstone");
    const solve = 2 * (Fixture.count + 2) * 4096;
    // Two thousand cells of a column, each twice: a cell is patched once.
    for (0..2) |_| for (0..2000) |at| try fixture.terrain.setBlock(0, .{ .x = @intCast(at % 16), .y = @intCast(16 + at / 256), .z = @intCast(at / 16 % 16) }, if (at % 3 == 0) lamp else state("minecraft:stone"));
    const relit = memory.counters.relit;
    fixture.domains.update();
    try fixture.blocks.tick();
    var ticks: usize = 0;
    while (ticks == 0 or memory.pending.len > 0) : (ticks += 1) {
        const before = if (ticks == 0) 2001 else memory.pending.len;
        const start = memory.counters.steps;
        memory.finishTick();
        try testing.expect(memory.pending.len < before and memory.pending.len < 2000 and ticks < 100);
        // No batch begins once the share is spent, so it is passed by the last alone.
        try testing.expect(memory.pending.len == 0 or memory.counters.steps - start >= memory.patch_steps);
    }
    try testing.expectEqual(@as(usize, 2), ticks);
    try testing.expectEqual(relit, memory.counters.relit);
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    // A column taken apart cell by cell, far more than a solve visits.
    for (0..12_288) |at| try fixture.terrain.setBlock(0, .{ .x = @intCast(at % 16), .y = @intCast(at / 256), .z = @intCast(at / 16 % 16) }, if (at % 37 == 0) lamp else if (at % 2 == 0) state("minecraft:dirt") else 0);
    fixture.domains.update();
    try fixture.blocks.tick();
    while (memory.counters.relit == relit) : (ticks += 1) {
        const row = fixture.domains.simulation.find(.{ .world = 0, .x = 0, .z = 0 });
        const steps = memory.pending_steps[row];
        const patched = memory.counters.patched;
        memory.finishTick();
        // No batch begins once patching did as much as a solve, and until then it goes on.
        try testing.expect(ticks < 200 and (memory.counters.relit > relit) == (steps >= solve));
        try testing.expect((memory.counters.patched > patched) == (steps < solve));
    }
    // Until their solve comes the nine keep the light they had: none reads dark meanwhile.
    for (0..9) |index| {
        const row = fixture.domains.simulation.find(.{ .world = 0, .x = @as(i32, @intCast(index % 3)) - 1, .z = @as(i32, @intCast(index / 3)) - 1 });
        if (row == @import("domains").domains.none) continue;
        try testing.expect(memory.light.isLit(row));
    }
    try testing.expectEqual(@as(usize, 0), memory.pending.len);
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    for (memory.pending_counts, memory.pending_steps) |held, steps| try testing.expect(held == 0 and steps == 0);
}

test "what a column that leaves had pending goes with it, and a spent column goes on before those after it" {
    var fixture: Fixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    const memory = fixture.memory();
    const lamp = state("minecraft:glowstone");
    // More than a batch in the first, and one edit in the second.
    for (0..1500) |at| try fixture.terrain.setBlock(0, .{ .x = @intCast(at % 16), .y = @intCast(16 + at / 256), .z = @intCast(at / 16 % 16) }, if (at % 5 == 0) lamp else state("minecraft:stone"));
    try fixture.terrain.setBlock(0, .{ .x = 24, .y = 20, .z = 8 }, lamp);
    const rows = [2]u32{ fixture.domains.simulation.find(.{ .world = 0, .x = 0, .z = 0 }), fixture.domains.simulation.find(.{ .world = 0, .x = 1, .z = 0 }) };
    fixture.domains.update();
    try fixture.blocks.tick();
    for ([_][2]u32{ .{ 476, 1 }, .{ 0, 1 }, .{ 0, 0 } }) |left| {
        memory.finishTick();
        for (rows, left) |row, held| try testing.expectEqual(held, memory.pending_counts[row]);
    }
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
    // Pending as everyone leaves, and others come into the rows.
    for (0..1500) |at| try fixture.terrain.setBlock(0, .{ .x = @intCast(at % 16), .y = @intCast(16 + at / 256), .z = @intCast(at / 16 % 16) }, 0);
    try fixture.tick();
    try testing.expect(memory.pending.len > 0);
    fixture.domains.simulation.move(0, null);
    try fixture.tick();
    try testing.expectEqual(@as(usize, 0), memory.pending.len);
    for (memory.pending_counts) |held| try testing.expectEqual(@as(u32, 0), held);
    fixture.place(40, 0);
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "a column that leaves while a neighbour's edits wait to be patched comes back as its blocks are" {
    // A share of one step a tick, so an edit queued behind another waits a tick.
    var fixture: Fixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();
    for (0..2) |pass| {
        for (0..9) |x| for (0..9) |z| {
            _ = try fixture.bake(@as(i32, @intCast(x)) - 4, @as(i32, @intCast(z)) - 4);
        };
        if (pass == 0) try fixture.checkpoint();
    }
    fixture.place(0, 0);
    try fixture.settle();
    // Light from the column next to it reaches it, once patched.
    try fixture.terrain.setBlock(0, .{ .x = 40, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    try fixture.terrain.setBlock(0, .{ .x = 17, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    try fixture.tick();
    fixture.domains.simulation.move(0, null);
    for (0..20) |_| try fixture.tick();
    try fixture.checkpoint();
    for (0..4) |_| try fixture.tick();
    fixture.place(0, 0);
    try fixture.settle();
    try testing.expectEqual(@as(usize, 49), try fixture.expectAllExact());
}

test "edits a column leaves with unpatched are relit into the columns around it that stay" {
    var fixture: Fixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();
    fixture.place(0, 0);
    try fixture.settle();
    // The second waits behind the first, in a column at the edge, lighting the one inside it.
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    try fixture.terrain.setBlock(0, .{ .x = 49, .y = 20, .z = 8 }, state("minecraft:glowstone"));
    try fixture.tick();
    const edge = fixture.domains.simulation.find(.{ .world = 0, .x = 3, .z = 0 });
    try testing.expect(fixture.memory().pending_counts[edge] != 0);
    // The edge column goes, the one beside it stays.
    fixture.place(-1, 0);
    try fixture.settle();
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
            for (0..3) |_| _ = fixture.memory().askFrame(.{ .world = 0, .x = at[0] + random.intRangeAtMost(i32, -1, 1), .z = at[1] + random.intRangeAtMost(i32, -1, 1) });
            try fixture.settle();
            asked += try fixture.expectHandedSolved(allocator, &read);
        }
    }
    try testing.expect(compared > 0 and asked > 0);
}
