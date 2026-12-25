//! The columns sources reach, such as players: squares around them, each level one column further
//! out than the one before it. Every column reached has a row, a small number that stays its own
//! while it is reached, so that whoever keeps something a column keeps it in an array. Columns lie
//! in tiles of 32 x 32, a bit each for what is so of them: whole lines are worked on at once, and
//! what changed is read from the bits in order. The tile found last is tried first.

const std = @import("std");
const system = @import("lightning_rod").system;

const assert = std.debug.assert;
const Reserved = system.Reserved;
const Pages = system.Pages(4096);
const Index = system.HashIndex(Pages, u64, u32);

pub const Column = @import("entities").Column;

pub const none = std.math.maxInt(u32);

/// What reaches columns: the first level's square, the others a column wider each.
/// The last level reaches `last` at least, however narrow the first is.
pub const Source = struct {
    world: u32,
    x: i32,
    z: i32,
    radius: i32,
    last: i32 = 0,

    /// The columns within `reach` on a line of a tile, a bit each.
    fn span(self: Source, reach: i32, x: i32, tile_z: i32) u32 {
        const from = @max(self.z - reach - tile_z, 0);
        const to = @min(self.z + reach - tile_z, tile_side - 1);
        if (@abs(x - self.x) > reach or from > to) return 0;
        return @as(u32, std.math.maxInt(u32)) >> @intCast(tile_side - 1 - (to - from)) << @intCast(from);
    }
};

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
const tile_limit = coordinate_limit / tile_side;

/// A tile's columns, a word for each x and in it a bit for each z.
pub const Bits = [tile_side]u32;
const no_bits: Bits = @splat(0);

/// Numbers below a room: the last given back is given first, else the lowest never given.
const Numbers = struct {
    free: []u32,
    free_count: usize = 0,
    used: usize = 0,

    fn give(self: *Numbers) u32 {
        if (self.free_count > 0) {
            self.free_count -= 1;
            return self.free[self.free_count];
        }
        assert(self.used < self.free.len);
        self.used += 1;
        return @intCast(self.used - 1);
    }

    fn giveBack(self: *Numbers, number: u32) void {
        assert(number < self.used and self.free_count < self.used);
        self.free[self.free_count] = number;
        self.free_count += 1;
    }
};

/// An area of levels, an enum counting from zero outwards. Whoever keeps it may have more sets of
/// columns told of as the levels are, and `marks`, bits beside those.
pub fn Area(comptime Level: type, comptime more: usize, comptime marks: usize) type {
    const levels = @typeInfo(Level).@"enum".field_names.len;
    comptime assert(levels > 0);
    return struct {
        const Self = @This();

        /// A column that began or stopped being reached, with the row it has or had.
        pub const Change = struct {
            column: Column,
            row: u32,
            /// How far it was from the source that brought its row in, for one that began.
            distance: u16 = 0,
        };

        const Row = struct {
            column: Column = .{ .world = none, .x = 0, .z = 0 },
            distance: u16 = 0,
            /// Sources that reach it, a level.
            sources: [levels]u16 = @splat(0),
        };

        /// Whether the last update entered it, and whether the next one is to.
        const Forced = struct { column: Column, entered: bool, wanted: bool };

        const Way = enum { starting, stopping };
        /// Columns of a tile, and those an update began and stopped.
        const Set = struct { now: Bits = no_bits, starting: Bits = no_bits, stopping: Bits = no_bits };
        const List = struct { changes: []Change, count: usize = 0 };

        pub const Tile = struct {
            key: u64,
            touched: bool = false,
            sets: [levels + more]Set = @splat(.{}),
            marks: [marks]Bits = @splat(no_bits),
            /// Of the columns the last level reaches.
            rows: [tile_side * tile_side]u32 = undefined,

            fn before(_: void, a: *Tile, b: *Tile) bool {
                return a.key < b.key;
            }
        };

        /// Where each tile in use lies, by its key.
        index: Index,
        pool: *Pages.Pool,
        /// Those given out hold tiles. The rest is reserved, never written.
        tiles: []Tile,
        tile_numbers: Numbers,
        last_tile: ?*Tile = null,
        /// Tiles something changed in since they were settled.
        touched: []*Tile,
        touched_count: usize = 0,

        /// As the tiles.
        rows: []Row,
        row_numbers: Numbers,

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

        lists: [levels + more]struct { starting: List, stopping: List },

        pub fn init(allocator: std.mem.Allocator, config: Configuration) !Self {
            if (config.sources == 0 or config.sources + config.forced > std.math.maxInt(u16)) return error.InvalidConfiguration;
            if (config.maximum_radius < 0 or config.maximum_radius > 64) return error.InvalidConfiguration;
            const widest: usize = @intCast(config.maximum_radius);
            assert(config.maximum_last >= 0 and config.maximum_last <= 64 + levels and config.forced_last >= 0);
            const last: usize = @max(widest + levels - 1, @as(usize, @intCast(config.maximum_last)));
            const side = 2 * last + 1;
            const forced_side = 2 * @max(levels - 1, @as(usize, @intCast(config.forced_last))) + 1;
            assert(forced_side <= tile_side);
            // A square this wide crosses at most so many tiles each way. Those an update leaves
            // empty stay until it is settled, beside as many that come in their place.
            const across = (2 * last + tile_side - 1) / tile_side + 1;
            const tile_room = 2 * (config.sources * across * across + config.forced * 4);
            const row_room = config.sources * side * side + config.forced * forced_side * forced_side;
            // At most half full, and doubled into beside what it was, each with a page begun.
            const buckets = try std.math.ceilPowerOfTwo(usize, 2 * tile_room);
            const pool = try allocator.create(Pages.Pool);
            pool.* = try .init(allocator, 32 * buckets + 2 * Pages.page_bytes);
            var self: Self = .{
                .index = try .init(allocator, pool),
                .pool = pool,
                .tiles = try Reserved(Tile).places(allocator, tile_room),
                .tile_numbers = .{ .free = try Reserved(u32).places(allocator, tile_room) },
                .touched = try Reserved(*Tile).places(allocator, tile_room),
                .rows = try Reserved(Row).places(allocator, row_room),
                .row_numbers = .{ .free = try Reserved(u32).places(allocator, row_room) },
                .sources = try allocator.alloc(?Source, config.sources),
                .next_sources = try allocator.alloc(?Source, config.sources),
                .told = try allocator.alloc(u32, config.sources),
                .is_told = try allocator.alloc(bool, config.sources),
                .forced = try allocator.alloc(Forced, config.forced),
                .maximum_radius = config.maximum_radius,
                .maximum_last = config.maximum_last,
                .forced_last = config.forced_last,
                .lists = undefined,
            };
            // Nothing is reached twice at once, so no more stop, or start, than there are rows.
            for (&self.lists) |*list| list.* = .{ .starting = .{ .changes = try Reserved(Change).places(allocator, row_room) }, .stopping = .{ .changes = try Reserved(Change).places(allocator, row_room) } };
            @memset(self.sources, null);
            @memset(self.next_sources, null);
            @memset(self.is_told, false);
            return self;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.index.deinit(allocator);
            self.pool.deinit(allocator);
            allocator.destroy(self.pool);
            Reserved(Tile).release(allocator, self.tiles);
            Reserved(*Tile).release(allocator, self.touched);
            Reserved(Row).release(allocator, self.rows);
            for ([_]Numbers{ self.tile_numbers, self.row_numbers }) |numbers| Reserved(u32).release(allocator, numbers.free);
            inline for (.{ "sources", "next_sources", "told", "is_told", "forced" }) |name| allocator.free(@field(self, name));
            for (self.lists) |list| for ([_]List{ list.starting, list.stopping }) |each| Reserved(Change).release(allocator, each.changes);
            self.* = undefined;
        }

        /// Rows there may be, for the arrays kept by them.
        pub fn capacity(self: *const Self) usize {
            return self.rows.len;
        }

        pub fn count(self: *const Self) usize {
            return self.row_numbers.used - self.row_numbers.free_count;
        }

        /// The row of a column reached at any level, none of one that is not.
        pub fn find(self: *const Self, column: Column) u32 {
            const tile = self.tileOf(column) orelse return none;
            return if (hasBit(&tile.sets[levels - 1].now, column)) tile.rows[cellOf(column)] else none;
        }

        pub fn reached(self: *const Self, column: Column, level: Level) bool {
            return self.has(@backingInt(level), column);
        }

        pub fn has(self: *const Self, set: usize, column: Column) bool {
            const tile = self.tileOf(column) orelse return false;
            return hasBit(&tile.sets[set].now, column);
        }

        pub fn marked(self: *const Self, which: usize, column: Column) bool {
            const tile = self.tileOf(column) orelse return false;
            return hasBit(&tile.marks[which], column);
        }

        fn hasBit(bits: *const Bits, column: Column) bool {
            return bits[lineOf(column.x)] >> @intCast(lineOf(column.z)) & 1 != 0;
        }

        /// Marks a column reached, whose tile the next to look sees touched.
        pub fn mark(self: *Self, which: usize, column: Column) void {
            const tile = self.tileOf(column).?;
            tile.marks[which][lineOf(column.x)] |= @as(u32, 1) << @intCast(lineOf(column.z));
            self.touch(tile);
        }

        pub fn reachedRow(self: *const Self, row: u32, level: Level) bool {
            assert(row < self.rows.len);
            // None past the rows ever given reaches anything.
            return row < self.row_numbers.used and self.rows[row].sources[@backingInt(level)] != 0;
        }

        pub fn columnOf(self: *const Self, row: u32) Column {
            assert(self.reachedRow(row, @fromBackingInt(levels - 1)));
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
            if (keyOf(column.world, column.x >> 5, column.z >> 5) == null) return error.OutOfBounds;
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

        /// Moves every source told of, for whoever reads what began and stopped and no bits.
        pub fn update(self: *Self) void {
            self.follow();
            self.settle();
        }

        /// Moves every source told of. A column only one source reaches and another takes over in
        /// the same update may stop and start: what stopped is to be taken before what started.
        pub fn follow(self: *Self) void {
            for (self.told[0..self.told_count]) |source| self.sweep(self.sources[source], self.next_sources[source], .stopping);
            var kept: usize = 0;
            for (self.forced[0..self.forced_count]) |held| {
                if (held.entered and !held.wanted) self.sweep(self.alone(held.column), null, .stopping);
                if (!held.wanted) continue;
                self.forced[kept] = held;
                kept += 1;
            }
            self.forced_count = kept;
            // Told while the rows of those that stopped are still in their places.
            for (0..levels) |level| self.tell(level, .stopping);
            for (self.told[0..self.told_count]) |source| {
                self.sweep(self.next_sources[source], self.sources[source], .starting);
                self.sources[source] = self.next_sources[source];
                self.is_told[source] = false;
            }
            for (self.forced[0..self.forced_count]) |*held| {
                if (!held.entered) self.sweep(self.alone(held.column), null, .starting);
                held.entered = true;
            }
            self.told_count = 0;
            for (0..levels) |level| self.tell(level, .starting);
        }

        /// What began and stopped is in the lists alone from now on, and tiles left empty go.
        pub fn settle(self: *Self) void {
            for (self.touched[0..self.touched_count]) |tile| {
                tile.touched = false;
                for (&tile.sets) |*set| set.* = .{ .now = set.now };
                if (any(&tile.sets[levels - 1].now)) continue;
                self.tile_numbers.giveBack(self.index.remove(tile.key).?);
                self.last_tile = null;
            }
            self.touched_count = 0;
        }

        /// What the last update stopped reaching at a level, in order.
        pub fn stopped(self: *const Self, level: Level) []const Change {
            return self.changes(@backingInt(level), .stopping);
        }

        /// What the last update began reaching at a level, in order.
        pub fn started(self: *const Self, level: Level) []const Change {
            return self.changes(@backingInt(level), .starting);
        }

        pub fn changes(self: *const Self, set: usize, comptime way: Way) []Change {
            const list = &@field(self.lists[set], @tagName(way));
            return list.changes[0..list.count];
        }

        fn alone(self: *const Self, column: Column) Source {
            return .{ .world = column.world, .x = column.x, .z = column.z, .radius = 0, .last = self.forced_last };
        }

        fn reachOf(source: Source, level: usize) i32 {
            const reach = source.radius + @as(i32, @intCast(level));
            return if (level + 1 == levels) @max(reach, source.last) else reach;
        }

        /// Every column of `source` that `other` does not cover at the same level.
        fn sweep(self: *Self, source: ?Source, other: ?Source, comptime way: Way) void {
            const from = source orelse return;
            const held: ?Source = if (other) |place| if (place.world == from.world) place else null else null;
            const reach = reachOf(from, levels - 1);
            var tile_x = (from.x - reach) >> 5;
            while (tile_x <= (from.x + reach) >> 5) : (tile_x += 1) {
                var tile_z = (from.z - reach) >> 5;
                while (tile_z <= (from.z + reach) >> 5) : (tile_z += 1) {
                    const key = keyOf(from.world, tile_x, tile_z) orelse continue;
                    const tile = self.tileAt(key) orelse self.addTile(key);
                    var x = @max(from.x - reach, tile_x * tile_side);
                    while (x <= @min(from.x + reach, tile_x * tile_side + tile_side - 1)) : (x += 1) {
                        // The last level has every column of the others: it is entered first and left last.
                        for (0..levels) |step| {
                            const level = if (way == .starting) levels - 1 - step else step;
                            var bits = from.span(reachOf(from, level), x, tile_z * tile_side);
                            if (held) |place| bits &= ~place.span(reachOf(place, level), x, tile_z * tile_side);
                            while (bits != 0) : (bits &= bits - 1) self.turn(from, tile, .{ .world = from.world, .x = x, .z = tile_z * tile_side + @ctz(bits) }, level, way);
                        }
                    }
                }
            }
        }

        fn turn(self: *Self, from: Source, tile: *Tile, column: Column, level: usize, comptime way: Way) void {
            const cell = &tile.rows[cellOf(column)];
            if (way == .starting and !hasBit(&tile.sets[levels - 1].now, column)) {
                cell.* = self.row_numbers.give();
                self.rows[cell.*] = .{ .column = column, .distance = @intCast(@max(@abs(column.x - from.x), @abs(column.z - from.z))) };
            }
            const row = &self.rows[cell.*];
            if (way == .starting) row.sources[level] += 1 else row.sources[level] -= 1;
            if (row.sources[level] != @intFromBool(way == .starting)) return;
            const bit = @as(u32, 1) << @intCast(lineOf(column.z));
            tile.sets[level].now[lineOf(column.x)] ^= bit;
            @field(tile.sets[level], @tagName(way))[lineOf(column.x)] |= bit;
            self.touch(tile);
            if (way == .starting or level + 1 < levels) return;
            row.* = .{};
            self.row_numbers.giveBack(cell.*);
        }

        /// Has a tile looked at until the area is settled.
        pub fn touch(self: *Self, tile: *Tile) void {
            if (tile.touched) return;
            tile.touched = true;
            self.touched[self.touched_count] = tile;
            self.touched_count += 1;
        }

        /// Lists what began or stopped in a set, by world, x and z.
        pub fn tell(self: *Self, set: usize, comptime way: Way) void {
            var rest = self.touched[0..self.touched_count];
            std.sort.pdq(*Tile, rest, {}, Tile.before);
            const list = &@field(self.lists[set], @tagName(way));
            list.count = 0;
            while (rest.len > 0) {
                // Tiles that lie along z of each other have each x in turn.
                var along: usize = 1;
                while (along < rest.len and rest[along].key >> 17 == rest[0].key >> 17) along += 1;
                for (0..tile_side) |line| for (rest[0..along]) |tile| {
                    var bits = @field(tile.sets[set], @tagName(way))[line];
                    while (bits != 0) : (bits &= bits - 1) {
                        const row = tile.rows[line * tile_side + @ctz(bits)];
                        list.changes[list.count] = .{ .column = columnAt(tile, line, @ctz(bits)), .row = row, .distance = self.rows[row].distance };
                        list.count += 1;
                    }
                };
                rest = rest[along..];
            }
        }

        /// The columns of a tile that are marked with every column within `reach` of them.
        pub fn around(self: *const Self, which: usize, tile: *const Tile, comptime reach: comptime_int) Bits {
            // The lines of the tile and those within reach of it, each with the tiles beside it along z.
            var lines: [tile_side + 2 * reach]u96 = @splat(0);
            for ([_]i32{ -1, 0, 1 }, 0..) |x, third| for ([_]i32{ -1, 0, 1 }, 0..) |z, shift| {
                const other = self.beside(tile, x, z) orelse continue;
                const from = @max(third * tile_side, tile_side - reach);
                const to = @min((third + 1) * tile_side, 2 * tile_side + reach);
                for (from..to) |line| lines[line - (tile_side - reach)] |= @as(u96, other.marks[which][line % tile_side]) << @intCast(shift * tile_side);
            };
            var out: Bits = undefined;
            for (&out, 0..) |*line, at| {
                var all = lines[at];
                for (lines[at + 1 ..][0 .. 2 * reach]) |bits| all &= bits;
                var near = all;
                for (1..reach + 1) |by| near &= (all << @intCast(by)) & (all >> @intCast(by));
                line.* = @truncate(near >> tile_side);
            }
            return out;
        }

        /// The tile so many tiles away, if anything of it is reached.
        pub fn beside(self: *const Self, tile: *const Tile, x: i32, z: i32) ?*Tile {
            const at = columnAt(tile, 0, 0);
            return self.tileOf(.{ .world = at.world, .x = at.x + x * tile_side, .z = at.z + z * tile_side });
        }

        inline fn lineOf(at: i32) usize {
            return @intCast(at & (tile_side - 1));
        }

        inline fn cellOf(column: Column) usize {
            return lineOf(column.x) * tile_side + lineOf(column.z);
        }

        fn columnAt(tile: *const Tile, line: usize, z: usize) Column {
            const at = [2]i32{ @intCast(tile.key >> 17 & 0x1ffff), @intCast(tile.key & 0x1ffff) };
            return .{ .world = @intCast(tile.key >> 34), .x = (at[0] - tile_limit) * tile_side + @as(i32, @intCast(line)), .z = (at[1] - tile_limit) * tile_side + @as(i32, @intCast(z)) };
        }

        /// In order by world, x and z, null past where the worlds end.
        inline fn keyOf(world: u32, tile_x: i32, tile_z: i32) ?u64 {
            for ([_]i32{ tile_x, tile_z }) |at| if (at < -tile_limit or at >= tile_limit) return null;
            return @as(u64, world) << 34 | @as(u64, @intCast(tile_x + tile_limit)) << 17 | @as(u64, @intCast(tile_z + tile_limit));
        }

        inline fn tileOf(self: *const Self, column: Column) ?*Tile {
            return self.tileAt(keyOf(column.world, column.x >> 5, column.z >> 5) orelse return null);
        }

        inline fn tileAt(self: *const Self, key: u64) ?*Tile {
            if (self.last_tile) |tile| if (tile.key == key) return tile;
            return self.search(key);
        }

        noinline fn search(self: *const Self, key: u64) ?*Tile {
            const tile = &self.tiles[(self.index.get(key) orelse return null).*];
            @constCast(self).last_tile = tile;
            return tile;
        }

        fn addTile(self: *Self, key: u64) *Tile {
            const number = self.tile_numbers.give();
            // The pool has room for every tile there may be.
            (self.index.getOrAdd(key) catch unreachable).value.* = number;
            self.tiles[number] = .{ .key = key };
            return &self.tiles[number];
        }

        /// The rows reached, by row, for whoever walks them all.
        pub const Iterator = struct {
            area: *const Self,
            level: Level,
            row: usize = 0,

            pub fn next(self: *Iterator) ?Change {
                while (self.row < self.area.row_numbers.used) {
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

pub fn any(bits: *const Bits) bool {
    var all: u32 = 0;
    for (bits) |line| all |= line;
    return all != 0;
}

/// The first level at which a source reaches a column, `levels` if it does not.
fn firstLevel(source: ?Source, column: Column, levels: usize) usize {
    const from = source orelse return levels;
    if (from.world != column.world) return levels;
    const distance = @max(@abs(column.x - from.x), @abs(column.z - from.z));
    const level: usize = @min(distance -| @abs(from.radius), levels);
    return if (distance <= from.last) @min(level, levels - 1) else level;
}

test "what is reached, begins and stops is what the sources cover, column by column in order" {
    const Rings = enum(u2) { near, middle, far };
    const A = Area(Rings, 0, 1);
    const testing = std.testing;
    for (0..8) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        // Around where tiles meet, and at the edge of the world.
        const middle: i32 = if (seed % 4 == 3) coordinate_limit - 20 else 0;
        const last: i32 = if (seed % 2 == 0) 0 else 7;
        var area = try A.init(testing.allocator, .{ .sources = 6, .maximum_radius = 8, .maximum_last = last, .forced_last = @divFloor(last, 2), .forced = 3 });
        defer area.deinit(testing.allocator);
        var rows: std.AutoHashMapUnmanaged(Column, u32) = .empty;
        defer rows.deinit(testing.allocator);
        // Those forced count as sources too, in places of their own.
        var before: [9]?Source = @splat(null);
        for (0..100) |_| {
            var after = before;
            for (0..1 + random.uintLessThan(usize, 4)) |_| {
                const slot = random.uintLessThan(usize, 6);
                after[slot] = switch (random.uintLessThan(u8, 8)) {
                    0 => null,
                    1, 2 => .{ .world = random.uintLessThan(u32, 2), .x = middle + random.intRangeAtMost(i32, -14, 14), .z = middle + random.intRangeAtMost(i32, -14, 14), .radius = random.intRangeAtMost(i32, 0, 8), .last = last },
                    else => if (after[slot]) |at| .{ .world = at.world, .x = at.x + random.intRangeAtMost(i32, -1, 1), .z = at.z + random.intRangeAtMost(i32, -1, 1), .radius = at.radius, .last = last } else null,
                };
                area.move(slot, after[slot]);
            }
            const slot = 6 + random.uintLessThan(usize, 3);
            if (after[slot]) |held| {
                if (random.boolean()) {
                    try area.unforce(.{ .world = held.world, .x = held.x, .z = held.z });
                    after[slot] = null;
                }
            } else {
                const column: Column = .{ .world = random.uintLessThan(u32, 2), .x = middle + random.intRangeAtMost(i32, -3, 3), .z = middle + random.intRangeAtMost(i32, -3, 3) };
                if (area.force(column)) |_| {
                    after[slot] = area.alone(column);
                } else |err| try testing.expectEqual(error.AlreadyForced, err);
            }
            area.follow();

            var lists = [2][3][]const A.Change{ undefined, undefined };
            for (std.enums.values(Rings), 0..) |level, at| {
                lists[0][at] = area.stopped(level);
                lists[1][at] = area.started(level);
            }
            // A row is its column's from where it began to where it stopped.
            for (lists[0]) |list| for (list) |change| try testing.expectEqual(rows.get(change.column).?, change.row);
            for (lists[0][2]) |change| _ = rows.remove(change.column);
            for (lists[1][2]) |change| try rows.putNoClobber(testing.allocator, change.column, change.row);
            try testing.expectEqual(rows.count(), area.count());
            for (0..2) |world| for (0..70) |x| for (0..70) |z| {
                const at: Column = .{ .world = @intCast(world), .x = middle + @as(i32, @intCast(x)) - 35, .z = middle + @as(i32, @intCast(z)) - 35 };
                if (@max(at.x, at.z) >= coordinate_limit) continue;
                const row = area.find(at);
                try testing.expectEqual(rows.get(at) orelse none, row);
                for (0..3) |level| {
                    var covered = [2]u16{ 0, 0 };
                    var kept = false;
                    for (before, after) |from, to| {
                        const reaches = [2]bool{ firstLevel(from, at, 3) <= level, firstLevel(to, at, 3) <= level };
                        for (&covered, reaches) |*total, each| total.* += @intFromBool(each);
                        // One forced again elsewhere, or a source that moved on, holds what it covers still.
                        kept = kept or (reaches[0] and reaches[1]);
                    }
                    // What nothing held throughout stops if it was reached, and starts if it is.
                    for (&lists, covered) |*list, total| if (!kept and total > 0) {
                        try testing.expectEqual(at, list[level][0].column);
                        list[level] = list[level][1..];
                    };
                    try testing.expectEqual(covered[1] != 0, area.has(level, at));
                    if (row != none) try testing.expectEqual(covered[1], area.rows[row].sources[level]);
                }
            };
            for (lists) |list| for (list) |changes| try testing.expectEqual(0, changes.len);

            // Columns with all around them, against each looked at.
            for (area.touched[0..area.touched_count]) |tile| for (&tile.marks[0], tile.sets[2].now) |*line, reached| {
                line.* = reached & (random.int(u32) | random.int(u32) | random.int(u32) | random.int(u32));
            };
            for (area.touched[0..area.touched_count]) |tile| inline for (.{ 1, 2 }) |reach| {
                const bits = area.around(0, tile, reach);
                for (0..tile_side) |line| for (0..tile_side) |z| {
                    const at = A.columnAt(tile, line, z);
                    var all = true;
                    for (0..2 * reach + 1) |dx| for (0..2 * reach + 1) |dz| {
                        const near: Column = .{ .world = at.world, .x = at.x + @as(i32, @intCast(dx)) - reach, .z = at.z + @as(i32, @intCast(dz)) - reach };
                        all = all and if (area.tileOf(near)) |other| A.hasBit(&other.marks[0], near) else false;
                    };
                    try testing.expectEqual(all, A.hasBit(&bits, at));
                };
            };
            area.settle();
            try testing.expectEqual(area.tile_numbers.used, area.index.len + area.tile_numbers.free_count);
            before = after;
        }
    }
}
