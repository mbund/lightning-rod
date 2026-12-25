const std = @import("std");
const lightning_rod = @import("lightning_rod");
const chunks = @import("chunks");
const metrics = @import("metrics");
const records = @import("records");
const storage = @import("storage");
const Columns = @import("domains").columns.Columns;
const Domains = @import("domains").domains.Domains;
const EntityData = @import("entity_data.zig").EntityData;
const Players = @import("players").players.Players;
const Worlds = @import("worlds").Worlds;
const module = @import("world_blocks.zig");
const WorldBlocks = module.WorldBlocks;
const Flags = @import("reactions.zig").Flags;
const lighting = @import("lighting");
const BlockProperties = @import("block_properties").BlockProperties;

const testing = std.testing;
const states = 4096;
/// Two states a block.
const blocks_of = blocks: {
    @setEvalBranchQuota(10_000);
    var of: [states]u16 = undefined;
    for (&of, 0..) |*block, state| block.* = state / 2;
    break :blocks of;
};

/// What a world is made of before anyone edits it: some sections of one state, some of many, some
/// with biomes.
pub const Source = struct {
    /// Every section of every state it may hold, a different one in each cell: the widest there is.
    widest: bool = false,

    pub fn stateAt(section: chunks.Section, cell: usize) u16 {
        const seed = std.hash.Wyhash.hash(@as(u32, @bitCast(section.y)) ^ section.world, std.mem.asBytes(&[2]i32{ section.x, section.z }));
        return switch (seed % 5) {
            0 => 0,
            1 => @intCast(seed >> 8 & 1023),
            2 => @intCast(1 + (cell * 7 + (seed >> 8)) % 9),
            3 => @intCast((cell * 13 + (seed >> 8)) % 180),
            else => @intCast((cell * 31 + (seed >> 8)) % 3000),
        };
    }

    fn biomeAt(section: chunks.Section, cell: usize) ?u16 {
        if (@mod(section.x +% section.z, 2) == 0) return null;
        return @intCast(@mod(section.x *% 3 +% section.y, 50) + @as(i32, @intCast(cell % 4)));
    }

    fn read(self: *Source, _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| {
            var at: usize = 0;
            if (biomeAt(request.section, 0) != null) {
                request.output[0] = 3;
                for (0..64) |cell| std.mem.writeInt(u16, request.output[1 + cell * 2 ..][0..2], biomeAt(request.section, cell).?, .little);
                at = 129;
            }
            request.output[at] = 1;
            for (0..4096) |cell| std.mem.writeInt(u16, request.output[at + 1 + cell * 2 ..][0..2], if (self.widest) @intCast(cell) else stateAt(request.section, cell), .little);
            request.result = at + 8193;
        }
    }
};

pub const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    store: storage.Store,
    registry: metrics.Registry,
    source: Source = .{},
    workspaces: *records.Workspaces,
    terrain: *chunks.Chunks,
    reader: chunks.Chunks.Client,
    players: Players,
    player_records: [2]Players.Player = @splat(.{}),
    domains: *Domains,
    blocks: *WorldBlocks,
    digests: lightning_rod.Digests = .{},
    inputs: lightning_rod.Inputs = .{},

    pub fn init(self: *Fixture, io: std.Io, path: []const u8, memory: ?usize) !void {
        return self.initIn(io, path, memory, null, 1);
    }

    /// With the pages of a process the blocks share, if no memory of their own, and so many workers
    /// that generate.
    pub fn initIn(self: *Fixture, io: std.Io, path: []const u8, memory: ?usize, process: ?*lightning_rod.Memory, workers: usize) !void {
        self.* = .{ .arena = .init(testing.allocator), .store = undefined, .registry = undefined, .workspaces = undefined, .terrain = undefined, .reader = undefined, .players = undefined, .domains = undefined, .blocks = undefined };
        const allocator = self.arena.allocator();
        self.store = try storage.Store.init(testing.allocator, io, .{ .path = path, .io_mode = .standard });
        self.registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
        self.workspaces = try .init(allocator, io, .{});
        // Room for the arrivals of the blocks, and for others a test makes beside them.
        self.terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 2, .simulation_sections = 2, .cache_sections = 16 + 2 * workers * chunks.Chunks.sections_ahead, .generation_workers = workers }, .{
            .metrics = &self.registry,
            .storage = try self.store.openSpace(chunks.Chunks.id),
            .record_workspaces = self.workspaces,
        });
        self.terrain.setSource(chunks.Source.init(&self.source, Source.read));
        self.reader = try self.terrain.simulation(1);
        const worlds = try Worlds.allocate(allocator, .{ .maximum = 3 });
        for ([_][]const u8{ "test:a", "test:b" }) |name| _ = try worlds.create(.{ .name = name, .dimension = .{ .name = "test:dimension", .minimum_section = -1, .section_count = 3 } });
        _ = try worlds.create(.{ .name = "test:tall", .dimension = .{ .name = "test:tall", .minimum_section = -4, .section_count = 32 } });
        self.players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = 0, .records = &self.player_records, .dig_handlers = &.{} };
        try self.players.initIndexes(allocator);
        self.domains = try Domains.init(allocator, .{ .forced = 1 }, .{ .players = &self.players });
        self.blocks = try WorldBlocks.init(allocator, .{ .memory = memory, .blocks_of = &blocks_of, .updates = 4096 }, .{ .chunks = self.terrain, .domains = self.domains, .worlds = worlds, .digests = &self.digests, .inputs = &self.inputs, .memory = process });
        self.terrain.attach();
    }

    pub fn deinit(self: *Fixture) void {
        self.terrain.stop();
        self.store.deinit();
        self.arena.deinit();
    }

    pub fn step(self: *Fixture) !void {
        self.domains.update();
        try self.blocks.tick();
    }

    /// The terrain thread's work, done here.
    pub fn terrainTurn(self: *Fixture) !void {
        _ = try self.terrain.generation.processBatch(self.store.io);
        try self.terrain.poll();
        _ = self.blocks.arrivals.poll();
    }
};

const Edited = std.AutoHashMapUnmanaged(struct { world: u32, x: i32, y: i32, z: i32 }, u16);

fn truth(edited: *const Edited, world: u32, position: chunks.Position) u16 {
    if (edited.get(.{ .world = world, .x = position.x, .y = position.y, .z = position.z })) |state| return state;
    return Source.stateAt(chunks.sectionAt(world, position), chunks.localIndex(position));
}

/// Follows what it is told, a batch at a time, and sets a block of its own now and then, which is told
/// of after.
const Listener = struct {
    allocator: std.mem.Allocator,
    blocks: *WorldBlocks,
    followed: Edited = .empty,
    batches: usize = 0,
    told: usize = 0,
    inside: bool = false,
    /// What it set, for the test to know of.
    own: std.ArrayList(struct { world: u32, position: chunks.Position, state: u16 }) = .empty,

    fn changed(self: *Listener, batch: module.Batch) !void {
        try testing.expect(!self.inside and batch.edits.len == batch.previous.len and batch.edits.len > 0);
        self.inside = true;
        defer self.inside = false;
        self.batches += 1;
        for (batch.edits, batch.previous) |edit, previous| {
            self.told += 1;
            const position: chunks.Position = .{ .x = batch.section.x * 16 + (edit.index & 15), .y = batch.section.y * 16 + (edit.index >> 8), .z = batch.section.z * 16 + (edit.index >> 4 & 15) };
            try testing.expectEqual(truth(&self.followed, batch.section.world, position), previous);
            try self.followed.put(self.allocator, .{ .world = batch.section.world, .x = position.x, .y = position.y, .z = position.z }, edit.state);
            if (self.told % 37 != 0 or !self.blocks.inside(batch.section.world, position)) continue;
            const above: chunks.Position = .{ .x = position.x, .y = -16, .z = position.z };
            try self.blocks.set(batch.section.world, &.{.{ .position = above, .state = @intCast(self.told % 3000) }}, .quiet);
            try self.own.append(self.allocator, .{ .world = batch.section.world, .position = above, .state = @intCast(self.told % 3000) });
        }
    }
};

const DeterministicIo = storage.system.DeterministicIo;

test "blocks in memory are the chunks' as players move and blocks change, and the list tells of every change" {
    for (0..4) |seed| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        var fixture: Fixture = undefined;
        try fixture.init(io, "blocks", 8 * 1024 * 1024);
        defer fixture.deinit();
        const allocator = fixture.arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var edited: Edited = .empty;
        // What following the list gives, from what the world was.
        var followed: Edited = .empty;
        var cursor = fixture.blocks.changes.now();
        var listener: Listener = .{ .allocator = allocator, .blocks = fixture.blocks };
        try fixture.blocks.follow(.init(Listener, &listener, Listener.changed));
        // A reader keeping the sections it read, which must read as the blocks do throughout.
        var nearest: module.Nearest = .{};
        var unwritten: usize = 0;
        var seen: usize = 0;
        var ran: usize = 0;
        for (0..220) |_| {
            for (0..2) |slot| {
                if (random.uintLessThan(u8, 6) != 0) continue;
                fixture.domains.simulation.move(slot, if (random.uintLessThan(u8, 8) == 0) null else .{ .world = random.uintLessThan(u32, 2), .x = random.intRangeAtMost(i32, -2, 2), .z = random.intRangeAtMost(i32, -2, 2), .radius = 1 });
            }
            try fixture.step();
            if (random.uintLessThan(u8, 4) != 0) for (0..random.uintLessThan(usize, 48)) |_| try fixture.terrainTurn();
            for (0..random.uintLessThan(usize, 5)) |_| {
                const world = random.uintLessThan(u32, 2);
                const position: chunks.Position = .{ .x = random.intRangeAtMost(i32, -80, 95), .y = random.intRangeAtMost(i32, -16, 31), .z = random.intRangeAtMost(i32, -80, 95) };
                const state = random.uintLessThan(u16, 3500);
                if (random.uintLessThan(u8, 3) == 0) {
                    // Straight into the store, as what knows of no memory.
                    try fixture.terrain.setBlock(world, position, state);
                    try edited.put(allocator, .{ .world = world, .x = position.x, .y = position.y, .z = position.z }, state);
                } else {
                    // Some near each other, some more than once.
                    var edits: [12]module.Edit = undefined;
                    const count = random.intRangeAtMost(usize, 1, edits.len);
                    for (edits[0..count]) |*edit| {
                        edit.* = .{ .position = .{ .x = position.x + random.intRangeAtMost(i32, -1, 1), .y = @min(31, position.y + random.intRangeAtMost(i32, 0, 1)), .z = position.z }, .state = random.uintLessThan(u16, 3500) };
                        try edited.put(allocator, .{ .world = world, .x = edit.position.x, .y = edit.position.y, .z = edit.position.z }, edit.state);
                    }
                    // Some unseen by clients, as Block.UPDATE_CLIENTS left out, which the list carries.
                    var flags: Flags = .quiet;
                    flags.clients = random.boolean();
                    const before = fixture.blocks.changes.end;
                    const own_before = listener.own.items.len;
                    try fixture.blocks.set(world, edits[0..count], flags);
                    // The follower sets its own blocks as it is told, seen by clients. What has no
                    // memory goes to the store, whose sends are its own.
                    var unlike: usize = 0;
                    for (before..fixture.blocks.changes.end) |at| {
                        const change = fixture.blocks.changes.at(at).*;
                        if (fixture.blocks.place(change.world, change.x >> 4, change.y >> 4, change.z >> 4) == null) continue;
                        unlike += @intFromBool(change.clients != flags.clients);
                    }
                    try testing.expect(unlike <= listener.own.items.len - own_before);
                    // All was told of as the set returned.
                    try testing.expectEqual(fixture.blocks.changes.end, fixture.blocks.told.at);
                }
                // What went past the blocks is told of when somebody is about to act on it.
                try fixture.blocks.catchUp();
                for (listener.own.items) |set| try edited.put(allocator, .{ .world = set.world, .x = set.position.x, .y = set.position.y, .z = set.position.z }, set.state);
                listener.own.clearRetainingCapacity();
                unwritten += @intCast(fixture.blocks.changes.end - fixture.blocks.written.at);
                switch (random.uintLessThan(u8, 16)) {
                    // Whoever reads the store on this thread finds what was just set.
                    0 => {
                        var latest = edited.iterator();
                        const entry = latest.next().?;
                        try testing.expectEqual(entry.value_ptr.*, try fixture.reader.getBlock(entry.key_ptr.world, .{ .x = entry.key_ptr.x, .y = entry.key_ptr.y, .z = entry.key_ptr.z }));
                        try testing.expectEqual(fixture.blocks.changes.end, fixture.blocks.written.at);
                    },
                    1 => {
                        const lease = try fixture.reader.acquire(chunks.sectionAt(world, position));
                        defer lease.release();
                        try testing.expectEqual(truth(&edited, world, position), lease.get(chunks.localIndex(position)));
                    },
                    2 => {
                        try fixture.terrain.checkpoint();
                        try testing.expectEqual(fixture.blocks.changes.end, fixture.blocks.written.at);
                    },
                    else => {},
                }
                if (random.uintLessThan(u8, 6) == 0) try fixture.blocks.write();
            }
            while (true) {
                const changes = fixture.blocks.changes.next(&cursor);
                if (changes.len == 0) break;
                for (changes) |change| {
                    try testing.expectEqual(truth(&followed, change.world, change.position()), change.old);
                    try followed.put(allocator, .{ .world = change.world, .x = change.x, .y = change.y, .z = change.z }, change.new);
                }
            }
            var all = edited.iterator();
            while (all.next()) |entry| {
                const key = entry.key_ptr.*;
                try testing.expectEqual(entry.value_ptr.*, truth(&followed, key.world, .{ .x = key.x, .y = key.y, .z = key.z }));
                try testing.expectEqual(entry.value_ptr.*, truth(&listener.followed, key.world, .{ .x = key.x, .y = key.y, .z = key.z }));
                const found = fixture.blocks.get(key.world, .{ .x = key.x, .y = key.y, .z = key.z }) orelse continue;
                try testing.expectEqual(entry.value_ptr.*, found);
            }
            for (0..60) |_| {
                const world = random.uintLessThan(u32, 2);
                const position: chunks.Position = .{ .x = random.intRangeAtMost(i32, -80, 95), .y = random.intRangeAtMost(i32, -20, 40), .z = random.intRangeAtMost(i32, -80, 95) };
                const column: Domains.Change = .{ .column = .{ .world = world, .x = position.x >> 4, .z = position.z >> 4 }, .row = 0 };
                const found = fixture.blocks.get(world, position);
                // Around it too, across the edges of its section, as a body reads.
                for ([_][3]i32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ -1, 1, 0 }, .{ 0, -1, 1 }, .{ 16, 0, 0 }, .{ 0, 0, -16 } }) |step| {
                    const near: chunks.Position = .{ .x = position.x + step[0], .y = position.y + step[1], .z = position.z + step[2] };
                    try testing.expectEqual(fixture.blocks.get(world, near), nearest.get(fixture.blocks, world, near));
                }
                const inside = position.y >= -16 and position.y < 32;
                try testing.expectEqual(found != null, fixture.blocks.holds(column.column) and inside);
                if (found) |state| {
                    seen += 1;
                    try testing.expectEqual(truth(&edited, world, position), state);
                    const section = chunks.sectionAt(world, position);
                    const quart: [3]i32 = .{ position.x >> 2, position.y >> 2, position.z >> 2 };
                    const cell: usize = @intCast(((quart[1] & 3) * 4 + (quart[2] & 3)) * 4 + (quart[0] & 3));
                    try testing.expectEqual(Source.biomeAt(section, cell), fixture.blocks.biome(world, quart));
                }
                // Whatever runs has all the blocks around it.
                if (fixture.domains.ticks(column.column)) {
                    ran += 1;
                    for (0..5) |dx| for (0..5) |dz| try testing.expect(fixture.blocks.holds(.{ .world = world, .x = column.column.x + @as(i32, @intCast(dx)) - 2, .z = column.column.z + @as(i32, @intCast(dz)) - 2 }));
                }
            }
        }
        try testing.expect(seen > 500 and ran > 20 and unwritten > 500 and listener.batches > 100 and listener.told > listener.batches);
        // Nobody left, nothing stays.
        for (0..2) |slot| fixture.domains.simulation.move(slot, null);
        try fixture.step();
        for (fixture.blocks.rows) |row| try testing.expectEqual(.absent, row.state);
        // The store has all of it, of columns that went with it unwritten too.
        var kept = edited.iterator();
        while (kept.next()) |entry| try testing.expectEqual(entry.value_ptr.*, try fixture.reader.getBlock(entry.key_ptr.world, .{ .x = entry.key_ptr.x, .y = entry.key_ptr.y, .z = entry.key_ptr.z }));
        try testing.expectEqual(@as(usize, 0), fixture.blocks.sections.four.values.len + fixture.blocks.sections.eight.values.len + fixture.blocks.sections.sixteen.values.len + fixture.blocks.biomes.values.len);
    }
}

test "no worker is idle while columns wait, though the terrain thread is a column and a half late" {
    for ([_]usize{ 1, 4 }) |workers| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        var fixture: Fixture = undefined;
        try fixture.initIn(io, "busy", 64 * 1024 * 1024, null, workers);
        defer fixture.deinit();
        const tall = 32;
        fixture.domains.simulation.move(0, .{ .world = 2, .x = 0, .z = 0, .radius = 1 });
        try fixture.step();
        const all = fixture.domains.simulation.count() * tall;
        var made: usize = 0;
        var idle: usize = 0;
        for (0..all) |_| {
            if (made == all) break;
            try fixture.step();
            try fixture.terrain.poll();
            while (fixture.blocks.arrivals.poll()) {}
            // Each worker generates as many before the thread comes again.
            for (0..workers * tall * 3 / 2) |_| {
                if (made == all) break;
                if (try fixture.terrain.generation.processOne(io)) made += 1 else idle += 1;
            }
        }
        try testing.expectEqual(all, made);
        try testing.expectEqual(0, idle);
    }
}

test "with no memory left columns wait, and come once others go" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var fixture: Fixture = undefined;
    // Less than both players' columns take, each section as wide as one can be.
    try fixture.init(io, "full", 29 * 64 * 1024);
    defer fixture.deinit();
    fixture.source.widest = true;
    fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 1 });
    // The other comes a tick later, behind every column the first wants.
    try fixture.step();
    try fixture.terrainTurn();
    fixture.domains.simulation.move(1, .{ .world = 1, .x = 0, .z = 0, .radius = 1 });
    for (0..900) |_| {
        try fixture.step();
        try fixture.terrainTurn();
    }
    var there: usize = 0;
    var waiting: usize = 0;
    for (fixture.blocks.rows) |row| switch (row.state) {
        .there => there += 1,
        .waiting => waiting += 1,
        else => {},
    };
    try testing.expect(there > 0 and waiting > 0);
    // Each player's nearest come before anyone's further ones: none there is further from its
    // player than any waiting is from theirs, though one player came a tick before the other.
    var there_furthest: u32 = 0;
    var waiting_nearest: u32 = std.math.maxInt(u32);
    for (fixture.blocks.rows, fixture.blocks.arrivals.asked) |row, asked| switch (row.state) {
        .there => there_furthest = @max(there_furthest, asked.want.distance),
        .waiting => waiting_nearest = @min(waiting_nearest, asked.want.distance),
        else => {},
    };
    try testing.expect(there_furthest <= waiting_nearest);
    // They wait for room, told once as they began to.
    try testing.expect(fixture.blocks.full);
    try testing.expectEqual(@as(u64, 1), fixture.blocks.full_count);
    try testing.expect(fixture.blocks.pool.freeCount() > 0);
    // Edits still find room.
    for (0..200) |at| try fixture.terrain.setBlock(0, .{ .x = @intCast(at % 48), .y = @intCast(at % 20), .z = @intCast(at % 31) }, @intCast(at));
    try fixture.step();
    // One goes, and the other's come.
    fixture.domains.simulation.move(0, null);
    for (0..900) |_| {
        try fixture.step();
        try fixture.terrainTurn();
    }
    for (fixture.blocks.rows) |row| try testing.expect(row.state == .absent or row.state == .there);
    // Nothing waits for room now, which the next wait is told anew for.
    try testing.expect(!fixture.blocks.full);
    try testing.expect(fixture.domains.ticks(.{ .world = 1, .x = 0, .z = 0 }));
    // Nothing is held back for what a tick sets: with every page taken, a set that needs one fails
    // with the bound's name, which ends the tick that made it uncommitted.
    while (fixture.blocks.pool.take()) |_| {} else |_| {}
    var edits: [4096]module.Edit = undefined;
    for (&edits, 0..) |*edit, at| edit.* = .{ .position = .{ .x = @intCast(at % 16), .y = @intCast(at / 256), .z = @intCast(at / 16 % 16) }, .state = @intCast(1 + at % 4000) };
    try testing.expectError(error.MemoryExhausted, fixture.blocks.set(1, &edits, .quiet));
}

test "columns that fill the pages of the process leave entities what they are guaranteed, and wait" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const guaranteed = 2 * 1024 * 1024;
    var memory: lightning_rod.Memory = .init(std.heap.page_allocator, io);
    defer memory.deinit();
    memory.budget = WorldBlocks.guaranteedMemory((WorldBlocks.Configuration{ .blocks_of = &.{} }).loads) + guaranteed + 1024 * 1024;
    var fixture: Fixture = undefined;
    try fixture.initIn(io, "shared", null, &memory, 1);
    defer fixture.deinit();
    var entities: chunks.section_tables.Pages.Pool = undefined;
    try entities.begin(testing.allocator, .{ .name = "entities", .fixed = null, .shared = try memory.pages(), .guaranteed = guaranteed });
    defer entities.deinit(testing.allocator);
    fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 1 });
    for (0..100) |_| {
        try fixture.step();
        try fixture.terrainTurn();
    }
    // The blocks take all they may, as many columns more would.
    while (fixture.blocks.pool.take()) |_| {} else |_| {}
    try testing.expect(!entities.exhausted);
    // Columns wanted now wait, told once.
    fixture.domains.simulation.move(1, .{ .world = 1, .x = 0, .z = 0, .radius = 1 });
    for (0..100) |_| {
        try fixture.step();
        try fixture.terrainTurn();
    }
    try testing.expect(fixture.blocks.full);
    try testing.expectEqual(@as(u64, 1), fixture.blocks.full_count);
    // Entities, which cannot wait, have every page they were promised and no more.
    for (0..guaranteed / chunks.section_tables.Pages.page_bytes) |_| _ = try entities.take();
    try testing.expectError(error.MemoryExhausted, entities.take());
    try fixture.step();
}

test "block entity data goes to the store in order, is a change where blocks are in memory, and goes with its block" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var fixture: Fixture = undefined;
    try fixture.init(io, "data", 8 * 1024 * 1024);
    defer fixture.deinit();
    // Block 5 carries a block entity with data, block 6 one without.
    const dark: [states]lighting.Properties = @splat(.{ .opacity = 15, .emission = 0, .faces = @splat(0) });
    var entities: [states]?u8 = @splat(null);
    for ([_]u16{ 10, 11 }) |state| entities[state] = 0;
    for ([_]u16{ 12, 13 }) |state| entities[state] = 1;
    var types = [_]BlockProperties.EntityType{ .{ .name = "test:sign", .data_max = 8 }, .{ .name = "test:chest" } };
    var properties: BlockProperties = .init(.{ .states = &dark, .faces = 1, .occlusion = &.{0} }, &entities, &types);
    fixture.blocks.deps.blocks = &properties;
    try testing.expect(fixture.blocks.carriesData(11) and !fixture.blocks.carriesData(12) and !fixture.blocks.carriesData(0));

    fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 1 });
    var turns: usize = 0;
    while (!fixture.blocks.holds(.{ .world = 0, .x = 0, .z = 0 })) : (turns += 1) {
        try testing.expect(turns < 1000);
        try fixture.step();
        try fixture.terrainTurn();
    }
    const near: chunks.Position = .{ .x = 1, .y = 2, .z = 3 };
    const far: chunks.Position = .{ .x = 200, .y = 2, .z = 3 };
    try testing.expect(fixture.blocks.get(0, far) == null);
    try fixture.blocks.set(0, &.{ .{ .position = near, .state = 10 }, .{ .position = far, .state = 10 } }, .quiet);

    const before = fixture.blocks.changes.end;
    try fixture.blocks.setData(0, &.{ .{ .position = near, .bytes = "first" }, .{ .position = far, .bytes = "far" }, .{ .position = near, .bytes = "abc" } });
    // What is in memory changed to what it was, twice, and clients are sent it.
    try testing.expectEqual(before + 2, fixture.blocks.changes.end);
    for (before..fixture.blocks.changes.end) |at| {
        const change = fixture.blocks.changes.at(at).*;
        try testing.expectEqual(near, change.position());
        try testing.expect(change.old == 10 and change.new == 10 and change.clients);
    }
    try expectData(&fixture, &.{ near, far }, &.{ "abc", "far" });
    try testing.expectError(error.BlockEntityDataTooLarge, fixture.blocks.setData(0, &.{.{ .position = near, .bytes = "123456789" }}));

    // Another state of its block keeps it, another block takes it, in memory or not.
    try fixture.blocks.set(0, &.{.{ .position = near, .state = 11 }}, .quiet);
    try expectData(&fixture, &.{ near, far }, &.{ "abc", "far" });
    try fixture.blocks.set(0, &.{ .{ .position = near, .state = 12 }, .{ .position = far, .state = 0 } }, .quiet);
    try expectData(&fixture, &.{ near, far }, &.{ null, null });
    // A block entity without data has none, and nothing has none of its own.
    try testing.expectError(error.BlockEntityDataTooLarge, fixture.blocks.setData(0, &.{.{ .position = near, .bytes = "x" }}));
    try testing.expectError(error.NoBlockEntity, fixture.blocks.setData(0, &.{.{ .position = far, .bytes = "x" }}));

    // Explosions set block after block held: what went goes once the run is done.
    try fixture.blocks.set(0, &.{.{ .position = near, .state = 10 }}, .quiet);
    try fixture.blocks.setData(0, &.{.{ .position = near, .bytes = "held" }});
    fixture.blocks.hold();
    try fixture.blocks.set(0, &.{.{ .position = near, .state = 0 }}, .quiet);
    try expectData(&fixture, &.{near}, &.{"held"});
    try fixture.blocks.release();
    try expectData(&fixture, &.{near}, &.{null});
}

fn expectData(fixture: *Fixture, positions: []const chunks.Position, expected: []const ?[]const u8) !void {
    var bytes: [64]u8 = undefined;
    var values: [4]?[]const u8 = undefined;
    var complete: [4]bool = undefined;
    var output: records.PackedRead = .{ .bytes = &bytes, .values = values[0..positions.len], .complete = complete[0..positions.len] };
    try fixture.terrain.blockEntities(0, positions, &output);
    for (expected, values[0..positions.len]) |want, got| {
        if (want) |text| try testing.expectEqualStrings(text, got.?) else try testing.expectEqual(@as(?[]const u8, null), got);
    }
}

test "every column the simulation has rows for fits the pool the format sizes, each at its widest" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var fixture: Fixture = undefined;
    // Sized by the rows of both players and the forced column, as a server sizes it.
    try fixture.init(io, "widest", null);
    defer fixture.deinit();
    try testing.expect(fixture.blocks.pool.memory.len >= WorldBlocks.formatMemory(fixture.domains.simulation.capacity(), 64));
    // Every cell of every section of the tallest world a different state, so each section packs
    // as wide as one can.
    fixture.source.widest = true;
    fixture.domains.simulation.move(0, .{ .world = 2, .x = 0, .z = 0, .radius = 1 });
    fixture.domains.simulation.move(1, .{ .world = 2, .x = 40, .z = 0, .radius = 1 });
    for (0..2000) |_| {
        try fixture.step();
        try fixture.terrainTurn();
        if (fixture.blocks.waiting == 0) break;
    }
    var there: usize = 0;
    for (fixture.blocks.rows[0..fixture.domains.simulation.capacity()]) |row| there += @intFromBool(row.state == .there);
    try testing.expectEqual(fixture.domains.simulation.count(), there);
    try testing.expectEqual(@as(u64, 0), fixture.blocks.full_count);
    try testing.expect(fixture.blocks.pool.freeCount() >= fixture.blocks.keptPages());
}

test "every column whose sections are there comes in one terrain pass, not one a pass" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var fixture: Fixture = undefined;
    try fixture.init(io, "together", 8 * 1024 * 1024);
    defer fixture.deinit();
    fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 1 });
    // The first pass that finds sections there finds them for every column generated with them.
    for (0..50) |_| {
        try fixture.step();
        try fixture.terrainTurn();
        var there: usize = 0;
        for (fixture.blocks.rows) |row| there += @intFromBool(row.state == .there);
        if (there == 0) continue;
        try testing.expect(there > 1);
        return;
    }
    return error.TestUnexpectedResult;
}

test "blocks read, set and block entity data read where nothing is in memory are counted, and nothing in memory is" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var fixture: Fixture = undefined;
    try fixture.init(io, "outside", 8 * 1024 * 1024);
    defer fixture.deinit();
    const columns: *Columns = try .init(fixture.arena.allocator(), .{}, .{ .domains = fixture.domains, .record_workspaces = fixture.workspaces, .inputs = &fixture.inputs });
    fixture.blocks.entity_data = try .init(fixture.arena.allocator(), fixture.terrain, columns, null);
    defer fixture.blocks.entity_data.?.close();
    fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 1 });
    fixture.domains.view.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 2, .last = 3 });
    for (0..64) |_| {
        fixture.domains.update();
        try columns.tick();
        try fixture.blocks.tick();
        try columns.checkpoint();
        fixture.workspaces.release();
        try fixture.terrainTurn();
    }
    const near: chunks.Position = .{ .x = 3, .y = 5, .z = 7 };
    const far: chunks.Position = .{ .x = 1000, .y = 5, .z = 7 };
    try testing.expect(fixture.blocks.place(0, near.x >> 4, near.y >> 4, near.z >> 4) != null);
    try testing.expect(fixture.blocks.place(0, far.x >> 4, far.y >> 4, far.z >> 4) == null);
    _ = try fixture.blocks.read(2, 0, .{ near, near });
    try fixture.blocks.set(0, &.{.{ .position = near, .state = 9 }}, .quiet);
    try testing.expectEqual(module.WorldBlocks.Outside{}, fixture.blocks.outside);
    // Above the world is no block at all, and reads nothing.
    _ = try fixture.blocks.read(1, 0, .{.{ .x = far.x, .y = 4000, .z = far.z }});
    try testing.expectEqual(module.WorldBlocks.Outside{}, fixture.blocks.outside);
    _ = try fixture.blocks.read(2, 0, .{ far, far });
    try fixture.blocks.set(0, &.{.{ .position = far, .state = 9 }}, .quiet);
    var stored: [4096]u8 = undefined;
    var values: [2]?[]const u8 = undefined;
    var complete: [2]bool = undefined;
    var found: chunks.Chunks.DataRead = .{ .bytes = &stored, .values = &values, .complete = &complete };
    try fixture.blocks.data(0, &.{ near, far }, &found);
    // The set reads its block once before and twice after, as LevelChunk.setBlockState and
    // Level.setBlock do.
    try testing.expectEqual(module.WorldBlocks.Outside{ .reads = 5, .edits = 1, .data = 1 }, fixture.blocks.outside);
    // What fits is read, what does not says so, and the first always fits or the buffer is too small.
    const beside: chunks.Position = .{ .x = 4, .y = 5, .z = 7 };
    try fixture.blocks.entity_data.?.set(0, near, "four");
    try fixture.blocks.entity_data.?.set(0, beside, "fives");
    found.bytes = stored[0..8];
    // What block changes send after an edit is read here in a tick, and no table is: a read would
    // wait for a reader for ever.
    const readers = &fixture.workspaces.resources.readers;
    const lent = readers.available;
    readers.available = 0;
    defer readers.available = lent;
    try fixture.blocks.data(0, &.{ near, beside }, &found);
    try testing.expectEqualStrings("four", values[0].?);
    try testing.expectEqual([2]bool{ true, false }, complete);
    found.bytes = stored[0..3];
    try testing.expectError(error.BufferTooSmall, fixture.blocks.data(0, &.{ near, beside }, &found));
}

test "all the land wanted comes in one tick once it was read, more columns than are read at once" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var fixture: Fixture = undefined;
    try fixture.init(io, "land", 32 * 1024 * 1024);
    defer fixture.deinit();
    const simulation = &fixture.domains.simulation;
    const loads = (WorldBlocks.Configuration{ .blocks_of = &.{} }).loads;
    // Generated and stored first, then wanted again by both players at once.
    for (0..2) |round| {
        for (0..2) |slot| simulation.move(slot, .{ .world = 0, .x = @intCast(slot * 40), .z = 0, .radius = 1 });
        var ticks: usize = 0;
        while (ticks == 0 or fixture.blocks.waiting > 0) : (ticks += 1) {
            if (round == 1) try testing.expect(ticks < 2);
            try fixture.step();
            while (true) {
                const before = fixture.blocks.arrivals.batch.count;
                const progressed = try fixture.terrain.generation.processBatch(io) != 0 or try fixture.terrain.pass() or fixture.blocks.arrivals.poll();
                // Whatever else the thread does has its turn after each few.
                try testing.expect(fixture.blocks.arrivals.batch.count - before <= loads);
                if (!progressed) break;
            }
        }
        try testing.expect(simulation.count() > loads);
        for (0..2) |slot| simulation.move(slot, null);
        try fixture.step();
    }
}

test "the nearest column comes after as many passes however many are wanted, and none keeps the thread for more than its share" {
    const arrivals_module = @import("arrivals.zig");
    const Arrivals = arrivals_module.Arrivals;
    const loads = (WorldBlocks.Configuration{ .blocks_of = &.{} }).loads;
    // With a tick gone by at each pass, as on a machine too slow for more, and with all of them in one.
    var passes: [2]usize = @splat(0);
    for ([_]bool{ true, false }) |slow| for ([_]usize{ 100, 10_000 }, &passes) |count, *took| {
        took.* = 0;
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        var fixture: Fixture = undefined;
        try fixture.init(deterministic.io(), "bounded", 32 * 1024 * 1024);
        defer fixture.deinit();
        const allocator = fixture.arena.allocator();
        const pages = loads * (arrivals_module.column_pages + arrivals_module.light_pages);
        const arrivals: *Arrivals = try .init(allocator, fixture.terrain, &fixture.blocks.pool, fixture.blocks.arrivals.marks, .{ .rows = count, .distances = count, .room = loads, .pages = pages });
        const wants = try allocator.alloc(arrivals_module.Want, count);
        for (wants, 0..) |*want, row| want.* = .{ .row = @intCast(row), .column = .{ .world = 0, .x = @intCast(row), .z = 0, .minimum = -1, .count = 3 }, .distance = @intCast(row) };
        arrivals.want(wants);
        _ = arrivals.supply(&fixture.blocks.pool, pages);
        // Nothing is there yet: each has its turn, a share of them a pass, and then none has.
        try testing.expect(arrivals.poll());
        var had = arrivals.listed;
        while (arrivals.entries[0].state != .read) : (took.* += 1) {
            _ = try fixture.terrain.generation.processBatch(deterministic.io());
            try fixture.terrain.poll();
            if (slow) _ = arrivals.supply(&fixture.blocks.pool, pages);
            _ = arrivals.poll();
            for (had, arrivals.listed) |before, now| try testing.expect(@max(before, now) - @min(before, now) <= loads);
            had = arrivals.listed;
        }
        var rest: usize = 0;
        while (arrivals.poll()) rest += 1;
        try testing.expect(rest <= count / (loads / 2) + 2);
        if (count != 100) try testing.expectEqual(passes[0], passes[1]);
    };
}

test "a column read before an edit never puts older blocks back, and one read after has the edit" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const position: chunks.Position = .{ .x = 3, .y = 5, .z = 7 };
    const column: @import("domains").domains.Column = .{ .world = 0, .x = 0, .z = 0 };
    for ([_]bool{ true, false }) |read_first| {
        var fixture: Fixture = undefined;
        try fixture.init(io, if (read_first) "read" else "edited", 8 * 1024 * 1024);
        defer fixture.deinit();
        // Made and stored first, so it is there to read at once as it is wanted again.
        fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 1 });
        for (0..64) |_| {
            try fixture.step();
            try fixture.terrainTurn();
        }
        fixture.domains.simulation.move(0, null);
        try fixture.step();
        fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 1 });
        try fixture.step();
        const row = fixture.domains.simulation.find(column);
        if (read_first) try testing.expect(fixture.blocks.arrivals.poll());
        try fixture.blocks.set(0, &.{.{ .position = position, .state = 9 }}, .quiet);
        // The tick's hand-over: what is read from here on has the edit.
        try fixture.blocks.write();
        if (!read_first) try testing.expect(fixture.blocks.arrivals.poll());
        try fixture.step();
        try testing.expectEqual(!read_first, fixture.blocks.thereRow(row));
        if (read_first) {
            // Every other column that was read is taken. This one is read again.
            try testing.expectEqual(@as(usize, 1), fixture.blocks.waiting);
            try testing.expect(fixture.blocks.arrivals.poll());
            try fixture.step();
        }
        try testing.expectEqual(@as(?u16, 9), fixture.blocks.get(0, position));
    }
}

test "blocks are as they were last set as columns leave with edits and come back, read before and after them" {
    for (0..12) |seed| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        var fixture: Fixture = undefined;
        try fixture.init(io, "back", 8 * 1024 * 1024);
        defer fixture.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var edited: Edited = .empty;
        const allocator = fixture.arena.allocator();
        var refused: usize = 0;
        var came: usize = 0;
        for (0..400) |_| {
            if (random.uintLessThan(u8, 3) == 0) fixture.domains.simulation.move(0, if (random.boolean()) null else .{ .world = 0, .x = random.intRangeAtMost(i32, -1, 1), .z = 0, .radius = 1 });
            const waited = fixture.blocks.arrivals.batch.count;
            try fixture.step();
            came += fixture.blocks.came_count;
            refused += waited - @min(waited, fixture.blocks.came_count);
            // Terrain runs before the tick's edits, between them, after them, or not at all.
            for (0..random.uintLessThan(usize, 5)) |_| {
                if (random.boolean()) try fixture.terrainTurn();
                const position: chunks.Position = .{ .x = random.intRangeAtMost(i32, -40, 40), .y = random.intRangeAtMost(i32, -16, 31), .z = random.intRangeAtMost(i32, -20, 20) };
                const state = random.uintLessThan(u16, 3000);
                try fixture.blocks.set(0, &.{.{ .position = position, .state = state }}, .quiet);
                try edited.put(allocator, .{ .world = 0, .x = position.x, .y = position.y, .z = position.z }, state);
                if (random.boolean()) try fixture.blocks.write();
            }
            if (random.boolean()) try fixture.terrainTurn();
            var each = edited.iterator();
            while (each.next()) |entry| {
                const held = fixture.blocks.get(0, .{ .x = entry.key_ptr.x, .y = entry.key_ptr.y, .z = entry.key_ptr.z }) orelse continue;
                try testing.expectEqual(entry.value_ptr.*, held);
            }
        }
        try testing.expect(came > 100 and refused > 0);
    }
}
