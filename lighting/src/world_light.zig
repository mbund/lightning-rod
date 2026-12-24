//! The light of the columns in memory, kept exact for their blocks as the tick keeps them. A section
//! of one level is only a number. Any other is 2 KiB in pages, where reads and patches find it.
//!
//! A column's light comes with its blocks, solved or read away from the tick. From then on edits
//! patch it in place, a column's at a time, against the blocks as they are after all of them: light
//! an edit not patched yet leaves behind is taken back when it is.

const std = @import("std");
const assert = std.debug.assert;
const chunks = @import("chunks");
const lighting = @import("lighting.zig");
const Reserved = @import("system").Reserved;
const patch = lighting.patch;

const Pages = chunks.section_tables.Pages;
const Cells = chunks.section_tables.Cells;

pub const sections_max = patch.sections_max;
pub const section_bytes = 2048;
pub const Layer = lighting.Layer;

/// Every light section of a column, by layer: the world's sections and one beyond each end.
pub const Sections = struct { light: [2][sections_max]patch.Light = undefined };

/// A column's blocks by world section, none where they are not in memory.
pub const Blocks = [sections_max - 2]?Cells;

pub const Outcome = union(enum) {
    /// Light sections that changed, by layer and by column of the nine.
    patched: patch.Changes,
    /// There was no memory for the sections it would have made dense. Nothing changed.
    no_memory,
    /// It reached blocks or light not in memory, or more cells than one patch may. Nothing changed.
    out_of_reach,
};

/// Dense light sections, and those another thread wrote for the tick to take over.
pub const Dense = Pages.Held([section_bytes]u8);
pub const Filled = Pages.Filled([section_bytes]u8);

/// A column's light as another thread read it: each section's level, or its index among those filled
/// of one that has more.
pub const Read = struct {
    dense: [2]u32 = .{ 0, 0 },
    levels: [2][sections_max]u4 = undefined,
    places: [2][sections_max]u32 = undefined,
};

pub const WorldLight = struct {
    /// A level, or where the section lies.
    const Ref = packed struct(u32) {
        at: u31,
        dense: bool,

        const dark: Ref = .{ .at = 0, .dense = false };
    };

    pool: *Pages.Pool,
    /// Each held by its ref.
    dense: Dense,
    /// By row, layer and light section, written as a row's light comes: those of a row read only while
    /// it is lit.
    refs: []Ref,
    /// By row, how many world sections the column has, and 0 while it has no light.
    counts: []u8,
    /// Rows with light: those whose columns tick.
    lit: usize = 0,
    skylight: std.DynamicBitSetUnmanaged,
    patcher: patch.Patcher,
    spares: [spares_max]*[section_bytes]u8 = undefined,

    /// Every section a patch can make dense.
    const spares_max = 2 * 9 * sections_max;
    /// What most patches need at most.
    const spares_first = 24;
    const row_refs = 2 * sections_max;

    /// For columns with rows below `rows`. A patch reaching more than `patch_cells` cells of a layer
    /// is out of reach: with `patch.cells_max` none is.
    pub fn init(allocator: std.mem.Allocator, pool: *Pages.Pool, registry: lighting.Registry, rows: usize, patch_cells: usize) !WorldLight {
        if (rows == 0 or rows * row_refs > std.math.maxInt(u32)) return error.InvalidConfiguration;
        const self: WorldLight = .{
            .pool = pool,
            .dense = try .init(allocator, pool),
            .refs = try Reserved(Ref).places(allocator, rows * row_refs),
            .counts = try allocator.alloc(u8, rows),
            .skylight = try .initEmpty(allocator, rows),
            .patcher = try patch.Patcher.init(allocator, registry, patch_cells),
        };
        @memset(self.counts, 0);
        return self;
    }

    pub fn isLit(self: *const WorldLight, row: u32) bool {
        return self.counts[row] != 0;
    }

    /// A column's light comes in. Memory used up changes nothing.
    pub fn load(self: *WorldLight, row: u32, count: u8, skylight: bool, light: *const Sections) !void {
        assert(!self.isLit(row) and count != 0 and @as(usize, count) + 2 <= sections_max);
        @memset(self.refs[refOf(row, 0, 0)..][0..row_refs], .dark);
        for (0..2) |layer| for (0..@as(usize, count) + 2) |section| {
            const at = refOf(row, layer, section);
            self.refs[at] = switch (light.light[layer][section]) {
                .uniform => |value| .{ .at = value, .dense = false },
                .dense => |bytes| if (uniformLevel(bytes)) |value| .{ .at = value, .dense = false } else dense: {
                    const place = self.add(@intCast(at)) catch |err| {
                        self.clear(row);
                        return err;
                    };
                    self.dense.at(place).* = bytes.*;
                    break :dense .{ .at = @intCast(place), .dense = true };
                },
            };
        };
        self.counts[row] = count;
        self.lit += 1;
        self.skylight.setValue(row, skylight);
    }

    /// The dense sections another thread filled, taken over with their pages: to bring in with their
    /// columns, or to refuse once all brought in are. Nothing else changes the light meanwhile.
    pub fn adopt(self: *WorldLight, filled: *Filled) !Pages.Adopted {
        return self.dense.adopt(filled);
    }

    /// A column's light comes in, its dense sections where they lie.
    pub fn bring(self: *WorldLight, row: u32, count: u8, skylight: bool, light: *const Read, adopted: *const Pages.Adopted) void {
        assert(!self.isLit(row) and count != 0 and @as(usize, count) + 2 <= sections_max);
        @memset(self.refs[refOf(row, 0, 0)..][0..row_refs], .dark);
        for (0..2) |layer| for (0..@as(usize, count) + 2) |section| {
            const at = refOf(row, layer, section);
            if (light.dense[layer] & (@as(u32, 1) << @intCast(section)) == 0) {
                self.refs[at] = .{ .at = light.levels[layer][section], .dense = false };
                continue;
            }
            const place = adopted.of(light.places[layer][section]);
            self.dense.hold(place, .{ .ref = @intCast(at) });
            self.refs[at] = .{ .at = @intCast(place), .dense = true };
        };
        self.counts[row] = count;
        self.lit += 1;
        self.skylight.setValue(row, skylight);
    }

    /// Light adopted is for nobody.
    pub fn refuse(self: *WorldLight, light: *const Read, adopted: *const Pages.Adopted) void {
        for (light.dense, light.places) |dense, places| {
            var bits = dense;
            while (bits != 0) : (bits &= bits - 1) self.drop(@intCast(adopted.of(places[@ctz(bits)])));
        }
    }

    /// A column's light goes.
    pub fn unload(self: *WorldLight, row: u32) void {
        if (!self.isLit(row)) return;
        self.clear(row);
        self.counts[row] = 0;
        self.lit -= 1;
    }

    fn clear(self: *WorldLight, row: u32) void {
        for (self.refs[refOf(row, 0, 0)..][0..row_refs]) |*ref| {
            if (ref.dense) self.drop(ref.at);
            ref.* = .dark;
        }
    }

    /// The level of a cell, by light section: the world's first is the second.
    pub fn level(self: *const WorldLight, row: u32, layer: Layer, section: usize, cell: u12) u4 {
        assert(self.isLit(row) and section < @as(usize, self.counts[row]) + 2);
        const ref = self.refs[refOf(row, @backingInt(layer), section)];
        if (!ref.dense) return @intCast(ref.at);
        return @truncate(self.dense.at(ref.at)[cell / 2] >> @as(u3, @intCast(cell % 2 * 4)));
    }

    /// A column's light where it lies, until the next load, unload or patch.
    pub fn view(self: *const WorldLight, row: u32, output: *Sections) void {
        assert(self.isLit(row));
        for (0..2) |layer| for (0..@as(usize, self.counts[row]) + 2) |section| {
            output.light[layer][section] = self.lightAt(row, layer, section);
        };
    }

    fn lightAt(self: *const WorldLight, row: u32, layer: usize, section: usize) patch.Light {
        const ref = self.refs[refOf(row, layer, section)];
        return if (ref.dense) .{ .dense = self.dense.at(ref.at) } else .{ .uniform = @intCast(ref.at) };
    }

    /// Settles the light of the nine columns around one for edits made to it, against the blocks as
    /// they are now. `rows` are the nine, the fifth the edited one, none for one not in memory.
    pub fn settle(self: *WorldLight, rows: [9]?u32, blocks: *const [9]Blocks, edits: []const patch.Edit) Outcome {
        assert(edits.len != 0);
        const centre = rows[4].?;
        assert(self.isLit(centre));
        var region: patch.Region = .{ .count = self.counts[centre], .skylight = self.skylight.isSet(centre) };
        for (rows, blocks, 0..) |held, *column, index| {
            const row = held orelse continue;
            if (!self.isLit(row)) continue;
            assert(self.counts[row] == region.count);
            for (0..2) |layer| for (0..region.count + 2) |section| {
                region.light[layer][index][section] = self.lightAt(row, layer, section);
            };
            for (column[0..region.count], region.states[index][0..region.count]) |cells, *states| {
                if (cells) |found| states.* = .{ .cells = found };
            }
        }
        var wanted: usize = spares_first;
        while (true) : (wanted = spares_max) {
            const before = self.dense.values.len;
            const offered = self.offer(wanted);
            region.spare = self.spares[0..offered];
            if (self.patcher.apply(&region, edits)) |changes| {
                // It took the last of those offered first, which are the first of the table's end.
                const taken = offered - region.spare.len;
                self.giveBack(before + taken);
                self.keep(rows, &region, before, taken);
                self.narrow(rows, &changes);
                return .{ .patched = changes };
            } else |err| {
                assert(region.spare.len == offered);
                self.giveBack(before);
                switch (err) {
                    error.MissingSection, error.PatchTooLarge => return .out_of_reach,
                    error.NoSpareSection => if (offered < wanted or wanted == spares_max) return .no_memory,
                }
            }
        }
    }

    /// Sections at the table's end a patch may make dense, as many as there is memory for.
    fn offer(self: *WorldLight, wanted: usize) usize {
        const first = self.dense.values.len;
        var count: usize = 0;
        while (count < wanted) : (count += 1) _ = self.add(std.math.maxInt(u32)) catch break;
        for (self.spares[0..count], 0..) |*spare, at| spare.* = self.dense.at(first + count - 1 - at);
        return count;
    }

    fn giveBack(self: *WorldLight, len: usize) void {
        while (self.dense.values.len > len) {
            self.dense.values.pop();
            self.dense.holders.pop();
        }
    }

    /// The sections a patch made dense are the columns' from now on.
    fn keep(self: *WorldLight, rows: [9]?u32, region: *const patch.Region, first: usize, taken: usize) void {
        var left = taken;
        for (rows, 0..) |held, index| {
            const row = held orelse continue;
            if (left == 0) return;
            for (0..2) |layer| for (0..region.count + 2) |section| {
                const light = region.light[layer][index][section] orelse continue;
                const at = refOf(row, layer, section);
                if (light != .dense or self.refs[at].dense) continue;
                const place = for (first..first + taken) |place| {
                    if (self.dense.at(place) == light.dense) break place;
                } else unreachable;
                self.refs[at] = .{ .at = @intCast(place), .dense = true };
                self.dense.hold(place, .{ .ref = @intCast(at) });
                left -= 1;
            };
        }
        assert(left == 0);
    }

    /// Sections a patch left with one level are a number again.
    fn narrow(self: *WorldLight, rows: [9]?u32, changes: *const patch.Changes) void {
        for (rows, 0..) |held, index| {
            const row = held orelse continue;
            for (0..2) |layer| {
                var bits = changes.sections[layer][index];
                while (bits != 0) : (bits &= bits - 1) {
                    const at = refOf(row, layer, @ctz(bits));
                    if (!self.refs[at].dense) continue;
                    const value = uniformLevel(self.dense.at(self.refs[at].at)) orelse continue;
                    self.drop(self.refs[at].at);
                    self.refs[at] = .{ .at = value, .dense = false };
                }
            }
        }
    }

    fn add(self: *WorldLight, owner: u32) !usize {
        return self.dense.add(.{ .ref = owner });
    }

    /// A dense section goes, the last of the table moving into its place.
    fn drop(self: *WorldLight, place: u31) void {
        const moved = self.dense.drop(place) orelse return;
        assert(self.refs[moved.ref].dense);
        self.refs[moved.ref].at = @intCast(moved.to);
    }

    fn refOf(row: u32, layer: usize, section: usize) usize {
        return @as(usize, row) * row_refs + layer * sections_max + section;
    }
};

pub fn uniformLevel(bytes: *const [section_bytes]u8) ?u4 {
    if (bytes[0] >> 4 != bytes[0] & 15) return null;
    return if (std.mem.allEqual(u8, bytes, bytes[0])) @truncate(bytes[0]) else null;
}

const testing = std.testing;

/// A world five columns wide whose middle nine are edited, solved whole to say what light should be.
const TestWorld = struct {
    const columns = 5;
    const width = columns * 16;
    const count = 3;
    const height = (count + 2) * 16;
    const states = [_]lighting.Properties{
        .{ .opacity = 0, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 15, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 14, .faces = @splat(0) },
        .{ .opacity = 1, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 0, .faces = .{ 1, 1, 1, 1, 2, 0 } },
        .{ .opacity = 0, .emission = 0, .faces = .{ 3, 3, 3, 3, 0, 2 } },
        .{ .opacity = 0, .emission = 0, .faces = .{ 1, 1, 1, 1, 0, 0 } },
        .{ .opacity = 0, .emission = 15, .faces = @splat(0) },
        .{ .opacity = 15, .emission = 9, .faces = @splat(0) },
    };
    const faces = [_]u8{ 0, 0, 1, 0, 0, 0, 1, 1, 1, 1, 1, 1, 0, 1, 1, 0 };
    const registry: lighting.Registry = .{ .states = &states, .faces = 4, .occlusion = &faces };

    skylight: bool,
    blocks: []u16,
    engine: lighting.Engine,
    pool: *Pages.Pool,
    sections: *chunks.Sections,
    light: *WorldLight,
    packer: *chunks.section_tables.Packer,

    fn init(allocator: std.mem.Allocator, skylight: bool, light_pages: usize) !TestWorld {
        const marks = try allocator.alloc(u8, states.len);
        @memset(marks, 0);
        const section_pool = try allocator.create(Pages.Pool);
        section_pool.* = try .init(allocator, 64 * Pages.page_bytes);
        const pool = try allocator.create(Pages.Pool);
        pool.* = try .init(allocator, light_pages * Pages.page_bytes);
        const sections = try allocator.create(chunks.Sections);
        sections.* = try .init(allocator, section_pool, marks, columns * columns, count);
        const light = try allocator.create(WorldLight);
        light.* = try .init(allocator, pool, registry, columns * columns, 1 << 18);
        const packer = try allocator.create(chunks.section_tables.Packer);
        packer.* = .{};
        return .{
            .skylight = skylight,
            .blocks = try allocator.alloc(u16, width * width * height),
            .engine = try .init(allocator, .{ .x = width, .y = height, .z = width }, registry),
            .pool = pool,
            .sections = sections,
            .light = light,
            .packer = packer,
        };
    }

    fn at(column: usize, section: usize, cell: usize) usize {
        return ((section * 16 + cell / 256) * width + column / columns * 16 + cell / 16 % 16) * width + column % columns * 16 + cell % 16;
    }

    fn solve(self: *TestWorld) !void {
        try self.engine.load(.{ .dense = self.blocks });
        self.engine.relight(self.skylight);
    }

    fn load(self: *TestWorld, allocator: std.mem.Allocator) !void {
        try self.solve();
        const space = try allocator.create(chunks.section_tables.Packed.Space);
        const buffers = try allocator.create([2][count + 2][section_bytes]u8);
        for (0..columns * columns) |column| {
            for (0..count) |section| {
                var cells: [4096]u16 = @splat(0);
                for (&cells, 0..) |*state, cell| state.* = self.blocks[at(column, section + 1, cell)];
                try self.sections.load(@intCast(column), section, self.packer.pack(&cells, space));
            }
            var light: Sections = .{};
            for (0..2) |layer| for (0..count + 2) |section| {
                self.engine.packSection(@fromBackingInt(@intCast(layer)), .{ column % columns, section, column / columns }, &buffers[layer][section]);
                light.light[layer][section] = .{ .dense = &buffers[layer][section] };
            };
            try self.light.load(@intCast(column), count, self.skylight, &light);
        }
    }

    fn set(self: *TestWorld, column: usize, edit: patch.Edit, state: u16) !void {
        self.blocks[at(column, @as(usize, edit.section) + 1, edit.local)] = state;
        _ = try self.sections.set(@intCast(column), edit.section, edit.local, state);
    }

    fn settle(self: *TestWorld, column: usize, edits: []const patch.Edit) Outcome {
        var rows: [9]?u32 = undefined;
        var blocks: [9]Blocks = @splat(@splat(null));
        for (&rows, &blocks, 0..) |*row, *cells, index| {
            const held: u32 = @intCast(column - columns - 1 + index / 3 * columns + index % 3);
            row.* = held;
            for (cells[0..count], 0..) |*section, offset| section.* = self.sections.view(held, offset).blocks;
        }
        return self.light.settle(rows, &blocks, edits);
    }

    fn expectExact(self: *TestWorld) !void {
        try self.solve();
        for (0..columns * columns) |column| for (0..2) |layer| for (0..count + 2) |section| for (0..4096) |cell| {
            const expected = self.engine.get(@fromBackingInt(@intCast(layer)), at(column, section, cell));
            const found = self.light.level(@intCast(column), @fromBackingInt(@intCast(layer)), section, @intCast(cell));
            if (expected == found) continue;
            std.debug.print("column={d} layer={d} section={d} cell={d} expected={d} found={d}\n", .{ column, layer, section, cell, expected, found });
            return error.TestUnexpectedResult;
        };
        // Every dense section is some column's, and one that need not be dense is not.
        for (0..self.light.dense.values.len) |place| {
            try testing.expectEqual(@as(u31, @intCast(place)), self.light.refs[self.light.dense.holders.at(place).ref].at);
            try testing.expectEqual(@as(?u4, null), uniformLevel(self.light.dense.at(place)));
        }
    }
};

/// The columns whose nine are all in the test's world.
const inner = [_]usize{ 6, 7, 8, 11, 12, 13, 16, 17, 18 };

test "light patched a column at a time, after edits to several, is the light of the blocks" {
    for ([_]bool{ true, false }) |skylight| for ([_]u64{ 4, 30 }) |density| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(density + @intFromBool(skylight));
        const random = prng.random();
        var world = try TestWorld.init(allocator, skylight, 64);
        for (world.blocks, 0..) |*block, index| {
            const y = index / (TestWorld.width * TestWorld.width);
            block.* = if (y < 16 or y >= TestWorld.height - 16) 0 else if (y < 20) 1 else if (random.uintLessThan(u64, 100) < density) random.uintLessThan(u16, TestWorld.states.len) else 0;
        }
        try world.load(allocator);
        try world.expectExact();
        var patched: usize = 0;
        for (0..40) |round| {
            // Edits to several columns, all made before any is patched, many at their borders.
            var edits: [inner.len][8]patch.Edit = undefined;
            var counts: [inner.len]usize = @splat(0);
            for (0..1 + random.uintLessThan(usize, 20)) |_| {
                const which = random.uintLessThan(usize, inner.len);
                if (counts[which] == 8) continue;
                var cell = random.int(u12);
                if (round % 3 == 0) cell = cell & 0xf00 | (cell & 0x33) * 5 & 0xff;
                if (round % 4 == 1) cell = cell & 0xf00 | 5 * 16 + 7;
                const edit: patch.Edit = .{ .section = random.uintLessThan(u8, TestWorld.count), .local = cell };
                edits[which][counts[which]] = edit;
                counts[which] += 1;
                try world.set(inner[which], edit, random.uintLessThan(u16, TestWorld.states.len));
            }
            var order: [inner.len]usize = undefined;
            for (&order, 0..) |*which, index| which.* = index;
            random.shuffle(usize, &order);
            for (order) |which| {
                if (counts[which] == 0) continue;
                const outcome = world.settle(inner[which], edits[which][0..counts[which]]);
                try testing.expect(outcome == .patched);
                for (0..9) |column| patched += @popCount(outcome.patched.column(column));
            }
            try world.expectExact();
        }
        try testing.expect(patched > 40);
        for (0..TestWorld.columns * TestWorld.columns) |column| world.light.unload(@intCast(column));
        try testing.expectEqual(world.pool.pageCount(), world.pool.freeCount());
    };
}

test "a patch with no memory, or past what is in memory, changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Three pages: two of sections and one of their owners.
    var world = try TestWorld.init(allocator, false, 3);
    // Dark, but for a lamp in the middle of most sections, so most are dense and few are left.
    @memset(world.blocks, 0);
    var filled: usize = 0;
    const room = 2 * (Pages.page_bytes / section_bytes);
    for ([_]usize{ 0, 4, 20, 24 }) |column| {
        world.blocks[TestWorld.at(column, 2, 8 * 256 + 8 * 16 + 8)] = 7;
    }
    try world.load(allocator);
    filled = world.light.dense.values.len;
    try testing.expect(filled > 4 and filled < room);
    // Fill what is left but one.
    while (world.light.dense.values.len < room - 1) _ = try world.light.add(std.math.maxInt(u32));
    const lamp: patch.Edit = .{ .section = 1, .local = 8 * 256 + 2 * 16 + 1 };
    try world.set(12, lamp, 7);
    try testing.expectEqual(Outcome.no_memory, world.settle(12, &.{lamp}));
    try testing.expectEqual(room - 1, world.light.dense.values.len);
    for (inner) |column| for (0..TestWorld.count + 2) |section| try testing.expectEqual(@as(u4, 0), world.light.level(@intCast(column), .block, section, 8 * 256 + 2 * 16 + 1));
    // With room it goes through, if what it reaches is there.
    while (world.light.dense.values.len > filled) {
        world.light.dense.values.pop();
        world.light.dense.holders.pop();
    }
    var held: Sections = .{};
    world.light.view(11, &held);
    world.light.unload(11);
    try testing.expectEqual(Outcome.out_of_reach, world.settle(12, &.{lamp}));
    try testing.expectEqual(filled, world.light.dense.values.len);
    try world.light.load(11, TestWorld.count, false, &.{ .light = @splat(@splat(.{ .uniform = 0 })) });
    try testing.expect(world.settle(12, &.{lamp}) == .patched);
    try world.expectExact();
}
