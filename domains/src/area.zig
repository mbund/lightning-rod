//! The columns sources reach, such as players: squares around them, each level one column further
//! out than the one before it. Every column reached has a row, a small number that stays its own
//! while it is reached, so that whoever keeps something a column keeps it in an array. Columns are
//! found through tiles of 32 x 32 of them, kept sorted, the tile found last tried first.

const std = @import("std");

const assert = std.debug.assert;
const Reserved = @import("lightning_rod").system.Reserved;

pub const Column = @import("entities").Column;

fn columnBefore(_: void, a: Column, b: Column) bool {
    if (a.world != b.world) return a.world < b.world;
    if (a.x != b.x) return a.x < b.x;
    return a.z < b.z;
}

pub const none = std.math.maxInt(u32);

/// What reaches columns: the first level's square, the others a column wider each.
/// The last level reaches `last` at least, however narrow the first is.
pub const Source = struct { world: u32, x: i32, z: i32, radius: i32, last: i32 = 0 };

pub const Configuration = struct {
    sources: usize,
    maximum_radius: i32,
    /// The furthest a source has the last level reach on its own account, and how far one forced does.
    maximum_last: i32 = 0,
    forced_last: i32 = 0,
    /// Columns forced at once.
    forced: usize,
};

const tile_side = 32;
/// Vanilla's worlds end thirty million blocks out, so a tile's number fits.
const coordinate_limit = 1 << 21;

/// An area of levels, an enum counting from zero outwards.
pub fn Area(comptime Level: type) type {
    const levels = @typeInfo(Level).@"enum".field_names.len;
    comptime assert(levels > 0);
    return struct {
        const Self = @This();

        /// A column that began or stopped being reached, with the row it has or had.
        pub const Change = struct {
            column: Column,
            row: u32,
            /// How far it was from the source that brought it in, for one that began.
            distance: u16 = 0,

            fn before(_: void, a: Change, b: Change) bool {
                return columnBefore({}, a.column, b.column);
            }
        };

        const Row = struct {
            column: Column = .{ .world = none, .x = 0, .z = 0 },
            /// Sources that reach it, a level.
            sources: [levels]u16 = @splat(0),
        };

        /// Whether the last update entered it, and whether the next one is to.
        const Forced = struct { column: Column, entered: bool, wanted: bool };

        const Tile = struct { rows: [tile_side * tile_side]u32, used: u32 };

        /// The tiles in use, sorted, and where each lies.
        keys: []u64,
        order: []u32,
        tile_count: usize = 0,
        /// Tiles below `tiles_used` were taken at some time, those given back since are `vacant`, a
        /// stack taken before any never used. Room past `tiles_used` is reserved, never written.
        tiles: []Tile,
        tiles_used: usize = 0,
        vacant: []u32,
        vacant_count: usize = 0,
        last_key: u64 = std.math.maxInt(u64),
        last_tile: u32 = none,

        /// Rows below `rows_used` were given at some time, those let go of since are `free`, a stack
        /// given before any never used. Room past `rows_used` is reserved, never written.
        rows: []Row,
        rows_used: usize = 0,
        free: []u32,
        free_count: usize = 0,

        sources: []?Source,
        next_sources: []?Source,
        /// The sources told of since the last update.
        told: []u32,
        told_count: usize = 0,
        is_told: []bool,
        forced: []Forced,
        forced_count: usize = 0,
        maximum_radius: i32,
        maximum_last: i32,
        forced_last: i32,

        changes: [levels]struct { started: []Change, started_count: usize = 0, stopped: []Change, stopped_count: usize = 0 },

        pub fn init(allocator: std.mem.Allocator, config: Configuration) !Self {
            if (config.sources == 0 or config.sources + config.forced > std.math.maxInt(u16)) return error.InvalidConfiguration;
            if (config.maximum_radius < 0 or config.maximum_radius > 64) return error.InvalidConfiguration;
            const widest: usize = @intCast(config.maximum_radius);
            assert(config.maximum_last >= 0 and config.maximum_last <= 64 + levels and config.forced_last >= 0);
            const last: usize = @max(widest + levels - 1, @as(usize, @intCast(config.maximum_last)));
            const forced_side = 2 * @max(levels - 1, @as(usize, @intCast(config.forced_last))) + 1;
            // A square this wide crosses at most so many tiles each way.
            const across = (2 * last + tile_side - 1) / tile_side + 1;
            const tile_room = config.sources * across * across + config.forced * 4;
            assert(forced_side <= tile_side);
            var self: Self = .{
                .keys = try Reserved(u64).places(allocator, tile_room),
                .order = try Reserved(u32).places(allocator, tile_room),
                .tiles = try Reserved(Tile).places(allocator, tile_room),
                .vacant = try Reserved(u32).places(allocator, tile_room),
                .rows = undefined,
                .free = undefined,
                .sources = try allocator.alloc(?Source, config.sources),
                .next_sources = try allocator.alloc(?Source, config.sources),
                .told = try allocator.alloc(u32, config.sources),
                .is_told = try allocator.alloc(bool, config.sources),
                .forced = try allocator.alloc(Forced, config.forced),
                .maximum_radius = config.maximum_radius,
                .maximum_last = config.maximum_last,
                .forced_last = config.forced_last,
                .changes = undefined,
            };
            for (0..levels) |level| {
                const side = 2 * (if (level + 1 == levels) last else widest + level) + 1;
                const room = config.sources * side * side + config.forced * forced_side * forced_side;
                // Nothing is reached twice at once, so no more stop, or start, than there is room for.
                self.changes[level] = .{ .started = try Reserved(Change).places(allocator, room), .stopped = try Reserved(Change).places(allocator, room) };
                if (level + 1 < levels) continue;
                self.rows = try Reserved(Row).places(allocator, room);
                self.free = try Reserved(u32).places(allocator, room);
            }
            @memset(self.sources, null);
            @memset(self.next_sources, null);
            @memset(self.is_told, false);
            return self;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            Reserved(u64).release(allocator, self.keys);
            Reserved(u32).release(allocator, self.order);
            Reserved(Tile).release(allocator, self.tiles);
            Reserved(u32).release(allocator, self.vacant);
            Reserved(Row).release(allocator, self.rows);
            Reserved(u32).release(allocator, self.free);
            inline for (.{ "sources", "next_sources", "told", "is_told", "forced" }) |name| allocator.free(@field(self, name));
            for (&self.changes) |change| {
                Reserved(Change).release(allocator, change.started);
                Reserved(Change).release(allocator, change.stopped);
            }
            self.* = undefined;
        }

        /// Rows there may be, for the arrays kept by them.
        pub fn capacity(self: *const Self) usize {
            return self.rows.len;
        }

        pub fn count(self: *const Self) usize {
            assert(self.free_count <= self.rows_used and self.rows_used <= self.rows.len);
            return self.rows_used - self.free_count;
        }

        /// The row of a column reached at any level, none of one that is not.
        pub fn find(self: *const Self, column: Column) u32 {
            if (!inBounds(column)) return none;
            const tile = @constCast(self).tileOf(keyOf(column));
            return if (tile == none) none else self.tiles[tile].rows[cellOf(column)];
        }

        pub fn reached(self: *const Self, column: Column, level: Level) bool {
            const row = self.find(column);
            return row != none and self.rows[row].sources[@backingInt(level)] != 0;
        }

        pub fn reachedRow(self: *const Self, row: u32, level: Level) bool {
            assert(row < self.rows.len);
            // None past the rows ever given reaches anything.
            return row < self.rows_used and self.rows[row].sources[@backingInt(level)] != 0;
        }

        pub fn columnOf(self: *const Self, row: u32) Column {
            assert(row < self.rows_used and self.rows[row].sources[levels - 1] != 0);
            return self.rows[row].column;
        }

        /// Where a source is from the next update on. Null reaches nothing.
        pub fn move(self: *Self, source: usize, to: ?Source) void {
            if (to) |place| assert(place.radius >= 0 and place.radius <= self.maximum_radius and place.last >= 0 and place.last <= self.maximum_last);
            self.next_sources[source] = to;
            if (self.is_told[source] or std.meta.eql(self.sources[source], to)) return;
            self.is_told[source] = true;
            self.told[self.told_count] = @intCast(source);
            self.told_count += 1;
        }

        /// Reaches a column, and those the further levels reach around it, whatever the sources do.
        pub fn force(self: *Self, column: Column) !void {
            if (!inBounds(column)) return error.OutOfBounds;
            for (self.forced[0..self.forced_count]) |*held| if (std.meta.eql(held.column, column)) {
                if (held.wanted) return error.AlreadyForced;
                held.wanted = true;
                return;
            };
            if (self.forced_count == self.forced.len) return error.ForcedCapacity;
            self.forced[self.forced_count] = .{ .column = column, .entered = false, .wanted = true };
            self.forced_count += 1;
        }

        pub fn unforce(self: *Self, column: Column) !void {
            for (self.forced[0..self.forced_count]) |*held| if (std.meta.eql(held.column, column)) {
                if (!held.wanted) return error.NotForced;
                held.wanted = false;
                return;
            };
            return error.NotForced;
        }

        /// Moves every source told of. A column only one source reaches and another takes over in
        /// the same update may stop and start: what stopped is to be taken before what started.
        pub fn update(self: *Self) void {
            for (&self.changes) |*change| {
                change.started_count = 0;
                change.stopped_count = 0;
            }
            for (self.told[0..self.told_count]) |source| self.sweep(self.sources[source], self.next_sources[source], .leave);
            var kept: usize = 0;
            for (self.forced[0..self.forced_count]) |held| {
                if (held.entered and !held.wanted) self.sweep(self.alone(held.column), null, .leave);
                if (!held.wanted) continue;
                self.forced[kept] = held;
                kept += 1;
            }
            self.forced_count = kept;
            for (self.told[0..self.told_count]) |source| {
                self.sweep(self.next_sources[source], self.sources[source], .enter);
                self.sources[source] = self.next_sources[source];
                self.is_told[source] = false;
            }
            for (self.forced[0..self.forced_count]) |*held| {
                if (!held.entered) self.sweep(self.alone(held.column), null, .enter);
                held.entered = true;
            }
            self.told_count = 0;
            for (&self.changes) |*change| {
                std.sort.pdq(Change, change.started[0..change.started_count], {}, Change.before);
                std.sort.pdq(Change, change.stopped[0..change.stopped_count], {}, Change.before);
            }
        }

        /// What the last update stopped reaching at a level, in order.
        pub fn stopped(self: *const Self, level: Level) []const Change {
            return self.changes[@backingInt(level)].stopped[0..self.changes[@backingInt(level)].stopped_count];
        }

        /// What the last update began reaching at a level, in order.
        pub fn started(self: *const Self, level: Level) []const Change {
            return self.changes[@backingInt(level)].started[0..self.changes[@backingInt(level)].started_count];
        }

        const Direction = enum { enter, leave };

        fn alone(self: *const Self, column: Column) Source {
            return .{ .world = column.world, .x = column.x, .z = column.z, .radius = 0, .last = self.forced_last };
        }

        /// Every column of `source` that `other` does not cover at the same level.
        fn sweep(self: *Self, source: ?Source, other: ?Source, direction: Direction) void {
            const from = source orelse return;
            const reach = @max(from.radius + @as(i32, levels - 1), from.last);
            var z = from.z - reach;
            while (z <= from.z + reach) : (z += 1) {
                var x = from.x - reach;
                while (x <= from.x + reach) : (x += 1) {
                    const column: Column = .{ .world = from.world, .x = x, .z = z };
                    const first = firstLevel(from, column);
                    const kept = if (other) |held| firstLevel(held, column) else levels;
                    if (kept <= first) continue;
                    switch (direction) {
                        .enter => self.enter(column, first, kept, @intCast(@max(@abs(@as(i64, x) - from.x), @abs(@as(i64, z) - from.z)))),
                        .leave => self.leave(column, first, kept),
                    }
                }
            }
        }

        /// The first level at which a source reaches a column, `levels` if it does not.
        fn firstLevel(source: Source, column: Column) usize {
            if (source.world != column.world) return levels;
            const distance = @max(@abs(@as(i64, column.x) - source.x), @abs(@as(i64, column.z) - source.z));
            const radius: u64 = @intCast(source.radius);
            const level: usize = @intCast(@min(distance -| radius, levels));
            return if (distance <= source.last) @min(level, levels - 1) else level;
        }

        fn enter(self: *Self, column: Column, first: usize, end: usize, distance: u16) void {
            if (!inBounds(column)) return;
            const key = keyOf(column);
            var tile = self.tileOf(key);
            if (tile == none) tile = self.addTile(key);
            const cell = &self.tiles[tile].rows[cellOf(column)];
            if (cell.* == none) {
                cell.* = self.giveRow();
                self.rows[cell.*] = .{ .column = column };
                self.tiles[tile].used += 1;
            }
            const row = &self.rows[cell.*];
            assert(std.meta.eql(row.column, column));
            for (first..end) |level| {
                row.sources[level] += 1;
                if (row.sources[level] != 1) continue;
                const change = &self.changes[level];
                change.started[change.started_count] = .{ .column = column, .row = cell.*, .distance = distance };
                change.started_count += 1;
            }
        }

        fn leave(self: *Self, column: Column, first: usize, end: usize) void {
            if (!inBounds(column)) return;
            const key = keyOf(column);
            const tile = self.tileOf(key);
            const cell = &self.tiles[tile].rows[cellOf(column)];
            const row = &self.rows[cell.*];
            assert(std.meta.eql(row.column, column));
            for (first..end) |level| {
                row.sources[level] -= 1;
                if (row.sources[level] != 0) continue;
                const change = &self.changes[level];
                change.stopped[change.stopped_count] = .{ .column = column, .row = cell.* };
                change.stopped_count += 1;
            }
            if (row.sources[levels - 1] != 0) return;
            row.* = .{};
            assert(cell.* < self.rows_used and self.free_count < self.rows_used);
            self.free[self.free_count] = cell.*;
            self.free_count += 1;
            cell.* = none;
            self.tiles[tile].used -= 1;
            if (self.tiles[tile].used == 0) self.removeTile(key, tile);
        }

        /// The last row let go of, else the lowest never given. The sources and what is forced are
        /// bounded, so there is always one.
        fn giveRow(self: *Self) u32 {
            assert(self.free_count <= self.rows_used and self.rows_used <= self.rows.len);
            if (self.free_count > 0) {
                self.free_count -= 1;
                return self.free[self.free_count];
            }
            assert(self.rows_used < self.rows.len);
            self.rows_used += 1;
            return @intCast(self.rows_used - 1);
        }

        fn inBounds(column: Column) bool {
            return @abs(@as(i64, column.x)) < coordinate_limit and @abs(@as(i64, column.z)) < coordinate_limit;
        }

        inline fn keyOf(column: Column) u64 {
            const x: u64 = @intCast((column.x >> 5) + coordinate_limit / tile_side);
            const z: u64 = @intCast((column.z >> 5) + coordinate_limit / tile_side);
            return @as(u64, column.world) << 34 | x << 17 | z;
        }

        inline fn cellOf(column: Column) usize {
            return @as(usize, @intCast(column.z & 31)) << 5 | @as(usize, @intCast(column.x & 31));
        }

        fn lowerBound(self: *const Self, key: u64) usize {
            var base: usize = 0;
            var len = self.tile_count;
            while (len > 1) {
                const half = len / 2;
                base += @intFromBool(self.keys[base + half - 1] < key) * half;
                len -= half;
            }
            return base + @intFromBool(len == 1 and self.keys[base] < key);
        }

        inline fn tileOf(self: *Self, key: u64) u32 {
            if (key == self.last_key) return self.last_tile;
            return self.search(key);
        }

        noinline fn search(self: *Self, key: u64) u32 {
            const at = self.lowerBound(key);
            if (at == self.tile_count or self.keys[at] != key) return none;
            self.last_key = key;
            self.last_tile = self.order[at];
            return self.last_tile;
        }

        fn addTile(self: *Self, key: u64) u32 {
            const at = self.lowerBound(key);
            // The sources and what is forced are bounded, so there is always a tile: the last given
            // back, else the lowest never used, which is empty from now on. One given back is empty.
            assert(self.vacant_count <= self.tiles_used and self.tiles_used <= self.tiles.len);
            const tile: u32 = if (self.vacant_count > 0) vacant: {
                self.vacant_count -= 1;
                break :vacant self.vacant[self.vacant_count];
            } else fresh: {
                assert(self.tiles_used < self.tiles.len);
                self.tiles[self.tiles_used] = .{ .rows = @splat(none), .used = 0 };
                self.tiles_used += 1;
                break :fresh @intCast(self.tiles_used - 1);
            };
            assert(self.tiles[tile].used == 0);
            @memmove(self.keys[at + 1 .. self.tile_count + 1], self.keys[at..self.tile_count]);
            @memmove(self.order[at + 1 .. self.tile_count + 1], self.order[at..self.tile_count]);
            self.keys[at] = key;
            self.order[at] = tile;
            self.tile_count += 1;
            return tile;
        }

        fn removeTile(self: *Self, key: u64, tile: u32) void {
            const at = self.lowerBound(key);
            assert(self.keys[at] == key and self.order[at] == tile);
            @memmove(self.keys[at .. self.tile_count - 1], self.keys[at + 1 .. self.tile_count]);
            @memmove(self.order[at .. self.tile_count - 1], self.order[at + 1 .. self.tile_count]);
            self.tile_count -= 1;
            assert(self.vacant_count < self.tiles_used);
            self.vacant[self.vacant_count] = tile;
            self.vacant_count += 1;
            self.last_key = std.math.maxInt(u64);
            self.last_tile = none;
        }

        /// The rows reached, by column, for whoever walks them all.
        pub const Iterator = struct {
            area: *const Self,
            level: Level,
            row: usize = 0,

            pub fn next(self: *Iterator) ?Change {
                while (self.row < self.area.rows_used) {
                    defer self.row += 1;
                    const row = &self.area.rows[self.row];
                    if (row.sources[@backingInt(self.level)] != 0) return .{ .column = row.column, .row = @intCast(self.row) };
                }
                return null;
            }
        };

        pub fn iterator(self: *const Self, level: Level) Iterator {
            return .{ .area = self, .level = level };
        }
    };
}

test "what is reached is what some source or forced column covers, and changes tell of all of it" {
    const Rings = enum(u2) { near, middle, far };
    const A = Area(Rings);
    for (0..4) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var area = try A.init(std.testing.allocator, .{ .sources = 6, .maximum_radius = 8, .forced = 3 });
        defer area.deinit(std.testing.allocator);
        // What the changes say is reached, a level, by row.
        var told: [3]std.AutoHashMapUnmanaged(Column, u32) = @splat(.empty);
        defer for (&told) |*map| map.deinit(std.testing.allocator);
        for (0..100) |_| {
            for (0..1 + random.uintLessThan(usize, 4)) |_| {
                const slot = random.uintLessThan(usize, 6);
                const from = area.next_sources[slot];
                area.move(slot, switch (random.uintLessThan(u8, 8)) {
                    0 => null,
                    1, 2 => .{ .world = random.uintLessThan(u32, 2), .x = random.intRangeAtMost(i32, -14, 14), .z = random.intRangeAtMost(i32, -14, 14), .radius = random.intRangeAtMost(i32, 0, 4) },
                    else => if (from) |at| .{ .world = at.world, .x = at.x + random.intRangeAtMost(i32, -1, 1), .z = at.z + random.intRangeAtMost(i32, -1, 1), .radius = at.radius } else null,
                });
            }
            const column: Column = .{ .world = random.uintLessThan(u32, 2), .x = random.intRangeAtMost(i32, -3, 3), .z = random.intRangeAtMost(i32, -3, 3) };
            if (random.uintLessThan(u8, 3) == 0) area.force(column) catch |err| try std.testing.expect(err == error.AlreadyForced or err == error.ForcedCapacity);
            if (random.boolean() and area.forced_count > 0) area.unforce(area.forced[random.uintLessThan(usize, area.forced_count)].column) catch |err| try std.testing.expectEqual(error.NotForced, err);
            area.update();
            for (&told, 0..) |*map, level| {
                for (area.stopped(@as(Rings, @fromBackingInt(@intCast(level))))) |change| {
                    try std.testing.expectEqual(change.row, map.get(change.column).?);
                    try std.testing.expect(map.remove(change.column));
                }
                for (area.started(@as(Rings, @fromBackingInt(@intCast(level))))) |change| {
                    try std.testing.expect(!map.contains(change.column));
                    try map.put(std.testing.allocator, change.column, change.row);
                }
            }
            var reached: [3]usize = @splat(0);
            for (0..2) |world| for (0..60) |j| for (0..60) |i| {
                const at: Column = .{ .world = @intCast(world), .x = @as(i32, @intCast(i)) - 30, .z = @as(i32, @intCast(j)) - 30 };
                const row = area.find(at);
                for (0..3) |level| {
                    var covered: u16 = 0;
                    for (area.sources) |source| if (source) |from| {
                        covered += @intFromBool(A.firstLevel(from, at) <= level);
                    };
                    for (area.forced[0..area.forced_count]) |held| covered += @intFromBool(A.firstLevel(area.alone(held.column), at) <= level);
                    try std.testing.expectEqual(covered != 0, told[level].contains(at));
                    try std.testing.expectEqual(covered != 0, area.reached(at, @as(Rings, @fromBackingInt(@intCast(level)))));
                    reached[level] += @intFromBool(covered != 0);
                    if (row != none) {
                        try std.testing.expectEqual(covered, area.rows[row].sources[level]);
                        try std.testing.expectEqual(at, area.rows[row].column);
                    } else try std.testing.expectEqual(0, covered);
                    if (covered != 0) try std.testing.expectEqual(row, told[level].get(at).?);
                }
            };
            try std.testing.expectEqual(reached[2], area.count());
            try std.testing.expectEqual(area.tiles_used, area.tile_count + area.vacant_count);
            try std.testing.expectEqual(area.rows_used, area.count() + area.free_count);
        }
    }
}
