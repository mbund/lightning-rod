//! A mob's body as vanilla's Entity and LivingEntity move it: collisions with stepping up
//! (Entity.collide), Entity.move, LivingEntity.travel on land and in fluids, fluid heights and
//! currents, climbing, falling and the blocks a body stands on. The world is read through a
//! Level, and what happens to the mob as a result (damage, sounds) is reported through Events
//! for the caller to apply, so the body itself stays plain data and arithmetic.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const WorldBlocks = @import("world_blocks").WorldBlocks;
pub const Nearest = @import("world_blocks").Nearest;
const mth = @import("mth.zig");
const mob_blocks = @import("mob_blocks.zig");
const shape_classes = @import("shape_classes.zig");
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;
const Bounds = @import("vanilla_content").border.Bounds;

const MobBlocks = mob_blocks.MobBlocks;
const assert = std.debug.assert;
/// Debug builds still do what a shortcut spares and check it found the same.
const verify_skips = @import("builtin").mode == .debug;

pub const Box = struct {
    min: [3]f64,
    max: [3]f64,

    /// The AABB constructor, which takes two corners in either order.
    pub fn corners(a: [3]f64, b: [3]f64) Box {
        return .{ .min = .{ @min(a[0], b[0]), @min(a[1], b[1]), @min(a[2], b[2]) }, .max = .{ @max(a[0], b[0]), @max(a[1], b[1]), @max(a[2], b[2]) } };
    }

    pub fn move(self: Box, by: [3]f64) Box {
        return .{ .min = .{ self.min[0] + by[0], self.min[1] + by[1], self.min[2] + by[2] }, .max = .{ self.max[0] + by[0], self.max[1] + by[1], self.max[2] + by[2] } };
    }

    /// AABB.expandTowards.
    pub fn expandTowards(self: Box, by: [3]f64) Box {
        var result = self;
        for (0..3) |axis| {
            if (by[axis] < 0) result.min[axis] += by[axis] else if (by[axis] > 0) result.max[axis] += by[axis];
        }
        return result;
    }

    pub fn inflate(self: Box, x: f64, y: f64, z: f64) Box {
        return .{ .min = .{ self.min[0] - x, self.min[1] - y, self.min[2] - z }, .max = .{ self.max[0] + x, self.max[1] + y, self.max[2] + z } };
    }

    /// AABB.intersects, strict on every axis.
    pub fn intersects(self: Box, other: Box) bool {
        return self.min[0] < other.max[0] and self.max[0] > other.min[0] and
            self.min[1] < other.max[1] and self.max[1] > other.min[1] and
            self.min[2] < other.max[2] and self.max[2] > other.min[2];
    }
};

/// A player's box, standing or sneaking, as its pose makes it.
pub fn playerBox(player: *const @import("players").player_state.Player) Box {
    return makeBox(.{ player.position.x, player.position.y, player.position.z }, 0.6, if (player.flags.sneaking) 1.5 else 1.8);
}

/// EntityDimensions.makeBoundingBox, which halves the width as a float.
pub fn makeBox(position: [3]f64, width: f32, height: f32) Box {
    const half: f64 = width / 2.0;
    return .{ .min = .{ position[0] - half, position[1], position[2] - half }, .max = .{ position[0] + half, position[1] + height, position[2] + half } };
}

/// Blocks held in memory, for tests that build a world of their own.
pub const Volume = struct {
    size: [3]i32,
    /// By (y * size z + z) * size x + x.
    states: []const u16,

    pub fn get(self: *const Volume, x: i32, y: i32, z: i32, air: u16) u16 {
        if (x < 0 or y < 0 or z < 0 or x >= self.size[0] or y >= self.size[1] or z >= self.size[2]) return air;
        return self.states[@intCast((y * self.size[2] + z) * self.size[0] + x)];
    }
};

/// The sections around a place, each found once, for many reads near it while no block changes,
/// as an explosion's exposure clips make: a read past them goes to the world.
pub const Grid = struct {
    /// Sections along each axis: an explosion's reach of 17 blocks either side and an entity's
    /// width more spans four at most.
    pub const span = 4;
    world: u32 = 0,
    /// The first section's coordinates.
    base: [3]i32 = .{ 0, 0, 0 },
    /// By (y * span + z) * span + x, the section's blocks, none where it is not in memory.
    sections: [span * span * span]?chunks.section_tables.View = @splat(null),
    /// By the same index, a bit for each section marked as holding a state that may have a
    /// collision shape: where none is, a clip against colliders meets nothing.
    shaped: u64 = 0,
    /// By the same index, a bit a cell for whether its state may have a collision shape, made for a
    /// marked section once its cells were asked of as often as making it reads rows, 256. Measured
    /// against making it at once and after 4,096 asks, this cut exposure clips by 30 to 40 percent.
    cells: [span * span * span][chunks.section_tables.cells / 64]u64 = undefined,
    built: u64 = 0,
    asked: [span * span * span]u16 = undefined,
    /// The store they were found in, and its stamp then, which any set since has raised.
    owner: *const chunks.Sections = undefined,
    stamp: u64 = 0,
    filled: bool = false,

    /// The sections holding the cells from first to last, found now: whether they fit.
    pub fn fill(self: *Grid, loaded: *const WorldBlocks, world: u32, first: [3]i32, last: [3]i32) bool {
        self.filled = false;
        const low: [3]i32 = .{ first[0] >> 4, first[1] >> 4, first[2] >> 4 };
        for (low, last) |section, cell| if ((cell >> 4) - section >= span) return false;
        self.world = world;
        self.base = low;
        self.owner = &loaded.sections;
        self.stamp = loaded.sections.stamp;
        self.shaped = 0;
        self.built = 0;
        @memset(&self.asked, 0);
        for (&self.sections, 0..) |*section, index| {
            const at: [3]i32 = .{ low[0] + @as(i32, @intCast(index % span)), low[1] + @as(i32, @intCast(index / (span * span))), low[2] + @as(i32, @intCast(index / span % span)) };
            const place = loaded.place(world, at[0], at[1], at[2]) orelse {
                section.* = null;
                continue;
            };
            section.* = loaded.view(place);
            if (loaded.sections.marksOf(place.row, place.section) & mob_blocks.mark_shaped != 0) self.shaped |= @as(u64, 1) << @intCast(index);
        }
        self.filled = true;
        return true;
    }

    /// A block it holds, air where its section is not in memory; null past it, or once any block
    /// was set since it was filled, as a hurt entity's death may set one.
    pub fn get(self: *const Grid, world: u32, x: i32, y: i32, z: i32, air: u16) ?u16 {
        if (!self.filled or world != self.world) return null;
        const at: [3]i32 = .{ (x >> 4) - self.base[0], (y >> 4) - self.base[1], (z >> 4) - self.base[2] };
        for (at) |axis| if (axis < 0 or axis >= span) return null;
        if (self.owner.stamp != self.stamp) return null;
        const section = self.sections[@intCast((at[1] * span + at[2]) * span + at[0])] orelse return air;
        return section.get(chunks.localIndex(.{ .x = x, .y = y, .z = z }));
    }

    /// Itself, if it holds the cells from first to last as they stand now in the world: for a
    /// walk that asks `shapeless` and `clear` of them, which check none of that again.
    pub fn holding(self: *Grid, world: u32, first: [3]i32, last: [3]i32) ?*Grid {
        if (!self.filled or world != self.world or self.owner.stamp != self.stamp) return null;
        for (0..3) |axis| {
            if ((first[axis] >> 4) - self.base[axis] < 0 or (last[axis] >> 4) - self.base[axis] >= span) return null;
        }
        return self;
    }

    /// Whether no section holding the cells from first to last, which it holds, is marked as
    /// holding anything with a collision shape.
    pub fn shapeless(self: *const Grid, first: [3]i32, last: [3]i32) bool {
        var y = (first[1] >> 4) - self.base[1];
        while (y <= (last[1] >> 4) - self.base[1]) : (y += 1) {
            var z = (first[2] >> 4) - self.base[2];
            while (z <= (last[2] >> 4) - self.base[2]) : (z += 1) {
                var x = (first[0] >> 4) - self.base[0];
                while (x <= (last[0] >> 4) - self.base[0]) : (x += 1) {
                    if (self.shaped >> @intCast((y * span + z) * span + x) & 1 != 0) return false;
                }
            }
        }
        return true;
    }

    /// Whether a cell it holds has nothing with a collision shape, by its section's mark, then by
    /// the section's cells once they are made.
    pub fn clear(self: *Grid, cell: [3]i32, blocks: *const MobBlocks) bool {
        const at: [3]i32 = .{ (cell[0] >> 4) - self.base[0], (cell[1] >> 4) - self.base[1], (cell[2] >> 4) - self.base[2] };
        for (at) |axis| assert(axis >= 0 and axis < span);
        const index: u6 = @intCast((at[1] * span + at[2]) * span + at[0]);
        if (self.shaped >> index & 1 == 0) return true;
        if (!self.made(index, blocks, 1)) return false;
        const local = chunks.localIndex(.{ .x = cell[0], .y = cell[1], .z = cell[2] });
        return self.cells[index][local / 64] >> @intCast(local % 64) & 1 == 0;
    }

    /// Whether nothing among the cells from first to last, which it holds, has a collision shape:
    /// by its sections' marks, then by their cells a row along x at a time. Each row counts toward
    /// making a section's cells as a cell asked of does.
    pub fn boxClear(self: *Grid, first: [3]i32, last: [3]i32, blocks: *const MobBlocks) bool {
        var section_y = first[1] >> 4;
        while (section_y <= last[1] >> 4) : (section_y += 1) {
            var section_z = first[2] >> 4;
            while (section_z <= last[2] >> 4) : (section_z += 1) {
                var section_x = first[0] >> 4;
                while (section_x <= last[0] >> 4) : (section_x += 1) {
                    const at: [3]i32 = .{ section_x - self.base[0], section_y - self.base[1], section_z - self.base[2] };
                    for (at) |axis| assert(axis >= 0 and axis < span);
                    const index: u6 = @intCast((at[1] * span + at[2]) * span + at[0]);
                    if (self.shaped >> index & 1 == 0) continue;
                    // The cells within this section, by their place in it.
                    const origin: [3]i32 = .{ section_x * 16, section_y * 16, section_z * 16 };
                    var low: [3]u4 = undefined;
                    var high: [3]u4 = undefined;
                    for (0..3) |axis| {
                        low[axis] = @intCast(@max(first[axis], origin[axis]) - origin[axis]);
                        high[axis] = @intCast(@min(last[axis], origin[axis] + 15) - origin[axis]);
                    }
                    const rows = (@as(u16, high[1] - low[1]) + 1) * (@as(u16, high[2] - low[2]) + 1);
                    if (!self.made(index, blocks, rows)) return false;
                    const columns: u16 = @truncate((@as(u32, 0xffff) >> @intCast(15 - @as(u5, high[0] - low[0]))) << low[0]);
                    const bits = &self.cells[index];
                    for (@as(usize, low[1])..@as(usize, high[1]) + 1) |y| {
                        for (@as(usize, low[2])..@as(usize, high[2]) + 1) |z| {
                            const row = y * 16 + z;
                            if (@as(u16, @truncate(bits[row / 4] >> @intCast(row % 4 * 16))) & columns != 0) return false;
                        }
                    }
                }
            }
        }
        return true;
    }

    /// Whether a marked section's cells are made, making them once it was asked of as often as
    /// making them reads rows, counting `asks` more now.
    fn made(self: *Grid, index: u6, blocks: *const MobBlocks, asks: u16) bool {
        if (self.built >> index & 1 != 0) return true;
        self.asked[index] +|= asks;
        if (self.asked[index] < chunks.section_tables.cells / 16) return false;
        const section = self.sections[index].?;
        const bits = &self.cells[index];
        @memset(bits, 0);
        for (0..chunks.section_tables.cells / 16) |row| {
            for (section.row(@intCast(row)), 0..) |state, column| {
                if (blocks.mayCollide(state)) bits[row / 4] |= @as(u64, 1) << @intCast(row % 4 * 16 + column);
            }
        }
        self.built |= @as(u64, 1) << index;
        return true;
    }
};

/// Blocks as they stood before edits that came later, laid over the latest state. A path an
/// edit recomputes sees the world as of that edit, as vanilla finds it in the middle of a batch.
pub const Overlay = struct {
    /// By world, x, z and y, as many as were edited, in pages of the tick's pool. Hashed, since paths
    /// ask it of nearly every block they read (measured 2 to 4 times faster than a sorted set).
    states: lightning_rod_system.HashIndex(Pages, u128, u16),

    pub fn init(allocator: std.mem.Allocator, pool: *Pages.Pool) !Overlay {
        return .{ .states = try .init(allocator, pool) };
    }

    fn key(world: u32, x: i32, y: i32, z: i32) u128 {
        const flip = 0x8000_0000;
        return @as(u128, world) << 96 | @as(u128, @as(u32, @bitCast(x)) ^ flip) << 64 | @as(u128, @as(u32, @bitCast(z)) ^ flip) << 32 | (@as(u32, @bitCast(y)) ^ flip);
    }

    pub fn get(self: *const Overlay, world: u32, x: i32, y: i32, z: i32) ?u16 {
        return if (self.states.get(key(world, x, y, z))) |state| state.* else null;
    }

    /// The world right after edit `at`: each block edited later holds the state the first of
    /// those edits replaced.
    pub fn layAfter(self: *Overlay, edits: []const Edit, at: usize) !void {
        assert(at < edits.len);
        self.states.clear();
        // From the last edit back, so the earliest one after `at` at each block wins.
        var later = edits.len;
        while (later > at + 1) {
            later -= 1;
            const edit = edits[later];
            (try self.states.getOrAdd(key(edit.world, edit.position[0], edit.position[1], edit.position[2]))).value.* = edit.previous;
        }
    }

    /// An edit made after every one laid, taken in their order: the world before it shows
    /// where no earlier edit after `at` did.
    pub fn layLater(self: *Overlay, world: u32, position: [3]i32, previous: u16) !void {
        const entry = try self.states.getOrAdd(key(world, position[0], position[1], position[2]));
        if (!entry.existing) entry.value.* = previous;
    }
};

/// A block edit held for paths to answer.
pub const Edit = struct {
    world: u32,
    position: [3]i32,
    /// The state it replaced.
    previous: u16,
    /// Whether it changed a collision shape, which is what paths answer.
    collision: bool,
    game_time: i64,
};

test "an overlay shows the world right after each edit of a batch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pool = try arena.allocator().create(Pages.Pool);
    pool.* = try .init(arena.allocator(), 4 * Pages.page_bytes);
    var overlay = try Overlay.init(arena.allocator(), pool);
    // A door's two halves open, then the lower one closes again, all in one batch.
    const edits = [_]Edit{
        .{ .world = 0, .position = .{ 4, 64, 4 }, .previous = 10, .collision = true, .game_time = 7 },
        .{ .world = 0, .position = .{ 4, 65, 4 }, .previous = 20, .collision = true, .game_time = 7 },
        .{ .world = 0, .position = .{ 4, 64, 4 }, .previous = 11, .collision = true, .game_time = 7 },
    };
    try overlay.layAfter(&edits, 0);
    try std.testing.expectEqual(@as(?u16, 11), overlay.get(0, 4, 64, 4));
    try std.testing.expectEqual(@as(?u16, 20), overlay.get(0, 4, 65, 4));
    try std.testing.expectEqual(@as(?u16, null), overlay.get(1, 4, 64, 4));
    try overlay.layAfter(&edits, 1);
    try std.testing.expectEqual(@as(?u16, 11), overlay.get(0, 4, 64, 4));
    try std.testing.expectEqual(@as(?u16, null), overlay.get(0, 4, 65, 4));
    try overlay.layAfter(&edits, 2);
    try std.testing.expectEqual(@as(usize, 0), overlay.states.len);
}

/// The blocks around one mob, read once as its tick begins, which its body then reads many times
/// over: collisions, the block it stands on, fluids, what it is inside. Reads outside fall
/// through to the world, and edits during the tick change it as they change the world.
pub const Window = struct {
    world: u32 = 0,
    origin: [3]i32 = .{ 0, 0, 0 },
    states: [width * height * width]u16 = undefined,
    /// What the sections it reads from may hold, by mob_blocks' marks.
    marks: u8 = 0xff,
    /// The stamps of the up to eight sections it spans, 0 for one past the world's height or not in
    /// memory: while each is unchanged, so is it. Not filled from any when read block by block.
    stamps: [8]u64 = undefined,
    /// Where each of those with a stamp lies, so a check of it finds no column again.
    places: [8]@import("world_blocks").world_blocks.Place = undefined,
    stamped: bool = false,
    /// By row, (dy * width + dz), a bit by dx for each cell whose state may have a collision shape,
    /// as MobBlocks.mayCollide has it: what a scan for shapes reads, and air it passes by.
    shaped: [height * width]u8 = undefined,
    /// The blocks it classes its cells by, once filled.
    blocks: ?*const MobBlocks = null,

    /// Two blocks either side of the mob's block, and from two below its feet to three above,
    /// which covers a walking body's collision cells.
    const width = 5;
    const height = 6;

    /// Whether every section it was filled from is as it was then, so a fill now would make it
    /// again.
    pub fn unchanged(self: *const Window, loaded: *const WorldBlocks) bool {
        if (!self.stamped) return false;
        const base: [3]i32 = .{ @divFloor(self.origin[0], 16), @divFloor(self.origin[1], 16), @divFloor(self.origin[2], 16) };
        for (self.stamps, self.places, 0..) |stamp, place, which| {
            const key = self.spanned(base, which) orelse continue;
            if (stamp == 0) {
                if (stampOf(loaded, self.world, key) != 0) return false;
                continue;
            }
            // Stamps are never given twice, and a column gone takes its stamps with it.
            if (!loaded.thereRow(place.row) or loaded.sections.stampOf(place.row, place.section) != stamp) return false;
        }
        return true;
    }

    /// One of the eight sections it may reach into, if it does.
    fn spanned(self: *const Window, base: [3]i32, which: usize) ?[3]i32 {
        const key = sectionKey(base, which);
        const last: [3]i32 = .{ self.origin[0] + width - 1, self.origin[1] + height - 1, self.origin[2] + width - 1 };
        for (key, last) |section, cell_at| if (section > @divFloor(cell_at, 16)) return null;
        return key;
    }

    fn stampOf(loaded: *const WorldBlocks, world: u32, key: [3]i32) u64 {
        const at = loaded.place(world, key[0], key[1], key[2]) orelse return 0;
        return loaded.sections.stampOf(at.row, at.section);
    }

    pub fn fill(self: *Window, level: *const Level, at: [3]i32) !void {
        assert(level.window == null and level.overlay == null);
        self.world = level.world;
        self.origin = .{ at[0] - 2, at[1] - 2, at[2] - 2 };
        self.stamped = false;
        // Classed once whole, so an edit to a window a failed fill left classes nothing.
        self.blocks = null;
        const loaded = level.loaded orelse {
            // Worlds held in memory, for tests, read block by block, marked by what they hold.
            self.marks = 0;
            for (0..height) |dy| for (0..width) |dz| for (0..width) |dx| {
                const state = try level.state(self.origin[0] + @as(i32, @intCast(dx)), self.origin[1] + @as(i32, @intCast(dy)), self.origin[2] + @as(i32, @intCast(dz)));
                self.states[(dy * width + dz) * width + dx] = state;
                self.marks |= level.blocks.marks[state];
            };
            return self.classifyAll(level.blocks);
        };
        // The window spans at most two sections along each axis. One not in memory, as past the world's
        // height, reads as air, which collides with nothing, as vanilla passes by chunks not loaded.
        const base: [3]i32 = .{ @divFloor(self.origin[0], 16), @divFloor(self.origin[1], 16), @divFloor(self.origin[2], 16) };
        var cells: [8]?chunks.section_tables.Cells = @splat(null);
        self.marks = 0;
        for (&cells, &self.stamps, &self.places, 0..) |*section, *stamp, *found, which| {
            const key = self.spanned(base, which) orelse continue;
            const place = loaded.place(level.world, key[0], key[1], key[2]) orelse {
                stamp.* = 0;
                continue;
            };
            stamp.* = loaded.sections.stampOf(place.row, place.section);
            found.* = place;
            section.* = loaded.view(place).blocks;
            self.marks |= loaded.sections.marksOf(place.row, place.section);
        }
        self.stamped = true;
        const split = @min(width, @as(usize, @intCast(16 - @mod(self.origin[0], 16))));
        for (0..height) |dy| {
            const y = self.origin[1] + @as(i32, @intCast(dy));
            const ky: usize = @intCast(@divFloor(y, 16) - base[1]);
            for (0..width) |dz| {
                const z = self.origin[2] + @as(i32, @intCast(dz));
                const kz: usize = @intCast(@divFloor(z, 16) - base[2]);
                const row = self.states[(dy * width + dz) * width ..][0..width];
                const local: usize = @intCast(@mod(y, 16) * 256 + @mod(z, 16) * 16);
                for (0..2) |kx| {
                    const begin: usize = if (kx == 0) 0 else split;
                    const end: usize = if (kx == 0) split else width;
                    if (begin >= end) continue;
                    const section = cells[(ky * 2 + kz) * 2 + kx] orelse {
                        @memset(row[begin..end], level.air);
                        continue;
                    };
                    const start: usize = local + @as(usize, @intCast(@mod(self.origin[0] + @as(i32, @intCast(begin)), 16)));
                    for (row[begin..end], start..) |*state, index| state.* = section.get(@intCast(index));
                }
            }
        }
        self.classifyAll(level.blocks);
    }

    fn classifyAll(self: *Window, blocks: *const MobBlocks) void {
        self.blocks = blocks;
        for (0..height * width) |row| self.classify(row);
    }

    /// Sets a row's bits in `shaped` by its states.
    fn classify(self: *Window, row: usize) void {
        const blocks = self.blocks.?;
        var bits: u8 = 0;
        for (self.states[row * width ..][0..width], 0..) |state, dx| {
            if (blocks.mayCollide(state)) bits |= @as(u8, 1) << @intCast(dx);
        }
        self.shaped[row] = bits;
    }

    /// Of the cells from x `from` to `to` of a row it covers, those that may have a collision
    /// shape, a bit each from `from` up.
    pub fn shapedIn(self: *const Window, from: i32, to: i32, y: i32, z: i32) u8 {
        assert(from <= to);
        const row: usize = @intCast((y - self.origin[1]) * width + (z - self.origin[2]));
        const low: u3 = @intCast(from - self.origin[0]);
        const count: u4 = @intCast(to - from + 1);
        return (self.shaped[row] >> low) & @as(u8, @intCast((@as(u16, 1) << count) - 1));
    }

    fn sectionKey(base: [3]i32, which: usize) [3]i32 {
        return .{ base[0] + @as(i32, @intCast(which & 1)), base[1] + @as(i32, @intCast(which >> 2)), base[2] + @as(i32, @intCast((which >> 1) & 1)) };
    }

    fn slot(self: *const Window, world: u32, x: i32, y: i32, z: i32) ?usize {
        if (world != self.world) return null;
        const dx = x -% self.origin[0];
        const dy = y -% self.origin[1];
        const dz = z -% self.origin[2];
        if (@as(u32, @bitCast(dx)) >= width or @as(u32, @bitCast(dy)) >= height or @as(u32, @bitCast(dz)) >= width) return null;
        return @intCast((dy * width + dz) * width + dx);
    }

    /// Whether every cell from first to last, inclusive, lies in the window.
    /// Whether it is the window `fill` makes around a block.
    pub fn around(self: *const Window, world: u32, at: [3]i32) bool {
        return self.world == world and std.meta.eql(self.origin, [3]i32{ at[0] - 2, at[1] - 2, at[2] - 2 });
    }

    /// Debug: whether every cell reads as the level does without it, as one filled now would.
    pub fn matches(self: *const Window, level: *const Level) !bool {
        assert(level.window == null);
        for (0..height) |dy| for (0..width) |dz| for (0..width) |dx| {
            const x = self.origin[0] + @as(i32, @intCast(dx));
            const y = self.origin[1] + @as(i32, @intCast(dy));
            const z = self.origin[2] + @as(i32, @intCast(dz));
            const state = try level.state(x, y, z);
            if (self.states[(dy * width + dz) * width + dx] != state) return false;
            // Its marks rule out only what none of its cells holds.
            if (level.blocks.marks[state] & ~self.marks != 0) return false;
        };
        for (0..height * width) |row| {
            var bits: u8 = 0;
            for (self.states[row * width ..][0..width], 0..) |state, dx| {
                if (level.blocks.mayCollide(state)) bits |= @as(u8, 1) << @intCast(dx);
            }
            if (bits != self.shaped[row]) return false;
        }
        return true;
    }

    pub fn covers(self: *const Window, world: u32, first: [3]i32, last: [3]i32) bool {
        if (world != self.world) return false;
        return first[0] >= self.origin[0] and first[1] >= self.origin[1] and first[2] >= self.origin[2] and
            last[0] < self.origin[0] + width and last[1] < self.origin[1] + height and last[2] < self.origin[2] + width;
    }

    /// A cell the window covers.
    pub fn cell(self: *const Window, x: i32, y: i32, z: i32) u16 {
        return self.states[@intCast(((y - self.origin[1]) * height_stride + (z - self.origin[2])) * width + (x - self.origin[0]))];
    }

    const height_stride = width;

    pub fn get(self: *const Window, world: u32, x: i32, y: i32, z: i32) ?u16 {
        return self.states[self.slot(world, x, y, z) orelse return null];
    }

    pub fn edit(self: *Window, world: u32, position: [3]i32, state: u16) void {
        const at = self.slot(world, position[0], position[1], position[2]) orelse return;
        self.states[at] = state;
        // Its sections now may hold the new state, as the world marks them for the edit. Unclassed,
        // as a failed fill leaves it, it rules nothing out.
        const blocks = self.blocks orelse {
            self.marks = 0xff;
            return;
        };
        self.marks |= blocks.marks[state];
        self.classify(at / width);
    }
};

test "an edit inside a window marks it for what the edit put there" {
    const air: u16 = 0;
    const water: u16 = 1;
    var marks = [_]u8{ 0, mob_blocks.mark_fluid };
    var shaped = [_]u64{0};
    const blocks: MobBlocks = .{ .states = &.{}, .block_definitions = undefined, .marks = &marks, .shaped = &shaped, .trapdoors = &.{}, .campfires = &.{} };
    var states: [16 * 16 * 16]u16 = @splat(air);
    const volume: Volume = .{ .size = .{ 16, 16, 16 }, .states = &states };
    var level: Level = .{ .loaded = null, .volume = &volume, .blocks = &blocks, .world = 0, .minimum_y = 0, .height = 16, .air = air };
    var window: Window = .{};
    try window.fill(&level, .{ 8, 8, 8 });
    level.window = &window;
    const first: [3]i32 = .{ 7, 7, 7 };
    const last: [3]i32 = .{ 9, 9, 9 };
    try std.testing.expect(window.covers(0, first, last));
    try std.testing.expect(try level.without(mob_blocks.mark_fluid, first, last));
    // The world takes the edit, then the window is told of it.
    states[(8 * 16 + 8) * 16 + 8] = water;
    window.edit(0, .{ 8, 8, 8 }, water);
    try std.testing.expectEqual(water, try level.state(8, 8, 8));
    try std.testing.expect(!try level.without(mob_blocks.mark_fluid, first, last));
    level.window = null;
    try std.testing.expect(try window.matches(&level));
}

/// The world as a body reads it.
pub const Level = struct {
    /// The blocks in memory, none for a level that is a volume.
    loaded: ?*const WorldBlocks,
    volume: ?*const Volume = null,
    overlay: ?*const Overlay = null,
    window: ?*const Window = null,
    grid: ?*Grid = null,
    /// Room to gather colliders in, which moving bodies need and too large to fill on the stack.
    colliders: ?*Colliders = null,
    blocks: *const MobBlocks,
    world: u32,
    minimum_y: i32,
    height: i32,
    air: u16,
    /// The world border in this world, if bodies collide with one.
    border: ?Bounds = null,
    /// The entities bodies collide with, Level.getEntityCollisions; none, and they collide with
    /// none.
    entities: ?EntitySource = null,
    /// BiomeManager.biomeZoomSeed: the hashed seed clients are sent, which blends biome borders.
    biome_zoom_seed: i64 = 0,
    /// The section of the blocks in memory the last read found, for reads near each other, as a
    /// body's are: none, and every read finds its section.
    nearest: ?*Nearest = null,

    /// Outside the world's height a level reads void air, which collides with nothing. A read of
    /// the section the last one found, with nothing read from elsewhere first, is made in place.
    pub inline fn state(self: *const Level, x: i32, y: i32, z: i32) !u16 {
        if (self.nearest) |nearest| if (self.overlay == null and self.window == null and self.grid == null and self.volume == null) {
            if (y < self.minimum_y or y >= self.minimum_y + self.height) return self.air;
            if (nearest.held(self.loaded.?, self.world, .{ .x = x, .y = y, .z = z })) |found| return found;
        };
        return self.stateFound(x, y, z);
    }

    fn stateFound(self: *const Level, x: i32, y: i32, z: i32) !u16 {
        if (y < self.minimum_y or y >= self.minimum_y + self.height) return self.air;
        if (self.overlay) |overlay| if (overlay.get(self.world, x, y, z)) |earlier| return earlier;
        if (self.window) |window| if (window.get(self.world, x, y, z)) |near| return near;
        if (self.grid) |grid| if (grid.get(self.world, x, y, z, self.air)) |near| return near;
        if (self.volume) |volume| return volume.get(x, y, z, self.air);
        const loaded = self.loaded.?;
        if (self.nearest) |nearest| return nearest.get(loaded, self.world, .{ .x = x, .y = y, .z = z }) orelse self.air;
        return loaded.get(self.world, .{ .x = x, .y = y, .z = z }) orelse self.air;
    }

    /// The grid, where it holds the cells from first to last as this level reads them: none
    /// where blocks are read from elsewhere first.
    pub fn gridHolding(self: *const Level, first: [3]i32, last: [3]i32) ?*Grid {
        if (self.overlay != null or self.window != null) return null;
        const grid = self.grid orelse return null;
        return grid.holding(self.world, first, last);
    }

    /// Whether none of the cells from first to last is marked with any of the bits, by the marks
    /// of the sections they lie in, so a scan for them there would find nothing. Blocks as they
    /// stood before an edit are not marked, so under an overlay nothing is ruled out.
    pub fn without(self: *const Level, marks: u8, first: [3]i32, last: [3]i32) !bool {
        if (self.overlay != null) return false;
        return (try self.marked(first, last)) & marks == 0;
    }

    /// What the sections holding the cells from first to last may hold, by mob_blocks' marks: the
    /// window's when it covers them, else each section's, else anything.
    pub fn marked(self: *const Level, first: [3]i32, last: [3]i32) !u8 {
        if (self.window) |window| if (window.covers(self.world, first, last)) return window.marks;
        const loaded = self.loaded orelse return 0xff;
        const bottom = @divFloor(self.minimum_y, 16);
        const top = @divFloor(self.minimum_y + self.height - 1, 16);
        var result: u8 = 0;
        var y = @max(@divFloor(first[1], 16), bottom);
        while (y <= @min(@divFloor(last[1], 16), top)) : (y += 1) {
            var z = @divFloor(first[2], 16);
            while (z <= @divFloor(last[2], 16)) : (z += 1) {
                var x = @divFloor(first[0], 16);
                while (x <= @divFloor(last[0], 16)) : (x += 1) {
                    const at = loaded.place(self.world, x, y, z) orelse continue;
                    result |= loaded.sections.marksOf(at.row, at.section);
                }
            }
        }
        return result;
    }

    /// LevelReader.getBiome, by BiomeManager.getBiome: of the eight biome cells around a block,
    /// the one nearest it once each is moved by a hash of the zoom seed, as vanilla blends biome
    /// borders. Null for a level held in memory, or a section stored without biomes.
    pub fn biome(self: *const Level, position: [3]i32) !?u16 {
        return self.noiseBiome(zoomedCell(self.biome_zoom_seed, position));
    }

    /// ChunkAccess.getNoiseBiome: the biome cell at quart coordinates, its height kept within the
    /// world's.
    fn noiseBiome(self: *const Level, quart: [3]i32) !?u16 {
        const loaded = self.loaded orelse return null;
        const lowest = self.minimum_y >> 2;
        const highest = lowest + (self.height >> 2) - 1;
        return loaded.biome(self.world, .{ quart[0], std.math.clamp(quart[1], lowest, highest), quart[2] });
    }

    pub fn fluid(self: *const Level, x: i32, y: i32, z: i32) !game_data.physics_data.State {
        return game_data.physics.get(try self.state(x, y, z));
    }
};

/// BiomeManager.getBiome's choice: of the eight biome cells around a block, in quart coordinates,
/// the one nearest it once each is moved by a hash of the zoom seed, the first of equals.
pub fn zoomedCell(seed: i64, position: [3]i32) [3]i32 {
    const shifted: [3]i32 = .{ position[0] - 2, position[1] - 2, position[2] - 2 };
    var base: [3]i32 = undefined;
    var fraction: [3]f64 = undefined;
    for (0..3) |axis| {
        base[axis] = shifted[axis] >> 2;
        fraction[axis] = @as(f64, @floatFromInt(shifted[axis] & 3)) / 4.0;
    }
    var nearest: [3]i32 = base;
    var best = std.math.inf(f64);
    for (0..8) |corner| {
        const far = [3]bool{ corner & 4 != 0, corner & 2 != 0, corner & 1 != 0 };
        var cell: [3]i32 = undefined;
        var offset: [3]f64 = undefined;
        for (0..3) |axis| {
            cell[axis] = if (far[axis]) base[axis] + 1 else base[axis];
            offset[axis] = if (far[axis]) fraction[axis] - 1.0 else fraction[axis];
        }
        const distance = fiddledDistance(seed, cell, offset);
        if (best > distance) {
            nearest = cell;
            best = distance;
        }
    }
    return nearest;
}

/// BiomeManager.getFiddledDistance: how far a cell's corner, moved by its hash, is from the block.
fn fiddledDistance(seed: i64, cell: [3]i32, offset: [3]f64) f64 {
    var hash = nextLcg(seed, cell[0]);
    hash = nextLcg(hash, cell[1]);
    hash = nextLcg(hash, cell[2]);
    hash = nextLcg(hash, cell[0]);
    hash = nextLcg(hash, cell[1]);
    hash = nextLcg(hash, cell[2]);
    const x = fiddle(hash);
    hash = nextLcg(hash, seed);
    const y = fiddle(hash);
    hash = nextLcg(hash, seed);
    const z = fiddle(hash);
    return square(offset[2] + z) + square(offset[1] + y) + square(offset[0] + x);
}

/// LinearCongruentialGenerator.next.
fn nextLcg(state: i64, add: i64) i64 {
    return state *% (state *% 6364136223846793005 +% 1442695040888963407) +% add;
}

/// BiomeManager.getFiddle.
fn fiddle(hash: i64) f64 {
    return (@as(f64, @floatFromInt(@mod(hash >> 24, 1024))) / 1024.0 - 0.5) * 0.9;
}

fn square(value: f64) f64 {
    return value * value;
}

/// What a collision query knows about the entity, EntityCollisionContext: for the few blocks whose
/// collision shape depends on it, and for the entities it collides with.
pub const Context = struct {
    bottom: f64 = 0,
    fall_distance: f64 = 0,
    /// CollisionContext.empty, for queries with no entity: only solid entities count, as
    /// EntitySelector.CAN_BE_COLLIDED_WITH, and the border not at all.
    empty: bool = false,
    /// The entity's slot, which it does not collide with, nor with what rides with it.
    slot: u32 = no_slot,
    /// AbstractBoat.canCollideWith, canVehicleCollide: it collides with pushable entities too.
    vehicle: bool = false,
};

pub const no_slot = std.math.maxInt(u32);

const Pages = chunks.section_tables.Pages;
const lightning_rod_system = @import("lightning_rod").system;
/// Boxes of entities a move meets, as many as there are, in pages of the tick's pool.
pub const Boxes = Pages.Array(Box);
/// Heights a step may go to, as many as the edges give, in pages of the tick's pool.
pub const Heights = Pages.Array(f32);
/// None, for a question whose answer no entity changes.
pub const no_boxes: Boxes = .{ .pool = undefined, .pages = undefined, .table = undefined };

/// Level.getEntityCollisions, answered by whoever keeps the entities: the boxes of those the mover
/// collides with that meet `query`, in the level's order, into `found`.
pub const EntitySource = struct {
    context: *anyopaque,
    gather: *const fn (context: *anyopaque, world: u32, query: Box, mover: Context, found: *Found) anyerror!void,
};

/// Where a gather puts what it finds: into pages, all of it, or into room it stops at once full,
/// for a question whether there is any.
pub const Found = struct {
    list: ?*Boxes = null,
    room: []Box = &.{},
    count: usize = 0,

    /// Whether the gather may stop: its room is full.
    pub fn add(self: *Found, value: Box) !bool {
        self.count += 1;
        if (self.list) |list| {
            _ = try list.append(value);
            return false;
        }
        self.room[self.count - 1] = value;
        return self.count == self.room.len;
    }
};

/// AABB.getSize: the mean of its sides.
pub fn sizeOf(value: Box) f64 {
    return (value.max[0] - value.min[0] + (value.max[1] - value.min[1]) + (value.max[2] - value.min[2])) / 3.0;
}

/// Level.getEntityCollisions: none for a box of no size, else the source's, a little wider.
pub fn entityCollisions(level: *const Level, query: Box, context: Context, found: *Found) !void {
    if (found.list) |list| list.clear();
    found.count = 0;
    const source = level.entities orelse return;
    if (sizeOf(query) < 1.0e-7) return;
    try source.gather(source.context, level.world, query.inflate(1.0e-7, 1.0e-7, 1.0e-7), context, found);
}

/// The collision boxes of a block state at a position, for an entity.
pub fn collisionBoxes(level: *const Level, state: u16, x: i32, y: i32, z: i32, context: Context) game_data.physics.Boxes {
    if (context.empty) return contextFreeBoxes(state, x, z);
    const kind = level.blocks.get(state).kind;
    const at_y: f64 = @floatFromInt(y);
    const epsilon: f64 = @as(f32, 1.0e-5);
    switch (kind) {
        // ScaffoldingBlock.getCollisionShape. The snapshot holds the stable shape for a block
        // below the entity and the unstable bottom (or none) for a block at its feet.
        .scaffolding => {
            if (context.bottom > at_y + 1.0 - epsilon) return game_data.physics.spawnCollision(state, x, -1, z);
            if (context.bottom > at_y - epsilon) return game_data.physics.spawnCollision(state, x, 0, z);
            return .{ .offset = 0, .count = 0, .translation = @splat(0) };
        },
        // PowderSnowBlock.getCollisionShape. Mobs that cannot walk on powder snow sink in
        // unless they fall into it from high enough.
        .powder_snow => return if (context.fall_distance > 2.5) powder_snow_falling else .{ .offset = 0, .count = 0, .translation = @splat(0) },
        else => return game_data.physics.spawnCollision(state, x, 0, z),
    }
}

// PowderSnowBlock.FALLING_COLLISION_SHAPE, a box 0.9 high, is no shape the snapshot names, so
// the caller treats this marker specially.
const powder_snow_falling: game_data.physics.Boxes = .{ .offset = std.math.maxInt(u32), .count = 1, .translation = @splat(0) };
// A whole block, marked as powder snow's shape is, for states whose shape is the whole block.
const full_cube: game_data.physics.Boxes = .{ .offset = std.math.maxInt(u32) - 1, .count = 1, .translation = @splat(0) };

fn box(boxes: game_data.physics.Boxes, index: usize, x: i32, y: i32, z: i32) Box {
    const origin: [3]f64 = .{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(z) };
    if (boxes.offset == std.math.maxInt(u32)) {
        return .{ .min = origin, .max = .{ origin[0] + 1, origin[1] + @as(f64, @as(f32, 0.9)), origin[2] + 1 } };
    }
    if (boxes.offset == full_cube.offset) return .{ .min = origin, .max = .{ origin[0] + 1, origin[1] + 1, origin[2] + 1 } };
    const value = boxes.get(index);
    return .{ .min = .{ origin[0] + value[0], origin[1] + value[1], origin[2] + value[2] }, .max = .{ origin[0] + value[3], origin[1] + value[4], origin[2] + value[5] } };
}

/// A block shape BlockCollisions yields: all its boxes, at the block's position.
pub const Shape = struct {
    boxes: game_data.physics.Boxes,
    x: i32,
    y: i32,
    z: i32,

    pub fn get(self: Shape, index: usize) Box {
        return box(self.boxes, index, self.x, self.y, self.z);
    }
};

/// BlockCollisions: the shapes of blocks a query box touches, plus blocks one layer out whose
/// shapes reach in. A shape is yielded when one of its boxes overlaps the query.
pub const Shapes = struct {
    level: *const Level,
    query: Box,
    context: Context,
    first: [3]i32,
    last: [3]i32,
    /// The cells it goes over, all from `first` to `last` unless `within` says fewer.
    low: [3]i32,
    high: [3]i32,
    at: [3]i32,
    /// The window holding every cell scanned, read directly.
    inside: ?*const Window = null,
    /// No shape around reaches past its block, so only the cells inside the outer layer matter.
    inner: bool = false,
    /// Whether its cells may hold scaffolding or powder snow, by their sections' marks, whose shapes
    /// depend on the entity's bottom and fall: then what it yields holds only for its context.
    contextual: bool = true,

    pub fn init(level: *const Level, query: Box, context: Context) !Shapes {
        const first: [3]i32 = .{ mth.floor(query.min[0] - 1.0e-7) - 1, mth.floor(query.min[1] - 1.0e-7) - 1, mth.floor(query.min[2] - 1.0e-7) - 1 };
        const last: [3]i32 = .{ mth.floor(query.max[0] + 1.0e-7) + 1, mth.floor(query.max[1] + 1.0e-7) + 1, mth.floor(query.max[2] + 1.0e-7) + 1 };
        var shapes: Shapes = .{ .level = level, .query = query, .context = context, .first = first, .last = last, .low = first, .high = last, .at = first };
        if (level.window) |window| if (level.overlay == null and window.covers(level.world, first, last)) {
            shapes.inside = window;
        };
        // What its cells may hold, by their sections' marks, and anything under an overlay.
        const marks: u8 = if (level.overlay != null) 0xff else try level.marked(first, last);
        shapes.contextual = marks & mob_blocks.mark_contextual != 0;
        // SteelMC's trick: cells on the outer layer yield only shapes that reach in, and none do.
        if (marks & mob_blocks.mark_large == 0) {
            shapes.inner = true;
            shapes.first = .{ first[0] + 1, first[1] + 1, first[2] + 1 };
            shapes.last = .{ last[0] - 1, last[1] - 1, last[2] - 1 };
            shapes.low = shapes.first;
            shapes.high = shapes.last;
            shapes.at = shapes.first;
        }
        return shapes;
    }

    /// Only the cells from `low` to `high` of those it goes over, in the same order: of the shapes
    /// it would yield, those in these cells.
    pub fn within(self: *Shapes, low: [3]i32, high: [3]i32) void {
        for (0..3) |axis| {
            self.low[axis] = @max(self.first[axis], low[axis]);
            self.high[axis] = @min(self.last[axis], high[axis]);
        }
        self.at = self.low;
        if (self.low[0] > self.high[0] or self.low[2] > self.high[2]) self.at[1] = self.high[1] + 1;
    }

    pub fn next(self: *Shapes) !?Shape {
        if (self.inside) |window| return self.nextInside(window);
        while (self.at[1] <= self.high[1]) {
            const x = self.at[0];
            const y = self.at[1];
            const z = self.at[2];
            self.step();
            const edges = self.edgesOf(x, y, z) orelse continue;
            // Air, the most common cell, has no shape, and neither has a state whose shape is empty
            // for any entity, which all but scaffolding and powder snow show with no entity: a bit
            // of MobBlocks' each, read before the state's entry.
            const state = try self.level.state(x, y, z);
            if (!self.level.blocks.mayCollide(state)) continue;
            const entry = self.level.blocks.get(state);
            if (edges == 1 and !entry.flags.large_shape) continue;
            if (edges == 2 and entry.kind != .moving_piston) continue;
            // A full block, as most floors are, needs no decoding.
            const boxes = if (entry.collision == self.level.blocks.full_cube) full_cube else collisionBoxes(self.level, state, x, y, z, self.context);
            if (boxes.count == 0) continue;
            const shape: Shape = .{ .boxes = boxes, .x = x, .y = y, .z = z };
            for (0..boxes.count) |index| {
                if (shape.get(index).intersects(self.query)) return shape;
            }
        }
        return null;
    }

    /// `next` within a window, which knows the cells that may have a shape: the rest, air
    /// mostly, are passed by a row at a time.
    fn nextInside(self: *Shapes, window: *const Window) ?Shape {
        while (self.at[1] <= self.high[1]) {
            const bits = window.shapedIn(self.at[0], self.high[0], self.at[1], self.at[2]);
            if (bits == 0) {
                self.nextRow();
                continue;
            }
            const x = self.at[0] + @ctz(bits);
            const y = self.at[1];
            const z = self.at[2];
            self.at[0] = x;
            self.step();
            const edges = self.edgesOf(x, y, z) orelse continue;
            if (self.shapeAt(window.cell(x, y, z), edges, x, y, z)) |shape| return shape;
        }
        return null;
    }

    /// Past the cell `at` is on, in Cursor3D's order: x, then z, then y.
    inline fn step(self: *Shapes) void {
        self.at[0] += 1;
        if (self.at[0] > self.high[0]) self.nextRow();
    }

    inline fn nextRow(self: *Shapes) void {
        self.at[0] = self.low[0];
        self.at[2] += 1;
        if (self.at[2] > self.high[2]) {
            self.at[2] = self.low[2];
            self.at[1] += 1;
        }
    }

    /// Cursor3D's type: how many coordinates of a cell lie on the outer layer, null for a corner,
    /// which no shape reaches in from.
    inline fn edgesOf(self: *const Shapes, x: i32, y: i32, z: i32) ?u2 {
        if (self.inner) return 0;
        var edges: u2 = 0;
        if (x == self.first[0] or x == self.last[0]) edges += 1;
        if (y == self.first[1] or y == self.last[1]) edges += 1;
        if (z == self.first[2] or z == self.last[2]) edges += 1;
        return if (edges == 3) null else edges;
    }

    /// The shape of a cell's state, when one of its boxes meets the query and its cell is not on
    /// an outer layer it cannot reach in from.
    inline fn shapeAt(self: *Shapes, state: u16, edges: u2, x: i32, y: i32, z: i32) ?Shape {
        const entry = self.level.blocks.get(state);
        // What MobBlocks.mayCollide says, which a window's bits already did for its cells.
        if (entry.collision == shape_classes.empty and entry.kind != .scaffolding and entry.kind != .powder_snow) return null;
        if (edges == 1 and !entry.flags.large_shape) return null;
        if (edges == 2 and entry.kind != .moving_piston) return null;
        // A full block, as most floors are, needs no decoding.
        const boxes = if (entry.collision == self.level.blocks.full_cube) full_cube else collisionBoxes(self.level, state, x, y, z, self.context);
        if (boxes.count == 0) return null;
        const shape: Shape = .{ .boxes = boxes, .x = x, .y = y, .z = z };
        for (0..boxes.count) |index| {
            if (shape.get(index).intersects(self.query)) return shape;
        }
        return null;
    }
};

/// Shapes.collide along one axis, against every shape the query yields, the border's first.
/// A box stops the move only where it meets the box swept along the axis, so the blocks are read
/// first where it sweeps alone: a long move reads a narrow path, not all the query. What those give
/// is what all of them give, unless the move ends within the 1e-7 between shapes that makes it 0:
/// then whether a shape comes after the last that stopped it decides, and all of them are read.
fn collideAxis(level: *const Level, query: Box, context: Context, others: *const Boxes, border: ?[4]Box, moving: Box, axis: usize, distance: f64) !f64 {
    var result = distance;
    for (0..others.len) |at| {
        if (@abs(result) < 1.0e-7) return 0;
        result = collideBox(others.at(at).*, moving, axis, result);
    }
    if (border) |outside| {
        if (@abs(result) < 1.0e-7) return 0;
        for (outside) |side| result = collideBox(side, moving, axis, result);
    }
    const before_blocks = result;
    if (@abs(result) >= 1.0e-7) {
        var swept = moving;
        if (result > 0) swept.max[axis] += result else swept.min[axis] += result;
        var path: Shapes = try .init(level, query, context);
        path.within(
            .{ mth.floor(swept.min[0] - 1.0e-7) - 1, mth.floor(swept.min[1] - 1.0e-7) - 1, mth.floor(swept.min[2] - 1.0e-7) - 1 },
            .{ mth.floor(swept.max[0] + 1.0e-7) + 1, mth.floor(swept.max[1] + 1.0e-7) + 1, mth.floor(swept.max[2] + 1.0e-7) + 1 },
        );
        while (try path.next()) |shape| {
            if (@abs(result) < 1.0e-7) return 0;
            for (0..shape.boxes.count) |index| result = collideBox(shape.get(index), moving, axis, result);
        }
        if (@abs(result) >= 1.0e-7) return result;
    }
    return collideBlocks(level, query, context, moving, axis, before_blocks);
}

/// The blocks' part of Shapes.collide along one axis, every shape the query yields read.
fn collideBlocks(level: *const Level, query: Box, context: Context, moving: Box, axis: usize, distance: f64) !f64 {
    var result = distance;
    var shapes: Shapes = try .init(level, query, context);
    while (try shapes.next()) |shape| {
        if (@abs(result) < 1.0e-7) return 0;
        for (0..shape.boxes.count) |index| result = collideBox(shape.get(index), moving, axis, result);
    }
    return result;
}

/// VoxelShape.collideX for one box: how far the moving box goes along the axis before the
/// obstacle stops it, within vanilla's 1e-7 tolerance.
fn collideBox(obstacle: Box, moving: Box, axis: usize, distance: f64) f64 {
    const a = (axis + 1) % 3;
    const b = (axis + 2) % 3;
    if (obstacle.max[a] <= moving.min[a] + 1.0e-7 or obstacle.min[a] >= moving.max[a] - 1.0e-7) return distance;
    if (obstacle.max[b] <= moving.min[b] + 1.0e-7 or obstacle.min[b] >= moving.max[b] - 1.0e-7) return distance;
    if (distance > 0 and obstacle.min[axis] > moving.max[axis] - 1.0e-7) {
        const gap = obstacle.min[axis] - moving.max[axis];
        if (gap >= -1.0e-7) return @min(distance, gap);
    } else if (distance < 0 and obstacle.max[axis] < moving.min[axis] + 1.0e-7) {
        const gap = obstacle.max[axis] - moving.min[axis];
        if (gap <= 1.0e-7) return @max(distance, gap);
    }
    return distance;
}

/// ServerGamePacketListenerImpl.isPlayerCollidingWithAnythingNew: a block shape the box after a move
/// meets that the box before it did not, both a little smaller than they are.
pub fn collidesWithAnythingNew(level: *const Level, before: Box, after: Box, context: Context) !bool {
    const was = before.inflate(-1.0e-5, -1.0e-5, -1.0e-5);
    var shapes: Shapes = try .init(level, after.inflate(-1.0e-5, -1.0e-5, -1.0e-5), context);
    while (try shapes.next()) |shape| {
        var touched = false;
        for (0..shape.boxes.count) |index| touched = touched or shape.get(index).intersects(was);
        if (!touched) return true;
    }
    return false;
}

fn anyShape(level: *const Level, query: Box, context: Context) !bool {
    var shapes: Shapes = try .init(level, query, context);
    return try shapes.next() != null;
}

/// The shapes BlockCollisions yields for a query, gathered once as Entity.collectColliders does,
/// so every axis and every step height after reads them from here and not the world.
pub const Colliders = struct {
    boxes: [box_capacity]Box = undefined,
    /// The entities' boxes one move collides with, found once for all its tries, however many.
    entity_boxes: Boxes,
    /// The heights a step may go to, sorted, however many the edges give.
    heights: Heights,
    /// Where each shape's boxes end, as Shapes.collide checks its tolerance between shapes.
    ends: [box_capacity]u16 = undefined,
    box_count: usize = 0,
    shape_count: usize = 0,
    /// False when a long move met more boxes than fit, and callers walk the world instead.
    complete: bool = true,
    /// What the last gather asked, for a question after the move it gathered for: its query and
    /// world, where its block shapes begin, the cell of each, and whether its scan was of inner
    /// cells only and met no state whose shape depends on the entity.
    query: Box = undefined,
    world: u32 = 0,
    blocks_from: usize = 0,
    cells: [box_capacity][3]i32 = undefined,
    inner: bool = false,
    contextual: bool = true,
    /// Whether the last gather finished, its shapes all kept: until the next move's starts.
    fresh: bool = false,

    /// The boxes of one gather kept to go over again, past which a move walks the world instead.
    const box_capacity = 256;

    /// Its lists in pages of the tick's pool.
    pub fn init(allocator: std.mem.Allocator, pool: *Pages.Pool) !Colliders {
        return .{ .entity_boxes = try .init(allocator, pool), .heights = try .init(allocator, pool) };
    }

    /// With a small pool of its own, for bodies moved with no tick to lend one, as tests move them.
    pub fn initAlone(allocator: std.mem.Allocator) !Colliders {
        const pool = try allocator.create(Pages.Pool);
        pool.* = try .init(allocator, 4 * Pages.page_bytes);
        return init(allocator, pool);
    }

    /// Fills in place, as the boxes are too many to copy around. The other entities' boxes come
    /// first, a shape each, as Entity.collectColliders puts them.
    pub fn gather(self: *Colliders, level: *const Level, query: Box, context: Context, others: *const Boxes, border: ?[4]Box) !void {
        self.box_count = 0;
        self.shape_count = 0;
        self.complete = true;
        self.fresh = false;
        self.query = query;
        self.world = level.world;
        if (others.len > box_capacity) {
            self.complete = false;
            return;
        }
        for (0..others.len) |at| {
            const other = others.at(at).*;
            self.boxes[self.box_count] = other;
            self.box_count += 1;
            self.ends[self.shape_count] = @intCast(self.box_count);
            self.shape_count += 1;
        }
        // Entity.findCollisionsForMovement: the border's shape before the blocks'.
        if (border) |outside| {
            for (outside) |side| {
                self.boxes[self.box_count] = side;
                self.box_count += 1;
            }
            self.ends[self.shape_count] = @intCast(self.box_count);
            self.shape_count += 1;
        }
        self.blocks_from = self.shape_count;
        var shapes: Shapes = try .init(level, query, context);
        while (try shapes.next()) |shape| {
            if (self.box_count + shape.boxes.count > box_capacity) {
                self.complete = false;
                return;
            }
            for (0..shape.boxes.count) |index| {
                self.boxes[self.box_count] = shape.get(index);
                self.box_count += 1;
            }
            self.cells[self.shape_count] = .{ shape.x, shape.y, shape.z };
            self.ends[self.shape_count] = @intCast(self.box_count);
            self.shape_count += 1;
        }
        self.inner = shapes.inner;
        self.contextual = shapes.contextual;
        self.fresh = true;
    }

    /// Level.findSupportingBlock for a query within the last gather's, from the block shapes it
    /// kept: those its scan of inner cells met are every shape the query's would meet, none
    /// reaching past its block, and none depending on the entity, which may have moved since.
    /// Null when they may not be, and the world must be asked.
    pub fn supportingWithin(self: *const Colliders, level: *const Level, query: Box, position: [3]f64) ?(?[3]i32) {
        if (!self.fresh or !self.inner or self.contextual or self.world != level.world or level.overlay != null) return null;
        for (0..3) |axis| if (query.min[axis] < self.query.min[axis] or query.max[axis] > self.query.max[axis]) return null;
        var best: ?[3]i32 = null;
        var best_distance = std.math.floatMax(f64);
        var begin: usize = if (self.blocks_from == 0) 0 else self.ends[self.blocks_from - 1];
        for (self.blocks_from..self.shape_count) |shape| {
            const end = self.ends[shape];
            defer begin = end;
            const meets = for (self.boxes[begin..end]) |value| {
                if (value.intersects(query)) break true;
            } else false;
            if (!meets) continue;
            const candidate = self.cells[shape];
            const distance = centerDistance(candidate, position);
            if (distance < best_distance or (distance == best_distance and (best == null or lessBlock(best.?, candidate)))) {
                best = candidate;
                best_distance = distance;
            }
        }
        return best;
    }

    /// Shapes.collide along one axis.
    fn collideAxis(self: *const Colliders, moving: Box, axis: usize, distance: f64) f64 {
        var result = distance;
        var begin: usize = 0;
        for (self.ends[0..self.shape_count]) |end| {
            if (@abs(result) < 1.0e-7) return 0;
            for (self.boxes[begin..end]) |obstacle| result = collideBox(obstacle, moving, axis, result);
            begin = end;
        }
        return result;
    }

    /// Entity.collideWithShapes: Y first, then the larger of X and Z last.
    fn collideWith(self: *const Colliders, movement: [3]f64, start: Box) [3]f64 {
        if (self.shape_count == 0) return movement;
        var result: [3]f64 = .{ 0, 0, 0 };
        const order: [3]usize = if (@abs(movement[0]) < @abs(movement[2])) .{ 1, 2, 0 } else .{ 1, 0, 2 };
        for (order) |axis| {
            if (movement[axis] == 0) continue;
            result[axis] = self.collideAxis(start.move(result), axis, movement[axis]);
        }
        return result;
    }

    /// Entity.collectCandidateStepUpHeights: the heights above the box's bottom of shape edges
    /// no higher than the step, sorted. Shape edges are box bottoms and tops here.
    fn stepHeights(self: *Colliders, base: Box, max_up_step: f32, skip: f32) !void {
        self.heights.clear();
        for (self.boxes[0..self.box_count]) |value| try stepEdges(value, base, max_up_step, skip, &self.heights);
    }
};

/// Entity.collideWithShapes against what a query gathers, or the world itself past what fits.
fn collideWithShapes(level: *const Level, query: Box, context: Context, others: *const Boxes, movement: [3]f64, start: Box) ![3]f64 {
    const colliders = level.colliders.?;
    const border = borderFor(level, start, query);
    try colliders.gather(level, query, context, others, border);
    if (colliders.complete) return colliders.collideWith(movement, start);
    var result: [3]f64 = .{ 0, 0, 0 };
    const order: [3]usize = if (@abs(movement[0]) < @abs(movement[2])) .{ 1, 2, 0 } else .{ 1, 0, 2 };
    for (order) |axis| {
        if (movement[axis] == 0) continue;
        result[axis] = try collideAxis(level, query, context, others, border, start.move(result), axis, movement[axis]);
    }
    return result;
}

/// WorldBorder.canCollide for a body whose box is `start`, moving through `query`: near the border
/// and inside it, by the query's longer side, the border's outside as four boxes.
pub fn borderFor(level: *const Level, start: Box, query: Box) ?[4]Box {
    const bounds = level.border orelse return null;
    const x = (start.min[0] + start.max[0]) / 2;
    const z = (start.min[2] + start.max[2]) / 2;
    if (!bounds.canCollide(x, z, query.max[0] - query.min[0], query.max[2] - query.min[2])) return null;
    var boxes: [4]Box = undefined;
    for (&boxes, bounds.outside()) |*side, corners| side.* = .{ .min = corners[0], .max = corners[1] };
    return boxes;
}

/// Entity.collide, with stepping up onto blocks no higher than max_up_step: against the entities
/// Level.getEntityCollisions finds around the box expanded by the movement, every step tried
/// against the same, and the blocks and border each try finds.
pub fn collide(level: *const Level, start: Box, movement: [3]f64, context: Context, on_ground: bool, max_up_step: f32) ![3]f64 {
    // What an earlier move gathered answers nothing about this one.
    level.colliders.?.fresh = false;
    const others = &level.colliders.?.entity_boxes;
    var found: Found = .{ .list = others };
    try entityCollisions(level, start.expandTowards(movement), context, &found);
    const length_squared = movement[0] * movement[0] + movement[1] * movement[1] + movement[2] * movement[2];
    const collided = if (length_squared == 0) movement else try collideWithShapes(level, start.expandTowards(movement), context, others, movement, start);
    const blocked_x = movement[0] != collided[0];
    const blocked_y = movement[1] != collided[1];
    const blocked_z = movement[2] != collided[2];
    const landed = blocked_y and movement[1] < 0;
    if (max_up_step > 0 and (landed or on_ground) and (blocked_x or blocked_z)) {
        const base = if (landed) start.move(.{ 0, collided[1], 0 }) else start;
        var query = base.expandTowards(.{ movement[0], max_up_step, movement[2] });
        if (!landed) query = query.expandTowards(.{ 0, -@as(f64, @as(f32, 1.0e-5)), 0 });
        const colliders = level.colliders.?;
        try colliders.gather(level, query, context, others, borderFor(level, start, query));
        if (colliders.complete) try colliders.stepHeights(base, max_up_step, @floatCast(collided[1])) else try stepHeights(level, query, context, others, base, max_up_step, @floatCast(collided[1]), &colliders.heights);
        const heights = &colliders.heights;
        for (0..heights.len) |at| {
            const height = heights.at(at).*;
            const stepped = if (colliders.complete) colliders.collideWith(.{ movement[0], height, movement[2] }, base) else try collideWithShapes(level, query, context, others, .{ movement[0], height, movement[2] }, base);
            if (stepped[0] * stepped[0] + stepped[2] * stepped[2] > collided[0] * collided[0] + collided[2] * collided[2]) {
                const lowered = start.min[1] - base.min[1];
                return .{ stepped[0], stepped[1] - lowered, stepped[2] };
            }
        }
    }
    return collided;
}

/// Entity.collectCandidateStepUpHeights: the heights above the box's bottom of shape edges no
/// higher than the step, sorted. Shape edges are box bottoms and tops here.
fn stepHeights(level: *const Level, query: Box, context: Context, others: *const Boxes, base: Box, max_up_step: f32, skip: f32, output: *Heights) !void {
    output.clear();
    for (0..others.len) |at| try stepEdges(others.at(at).*, base, max_up_step, skip, output);
    var shapes: Shapes = try .init(level, query, context);
    while (try shapes.next()) |shape| {
        for (0..shape.boxes.count) |index| try stepEdges(shape.get(index), base, max_up_step, skip, output);
    }
}

/// The bottom and top of a box as heights above the base, those no higher than the step, each
/// put in its place among the heights held, once.
fn stepEdges(value: Box, base: Box, max_up_step: f32, skip: f32, output: *Heights) !void {
    for ([2]f64{ value.min[1], value.max[1] }) |coordinate| {
        const height: f32 = @floatCast(coordinate - base.min[1]);
        if (height < 0 or height == skip or height > max_up_step) continue;
        var place = output.len;
        while (place > 0 and output.at(place - 1).* > height) place -= 1;
        if (place > 0 and output.at(place - 1).* == height) continue;
        _ = try output.append(height);
        var at = output.len - 1;
        while (at > place) : (at -= 1) output.at(at).* = output.at(at - 1).*;
        output.at(place).* = height;
    }
}

/// Entity.push(Entity)'s step apart: how far the entity at `there` moves from the one at `here`,
/// x and z, the one at `here` the opposite, or none when they stand too close to tell a way.
pub fn pushApart(here: [3]f64, there: [3]f64) ?[2]f64 {
    var dx = there[0] - here[0];
    var dz = there[2] - here[2];
    var farthest = @max(@abs(dx), @abs(dz));
    if (farthest < @as(f64, @as(f32, 0.01))) return null;
    farthest = @sqrt(farthest);
    dx /= farthest;
    dz /= farthest;
    const scale = @min(1.0, 1.0 / farthest);
    dx *= scale * @as(f64, @as(f32, 0.05));
    dz *= scale * @as(f64, @as(f32, 0.05));
    return .{ dx, dz };
}

/// LivingEntity.onClimbable's blocks: a climbable block at the body's block, or an open trapdoor
/// over a ladder facing its way.
pub fn climbableAt(level: *const Level, at: [3]i32) !bool {
    const entry = level.blocks.get(try level.state(at[0], at[1], at[2]));
    if (entry.flags.climbable) return true;
    if (!entry.flags.trapdoor or !entry.flags.open) return false;
    const below = level.blocks.get(try level.state(at[0], at[1] - 1, at[2]));
    return below.kind == .ladder and below.facing == entry.facing;
}

/// Level.findSupportingBlock: of the blocks under the box, the one whose center is nearest the
/// position, ties broken toward the larger position in vanilla's order (y, then z, then x).
pub fn findSupportingBlock(level: *const Level, query: Box, context: Context, position: [3]f64) !?[3]i32 {
    var best: ?[3]i32 = null;
    var best_distance = std.math.floatMax(f64);
    var shapes: Shapes = try .init(level, query, context);
    while (try shapes.next()) |shape| {
        const candidate: [3]i32 = .{ shape.x, shape.y, shape.z };
        const distance = centerDistance(candidate, position);
        if (distance < best_distance or (distance == best_distance and (best == null or lessBlock(best.?, candidate)))) {
            best = candidate;
            best_distance = distance;
        }
    }
    return best;
}

/// Entity.checkSupportingBlock's search for a body on the ground: of the blocks under a sliver
/// below its box, findSupportingBlock's nearest; none there, and none found the tick before either,
/// the same back along the move it just made.
pub fn supportingBlock(level: *const Level, current: Box, context: Context, position: [3]f64, moved: ?[3]f64, none_before: bool) !?[3]i32 {
    const below: Box = .{ .min = .{ current.min[0], current.min[1] - 1.0e-6, current.min[2] }, .max = .{ current.max[0], current.min[1], current.max[2] } };
    if (try findSupportingBlock(level, below, context, position)) |found| return found;
    if (none_before) return null;
    const back = moved orelse return null;
    return findSupportingBlock(level, below.move(.{ -back[0], 0, -back[2] }), context, position);
}

/// supportingBlock for a body whose move just gathered its colliders, which answer it when they
/// hold every shape its searches would meet.
pub fn supportingAfterMove(level: *const Level, current: Box, context: Context, position: [3]f64, moved: ?[3]f64, none_before: bool) !?[3]i32 {
    const below: Box = .{ .min = .{ current.min[0], current.min[1] - 1.0e-6, current.min[2] }, .max = .{ current.max[0], current.min[1], current.max[2] } };
    if (try nearestGathered(level, below, context, position)) |found| return found;
    if (none_before) return null;
    const back = moved orelse return null;
    return nearestGathered(level, below.move(.{ -back[0], 0, -back[2] }), context, position);
}

/// findSupportingBlock from the colliders the move gathered, or the world past what they hold.
fn nearestGathered(level: *const Level, query: Box, context: Context, position: [3]f64) !?[3]i32 {
    const colliders = level.colliders orelse return findSupportingBlock(level, query, context, position);
    const kept = colliders.supportingWithin(level, query, position) orelse return findSupportingBlock(level, query, context, position);
    if (verify_skips) assert(std.meta.eql(kept, try findSupportingBlock(level, query, context, position)));
    return kept;
}

/// How far a block's center is from a position, squared, as Level.findSupportingBlock measures.
fn centerDistance(cell: [3]i32, position: [3]f64) f64 {
    const dx = @as(f64, @floatFromInt(cell[0])) + 0.5 - position[0];
    const dy = @as(f64, @floatFromInt(cell[1])) + 0.5 - position[1];
    const dz = @as(f64, @floatFromInt(cell[2])) + 0.5 - position[2];
    return dx * dx + dy * dy + dz * dz;
}

/// Entity.getOnPos: the block a body stands on, looked for `depth` below its feet. The block it
/// rests on, but at that depth, unless a fence there, at half a block or less, or a wall or fence
/// gate keeps the body on its own block.
pub fn onPos(level: *const Level, supporting: ?[3]i32, position: [3]f64, depth: f32) ![3]i32 {
    if (supporting) |at| {
        if (!(depth > 1.0e-5)) return at;
        const entry = level.blocks.get(try level.state(at[0], at[1], at[2]));
        if ((depth <= 0.5 and entry.flags.fence) or entry.flags.wall or entry.flags.fence_gate) return at;
        return .{ at[0], mth.floor(position[1] - depth), at[2] };
    }
    return .{ mth.floor(position[0]), mth.floor(position[1] - depth), mth.floor(position[2]) };
}

/// Vec3i.compareTo(a, b) < 0.
fn lessBlock(a: [3]i32, b: [3]i32) bool {
    if (a[1] != b[1]) return a[1] < b[1];
    if (a[2] != b[2]) return a[2] < b[2];
    return a[0] < b[0];
}

/// DismountHelper.canDismountTo: no block shape within the box, as CollisionGetter.getBlockCollisions
/// finds none, and the box within the world border.
pub fn canDismountTo(level: *const Level, query: Box, context: Context) !bool {
    if (try anyShape(level, query, context)) return false;
    const bounds = level.border orelse return true;
    return bounds.containsBox(query.min[0], query.min[2], query.max[0], query.max[2]);
}

/// Level.containsAnyLiquid: any fluid in a cell the box touches.
pub fn containsAnyLiquid(level: *const Level, target: Box) !bool {
    var x = mth.floor(target.min[0]);
    while (x < mth.ceil(target.max[0])) : (x += 1) {
        var y = mth.floor(target.min[1]);
        while (y < mth.ceil(target.max[1])) : (y += 1) {
            var z = mth.floor(target.min[2]);
            while (z < mth.ceil(target.max[2])) : (z += 1) {
                if ((try level.fluid(x, y, z)).fluid != .none) return true;
            }
        }
    }
    return false;
}

/// CollisionGetter.noCollision: no block shape, entity the body collides with, or, for a body, the
/// world border's outside within the box.
pub fn noCollision(level: *const Level, query: Box, context: Context) !bool {
    if (try anyShape(level, query, context)) return false;
    var room: [1]Box = undefined;
    var found: Found = .{ .room = &room };
    try entityCollisions(level, query, context, &found);
    if (found.count > 0) return false;
    if (context.empty) return true;
    const border = borderFor(level, query, query) orelse return true;
    for (border) |side| if (side.intersects(query)) return false;
    return true;
}

test "a box stops at a block and steps up a slab" {
    // Pure arithmetic of one obstacle, which the world tests cover end to end.
    const obstacle: Box = .{ .min = .{ 1, 0, 0 }, .max = .{ 2, 0.5, 1 } };
    const moving: Box = .{ .min = .{ 0.1, 0, 0.1 }, .max = .{ 0.9, 1.4, 0.9 } };
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), collideBox(obstacle, moving, 0, 0.3), 1e-12);
    try std.testing.expectEqual(@as(f64, -0.3), collideBox(obstacle, moving, 0, -0.3));
    try std.testing.expectEqual(@as(f64, 0.3), collideBox(obstacle, moving.move(.{ 0, 0.5, 0 }), 0, 0.3));
}

pub const contextFreeBoxes = shape_classes.contextFreeBoxes;

/// Shapes.collide along Y against the shapes a query yields, as EntityType.getYOffset asks.
pub fn collideVertical(level: *const Level, query: Box, context: Context, moving: Box, distance: f64) !f64 {
    return collideAxis(level, query, context, &no_boxes, null, moving, 1, distance);
}

test "the world border stops a body near it and leaves the far ones alone" {
    var level: Level = undefined;
    level.border = .around(0, 0, 16);
    const moving: Box = .{ .min = .{ 7.2, 64, 0.2 }, .max = .{ 7.8, 65.4, 0.8 } };
    const query = moving.expandTowards(.{ 1, 0, 0 });
    const outside = borderFor(&level, moving, query).?;
    var distance: f64 = 1;
    for (outside) |side| distance = collideBox(side, moving, 0, distance);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), distance, 1e-12);
    // Far inside, it is not in the way at all; with none, never.
    const far: Box = .{ .min = .{ 0.2, 64, 0.2 }, .max = .{ 0.8, 65.4, 0.8 } };
    try std.testing.expectEqual(@as(?[4]Box, null), borderFor(&level, far, far.expandTowards(.{ 1, 0, 0 })));
    level.border = null;
    try std.testing.expectEqual(@as(?[4]Box, null), borderFor(&level, moving, query));
}

test "a move along an axis stops where reading every shape of its query stops it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const definitions = try @import("vanilla_content").blocks.Blocks.init(allocator, .{});
    const blocks = try MobBlocks.init(allocator, definitions);
    const air: u16 = @intCast(game_data.registry.blockStateId("minecraft:air").?);
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    const side = 32;
    const states = try allocator.alloc(u16, side * side * side);
    const volume: Volume = .{ .size = .{ side, side, side }, .states = states };
    const level: Level = .{ .loaded = null, .volume = &volume, .blocks = blocks, .world = 0, .minimum_y = 0, .height = side, .air = air };
    var prng: std.Random.DefaultPrng = .init(0x7a7e);
    const random = prng.random();
    // Distances that end on a block's face, within the 1e-7 of one, or past it, as well as any.
    const offsets = [_]f64{ 0, 1.0e-8, 5.0e-8, 1.0e-7, 0.01, 0.5 };
    var settled: usize = 0;
    for (0..64) |_| {
        // Mostly air, some stone and any state at all: slabs, fences and walls that reach past
        // their block, scaffolding and powder snow that depend on the body, and moving pistons.
        for (states) |*state| state.* = switch (random.uintLessThan(u8, 10)) {
            0...6 => air,
            7 => stone,
            else => random.uintLessThan(u16, @intCast(game_data.registry.block_state_names.len)),
        };
        for (0..256) |_| {
            var position: [3]f64 = undefined;
            for (&position) |*coordinate| coordinate.* = if (random.boolean()) 4 + random.float(f64) * 24 else @as(f64, @floatFromInt(random.intRangeAtMost(i32, 4, 28))) + offsets[random.uintLessThan(usize, offsets.len)];
            const start = makeBox(position, 0.98, 0.98);
            var movement: [3]f64 = undefined;
            for (&movement) |*distance| distance.* = switch (random.uintLessThan(u8, 4)) {
                0 => (random.float(f64) - 0.5) * 28,
                1 => (random.float(f64) - 0.5) * 2,
                2 => @as(f64, @floatFromInt(random.intRangeAtMost(i32, -6, 6))) + offsets[random.uintLessThan(usize, offsets.len)],
                else => (random.float(f64) - 0.5) * 4.0e-7,
            };
            const context: Context = if (random.boolean()) .{} else .{ .bottom = position[1], .fall_distance = random.float(f64) * 4 };
            const query = start.expandTowards(movement);
            // Entity.collideWithShapes' order, each axis from where the last left the box.
            var result: [3]f64 = .{ 0, 0, 0 };
            const order: [3]usize = if (@abs(movement[0]) < @abs(movement[2])) .{ 1, 2, 0 } else .{ 1, 0, 2 };
            for (order) |axis| {
                if (movement[axis] == 0) continue;
                const moving = start.move(result);
                const read_all = try collideBlocks(&level, query, context, moving, axis, movement[axis]);
                result[axis] = try collideAxis(&level, query, context, &no_boxes, null, moving, axis, movement[axis]);
                try std.testing.expectEqual(@as(u64, @bitCast(read_all)), @as(u64, @bitCast(result[axis])));
                if (@abs(read_all) < 1.0e-7) settled += 1;
            }
        }
    }
    // Many end within the tolerance, where the path alone cannot tell.
    try std.testing.expect(settled > 1000);
}
