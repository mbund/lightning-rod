//! The tracking layer against a brute-force oracle: players and entities moving, spawning,
//! leaving, reconnecting, respawning and changing view distance at random, with every change
//! accepted, partly accepted, or more of them than the work holds.

const std = @import("std");
const entities = @import("entities");
const Players = @import("players").players.Players;
const Tracking = @import("tracking.zig").Tracking;
const minecraft = @import("minecraft_model");
const Streaming = @import("terrain").streaming.Streaming;
const chunk_horizon = @import("occlusion").chunk_horizon;
const IndexSet = @import("lightning_rod").system.IndexSet;

const Fixture = struct {
    entities: *entities.Entities,
    records: []Players.Player,
    players: Players,
    tracking: *Tracking,
    modes: []minecraft.GameMode,
    random: std.Random.DefaultPrng,
    next_id: u64 = 1,
    live: std.ArrayList(u64) = .empty,
    allocator: std.mem.Allocator,
    /// How far players walk a tick at most, before any jump.
    stride: f64 = 6,
    /// Half the width of every entity spawned.
    half_width: f32 = 0.25,

    fn init(self: *Fixture, allocator: std.mem.Allocator, count: usize, work: u32, seed: u64, streaming: ?*Streaming) !void {
        const records = try allocator.alloc(Players.Player, count);
        for (records, 0..) |*player, index| player.* = .{ .handle = .{ .index = @intCast(index), .generation = 1 }, .uuid = index + 1, .stage = .ready, .position = .{ .x = 0, .y = 64, .z = 0 } };
        self.* = .{
            .entities = try entities.Entities.forTests(allocator, std.testing.io, 1024 * entities.pool.page_bytes),
            .records = records,
            .players = .{ .deps = undefined, .config = .{ .maximum = count, .render_distance = 6 }, .spawn_world = 0, .records = records, .dig_handlers = &.{} },
            .tracking = undefined,
            .modes = try allocator.alloc(minecraft.GameMode, count),
            .random = .init(seed),
            .allocator = allocator,
        };
        @memset(self.modes, .survival);
        self.players.setRules(.init(Fixture, self, gameMode, spawnWorld, spawnPoint));
        // Its players place themselves among these entities.
        self.players.entities = self.entities;
        try self.players.initIndexes(allocator);
        try self.players.rebuildIndexes();
        self.tracking = try Tracking.init(allocator, .{ .work = work }, .{ .entities = self.entities, .players = &self.players, .streaming = streaming });
        _ = try self.tracking.register(.{ .kinds = .of(&.{1}), .range = 96 });
        _ = try self.tracking.register(.{ .kinds = .of(&.{2}), .range = 160, .max_range = 240 });
    }

    fn gameMode(self: *Fixture, slot: usize) minecraft.GameMode {
        return self.modes[slot];
    }

    fn spawnWorld(_: *Fixture) u32 {
        return 0;
    }

    fn spawnPoint(_: *Fixture, _: *const Players.Player) anyerror!?Players.Rules.Spawn {
        return null;
    }

    fn point(self: *Fixture) [3]f64 {
        const random = self.random.random();
        return .{ (random.float(f64) - 0.5) * 600, 64, (random.float(f64) - 0.5) * 600 };
    }

    fn spawn(self: *Fixture) !void {
        const id = self.next_id;
        self.next_id += 1;
        const kind: u32 = if (self.random.random().boolean()) 1 else 2;
        _ = try self.entities.enter(id, kind);
        try self.entities.places.insert(id, 0, self.point(), .{ .kind = kind, .half_width = self.half_width, .height = 0.5 });
        try self.live.append(self.allocator, id);
    }

    fn despawn(self: *Fixture, at: usize) void {
        const id = self.live.swapRemove(at);
        const slot = self.entities.directory.slotOf(id).?;
        self.entities.places.remove(id);
        self.entities.leave(slot);
    }

    /// One tick of random change.
    fn shake(self: *Fixture) !void {
        const random = self.random.random();
        for (self.records) |*player| {
            switch (random.uintLessThan(u8, 40)) {
                0 => player.position = .{ .x = (random.float(f64) - 0.5) * 600, .y = 64, .z = (random.float(f64) - 0.5) * 600 },
                1 => player.view_distance = random.intRangeAtMost(i32, 2, 10),
                2 => player.stage = if (player.stage == .ready) .respawn else .ready,
                3 => player.life += 1,
                4 => player.handle.?.generation += 1,
                else => {
                    player.position.x += (random.float(f64) - 0.5) * self.stride;
                    player.position.z += (random.float(f64) - 0.5) * self.stride;
                },
            }
        }
        try self.players.rebuildIndexes();
        try self.stir();
    }

    /// Entities alone move, come and go, as they do while they tick.
    fn stir(self: *Fixture) !void {
        const random = self.random.random();
        for (self.live.items) |id| {
            if (random.uintLessThan(u8, 3) != 0) continue;
            const at = (self.entities.places.space.get(id) orelse continue).position;
            const far = random.uintLessThan(u8, 50) == 0;
            const next: [3]f64 = if (far) self.point() else .{ at[0] + (random.float(f64) - 0.5) * 2, at[1], at[2] + (random.float(f64) - 0.5) * 2 };
            try self.entities.places.moveById(id, 0, next);
        }
        for (0..random.uintLessThan(usize, 4)) |_| try self.spawn();
        if (self.live.items.len > 0 and random.boolean()) self.despawn(random.uintLessThan(usize, self.live.items.len));
    }

    /// Accepts every change, or only those for some players.
    fn deliver(self: *Fixture, accept: *const fn (usize) bool) void {
        const tracking = self.tracking;
        const words = tracking.row_words;
        var spawned: [32]usize = undefined;
        var removed: [32]usize = undefined;
        for (0..tracking.tracker_count) |tracker| {
            var changes = tracking.changesOf(@intCast(tracker));
            while (changes.next()) |change| {
                @memset(spawned[0..words], 0);
                @memset(removed[0..words], 0);
                for (0..self.records.len) |player| {
                    if (!accept(player)) continue;
                    if (change.spawn.contains(player)) spawned[player / 64] |= @as(usize, 1) << @intCast(player % 64);
                    if (change.remove.contains(player)) removed[player / 64] |= @as(usize, 1) << @intCast(player % 64);
                }
                tracking.confirm(change.slot, .{ .words = spawned[0..words], .capacity = self.records.len }, .{ .words = removed[0..words], .capacity = self.records.len });
            }
        }
    }
};

fn everyone(_: usize) bool {
    return true;
}

test "more changes than the work holds sweep everything near every player" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(arena.allocator(), 6, 4, 11, null);
    for (0..150) |_| try fixture.spawn();
    for (0..120) |_| {
        try fixture.shake();
        try fixture.tracking.tick();
        fixture.deliver(&everyone);
        try fixture.tracking.check();
    }
}

test "past 512 players, with as many ranges as a server has, a tile takes more than a page" {
    for ([_]usize{ 513, 641, 1100 }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fixture: Fixture = undefined;
        try fixture.init(arena.allocator(), count, 1 << 20, count, null);
        for ([_]u32{ 32, 48, 80, 112 }, 4..) |range, kind| _ = try fixture.tracking.register(.{ .kinds = .of(&.{@intCast(kind)}), .range = range });
        for (0..30) |_| try fixture.spawn();
        for (0..2) |_| {
            try fixture.shake();
            try fixture.tracking.tick();
            fixture.deliver(&everyone);
            try fixture.tracking.check();
        }
    }
}

/// What streaming shows the players, made up: each stream at its player's column, columns sent
/// and sections hidden at random and changed a little every tick, as deliveries and edits change
/// them, and told to tracking as Visibility.capture tells it.
const Terrain = struct {
    const Stream = @typeInfo(@FieldType(Streaming.Visibility, "streams")).pointer.child;
    const radius = 6;
    const grid = chunk_horizon.Index.init(2 * radius + 1);
    const section_count = 24;

    streaming: *Streaming,

    fn init(allocator: std.mem.Allocator, count: usize, random: std.Random) !Terrain {
        // Tracking reads the terrain through the visibility snapshot alone.
        const streaming = try allocator.create(Streaming);
        streaming.visibility = .{
            .reset = try IndexSet.init(allocator, count),
            .changed = try allocator.alloc(u64, count * grid.words),
            .changed_words = try IndexSet.init(allocator, count * grid.words),
            .streams = try allocator.alloc(Stream, count),
            .sent = try allocator.alloc(u64, count * grid.words),
            .occluded = try allocator.alloc(u32, count * grid.columns),
            .grid = grid,
            .radius = radius,
        };
        const visibility = &streaming.visibility;
        @memset(visibility.streams, .{});
        random.bytes(std.mem.sliceAsBytes(visibility.sent));
        for (visibility.occluded) |*mask| mask.* = random.int(u32) & random.int(u32);
        return .{ .streaming = streaming };
    }

    /// A tick: streams follow their players, and some columns are sent, taken back or hidden.
    fn step(self: *Terrain, records: []const Players.Player, random: std.Random) void {
        const visibility = &self.streaming.visibility;
        visibility.reset.clear();
        visibility.changed_words.clear();
        @memset(visibility.changed, 0);
        for (records, visibility.streams, 0..) |record, *stream, player| {
            const next: Stream = .{
                .generation = record.handle.?.generation,
                .life = record.life,
                .setup = .streaming,
                .center = .{ .x = @intFromFloat(@floor(record.position.x / 16)), .z = @intFromFloat(@floor(record.position.z / 16)) },
                .section_count = section_count,
                .view_distance = radius,
            };
            if (next.generation != stream.generation or next.life != stream.life or next.setup != stream.setup or !std.meta.eql(next.center, stream.center)) visibility.reset.insert(player);
            stream.* = next;
            for (0..grid.columns) |slot| {
                const word = player * grid.words + slot / 64;
                const bit = @as(u64, 1) << @intCast(slot % 64);
                var changed = false;
                if (random.uintLessThan(u8, 24) == 0) {
                    visibility.sent[word] ^= bit;
                    changed = true;
                }
                if (random.uintLessThan(u8, 24) == 0) {
                    visibility.occluded[player * grid.columns + slot] ^= @as(u32, 1) << random.uintLessThan(u5, section_count);
                    changed = true;
                }
                if (!changed) continue;
                visibility.changed[word] |= bit;
                visibility.changed_words.insert(word);
            }
        }
    }

    /// The plain answer, one player and one section at a time: the entity's own column sent, and
    /// some section of its box not hidden.
    fn sees(self: *const Terrain, record: *const Players.Player, player: usize, position: [3]f64, half_width: f64, height: f64) bool {
        const visibility = &self.streaming.visibility;
        const column = entities.space.columnOf(0, position);
        if (!visibility.visible(player, record, 0, column.x, column.z)) return false;
        const low: [3]i32 = .{ @intFromFloat(@floor(position[0] - half_width)), @intFromFloat(@floor(position[1])), @intFromFloat(@floor(position[2] - half_width)) };
        const high: [3]i32 = .{ @intFromFloat(@ceil(position[0] + half_width)), @intFromFloat(@ceil(position[1] + height)), @intFromFloat(@ceil(position[2] + half_width)) };
        var z = @divFloor(low[2], 16);
        while (z <= @divFloor(high[2] - 1, 16)) : (z += 1) {
            var x = @divFloor(low[0], 16);
            while (x <= @divFloor(high[0] - 1, 16)) : (x += 1) {
                var y = @divFloor(low[1], 16);
                while (y <= @divFloor(high[1] - 1, 16)) : (y += 1) {
                    if (visibility.sectionVisible(player, record, .{ .world = 0, .x = x, .y = y, .z = z })) return true;
                }
            }
        }
        return false;
    }
};

test "with the terrain shown, who is tracked is who the plain per-player check lets see each entity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const count = 12;
    var random = std.Random.DefaultPrng.init(0x7e44a1);
    var terrain = try Terrain.init(allocator, count, random.random());
    var fixture: Fixture = undefined;
    try fixture.init(allocator, count, 1 << 20, 23, terrain.streaming);
    // Wide enough that a box often straddles columns, so its own column decides.
    fixture.half_width = 1.5;
    for (0..600) |_| try fixture.spawn();
    const tracking = fixture.tracking;
    var compared: usize = 0;
    var tracked: usize = 0;
    for (0..80) |_| {
        try fixture.shake();
        terrain.step(fixture.records, random.random());
        try tracking.tick();
        fixture.deliver(&everyone);
        for (fixture.live.items) |id| {
            const entry = fixture.entities.places.space.get(id) orelse continue;
            const slot = fixture.entities.directory.slotOf(id).?;
            const range = tracking.trackers[tracking.tracker_of[entry.shape.kind]].range;
            for (fixture.records, 0..) |*record, player| {
                const reach = @min(range, tracking.reaches[player]);
                const dx = tracking.xs[player] - entry.position[0];
                const dz = tracking.zs[player] - entry.position[2];
                const wanted = tracking.ready[player] and tracking.worlds[player] == 0 and dx * dx + dz * dz <= reach * reach and
                    terrain.sees(record, player, entry.position, entry.shape.half_width, entry.shape.height);
                try std.testing.expectEqual(wanted, tracking.known(slot).contains(player));
                compared += 1;
                tracked += @intFromBool(wanted);
            }
        }
    }
    // Enough of both answers that each was asked.
    try std.testing.expect(tracked > 1000 and compared - tracked > 1000);
}

test "players landing far apart each cost as much as one alone, and track what is by them" {
    var alone: u64 = undefined;
    for ([_]usize{ 1, 64 }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fixture: Fixture = undefined;
        try fixture.init(arena.allocator(), count, 1 << 20, 5, null);
        // Eight tiles apart, out of every range, each with an entity by it.
        for (fixture.records, 0..) |*player, index| {
            player.position.x = @floatFromInt(index * 1024);
            const id = index + 1;
            _ = try fixture.entities.enter(id, 2);
            try fixture.entities.places.insert(id, 0, .{ player.position.x + 20, 64, 0 }, .{ .kind = 2, .half_width = 0.25, .height = 0.5 });
        }
        try fixture.players.rebuildIndexes();
        const tracking = fixture.tracking;
        try tracking.tick();
        fixture.deliver(&everyone);
        try tracking.check();
        for (0..count) |index| {
            const known = tracking.known(fixture.entities.directory.slotOf(index + 1).?);
            for (0..count) |player| try std.testing.expectEqual(player == index, known.contains(player));
        }
        if (count == 1) alone = tracking.stats.tile_answers;
        try std.testing.expect(alone > 0 and tracking.stats.tiles_made == count);
        try std.testing.expectEqual(count * alone, tracking.stats.tile_answers);
    }
}
