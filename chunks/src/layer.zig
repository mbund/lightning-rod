//! Layers: which cells of a section can act, decided by the states of the cells around them.
//!
//! A rule selects a set of states and ANDs it with an expression over state sets: membership,
//! the value at an offset, whether any cell in a box has a value, and, or, not. A layer is up
//! to `rules_max` rules over up to `sets_max` sets, and a cell acts when any rule holds for it.
//!
//! Evaluation works on bit volumes that cover the section and a halo from its neighbours, one
//! row of x bits per y and z. Expressions may reach `halo` cells past the section on each axis,
//! which keeps every read inside the 27 sections around it.

const std = @import("std");
const encoding = @import("encoding.zig");
const Cells = @import("sections.zig").Cells;
const assert = std.debug.assert;

pub const sets_max = 8;
pub const nodes_max = 16;
pub const rules_max = 8;
/// Cells past the section an expression may read, per side, as x, y and z.
pub const halo = [3]u8{ 8, 4, 4 };

pub const Set = u3;
pub const Node = union(enum) {
    /// Cells whose state is in the set.
    set: Set,
    /// The value of node `of` at the cell `by` away.
    offset: struct { of: u8, by: [3]i8 },
    /// Whether node `of` holds in any cell from `low` to `high` away, bounds included.
    any: struct { of: u8, low: [3]i8, high: [3]i8 },
    both: [2]u8,
    either: [2]u8,
    not: u8,
};

/// Cells in `selected` act where the last node holds, or everywhere without nodes.
pub const Rule = struct { selected: Set, nodes: []const Node = &.{} };

/// The cells of each set a layer uses, one bit per cell as `maskRow` reads them. Sets no rule
/// reads are undefined.
pub const Sets = [sets_max][64]u64;

/// A section's blocks, as the tick keeps them or as the sets of a stored one.
pub const Source = union(enum) {
    sets: *const Sets,
    cells: Cells,
};

/// The sections around the one evaluated, by `neighbour`. A null section holds air, state 0.
pub const Neighbourhood = [27]?Source;

pub fn neighbour(x: i2, y: i2, z: i2) usize {
    return @as(usize, @intCast(@as(i8, y) + 1)) * 9 + @as(usize, @intCast(@as(i8, z) + 1)) * 3 + @as(usize, @intCast(@as(i8, x) + 1));
}

const Reach = struct { low: [3]i16 = @splat(0), high: [3]i16 = @splat(0) };

const width_z = 16 + 2 * @as(usize, halo[2]);
const width_y = 16 + 2 * @as(usize, halo[1]);
const rows = width_y * width_z;
const Volume = [rows]u32;

pub const Layer = struct {
    /// The sets each block state is in, one bit per set.
    properties: []const u8,
    selected: [rules_max]Set = undefined,
    lengths: [rules_max]u8 = undefined,
    nodes: [rules_max][nodes_max]Node = undefined,
    count: u8 = 0,
    /// Sets some rule reads.
    used: u8 = 0,
    /// Rules whose expression reads past the cell itself.
    spread: u8 = 0,
    reach: [rules_max]Reach = @splat(.{}),
    /// How far an edit changes what acts, the union of every rule's reach.
    influence: Reach = .{},

    pub fn init(properties: []const u8) Layer {
        assert(properties.len > 0);
        return .{ .properties = properties };
    }

    pub fn add(self: *Layer, rule: Rule) !void {
        if (self.count == rules_max) return error.LayerCapacity;
        if (rule.nodes.len > nodes_max) return error.LayerCapacity;
        var reaches: [nodes_max]Reach = undefined;
        var used: u8 = @as(u8, 1) << rule.selected;
        for (rule.nodes, 0..) |node, index| {
            const reach: Reach = switch (node) {
                .set => |set| set: {
                    used |= @as(u8, 1) << set;
                    break :set .{};
                },
                .offset => |offset| offset: {
                    if (offset.of >= index) return error.InvalidLayer;
                    var reach = reaches[offset.of];
                    for (0..3) |axis| {
                        reach.low[axis] += offset.by[axis];
                        reach.high[axis] += offset.by[axis];
                    }
                    break :offset reach;
                },
                .any => |box| box: {
                    if (box.of >= index) return error.InvalidLayer;
                    var reach = reaches[box.of];
                    for (0..3) |axis| {
                        if (box.low[axis] > box.high[axis]) return error.InvalidLayer;
                        reach.low[axis] += box.low[axis];
                        reach.high[axis] += box.high[axis];
                    }
                    break :box reach;
                },
                .both, .either => |pair| pair: {
                    if (pair[0] >= index or pair[1] >= index) return error.InvalidLayer;
                    break :pair merge(reaches[pair[0]], reaches[pair[1]]);
                },
                .not => |of| not: {
                    if (of >= index) return error.InvalidLayer;
                    break :not reaches[of];
                },
            };
            for (0..3) |axis| {
                if (-reach.low[axis] > halo[axis] or reach.high[axis] > halo[axis]) return error.LayerReach;
            }
            reaches[index] = reach;
        }
        const index = self.count;
        @memcpy(self.nodes[index][0..rule.nodes.len], rule.nodes);
        self.selected[index] = rule.selected;
        self.lengths[index] = @intCast(rule.nodes.len);
        if (rule.nodes.len != 0) {
            self.reach[index] = reaches[rule.nodes.len - 1];
            self.influence = merge(self.influence, self.reach[index]);
            if (!std.meta.eql(self.reach[index], Reach{})) self.spread |= @as(u8, 1) << @intCast(index);
        }
        self.used |= used;
        self.count += 1;
    }

    /// The rule added at `index`. Its nodes borrow the layer.
    pub fn ruleAt(self: *const Layer, index: usize) Rule {
        assert(index < self.count);
        return .{ .selected = self.selected[index], .nodes = self.nodes[index][0..self.lengths[index]] };
    }

    fn merge(a: Reach, b: Reach) Reach {
        var result: Reach = undefined;
        for (0..3) |axis| {
            result.low[axis] = @min(a.low[axis], b.low[axis]);
            result.high[axis] = @max(a.high[axis], b.high[axis]);
        }
        return result;
    }

    /// Identifies what the layer computes, for records derived from it.
    pub fn fingerprint(self: *const Layer, identity: []const u8) [32]u8 {
        var hash = std.crypto.hash.Blake3.init(.{});
        hash.update("lightning_rod:layer:1");
        hash.update(identity);
        hash.update(self.properties);
        for (0..self.count) |index| {
            const rule = self.ruleAt(index);
            hash.update(&.{ rule.selected, @intCast(rule.nodes.len) });
            for (rule.nodes) |node| {
                var bytes: [8]u8 = @splat(0);
                bytes[0] = @backingInt(std.meta.activeTag(node));
                switch (node) {
                    .set => |set| bytes[1] = set,
                    .offset => |offset| {
                        bytes[1] = offset.of;
                        for (offset.by, 0..) |value, axis| bytes[2 + axis] = @bitCast(value);
                    },
                    .any => |box| {
                        bytes[1] = box.of;
                        for (box.low, box.high, 0..) |low, high, axis| {
                            bytes[2 + axis] = @bitCast(low);
                            bytes[5 + axis] = @bitCast(high);
                        }
                    },
                    .both, .either => |pair| bytes[1..3].* = pair,
                    .not => |of| bytes[1] = of,
                }
                hash.update(&bytes);
            }
        }
        var result: [32]u8 = undefined;
        hash.final(&result);
        return result;
    }

    /// The cells of each set the layer uses, from a section as stored, read once for every
    /// evaluation it takes part in, every set in one pass.
    pub fn classify(self: *const Layer, encoded: []const u8, output: *Sets) !void {
        try (try encoding.Packed.init(encoded)).classifyAll(self.properties, self.used, output);
    }

    /// The sets the layer uses that some state of a section as stored is in, from its palette.
    pub fn palette(self: *const Layer, encoded: []const u8) !u8 {
        return (try encoding.Packed.init(encoded)).holds(self.properties, self.used);
    }

    /// Which rules have selected cells in the section, and whether any of them needs the
    /// sections around it. Sections without candidates act nowhere.
    pub fn candidates(self: *const Layer, center: ?Source) Candidates {
        var held: u8 = 0;
        for (0..sets_max) |set| {
            const bit = @as(u8, 1) << @intCast(set);
            if (self.used & bit == 0) continue;
            const holds = if (center) |section| switch (section) {
                .sets => |sets| !std.mem.allEqual(u64, &sets[set], 0),
                .cells => |cells| self.mayHold(cells, bit),
            } else self.properties[0] & bit != 0;
            if (holds) held |= bit;
        }
        return self.candidatesOf(held);
    }

    /// Which rules have selected cells in a section whose states are in the sets of `held`.
    pub fn candidatesOf(self: *const Layer, held: u8) Candidates {
        var result: Candidates = .{};
        for (0..self.count) |index| {
            const rule = self.ruleAt(index);
            if (held & (@as(u8, 1) << rule.selected) == 0) continue;
            result.rules |= @as(u8, 1) << @intCast(index);
            if (self.spread & (@as(u8, 1) << @intCast(index)) != 0) result.neighbours = true;
        }
        return result;
    }

    /// Whether a section may hold a state with a bit, by its palette where it has one.
    fn mayHold(self: *const Layer, cells: Cells, bit: u8) bool {
        return switch (cells) {
            .uniform => |state| self.properties[state] & bit != 0,
            inline .four, .eight => |entry| for (entry.palette) |state| {
                if (self.properties[state] & bit != 0) break true;
            } else false,
            .sixteen => |entry| for (entry.states) |state| {
                if (self.properties[state] & bit != 0) break true;
            } else false,
        };
    }

    /// The cells of the center section that act, and how many. Neighbours are read only for
    /// rules that reach past the cell, so they may be null when `candidates` said none are.
    pub fn evaluate(self: *const Layer, workspace: *Workspace, sections: *const Neighbourhood, output: *[64]u64) u16 {
        @memset(output, 0);
        const wanted = self.candidates(sections[13]);
        if (wanted.rules == 0) return 0;
        if (wanted.neighbours) workspace.fill(self, sections) else workspace.fillCenter(self, sections[13]);
        for (0..self.count) |index| {
            const rule = self.ruleAt(index);
            if (wanted.rules & (@as(u8, 1) << @intCast(index)) == 0) continue;
            const result = workspace.run(rule);
            const selected = &workspace.sets[rule.selected];
            for (0..16) |y| for (0..16) |z| {
                const row = rowIndex(@intCast(y), @intCast(z));
                const bits: u16 = @truncate((selected[row] & result[row]) >> halo[0]);
                output[y * 4 + z / 4] |= @as(u64, bits) << @intCast((z % 4) * 16);
            };
        }
        var count: u16 = 0;
        for (output) |word| count += @popCount(word);
        return count;
    }
};

pub const Candidates = struct { rules: u8 = 0, neighbours: bool = false };

fn rowIndex(y: i32, z: i32) usize {
    assert(y >= -@as(i32, halo[1]) and y < 16 + @as(i32, halo[1]));
    assert(z >= -@as(i32, halo[2]) and z < 16 + @as(i32, halo[2]));
    return @as(usize, @intCast(y + halo[1])) * width_z + @as(usize, @intCast(z + halo[2]));
}

fn shiftX(row: u32, by: i32) u32 {
    // A cell `by` away along x is `by` bits up the row, so reading it moves bits down.
    if (by >= 32 or by <= -32) return 0;
    return if (by >= 0) row >> @intCast(by) else row << @intCast(-by);
}

/// Scratch volumes for one evaluation at a time. About 50 KiB.
pub const Workspace = struct {
    sets: [sets_max]Volume = undefined,
    nodes: [nodes_max]Volume = undefined,
    scratch: [2]Volume = undefined,
    masks: [27][64]u64 = undefined,
    tables: [27]Table = undefined,

    fn fillCenter(self: *Workspace, layer: *const Layer, center: ?Source) void {
        for (0..sets_max) |set| {
            if (layer.used & (@as(u8, 1) << @intCast(set)) == 0) continue;
            const mask = sectionMask(layer, center, @intCast(set));
            @memset(&self.sets[set], 0);
            for (0..16) |y| for (0..16) |z| {
                self.sets[set][rowIndex(@intCast(y), @intCast(z))] = @as(u32, maskRow(&mask, @intCast(y), @intCast(z))) << halo[0];
            };
        }
    }

    /// What sets each block of a section is in, by what its cells hold: read a row at a time.
    const Table = struct {
        cells: Cells = undefined,
        /// All of it is in these sets, or it is told by its palette.
        uniform: ?u8 = null,
        members: [256]u8 = undefined,

        fn init(self: *Table, layer: *const Layer, section: ?Source) void {
            const cells = if (section) |source| source.cells else {
                self.uniform = layer.properties[0];
                return;
            };
            self.cells = cells;
            self.uniform = null;
            switch (cells) {
                .uniform => |state| self.uniform = layer.properties[state],
                inline .four, .eight => |entry| for (entry.palette, self.members[0..entry.palette.len]) |state, *member| {
                    member.* = layer.properties[state];
                },
                .sixteen => {},
            }
        }

        fn row(self: *const Table, layer: *const Layer, y: u4, z: u4) @Vector(16, u8) {
            if (self.uniform) |sets| return @splat(sets);
            var sets: [16]u8 = undefined;
            const index = @as(usize, y) << 4 | z;
            switch (self.cells) {
                .uniform => unreachable,
                .four => |four| {
                    const word = four.words[index];
                    for (&sets, 0..) |*set, x| set.* = self.members[@as(u4, @truncate(word >> @intCast(x * 4)))];
                },
                .eight => |eight| for (&sets, eight.bytes[index << 4 ..][0..16]) |*set, byte| {
                    set.* = self.members[byte];
                },
                .sixteen => |sixteen| for (&sets, sixteen.states[index << 4 ..][0..16]) |*set, state| {
                    set.* = layer.properties[state];
                },
            }
            return sets;
        }
    };

    /// As `fill`, of sections as the tick keeps them: only the rows rules reach, every set at once.
    fn fillCells(self: *Workspace, layer: *const Layer, sections: *const Neighbourhood) void {
        for (&self.tables, sections) |*table, section| table.init(layer, section);
        var y: i32 = -@as(i32, halo[1]);
        while (y < 16 + @as(i32, halo[1])) : (y += 1) {
            var z: i32 = -@as(i32, halo[2]);
            while (z < 16 + @as(i32, halo[2])) : (z += 1) {
                const first = neighbour(-1, @intCast(@divFloor(y, 16)), @intCast(@divFloor(z, 16)));
                var lines: [3]@Vector(16, u8) = undefined;
                for (&lines, self.tables[first..][0..3]) |*line, *table| line.* = table.row(layer, @intCast(@mod(y, 16)), @intCast(@mod(z, 16)));
                const at = rowIndex(y, z);
                for (0..sets_max) |set| {
                    const bit: @Vector(16, u8) = @splat(@as(u8, 1) << @intCast(set));
                    if (layer.used & bit[0] == 0) continue;
                    const none: @Vector(16, u8) = @splat(0);
                    const left: u32 = @as(u16, @bitCast((lines[0] & bit) != none));
                    const middle: u32 = @as(u16, @bitCast((lines[1] & bit) != none));
                    const right: u32 = @as(u16, @bitCast((lines[2] & bit) != none));
                    comptime assert(halo[0] == 8);
                    self.sets[set][at] = (left >> 8) | (middle << 8) | ((right & 0xff) << 24);
                }
            }
        }
    }

    fn fill(self: *Workspace, layer: *const Layer, sections: *const Neighbourhood) void {
        const in_memory = for (sections) |section| {
            if (section) |source| if (source == .sets) break false;
        } else true;
        if (in_memory) return self.fillCells(layer, sections);
        for (0..sets_max) |set| {
            if (layer.used & (@as(u8, 1) << @intCast(set)) == 0) continue;
            for (sections, &self.masks) |section, *mask| mask.* = sectionMask(layer, section, @intCast(set));
            const volume = &self.sets[set];
            var y: i32 = -@as(i32, halo[1]);
            while (y < 16 + @as(i32, halo[1])) : (y += 1) {
                var z: i32 = -@as(i32, halo[2]);
                while (z < 16 + @as(i32, halo[2])) : (z += 1) {
                    const sy: i2 = @intCast(@divFloor(y, 16));
                    const sz: i2 = @intCast(@divFloor(z, 16));
                    const ly: u4 = @intCast(@mod(y, 16));
                    const lz: u4 = @intCast(@mod(z, 16));
                    const left: u32 = maskRow(&self.masks[neighbour(-1, sy, sz)], ly, lz);
                    const middle: u32 = maskRow(&self.masks[neighbour(0, sy, sz)], ly, lz);
                    const right: u32 = maskRow(&self.masks[neighbour(1, sy, sz)], ly, lz);
                    comptime assert(halo[0] == 8);
                    volume[rowIndex(y, z)] = (left >> 8) | (middle << 8) | ((right & 0xff) << 24);
                }
            }
        }
    }

    fn run(self: *Workspace, rule: Rule) *const Volume {
        if (rule.nodes.len == 0) {
            @memset(&self.scratch[0], std.math.maxInt(u32));
            return &self.scratch[0];
        }
        for (rule.nodes, 0..) |node, index| {
            const out = &self.nodes[index];
            switch (node) {
                .set => |set| out.* = self.sets[set],
                .offset => |offset| shift(out, &self.nodes[offset.of], offset.by[0], offset.by[1], offset.by[2]),
                .any => |box| self.dilate(out, &self.nodes[box.of], box.low, box.high),
                .both => |pair| for (out, self.nodes[pair[0]], self.nodes[pair[1]]) |*row, a, b| {
                    row.* = a & b;
                },
                .either => |pair| for (out, self.nodes[pair[0]], self.nodes[pair[1]]) |*row, a, b| {
                    row.* = a | b;
                },
                .not => |of| for (out, self.nodes[of]) |*row, a| {
                    row.* = ~a;
                },
            }
        }
        return &self.nodes[rule.nodes.len - 1];
    }

    /// Each cell takes the value of `input` at the cell `x`, `y` and `z` away. Values from
    /// past the volume are false.
    fn shift(out: *Volume, input: *const Volume, x: i32, y: i32, z: i32) void {
        var row_y: i32 = -@as(i32, halo[1]);
        while (row_y < 16 + @as(i32, halo[1])) : (row_y += 1) {
            var row_z: i32 = -@as(i32, halo[2]);
            while (row_z < 16 + @as(i32, halo[2])) : (row_z += 1) {
                const from_y = row_y + y;
                const from_z = row_z + z;
                const inside = from_y >= -@as(i32, halo[1]) and from_y < 16 + @as(i32, halo[1]) and from_z >= -@as(i32, halo[2]) and from_z < 16 + @as(i32, halo[2]);
                out[rowIndex(row_y, row_z)] = if (inside) shiftX(input[rowIndex(from_y, from_z)], x) else 0;
            }
        }
    }

    /// Each cell holds when `input` holds anywhere in the box around it, one axis at a time.
    fn dilate(self: *Workspace, out: *Volume, input: *const Volume, low: [3]i8, high: [3]i8) void {
        const along_x = &self.scratch[0];
        for (along_x, input) |*row, value| {
            var merged: u32 = 0;
            var x: i32 = low[0];
            while (x <= high[0]) : (x += 1) merged |= shiftX(value, x);
            row.* = merged;
        }
        const along_z = &self.scratch[1];
        @memset(along_z, 0);
        var z: i32 = low[2];
        while (z <= high[2]) : (z += 1) {
            shift(out, along_x, 0, 0, z);
            for (along_z, out) |*row, value| row.* |= value;
        }
        @memset(out, 0);
        var y: i32 = low[1];
        while (y <= high[1]) : (y += 1) {
            shift(along_x, along_z, 0, y, 0);
            for (out, along_x) |*row, value| row.* |= value;
        }
    }
};

fn sectionMask(layer: *const Layer, section: ?Source, set: Set) [64]u64 {
    const bit = @as(u8, 1) << set;
    const source = section orelse return if (layer.properties[0] & bit != 0) @splat(std.math.maxInt(u64)) else @splat(0);
    switch (source) {
        .sets => |sets| return sets[set],
        .cells => |cells| {
            if (!layer.mayHold(cells, bit)) return @splat(0);
            if (cells == .uniform) return @splat(std.math.maxInt(u64));
            var mask: [64]u64 = @splat(0);
            for (0..256) |row| for (cells.row(@intCast(row)), 0..) |state, x| {
                if (layer.properties[state] & bit != 0) mask[row >> 2] |= @as(u64, 1) << @intCast((row & 3) * 16 + x);
            };
            return mask;
        },
    }
}

fn maskRow(mask: *const [64]u64, y: u4, z: u4) u16 {
    return @truncate(mask[@as(usize, y) * 4 + z / 4] >> @intCast(@as(u6, z % 4) * 16));
}

// Tests build sections in the dense encoding: a 1 and then every cell's state.

const air: u16 = 0;
const grass: u16 = 1;
const dirt: u16 = 2;
const stone: u16 = 3;

const Section = struct {
    bytes: [encoding.dense_block_bytes]u8 = undefined,

    fn filled(state: u16) Section {
        var section: Section = .{};
        section.bytes[0] = 1;
        for (0..4096) |cell| section.set(@intCast(cell), state);
        return section;
    }

    fn set(self: *Section, cell: u12, state: u16) void {
        std.mem.writeInt(u16, self.bytes[1 + @as(usize, cell) * 2 ..][0..2], state, .little);
    }

    fn put(self: *Section, x: u4, y: u4, z: u4, state: u16) void {
        self.set(@as(u12, y) * 256 + @as(u12, z) * 16 + x, state);
    }
};

/// Sets: 0 grass, 1 dirt, 2 blocks that cover what is below them, which grass and dirt do.
const test_properties = [_]u8{ 0, 1 | 4, 2 | 4, 4 };

/// Grass acts when covered, or when dirt it could spread to is in its box.
const grass_nodes = [_]Node{
    .{ .set = 1 },
    .{ .set = 2 },
    .{ .offset = .{ .of = 1, .by = .{ 0, 1, 0 } } },
    .{ .not = 2 },
    .{ .both = .{ 0, 3 } },
    .{ .any = .{ .of = 4, .low = .{ -1, -3, -1 }, .high = .{ 1, 1, 1 } } },
    .{ .either = .{ 5, 2 } },
};

fn flat() Section {
    var section: Section = .filled(air);
    for (0..16) |x| for (0..16) |z| {
        for (0..4) |y| section.put(@intCast(x), @intCast(y), @intCast(z), dirt);
        section.put(@intCast(x), 4, @intCast(z), grass);
    };
    return section;
}

fn testLayer() !Layer {
    var layer: Layer = .init(&test_properties);
    try layer.add(.{ .selected = 0, .nodes = &grass_nodes });
    return layer;
}

test "a grass field acts nowhere, and exposed dirt and cover wake only the grass they reach" {
    const layer = try testLayer();
    var workspace: Workspace = .{};
    var mask: [64]u64 = undefined;
    var field = flat();
    var around: Stored = undefined;
    // Every neighbour is a grass field too, so no edge looks like exposed dirt.
    var neighbours: [27]Section = undefined;
    for (&neighbours, &around, 0..) |*section, *slot, index| {
        section.* = if (index / 9 == 1) flat() else .filled(if (index / 9 == 0) dirt else air);
        slot.* = section;
    }
    around[13] = &field;
    try std.testing.expectEqual(@as(u16, 0), try evaluateStored(&layer, &workspace, around, &mask));

    // Dirt at the surface wakes the eight grass cells around it.
    field.put(5, 4, 5, dirt);
    try std.testing.expectEqual(@as(u16, 8), try evaluateStored(&layer, &workspace, around, &mask));
    try std.testing.expect(mask[4 * 4 + 1] & (@as(u64, 1) << 4) != 0);

    // Stone on one grass cell far away makes it die, so it acts too.
    field.put(12, 5, 12, stone);
    try std.testing.expectEqual(@as(u16, 9), try evaluateStored(&layer, &workspace, around, &mask));

    // Covered dirt is no target: grass only acts by dying where it is covered.
    field.put(5, 5, 5, stone);
    try std.testing.expectEqual(@as(u16, 1), try evaluateStored(&layer, &workspace, around, &mask));
}

test "rules read across section borders" {
    const layer = try testLayer();
    var workspace: Workspace = .{};
    var mask: [64]u64 = undefined;
    var neighbours: [27]Section = undefined;
    var around: Stored = undefined;
    for (&neighbours, &around, 0..) |*section, *slot, index| {
        section.* = if (index / 9 == 1) flat() else .filled(if (index / 9 == 0) dirt else air);
        slot.* = section;
    }
    // Exposed dirt at x 0 of the section to the east wakes the grass at x 15 here.
    neighbours[neighbour(1, 0, 0)].put(0, 4, 7, dirt);
    try std.testing.expectEqual(@as(u16, 3), try evaluateStored(&layer, &workspace, around, &mask));
    // A trench along z at x 6 leaves dirt at y 1, three below the grass and one across, open
    // to the sky. Dirt in its walls is open only sideways, which grass cannot spread onto.
    var step = flat();
    for (0..16) |z| for (2..5) |y| step.put(6, @intCast(y), @intCast(z), air);
    around[13] = &step;
    neighbours[neighbour(1, 0, 0)] = flat();
    try std.testing.expectEqual(@as(u16, 32), try evaluateStored(&layer, &workspace, around, &mask));
}

test "rules without nodes act on every selected cell and need no neighbours" {
    var layer: Layer = .init(&test_properties);
    try layer.add(.{ .selected = 1 });
    var workspace: Workspace = .{};
    var mask: [64]u64 = undefined;
    var field = flat();
    var around: Stored = @splat(null);
    around[13] = &field;
    var sets: Sets = undefined;
    try layer.classify(&field.bytes, &sets);
    try std.testing.expect(!layer.candidates(.{ .sets = &sets }).neighbours);
    try std.testing.expectEqual(@as(u16, 4 * 256), try evaluateStored(&layer, &workspace, around, &mask));
    try std.testing.expectError(error.LayerReach, layer.add(.{ .selected = 0, .nodes = &.{ .{ .set = 1 }, .{ .offset = .{ .of = 0, .by = .{ 0, 5, 0 } } } } }));
}

test "sections as the tick keeps them act as the same sections stored do" {
    const sections = @import("sections.zig");
    const layer = try testLayer();
    const packer = try std.testing.allocator.create(sections.Packer);
    defer std.testing.allocator.destroy(packer);
    packer.* = .{};
    const spaces = try std.testing.allocator.create([27]sections.Packed.Space);
    defer std.testing.allocator.destroy(spaces);
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    var found: usize = 0;
    var widest: usize = 0;
    for (0..240) |round| {
        var stored: [27]Section = undefined;
        var sets: [27]Sets = undefined;
        var encoded: Neighbourhood = undefined;
        var kept: Neighbourhood = undefined;
        for (&stored, &encoded, &kept, spaces, 0..) |*section, *one, *other, *space, index| {
            section.* = if (random.uintLessThan(u8, 3) == 0) .filled(random.uintLessThan(u16, 4)) else if (index / 9 == 1) flat() else .filled(air);
            for (0..random.uintLessThan(usize, 200)) |_| section.set(random.int(u12), random.uintLessThan(u16, 4));
            var states: [4096]u16 = undefined;
            for (&states, 0..) |*state, cell| state.* = std.mem.readInt(u16, section.bytes[1 + cell * 2 ..][0..2], .little);
            // The same blocks at a width they need not take: what is not needed must not show.
            if (round % 3 == 1) {
                space.eight.palette = @splat(0);
                for (0..4) |state| space.eight.palette[state] = @intCast(state);
                for (&space.eight.bytes, states) |*byte, state| byte.* = @intCast(state);
                other.* = .{ .cells = .{ .eight = &space.eight } };
            } else if (round % 3 == 2) {
                space.sixteen.states = states;
                other.* = .{ .cells = .{ .sixteen = &space.sixteen } };
            } else other.* = .{ .cells = packer.pack(&states, space).blocks };
            // What is past the world is not there, and holds air.
            if (index != 13 and random.uintLessThan(u8, 8) == 0) {
                section.* = .filled(air);
                other.* = null;
            }
            try layer.classify(&section.bytes, &sets[index]);
            one.* = .{ .sets = &sets[index] };
        }
        var workspace: Workspace = .{};
        var one: [64]u64 = undefined;
        var other: [64]u64 = undefined;
        const count = layer.evaluate(&workspace, &encoded, &one);
        try std.testing.expectEqual(count, layer.evaluate(&workspace, &kept, &other));
        try std.testing.expectEqualSlices(u64, &one, &other);
        // All that rules could reach, whether these do or not.
        var other_workspace: Workspace = .{};
        workspace.fill(&layer, &encoded);
        other_workspace.fill(&layer, &kept);
        for (0..sets_max) |set| if (layer.used & (@as(u8, 1) << @intCast(set)) != 0) try std.testing.expectEqualSlices(u32, &workspace.sets[set], &other_workspace.sets[set]);
        widest = @max(widest, count);
        found += @intFromBool(count > 0);
    }
    try std.testing.expect(found > 80 and widest > 100);
}

/// The 27 sections around one as stored, by `neighbour`. A null one holds air.
const Stored = [27]?*const Section;

/// Evaluates sections as stored, classified as the terrain thread classifies them.
fn evaluateStored(layer: *const Layer, workspace: *Workspace, sections: Stored, output: *[64]u64) !u16 {
    var sets: [27]Sets = undefined;
    var around: Neighbourhood = @splat(null);
    for (sections, &sets, &around) |section, *cells, *slot| if (section) |stored| {
        try layer.classify(&stored.bytes, cells);
        slot.* = .{ .sets = cells };
    };
    return layer.evaluate(workspace, &around, output);
}
