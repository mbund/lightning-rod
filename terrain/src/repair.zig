//! Frames that land behind. A frame is of the blocks and light there were as it was read, and the
//! tick may have changed some of its sections since. Where blocks did they are made again, from what is
//! in memory, as the frame is sent, and the rest of it is copied. Where only light did the frame goes
//! as it is, and the light after it (`Streaming.followLight`).

const std = @import("std");
const chunks = @import("chunks");
const section_hull = @import("occlusion").section_hull;
const lighting = @import("lighting.zig");
const memory_light = @import("memory_light.zig");

const assert = std.debug.assert;
const Cells = chunks.section_tables.Cells;
const World = @import("occlusion").section_visibility_world.World;
const sections_max = chunks.Light.maximum_sections;

/// Sections of a column that changed since its frame was asked for: whose blocks clients are sent
/// otherwise, a neighbour's edit that hides or shows one of theirs included, and by layer whose light.
pub const Changed = extern struct {
    blocks: u32 = 0,
    light: [2]u32 = .{ 0, 0 },

    /// The one place that says whether a frame must be made again before it goes. Newer light alone
    /// follows it.
    pub fn stale(self: Changed) bool {
        return self.blocks != 0;
    }

    fn current(self: Changed) bool {
        return self.blocks | self.light[0] | self.light[1] == 0;
    }
};

/// The blocks of a column, and of those west, east, north and south of it, by section. None past the
/// world's height, where nothing hides anything.
pub const Blocks = struct {
    column: [sections_max]?Cells = @splat(null),
    beside: [4][sections_max]?Cells = @splat(@splat(null)),

    pub const Kinds = struct { sky: u32, stone: u32 };

    /// The sections of the column that are air with nothing but air above, and those of stone alone,
    /// by the properties occlusion geometry tells them by.
    pub fn kinds(self: *const Blocks, count: usize, properties: []const u8) Kinds {
        var air: u32 = 0;
        var stone: u32 = 0;
        for (self.column[0..count], 0..) |cells, index| {
            const shared = common(cells.?, properties);
            air |= @as(u32, @intFromBool(World.isAir(shared))) << @intCast(index);
            stone |= @as(u32, @intFromBool(World.isStone(shared))) << @intCast(index);
        }
        return .{ .sky = World.skyAirMask(air, count), .stone = stone };
    }

    /// What every block of a section has in common. Most sections differ within a few.
    fn common(cells: Cells, properties: []const u8) u8 {
        if (cells == .uniform) return properties[cells.uniform];
        var shared: u8 = 0xff;
        for (0..256) |at| {
            for (cells.row(@intCast(at))) |state| shared &= properties[state];
            if (!World.isAir(shared) and !World.isStone(shared)) break;
        }
        return shared;
    }
};

pub const Repair = struct {
    /// The most columns repaired in a tick: what 2 ms make. One costs 270,000 to 309,000 cycles on
    /// generated land, cold, dug or blown up (bench of 2026-12-24), and 2 ms at 3 GHz are 6 million.
    pub const columns_max = 6_000_000 / 300_000;

    baking: lighting.SectionBaking,
    baker: *chunks.Prepared.Baker,
    /// The frame that landed, read, and the one made of it.
    reader: chunks.Light.Workspace,
    output: chunks.Light.Workspace,

    pub fn init(allocator: std.mem.Allocator, baking: lighting.SectionBaking) !Repair {
        return .{ .baking = baking, .baker = try .init(allocator), .reader = try .init(allocator), .output = try .init(allocator) };
    }

    pub fn deinit(self: *Repair) void {
        self.baker.deinit();
        self.reader.deinit();
        self.output.deinit();
    }

    /// A frame that landed with its changed sections made again, borrowed until the next. `light` is
    /// read only where it changed.
    pub fn make(self: *Repair, landed: []const u8, changed: Changed, blocks: *const Blocks, light: *const memory_light.Sections) ![]const u8 {
        assert(!changed.current());
        const previous = try self.reader.decode(landed);
        const count: usize = previous.header.count;
        const all: u32 = @truncate((@as(u64, 1) << @intCast(count)) - 1);
        assert(changed.blocks & ~all == 0);
        const frame = &self.output;
        frame.beginRepair(&previous);
        var heights: [256]u16 = @splat(0);
        for (0..count) |index| {
            if (changed.blocks >> @intCast(index) & 1 != 0) {
                try self.section(frame, &heights, index, count, blocks);
            } else if (previous.terrain[index]) |encoded| {
                lighting.SectionBaking.copy(frame, self.baker, &heights, index, encoded);
            } else try self.baking.uniform(frame, &heights, index, previous.header.states[index]);
        }
        try frame.heightmap(&heights);
        for (0..2) |layer| for (0..count + 2) |index| {
            if (changed.light[layer] >> @intCast(index) & 1 == 0) {
                frame.copySection(&previous, layer, index);
            } else switch (light.light[layer][index]) {
                .uniform => |level| frame.uniformSection(level),
                .dense => |levels| {
                    @memcpy(frame.section(), levels);
                    try frame.commitSection();
                },
            }
        };
        return frame.finish();
    }

    fn section(self: *Repair, frame: *chunks.Light.Workspace, heights: *[256]u16, index: usize, count: usize, blocks: *const Blocks) !void {
        const cells = blocks.column[index].?;
        if (cells == .uniform) return self.baking.uniform(frame, heights, index, cells.uniform);
        for (0..256) |row| self.baker.states[row * 16 ..][0..16].* = cells.row(@intCast(row));
        const last = section_hull.side - 1;
        const faces: section_hull.Faces = .{
            self.plane(blocks.beside[0][index], 0, last),
            self.plane(blocks.beside[1][index], 0, 0),
            self.plane(if (index == 0) null else blocks.column[index - 1], 1, last),
            self.plane(if (index + 1 == count) null else blocks.column[index + 1], 1, 0),
            self.plane(blocks.beside[2][index], 2, last),
            self.plane(blocks.beside[3][index], 2, 0),
        };
        self.baking.hide(self.baker, &faces);
        try self.baking.encode(frame, self.baker, heights, index);
    }

    /// The occluders of one plane of a section beside, none where there is none.
    pub fn plane(self: *const Repair, beside: ?Cells, comptime axis: usize, at: usize) [section_hull.side]u16 {
        const cells = beside orelse return @splat(0);
        const table = self.baking.table;
        if (cells == .uniform) return @splat(if (table[cells.uniform] & section_hull.occluder != 0) 0xffff else 0);
        return section_hull.readPlane(cells, table, axis, at);
    }
};

test "a repaired frame is the frame made whole of the blocks and light as they are" {
    const game_data = @import("game_data");
    const test_blocks = @import("test_blocks.zig");
    const chunk_encoding = @import("chunk_encoding.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const count = 4;
    const all = (1 << count) - 1;
    const Space = chunks.section_tables.Packed.Space;
    // A column and the four beside it, as blocks, packed as memory holds them.
    const Scene = struct {
        const Scene = @This();
        states: [5][count][4096]u16,
        spaces: [5][count]Space,
        blocks: Blocks,
        light: [2][count + 2][2048]u8,
        sections: memory_light.Sections,

        fn pack(self: *Scene, packer: *chunks.section_tables.Packer) void {
            self.blocks = .{};
            for (0..5) |column| for (0..count) |index| {
                const cells = packer.pack(&self.states[column][index], &self.spaces[column][index]).blocks;
                if (column == 0) self.blocks.column[index] = cells else self.blocks.beside[column - 1][index] = cells;
            };
            for (0..2) |layer| for (&self.light[layer], self.sections.light[layer][0 .. count + 2]) |*levels, *light| {
                const level: u4 = @truncate(levels[0]);
                light.* = if (std.mem.allEqual(u8, levels, @as(u8, level) * 17)) .{ .uniform = level } else .{ .dense = levels };
            };
        }

        /// Whether a block lets nothing be seen past it, by its place in the column, a step out of it
        /// being in the one beside.
        fn occludes(self: *const Scene, table: section_hull.Table, x: i32, y: i32, z: i32) bool {
            if (y < 0 or y >= count * 16) return false;
            const column: usize = if (x < 0) 1 else if (x > 15) 2 else if (z < 0) 3 else if (z > 15) 4 else 0;
            return table[self.states[column][@intCast(y >> 4)][@intCast((y & 15) * 256 + (z & 15) * 16 + (x & 15))]] & section_hull.occluder != 0;
        }

        /// A section as clients are sent it, each block looked at on its own, unlike the repair.
        fn hide(self: *const Scene, table: section_hull.Table, index: usize, output: *[4096]u16) void {
            const states = &self.states[0][index];
            const filler = section_hull.filler(states, table);
            for (states, output, 0..) |state, *sent, at| {
                sent.* = state;
                if (table[state] & section_hull.replaceable == 0) continue;
                const x: i32 = @intCast(at & 15);
                const y: i32 = @intCast(index * 16 + (at >> 8));
                const z: i32 = @intCast(at >> 4 & 15);
                const seen = for ([_][3]i32{ .{ -1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, -1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 } }) |step| {
                    if (!self.occludes(table, x + step[0], y + step[1], z + step[2])) break true;
                } else false;
                if (!seen) sent.* = filler.?;
            }
        }

        /// The frame made with nothing to copy from.
        fn whole(self: *const Scene, repair: *Repair, frame: *chunks.Light.Workspace) ![]const u8 {
            frame.begin(.{ .rules = @splat(0), .minimum = 0, .count = count, .skylight = true, .coverage = all, .revisions = @splat(1), .biomes = @splat(all) });
            for (0..9) |beside| for (0..count) |index| {
                var values: [64]u16 = @splat(@intCast(beside));
                values[index] = 1;
                frame.biome(&values);
            };
            var heights: [256]u16 = @splat(0);
            for (0..count) |index| {
                self.hide(repair.baking.table, index, &repair.baker.states);
                try repair.baking.encode(frame, repair.baker, &heights, index);
            }
            try frame.heightmap(&heights);
            for (0..2) |layer| for (0..count + 2) |index| {
                @memcpy(frame.section(), &self.light[layer][index]);
                try frame.commitSection();
            };
            return frame.finish();
        }
    };
    const scene = try allocator.create(Scene);
    const packer = try allocator.create(chunks.section_tables.Packer);
    packer.* = .{};
    var repair: Repair = try .init(allocator, .{
        .properties = try chunk_encoding.materialProperties(allocator, try test_blocks.vanilla(allocator)),
        .table = try section_hull.initTable(allocator),
    });
    defer repair.deinit();
    var maker: chunks.Light.Workspace = try .init(allocator);
    defer maker.deinit();
    const names = [_][]const u8{ "minecraft:stone", "minecraft:diamond_ore", "minecraft:air", "minecraft:chest[facing=north,type=single,waterlogged=false]", "minecraft:glass" };
    var palette: [names.len]u16 = undefined;
    for (&palette, names) |*state, name| state.* = @intCast(game_data.registry.blockStateId(name).?);
    var different: usize = 0;
    // Fixed seeds, so the test fails the same way every run or never.
    for (0..24) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        // Stone below air, with ores hidden in it, as some sections of one state are.
        for (&scene.states) |*column| for (column, 0..) |*states, index| for (states) |*state| {
            state.* = if (index >= 2) palette[2] else if (index == 1 and random.uintLessThan(u8, 8) == 0) palette[1] else palette[0];
        };
        for (&scene.light, 0..) |*layer, l| for (layer, 0..) |*levels, index| @memset(levels, if (l == 1 and index > 2) 0xff else 0);
        scene.pack(packer);
        const landed = try allocator.dupe(u8, try scene.whole(&repair, &maker));
        var changed: Changed = .{};
        for (0..1 + random.uintLessThan(usize, 6)) |_| {
            const column = random.uintLessThan(usize, 5);
            const index = random.uintLessThan(usize, count);
            const to = palette[random.uintLessThan(usize, palette.len)];
            // One block, or a whole section, which becomes one state or stops being it.
            if (random.uintLessThan(u8, 4) == 0) @memset(&scene.states[column][index], to) else scene.states[column][index][random.int(u12)] = to;
            const bit = @as(u32, 1) << @intCast(index);
            changed.blocks |= if (column == 0) (bit | bit << 1 | bit >> 1) & all else bit;
            const layer = random.uintLessThan(usize, 2);
            const lit = random.uintLessThan(usize, count + 2);
            if (random.boolean()) @memset(&scene.light[layer][lit], 0x77) else scene.light[layer][lit][random.uintLessThan(usize, 2048)] = random.int(u8);
            changed.light[layer] |= @as(u32, 1) << @intCast(lit);
        }
        scene.pack(packer);
        const repaired = try repair.make(landed, changed, &scene.blocks, &scene.sections);
        try std.testing.expectEqualSlices(u8, try scene.whole(&repair, &maker), repaired);
        different += @intFromBool(!std.mem.eql(u8, landed, repaired));
    }
    // An edit may change nothing a client is sent, but most do.
    try std.testing.expect(different > 16);
}
