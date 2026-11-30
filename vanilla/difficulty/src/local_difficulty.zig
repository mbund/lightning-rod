//! Local difficulty, as Level.getCurrentDifficultyAt and DifficultyInstance: the world's
//! difficulty grown by the day, by how long players have spent near a column and by the moon.
//!
//! How long players have spent near a column is vanilla's inhabited time: each tick, every column
//! that ticks and has a player who is not a spectator less than 128 blocks from its middle gains
//! one, as ServerChunkCache.tickSpawningChunk adds it. Vanilla visits those columns every tick.
//! Here a column notes the tick it began to gain and adds what it gained when it stops, so a
//! player who stands still costs nothing, and one who moves costs only the columns their circle
//! crossed. Gains are saved at checkpoints, added to what the store holds.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const records = @import("records");
const storage = @import("storage");
const Domains = @import("domains").domains.Domains;
const Column = @import("domains").domains.Column;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Time = @import("vanilla_world").time.Time;
const difficulty_module = @import("difficulty.zig");

const assert = std.debug.assert;
const Difficulty = difficulty_module.Difficulty;
const Level = difficulty_module.Level;

/// DifficultyInstance.
pub const Local = struct {
    base: Level,
    effective: f32,

    /// DifficultyInstance.calculateDifficulty, in the order it rounds.
    pub fn of(base: Level, day_time: i64, inhabited: i64, moon: f32) Local {
        if (base == .peaceful) return .{ .base = base, .effective = 0 };
        const hard = base == .hard;
        var scale: f32 = 0.75;
        const days = std.math.clamp((@as(f32, @floatFromInt(day_time)) + -72000.0) / 1440000.0, 0, 1) * 0.25;
        scale += days;
        var local: f32 = 0;
        local += std.math.clamp(@as(f32, @floatFromInt(inhabited)) / 3600000.0, 0, 1) * @as(f32, if (hard) 1 else 0.75);
        local += std.math.clamp(moon * 0.25, 0, days);
        if (base == .easy) local *= 0.5;
        scale += local;
        return .{ .base = base, .effective = @as(f32, @floatFromInt(@backingInt(base))) * scale };
    }

    /// DifficultyInstance.getSpecialMultiplier.
    pub fn special(self: Local) f32 {
        if (self.effective < 2) return 0;
        if (self.effective > 4) return 1;
        return (self.effective - 2) / 2;
    }

    /// DifficultyInstance.isHarderThan.
    pub fn harderThan(self: Local, value: f32) bool {
        return self.effective > value;
    }
};

/// DimensionType.MOON_BRIGHTNESS_PER_PHASE by DimensionType.moonPhase of the day time.
pub fn moonBrightness(day_time: i64) f32 {
    const brightness = [8]f32{ 1, 0.75, 0.5, 0.25, 0, 0.25, 0.5, 0.75 };
    const phase: i32 = @truncate(@rem(@divTrunc(day_time, 24000), 8) + 8);
    return brightness[@intCast(@rem(phase, 8))];
}

/// Columns whose middles a player could reach within 128 blocks lie within this many columns of
/// the player's own.
const reach_columns = 8;
const reach_squared = 128.0 * 128.0;
const circle_columns = (2 * reach_columns + 1) * (2 * reach_columns + 1);

pub const LocalDifficulty = struct {
    pub const id = "minecraft:local_difficulty";
    pub const Configuration = struct {
        /// Columns whose gains wait for a checkpoint. More are written to the store at once.
        pending: u32 = 16384,
    };
    pub const Dependencies = struct {
        players: *Players,
        player_states: *PlayerStates,
        domains: *Domains,
        time: *Time,
        difficulty: *Difficulty,
        record_workspaces: *records.Workspaces,
        storage: storage.Space,
    };

    /// Where a player last stood as counted, and the run of columns it reached in each row.
    const View = struct {
        generation: u32 = 0,
        counted: bool = false,
        world: u32 = 0,
        x: f64 = 0,
        z: f64 = 0,
        runs: [2 * reach_columns + 1]Run = @splat(Run.empty),

        fn firstRow(self: *const View) i32 {
            return columnOf(self.z) - reach_columns;
        }

        fn run(self: *const View, column_z: i32) Run {
            const row = column_z - self.firstRow();
            if (row < 0 or row >= self.runs.len) return Run.empty;
            return self.runs[@intCast(row)];
        }
    };

    const Near = struct {
        /// Players who are not spectators within 128 blocks of the column's middle.
        players: u16 = 0,
        /// While the column gains: the tick before it began to, so it has gained the game time
        /// since.
        since: ?i64 = null,
    };

    const encoded_size = 9;

    deps: Dependencies,
    views: []View,
    /// The slots counted in `near`, in no order.
    counted: []u32,
    counted_count: usize = 0,
    near: ColumnTable(Near),
    /// What columns gained since the last checkpoint and stopped gaining since.
    pending: ColumnTable(i64),
    /// Columns whose players or ticking changed this tick.
    dirty: []Column,
    dirty_count: usize = 0,

    /// It reads the store only as columns come, never as it is made.
    pub const allocate = init;

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*LocalDifficulty {
        if (configuration.pending == 0) return error.InvalidConfiguration;
        const self = try allocator.create(LocalDifficulty);
        const slots = deps.players.records.len;
        const circles = slots * circle_columns;
        self.* = .{
            .deps = deps,
            .views = try allocator.alloc(View, slots),
            .counted = try allocator.alloc(u32, slots),
            // A player who moves far is counted into a new circle before leaving the old one.
            .near = try .init(allocator, 2 * circles),
            .pending = try .init(allocator, configuration.pending),
            .dirty = try allocator.alloc(Column, 2 * circles + 2 * deps.domains.capacity()),
        };
        @memset(self.views, .{});
        try deps.domains.observe(.init(LocalDifficulty, self, ticking));
        return self;
    }

    /// The local difficulty at a block. A column not loaded has no inhabited time and no moon, as
    /// Level.getCurrentDifficultyAt reads it.
    pub fn at(self: *LocalDifficulty, world: u32, x: i32, z: i32) !Local {
        const time = self.deps.time;
        const column: Column = .{ .world = world, .x = x >> 4, .z = z >> 4 };
        if (!self.deps.domains.loads(column)) return .of(self.deps.difficulty.level, time.day_time, 0, 0);
        return .of(self.deps.difficulty.level, time.day_time, try self.inhabited(column), moonBrightness(time.day_time));
    }

    /// How long players have spent near a column, as of this tick.
    pub fn inhabited(self: *LocalDifficulty, column: Column) !i64 {
        var total = try stored(self.deps.storage, self.deps.record_workspaces.resources, column) orelse 0;
        if (self.pending.get(column)) |gained| total +%= gained.*;
        if (self.near.get(column)) |near| if (near.since) |since| {
            total +%= self.deps.time.game_time -% since;
        };
        return total;
    }

    fn ticking(self: *LocalDifficulty, entered: []const Column, left: []const Column) void {
        for ([2][]const Column{ entered, left }) |columns| for (columns) |column| {
            if (self.near.get(column) != null) self.mark(column);
        };
    }

    fn mark(self: *LocalDifficulty, column: Column) void {
        assert(self.dirty_count < self.dirty.len);
        self.dirty[self.dirty_count] = column;
        self.dirty_count += 1;
    }

    /// After the clock advances, as ServerChunkCache.tickChunks follows ServerLevel.tickTime.
    pub fn tick(self: *LocalDifficulty) !void {
        const players = self.deps.players;
        // Players who left, became spectators, changed world or moved far enough.
        var index: usize = 0;
        while (index < self.counted_count) {
            const slot = self.counted[index];
            const view = &self.views[slot];
            const player = &players.records[slot];
            const present = player.handle != null and player.handle.?.generation == view.generation and self.counts(player);
            // A player who stands still costs nothing.
            if (present and player.world == view.world and player.position.x == view.x and player.position.z == view.z) {
                index += 1;
                continue;
            }
            const next: ?View = if (present) anchor(view.generation, player) else null;
            self.move(view.*, next);
            if (next) |value| {
                view.* = value;
                index += 1;
            } else {
                view.counted = false;
                self.counted_count -= 1;
                self.counted[index] = self.counted[self.counted_count];
            }
        }
        // Players who began to count.
        for (players.activeSlots()) |slot| {
            const view = &self.views[slot];
            const player = &players.records[slot];
            const handle = player.handle orelse continue;
            if (view.counted and view.generation == handle.generation) continue;
            if (!self.counts(player)) continue;
            assert(!view.counted);
            const next = anchor(handle.generation, player);
            self.move(null, next);
            view.* = next;
            self.counted[self.counted_count] = @intCast(slot);
            self.counted_count += 1;
        }
        const now = self.deps.time.game_time;
        for (self.dirty[0..self.dirty_count]) |column| {
            const near = self.near.get(column) orelse continue;
            const gains = near.players > 0 and self.deps.domains.ticks(column);
            if (gains and near.since == null) near.since = now - 1;
            if (!gains) if (near.since) |since| {
                try self.bank(column, now - 1 - since);
                near.since = null;
            };
            if (near.players == 0) self.near.remove(column);
        }
        self.dirty_count = 0;
    }

    /// Whether a player in a world counts, as ChunkMap.anyPlayerCloseEnoughForSpawning asks.
    fn counts(self: *LocalDifficulty, player: *const Players.Player) bool {
        return player.inWorld() and self.deps.player_states.of(player).gamemode != .spectator;
    }

    fn anchor(generation: u32, player: *const Players.Player) View {
        var view: View = .{ .generation = generation, .counted = true, .world = player.world, .x = player.position.x, .z = player.position.z };
        for (&view.runs, 0..) |*run, row| run.* = Run.of(view.x, view.z, view.firstRow() + @as(i32, @intCast(row)));
        return view;
    }

    /// Counts a player out of the columns it left and into those it reached, row by row: in a
    /// row the middles within the circle are one run, so a move touches only the columns between
    /// the ends of its old and new runs.
    fn move(self: *LocalDifficulty, old: ?View, new: ?View) void {
        if (old != null and new != null and old.?.world == new.?.world and
            @abs(columnOf(old.?.z) - columnOf(new.?.z)) <= 2 * reach_columns)
        {
            const from = &old.?;
            const to = &new.?;
            var column_z = @min(from.firstRow(), to.firstRow());
            const last = @max(from.firstRow(), to.firstRow()) + 2 * reach_columns;
            while (column_z <= last) : (column_z += 1) {
                const was = from.run(column_z);
                const now = to.run(column_z);
                if (was.first == now.first and was.last == now.last) continue;
                self.difference(to.world, column_z, was, now, false);
                self.difference(to.world, column_z, now, was, true);
            }
            return;
        }
        if (old) |from| self.circle(&from, false);
        if (new) |to| self.circle(&to, true);
    }

    fn circle(self: *LocalDifficulty, view: *const View, add: bool) void {
        for (view.runs, 0..) |run, row| self.difference(view.world, view.firstRow() + @as(i32, @intCast(row)), run, Run.empty, add);
    }

    /// Counts the columns of a run outside another in or out.
    fn difference(self: *LocalDifficulty, world: u32, column_z: i32, run: Run, other: Run, add: bool) void {
        var column_x = run.first;
        while (column_x <= run.last) : (column_x += 1) {
            if (column_x >= other.first and column_x <= other.last) {
                column_x = other.last;
                continue;
            }
            self.adjust(.{ .world = world, .x = column_x, .z = column_z }, add);
        }
    }

    fn adjust(self: *LocalDifficulty, column: Column, add: bool) void {
        const near = self.near.put(column, .{});
        if (add) {
            near.players += 1;
            if (near.players == 1) self.mark(column);
        } else {
            assert(near.players > 0);
            near.players -= 1;
            if (near.players == 0) self.mark(column);
        }
    }

    fn bank(self: *LocalDifficulty, column: Column, gained: i64) !void {
        assert(gained >= 0);
        if (gained == 0) return;
        if (self.pending.get(column) == null and self.pending.count == self.pending.capacity) try self.flush(self.deps.storage);
        self.pending.put(column, 0).* +%= gained;
    }

    pub fn checkpoint(self: *LocalDifficulty, space: storage.Space) !void {
        const now = self.deps.time.game_time;
        for (self.near.slots) |*entry| if (entry.*) |*held| if (held.value.since) |since| {
            if (now != since) try self.bank(held.column, now - since);
            held.value.since = now;
        };
        try self.flush(space);
    }

    /// Adds what columns gained to what the store holds.
    fn flush(self: *LocalDifficulty, space: storage.Space) !void {
        const table = records.Table.init(space, self.deps.record_workspaces.resources);
        const batch = @min(records.Table.read_batch_size, records.Table.write_batch_size);
        var keys: [batch][12]u8 = undefined;
        var values: [batch][encoded_size]u8 = undefined;
        var reads: [batch]records.Get = undefined;
        var lengths: [batch]?usize = undefined;
        var writes: [batch]records.Write = undefined;
        var gains: [batch]i64 = undefined;
        var position: usize = 0;
        while (position < self.pending.slots.len) {
            var count: usize = 0;
            while (count < batch and position < self.pending.slots.len) : (position += 1) {
                const held = self.pending.slots[position] orelse continue;
                reads[count] = .{ .key = encodeKey(&keys[count], held.column), .destination = &values[count] };
                gains[count] = held.value;
                count += 1;
            }
            if (count == 0) break;
            try table.getBatch(reads[0..count], lengths[0..count]);
            for (0..count) |slot| {
                const before = if (lengths[slot]) |length| try decode(values[slot][0..length]) else 0;
                encode(&values[slot], before +% gains[slot]);
                writes[slot] = .{ .key = &keys[slot], .value = &values[slot] };
            }
            try table.putBatch(writes[0..count]);
        }
        self.pending.clear();
    }

    /// What the store holds for a column, as of the last checkpoint.
    pub fn stored(space: storage.Space, resources: *records.Resources, column: Column) !?i64 {
        var key: [12]u8 = undefined;
        var bytes: [encoded_size]u8 = undefined;
        const length = try records.Table.init(space, resources).get(encodeKey(&key, column), &bytes) orelse return null;
        return try decode(bytes[0..length]);
    }

    /// Inhabited times as a vanilla world keeps them, for an import to write before any server
    /// runs.
    pub const Saved = struct { column: Column, ticks: i64 };

    pub fn save(space: storage.Space, resources: *records.Resources, saved: []const Saved) !void {
        const table = records.Table.init(space, resources);
        var keys: [records.Table.write_batch_size][12]u8 = undefined;
        var values: [records.Table.write_batch_size][encoded_size]u8 = undefined;
        var writes: [records.Table.write_batch_size]records.Write = undefined;
        var begin: usize = 0;
        while (begin < saved.len) {
            const count = @min(writes.len, saved.len - begin);
            for (saved[begin..][0..count], 0..) |entry, slot| {
                encode(&values[slot], entry.ticks);
                writes[slot] = .{ .key = encodeKey(&keys[slot], entry.column), .value = &values[slot] };
            }
            try table.putBatch(writes[0..count]);
            begin += count;
        }
    }
};

/// Columns to values in a fixed table: open addressing with linear probing and backward shift
/// deletion, as the ticking domain keeps its columns, so removals leave nothing to probe past.
fn ColumnTable(comptime Value: type) type {
    return struct {
        const Self = @This();
        const Entry = struct { column: Column, value: Value };

        slots: []?Entry,
        /// The most columns held at once.
        capacity: usize,
        count: usize = 0,

        fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            // Twice the capacity, rounded up, keeps probes short at a full table.
            const slots = try allocator.alloc(?Entry, std.math.ceilPowerOfTwo(usize, 2 * capacity) catch return error.InvalidConfiguration);
            @memset(slots, null);
            return .{ .slots = slots, .capacity = capacity };
        }

        fn home(self: *const Self, column: Column) usize {
            var bytes: [12]u8 = undefined;
            return @intCast(std.hash.Wyhash.hash(0x696e686162697465, encodeKey(&bytes, column)) & (self.slots.len - 1));
        }

        fn get(self: *Self, column: Column) ?*Value {
            var index = self.home(column);
            while (self.slots[index]) |*entry| : (index = (index + 1) & (self.slots.len - 1)) {
                if (std.meta.eql(entry.column, column)) return &entry.value;
            }
            return null;
        }

        /// The column's value, `initial` if it had none.
        fn put(self: *Self, column: Column, initial: Value) *Value {
            var index = self.home(column);
            while (self.slots[index]) |*entry| : (index = (index + 1) & (self.slots.len - 1)) {
                if (std.meta.eql(entry.column, column)) return &entry.value;
            }
            assert(self.count < self.capacity);
            self.slots[index] = .{ .column = column, .value = initial };
            self.count += 1;
            return &self.slots[index].?.value;
        }

        fn remove(self: *Self, column: Column) void {
            const mask = self.slots.len - 1;
            var hole = self.home(column);
            while (true) : (hole = (hole + 1) & mask) {
                const entry = self.slots[hole] orelse return;
                if (std.meta.eql(entry.column, column)) break;
            }
            self.slots[hole] = null;
            self.count -= 1;
            // Later entries of the run move back into the hole unless that would put them before
            // their home.
            var next = (hole + 1) & mask;
            while (self.slots[next]) |entry| : (next = (next + 1) & mask) {
                if ((next -% self.home(entry.column)) & mask < (next -% hole) & mask) continue;
                self.slots[hole] = entry;
                self.slots[next] = null;
                hole = next;
            }
        }

        fn clear(self: *Self) void {
            @memset(self.slots, null);
            self.count = 0;
        }
    };
}

/// The columns of a row whose middles lie within 128 blocks of a position, a run since distance
/// grows away from the position along the row: found by a square root, then its ends held to the
/// strict squared test the columns are counted by.
const Run = struct {
    first: i32,
    last: i32,

    const empty: Run = .{ .first = 0, .last = -1 };

    fn of(x: f64, z: f64, column_z: i32) Run {
        const dz = @as(f64, @floatFromInt(column_z * 16 + 8)) - z;
        const rest = reach_squared - dz * dz;
        if (rest <= 0) return empty;
        const half = @sqrt(rest);
        var first: i32 = @intFromFloat(@ceil((x - half - 8) / 16));
        var last: i32 = @intFromFloat(@floor((x + half - 8) / 16));
        while (inside(first - 1, column_z, x, z)) first -= 1;
        while (first <= last and !inside(first, column_z, x, z)) first += 1;
        while (inside(last + 1, column_z, x, z)) last += 1;
        while (last >= first and !inside(last, column_z, x, z)) last -= 1;
        if (first > last) return empty;
        return .{ .first = first, .last = last };
    }

    fn inside(column_x: i32, column_z: i32, x: f64, z: f64) bool {
        return distanceSquared(column_x, column_z, x, z) < reach_squared;
    }
};

fn columnOf(coordinate: f64) i32 {
    return @intFromFloat(@floor(coordinate / 16));
}

/// ChunkMap.euclideanDistanceSquared: from the middle of a column to a position, across.
fn distanceSquared(column_x: i32, column_z: i32, x: f64, z: f64) f64 {
    const dx = @as(f64, @floatFromInt(column_x * 16 + 8)) - x;
    const dz = @as(f64, @floatFromInt(column_z * 16 + 8)) - z;
    return dx * dx + dz * dz;
}

fn encodeKey(key: *[12]u8, column: Column) []const u8 {
    std.mem.writeInt(u32, key[0..4], column.world, .little);
    std.mem.writeInt(i32, key[4..8], column.x, .little);
    std.mem.writeInt(i32, key[8..12], column.z, .little);
    return key;
}

fn encode(bytes: *[LocalDifficulty.encoded_size]u8, ticks: i64) void {
    bytes[0] = 1;
    std.mem.writeInt(i64, bytes[1..9], ticks, .little);
}

fn decode(bytes: []const u8) !i64 {
    if (bytes.len != LocalDifficulty.encoded_size or bytes[0] != 1) return error.CorruptInhabitedTime;
    return std.mem.readInt(i64, bytes[1..9], .little);
}

test "local difficulty grows with the days, the column and the moon" {
    // A new world: nothing but the base.
    try std.testing.expectEqual(@as(f32, 0.75), Local.of(.easy, 0, 0, 1).effective);
    try std.testing.expectEqual(@as(f32, 0), Local.of(.peaceful, 9_000_000, 9_000_000, 1).effective);
    // Fully grown on hard: 3 * (0.75 + 0.25 + 1 + 0.25).
    const grown = Local.of(.hard, 2_000_000, 4_000_000, 1);
    try std.testing.expectEqual(@as(f32, 6.75), grown.effective);
    try std.testing.expectEqual(@as(f32, 1), grown.special());
    try std.testing.expectEqual(@as(f32, 0), Local.of(.normal, 0, 0, 1).special());
    try std.testing.expectEqual(@as(f32, 1), moonBrightness(0));
    try std.testing.expectEqual(@as(f32, 0), moonBrightness(4 * 24000));
    try std.testing.expectEqual(@as(f32, 0.75), moonBrightness(-24000));
}

comptime {
    // A plugin compiles only where referenced, so its tests reference it.
    _ = &LocalDifficulty.init;
    _ = &LocalDifficulty.tick;
    _ = &LocalDifficulty.at;
    _ = &LocalDifficulty.checkpoint;
    _ = &LocalDifficulty.save;
}

/// Vanilla's DifficultyInstance for random days, inhabited times and moons, and the moon phase by
/// day time, printed by DifficultyOracle.java from the 1.21.8 jar.
const golden_difficulties = @embedFile("testdata/difficulties.txt");

test "local difficulty matches vanilla's DifficultyInstance" {
    var lines = std.mem.tokenizeScalar(u8, golden_difficulties, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const base: Level = @fromBackingInt(@intCast(try std.fmt.parseInt(u2, fields.next().?, 10)));
        const day = try std.fmt.parseInt(i64, fields.next().?, 10);
        const inhabited = try std.fmt.parseInt(i64, fields.next().?, 10);
        const moon: f32 = @bitCast(try std.fmt.parseInt(u32, fields.next().?, 10));
        const effective: f32 = @bitCast(try std.fmt.parseInt(u32, fields.next().?, 10));
        const special: f32 = @bitCast(try std.fmt.parseInt(u32, fields.next().?, 10));
        try std.testing.expectEqual(moon, moonBrightness(day));
        const local = Local.of(base, day, inhabited, moon);
        try std.testing.expectEqual(@as(u32, @bitCast(effective)), @as(u32, @bitCast(local.effective)));
        try std.testing.expectEqual(@as(u32, @bitCast(special)), @as(u32, @bitCast(local.special())));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4000), count);
}

test "players are counted near the columns a brute force finds" {
    const allocator = std.testing.allocator;
    var self: LocalDifficulty = .{ .deps = undefined, .views = &.{}, .counted = &.{}, .near = try .init(allocator, 6 * circle_columns), .pending = undefined, .dirty = try allocator.alloc(Column, 6 * circle_columns) };
    defer allocator.free(self.near.slots);
    defer allocator.free(self.dirty);
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var views: [3]?LocalDifficulty.View = @splat(null);
    var positions: [3][2]f64 = .{ .{ 0, 0 }, .{ 40, -30 }, .{ -500, 200 } };
    for (0..4000) |step| {
        const who = random.uintLessThan(usize, views.len);
        // Mostly walking, sometimes running, now and then a jump across the world.
        const stride: f64 = if (step % 97 == 0) 3000 else if (step % 5 == 0) 12 else 0.6;
        positions[who][0] += (random.float(f64) - 0.5) * stride;
        positions[who][1] += (random.float(f64) - 0.5) * stride;
        // Now and then exactly 128 blocks from a column's middle, which is not within.
        if (step % 13 == 0) {
            positions[who][0] = @floor(positions[who][0] / 16) * 16 + 8 + 128;
            positions[who][1] = @floor(positions[who][1] / 16) * 16 + 8;
        }
        const player: Players.Player = .{ .position = .{ .x = positions[who][0], .y = 64, .z = positions[who][1] } };
        const leaves = step % 211 == 0;
        const next: ?LocalDifficulty.View = if (leaves) null else LocalDifficulty.anchor(1, &player);
        self.move(views[who], next);
        views[who] = next;
        // Every column's count is the players whose circle holds its middle.
        var counted: usize = 0;
        for (self.near.slots) |maybe_entry| {
            const entry = maybe_entry orelse continue;
            var expected: u16 = 0;
            for (views) |maybe| if (maybe) |view| {
                if (distanceSquared(entry.column.x, entry.column.z, view.x, view.z) < reach_squared) expected += 1;
            };
            try std.testing.expectEqual(expected, entry.value.players);
            // Every column held is found again, however many were removed before it.
            try std.testing.expect(self.near.get(entry.column) != null);
            if (expected > 0) counted += 1;
        }
        var total: usize = 0;
        for (views) |maybe| if (maybe) |view| {
            var column_z = columnOf(view.z) - reach_columns;
            while (column_z <= columnOf(view.z) + reach_columns) : (column_z += 1) {
                var column_x = columnOf(view.x) - reach_columns;
                while (column_x <= columnOf(view.x) + reach_columns) : (column_x += 1) {
                    if (distanceSquared(column_x, column_z, view.x, view.z) >= reach_squared) continue;
                    // Counted once however many players reach it.
                    var first = true;
                    for (views) |other_maybe| if (other_maybe) |other| {
                        if (other.x == view.x and other.z == view.z) break;
                        if (distanceSquared(column_x, column_z, other.x, other.z) < reach_squared) first = false;
                    };
                    if (first) total += 1;
                }
            }
        };
        try std.testing.expectEqual(total, counted);
        // Columns no player reaches leave the map, as the tick removes them.
        for (self.dirty[0..self.dirty_count]) |column| if (self.near.get(column)) |near| {
            if (near.players == 0) self.near.remove(column);
        };
        self.dirty_count = 0;
    }
}

test "the column table holds what a hash map holds through puts and removes" {
    const allocator = std.testing.allocator;
    // Small, so runs wrap around the end and removals shift entries back across it.
    var table: ColumnTable(i64) = try .init(allocator, 48);
    defer allocator.free(table.slots);
    var expected: std.AutoHashMapUnmanaged(Column, i64) = .empty;
    defer expected.deinit(allocator);
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for (0..20000) |_| {
        const column: Column = .{ .world = random.uintLessThan(u32, 2), .x = random.intRangeAtMost(i32, -6, 6), .z = random.intRangeAtMost(i32, -6, 6) };
        if (random.boolean() and table.count < table.capacity) {
            const value = random.int(i64);
            table.put(column, value).* = value;
            try expected.put(allocator, column, value);
        } else {
            table.remove(column);
            _ = expected.remove(column);
        }
        try std.testing.expectEqual(@as(usize, expected.count()), table.count);
    }
    var entries = expected.iterator();
    while (entries.next()) |entry| try std.testing.expectEqual(entry.value_ptr.*, table.get(entry.key_ptr.*).?.*);
    for (table.slots) |maybe| if (maybe) |held| try std.testing.expect(expected.contains(held.column));
}
