const std = @import("std");
const section_views = @import("lighting").section_views;
const storage = @import("storage");
const records = @import("records");
const chunks = @import("chunks");
const game_data = @import("game_data");
const geometry = @import("bounds.zig");
const visibility = @import("section_visibility.zig");
const chunk_horizon = @import("chunk_horizon.zig");
const disclosure = @import("section_disclosure.zig");
const section_visibility_source = @import("section_visibility_source.zig");
const assert = std.debug.assert;
pub const occluder_property: u8 = 1;
const column_metadata_bytes = (5 + 36) * @sizeOf(u32);
pub const prepared_codec: chunks.classification.Codec = .{
    .identity = "lightning_rod:section_visibility:8",
    .maximum = visibility.Section.prepared_bytes,
    .prefix_bytes = visibility.Section.prefix_bytes,
    .encode = prepareSection,
    .column = .{ .identity = "lightning_rod:column_visibility:4", .maximum = column_metadata_bytes, .encode = prepareColumn },
};

fn prepareColumn(summary_: *const chunks.classification.ColumnSummary, output: []u8) storage.Error!usize {
    assert(output.len >= column_metadata_bytes and summary_.prefix_bytes == prepared_codec.prefix_bytes);
    var known: u32 = 0;
    var open: u32 = 0;
    var closed: u32 = 0;
    var air: u32 = 0;
    var stone: u32 = 0;
    var topology: disclosure.Column = .{};
    var pending = summary_.known;
    while (pending != 0) : (pending &= pending - 1) {
        const offset = @ctz(pending);
        const bit = @as(u32, 1) << @intCast(offset);
        const common = summary_.common[offset];
        const section: disclosure.Topology = if (common & occluder_property != 0) .closed else if (common & open_property != 0) .open else if (summary_.prefixed & bit != 0) try visibility.Section.prefixTopology(summary_.prefixes[offset][0..summary_.prefix_bytes]) else continue;
        topology.set(offset, section);
        known |= bit;
        open |= bit * @intFromBool(common & open_property != 0);
        closed |= bit * @intFromBool(common & occluder_property != 0);
        air |= bit * @intFromBool(common & air_property != 0);
        stone |= bit * @intFromBool(common & stone_property != 0);
    }
    for ([_]u32{ known, open, closed, air, stone }, 0..) |value, index| std.mem.writeInt(u32, output[index * 4 ..][0..4], value, .little);
    for (topology.paths, 0..) |value, index| std.mem.writeInt(u32, output[20 + index * 4 ..][0..4], value, .little);
    return column_metadata_bytes;
}

fn prepareSection(classified: *const chunks.encoding.Classification.Known, output: []u8) storage.Error!usize {
    assert(classified.property == occluder_property);
    const bits: @Vector(64, u64) = classified.selected;
    if (@reduce(.Or, bits) == 0 or @reduce(.And, bits) == std.math.maxInt(u64)) return 0;
    var data: visibility.Section = .{};
    var workspace: visibility.Workspace = undefined;
    data.build(&classified.selected, &workspace, output);
    return data.writePrepared(output);
}
const open_property: u8 = 2;
const air_property: u8 = 4;
const stone_property: u8 = 8;
const no_section = std.math.maxInt(u32);

pub const Column = struct { world: u32, x: i32, z: i32, minimum: i32 };
pub const camera_margin = 5;
const source_side = 16 + 2 * camera_margin;
const open_section: visibility.Section = .{};
const closed_section: visibility.Section = .{
    .solid = @splat(std.math.maxInt(u64)),
    .connections = @splat(0),
    .faces = 0,
    .components = 0,
    .boundary_components = 0,
    .kind = .solid,
    .topology = .closed,
    .boundary_open = false,
};
comptime {
    assert(camera_margin > 0 and camera_margin < 16 and source_side <= 32);
}
/// Tells fast heads from slow ones by how long they stay in a section.
/// Fast heads keep the octant flood and its section-wide reuse: rebuilding direction cones
/// every few blocks costs far more than the few sections they hide at flight speed.
pub const Pace = struct {
    /// Moving updates a head must spend in one section to count as slow, about a second.
    pub const slow_updates = 20;

    section: ?[3]i32 = null,
    updates: u32 = 0,
    fast: bool = false,

    pub fn observe(self: *Pace, point: [3]i32) void {
        const section = [3]i32{ @divFloor(point[0], 16), @divFloor(point[1], 16), @divFloor(point[2], 16) };
        if (self.section) |previous| {
            if (std.meta.eql(previous, section)) {
                self.updates +|= 1;
                if (self.updates >= slow_updates) self.fast = false;
                return;
            }
            self.fast = self.updates < slow_updates;
        }
        self.section = section;
        self.updates = 0;
    }

    pub fn precision(self: *const Pace) Source.Precision {
        return if (self.fast) .octant else .head;
    }
};

pub const Source = struct {
    // A captured component can extend one section along both horizontal axes.
    pub const horizon_padding = 2;
    section: chunks.Section,
    component: u12,
    point: [3]i32,
    camera_bounds: visibility.Bounds,
    // Heads that may reuse this source, and the box their eyes (or cameras) stay within.
    // Flood rays start inside `eye`; null keeps every direction of each octant.
    reach: visibility.Bounds = undefined,
    eye: ?visibility.Bounds = null,
    precision: Precision = .octant,
    cells: u32 = 0,
    open_cells: u27 = 0,
    starts: [27]u6 = @splat(0),
    membership: [64]u64 = @splat(0),

    pub fn bounds(self: *const Source) geometry.Box {
        return .{ .minimum = .{ self.section.x * 16 - 16, self.section.y * 16 - 16, self.section.z * 16 - 16 }, .maximum = .{ self.section.x * 16 + 32, self.section.y * 16 + 32, self.section.z * 16 + 32 } };
    }

    /// How tightly flood rays are tied to the head. Head cells are aligned and divide
    /// sections, so a cell never spans two sources. Larger cells reuse a flood longer
    /// but widen the eye box and so disclose more.
    pub const Precision = enum {
        /// Every direction of each octant; reused across the section and its open neighbors.
        octant,
        /// Rays start in the head cell widened by the third-person camera margin.
        cell,
        /// Rays start in the head cell alone, ignoring the third-person camera.
        head,

        /// Head cells are aligned and divide sections, so a cell never spans two sources.
        pub const cell_size = 4;
        comptime {
            assert(16 % cell_size == 0);
        }

        fn margin(self: Precision) i32 {
            return if (self == .cell) camera_margin else 0;
        }
    };
    /// Blocks the eye can sit below the standing eye that callers pass as the point.
    pub const pose_drop = 2;

    /// Limits where flood rays start; the head stays inside `reach` while this source is reused.
    /// Head precision ignores the third-person camera: its cameras sit within four blocks of
    /// the eye and the cones are coarse, so it disclosed nothing more for any sampled F5
    /// camera in the cave benchmarks, while hiding about half of what the margin let through.
    pub fn limitEye(self: *Source, precision: Precision) void {
        if (precision == .octant) return;
        const cell_size = Precision.cell_size;
        const margin = precision.margin();
        // A sealed source discloses only its own section, so directions cannot matter.
        if (self.cells == 1 << 13 and self.starts[13] == 0) return;
        // Open air is reused across the whole neighborhood, which keeps fast flight cheap.
        // Its flood seeds all 27 sections, so rays start anywhere in them and nowhere else.
        const open = self.open_cells == std.math.maxInt(u27);
        const origin = [3]i32{ self.section.x * 16, self.section.y * 16, self.section.z * 16 };
        var eye: visibility.Bounds = undefined;
        for (0..3) |axis| {
            const cell = @divFloor(self.point[axis], cell_size) * cell_size;
            self.reach.minimum[axis] = if (open) origin[axis] - 16 else cell;
            self.reach.maximum[axis] = if (open) origin[axis] + 32 else cell + cell_size;
            eye.minimum[axis] = if (open) self.reach.minimum[axis] else self.reach.minimum[axis] - margin;
            eye.maximum[axis] = if (open) self.reach.maximum[axis] else self.reach.maximum[axis] + margin;
            // The reused point is the standing eye; crouching, swimming and crawling lower it.
            if (axis == 1 and !open) eye.minimum[axis] -= pose_drop;
            // Outside open air the camera stays in the head's component, which the camera bounds hold.
            if (!open) {
                eye.minimum[axis] = @max(eye.minimum[axis], self.camera_bounds.minimum[axis]);
                eye.maximum[axis] = @min(eye.maximum[axis], self.camera_bounds.maximum[axis]);
            }
            assert(self.reach.minimum[axis] <= self.point[axis] and self.point[axis] < self.reach.maximum[axis]);
            assert(eye.minimum[axis] < eye.maximum[axis]);
        }
        self.eye = eye;
        self.precision = precision;
    }

    pub fn supports(self: *const Source, world: u32, point: [3]i32) bool {
        if (world != self.section.world) return false;
        if (std.meta.eql(self.point, point)) return true;
        if (self.eye != null) {
            for (point, self.reach.minimum, self.reach.maximum) |value, minimum, maximum| {
                if (value < minimum or value >= maximum) return false;
            }
        }
        const x = @as(i64, @divFloor(point[0], 16)) - self.section.x;
        const y = @as(i64, @divFloor(point[1], 16)) - self.section.y;
        const z = @as(i64, @divFloor(point[2], 16)) - self.section.z;
        if (@abs(x) > 1 or @abs(y) > 1 or @abs(z) > 1) return false;
        if (x != 0 or y != 0 or z != 0) {
            const cell: u5 = @intCast((z + 1) * 9 + (y + 1) * 3 + x + 1);
            return self.open_cells & (@as(u27, 1) << cell) != 0;
        }
        const bits = &self.membership;
        const index: usize = @intCast(@mod(point[1], 16) * 256 + @mod(point[2], 16) * 16 + @mod(point[0], 16));
        return bits[index / 64] & (@as(u64, 1) << @as(u6, @intCast(index % 64))) != 0;
    }
};

const Tile = struct {
    index: usize = 0,
    column: ?Column = null,
    count: usize = 0,
    known: u32 = 0,
    classified: u32 = 0,
    initialized: u32 = 0,
    air: u32 = 0,
    stone: u32 = 0,
    open: u32 = 0,
    closed: u32 = 0,
    /// Sections that may be all air or all stone and not marked so: the palette they were learned
    /// from had entries no cell is of, or they came from a frame's metadata or the stored
    /// classification, where nobody knows whether it had. For checks, so what a palette leaves over
    /// is only looked for where safety is checked.
    loose: u32 = 0,
    previous: ?usize = null,
    next: ?usize = null,
    sections: [section_views.maximum_sections]u32 = @splat(no_section),
    topology: disclosure.Column = .{},
    topology_known: u32 = 0,
};

const MixedSection = struct {
    data: *visibility.Section = undefined,
    tile: ?usize = null,
    offset: usize = 0,
    previous: ?usize = null,
    next: ?usize = null,
};

const Summary = struct {
    classified: u32 = 0,
    topology: disclosure.Column = .{},
    topology_known: u32 = 0,
    open: u32,
    closed: u32,
    air: u32,
    stone: u32,
    /// As a tile's.
    loose: u32 = 0,
    count: u8,

    fn section(self: *const Summary, offset: usize) ?*const visibility.Section {
        assert(offset < self.count);
        const bit = @as(u32, 1) << @intCast(offset);
        if (self.open & bit != 0) return &open_section;
        if (self.closed & bit != 0) return &closed_section;
        return null;
    }
};

const Key = struct { section: chunks.Section, component: u12, minimum: i32, count: usize, radius: i32 };

// The flood and its direction bounds are tested with the world that drives them.
test {
    _ = disclosure;
    _ = @import("section_cone.zig");
}

const View = struct {
    key: ?Key = null,
    masks: []u32,
    outgoing: []u32,
    capture_frontier: bool = false,
    masks_key: ?Key = null,
    mask_changes: std.DynamicBitSetUnmanaged,
    topology_slots: []u32,
    topology_cached: std.DynamicBitSetUnmanaged,

    origin: Source = undefined,
    source_dirty: bool = false,
    // The masks are what a whole flood from `origin` over the topology as it is now decides,
    // so a source made again that floods the same way may take them as they are.
    masks_valid: bool = false,

    ready: bool = false,
    revision: u64 = 0,
};

test "fully retained topology pools decline optional entries without recycling leases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var world = try World.init(bounded.allocator(), .{ .columns = 1, .views = 2, .radius = 0, .summary_columns = 2 });
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    const a: Column = .{ .world = 0, .x = 0, .z = 0, .minimum = 0 };
    const b: Column = .{ .world = 0, .x = 1, .z = 0, .minimum = 0 };
    const c: Column = .{ .world = 0, .x = 2, .z = 0, .minimum = 0 };
    world.learnSection(a, 1, 0, .{ .uniform = 0 });
    _ = world.cachedTopology(0, a, 1).?;
    world.learnSection(b, 1, 0, .{ .uniform = 0 });
    _ = world.cachedTopology(1, b, 1).?;
    try std.testing.expect(world.reserveSummary(c, 1) == null);
    try std.testing.expectEqual(@as(u32, 1), world.cachedTopology(0, a, 1).?.known);
    try std.testing.expectEqual(@as(u32, 1), world.cachedTopology(1, b, 1).?.known);
    world.releaseTopology(0, 0);
    try std.testing.expect(world.reserveSummary(c, 1) != null);
    try std.testing.expectEqual(@as(u32, 1), world.cachedTopology(1, b, 1).?.known);
    world.invalidate();
    for (world.summary_references) |references| try std.testing.expectEqual(@as(usize, 0), references);
    try std.testing.expect(!bounded.has_induced_failure);
}

test "summary leases and eviction capacity match independent observer ownership" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var world = try World.init(bounded.allocator(), .{ .columns = 1, .views = 8, .radius = 0, .summary_columns = 12 });
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    var expected: [8]?Column = @splat(null);
    var random = std.Random.DefaultPrng.init(0x4bd17e);
    const none = std.math.maxInt(u32);
    for (0..4096) |step| {
        const owner = random.random().uintLessThan(usize, expected.len);
        if (step % 19 == 0) {
            world.invalidate();
            expected = @splat(null);
        } else if (step % 5 == 0) {
            world.releaseTopology(owner, 0);
            expected[owner] = null;
        } else {
            const column: Column = .{ .world = random.random().uintLessThan(u32, 3), .x = random.random().intRangeAtMost(i32, -16, 16), .z = random.random().intRangeAtMost(i32, -16, 16), .minimum = 0 };
            const summary_ = world.reserveSummary(column, 1).?;
            summary_.open = 1;
            summary_.topology.set(0, .open);
            summary_.topology_known = 1;
            try std.testing.expectEqual(@as(u32, 1), world.cachedTopology(owner, column, 1).?.known);
            expected[owner] = column;
        }
        var references: [12]usize = @splat(0);
        for (expected, 0..) |column, owner_| {
            const slot = world.views[owner_].topology_slots[0];
            if (column) |key| {
                try std.testing.expect(slot < world.summary_keys.len);
                try std.testing.expectEqualDeep(key, world.summary_keys[slot]);
                references[slot] += 1;
            } else try std.testing.expectEqual(none, slot);
        }
        try std.testing.expectEqualSlices(usize, &references, world.summary_references);
        var queued: [12]bool = @splat(false);
        var cursor = world.summary_oldest;
        var previous: u32 = none;
        while (cursor != none) {
            try std.testing.expect(cursor < queued.len and !queued[cursor]);
            try std.testing.expectEqual(previous, world.summary_previous[cursor]);
            queued[cursor] = true;
            previous = cursor;
            cursor = world.summary_next[cursor];
        }
        try std.testing.expectEqual(previous, world.summary_newest);
        for (queued, references) |available, count| try std.testing.expectEqual(count == 0, available);
    }
    try std.testing.expect(!bounded.has_induced_failure);
}

test "prepared column metadata equals section prefixes and rejects malformed masks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var reference = try World.init(bounded.allocator(), .{ .columns = 1, .views = 1, .radius = 0, .summary_columns = 4 });
    var prepared = try World.init(bounded.allocator(), .{ .columns = 1, .views = 1, .radius = 0, .summary_columns = 4 });
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    const column: chunks.classification.Column = .{ .world = 0, .x = 0, .z = 0, .minimum = 0, .count = 8 };
    const key: Column = .{ .world = 0, .x = 0, .z = 0, .minimum = 0 };
    var input: chunks.classification.ColumnSummary = .{ .known = 255, .prefixed = 0, .prefix_bytes = prepared_codec.prefix_bytes };
    for (0..8) |offset| {
        if (offset % 3 == 0) {
            input.common[offset] = open_property | air_property;
        } else if (offset % 3 == 1) {
            input.common[offset] = occluder_property | stone_property;
        } else {
            input.prefixed |= @as(u32, 1) << @intCast(offset);
            std.mem.writeInt(u40, input.prefixes[offset][0..visibility.Section.prefix_bytes], disclosure.Topology.open.paths, .little);
        }
    }
    _ = try reference.learnColumnTopology(&.{column}, &.{input});
    var bytes: [column_metadata_bytes]u8 = undefined;
    try std.testing.expectEqual(bytes.len, try prepareColumn(&input, &bytes));
    try std.testing.expect(try prepared.learnPreparedColumn(key, 8, &bytes));
    try std.testing.expectEqualDeep(reference.summary(key, 8).?.*, prepared.summary(key, 8).?.*);
    const original = bytes;
    bytes[3] = 128;
    try std.testing.expectError(error.Corrupt, prepared.learnPreparedColumn(key, 8, &bytes));
    bytes = original;
    bytes[4] |= 2;
    try std.testing.expectError(error.Corrupt, prepared.learnPreparedColumn(key, 8, &bytes));
    bytes = original;
    bytes[20] |= 2;
    try std.testing.expectError(error.Corrupt, prepared.learnPreparedColumn(key, 8, &bytes));
    try std.testing.expectError(error.Corrupt, prepared.learnPreparedColumn(key, 8, bytes[0 .. bytes.len - 1]));
    try std.testing.expect(!bounded.has_induced_failure);
}

test "a whole section made mixed while forgotten is learned again after its column's metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var world = try World.init(arena.allocator(), .{ .columns = 1, .views = 1, .radius = 0, .summary_columns = 4 });
    const key: Column = .{ .world = 0, .x = 0, .z = 0, .minimum = 0 };
    world.learnSection(key, 2, 0, .{ .uniform = 0 });
    world.learnSection(key, 2, 1, .{ .uniform = 0 });
    // A block placed in the air of the lower section forgets it until its blocks are read again.
    world.changed(0, 0, .{ .minimum = .{ 0, 0, 0 }, .maximum = .{ 1, 1, 1 } }, false);
    // The column's metadata, made after the edit, says it is mixed, with the paths of open air.
    var input: chunks.classification.ColumnSummary = .{ .known = 3, .prefixed = 1, .prefix_bytes = prepared_codec.prefix_bytes };
    std.mem.writeInt(u40, input.prefixes[0][0..visibility.Section.prefix_bytes], disclosure.Topology.open.paths, .little);
    input.common[1] = open_property | air_property;
    var bytes: [column_metadata_bytes]u8 = undefined;
    try std.testing.expectEqual(bytes.len, try prepareColumn(&input, &bytes));
    try std.testing.expect(try world.learnPreparedColumn(key, 2, &bytes));
    try std.testing.expect(!world.known(.{ .world = 0, .x = 0, .z = 0, .y = 0 }, 0, 2));
    var states: [4096]u16 = @splat(0);
    states[0] = game_data.registry.block_stone_default_state;
    world.learnSection(key, 2, 0, .{ .dense = &states });
    try std.testing.expect(world.known(.{ .world = 0, .x = 0, .z = 0, .y = 0 }, 0, 2));
    const tile = &world.tiles[world.lookup.get(key).?];
    try std.testing.expect(tile.open & 1 == 0 and tile.closed & 1 == 0 and tile.sections[0] != no_section);
}

/// What the geometry fuzz test's sections hold: one of these, in each of six columns of eight.
const FuzzKind = enum(u8) {
    air,
    stone,
    /// All air, in blocks the geometry reads one by one.
    open_blocks,
    /// One stone block in air.
    block,
    /// Stone below, air above.
    floor,

    const count = 5;
    const stone_state = game_data.registry.block_stone_default_state;
    const open_states: [4096]u16 = @splat(0);
    const block_states: [4096]u16 = states: {
        var states: [4096]u16 = @splat(0);
        states[0] = stone_state;
        break :states states;
    };
    const floor_states: [4096]u16 = states: {
        var states: [4096]u16 = @splat(0);
        @memset(states[0..2048], stone_state);
        break :states states;
    };

    fn view(self: FuzzKind) section_views.Section.View {
        return switch (self) {
            .air => .{ .uniform = 0 },
            .stone => .{ .uniform = stone_state },
            .open_blocks => .{ .dense = &open_states },
            .block => .{ .dense = &block_states },
            .floor => .{ .dense = &floor_states },
        };
    }
};

/// What a kind is, worked out on its own: its properties in common, its occluders and topology.
const FuzzTruth = struct {
    common: [FuzzKind.count]u8,
    solid: [FuzzKind.count][64]u64,
    topology: [FuzzKind.count]disclosure.Topology,
    prefixes: [FuzzKind.count][visibility.Section.prefix_bytes]u8,

    fn init(properties: []const u8) !FuzzTruth {
        var self: FuzzTruth = undefined;
        for (0..FuzzKind.count) |index| {
            const kind: FuzzKind = @fromBackingInt(@intCast(index));
            var common: u8 = 0xff;
            var solid: [64]u64 = @splat(0);
            for (0..4096) |block| {
                const state = kind.view().get(@intCast(block));
                common &= properties[state];
                if (properties[state] & occluder_property != 0) solid[block / 64] |= @as(u64, 1) << @intCast(block % 64);
            }
            self.common[index] = common;
            self.solid[index] = solid;
            self.prefixes[index] = @splat(0);
            if (common & occluder_property != 0) {
                self.topology[index] = .closed;
            } else if (common & open_property != 0) {
                self.topology[index] = .open;
            } else {
                var prepared: [visibility.Section.prepared_bytes]u8 = undefined;
                const known: chunks.encoding.Classification.Known = .{ .common = common, .property = occluder_property, .selected = solid };
                _ = try prepareSection(&known, &prepared);
                self.prefixes[index] = prepared[0..visibility.Section.prefix_bytes].*;
                self.topology[index] = try visibility.Section.prefixTopology(&self.prefixes[index]);
            }
        }
        return self;
    }
};

const FuzzBlocks = struct {
    const columns = 6;
    const sections = 8;
    kinds: [columns][sections]FuzzKind = @splat(@splat(.air)),

    fn column(index: usize) Column {
        return .{ .world = 0, .x = @intCast(index % 3), .z = @intCast(index / 3), .minimum = 0 };
    }

    fn views(self: *const FuzzBlocks, index: usize) [sections]section_views.Section {
        var result: [sections]section_views.Section = undefined;
        for (&result, self.kinds[index]) |*section_, kind| section_.* = .{ .stamp = .{}, .view = kind.view() };
        return result;
    }

    /// The column's summary as the chunk store makes it from its blocks, of the sections in `known`.
    fn summary(self: *const FuzzBlocks, truth: *const FuzzTruth, index: usize, known: u32) chunks.classification.ColumnSummary {
        var result: chunks.classification.ColumnSummary = .{ .known = known, .prefix_bytes = prepared_codec.prefix_bytes };
        for (self.kinds[index], 0..) |kind, offset| {
            const bit = @as(u32, 1) << @intCast(offset);
            if (known & bit == 0) continue;
            result.common[offset] = truth.common[@backingInt(kind)];
            if (truth.common[@backingInt(kind)] & (open_property | occluder_property) != 0) continue;
            result.prefixed |= bit;
            result.prefixes[offset][0..visibility.Section.prefix_bytes].* = truth.prefixes[@backingInt(kind)];
        }
        return result;
    }
};

/// What holds of every tile and summary after any call: its masks agree with one another, a
/// section held mixed has its own entry in the mixed pool, and what it knows is what the blocks are.
fn checkFuzzWorld(world: *World, blocks: *const FuzzBlocks, truth: *const FuzzTruth) !void {
    const all: u32 = (1 << FuzzBlocks.sections) - 1;
    var held: usize = 0;
    var entries: usize = 0;
    for (world.tiles, 0..) |*tile, slot| {
        try std.testing.expectEqual(slot, tile.index);
        const column = tile.column orelse continue;
        held += 1;
        try std.testing.expectEqual(slot, world.lookup.get(column).?);
        const index: usize = @intCast(column.z * 3 + column.x);
        for ([_]u32{ tile.known, tile.classified, tile.initialized, tile.topology_known, tile.open, tile.closed, tile.air, tile.stone }) |mask| try std.testing.expect(mask & ~all == 0);
        try std.testing.expect(tile.known & ~tile.initialized == 0);
        try std.testing.expect(tile.known & ~tile.classified == 0);
        try std.testing.expect(tile.known & ~tile.topology_known == 0);
        try std.testing.expect(tile.open & tile.closed == 0);
        try std.testing.expect((tile.open | tile.closed) & ~tile.initialized == 0);
        try std.testing.expect(tile.air & ~tile.open == 0 and tile.stone & ~tile.closed == 0);
        for (0..FuzzBlocks.sections) |offset| {
            const bit = @as(u32, 1) << @intCast(offset);
            const entry = tile.sections[offset];
            const mixed = tile.initialized & bit != 0 and (tile.open | tile.closed) & bit == 0;
            try std.testing.expectEqual(mixed, entry != no_section);
            if (entry != no_section) {
                entries += 1;
                try std.testing.expect(world.mixed[entry].tile.? == slot and world.mixed[entry].offset == offset);
            }
            const kind = @backingInt(blocks.kinds[index][offset]);
            if (tile.topology_known & bit != 0) try std.testing.expectEqual(truth.topology[kind], tile.topology.get(offset));
            if (tile.known & bit == 0) continue;
            try std.testing.expectEqual(truth.common[kind] & open_property != 0, tile.open & bit != 0);
            try std.testing.expectEqual(truth.common[kind] & occluder_property != 0, tile.closed & bit != 0);
            try std.testing.expectEqual(truth.common[kind] & air_property != 0, tile.air & bit != 0);
            try std.testing.expectEqual(truth.common[kind] & stone_property != 0, tile.stone & bit != 0);
            try std.testing.expectEqualSlices(u64, &truth.solid[kind], &world.sectionPointer(tile, offset).solid);
        }
    }
    try std.testing.expectEqual(held, world.lookup.count());
    try std.testing.expectEqual(entries, world.mixed_used);
    try std.testing.expect(world.mixed_used <= world.mixed.len);
    var listed: usize = 0;
    var cursor = world.oldest_mixed;
    var previous: ?usize = null;
    while (cursor) |entry| : (cursor = world.mixed[entry].next) {
        try std.testing.expect(world.mixed[entry].tile != null and world.mixed[entry].previous == previous);
        listed += 1;
        previous = entry;
    }
    try std.testing.expectEqual(previous, world.newest_mixed);
    try std.testing.expectEqual(entries, listed);
    for (world.summaries.keys(), world.summaries.values()) |column, slot| {
        const value = &world.summary_values[slot];
        const index: usize = @intCast(column.z * 3 + column.x);
        try std.testing.expect(value.open & value.closed == 0 and value.air & ~value.open == 0 and value.stone & ~value.closed == 0);
        for (0..FuzzBlocks.sections) |offset| {
            const bit = @as(u32, 1) << @intCast(offset);
            const kind = @backingInt(blocks.kinds[index][offset]);
            if (value.topology_known & bit != 0) try std.testing.expectEqual(truth.topology[kind], value.topology.get(offset));
            if (value.open & bit != 0) try std.testing.expect(truth.common[kind] & open_property != 0);
            if (value.closed & bit != 0) try std.testing.expect(truth.common[kind] & occluder_property != 0);
        }
    }
}

/// Learns, edits and forgets sections of a few columns in any order, as streaming does, with
/// fewer tiles, summaries and mixed sections than the columns hold, so each is reclaimed.
fn fuzzGeometry(_: void, smith: *std.testing.Smith) !void {
    var input: [256]u8 = @splat(0);
    smith.bytesWithHash(&input, 1);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var world = try World.init(arena.allocator(), .{ .columns = 4, .views = 1, .radius = 0, .mixed_sections = 27, .summary_columns = 4 });
    const truth = try FuzzTruth.init(world.properties);
    var blocks: FuzzBlocks = .{};
    var at: usize = 0;
    while (at + 4 <= input.len) : (at += 4) {
        const operation = input[at];
        const index = input[at + 1] % FuzzBlocks.columns;
        const offset = input[at + 2] % FuzzBlocks.sections;
        const argument = input[at + 3];
        const column = FuzzBlocks.column(index);
        switch (operation % 8) {
            0, 7 => world.learnSection(column, FuzzBlocks.sections, offset, blocks.kinds[index][offset].view()),
            1 => {
                const kind: FuzzKind = @fromBackingInt(@intCast(argument % FuzzKind.count));
                const before = blocks.kinds[index][offset];
                blocks.kinds[index][offset] = kind;
                // Streaming tells the geometry only of edits that change what occludes.
                if (std.mem.eql(u64, &truth.solid[@backingInt(before)], &truth.solid[@backingInt(kind)]) and
                    truth.common[@backingInt(before)] == truth.common[@backingInt(kind)]) continue;
                const low: [3]i32 = .{ column.x * 16, @as(i32, offset) * 16, column.z * 16 };
                const relearned = argument & 0x80 != 0;
                world.changed(0, 0, .{ .minimum = low, .maximum = .{ low[0] + 16, low[1] + 16, low[2] + 16 } }, relearned);
                if (relearned) {
                    if (world.holds(column)) world.learnSection(column, FuzzBlocks.sections, offset, kind.view());
                    world.settleChanges();
                }
            },
            2 => world.invalidate(),
            3 => {
                const summary_ = blocks.summary(&truth, index, (1 << FuzzBlocks.sections) - 1);
                var bytes: [column_metadata_bytes]u8 = undefined;
                _ = try prepareColumn(&summary_, &bytes);
                try std.testing.expect(try world.learnPreparedColumn(column, FuzzBlocks.sections, &bytes));
            },
            4 => {
                const summary_ = blocks.summary(&truth, index, argument);
                const key: chunks.classification.Column = .{ .world = 0, .x = column.x, .z = column.z, .minimum = 0, .count = FuzzBlocks.sections };
                _ = try world.learnColumnTopology(&.{key}, &.{summary_});
            },
            5 => world.learnConstants(column, &blocks.views(index)),
            6 => world.learn(column, &blocks.views(index)),
            else => unreachable,
        }
        try checkFuzzWorld(&world, &blocks, &truth);
    }
}

test "fuzz section visibility geometry against the blocks it learns" {
    var corpus: [4][256]u8 = undefined;
    for (&corpus, 0..) |*input, seed| {
        var random = std.Random.DefaultPrng.init(seed);
        random.random().bytes(input);
    }
    // A whole section edited to mixed and forgotten, then its column's metadata: the bench crash.
    const forgotten_mixed = [256]u8{
        24,  247, 49,  24,  230, 3,   247, 216, 60,  146, 131, 183, 116, 208, 85,  205, 249, 9,   231, 39,  105, 75,  166, 65,
        59,  183, 25,  9,   12,  2,   117, 104, 215, 53,  102, 60,  141, 26,  187, 233, 64,  126, 47,  250, 114, 106, 25,  113,
        60,  246, 119, 151, 141, 131, 123, 12,  76,  101, 82,  121, 246, 30,  153, 174, 44,  7,   23,  199, 90,  9,   236, 105,
        181, 71,  146, 215, 234, 212, 93,  166, 130, 13,  138, 138, 93,  71,  137, 217, 164, 110, 218, 56,  152, 126, 34,  205,
        251, 88,  207, 38,  26,  82,  175, 134, 223, 81,  63,  233, 102, 113, 201, 64,  150, 110, 142, 77,  161, 58,  97,  216,
        152, 166, 227, 131, 112, 125, 131, 19,  41,  42,  23,  40,  219, 53,  25,  126, 255, 56,  143, 219, 248, 186, 130, 30,
        3,   110, 132, 232, 158, 199, 218, 6,   33,  114, 195, 239, 217, 234, 43,  192, 8,   208, 127, 50,  50,  33,  218, 0,
        157, 151, 216, 41,  106, 216, 235, 99,  218, 186, 70,  174, 163, 171, 155, 27,  118, 152, 77,  141, 221, 244, 217, 168,
        76,  165, 16,  73,  249, 74,  107, 164, 112, 205, 230, 94,  208, 219, 117, 55,  121, 245, 40,  89,  167, 165, 207, 253,
        237, 11,  47,  254, 115, 144, 16,  178, 221, 249, 199, 93,  141, 234, 202, 112, 56,  77,  134, 229, 103, 196, 78,  50,
        225, 87,  9,   197, 125, 20,  87,  246, 179, 116, 107, 241, 109, 182, 216, 23,
    };
    try std.testing.fuzz({}, fuzzGeometry, .{ .corpus = &.{ &corpus[0], &corpus[1], &corpus[2], &corpus[3], &forgotten_mixed } });
}

test "a column known in part learns from stored summaries only what it did not know" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var world = try World.init(arena.allocator(), .{ .columns = 1, .views = 1, .radius = 0, .summary_columns = 4 });
    const column: chunks.classification.Column = .{ .world = 0, .x = 0, .z = 0, .minimum = 0, .count = 2 };
    const key: Column = .{ .world = 0, .x = 0, .z = 0, .minimum = 0 };
    world.learnSection(key, 2, 0, .{ .uniform = 0 });
    try std.testing.expectEqual(@as(u32, 1), world.knownTopology(key, 2));
    // Nothing stored of the section it lacks: it learned nothing.
    var input: chunks.classification.ColumnSummary = .{ .known = 1, .prefixed = 0, .prefix_bytes = prepared_codec.prefix_bytes };
    input.common[0] = open_property | air_property;
    try std.testing.expect(!try world.learnColumnTopology(&.{column}, &.{input}));
    // The section it lacks is stored: it learned that.
    input.known = 3;
    input.common[1] = occluder_property | stone_property;
    try std.testing.expect(try world.learnColumnTopology(&.{column}, &.{input}));
    try std.testing.expectEqual(@as(u32, 3), world.knownTopology(key, 2));
    try std.testing.expect(!try world.learnColumnTopology(&.{column}, &.{input}));
}

test "visibility snapshot completes while unrelated columns compete for the shared cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var world = try World.init(arena.allocator(), .{ .columns = 25, .views = 1, .radius = 2 });
    for (0..9) |index| world.learnSection(.{ .world = 0, .x = @as(i32, @intCast(index % 3)) - 1, .z = @as(i32, @intCast(index / 3)) - 1, .minimum = 0 }, 1, 0, .{ .uniform = 0 });
    var source_storage: Source = undefined;
    const source = world.source(0, 0, 1, .{ 8, 8, 8 }, &source_storage) orelse return error.TestUnexpectedResult;
    const view_index = @as(usize, 0);
    world.begin(view_index, source, 0, 1, 2);
    var rounds: usize = 0;
    while (!world.ready(view_index)) : (rounds += 1) {
        try std.testing.expect(rounds < 8 * 25);
        const result = world.advance();
        for (result.requests) |section| world.learnSection(.{ .world = section.world, .x = section.x, .z = section.z, .minimum = 0 }, 1, 0, .{ .uniform = 0 });
        for (0..32) |index| world.learnSection(.{ .world = 0, .x = @intCast(100 + rounds * 32 + index), .z = 0, .minimum = 0 }, 1, 0, .{ .uniform = 0 });
        for (result.requests) |at| try std.testing.expect(world.known(.{ .world = at.world, .x = at.x, .y = at.minimum, .z = at.z }, 0, 1));
    }
    try std.testing.expectEqual(@as(u64, 1), world.completed);
}

test "a view that moves asks only for columns the world does not know in full" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var world = try World.init(arena.allocator(), .{ .columns = 64, .views = 1, .radius = 2, .summary_columns = 64 });
    // Every column the view reaches from either place is known, those it never reached from the
    // first too: the second asks for none of them.
    for (0..7) |z| for (0..7) |x| world.learnSection(.{ .world = 0, .x = @as(i32, @intCast(x)) - 3, .z = @as(i32, @intCast(z)) - 3, .minimum = 0 }, 1, 0, .{ .uniform = 0 });
    var source_storage: Source = undefined;
    for ([_]i32{ 8, 24 }) |x| {
        const source = world.source(0, 0, 1, .{ x, 8, 8 }, &source_storage) orelse return error.TestUnexpectedResult;
        world.begin(0, source, 0, 1, 2);
        var rounds: usize = 0;
        while (!world.ready(0)) : (rounds += 1) {
            try std.testing.expect(rounds < 64);
            const result = world.advance();
            for (result.requests) |at| try std.testing.expect(world.knownTopology(.{ .world = at.world, .x = at.x, .z = at.z, .minimum = at.minimum }, 1) != 1);
        }
    }
    try std.testing.expectEqual(@as(u64, 2), world.completed);
}

test "mixed topology eviction preserves exact disclosure and invalidates edits to evicted geometry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var worlds = [_]World{
        try World.init(bounded.allocator(), .{ .columns = 49, .views = 1, .radius = 3, .mixed_sections = 219 }),
        try World.init(bounded.allocator(), .{ .columns = 49, .views = 1, .radius = 3, .mixed_sections = 49 * section_views.maximum_sections }),
    };
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    var states: [4096]u16 = @splat(0);
    states[0] = game_data.registry.block_stone_default_state;
    var sources: [2]Source = undefined;
    var handles: [2]usize = undefined;
    for (&worlds, &sources, &handles) |*world, *source, *handle| {
        for (0..49) |index| for (0..8) |y| world.learnSection(.{ .world = 0, .x = @as(i32, @intCast(index % 7)) - 3, .z = @as(i32, @intCast(index / 7)) - 3, .minimum = 0 }, 8, y, .{ .dense = &states });
        var neighborhood: [27]chunks.Section = undefined;
        for (World.sourceRequirements(0, 0, 8, .{ 8, 24, 8 }, &neighborhood)) |section|
            world.learnSection(.{ .world = 0, .x = section.x, .z = section.z, .minimum = 0 }, 8, @intCast(section.y), .{ .dense = &states });
        _ = world.source(0, 0, 8, .{ 8, 24, 8 }, source) orelse return error.SourceUnavailable;
        handle.* = @as(usize, 0);
        world.begin(handle.*, source, 0, 8, 3);
        var calls: usize = 0;
        while (!world.ready(handle.*)) : (calls += 1) {
            try std.testing.expect(calls < 4096);
            const advance = world.advance();
            for (advance.requests) |column| for (0..column.count) |offset|
                world.learnSection(.{ .world = column.world, .x = column.x, .z = column.z, .minimum = column.minimum }, column.count, offset, .{ .dense = &states });
        }
        try std.testing.expect(world.mixed_used <= world.mixed.len);
    }
    try std.testing.expect(worlds[0].mixed_evictions > 0);
    try std.testing.expectEqual(@as(u64, 0), worlds[1].mixed_evictions);
    for (0..49) |index| {
        const x = @as(i32, @intCast(index % 7)) - 3;
        const z = @as(i32, @intCast(index / 7)) - 3;
        try std.testing.expectEqual(worlds[1].mask(handles[1], x, z), worlds[0].mask(handles[0], x, z));
    }
    const world = &worlds[0];
    const victim = world.mixed[world.oldest_mixed.?];
    const column = world.tiles[victim.tile.?].column.?;
    refill: for (0..49) |index| for (0..8) |y| {
        if (world.tiles[index].known & (@as(u32, 1) << @intCast(y)) != 0) continue;
        world.learnSection(world.tiles[index].column.?, 8, y, .{ .dense = &states });
        break :refill;
    };
    try std.testing.expect(world.ready(handles[0]));
    try std.testing.expect(!world.known(.{ .world = 0, .x = column.x, .z = column.z, .y = @intCast(victim.offset) }, 0, 8));
    world.changed(0, 0, .{ .minimum = .{ column.x * 16, @as(i32, @intCast(victim.offset)) * 16, column.z * 16 }, .maximum = .{ column.x * 16 + 1, @as(i32, @intCast(victim.offset)) * 16 + 1, column.z * 16 + 1 } }, false);
    try std.testing.expect(!world.ready(handles[0]));
    try std.testing.expect(!bounded.has_induced_failure);
}

test "mixed topology slots return to the pool after homogeneous edits and column replacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var world = try World.init(arena.allocator(), .{ .columns = 1, .views = 1, .radius = 0 });
    var states: [4096]u16 = @splat(0);
    states[0] = game_data.registry.block_stone_default_state;
    const column: Column = .{ .world = 0, .x = 0, .z = 0, .minimum = 0 };
    const bounds: geometry.Box = .{ .minimum = .{ 0, 0, 0 }, .maximum = .{ 16, 16, 16 } };
    for (0..world.mixed.len * 2) |_| {
        world.learnSection(column, 1, 0, .{ .dense = &states });
        try std.testing.expectEqual(@as(usize, 1), world.mixed_used);
        world.changed(0, 0, bounds, false);
        world.learnSection(column, 1, 0, .{ .uniform = 0 });
        try std.testing.expectEqual(@as(usize, 0), world.mixed_used);
        try std.testing.expectEqual(&open_section, world.section(.{ .world = 0, .x = 0, .y = 0, .z = 0 }, 0, 1).?);
        world.changed(0, 0, bounds, false);
    }
    world.learnSection(column, 1, 0, .{ .dense = &states });
    world.learnSection(.{ .world = 0, .x = 1, .z = 0, .minimum = 0 }, 1, 0, .{ .uniform = 0 });
    try std.testing.expectEqual(@as(usize, 0), world.mixed_used);
    try std.testing.expectEqual(@as(usize, 1), world.mixed_peak);
    try std.testing.expectEqual(@as(u64, 0), world.mixed_evictions);
}

pub const World = struct {
    pub const Configuration = struct { columns: usize, views: usize, radius: i32, mixed_sections: ?usize = null, summary_columns: usize = 0, properties: ?[]const u8 = null };
    pub const batch_max = 192;
    pub const Metadata = enum { source, topology };
    pub const Advance = struct { requests: []const chunks.classification.Column, progressed: bool };

    tiles: []Tile,
    mixed: []MixedSection,
    prepared_records: []u8,
    prepared_pool: records.PooledValues,
    prepared_scratch: [visibility.Section.prepared_bytes]u8 = undefined,
    free_mixed: ?usize = null,
    oldest_mixed: ?usize = null,
    newest_mixed: ?usize = null,
    mixed_used: usize = 0,
    mixed_peak: usize = 0,
    mixed_evictions: u64 = 0,
    properties: []const u8,
    lookup: std.AutoArrayHashMapUnmanaged(Column, usize) = .{},
    summaries: std.AutoArrayHashMapUnmanaged(Column, usize) = .{},
    summary_keys: []Column,
    summary_values: []Summary,
    summary_references: []usize,
    summary_previous: []u32,
    summary_next: []u32,
    summary_oldest: u32 = std.math.maxInt(u32),
    summary_newest: u32 = std.math.maxInt(u32),
    oldest: ?usize = null,
    newest: ?usize = null,
    views: []View,
    source_views: std.AutoArrayHashMapUnmanaged(chunks.Section, usize) = .{},
    query: disclosure.Query,
    outdated: bool = false,
    workspace: visibility.Workspace = undefined,
    source_components: section_visibility_source.Components = .{},
    frontier: std.DynamicBitSetUnmanaged,
    missing: [chunks.classification.column_batch_max]chunks.classification.Column = undefined,
    missing_count: usize = 0,
    active: ?usize = null,
    builds: u64 = 0,
    rebuilds: u64 = 0,
    unchanged: u64 = 0,
    /// Edits that changed a section yet left every view of it as it was.
    views_kept: u64 = 0,
    evictions: u64 = 0,
    working_evictions: u64 = 0,
    visits: u64 = 0,
    acquisitions: u64 = 0,
    section_resolutions: u64 = 0,
    topology_reuses: u64 = 0,
    topology_lookups: u64 = 0,
    restored: u64 = 0,
    /// Sections forgotten by `changed` that the caller learns again. A relearn compares
    /// what changed. One that cannot compare, its tile or record having gone in between,
    /// or that is never learned again, invalidates as an eager change would.
    awaiting: [awaiting_max]Awaiting = undefined,
    awaiting_count: usize = 0,
    started: u64 = 0,
    completed: u64 = 0,
    shared: u64 = 0,
    /// Views whose source was made again after edits and flooded as before, so kept their masks.
    restored_sources: u64 = 0,
    radius: i32,
    grid: chunk_horizon.Index,

    pub fn init(allocator: std.mem.Allocator, config: Configuration) !World {
        if (config.columns == 0 or config.views == 0 or config.radius < 0) return error.InvalidVisibilityCapacity;
        const side: usize = @intCast(config.radius * 2 + 1);
        if (config.columns < side * side) return error.VisibilityCacheTooSmall;
        const sections = try std.math.mul(usize, config.columns, section_views.maximum_sections);
        // Only source neighborhoods retain component records. Frontier metadata is six bytes per section.
        const minimum = @min(sections, 27);
        const requested = config.mixed_sections orelse @min(sections, @max(minimum, try std.math.mul(usize, config.views, 27)));
        if (requested < minimum or requested > sections or requested > no_section) return error.InvalidVisibilityCapacity;
        const tiles = try allocator.alloc(Tile, config.columns);
        const value_maximum = @sizeOf(visibility.Section) + visibility.Section.prepared_bytes;
        const headers = try std.math.mul(usize, requested, @sizeOf(visibility.Section));
        const payloads = try std.math.mul(usize, minimum, visibility.Section.prepared_bytes);
        const budget = try std.math.add(usize, headers, payloads);
        const root_bytes = try records.PooledValues.bytes(1, value_maximum);
        const roots = @max(minimum, std.math.divCeil(usize, budget, root_bytes) catch return error.InvalidVisibilityCapacity);
        const mixed_count = @min(requested, try records.PooledValues.slots(roots));
        const mixed = try allocator.alloc(MixedSection, mixed_count);
        for (mixed, 0..) |*entry, index| entry.* = .{ .next = if (index + 1 < mixed.len) index + 1 else null };
        const properties = config.properties orelse try createProperties(allocator);
        for (tiles, 0..) |*tile, index| tile.* = .{ .index = index };
        const views = try allocator.alloc(View, config.views);
        for (views) |*view| {
            view.* = .{
                .masks = try allocator.alloc(u32, side * side),
                .outgoing = try allocator.alloc(u32, side * side),
                .mask_changes = try .initEmpty(allocator, side * side),
                .topology_slots = try allocator.alloc(u32, if (config.summary_columns == 0) 0 else side * side),
                .topology_cached = try .initEmpty(allocator, if (config.summary_columns == 0) 0 else side * side),
            };
            @memset(view.topology_slots, std.math.maxInt(u32));
        }
        var world: World = .{
            .tiles = tiles,
            .prepared_records = try allocator.alignedAlloc(u8, .@"64", try records.PooledValues.bytes(roots, value_maximum)),
            .prepared_pool = try records.PooledValues.init(allocator, roots, value_maximum),
            .summary_keys = try allocator.alloc(Column, config.summary_columns),
            .summary_values = try allocator.alloc(Summary, config.summary_columns),
            .summary_references = try allocator.alloc(usize, config.summary_columns),
            .summary_previous = try allocator.alloc(u32, config.summary_columns),
            .summary_next = try allocator.alloc(u32, config.summary_columns),
            .mixed = mixed,
            .free_mixed = 0,
            .properties = properties,
            .views = views,
            .frontier = try .initEmpty(allocator, side * side),
            .query = try disclosure.Query.init(allocator, .{ side, section_views.maximum_sections, side }),
            .radius = config.radius,
            .grid = .init(@intCast(side)),
        };
        try world.lookup.ensureTotalCapacity(allocator, @intCast(config.columns));
        try world.source_views.ensureTotalCapacity(allocator, @intCast(config.views));
        @memset(world.summary_references, 0);
        world.resetSummaryQueue();
        try world.summaries.ensureTotalCapacity(allocator, @intCast(config.summary_columns));
        return world;
    }

    pub fn createProperties(allocator: std.mem.Allocator) ![]const u8 {
        const properties = try allocator.alloc(u8, game_data.registry.block_state_to_block.len);
        for (properties, 0..) |*value, state| value.* =
            (if (game_data.physics.rendering(@intCast(state)).occluder) occluder_property else open_property) |
            (if (game_data.physics.get(@intCast(state)).air) air_property else 0) |
            (if (state == game_data.registry.block_stone_default_state) stone_property else 0);
        return properties;
    }

    fn reserveSummary(self: *World, column: Column, count: usize) ?*Summary {
        if (self.summary_keys.len == 0) return null;
        const slot = self.summaries.get(column) orelse create: {
            const index = self.summary_oldest;
            if (index == std.math.maxInt(u32)) return null;
            if (index < self.summaries.count()) {
                const removed = self.summaries.swapRemove(self.summary_keys[index]);
                assert(removed);
            }
            assert(self.summary_references[index] == 0);
            self.summary_keys[index] = column;
            self.summary_values[index] = .{ .open = 0, .closed = 0, .air = 0, .stone = 0, .count = @intCast(count) };
            self.summaries.putAssumeCapacityNoClobber(column, index);
            self.removeSummary(index);
            self.appendSummary(index);
            break :create index;
        };
        return &self.summary_values[slot];
    }

    fn resetSummaryQueue(self: *World) void {
        const none = std.math.maxInt(u32);
        for (self.summary_previous, self.summary_next, 0..) |*previous, *next, index| {
            previous.* = if (index == 0) none else @intCast(index - 1);
            next.* = if (index + 1 == self.summary_keys.len) none else @intCast(index + 1);
        }
        self.summary_oldest = if (self.summary_keys.len == 0) none else 0;
        self.summary_newest = if (self.summary_keys.len == 0) none else @intCast(self.summary_keys.len - 1);
    }

    fn removeSummary(self: *World, slot: usize) void {
        const none = std.math.maxInt(u32);
        assert(self.summary_references[slot] == 0);
        const previous = self.summary_previous[slot];
        const next = self.summary_next[slot];
        if (previous == none) self.summary_oldest = next else self.summary_next[previous] = next;
        if (next == none) self.summary_newest = previous else self.summary_previous[next] = previous;
        self.summary_previous[slot] = none;
        self.summary_next[slot] = none;
    }

    fn appendSummary(self: *World, slot: usize) void {
        const none = std.math.maxInt(u32);
        assert(self.summary_references[slot] == 0 and self.summary_previous[slot] == none and self.summary_next[slot] == none);
        if (self.summary_newest == none) self.summary_oldest = @intCast(slot) else self.summary_next[self.summary_newest] = @intCast(slot);
        self.summary_previous[slot] = self.summary_newest;
        self.summary_newest = @intCast(slot);
    }

    fn remember(self: *World, tile: *const Tile) void {
        const known_bits = tile.known & (tile.open | tile.closed);
        if (tile.classified == 0) return;
        const column = tile.column.?;
        const target = self.reserveSummary(column, tile.count) orelse return;
        const classified = target.classified;
        target.* = .{
            .classified = classified | tile.classified,
            .topology = tile.topology,
            .topology_known = tile.topology_known,
            .open = tile.open & known_bits,
            .closed = tile.closed & known_bits,
            .air = tile.air & known_bits,
            .stone = tile.stone & known_bits,
            .loose = tile.loose & known_bits,
            .count = @intCast(tile.count),
        };
    }

    fn summary(self: *const World, column: Column, count: usize) ?*const Summary {
        const slot = self.summaries.get(column) orelse return null;
        const value = &self.summary_values[slot];
        assert(value.count == count and value.open & value.closed == 0);
        return value;
    }

    fn touchMixed(self: *World, index: usize) void {
        const entry = &self.mixed[index];
        assert(entry.tile != null);
        if (self.newest_mixed == index) return;
        if (entry.previous) |previous| self.mixed[previous].next = entry.next else self.oldest_mixed = entry.next;
        if (entry.next) |next| self.mixed[next].previous = entry.previous;
        entry.previous = self.newest_mixed;
        entry.next = null;
        if (self.newest_mixed) |newest| self.mixed[newest].next = index;
        self.newest_mixed = index;
        if (self.oldest_mixed == null) self.oldest_mixed = index;
    }

    fn releaseMixed(self: *World, index: usize) void {
        const entry = &self.mixed[index];
        const tile = &self.tiles[entry.tile.?];
        assert(tile.sections[entry.offset] == index and self.mixed_used > 0);
        const bit = @as(u32, 1) << @intCast(entry.offset);
        tile.sections[entry.offset] = no_section;
        tile.known &= ~bit;
        tile.initialized &= ~bit;
        if (entry.previous) |previous| self.mixed[previous].next = entry.next else self.oldest_mixed = entry.next;
        if (entry.next) |next| self.mixed[next].previous = entry.previous else self.newest_mixed = entry.previous;
        entry.tile = null;
        self.prepared_pool.release(index);
        entry.previous = null;
        entry.next = self.free_mixed;
        self.free_mixed = index;
        self.mixed_used -= 1;
    }

    fn acquireMixed(self: *World, tile: *Tile, offset: usize) usize {
        if (tile.sections[offset] != no_section) {
            const index = tile.sections[offset];
            self.touchMixed(index);
            return index;
        }
        if (self.free_mixed == null) {
            self.releaseMixed(self.oldest_mixed.?);
            self.mixed_evictions += 1;
        }
        const index = self.free_mixed.?;
        const entry = &self.mixed[index];
        assert(entry.tile == null and entry.previous == null);
        self.free_mixed = entry.next;
        entry.tile = tile.index;
        entry.offset = offset;
        entry.previous = self.newest_mixed;
        entry.next = null;
        if (self.newest_mixed) |newest| self.mixed[newest].next = index else self.oldest_mixed = index;
        self.newest_mixed = index;
        tile.sections[offset] = @intCast(index);
        self.mixed_used += 1;
        self.mixed_peak = @max(self.mixed_peak, self.mixed_used);
        assert(self.mixed_used <= self.mixed.len);
        return index;
    }

    fn storeMetadata(self: *World, index: usize, input: *const visibility.Section) *const visibility.Section {
        const length = @sizeOf(visibility.Section) + input.component_data.len;
        while (!self.prepared_pool.reserve(index, length)) {
            const victim = self.oldest_mixed.?;
            assert(victim != index);
            self.releaseMixed(victim);
            self.mixed_evictions += 1;
        }
        self.prepared_pool.shrink(index, length);
        const bytes = self.prepared_pool.buffer(self.prepared_records, 0, index);
        assert(bytes.len >= length);
        const target: *visibility.Section = @alignCast(std.mem.bytesAsValue(visibility.Section, bytes[0..@sizeOf(visibility.Section)]));
        target.* = input.*;
        target.retainPrepared(bytes[@sizeOf(visibility.Section)..length]);
        self.mixed[index].data = target;
        return self.mixed[index].data;
    }

    fn sectionPointer(self: *const World, tile: *const Tile, offset: usize) *const visibility.Section {
        const bit = @as(u32, 1) << @intCast(offset);
        assert(tile.initialized & bit != 0);
        if (tile.open & bit != 0) return &open_section;
        if (tile.closed & bit != 0) return &closed_section;
        const index = tile.sections[offset];
        assert(index != no_section and self.mixed[index].tile == tile.index and self.mixed[index].offset == offset);
        return self.mixed[index].data;
    }

    fn sectionData(self: *World, tile: *const Tile, offset: usize) *const visibility.Section {
        const result = self.sectionPointer(tile, offset);
        if (tile.sections[offset] != no_section) self.touchMixed(tile.sections[offset]);
        return result;
    }

    fn touch(self: *World, slot: usize) void {
        if (self.newest == slot) return;
        const tile = &self.tiles[slot];
        if (tile.previous) |previous| self.tiles[previous].next = tile.next else self.oldest = tile.next;
        if (tile.next) |next| self.tiles[next].previous = tile.previous;
        tile.previous = self.newest;
        tile.next = null;
        if (self.newest) |newest| self.tiles[newest].next = slot;
        self.newest = slot;
        if (self.oldest == null) self.oldest = slot;
    }

    fn protected(self: *const World, column: Column) bool {
        const index = self.active orelse return false;
        const key = self.views[index].key.?;
        return column.world == key.section.world and column.minimum == key.minimum and chunk_horizon.contains(key.radius, .{ .x = key.section.x, .z = key.section.z }, .{ .x = column.x, .z = column.z });
    }

    fn acquire(self: *World, column: Column, count: usize) ?*Tile {
        self.acquisitions += 1;
        assert(count > 0 and count <= section_views.maximum_sections);
        const slot = self.lookup.get(column) orelse new: {
            if (self.lookup.count() == self.tiles.len) {
                var skipped: usize = 0;
                while (self.protected(self.tiles[self.oldest.?].column.?)) : (skipped += 1) {
                    if (skipped == self.tiles.len - 1) return null;
                    self.touch(self.oldest.?);
                }
            }
            const slot = if (self.lookup.count() < self.tiles.len) self.lookup.count() else self.oldest.?;
            if (self.tiles[slot].column) |previous| {
                assert(!self.protected(previous));
                self.remember(&self.tiles[slot]);
                self.evictions += 1;
                if (self.active) |active| {
                    const key = self.views[active].key.?;
                    self.working_evictions += @intFromBool(previous.world == key.section.world and previous.minimum == key.minimum and
                        @abs(@as(i64, previous.x) - key.section.x) <= key.radius and @abs(@as(i64, previous.z) - key.section.z) <= key.radius);
                }
                const removed = self.lookup.swapRemove(previous);
                assert(removed);
                for (self.tiles[slot].sections) |index| if (index != no_section) self.releaseMixed(index);
            } else {
                self.tiles[slot].previous = self.newest;
                if (self.newest) |newest| self.tiles[newest].next = slot;
                self.newest = slot;
                if (self.oldest == null) self.oldest = slot;
            }
            self.lookup.putAssumeCapacityNoClobber(column, slot);
            self.tiles[slot].column = column;
            self.tiles[slot].count = count;
            self.tiles[slot].known = 0;
            self.tiles[slot].classified = 0;
            self.tiles[slot].initialized = 0;
            self.tiles[slot].topology_known = 0;
            self.tiles[slot].air = 0;
            self.tiles[slot].stone = 0;
            self.tiles[slot].open = 0;
            self.tiles[slot].closed = 0;
            self.tiles[slot].loose = 0;
            if (self.summary(column, count)) |value| {
                const tile = &self.tiles[slot];
                tile.classified = value.classified;
                tile.topology_known = value.topology_known;
                tile.topology = value.topology;
                tile.known = value.open | value.closed;
                tile.initialized = tile.known;
                tile.open = value.open;
                tile.closed = value.closed;
                tile.air = value.air;
                tile.stone = value.stone;
                tile.loose = value.loose;
            }
            break :new slot;
        };
        assert(self.tiles[slot].count == count);
        self.touch(slot);
        return &self.tiles[slot];
    }

    /// Whether a tile holds the column, without making one.
    pub fn holds(self: *const World, column: Column) bool {
        return self.lookup.contains(column);
    }

    pub fn learnSection(self: *World, column: Column, count: usize, offset: usize, view: section_views.Section.View) void {
        assert(offset < count and view != .unavailable);
        const tile = self.acquire(column, count) orelse return;
        const bit = @as(u32, 1) << @as(u5, @intCast(offset));
        if (tile.known & bit != 0) return;
        self.learnView(tile, offset, view);
    }

    fn learnView(self: *World, tile: *Tile, offset: usize, view: section_views.Section.View) void {
        const column = tile.column.?;
        assert(offset < tile.count and view != .unavailable);
        assert(tile.known & (@as(u32, 1) << @as(u5, @intCast(offset))) == 0);
        if (view == .encoded) {
            const classified = view.encoded.classify(self.properties, occluder_property) catch unreachable;
            const properties = classified.common;
            self.learnClassified(tile, column, offset, &classified.selected, properties & stone_property != 0, properties & air_property != 0);
            if (std.debug.runtime_safety and self.leftover(view.encoded, properties)) tile.loose |= @as(u32, 1) << @intCast(offset);
            return;
        }
        var solid: [64]u64 = @splat(0);
        var stone = true;
        var air = true;
        if (view == .uniform) {
            const properties = self.properties[view.uniform];
            if (properties & occluder_property != 0) solid = @splat(std.math.maxInt(u64));
            stone = properties & stone_property != 0;
            air = properties & air_property != 0;
        } else for (0..256) |row| {
            const states = view.row(@intCast(row));
            const lanes: @Vector(16, u16) = states;
            var bits: u16 = 0;
            if (@reduce(.And, lanes == @as(@Vector(16, u16), @splat(states[0])))) {
                const state = states[0];
                const properties = self.properties[state];
                if (properties & occluder_property != 0) bits = 0xffff;
                stone = stone and properties & stone_property != 0;
                air = air and properties & air_property != 0;
            } else for (0..16) |index| {
                const state = states[index];
                const properties = self.properties[state];
                if (properties & occluder_property != 0) bits |= @as(u16, 1) << @intCast(index);
                stone = stone and properties & stone_property != 0;
                air = air and properties & air_property != 0;
            }
            solid[row / 4] |= @as(u64, bits) << @intCast(row % 4 * 16);
        }
        self.learnClassified(tile, column, offset, &solid, stone, air);
    }

    /// Whether the cells are all air or all stone where the palette does not say so: an edit leaves
    /// in it what no cell is of any more.
    fn leftover(self: *const World, encoded: chunks.encoding.Packed, common: u8) bool {
        var exact = (air_property | stone_property) & ~common;
        for (0..4096) |index| {
            if (exact == 0) return false;
            exact &= self.properties[encoded.get(@intCast(index))];
        }
        return exact != 0;
    }

    pub fn learnColumnTopology(self: *World, columns: []const chunks.classification.Column, summaries: []const chunks.classification.ColumnSummary) !bool {
        assert(columns.len == summaries.len and columns.len <= chunks.classification.column_batch_max);
        var learned = false;
        for (columns, summaries) |column, *summary_| {
            const key: Column = .{ .world = column.world, .x = column.x, .z = column.z, .minimum = column.minimum };
            defer if (self.active) |owner| {
                const query_key = self.views[owner].key.?;
                if (column.world == query_key.section.world and column.minimum == query_key.minimum and column.count == query_key.count and
                    chunk_horizon.contains(query_key.radius, .{ .x = query_key.section.x, .z = query_key.section.z }, .{ .x = column.x, .z = column.z }))
                {
                    _ = self.cachedTopology(owner, key, column.count);
                }
            };
            const tile: ?*Tile = if (self.lookup.get(key)) |slot| &self.tiles[slot] else if (self.summary_values.len == 0) self.acquire(key, column.count) else null;
            if (tile) |value| {
                const topology_before = value.topology_known;
                const known_before = value.known;
                var selected = summary_.known & ~value.topology_known;
                while (selected != 0) : (selected &= selected - 1) {
                    const offset = @ctz(selected);
                    const common = summary_.common[offset];
                    const bit = @as(u32, 1) << @intCast(offset);
                    if (common & (open_property | occluder_property) != 0) {
                        self.applySummary(value, offset, common);
                    } else if (summary_.prefixed & bit != 0) {
                        value.topology.set(offset, try visibility.Section.prefixTopology(summary_.prefixes[offset][0..summary_.prefix_bytes]));
                        value.topology_known |= bit;
                        value.classified |= bit;
                        self.restored += 1;
                    }
                }
                self.remember(value);
                // What it knew before is not learned again: the flood waiting on a column known in
                // part asks for it again only once something new is known.
                learned = learned or value.topology_known != topology_before or value.known != known_before;
                continue;
            }
            const target = self.reserveSummary(key, column.count) orelse unreachable;
            var selected = summary_.known & ~target.topology_known;
            while (selected != 0) : (selected &= selected - 1) {
                const offset = @ctz(selected);
                const common = summary_.common[offset];
                const bit = @as(u32, 1) << @intCast(offset);
                if (common & (open_property | occluder_property) != 0) {
                    const open = common & open_property != 0;
                    target.topology.set(offset, if (open) .open else .closed);
                    target.open |= bit * @intFromBool(open);
                    target.closed |= bit * @intFromBool(!open);
                    target.air |= bit * @intFromBool(common & air_property != 0);
                    target.stone |= bit * @intFromBool(common & stone_property != 0);
                    target.loose |= bit;
                } else if (summary_.prefixed & bit != 0) {
                    target.topology.set(offset, try visibility.Section.prefixTopology(summary_.prefixes[offset][0..summary_.prefix_bytes]));
                    self.restored += 1;
                } else continue;
                target.topology_known |= bit;
                target.classified |= bit;
                learned = true;
            }
            assert(target.open & target.closed == 0);
        }
        return learned;
    }

    pub fn learnPreparedColumn(self: *World, column: Column, count: usize, bytes: []const u8) !bool {
        assert(count > 0 and count <= section_views.maximum_sections);
        if (bytes.len != column_metadata_bytes) return error.Corrupt;
        const all = @as(u32, std.math.maxInt(u32)) >> @intCast(32 - count);
        const known_bits = std.mem.readInt(u32, bytes[0..4], .little);
        const open = std.mem.readInt(u32, bytes[4..8], .little);
        const closed = std.mem.readInt(u32, bytes[8..12], .little);
        const air = std.mem.readInt(u32, bytes[12..16], .little);
        const stone = std.mem.readInt(u32, bytes[16..20], .little);
        if (known_bits & ~all != 0 or (open | closed) & ~known_bits != 0 or open & closed != 0 or air & ~open != 0 or stone & ~closed != 0) return error.Corrupt;
        var value: Summary = .{ .count = @intCast(count), .classified = known_bits, .topology_known = known_bits, .open = open, .closed = closed, .air = air, .stone = stone, .loose = open | closed };
        for (&value.topology.paths, 0..) |*pair, index| {
            pair.* = std.mem.readInt(u32, bytes[20 + index * 4 ..][0..4], .little);
            if (pair.* & ~known_bits != 0 or pair.* & closed != 0 or open & ~pair.* != 0) return error.Corrupt;
        }
        if (known_bits != all) return false;
        defer if (self.active) |owner| {
            const key = self.views[owner].key.?;
            if (column.world == key.section.world and column.minimum == key.minimum and count == key.count and
                chunk_horizon.contains(key.radius, .{ .x = key.section.x, .z = key.section.z }, .{ .x = column.x, .z = column.z }))
            {
                _ = self.cachedTopology(owner, column, count);
            }
        };
        if (self.lookup.get(column)) |slot| {
            const tile = &self.tiles[slot];
            assert(tile.count == count);
            for (tile.topology.paths, value.topology.paths) |before, after| assert((before ^ after) & tile.topology_known == 0);
            const uniform = open | closed;
            var pending = uniform;
            while (pending != 0) : (pending &= pending - 1) {
                const index = tile.sections[@ctz(pending)];
                if (index != no_section) self.releaseMixed(index);
            }
            // A section held whole that the column now has mixed, as after an edit forgot it,
            // keeps no blocks of its own to compare against: it is learned again from its blocks.
            const unshaped = (tile.open | tile.closed) & ~uniform;
            tile.known &= ~unshaped;
            tile.initialized &= ~unshaped;
            self.restored += @popCount(all & ~tile.topology_known);
            tile.topology = value.topology;
            tile.topology_known = all;
            tile.classified = all;
            tile.known |= uniform;
            tile.initialized |= uniform;
            tile.open = open;
            tile.closed = closed;
            var mixed = tile.initialized & ~uniform;
            while (mixed != 0) : (mixed &= mixed - 1) assert(tile.sections[@ctz(mixed)] != no_section);
            tile.air = air;
            tile.stone = stone;
            tile.loose = uniform;
            self.remember(tile);
            return true;
        }
        const target = self.reserveSummary(column, count) orelse return false;
        for (target.topology.paths, value.topology.paths) |before, after| assert((before ^ after) & target.topology_known == 0);
        self.restored += @popCount(all & ~target.topology_known);
        target.* = value;
        return true;
    }

    pub fn knownTopology(self: *const World, column: Column, count: usize) u32 {
        const topology = self.findTopology(column, count) orelse return 0;
        return topology.known;
    }

    pub fn learnClassifications(self: *World, reads: []const chunks.Chunks.ClassificationRequest, minimum: i32, count: usize, kind: Metadata) !bool {
        assert(reads.len <= batch_max and count > 0 and count <= section_views.maximum_sections);
        var previous: ?Column = null;
        var retained: ?*Tile = null;
        var learned = false;
        for (reads) |read| {
            if (read.result.* == .unavailable) continue;
            const position = read.section;
            const column: Column = .{ .world = position.world, .x = position.x, .z = position.z, .minimum = minimum };
            if (previous == null or !std.meta.eql(previous.?, column)) {
                retained = self.acquire(column, count);
                previous = column;
            }
            const tile = retained orelse continue;
            const offset: usize = @intCast(position.y - minimum);
            assert(offset < count);
            learned = true;
            if (tile.known & (@as(u32, 1) << @intCast(offset)) != 0) continue;
            if (read.result.* == .summary) {
                const summary_ = &read.result.summary;
                if (kind == .topology and summary_.prefix_len != 0 and summary_.common & (occluder_property | open_property) == 0) {
                    tile.topology.set(offset, try visibility.Section.prefixTopology(summary_.prefix[0..summary_.prefix_len]));
                    tile.topology_known |= @as(u32, 1) << @intCast(offset);
                    tile.classified |= @as(u32, 1) << @intCast(offset);
                    self.restored += 1;
                } else self.applySummary(tile, offset, summary_.common);
                continue;
            }
            const prepared = if (read.prepared) |data| if (data.length != 0) data.bytes[0..data.length] else null else null;
            try self.applyClassification(tile, offset, &read.result.known, prepared, kind);
        }
        return learned;
    }

    fn applySummary(self: *World, tile: *Tile, offset: usize, common: u8) void {
        const bit = @as(u32, 1) << @intCast(offset);
        if (tile.classified & bit != 0) return;
        if (common & (open_property | occluder_property) != 0) {
            const solid: [64]u64 = @splat(if (common & occluder_property != 0) std.math.maxInt(u64) else 0);
            self.learnClassified(tile, tile.column.?, offset, &solid, common & stone_property != 0, common & air_property != 0);
            tile.loose |= bit;
        } else tile.classified |= bit;
    }

    fn applyClassification(self: *World, tile: *Tile, offset: usize, classification: *const chunks.encoding.Classification.Known, prepared: ?[]const u8, kind: Metadata) !void {
        const properties = classification.common;
        assert(classification.property == occluder_property);
        assert(offset < tile.count and properties & (occluder_property | open_property) != (occluder_property | open_property));
        assert(properties & air_property == 0 or properties & open_property != 0);
        assert(properties & stone_property == 0 or properties & occluder_property != 0);
        if (kind == .topology) {
            if (prepared) |bytes| {
                const topology: disclosure.Topology = try visibility.Section.preparedTopology(bytes);
                tile.topology.set(offset, topology);
                tile.topology_known |= @as(u32, 1) << @intCast(offset);
                tile.classified |= @as(u32, 1) << @intCast(offset);
                self.restored += 1;
                return;
            }
        }
        try self.learnMetadata(tile, tile.column.?, offset, &classification.selected, properties & stone_property != 0, properties & air_property != 0, prepared);
        tile.loose |= @as(u32, 1) << @intCast(offset);
    }

    fn learnClassified(self: *World, tile: *Tile, column: Column, offset: usize, solid: *const [64]u64, stone: bool, air: bool) void {
        self.learnMetadata(tile, column, offset, solid, stone, air, null) catch unreachable;
    }

    fn learnMetadata(self: *World, tile: *Tile, column: Column, offset: usize, solid: *const [64]u64, stone: bool, air: bool, prepared: ?[]const u8) !void {
        const bit = @as(u32, 1) << @as(u5, @intCast(offset));
        assert(tile.known & bit == 0);
        const initialized = tile.initialized & bit != 0;
        // Relearned after a change, yet with nothing left to compare against.
        const uncompared = self.arrived(column, offset) and !initialized;
        if (uncompared) {
            self.invalidateAround(column.world, sectionBox(column, offset));
        }
        const previous = if (initialized) self.sectionData(tile, offset) else null;
        const occupancy_changed = if (previous) |data| !std.mem.eql(u64, &data.solid, solid) else false;
        // Views also read whether a section is all air or all stone.
        const flags_changed = initialized and ((tile.air & bit != 0) != air or (tile.stone & bit != 0) != stone);
        const bits: @Vector(64, u64) = solid.*;
        const open = @reduce(.Or, bits) == 0;
        const closed = @reduce(.And, bits) == std.math.maxInt(u64);
        const shape_changed = initialized and ((tile.open & bit != 0) != open or (tile.closed & bit != 0) != closed);
        const before = tile.topology.get(offset);
        const data: *const visibility.Section = if (open) &open_section else if (closed) &closed_section else mixed: {
            if (initialized and !occupancy_changed) {
                self.touchMixed(tile.sections[offset]);
                break :mixed previous.?;
            }
            var decoded: visibility.Section = .{};
            if (prepared) |bytes| {
                try decoded.readPrepared(solid, bytes);
                self.restored += 1;
            } else decoded.build(solid, &self.workspace, &self.prepared_scratch);
            const index = self.acquireMixed(tile, offset);
            break :mixed self.storeMetadata(index, &decoded);
        };
        if (occupancy_changed or flags_changed) {
            const box = sectionBox(column, offset);
            // Views flood over each section's topology alone: blocks that move within a section
            // and leave its paths as they were change no view. Where it turned all air, all stone
            // or neither with the same paths, its views flood the same, so they are looked at again
            // and keep their masks. Sources near it read its cells, so they are made again.
            if (before.paths != data.topology.paths) {
                self.invalidateViews(column.world, box, false);
            } else if (flags_changed or shape_changed) {
                self.invalidateViews(column.world, box, true);
            } else self.views_kept += 1;
            self.refreshSources(column.world, box);
        }
        if (!initialized or occupancy_changed) {
            self.builds += 1;
            self.rebuilds += @intFromBool(initialized);
        } else self.unchanged += 1;
        if ((open or closed) and tile.sections[offset] != no_section) self.releaseMixed(tile.sections[offset]);
        tile.topology.set(offset, data.topology);
        tile.topology_known |= bit;
        tile.known |= bit;
        tile.classified |= bit;
        tile.initialized |= bit;
        tile.air = (tile.air & ~bit) | (bit * @intFromBool(air));
        tile.stone = (tile.stone & ~bit) | (bit * @intFromBool(stone));
        tile.open = (tile.open & ~bit) | (bit * @intFromBool(open));
        tile.closed = (tile.closed & ~bit) | (bit * @intFromBool(closed));
        tile.loose &= ~bit;
        assert(tile.open & tile.closed == 0);
    }

    pub fn learn(self: *World, column: Column, sections: []const section_views.Section) void {
        var retained: ?*Tile = null;
        for (sections, 0..) |data, offset| {
            if (data.view == .unavailable) continue;
            if (retained == null) retained = self.acquire(column, sections.len) orelse return;
            const tile = retained.?;
            if (tile.known & (@as(u32, 1) << @intCast(offset)) != 0) continue;
            self.learnView(tile, offset, data.view);
        }
    }

    pub fn learnConstants(self: *World, column: Column, sections: []const section_views.Section) void {
        assert(sections.len <= section_views.maximum_sections);
        var constants: u32 = 0;
        for (sections, 0..) |section_, offset| if (section_.view == .uniform) {
            constants |= @as(u32, 1) << @intCast(offset);
        };
        if (constants == 0) return;
        const retained = if (self.lookup.get(column)) |slot| &self.tiles[slot] else if (self.summary_values.len == 0) self.acquire(column, sections.len) else null;
        if (retained) |tile| {
            assert(tile.count == sections.len);
            constants &= ~tile.known;
            while (constants != 0) : (constants &= constants - 1) {
                const offset = @ctz(constants);
                self.learnView(tile, offset, sections[offset].view);
            }
            return;
        }
        const target = self.reserveSummary(column, sections.len) orelse return;
        constants &= ~(target.open | target.closed);
        while (constants != 0) : (constants &= constants - 1) {
            const offset = @ctz(constants);
            const bit = @as(u32, 1) << @intCast(offset);
            const state = sections[offset].view.uniform;
            assert(state < self.properties.len);
            const properties = self.properties[state];
            const closed = properties & occluder_property != 0;
            target.classified |= bit;
            target.topology.set(offset, if (closed) .closed else .open);
            target.topology_known |= bit;
            target.open = (target.open & ~bit) | (bit * @intFromBool(!closed));
            target.loose &= ~bit;
            target.closed = (target.closed & ~bit) | (bit * @intFromBool(closed));
            target.air = (target.air & ~bit) | (bit * @intFromBool(properties & air_property != 0));
            target.stone = (target.stone & ~bit) | (bit * @intFromBool(properties & stone_property != 0));
        }
    }

    fn section(self: *World, key: chunks.Section, minimum: i32, count: usize) ?*const visibility.Section {
        const offset = @as(i64, key.y) - minimum;
        if (offset < 0 or offset >= count) return null;
        const column: Column = .{ .world = key.world, .x = key.x, .z = key.z, .minimum = minimum };
        const slot = self.lookup.get(column) orelse {
            const value = self.summary(column, count) orelse return null;
            return value.section(@intCast(offset));
        };
        const tile = &self.tiles[slot];
        const bit = @as(u32, 1) << @as(u5, @intCast(offset));
        if (tile.known & bit == 0) return null;
        self.touch(slot);
        return self.sectionData(tile, @intCast(offset));
    }

    pub fn sourceRequirements(world: u32, minimum: i32, count: usize, point: [3]i32, output: *[27]chunks.Section) []const chunks.Section {
        const y = @divFloor(point[1], 16);
        if (y < minimum or y >= minimum + @as(i32, @intCast(count))) return &.{};
        var length: usize = 0;
        for (0..27) |index| {
            const at: chunks.Section = .{ .world = world, .x = @divFloor(point[0], 16) + @as(i32, @intCast(index % 3)) - 1, .y = y + @as(i32, @intCast(index / 3 % 3)) - 1, .z = @divFloor(point[2], 16) + @as(i32, @intCast(index / 9)) - 1 };
            if (at.y < minimum or at.y >= minimum + @as(i32, @intCast(count))) continue;
            output[length] = at;
            length += 1;
        }
        return output[0..length];
    }

    pub fn known(self: *World, key: chunks.Section, minimum: i32, count: usize) bool {
        return self.section(key, minimum, count) != null;
    }

    /// Like `source`, with flood rays limited to start near the head. Finer precision
    /// hides more, but its view is reused only while the head stays in its cell.
    pub fn narrowSource(self: *World, world: u32, minimum: i32, count: usize, point: [3]i32, precision: Source.Precision, output: *Source) ?*const Source {
        const result = self.source(world, minimum, count, point, output) orelse return null;
        output.limitEye(precision);
        return result;
    }

    pub fn source(self: *World, world: u32, minimum: i32, count: usize, point: [3]i32, output: *Source) ?*const Source {
        const key: chunks.Section = .{ .world = world, .x = @divFloor(point[0], 16), .y = @divFloor(point[1], 16), .z = @divFloor(point[2], 16) };
        output.* = .{ .section = key, .component = 0, .point = point, .camera_bounds = .{
            .minimum = .{ key.x * 16 - camera_margin, key.y * 16 - camera_margin, key.z * 16 - camera_margin },
            .maximum = .{ key.x * 16 + 16 + camera_margin, key.y * 16 + 16 + camera_margin, key.z * 16 + 16 + camera_margin },
        } };
        const result = output;
        if (key.y < minimum or key.y >= minimum + @as(i32, @intCast(count))) {
            result.membership = @splat(std.math.maxInt(u64));
            return result;
        }
        const center = self.section(key, minimum, count) orelse {
            return null;
        };
        const source_voxel: u12 = @intCast(@mod(point[1], 16) * 256 + @mod(point[2], 16) * 16 + @mod(point[0], 16));
        const source_component = center.component(source_voxel, &self.workspace) orelse return result;
        if (source_component.faces == 0) {
            result.component = source_component.seed;
            result.cells = 1 << 13;
            if (center.components == 1) {
                for (&result.membership, center.solid) |*bits, solid| bits.* = ~solid;
            } else result.membership = self.workspace.component_bits;
            result.camera_bounds = visibility.Bounds.fromBits(&result.membership);
            const section_origin: [3]i32 = .{ key.x * 16, key.y * 16, key.z * 16 };
            for (0..3) |axis| {
                result.camera_bounds.minimum[axis] += section_origin[axis];
                result.camera_bounds.maximum[axis] += section_origin[axis];
            }
            return result;
        }
        const air: visibility.Section = .{};
        var materials: [27]*const visibility.Section = undefined;
        var all_air = true;
        for (&materials, 0..) |*data, index| {
            const at: chunks.Section = .{ .world = world, .x = key.x + @as(i32, @intCast(index % 3)) - 1, .y = key.y + @as(i32, @intCast(index / 3 % 3)) - 1, .z = key.z + @as(i32, @intCast(index / 9)) - 1 };
            data.* = if (at.y < minimum or at.y >= minimum + @as(i32, @intCast(count))) &air else self.section(at, minimum, count) orelse {
                return null;
            };
            all_air = all_air and data.*.kind == .air;
        }
        if (all_air) {
            result.cells = (1 << 27) - 1;
            result.open_cells = (1 << 27) - 1;
            result.camera_bounds = .{ .minimum = .{ key.x * 16 - 16, key.y * 16 - 16, key.z * 16 - 16 }, .maximum = .{ key.x * 16 + 32, key.y * 16 + 32, key.z * 16 + 32 } };
            result.starts = @splat(63);
            result.membership = @splat(std.math.maxInt(u64));
            return result;
        }
        self.source_components.solve(&materials, source_voxel, camera_margin, &self.workspace);
        result.cells = self.source_components.cells;
        result.starts = self.source_components.faces;
        result.membership = self.source_components.reached[13];
        result.camera_bounds = .{ .minimum = point, .maximum = .{ point[0] + 1, point[1] + 1, point[2] + 1 } };
        var captured = self.source_components.cells;
        while (captured != 0) : (captured &= captured - 1) {
            const cell = @ctz(captured);
            const open = materials[cell].kind == .air;
            const bounds = if (open) visibility.Bounds{ .minimum = @splat(0), .maximum = @splat(16) } else visibility.Bounds.fromBits(&self.source_components.reached[cell]);
            const origin = [_]i32{ (key.x + @as(i32, @intCast(cell % 3)) - 1) * 16, (key.y + @as(i32, @intCast(cell / 3 % 3)) - 1) * 16, (key.z + @as(i32, @intCast(cell / 9)) - 1) * 16 };
            for (0..3) |axis| {
                result.camera_bounds.minimum[axis] = @min(result.camera_bounds.minimum[axis], origin[axis] + bounds.minimum[axis]);
                result.camera_bounds.maximum[axis] = @max(result.camera_bounds.maximum[axis], origin[axis] + bounds.maximum[axis]);
            }
        }
        for (result.membership, 0..) |bits, word| if (bits != 0) {
            result.component = @intCast(word * 64 + @ctz(bits));
            break;
        };
        return result;
    }

    pub fn begin(self: *World, index: usize, origin: *const Source, minimum: i32, count: usize, radius: i32) void {
        assert(self.active == null and index < self.views.len);
        assert(count > 0 and count <= section_views.maximum_sections and radius >= 0 and radius <= self.radius);
        self.forgetSource(index);
        const view = &self.views[index];
        view.key = .{ .section = origin.section, .component = origin.component, .minimum = minimum, .count = count, .radius = radius };
        if (origin != &view.origin) view.origin = origin.*;
        view.source_dirty = false;
        self.active = index;
        self.started += 1;
        self.startFull(index);
    }

    fn startFull(self: *World, index: usize) void {
        assert(self.active == index);
        const view = &self.views[index];
        self.query.capture_frontier = view.capture_frontier;
        const key = view.key.?;
        view.ready = false;
        view.masks_valid = false;
        self.outdated = false;
        const side: usize = @intCast(key.radius * 2 + 1);
        if (view.origin.cells == 1 << 13 and view.origin.starts[13] == 0 and key.section.y >= key.minimum and key.section.y < key.minimum + @as(i32, @intCast(key.count))) {
            @memset(self.query.masks, 0);
            if (view.capture_frontier) @memset(self.query.outgoing, 0);
            self.query.masks[@as(usize, @intCast(key.radius)) * side + @as(usize, @intCast(key.radius))] = @as(u32, 1) << @intCast(key.section.y - key.minimum);
            self.recordMasks(index, self.query.masks[0..view.masks.len]);
            if (view.capture_frontier) self.recordOutgoing(index, self.query.outgoing[0..view.outgoing.len]);
            self.finish();
            return;
        }
        self.frontier.setRangeValue(.{ .start = 0, .end = self.frontier.bit_length }, false);
        self.query.begin(.{ .minimum = .{ key.section.x - key.radius, key.minimum, key.section.z - key.radius }, .size = .{ side, key.count, side } }, .{ key.section.x, key.section.y, key.section.z }, key.radius, view.origin.cells, &view.origin.starts, view.origin.eye);
        var cached = view.topology_cached.iterator(.{});
        while (cached.next()) |at| {
            const slot = view.topology_slots[at];
            assert(slot < self.summary_values.len and self.summary_references[slot] != 0);
            const column = self.summary_keys[slot];
            const value = &self.summary_values[slot];
            const x = @as(i64, column.x) - self.query.grid.minimum[0];
            const z = @as(i64, column.z) - self.query.grid.minimum[2];
            if (column.world != key.section.world or column.minimum != key.minimum or value.count != key.count or x < 0 or z < 0 or x >= side or z >= side) {
                self.releaseTopology(index, at);
                continue;
            }
            // Retained slots keep their keys until this view releases them.
            const target = @as(usize, @intCast(z)) * side + @as(usize, @intCast(x));
            self.query.supplyBorrowed(target, &value.topology, value.topology_known);
            self.topology_reuses += 1;
            self.section_resolutions += @popCount(value.topology_known);
        }
        const previous = view.masks_key orelse return;
        if (previous.section.world != key.section.world or previous.minimum != key.minimum or previous.count != key.count or previous.radius != key.radius or
            (previous.section.x == key.section.x and previous.section.z == key.section.z)) return;
        const all = (@as(u32, 1) << @intCast(key.count)) - 1;
        for (self.query.known[0 .. side * side], 0..) |present, at| {
            if (present == all) continue;
            const x = at % side;
            const z = at / side;
            if ((x != 0 and self.query.known[at - 1] == all) or (x + 1 < side and self.query.known[at + 1] == all) or
                (z != 0 and self.query.known[at - side] == all) or (z + 1 < side and self.query.known[at + side] == all))
            {
                const column: chunk_horizon.Position = .{ .x = self.query.grid.minimum[0] + @as(i32, @intCast(x)), .z = self.query.grid.minimum[2] + @as(i32, @intCast(z)) };
                if (chunk_horizon.contains(key.radius, .{ .x = key.section.x, .z = key.section.z }, column)) self.frontier.set(at);
            }
        }
    }

    pub fn ready(self: *const World, index: usize) bool {
        return self.views[index].ready;
    }

    pub fn sourceInvalidated(self: *const World, index: usize) bool {
        return self.views[index].source_dirty;
    }

    /// Borrowed until this view begins another query or receives a copied snapshot.
    pub fn sourceSnapshot(self: *const World, index: usize) *const Source {
        assert(self.views[index].key != null);
        return &self.views[index].origin;
    }

    pub fn revision(self: *const World, index: usize) u64 {
        return self.views[index].revision;
    }

    pub fn copyView(self: *World, destination: usize, source_index: usize) void {
        assert(self.active != destination and destination != source_index and self.views[source_index].ready);
        self.forgetSource(destination);
        const target = &self.views[destination];
        const input = &self.views[source_index];
        assert(target.masks.len == input.masks.len and target.masks.ptr != input.masks.ptr);
        assert(!target.capture_frontier or input.capture_frontier);
        const unchanged = target.masks_key != null and std.meta.eql(target.masks_key.?, input.key.?) and std.mem.eql(u32, target.masks, input.masks) and
            (!target.capture_frontier or std.mem.eql(u32, target.outgoing, input.outgoing));
        target.source_dirty = false;
        target.origin = input.origin;
        target.key = input.key;
        self.recordMasks(destination, input.masks);
        if (target.capture_frontier) self.recordOutgoing(destination, input.outgoing);
        target.ready = true;
        target.masks_valid = true;
        target.revision += @intFromBool(!unchanged);
        self.shared += 1;
        self.rememberSource(destination);
    }

    /// A view from another head is shared only at the same precision, so a slow head never
    /// inherits the wide disclosure of a fast one and a fast head never inherits a short reuse.
    pub fn reuse(self: *World, index: usize, world: u32, point: [3]i32, minimum: i32, count: usize, radius: i32, precision: Source.Precision) bool {
        assert(self.active != index and index < self.views.len);
        const section_: chunks.Section = .{ .world = world, .x = @divFloor(point[0], 16), .y = @divFloor(point[1], 16), .z = @divFloor(point[2], 16) };
        const candidates = [_]usize{ index, self.source_views.get(section_) orelse index };
        for (candidates, 0..) |other, attempt| {
            if (attempt == 1 and other == index) break;
            const view = &self.views[other];
            if (self.views[index].capture_frontier and !view.capture_frontier) continue;
            if (other != index and view.origin.precision != precision) continue;
            const key = view.key orelse continue;
            if (!view.ready or !std.meta.eql(key.section, section_) or key.minimum != minimum or key.count != count or key.radius != radius or !view.origin.supports(world, point)) continue;
            if (other != index) self.copyView(index, other);
            assert(self.views[index].ready and self.views[index].origin.supports(world, point));
            return true;
        }
        return false;
    }

    /// Takes `origin`, made again for the view after edits near its source, when it floods
    /// as the view's own did: from the same section, cells, starts and eye over the topology
    /// the masks were decided on. The masks stand, as the flood would decide them again, and
    /// the view is ready as after that flood. False when the view must flood.
    pub fn restoreSource(self: *World, index: usize, origin: *const Source, minimum: i32, count: usize, radius: i32) bool {
        assert(self.active != index and index < self.views.len);
        const view = &self.views[index];
        if (!view.masks_valid) return false;
        const key = view.key.?;
        const before = &view.origin;
        if (!std.meta.eql(key.section, origin.section) or key.minimum != minimum or key.count != count or key.radius != radius) return false;
        if (before.precision != origin.precision or before.cells != origin.cells or !std.mem.eql(u6, &before.starts, &origin.starts) or !std.meta.eql(before.eye, origin.eye)) return false;
        assert(std.meta.eql(view.masks_key.?, key));
        view.key.?.component = origin.component;
        view.masks_key = view.key;
        if (origin != &view.origin) view.origin = origin.*;
        view.source_dirty = false;
        view.ready = true;
        // A flood that decides the masks again changes none of them.
        view.mask_changes.setRangeValue(.{ .start = 0, .end = view.mask_changes.bit_length }, false);
        view.revision += 1;
        self.restored_sources += 1;
        self.rememberSource(index);
        return true;
    }

    fn forgetSource(self: *World, index: usize) void {
        const key = self.views[index].key orelse return;
        if (self.source_views.get(key.section) == index) {
            const removed = self.source_views.swapRemove(key.section);
            assert(removed);
        }
    }

    fn rememberSource(self: *World, index: usize) void {
        const view = &self.views[index];
        assert(view.ready and !view.source_dirty);
        self.source_views.putAssumeCapacity(view.key.?.section, index);
        assert(self.source_views.count() <= self.views.len);
    }

    // Manhattan displacement bounds the padded circular horizon along both axes.
    pub fn covers(self: *const World, index: usize, world: u32, center: chunk_horizon.Position, radius: i32) bool {
        assert(index < self.views.len and radius >= 0);
        const key = self.views[index].key orelse return false;
        if (key.section.world != world) return false;
        const x = @abs(@as(i64, center.x) - key.section.x);
        const z = @abs(@as(i64, center.z) - key.section.z);
        return @as(u64, @intCast(radius)) + x + z <= @as(u64, @intCast(key.radius));
    }

    pub fn readyColumn(self: *const World, index: usize, x: i32, z: i32) bool {
        const view = &self.views[index];
        const key = view.key orelse return false;
        return view.ready and chunk_horizon.contains(key.radius, .{ .x = key.section.x, .z = key.section.z }, .{ .x = x, .z = z });
    }

    /// The column's mask from the view's finished sweep, or from the sweep under way once it has
    /// passed the column, or none.
    pub fn decidedMask(self: *const World, index: usize, x: i32, z: i32) u32 {
        if (self.readyColumn(index, x, z)) return self.mask(index, x, z);
        const at = self.passedColumn(index, x, z) orelse return 0;
        return self.query.masks[at];
    }

    /// The column's place in the sweep under way for the view, once the flood has passed it:
    /// nothing the sweep does after changes what it decided there. A sweep an edit made outdated
    /// decides nothing.
    pub fn passedColumn(self: *const World, index: usize, x: i32, z: i32) ?usize {
        if (self.active != index or self.outdated) return null;
        const key = self.views[index].key orelse return null;
        if (!chunk_horizon.contains(key.radius, .{ .x = key.section.x, .z = key.section.z }, .{ .x = x, .z = z })) return null;
        const side: usize = @intCast(2 * key.radius + 1);
        const at = @as(usize, @intCast(z - key.section.z + key.radius)) * side + @as(usize, @intCast(x - key.section.x + key.radius));
        return if (self.query.decided(at)) at else null;
    }

    pub fn mask(self: *const World, index: usize, x: i32, z: i32) u32 {
        assert(self.ready(index));
        if (!self.readyColumn(index, x, z)) return 0;
        const key = self.views[index].key.?;
        const side: usize = @intCast(2 * key.radius + 1);
        return self.views[index].masks[@as(usize, @intCast(z - key.section.z + key.radius)) * side + @as(usize, @intCast(x - key.section.x + key.radius))];
    }

    pub fn stoppingMask(self: *const World, index: usize, x: i32, z: i32) u32 {
        assert(self.views[index].capture_frontier);
        const reached = self.mask(index, x, z);
        if (reached == 0) return 0;
        const view = &self.views[index];
        const key = view.key.?;
        const side: usize = @intCast(2 * key.radius + 1);
        const at = @as(usize, @intCast(z - key.section.z + key.radius)) * side + @as(usize, @intCast(x - key.section.x + key.radius));
        return reached & ~view.outgoing[at];
    }

    const TopologyView = struct {
        topology: *const disclosure.Column,
        known: u32,
        retained: bool = false,

        fn supply(self: TopologyView, query: *disclosure.Query, index: usize) void {
            if (self.retained) query.supplyBorrowed(index, self.topology, self.known) else query.supply(index, self.topology, self.known);
        }
    };

    fn findTopology(self: *const World, column: Column, count: usize) ?TopologyView {
        if (self.lookup.get(column)) |slot| {
            const tile = &self.tiles[slot];
            assert(tile.count == count);
            return .{ .topology = &tile.topology, .known = tile.topology_known };
        }
        const slot = self.summaries.get(column) orelse return null;
        const value = &self.summary_values[slot];
        assert(value.count == count);
        return .{ .topology = &value.topology, .known = value.topology_known };
    }

    fn cachedTopology(self: *World, index: usize, column: Column, count: usize) ?TopologyView {
        const slots = self.views[index].topology_slots;
        const at = self.grid.at(.{ .x = column.x, .z = column.z });
        const all: u32 = @truncate((@as(u64, 1) << @intCast(count)) - 1);
        if (slots.len != 0 and slots[at] != std.math.maxInt(u32)) {
            const slot = slots[at];
            assert(slot < self.summary_values.len and self.summary_references[slot] != 0);
            const value = &self.summary_values[slot];
            if (std.meta.eql(self.summary_keys[slot], column) and value.count == count and value.topology_known == all) {
                self.topology_reuses += 1;
                return .{ .topology = &value.topology, .known = value.topology_known, .retained = true };
            }
            if (!std.meta.eql(self.summary_keys[slot], column)) self.releaseTopology(index, at);
        }
        self.topology_lookups += 1;
        const result = self.findTopology(column, count) orelse return null;
        if (slots.len != 0) {
            if (self.lookup.get(column)) |slot| self.remember(&self.tiles[slot]);
            if (self.summaries.get(column)) |slot| {
                if (slots[at] != slot) {
                    self.releaseTopology(index, at);
                    if (self.summary_references[slot] == 0) self.removeSummary(slot);
                    self.summary_references[slot] += 1;
                }
                slots[at] = @intCast(slot);
                self.views[index].topology_cached.set(at);
                const value = &self.summary_values[slot];
                return .{ .topology = &value.topology, .known = value.topology_known, .retained = true };
            }
        }
        return result;
    }

    fn releaseTopology(self: *World, index: usize, at: usize) void {
        const view = &self.views[index];
        const slot = view.topology_slots[at];
        if (slot == std.math.maxInt(u32)) return;
        assert(self.summary_references[slot] != 0 and view.topology_cached.isSet(at));
        self.summary_references[slot] -= 1;
        if (self.summary_references[slot] == 0) self.appendSummary(slot);
        view.topology_slots[at] = std.math.maxInt(u32);
        view.topology_cached.unset(at);
    }

    fn summaryForView(self: *const World, index: usize, column: Column, count: usize) ?*const Summary {
        const slots = self.views[index].topology_slots;
        if (slots.len == 0) return null;
        const at = self.grid.at(.{ .x = column.x, .z = column.z });
        const slot = slots[at];
        if (slot == std.math.maxInt(u32) or !std.meta.eql(self.summary_keys[slot], column)) return null;
        const value = &self.summary_values[slot];
        assert(value.count == count);
        return value;
    }

    pub fn advance(self: *World) Advance {
        assert(self.started == self.completed + @intFromBool(self.active != null));
        self.missing_count = 0;
        const index = self.active orelse return .{ .requests = &.{}, .progressed = false };
        const view = &self.views[index];
        const key = view.key.?;
        if (self.outdated) {
            self.finish();
            return .{ .requests = &.{}, .progressed = true };
        }
        const all: u32 = @truncate((@as(u64, 1) << @intCast(key.count)) - 1);
        var frontier = self.frontier.iterator(.{});
        while (frontier.next()) |at| {
            self.frontier.unset(at);
            const position = self.query.grid.position(at * key.count);
            // What the world knows in full, another view's flood having learned it, is no request.
            if (self.cachedTopology(index, .{ .world = key.section.world, .x = position[0], .z = position[2], .minimum = key.minimum }, key.count)) |flags| {
                flags.supply(&self.query, at);
                self.section_resolutions += @popCount(flags.known);
                if (self.query.known[at] == all) continue;
            }
            self.missing[self.missing_count] = .{ .world = key.section.world, .x = position[0], .z = position[2], .minimum = key.minimum, .count = @intCast(key.count) };
            self.missing_count += 1;
            if (self.missing_count == self.missing.len) break;
        }
        if (self.missing_count != 0) return .{ .requests = self.missing[0..self.missing_count], .progressed = true };
        while (!self.query.done) {
            const pending = self.query.advance();
            for (pending) |request| {
                const column_index = request.index;
                if (self.query.known[column_index] == @as(u32, @truncate((@as(u64, 1) << @intCast(key.count)) - 1))) continue;
                const at = self.query.grid.position(column_index * key.count);
                const column: Column = .{ .world = key.section.world, .x = at[0], .z = at[2], .minimum = key.minimum };
                if (self.cachedTopology(index, column, key.count)) |flags| {
                    assert(self.query.known[column_index] & ~flags.known == 0);
                    flags.supply(&self.query, column_index);
                    self.section_resolutions += @popCount(flags.known);
                } else assert(self.query.known[column_index] == 0);
                if (self.query.known[column_index] == @as(u32, @truncate((@as(u64, 1) << @intCast(key.count)) - 1))) continue;
                self.missing[self.missing_count] = .{ .world = key.section.world, .x = at[0], .z = at[2], .minimum = key.minimum, .count = @intCast(key.count) };
                self.missing_count += 1;
            }
            if (self.missing_count != 0) {
                assert(self.frontier.count() == 0);
                for (self.missing[0..self.missing_count]) |column| {
                    const x: usize = @intCast(column.x - self.query.grid.minimum[0]);
                    const z: usize = @intCast(column.z - self.query.grid.minimum[2]);
                    self.frontier.set(z * self.query.grid.size[0] + x);
                }
                var upcoming = self.query.upcoming(self.missing.len);
                while (self.missing_count < self.missing.len) {
                    const request = upcoming.next() orelse break;
                    if (self.frontier.isSet(request.index)) continue;
                    const at = self.query.grid.position(@as(usize, request.index) * key.count);
                    const column: Column = .{ .world = key.section.world, .x = at[0], .z = at[2], .minimum = key.minimum };
                    if (self.cachedTopology(index, column, key.count)) |flags| {
                        flags.supply(&self.query, request.index);
                        self.section_resolutions += @popCount(flags.known);
                        if (self.query.known[request.index] == @as(u32, @truncate((@as(u64, 1) << @intCast(key.count)) - 1))) continue;
                    }
                    self.frontier.set(request.index);
                    self.missing[self.missing_count] = .{ .world = key.section.world, .x = at[0], .z = at[2], .minimum = key.minimum, .count = @intCast(key.count) };
                    self.missing_count += 1;
                }
                self.frontier.setRangeValue(.{ .start = 0, .end = self.frontier.bit_length }, false);
                return .{ .requests = self.missing[0..self.missing_count], .progressed = true };
            }
        }
        self.recordMasks(index, self.query.masks[0..view.masks.len]);
        if (view.capture_frontier and self.query.capture_frontier) self.recordOutgoing(index, self.query.outgoing[0..view.outgoing.len]);
        self.visits += self.query.statistics.visits;
        self.finish();
        return .{ .requests = &.{}, .progressed = true };
    }

    pub const Changes = struct {
        minimum: [2]i32,
        side: usize,
        bits: std.DynamicBitSetUnmanaged.Iterator(.{}),

        pub fn next(self: *Changes) ?chunk_horizon.Position {
            const at = self.bits.next() orelse return null;
            return .{ .x = self.minimum[0] + @as(i32, @intCast(at % self.side)), .z = self.minimum[1] + @as(i32, @intCast(at / self.side)) };
        }
    };

    /// Borrowed until this view receives another snapshot.
    pub fn changes(self: *const World, index: usize) Changes {
        const view = &self.views[index];
        assert(view.ready);
        const key = view.key.?;
        return .{ .minimum = .{ key.section.x - key.radius, key.section.z - key.radius }, .side = @intCast(2 * key.radius + 1), .bits = view.mask_changes.iterator(.{}) };
    }

    fn recordMasks(self: *World, index: usize, masks: []const u32) void {
        const view = &self.views[index];
        const key = view.key.?;
        const previous = view.masks_key;
        assert(view.masks.len == masks.len and view.masks.ptr != masks.ptr);
        const side: usize = @intCast(2 * key.radius + 1);
        const side_signed: i64 = @intCast(side);
        view.mask_changes.setRangeValue(.{ .start = 0, .end = view.mask_changes.bit_length }, false);
        const compatible = if (previous) |old| old.section.world == key.section.world and old.radius == key.radius and old.minimum == key.minimum and old.count == key.count else false;
        if (!compatible) {
            view.mask_changes.setRangeValue(.{ .start = 0, .end = side * side }, true);
        } else {
            const dx = @as(i64, key.section.x) - previous.?.section.x;
            const dz = @as(i64, key.section.z) - previous.?.section.z;
            const first: usize = @intCast(std.math.clamp(-dx, 0, side_signed));
            const last: usize = @intCast(std.math.clamp(side_signed - dx, 0, side_signed));
            for (0..side) |z| {
                const row = z * side;
                const old_z = @as(i64, @intCast(z)) + dz;
                if (old_z < 0 or old_z >= side_signed) {
                    view.mask_changes.setRangeValue(.{ .start = row, .end = row + side }, true);
                    continue;
                }
                view.mask_changes.setRangeValue(.{ .start = row, .end = row + first }, true);
                view.mask_changes.setRangeValue(.{ .start = row + last, .end = row + side }, true);
                var x = first;
                while (last - x >= 8) : (x += 8) {
                    const old_at = @as(usize, @intCast(old_z)) * side + @as(usize, @intCast(@as(i64, @intCast(x)) + dx));
                    const before: @Vector(8, u32) = view.masks[old_at..][0..8].*;
                    const after: @Vector(8, u32) = masks[row + x ..][0..8].*;
                    var different: u8 = @bitCast(before != after);
                    while (different != 0) : (different &= different - 1) view.mask_changes.set(row + x + @as(usize, @ctz(different)));
                }
                while (x < last) : (x += 1) {
                    const old_at = @as(usize, @intCast(old_z)) * side + @as(usize, @intCast(@as(i64, @intCast(x)) + dx));
                    if (view.masks[old_at] != masks[row + x]) view.mask_changes.set(row + x);
                }
            }
        }
        @memcpy(view.masks, masks);
        view.masks_key = key;
    }

    fn recordOutgoing(self: *World, index: usize, outgoing: []const u32) void {
        const view = &self.views[index];
        assert(view.capture_frontier and view.outgoing.len == outgoing.len);
        for (view.outgoing, outgoing, 0..) |before, after, at| {
            if (before != after) view.mask_changes.set(at);
        }
        @memcpy(view.outgoing, outgoing);
    }

    pub fn captureFrontier(self: *World, index: usize, enabled: bool) void {
        const view = &self.views[index];
        if (view.capture_frontier == enabled) return;
        view.capture_frontier = enabled;
        if (enabled) {
            @memset(view.outgoing, 0);
            view.ready = false;
            view.masks_valid = false;
            if (self.active == index) self.outdated = true;
        }
    }

    fn finish(self: *World) void {
        const index = self.active.?;
        self.views[index].ready = !self.outdated;
        self.views[index].masks_valid = !self.outdated;
        self.views[index].revision += 1;
        self.completed += 1;
        self.active = null;
        if (self.views[index].ready) self.rememberSource(index);
        assert(self.started == self.completed);
    }

    /// Ends the flood under way undecided, for another view's to go first.
    pub fn setAside(self: *World) void {
        assert(self.active != null);
        self.outdated = true;
        self.finish();
    }

    pub fn invalidateView(self: *World, index: usize) void {
        self.views[index].ready = false;
        self.views[index].masks_valid = false;
        if (self.active == index) self.outdated = true;
    }

    pub fn refreshSource(self: *World, index: usize) void {
        self.views[index].source_dirty = true;
        self.views[index].ready = false;
        if (self.active == index) self.outdated = true;
    }

    /// Forgets what the sections in `box` are like. With `relearned`, the caller learns
    /// them again at once, and only a section that turned out different invalidates the
    /// views that may see it. An edit that changes no occlusion then costs no sweep.
    pub fn changed(self: *World, world: u32, minimum: i32, box: geometry.Box, relearned: bool) void {
        box.validate();
        if (!relearned or !self.awaitRelearn(world, minimum, box)) self.invalidateAround(world, box);
        self.forgetSections(world, minimum, box);
    }

    const Awaiting = struct { column: Column, offset: u5 };
    const awaiting_max = 512;

    /// Notes the initialized sections of `box` as awaiting their relearn. False when there
    /// is no room, and the change must invalidate at once.
    fn awaitRelearn(self: *World, world: u32, minimum: i32, box: geometry.Box) bool {
        const restore = self.awaiting_count;
        var z = @divFloor(box.minimum[2], 16);
        while (z <= @divFloor(box.maximum[2] - 1, 16)) : (z += 1) {
            var x = @divFloor(box.minimum[0], 16);
            while (x <= @divFloor(box.maximum[0] - 1, 16)) : (x += 1) {
                const column: Column = .{ .world = world, .x = x, .z = z, .minimum = minimum };
                const slot = self.lookup.get(column) orelse continue;
                const tile = &self.tiles[slot];
                var y = @max(0, @divFloor(box.minimum[1], 16) - minimum);
                while (y < tile.count and y <= @divFloor(box.maximum[1] - 1, 16) - minimum) : (y += 1) {
                    if (tile.initialized & (@as(u32, 1) << @as(u5, @intCast(y))) == 0) continue;
                    if (self.awaiting_count == self.awaiting.len) {
                        self.awaiting_count = restore;
                        return false;
                    }
                    self.awaiting[self.awaiting_count] = .{ .column = column, .offset = @intCast(y) };
                    self.awaiting_count += 1;
                }
            }
        }
        return true;
    }

    /// Takes a section off the awaiting list. True when it was on it.
    fn arrived(self: *World, column: Column, offset: usize) bool {
        for (self.awaiting[0..self.awaiting_count], 0..) |entry, index| {
            if (entry.offset != offset or !std.meta.eql(entry.column, column)) continue;
            self.awaiting[index] = self.awaiting[self.awaiting_count - 1];
            self.awaiting_count -= 1;
            return true;
        }
        return false;
    }

    /// Call after learning again what `changed` forgot. Sections that were not learned
    /// invalidate the views that may see them.
    pub fn settleChanges(self: *World) void {
        for (self.awaiting[0..self.awaiting_count]) |entry| self.invalidateAround(entry.column.world, sectionBox(entry.column, entry.offset));
        self.awaiting_count = 0;
    }

    fn sectionBox(column: Column, offset: usize) geometry.Box {
        const y = column.minimum + @as(i32, @intCast(offset));
        return .{ .minimum = .{ column.x * 16, y * 16, column.z * 16 }, .maximum = .{ column.x * 16 + 16, y * 16 + 16, column.z * 16 + 16 } };
    }

    /// Views that see `box`, and those whose source lies beside it, are out of date.
    fn invalidateAround(self: *World, world: u32, box: geometry.Box) void {
        if (self.active) |index| {
            const key = self.views[index].key.?;
            if (key.section.world == world and @divFloor(box.minimum[0], 16) <= key.section.x + key.radius and @divFloor(box.maximum[0] - 1, 16) >= key.section.x - key.radius and @divFloor(box.minimum[2], 16) <= key.section.z + key.radius and @divFloor(box.maximum[2] - 1, 16) >= key.section.z - key.radius) self.outdated = true;
        }
        for (self.views, 0..) |*entry, index| {
            const key = entry.key orelse continue;
            if (key.section.world != world) continue;
            if (@divFloor(box.minimum[0], 16) <= key.section.x + 1 and @divFloor(box.maximum[0] - 1, 16) >= key.section.x - 1 and
                @divFloor(box.minimum[1], 16) <= key.section.y + 1 and @divFloor(box.maximum[1] - 1, 16) >= key.section.y - 1 and
                @divFloor(box.minimum[2], 16) <= key.section.z + 1 and @divFloor(box.maximum[2] - 1, 16) >= key.section.z - 1) self.refreshSource(index);
            const side: usize = @intCast(2 * key.radius + 1);
            const left = key.section.x - key.radius;
            const back = key.section.z - key.radius;
            const x0: usize = @intCast(std.math.clamp(@as(i64, @divFloor(box.minimum[0], 16)) - left, 0, side));
            const x1: usize = @intCast(std.math.clamp(@as(i64, @divFloor(box.maximum[0] - 1, 16)) - left + 1, 0, side));
            const z0: usize = @intCast(std.math.clamp(@as(i64, @divFloor(box.minimum[2], 16)) - back, 0, side));
            const z1: usize = @intCast(std.math.clamp(@as(i64, @divFloor(box.maximum[2] - 1, 16)) - back + 1, 0, side));
            if (x0 == x1 or z0 == z1) continue;
            self.invalidateView(index);
        }
    }

    /// Views whose source lies beside `box` prepare it again.
    fn refreshSources(self: *World, world: u32, box: geometry.Box) void {
        for (self.views, 0..) |*entry, index| {
            const key = entry.key orelse continue;
            if (key.section.world != world) continue;
            if (@divFloor(box.minimum[0], 16) <= key.section.x + 1 and @divFloor(box.maximum[0] - 1, 16) >= key.section.x - 1 and
                @divFloor(box.minimum[1], 16) <= key.section.y + 1 and @divFloor(box.maximum[1] - 1, 16) >= key.section.y - 1 and
                @divFloor(box.minimum[2], 16) <= key.section.z + 1 and @divFloor(box.maximum[2] - 1, 16) >= key.section.z - 1) self.refreshSource(index);
        }
    }

    fn forgetSections(self: *World, world: u32, minimum: i32, box: geometry.Box) void {
        var unresolved = false;
        var z = @divFloor(box.minimum[2], 16);
        while (z <= @divFloor(box.maximum[2] - 1, 16)) : (z += 1) {
            var x = @divFloor(box.minimum[0], 16);
            while (x <= @divFloor(box.maximum[0] - 1, 16)) : (x += 1) {
                const column: Column = .{ .world = world, .x = x, .z = z, .minimum = minimum };
                if (self.summaries.get(column)) |slot| {
                    const value = &self.summary_values[slot];
                    const low: u5 = @intCast(std.math.clamp(@divFloor(box.minimum[1], 16) - minimum, 0, value.count));
                    const high: u5 = @intCast(std.math.clamp(@divFloor(box.maximum[1] - 1, 16) - minimum + 1, 0, value.count));
                    const changed_bits = ((@as(u32, 1) << high) - 1) & ~((@as(u32, 1) << low) - 1);
                    value.classified &= ~changed_bits;
                    value.topology_known &= ~changed_bits;
                    value.open &= ~changed_bits;
                    value.closed &= ~changed_bits;
                    value.air &= ~changed_bits;
                    value.stone &= ~changed_bits;
                    value.loose &= ~changed_bits;
                }
                const slot = self.lookup.get(column) orelse {
                    unresolved = true;
                    continue;
                };
                const tile = &self.tiles[slot];
                var y = @max(0, @divFloor(box.minimum[1], 16) - minimum);
                while (y < tile.count and y <= @divFloor(box.maximum[1] - 1, 16) - minimum) : (y += 1) {
                    const bit = @as(u32, 1) << @as(u5, @intCast(y));
                    unresolved = unresolved or tile.initialized & bit == 0;
                    tile.known &= ~bit;
                    tile.classified &= ~bit;
                    tile.topology_known &= ~bit;
                }
            }
        }
        if (unresolved) {
            self.invalidateViews(world, box, false);
            self.refreshSources(world, box);
        }
    }

    /// Views that may see `box` are out of date. With `masks_stand`, what changed there decides
    /// the same floods, so the views are only looked at again: they keep their masks, and a flood
    /// under way goes on.
    fn invalidateViews(self: *World, world: u32, box: geometry.Box, masks_stand: bool) void {
        for (self.views, 0..) |*entry, index| {
            const key = entry.key orelse continue;
            if (key.section.world != world) continue;
            const at = key.section;
            if (@divFloor(box.minimum[0], 16) > at.x + key.radius + 1 or @divFloor(box.maximum[0] - 1, 16) < at.x - key.radius - 1 or
                @divFloor(box.minimum[2], 16) > at.z + key.radius + 1 or @divFloor(box.maximum[2] - 1, 16) < at.z - key.radius - 1) continue;
            if (!masks_stand) {
                self.invalidateView(index);
            } else if (self.active != index) entry.ready = false;
        }
    }

    pub fn invalidate(self: *World) void {
        for (self.tiles) |*tile| {
            tile.known = 0;
            tile.classified = 0;
            tile.topology_known = 0;
        }
        self.summaries.clearRetainingCapacity();
        @memset(self.summary_references, 0);
        self.resetSummaryQueue();
        for (self.views) |*view| {
            @memset(view.topology_slots, std.math.maxInt(u32));
            view.topology_cached.setRangeValue(.{ .start = 0, .end = view.topology_slots.len }, false);
        }
        self.invalidateResults();
    }

    pub fn invalidateResults(self: *World) void {
        for (self.views, 0..) |_, index| self.invalidateView(index);
    }

    pub fn stoneMask(self: *const World, column: Column, count: usize) u32 {
        const slot = self.lookup.get(column) orelse {
            const value = self.summary(column, count) orelse return 0;
            return value.stone;
        };
        const tile = &self.tiles[slot];
        assert(tile.count == count);
        return tile.stone & tile.known;
    }

    pub fn skyAir(self: *const World, column: Column, count: usize) u32 {
        const air = if (self.lookup.get(column)) |slot| air: {
            const tile = &self.tiles[slot];
            assert(tile.count == count);
            break :air tile.air & tile.known;
        } else if (self.summary(column, count)) |value| value.air else return 0;
        return skyAirMask(air, count);
    }

    pub fn skyAirForView(self: *const World, index: usize, column: Column, count: usize) u32 {
        if (self.summaryForView(index, column, count)) |value| {
            const all: u32 = @truncate((@as(u64, 1) << @intCast(count)) - 1);
            if (value.classified == all) return skyAirMask(value.air, count);
        }
        return self.skyAir(column, count);
    }

    /// Of sections whose states all share these properties, what they are.
    pub fn isAir(common: u8) bool {
        return common & air_property != 0;
    }

    pub fn isStone(common: u8) bool {
        return common & stone_property != 0;
    }

    /// The sections of air with nothing but air above.
    pub fn skyAirMask(air: u32, count: usize) u32 {
        assert(count > 0 and count <= 32);
        const all: u32 = @truncate((@as(u64, 1) << @intCast(count)) - 1);
        const blocked = all & ~air;
        return all & ~@as(u32, @truncate((@as(u64, 1) << @intCast(32 - @clz(blocked))) - 1));
    }
};

test "baked metadata follows entry eviction and survives pooled value reuse under byte pressure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var allocator = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var world = try World.init(allocator.allocator(), .{ .columns = 64, .views = 1, .radius = 3, .mixed_sections = 256 });
    var solid: [64]u64 = @splat(0);
    for (0..4096) |voxel| if ((voxel % 16 + voxel / 16 % 16 + voxel / 256) % 2 == 0) {
        solid[voxel / 64] |= @as(u64, 1) << @intCast(voxel % 64);
    };
    var data: visibility.Section = .{};
    var workspace: visibility.Workspace = undefined;
    var backing: [visibility.Section.prepared_bytes]u8 = undefined;
    data.build(&solid, &workspace, &backing);
    var encoded: [visibility.Section.prepared_bytes]u8 = undefined;
    const length = try data.writePrepared(&encoded);
    var prepared: chunks.classification.Prepared = .{ .bytes = &encoded, .length = length };
    var classified: chunks.encoding.Classification = .{ .known = .{ .common = 0, .property = occluder_property, .selected = solid } };
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    for (0..3) |_| for (0..256) |record| {
        const position: chunks.Section = .{ .world = 0, .x = @intCast(record / 4), .y = @intCast(record % 4), .z = 0 };
        const reads = [_]chunks.Chunks.ClassificationRequest{.{ .section = position, .result = &classified, .prepared = &prepared }};
        _ = try world.learnClassifications(&reads, 0, 4, .source);
        const actual = world.section(position, 0, 4).?;
        try std.testing.expectEqualDeep(data.connections, actual.connections);
        try std.testing.expectEqualDeep(data.solid, actual.solid);
        try std.testing.expectEqualSlices(u8, data.component_data, actual.component_data);
        const hot = world.section(.{ .world = 0, .x = 0, .y = 0, .z = 0 }, 0, 4).?;
        try std.testing.expectEqualSlices(u8, data.component_data, hot.component_data);
    };
    try std.testing.expect(world.mixed_evictions > 0);
    try std.testing.expect(world.prepared_pool.used_bytes <= world.prepared_records.len);
    try std.testing.expect(!allocator.has_induced_failure);
}

fn finishView(world: *World, index: usize) !void {
    var attempts: usize = 0;
    while (!world.ready(index)) : (attempts += 1) {
        try std.testing.expect(attempts < 8 * world.query.topology.len + 1);
        if (world.active == null) {
            const key = world.views[index].key.?;
            var origin: Source = undefined;
            const view = &world.views[index];
            const source = world.narrowSource(key.section.world, key.minimum, key.count, view.origin.point, view.origin.precision, &origin) orelse return error.MissingSource;
            // As streaming does: a view whose source floods as before keeps its masks.
            if (world.restoreSource(index, source, key.minimum, key.count, key.radius)) continue;
            world.begin(index, source, key.minimum, key.count, key.radius);
        }
        if (!world.ready(index)) try std.testing.expectEqual(@as(usize, 0), world.advance().requests.len);
    }
}

test "incremental edits and cache eviction match fresh visibility" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = bounded.allocator();
    const radius = 4;
    const height = 4;
    const area: visibility.Grid = .{ .minimum = .{ -radius, 0, -radius }, .size = .{ 9, height, 9 } };
    const states = try allocator.alloc([4096]u16, area.count());
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    for (states, 0..) |*blocks, node| {
        const at = area.position(node);
        for (blocks, 0..) |*block, local| {
            const x = at[0] * 16 + @as(i32, @intCast(local % 16));
            const y = at[1] * 16 + @as(i32, @intCast(local / 256));
            const z = at[2] * 16 + @as(i32, @intCast(local / 16 % 16));
            const room = (x >= 0 and x < 16 and y >= 16 and y < 32 and z >= 0 and z < 16) or
                (x >= 49 and x < 64 and y >= 17 and y < 31 and z >= 1 and z < 15);
            const passage = x >= 16 and x < 50 and y >= 24 and y < 27 and z >= 7 and z < 9;
            block.* = if (room or passage) 0 else stone;
        }
    }
    var incremental = try World.init(allocator, .{ .columns = 81, .views = 1, .radius = radius });
    var fresh = try World.init(allocator, .{ .columns = 81, .views = 1, .radius = radius });
    for ([_]*World{ &incremental, &fresh }) |world| {
        for (states, 0..) |*blocks, node| {
            const at = area.position(node);
            world.learnSection(.{ .world = 0, .x = at[0], .z = at[2], .minimum = 0 }, height, @intCast(at[1]), .{ .dense = blocks });
        }
        var origin: Source = undefined;
        const source = world.source(0, 0, height, .{ 8, 24, 8 }, &origin).?;
        world.begin(0, source, 0, height, radius);
        try finishView(world, 0);
    }
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    for (0..16) |phase| {
        const gate: i32 = if (phase >= 10) 2 else if (phase >= 8 and phase < 10) 0 else if (phase >= 6) 1 else 2;
        const node = area.index(.{ gate, 1, 0 }).?;
        const bounds: geometry.Box = if (phase >= 8 and phase < 10) .{ .minimum = .{ 8, 25, 8 }, .maximum = .{ 9, 26, 9 } } else .{ .minimum = .{ gate * 16, 24, 7 }, .maximum = .{ gate * 16 + 1, 27, 9 } };
        if (phase >= 8 and phase < 10) {
            states[node][9 * 256 + 8 * 16 + 8] = if (phase == 8) stone else 0;
        } else {
            for (24..27) |y| for (7..9) |z| {
                const local = (y - 16) * 256 + z * 16;
                states[node][local] = if (phase == 0 and z == 7 or phase == 1 or phase == 4 or phase == 6 or phase == 10 or phase == 12 or phase == 15) stone else 0;
            };
        }
        if (phase >= 10) {
            const other = area.index(.{ 3, 1, 0 }).?;
            for (24..27) |y| for (7..9) |z| {
                states[other][(y - 16) * 256 + z * 16] = if (phase == 10 or phase == 13) stone else 0;
            };
        }
        if (phase == 15) {
            const source_section = area.index(.{ 1, 1, 0 }).?;
            for (24..27) |y| for (7..9) |z| {
                states[source_section][(y - 16) * 256 + z * 16] = stone;
            };
        }
        for ([_]*World{ &incremental, &fresh }) |world| {
            // The incremental world learns each changed section at once and is told so.
            world.changed(0, 0, bounds, world == &incremental);
            world.learnSection(.{ .world = 0, .x = gate, .z = 0, .minimum = 0 }, height, 1, .{ .dense = &states[node] });
            if (phase >= 10 and world == &incremental and !world.ready(0) and world.active == null) {
                var origin: Source = undefined;
                const source = world.source(0, 0, height, .{ 8, 24, 8 }, &origin).?;
                world.begin(0, source, 0, height, radius);
            }
            if (phase >= 10) {
                const other = area.index(.{ 3, 1, 0 }).?;
                world.changed(0, 0, .{ .minimum = .{ 48, 24, 7 }, .maximum = .{ 49, 27, 9 } }, world == &incremental);
                world.learnSection(.{ .world = 0, .x = 3, .z = 0, .minimum = 0 }, height, 1, .{ .dense = &states[other] });
            }
        }
        if (phase == 15) for ([_]*World{ &incremental, &fresh }) |world| {
            const source_section = area.index(.{ 1, 1, 0 }).?;
            world.changed(0, 0, .{ .minimum = .{ 16, 24, 7 }, .maximum = .{ 17, 27, 9 } }, world == &incremental);
            world.learnSection(.{ .world = 0, .x = 1, .z = 0, .minimum = 0 }, height, 1, .{ .dense = &states[source_section] });
        };
        fresh.invalidateView(0);
        try finishView(&incremental, 0);
        try finishView(&fresh, 0);
        try std.testing.expectEqualSlices(u32, fresh.views[0].masks, incremental.views[0].masks);
    }
    try std.testing.expect(!bounded.has_induced_failure);
}

test "seeded edits keep views equal to fresh visibility, sweeping again only when topology changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const radius = 2;
    const height = 3;
    const area: visibility.Grid = .{ .minimum = .{ -radius, 0, -radius }, .size = .{ 2 * radius + 1, height, 2 * radius + 1 } };
    const states = try allocator.alloc([4096]u16, area.count());
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    var random = std.Random.DefaultPrng.init(0x5ee7);
    // Stone with tunnels through every section, and a room around the source.
    for (states, 0..) |*blocks, node| {
        const at = area.position(node);
        @memset(blocks, stone);
        for (0..3) |_| {
            const axis = random.random().uintLessThan(usize, 3);
            const first = random.random().uintLessThan(usize, 15);
            const second = random.random().uintLessThan(usize, 15);
            for (0..16) |along| for (0..2) |a| for (0..2) |b| {
                var cell: [3]usize = undefined;
                cell[axis] = along;
                cell[(axis + 1) % 3] = first + a;
                cell[(axis + 2) % 3] = second + b;
                blocks[cell[1] * 256 + cell[2] * 16 + cell[0]] = 0;
            };
        }
        if (at[0] == 0 and at[1] == 1 and at[2] == 0) for (2..14) |y| for (2..14) |z| for (2..14) |x| {
            blocks[y * 256 + z * 16 + x] = 0;
        };
    }
    var incremental = try World.init(allocator, .{ .columns = 25, .views = 1, .radius = radius, .mixed_sections = area.count() });
    var fresh = try World.init(allocator, .{ .columns = 25, .views = 1, .radius = radius, .mixed_sections = area.count() });
    for ([_]*World{ &incremental, &fresh }) |world| {
        for (states, 0..) |*blocks, node| {
            const at = area.position(node);
            world.learnSection(.{ .world = 0, .x = at[0], .z = at[2], .minimum = 0 }, height, @intCast(at[1]), .{ .dense = blocks });
        }
        var origin: Source = undefined;
        const source = world.source(0, 0, height, .{ 8, 24, 8 }, &origin).?;
        world.begin(0, source, 0, height, radius);
        try finishView(world, 0);
    }
    var kept: usize = 0;
    var swept: usize = 0;
    for (0..300) |_| {
        // Away from the source's sections, whose edits prepare the source again.
        var node: usize = undefined;
        while (true) {
            node = random.random().uintLessThan(usize, states.len);
            const at = area.position(node);
            if (@abs(at[0]) > 1 or @abs(at[2]) > 1) break;
        }
        const at = area.position(node);
        // A block, or a wall across the section along one axis.
        const local = random.random().uintLessThan(usize, 4096);
        const block: u16 = if (random.random().boolean()) stone else 0;
        var low: [3]usize = .{ local % 16, local / 256, local / 16 % 16 };
        var high: [3]usize = .{ low[0] + 1, low[1] + 1, low[2] + 1 };
        if (random.random().uintLessThan(u8, 4) == 0) {
            const axis = random.random().uintLessThan(usize, 3);
            for (0..3) |other| if (other != axis) {
                low[other] = 0;
                high[other] = 16;
            };
        }
        for (low[1]..high[1]) |y| for (low[2]..high[2]) |z| for (low[0]..high[0]) |x| {
            states[node][y * 256 + z * 16 + x] = block;
        };
        const origin = [3]i32{ at[0] * 16, at[1] * 16, at[2] * 16 };
        const box: geometry.Box = .{
            .minimum = .{ origin[0] + @as(i32, @intCast(low[0])), origin[1] + @as(i32, @intCast(low[1])), origin[2] + @as(i32, @intCast(low[2])) },
            .maximum = .{ origin[0] + @as(i32, @intCast(high[0])), origin[1] + @as(i32, @intCast(high[1])), origin[2] + @as(i32, @intCast(high[2])) },
        };
        const before = incremental.views_kept;
        for ([_]*World{ &incremental, &fresh }) |world| {
            world.changed(0, 0, box, world == &incremental);
            world.learnSection(.{ .world = 0, .x = at[0], .z = at[2], .minimum = 0 }, height, @intCast(at[1]), .{ .dense = &states[node] });
        }
        if (incremental.views_kept != before) {
            try std.testing.expect(incremental.ready(0));
            kept += 1;
        } else swept += @intFromBool(!incremental.ready(0));
        fresh.invalidateView(0);
        try finishView(&incremental, 0);
        try finishView(&fresh, 0);
        try std.testing.expectEqualSlices(u32, fresh.views[0].masks, incremental.views[0].masks);
    }
    try std.testing.expect(kept > 50 and swept > 20);
}

test "edits beside a head's source keep its view where the source floods as before, equal to fresh visibility" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const radius = 2;
    const height = 3;
    const area: visibility.Grid = .{ .minimum = .{ -radius, 0, -radius }, .size = .{ 2 * radius + 1, height, 2 * radius + 1 } };
    const states = try allocator.alloc([4096]u16, area.count());
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    var random = std.Random.DefaultPrng.init(0x4e57);
    // Stone with a room around the head and two tunnels out of it.
    for (states, 0..) |*blocks, node| {
        const at = area.position(node);
        @memset(blocks, stone);
        // A tunnel along x through the head's row, and one along z through its column.
        if (at[1] == 1 and at[2] == 0) for (0..16) |x| for (8..10) |y| for (8..10) |z| {
            blocks[y * 256 + z * 16 + x] = 0;
        };
        if (at[1] == 1 and at[0] == 0) for (0..16) |z| for (8..10) |y| for (8..10) |x| {
            blocks[y * 256 + z * 16 + x] = 0;
        };
        if (at[0] == 0 and at[1] == 1 and at[2] == 0) for (2..14) |y| for (2..14) |z| for (2..14) |x| {
            blocks[y * 256 + z * 16 + x] = 0;
        };
    }
    var incremental = try World.init(allocator, .{ .columns = 25, .views = 1, .radius = radius, .mixed_sections = area.count() });
    var fresh = try World.init(allocator, .{ .columns = 25, .views = 1, .radius = radius, .mixed_sections = area.count() });
    const head: [3]i32 = .{ 4, 25, 4 };
    for ([_]*World{ &incremental, &fresh }) |world| {
        for (states, 0..) |*blocks, node| {
            const at = area.position(node);
            world.learnSection(.{ .world = 0, .x = at[0], .z = at[2], .minimum = 0 }, height, @intCast(at[1]), .{ .dense = blocks });
        }
        var origin: Source = undefined;
        const source = world.narrowSource(0, 0, height, head, .head, &origin).?;
        try std.testing.expect(source.eye != null);
        world.begin(0, source, 0, height, radius);
        try finishView(world, 0);
    }
    var restored: usize = 0;
    var swept: usize = 0;
    for (0..300) |_| {
        // In the source's sections: single blocks, walls across a section, or a shell around the
        // head that cuts it off from the tunnels and leaves every section's topology as it was.
        var node: usize = undefined;
        while (true) {
            node = random.random().uintLessThan(usize, states.len);
            const at = area.position(node);
            if (@abs(at[0]) <= 1 and @abs(at[2]) <= 1) break;
        }
        const block: u16 = if (random.random().boolean()) stone else 0;
        var low: [3]usize = undefined;
        var high: [3]usize = undefined;
        const kind = random.random().uintLessThan(u8, 4);
        if (kind == 0) {
            node = area.index(.{ 0, 1, 0 }).?;
            low = .{ 2, 7, 2 };
            high = .{ 7, 12, 7 };
            for (low[1]..high[1]) |y| for (low[2]..high[2]) |z| for (low[0]..high[0]) |x| {
                const inside = x > low[0] and x < high[0] - 1 and y > low[1] and y < high[1] - 1 and z > low[2] and z < high[2] - 1;
                if (!inside) states[node][y * 256 + z * 16 + x] = block;
            };
        } else {
            const local = random.random().uintLessThan(usize, 4096);
            low = .{ local % 16, local / 256, local / 16 % 16 };
            high = .{ low[0] + 1, low[1] + 1, low[2] + 1 };
            if (kind == 1) {
                const axis = random.random().uintLessThan(usize, 3);
                for (0..3) |other| if (other != axis) {
                    low[other] = 0;
                    high[other] = 16;
                };
            }
            // Never the block the head is in.
            if (std.meta.eql(area.position(node), .{ 0, 1, 0 }) and low[0] <= 4 and high[0] > 4 and low[1] <= 9 and high[1] > 9 and low[2] <= 4 and high[2] > 4) continue;
            for (low[1]..high[1]) |y| for (low[2]..high[2]) |z| for (low[0]..high[0]) |x| {
                states[node][y * 256 + z * 16 + x] = block;
            };
        }
        const at = area.position(node);
        const origin = [3]i32{ at[0] * 16, at[1] * 16, at[2] * 16 };
        const box: geometry.Box = .{
            .minimum = .{ origin[0] + @as(i32, @intCast(low[0])), origin[1] + @as(i32, @intCast(low[1])), origin[2] + @as(i32, @intCast(low[2])) },
            .maximum = .{ origin[0] + @as(i32, @intCast(high[0])), origin[1] + @as(i32, @intCast(high[1])), origin[2] + @as(i32, @intCast(high[2])) },
        };
        const restored_before = incremental.restored_sources;
        const started_before = incremental.started;
        for ([_]*World{ &incremental, &fresh }) |world| {
            world.changed(0, 0, box, world == &incremental);
            world.learnSection(.{ .world = 0, .x = at[0], .z = at[2], .minimum = 0 }, height, @intCast(at[1]), .{ .dense = &states[node] });
            world.settleChanges();
        }
        fresh.invalidateView(0);
        try finishView(&incremental, 0);
        try finishView(&fresh, 0);
        try std.testing.expectEqualSlices(u32, fresh.views[0].masks, incremental.views[0].masks);
        restored += @intFromBool(incremental.restored_sources != restored_before);
        swept += @intFromBool(incremental.started != started_before);
    }
    try std.testing.expect(restored > 50 and swept > 50);
}
