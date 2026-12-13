const std = @import("std");
const assert = std.debug.assert;
pub const testing = @import("testing.zig");
pub const patch = @import("patch.zig");
pub const world_light = @import("world_light.zig");
pub const section_views = @import("section_views.zig");
const reference = testing.reference;

pub const lanes = 16;
pub const Levels = @Vector(lanes, u8);
pub const Layer = enum { block, sky };
pub const Blocks = union(enum) {
    uniform: u16,
    dense: []const u16,
    ring: Ring,

    pub const Ring = struct {
        /// Dense backing starts at first. Outside sections are implicit air.
        /// Uniform sections never read backing rows. Null entries require complete dense rows.
        pub const Sections = struct {
            uniforms: []const ?u16,
            first: usize,
            count: usize,
            stride: usize,
        };
        states: []const u16,
        sections: ?Sections = null,
        /// Rows below this height are outside the solve. Exact queries need a fifteen-cell halo.
        minimum_y: usize = 0,

        /// Addresses the rows of one logical column, so loading divides once per column
        /// instead of once per row.
        const Cursor = struct {
            /// Section uniforms of this column, starting at the first backed section.
            uniforms: ?[*]const ?u16 = null,
            /// Row of this column within one level of the backing.
            offset: usize = 0,
        };

        fn cursor(self: Ring, column: usize, stride: usize, depth: usize) Cursor {
            const x = column % stride;
            const z = column / stride;
            assert(z < depth);
            return .{
                .uniforms = if (self.sections) |sections| sections.uniforms[(z / 16 * stride + x) * sections.stride ..].ptr else null,
                .offset = z * stride + x,
            };
        }

        inline fn row(self: Ring, at: Cursor, y: usize, plane: usize) @Vector(lanes, u16) {
            var level = y;
            if (self.sections) |sections| {
                const section = y / 16;
                if (section < sections.first or section - sections.first >= sections.count) return @splat(0);
                if (at.uniforms.?[section - sections.first]) |state| return @splat(state);
                level -= sections.first * 16;
            }
            return self.states[(level * plane + at.offset) * lanes ..][0..lanes].*;
        }

        fn validBacking(self: Ring, dimensions: Dimensions) bool {
            const plane = dimensions.x * dimensions.z;
            if (self.states.len % plane != 0) return false;
            const rows = self.states.len / plane;
            const sections = self.sections orelse return rows == dimensions.y;
            if (sections.first > dimensions.y / 16 or sections.count > dimensions.y / 16 - sections.first) return false;
            return rows >= sections.count * 16 and rows <= dimensions.y - sections.first * 16;
        }

        fn materialEnd(self: Ring, stride: usize, depth: usize) usize {
            const minimum = self.minimum_y * stride * depth * lanes;
            if (self.sections) |sections| {
                assert(depth % 16 == 0 and sections.count <= sections.stride);
                assert(sections.uniforms.len >= stride * (depth / 16) * sections.stride);
                assert(sections.count * 16 * stride * depth * lanes <= self.states.len);
                var section = sections.count;
                while (section != 0) {
                    section -= 1;
                    for (0..stride * (depth / 16)) |column| {
                        if (sections.uniforms[column * sections.stride + section] != 0)
                            return @max(minimum, (sections.first + section + 1) * 16 * stride * depth * lanes);
                    }
                }
                return minimum;
            }
            var remaining = self.states.len;
            while (remaining >= minimum + 64) : (remaining -= 64) {
                const values: @Vector(64, u16) = self.states[remaining - 64 ..][0..64].*;
                if (@reduce(.Or, values != @as(@Vector(64, u16), @splat(0)))) break;
            }
            while (remaining > minimum and self.states[remaining - 1] == 0) remaining -= 1;
            return remaining;
        }
    };
};
pub const Direction = enum(u3) { west, east, north, south, down, up };

pub const Properties = struct {
    opacity: u8,
    emission: u8,
    faces: [6]u16,
};

pub const Registry = struct {
    states: []const Properties,
    faces: usize,
    occlusion: []const u8,

    pub fn blocked(self: Registry, from: u16, to: u16, direction: Direction) bool {
        const face = @backingInt(direction);
        const a = self.states[from].faces[face];
        const b = self.states[to].faces[face ^ 1];
        return self.occlusion[@as(usize, a) * self.faces + b] != 0;
    }

    /// Whether replacing one state with the other leaves every light value as it was.
    pub fn alike(self: Registry, a: u16, b: u16) bool {
        return std.meta.eql(self.states[a], self.states[b]);
    }
};

pub const Dimensions = struct {
    x: usize,
    y: usize,
    z: usize,

    pub fn volume(self: Dimensions) usize {
        return self.x * self.y * self.z;
    }
};

pub const Work = struct {
    seeded_rows: u64 = 0,
    propagated_rows: u64 = 0,
    candidate_rows: u64 = 0,
    shape_checks: u64 = 0,
    changed_cells: u64 = 0,
    source_rows: u64 = 0,
    loaded_rows: u64 = 0,
};

// Keep propagation data in one 64-byte cache line.
const Row = struct {
    attenuation: Levels align(64),
    light: [2]Levels,
    shaped: u16,
    emitters: u16,
    transparent: u16,
    sky_source: u16 = 0,
    blocked_horizontal: [2]u16 = .{ 0, 0 },
    boundary: u6,
};

comptime {
    assert(@sizeOf(Row) == 64);
}

const BlockRow = struct {
    state: [lanes]u16,
    emission: Levels,
};

const none = std.math.maxInt(u32);
const Link = struct { previous: u32 = none, next: u32 = none, mask: u16 = 0, level: u8 = 0 };
const Material = packed struct(u16) { opacity: u4, emission: u4, shaped: bool, reserved: u7 = 0 };

fn horizontalIncrease(old: Levels, attenuation: Levels, blocked: [2]u16) Levels {
    var value = old;
    var right_cost = @select(u8, @as(@Vector(lanes, bool), @bitCast(blocked[1])), @as(Levels, @splat(15)), attenuation);
    var left_cost = @select(u8, @as(@Vector(lanes, bool), @bitCast(blocked[0])), @as(Levels, @splat(15)), attenuation);
    inline for ([_]u4{ 1, 2, 4, 8 }) |distance| {
        const right = std.simd.shiftElementsRight(value, distance, 0) -| right_cost;
        const left = std.simd.shiftElementsLeft(value, distance, 0) -| left_cost;
        const next = @max(value, @max(right, left));
        if (distance == 1 and !@reduce(.Or, next > value)) return value;
        value = next;
        right_cost +|= std.simd.shiftElementsRight(right_cost, distance, 0);
        left_cost +|= std.simd.shiftElementsLeft(left_cost, distance, 0);
    }
    return value;
}

/// One worker owns the mutable workspace. Registry tables are immutable and must outlive it.
pub const Engine = struct {
    allocator: std.mem.Allocator,
    dimensions: Dimensions,
    registry: Registry,
    materials: []Material,
    rows: []Row,
    blocks: []BlockRow,
    stride: u32,
    plane: u32,
    cursors: []Blocks.Ring.Cursor,
    links: []Link,
    /// Emitting rows, held while skylight propagates first.
    sources: []u32,
    heads: [16]u32 = @splat(none),
    highest: u8 = 0,
    loaded: bool = false,
    lit: bool = false,
    skylight: bool = false,
    uniform_air: bool = false,
    block_zero: bool = false,
    sky_start: usize = 0,
    air_start: usize = 0,
    minimum: usize = 0,
    emitter_count: usize = 0,
    work: Work = .{},

    /// Rules the engine can light by. Content checks its rules here before publishing them.
    pub fn validate(registry: Registry) !void {
        if (registry.states.len == 0 or registry.states.len > 65536 or registry.faces == 0 or registry.occlusion.len != try std.math.mul(usize, registry.faces, registry.faces)) return error.InvalidRegistry;
        if (registry.states[0].opacity != 0 or registry.states[0].emission != 0 or !std.mem.allEqual(u16, &registry.states[0].faces, 0)) return error.InvalidAirState;
        if (registry.occlusion[0] != 0) return error.InvalidEmptyFace;
        for (registry.states) |properties| {
            if (properties.opacity > 15 or properties.emission > 15) return error.InvalidRegistry;
            for (properties.faces) |face| if (face >= registry.faces) return error.InvalidRegistry;
        }
    }

    fn fillMaterials(registry: Registry, materials: []Material) void {
        assert(registry.states.len == materials.len);
        for (registry.states, materials) |properties, *material| material.* = .{
            .opacity = @intCast(properties.opacity),
            .emission = @intCast(properties.emission),
            .shaped = !std.mem.allEqual(u16, &properties.faces, 0),
        };
    }

    /// New rules for how light passes blocks, for as many states as before. Light already
    /// in the engine stays as it was until it is solved again.
    pub fn changeRegistry(self: *Engine, registry: Registry) !void {
        try validate(registry);
        if (registry.states.len != self.materials.len) return error.InvalidRegistry;
        fillMaterials(registry, self.materials);
        self.registry = registry;
    }

    pub fn init(allocator: std.mem.Allocator, dimensions: Dimensions, registry: Registry) !Engine {
        if (dimensions.x == 0 or dimensions.x % lanes != 0 or dimensions.y == 0 or dimensions.z == 0) return error.InvalidDimensions;
        const plane = try std.math.mul(usize, dimensions.x / lanes, dimensions.z);
        const count = try std.math.mul(usize, plane, dimensions.y);
        if (count > (none - 1) / lanes) return error.InvalidDimensions;
        try validate(registry);
        const materials = try allocator.alloc(Material, registry.states.len);
        errdefer allocator.free(materials);
        fillMaterials(registry, materials);
        const rows = try allocator.alloc(Row, count);
        errdefer allocator.free(rows);
        const blocks = try allocator.alloc(BlockRow, count);
        errdefer allocator.free(blocks);
        const links = try allocator.alloc(Link, count);
        errdefer allocator.free(links);
        const sources = try allocator.alloc(u32, count);
        errdefer allocator.free(sources);
        const cursors = try allocator.alloc(Blocks.Ring.Cursor, plane);
        @memset(links, .{});
        const stride = dimensions.x / lanes;
        for (rows, 0..) |*row, index| {
            const column = index % plane;
            const boundary: @Vector(6, bool) = .{
                column % stride == 0,
                column % stride + 1 == stride,
                column < stride,
                column + stride >= plane,
                index < plane,
                index + plane >= count,
            };
            row.boundary = @bitCast(boundary);
        }
        return .{ .allocator = allocator, .dimensions = dimensions, .registry = registry, .materials = materials, .rows = rows, .blocks = blocks, .stride = @intCast(stride), .plane = @intCast(plane), .cursors = cursors, .links = links, .sources = sources };
    }

    pub fn deinit(self: *Engine) void {
        self.allocator.free(self.cursors);
        self.allocator.free(self.links);
        self.allocator.free(self.sources);
        self.allocator.free(self.rows);
        self.allocator.free(self.blocks);
        self.allocator.free(self.materials);
        self.* = undefined;
    }

    /// Blocks are in YZX order. The engine owns its decoded rows after this returns.
    pub fn load(self: *Engine, input: Blocks) !void {
        self.loaded = false;
        self.lit = false;
        const minimum_y = if (input == .ring) input.ring.minimum_y else 0;
        assert(minimum_y < self.dimensions.y and minimum_y % 16 == 0);
        self.minimum = minimum_y * self.plane;
        var remaining = self.dimensions.volume();
        switch (input) {
            .uniform => |state| {
                if (state >= self.materials.len) return error.InvalidState;
                if (state == 0) remaining = 0;
            },
            .dense, .ring => {
                const blocks = if (input == .dense) input.dense else input.ring.states;
                if (input == .ring) {
                    if (!input.ring.validBacking(self.dimensions)) return error.InvalidBlockCount;
                } else if (blocks.len != remaining) return error.InvalidBlockCount;
                remaining = if (input == .ring) input.ring.materialEnd(self.stride, self.dimensions.z) else (Blocks.Ring{ .states = blocks, .minimum_y = minimum_y }).materialEnd(self.stride, self.dimensions.z);
            },
        }
        self.uniform_air = remaining <= self.minimum * lanes;
        // Above the last material, sixteen air layers also contain every block light ray.
        const plane_cells = @as(usize, self.plane) * lanes;
        self.air_start = if (self.uniform_air) self.minimum else @min(self.dimensions.y, (remaining - 1) / plane_cells + 17) * self.plane;
        self.emitter_count = 0;
        self.sky_start = self.minimum;
        if (self.uniform_air) {
            self.loaded = true;
            return;
        }
        if (input == .ring) for (self.cursors, 0..) |*at, column| {
            at.* = input.ring.cursor(column, self.stride, self.dimensions.z);
        };
        var base = self.minimum;
        var level = minimum_y;
        while (base < self.air_start) : ({
            base += self.plane;
            level += 1;
        }) {
            var opaque_plane = true;
            for (self.rows[base..][0..self.plane], self.cursors, base..) |*row, at, r| {
                const states: @Vector(lanes, u16) = switch (input) {
                    .uniform => |state| @splat(state),
                    .dense => |blocks| blocks[r * lanes ..][0..lanes].*,
                    .ring => |blocks| blocks.row(at, level, self.plane),
                };
                try self.loadRow(r, states);
                if (row.emitters != 0) self.emitter_count += @popCount(row.emitters);
                opaque_plane = opaque_plane and @reduce(.And, row.attenuation == @as(Levels, @splat(15)));
            }
            if (opaque_plane) self.sky_start = base;
        }
        self.loaded = true;
    }

    fn loadRow(self: *Engine, r: usize, states: @Vector(lanes, u16)) !void {
        self.work.loaded_rows += 1;
        const row = &self.rows[r];
        const block = &self.blocks[r];
        block.state = states;
        if (@reduce(.And, states == @as(@Vector(lanes, u16), @splat(states[0])))) {
            if (states[0] >= self.materials.len) return error.InvalidState;
            const material = self.materials[states[0]];
            row.attenuation = @splat(@max(@as(u8, material.opacity), 1));
            block.emission = @splat(material.emission);
            row.emitters = if (material.emission != 0) std.math.maxInt(u16) else 0;
            row.transparent = if (material.opacity == 0) std.math.maxInt(u16) else 0;
            row.shaped = if (material.shaped) std.math.maxInt(u16) else 0;
        } else {
            var materials: [lanes]u16 = undefined;
            for (block.state, &materials) |state, *material| {
                if (state >= self.materials.len) return error.InvalidState;
                material.* = @bitCast(self.materials[state]);
            }
            const values: @Vector(lanes, u16) = materials;
            const opacity: Levels = @intCast(values & @as(@Vector(lanes, u16), @splat(15)));
            row.attenuation = @max(@as(Levels, @splat(1)), opacity);
            block.emission = @intCast((values >> @splat(4)) & @as(@Vector(lanes, u16), @splat(15)));
            row.emitters = @bitCast(block.emission > @as(Levels, @splat(0)));
            row.transparent = @bitCast(opacity == @as(Levels, @splat(0)));
            row.shaped = @bitCast((values & @as(@Vector(lanes, u16), @splat(256))) != @as(@Vector(lanes, u16), @splat(0)));
        }
        self.prepareEdges(r);
    }

    /// Horizontal boundaries are opaque. All columns above the top boundary see the sky.
    pub fn relight(self: *Engine, skylight: bool) void {
        assert(self.highest == 0 and self.loaded);
        self.skylight = skylight;
        self.lit = true;
        self.work = .{ .loaded_rows = self.air_start - self.minimum };
        self.block_zero = self.emitter_count == 0;
        if (self.uniform_air) return;
        // Emitting rows wait until skylight propagation finishes.
        var emitting: usize = 0;
        var at = self.air_start;
        const bottom = if (self.block_zero) (if (skylight) self.sky_start else self.air_start) else self.minimum;
        while (at != bottom) {
            at -= 1;
            const row = &self.rows[at];
            if (!self.block_zero) {
                const emission = self.blocks[at].emission;
                const maximum = @reduce(.Max, emission);
                row.light[0] = emission;
                if (maximum > 1) {
                    self.sources[emitting] = @intCast(at);
                    emitting += 1;
                    self.work.seeded_rows += 1;
                }
            }
            if (!skylight or at < self.sky_start) continue;
            const adjacent = self.neighbours(at);
            const upstream = if (adjacent[5] != none) self.rows[adjacent[5]].sky_source else std.math.maxInt(u16);
            row.sky_source = self.directSource(at, upstream);
            row.light[1] = @select(u8, @as(@Vector(lanes, bool), @bitCast(row.sky_source)), @as(Levels, @splat(15)), @as(Levels, @splat(0)));
            if (row.sky_source != 0 and row.sky_source != std.math.maxInt(u16)) {
                self.seedSky(at, at, row.sky_source << 1);
                self.seedSky(at, at, row.sky_source >> 1);
            }
            if (adjacent[1] != none) {
                const next = &self.rows[adjacent[1]];
                const forward_source = row.sky_source >> (lanes - 1);
                const backward_source = next.sky_source & 1;
                if (forward_source != backward_source) {
                    if (forward_source != 0) {
                        self.seedSky(at, adjacent[1], 1);
                    } else {
                        self.seedSky(adjacent[1], at, @as(u16, 1) << (lanes - 1));
                    }
                }
            }
            if (adjacent[3] != none and row.sky_source != self.rows[adjacent[3]].sky_source) {
                self.seedSky(at, adjacent[3], row.sky_source);
                self.seedSky(adjacent[3], at, self.rows[adjacent[3]].sky_source);
            }
            if (adjacent[5] != none and upstream != row.sky_source) self.seedSky(adjacent[5], at, upstream);
            if (adjacent[5] == none) self.skyBoundary(at);
        }
        if (skylight) self.propagate(.sky);
        while (emitting != 0) {
            emitting -= 1;
            self.seedRow(.block, self.sources[emitting]);
        }
        self.propagate(.block);
    }

    inline fn directSource(self: *Engine, at: usize, upstream: u16) u16 {
        self.work.source_rows += 1;
        const row = &self.rows[at];
        var source = upstream & row.transparent;
        const above: u32 = if (row.boundary & 32 == 0 and at + self.plane < self.air_start) @intCast(at + self.plane) else none;
        var shapes = source & (row.shaped | (if (above != none) self.rows[above].shaped else 0));
        while (shapes != 0) {
            const x: u4 = @intCast(@ctz(shapes));
            shapes &= shapes - 1;
            self.work.shape_checks += 1;
            if (self.registry.blocked(if (above != none) self.blocks[above].state[x] else 0, self.blocks[at].state[x], .down)) source &= ~(@as(u16, 1) << x);
        }
        return source;
    }

    fn seedSky(self: *Engine, from: usize, to: usize, source: u16) void {
        if (to < self.sky_start) return;
        const target = &self.rows[to];
        const needed = source & ~target.sky_source;
        if (needed == 0) return;
        const transmitting: u16 = @bitCast(target.attenuation < @as(Levels, @splat(15)));
        if (needed & transmitting == 0) return;
        self.seedRow(.sky, from);
    }

    fn skyBoundary(self: *Engine, at: usize) void {
        assert(self.rows[at].boundary & 32 != 0 or at + self.plane >= self.air_start);
        const row = &self.rows[at];
        const old = row.light[1];
        const next = @as(Levels, @splat(15)) -| row.attenuation;
        var improved: u16 = @bitCast(next > old);
        var shapes = improved & row.shaped;
        while (shapes != 0) {
            const x: usize = @ctz(shapes);
            shapes &= shapes - 1;
            self.work.shape_checks += 1;
            if (self.registry.blocked(0, self.blocks[at].state[x], .down)) improved &= ~(@as(u16, 1) << @intCast(x));
        }
        if (improved == 0) return;
        const admitted = @select(u8, @as(@Vector(lanes, bool), @bitCast(improved)), next, @as(Levels, @splat(0)));
        row.light[1] = @max(old, admitted);
        const maximum = @reduce(.Max, admitted);
        if (maximum > 1) self.enqueue(@intCast(at), maximum, improved);
    }

    inline fn neighbours(self: *const Engine, index: usize) [6]u32 {
        const at: u32 = @intCast(index);
        const boundary = self.rows[index].boundary;
        return .{
            if (boundary & 1 != 0) none else at - 1,
            if (boundary & 2 != 0) none else at + 1,
            if (boundary & 4 != 0) none else at - self.stride,
            if (boundary & 8 != 0) none else at + self.stride,
            if (at >= self.minimum + self.plane) at - self.plane else none,
            if (boundary & 32 == 0 and at + self.plane < self.air_start) at + self.plane else none,
        };
    }

    fn seedRow(self: *Engine, comptime layer: Layer, row: usize) void {
        const value = self.rows[row].light[@backingInt(layer)];
        const maximum = @reduce(.Max, value);
        if (maximum > 1) self.enqueue(@intCast(row), maximum, @bitCast(value > @as(Levels, @splat(1))));
    }

    fn enqueue(self: *Engine, index: u32, level: u8, mask: u16) void {
        assert(level > 1 and level <= 15 and index < self.rows.len);
        assert(mask != 0);
        const link = &self.links[index];
        const pending = link.mask | mask;
        if (link.level >= level) {
            link.mask = pending;
            return;
        }
        if (link.level != 0) self.unlink(index);
        link.* = .{ .level = level, .next = self.heads[level], .mask = pending };
        if (link.next != none) self.links[link.next].previous = index;
        self.heads[level] = index;
        if (level > self.highest) self.highest = level;
    }

    fn unlink(self: *Engine, index: u32) void {
        const link = &self.links[index];
        assert(link.level > 1);
        if (link.previous == none) self.heads[link.level] = link.next else self.links[link.previous].next = link.next;
        if (link.next != none) self.links[link.next].previous = link.previous;
        link.* = .{};
    }

    fn propagate(self: *Engine, comptime layer: Layer) void {
        while (self.highest != 0) {
            const level = self.highest;
            const index = self.heads[level];
            if (index == none) {
                self.highest -= 1;
                continue;
            }
            const link = &self.links[index];
            assert(link.level == level);
            self.heads[level] = link.next;
            if (link.next != none) self.links[link.next].previous = none;
            const mask = link.mask;
            link.* = .{};
            const live = mask & @as(u16, @bitCast(self.rows[index].light[@backingInt(layer)] > @as(Levels, @splat(1))));
            if (live == 0) continue;
            self.work.propagated_rows += 1;
            const at: usize = index;
            const adjacent = self.neighbours(at);
            const row = &self.rows[at];
            const old = row.light[@backingInt(layer)];
            const value = horizontalIncrease(old, row.attenuation, row.blocked_horizontal);
            const changed: u16 = @bitCast(value > old);
            self.work.changed_cells += @popCount(changed);
            row.light[@backingInt(layer)] = value;
            const light = @select(u8, @as(@Vector(lanes, bool), @bitCast(live | changed)), value, @as(Levels, @splat(0)));
            if (adjacent[0] != none and light[0] > 1) {
                var edge: Levels = @splat(0);
                edge[lanes - 1] = light[0];
                self.spread(layer, at, adjacent[0], .west, edge);
            }
            if (adjacent[1] != none and light[lanes - 1] > 1) {
                var edge: Levels = @splat(0);
                edge[0] = light[lanes - 1];
                self.spread(layer, at, adjacent[1], .east, edge);
            }
            inline for (2..6) |direction| if (adjacent[direction] != none)
                self.spread(layer, at, adjacent[direction], @fromBackingInt(@intCast(direction)), light);
        }
        assert(std.mem.allEqual(u32, &self.heads, none));
    }

    inline fn prepareEdges(self: *Engine, at: usize) void {
        const row = &self.rows[at];
        row.blocked_horizontal = .{ 0, 0 };
        var pairs = (row.shaped | (row.shaped << 1)) & 0xfffe;
        while (pairs != 0) {
            const x: u4 = @intCast(@ctz(pairs));
            pairs &= pairs - 1;
            if (self.registry.blocked(self.blocks[at].state[x - 1], self.blocks[at].state[x], .east)) row.blocked_horizontal[1] |= @as(u16, 1) << x;
            if (self.registry.blocked(self.blocks[at].state[x], self.blocks[at].state[x - 1], .west)) row.blocked_horizontal[0] |= @as(u16, 1) << (x - 1);
            self.work.shape_checks += 2;
        }
    }

    fn spread(self: *Engine, comptime layer: Layer, from: usize, to: usize, comptime direction: Direction, source: Levels) void {
        if (layer == .sky and to < self.sky_start) return;
        self.work.candidate_rows += 1;
        const target = &self.rows[to];
        if (direction == .west or direction == .east) {
            const x = if (direction == .west) lanes - 1 else 0;
            const source_x = lanes - 1 - x;
            const next = source[x] -| target.attenuation[x];
            if (next <= target.light[@backingInt(layer)][x]) return;
            const mask = @as(u16, 1) << x;
            if ((self.rows[from].shaped & (@as(u16, 1) << source_x)) != 0 or (target.shaped & mask) != 0) {
                self.work.shape_checks += 1;
                if (self.registry.blocked(self.blocks[from].state[source_x], self.blocks[to].state[x], direction)) return;
            }
            self.work.changed_cells += 1;
            target.light[@backingInt(layer)][x] = next;
            if (next > 1) self.enqueue(@intCast(to), next, mask);
            return;
        }
        const old = target.light[@backingInt(layer)];
        const next = source -| target.attenuation;
        var improved: u16 = @bitCast(next > old);
        if (improved == 0) return;
        var bits = improved & (self.rows[from].shaped | target.shaped);
        while (bits != 0) {
            const x: usize = @ctz(bits);
            bits &= bits - 1;
            self.work.shape_checks += 1;
            if (self.registry.blocked(self.blocks[from].state[x], self.blocks[to].state[x], direction)) {
                improved &= ~(@as(u16, 1) << @intCast(x));
            }
        }
        if (improved == 0) return;
        self.work.changed_cells += @popCount(improved);
        const admitted = @select(u8, @as(@Vector(lanes, bool), @bitCast(improved)), next, @as(Levels, @splat(0)));
        target.light[@backingInt(layer)] = @max(admitted, old);
        const maximum = @reduce(.Max, admitted);
        if (maximum > 1) self.enqueue(@intCast(to), maximum, improved);
    }

    pub fn get(self: *const Engine, layer: Layer, index: usize) u4 {
        assert(self.lit and index < self.dimensions.volume() and index / lanes >= self.minimum);
        if (layer == .block and self.block_zero) return 0;
        if (layer == .sky and (!self.skylight or index / lanes < self.sky_start)) return 0;
        if (self.uniform_air or index / lanes >= self.air_start) return if (layer == .sky and self.skylight) 15 else 0;
        const values: [lanes]u8 = self.rows[index / lanes].light[@backingInt(layer)];
        return @intCast(values[index % lanes]);
    }

    pub fn blockState(self: *const Engine, index: usize) u16 {
        assert(self.loaded and index < self.dimensions.volume() and index / lanes >= self.minimum);
        if (self.uniform_air or index / lanes >= self.air_start) return 0;
        return self.blocks[index / lanes].state[index % lanes];
    }

    pub fn pack(self: *const Engine, layer: Layer, output: []u8) void {
        assert(self.lit and output.len == self.dimensions.volume() / 2);
        if (self.uniform_air or (layer == .block and self.block_zero) or (layer == .sky and !self.skylight)) {
            @memset(output, if (self.uniform_air and layer == .sky and self.skylight) 255 else 0);
            @memset(output[0 .. self.minimum * 8], 0);
            return;
        }
        const even = [8]i32{ 0, 2, 4, 6, 8, 10, 12, 14 };
        const odd = [8]i32{ 1, 3, 5, 7, 9, 11, 13, 15 };
        const begin = if (layer == .sky) self.sky_start else self.minimum;
        @memset(output[0 .. begin * 8], 0);
        @memset(output[self.air_start * 8 ..], if (layer == .sky) 255 else 0);
        for (begin..self.air_start) |index| {
            const value = self.rows[index].light[@backingInt(layer)];
            const low = @shuffle(u8, value, undefined, even);
            const high = @shuffle(u8, value, undefined, odd);
            output[index * 8 ..][0..8].* = low | (high << @splat(4));
        }
    }

    /// Null means the solve bounds do not prove a uniform section.
    pub fn sectionUniform(self: *const Engine, layer: Layer, section: [3]usize) ?u4 {
        assert(self.lit);
        assert(section[0] < self.dimensions.x / 16 and section[1] < self.dimensions.y / 16 and section[2] < self.dimensions.z / 16);
        if (section[1] * 16 * self.plane < self.minimum) return 0;
        if (layer == .block and self.block_zero) return 0;
        if (layer == .sky and !self.skylight) return 0;
        if (self.uniform_air) return if (layer == .sky and self.skylight) 15 else 0;
        if (section[1] * 16 * self.plane >= self.air_start) return if (layer == .sky) 15 else 0;
        if (layer == .sky and (section[1] + 1) * 16 * self.plane <= self.sky_start) return 0;
        return null;
    }

    pub fn sectionNonempty(self: *const Engine, layer: Layer, section: [3]usize) bool {
        assert(self.lit);
        assert(section[0] < self.dimensions.x / 16 and section[1] < self.dimensions.y / 16 and section[2] < self.dimensions.z / 16);
        if (section[1] * 16 * self.plane < self.minimum) return false;
        if (layer == .block and self.block_zero) return false;
        if (layer == .sky and !self.skylight) return false;
        if (self.uniform_air) return layer == .sky and self.skylight;
        if (section[1] * 16 * self.plane >= self.air_start) return layer == .sky;
        if (layer == .sky and (section[1] + 1) * 16 * self.plane <= self.sky_start) return false;
        const stride = self.dimensions.x / lanes;
        const plane = stride * self.dimensions.z;
        const column_x = section[0];
        const column_z = section[2] * 16;
        for (0..16) |y| for (0..16) |z| {
            const index = (section[1] * 16 + y) * plane + (column_z + z) * stride + column_x;
            if (layer == .sky and index < self.sky_start) continue;
            if (index >= self.air_start) {
                if (layer == .sky) return true;
                continue;
            }
            if (@reduce(.Or, self.rows[index].light[@backingInt(layer)] != @as(Levels, @splat(0)))) return true;
        };
        return false;
    }

    pub fn packSection(self: *const Engine, layer: Layer, section: [3]usize, output: *[2048]u8) void {
        assert(self.lit);
        assert(section[0] < self.dimensions.x / 16 and section[1] < self.dimensions.y / 16 and section[2] < self.dimensions.z / 16);
        if (section[1] * 16 * self.plane < self.minimum) {
            @memset(output, 0);
            return;
        }
        if (self.uniform_air or (layer == .block and self.block_zero) or (layer == .sky and !self.skylight)) {
            @memset(output, if (self.uniform_air and layer == .sky and self.skylight) 255 else 0);
            return;
        }
        if (section[1] * 16 * self.plane >= self.air_start) {
            @memset(output, if (layer == .sky) 255 else 0);
            return;
        }
        if (layer == .sky and (section[1] + 1) * 16 * self.plane <= self.sky_start) {
            @memset(output, 0);
            return;
        }
        const stride = self.dimensions.x / lanes;
        const plane = stride * self.dimensions.z;
        const even = [8]i32{ 0, 2, 4, 6, 8, 10, 12, 14 };
        const odd = [8]i32{ 1, 3, 5, 7, 9, 11, 13, 15 };
        const column_x = section[0];
        const column_z = section[2] * 16;
        for (0..16) |y| for (0..16) |z| {
            const index = (section[1] * 16 + y) * plane + (column_z + z) * stride + column_x;
            const value = if (layer == .sky and index < self.sky_start) @as(Levels, @splat(0)) else if (index >= self.air_start) @as(Levels, @splat(if (layer == .sky) 15 else 0)) else self.rows[index].light[@backingInt(layer)];
            output[(y * 16 + z) * 8 ..][0..8].* = @shuffle(u8, value, undefined, even) | (@shuffle(u8, value, undefined, odd) << @splat(4));
        };
    }
};

test "bounded lighting preserves visible values with hidden emitters and skylight above" {
    const states = [_]Properties{
        .{ .opacity = 0, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 15, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 1, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 0, .faces = .{ 1, 0, 1, 0, 1, 0 } },
        .{ .opacity = 0, .emission = 15, .faces = @splat(0) },
    };
    const registry: Registry = .{ .states = &states, .faces = 2, .occlusion = &.{ 0, 0, 0, 1 } };
    const dimensions: Dimensions = .{ .x = 48, .y = 96, .z = 48 };
    const Scene = struct {
        fn fill(blocks: []u16, offset: i32) void {
            for (blocks, 0..) |*state, index| {
                const x = offset + @as(i32, @intCast(index % 48));
                const z = index / 48 % 48;
                const y = index / (48 * 48);
                state.* = if (y % 16 == 14 and @mod(x, 19) == 0 and z % 7 == 0) 4 else if (y < 4 or (y == 72 and @mod(x, 13) != 0)) 1 else if (y < 60 and @mod(x, 17) < 3 and z % 11 < 3) 1 else if (y == 73 and @mod(x, 7) == 0) 2 else if (y % 16 == 4 and @mod(x, 11) == 0) 3 else 0;
            }
        }
    };
    const blocks = try std.testing.allocator.alloc(u16, dimensions.volume());
    defer std.testing.allocator.free(blocks);
    var full = try Engine.init(std.testing.allocator, dimensions, registry);
    defer full.deinit();
    var partial = try Engine.init(std.testing.allocator, dimensions, registry);
    defer partial.deinit();
    var actual: [2048]u8 = undefined;
    var expected: [2048]u8 = undefined;
    for ([_]bool{ false, true }) |sky| for (0..5) |floor| {
        for ([_]i32{ 0, 16, 32 }) |offset| {
            Scene.fill(blocks, offset);
            try partial.load(.{ .ring = .{ .states = blocks, .minimum_y = floor * 16 } });
            partial.relight(sky);
            try full.load(.{ .dense = blocks });
            full.relight(sky);
            for ([_]Layer{ .block, .sky }) |layer| for (floor + 1..6) |section| {
                partial.packSection(layer, .{ 1, section, 1 }, &actual);
                full.packSection(layer, .{ 1, section, 1 }, &expected);
                try std.testing.expectEqualSlices(u8, &expected, &actual);
            };
        }
    };
}

test "row scans agree with scalar paths for attenuation and occlusion" {
    var random: u64 = 20261028;
    for (0..256) |_| {
        var light: [lanes]u8 = undefined;
        var cost: [lanes]u8 = undefined;
        for (0..lanes) |x| {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            light[x] = if (random & 3 == 0) @intCast((random >> 2) & 15) else 0;
            cost[x] = @intCast(1 + (random >> 8) % 15);
        }
        const blocked: [2]u16 = .{ @truncate(random), @truncate(random >> 32) };
        var expected = light;
        for (0..lanes) |_| {
            for (0..lanes) |x| {
                if (x != 0 and blocked[1] & (@as(u16, 1) << @intCast(x)) == 0) expected[x] = @max(expected[x], expected[x - 1] -| cost[x]);
                if (x + 1 < lanes and blocked[0] & (@as(u16, 1) << @intCast(x)) == 0) expected[x] = @max(expected[x], expected[x + 1] -| cost[x]);
            }
        }
        try std.testing.expectEqual(expected, @as([lanes]u8, horizontalIncrease(light, cost, blocked)));
    }
}

test "SIMD propagation agrees with scalar fixed point across partial faces" {
    const allocator = std.testing.allocator;
    const states = [_]Properties{
        .{ .opacity = 0, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 15, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 14, .faces = @splat(0) },
        .{ .opacity = 1, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 0, .faces = .{ 1, 1, 1, 1, 2, 0 } },
        .{ .opacity = 0, .emission = 0, .faces = .{ 3, 3, 3, 3, 0, 2 } },
        .{ .opacity = 0, .emission = 0, .faces = .{ 1, 1, 1, 1, 0, 0 } },
        .{ .opacity = 0, .emission = 15, .faces = @splat(0) },
    };
    const faces = [_]u8{
        0, 0, 1, 0,
        0, 0, 1, 1,
        1, 1, 1, 1,
        0, 1, 1, 0,
    };
    const registry: Registry = .{ .states = &states, .faces = 4, .occlusion = &faces };
    const dimensions: Dimensions = .{ .x = 32, .y = 16, .z = 16 };
    var engine = try Engine.init(allocator, dimensions, registry);
    defer engine.deinit();
    const blocks = try allocator.alloc(u16, dimensions.volume());
    defer allocator.free(blocks);
    const expected = try allocator.alloc(u8, blocks.len);
    defer allocator.free(expected);
    const packed_light = try allocator.alloc(u8, blocks.len / 2);
    defer allocator.free(packed_light);
    var random: u64 = 20261027;
    for (0..states.len + 5) |map| {
        const edit = map -| states.len;
        for (blocks, 0..) |*state, at| {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            state.* = if (map < states.len) @intCast(map) else if (edit == 0) 0 else if (random % 32 < states.len) @intCast(random % 32) else 0;
            if (map >= states.len and at % dimensions.x == 15 and at / (dimensions.x * dimensions.z) == 8) state.* = if (edit % 2 == 0) 2 else 1;
        }
        try engine.load(if (map < states.len) .{ .uniform = @intCast(map) } else .{ .dense = blocks });
        engine.relight(edit != 3);
        for ([_]Layer{ .block, .sky }) |layer| {
            reference(dimensions, registry, blocks, layer, edit != 3, expected);
            engine.pack(layer, packed_light);
            for (expected, 0..) |value, index| {
                try std.testing.expectEqual(value, engine.get(layer, index));
                try std.testing.expectEqual(value, (packed_light[index / 2] >> @as(u3, @intCast(index % 2 * 4))) & 15);
            }
            var section_light: [2048]u8 = undefined;
            for (0..2) |section_x| {
                engine.packSection(layer, .{ section_x, 0, 0 }, &section_light);
                for (0..4096) |index| {
                    const global = ((index / 256) * dimensions.z + (index / 16) % 16) * dimensions.x + section_x * 16 + index % 16;
                    const actual = (section_light[index / 2] >> @as(u3, @intCast(index % 2 * 4))) & 15;
                    try std.testing.expectEqual(expected[global], actual);
                }
            }
        }
    }
}

test "implicit air and opaque planes read and pack as dense light does" {
    const allocator = std.testing.allocator;
    const states = [_]Properties{
        .{ .opacity = 0, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 15, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 15, .faces = @splat(0) },
    };
    const registry: Registry = .{ .states = &states, .faces = 1, .occlusion = &.{0} };
    const dimensions: Dimensions = .{ .x = 16, .y = 64, .z = 16 };
    var engine = try Engine.init(allocator, dimensions, registry);
    defer engine.deinit();
    const blocks = try allocator.alloc(u16, dimensions.volume());
    defer allocator.free(blocks);
    const expected = try allocator.alloc(u8, blocks.len);
    defer allocator.free(expected);
    const packed_levels = try allocator.alloc(u8, blocks.len / 2);
    defer allocator.free(packed_levels);
    for ([_]bool{ false, true }) |skylight| {
        for (0..4) |initial| {
            @memset(blocks, 0);
            if (initial == 1 or initial == 2) @memset(blocks[16 * 256 ..][0..256], 1);
            if (initial >= 2) blocks[8 * 256 + 8 * 16 + 8] = 2;
            for (0..5) |step| {
                switch (step) {
                    0 => {},
                    1 => blocks[16 * 256 + 8 * 16 + 8] = 0,
                    2 => blocks[8 * 256 + 8 * 16 + 8] = 2,
                    3 => blocks[16 * 256 + 8 * 16 + 8] = 1,
                    4 => blocks[8 * 256 + 8 * 16 + 8] = 0,
                    else => unreachable,
                }
                try engine.load(.{ .dense = blocks });
                engine.relight(skylight);
                for ([_]Layer{ .block, .sky }) |layer| {
                    reference(dimensions, registry, blocks, layer, skylight, expected);
                    engine.pack(layer, packed_levels);
                    for (expected, 0..) |value, index| {
                        try std.testing.expectEqual(value, engine.get(layer, index));
                        try std.testing.expectEqual(blocks[index], engine.blockState(index));
                        try std.testing.expectEqual(value, (packed_levels[index / 2] >> @as(u3, @intCast(index % 2 * 4))) & 15);
                    }
                    for (0..dimensions.y / 16) |section| {
                        var buffer: [2048]u8 = undefined;
                        engine.packSection(layer, .{ 0, section, 0 }, &buffer);
                        if (engine.sectionUniform(layer, .{ 0, section, 0 })) |level|
                            try std.testing.expect(std.mem.allEqual(u8, &buffer, @as(u8, level) * 17));
                        try std.testing.expectEqualSlices(u8, packed_levels[section * 2048 ..][0..2048], &buffer);
                        try std.testing.expectEqual(!std.mem.allEqual(u8, &buffer, 0), engine.sectionNonempty(layer, .{ 0, section, 0 }));
                    }
                }
            }
        }
    }
}

test "section descriptors match dense lighting without reading uniform backing storage" {
    const states = [_]Properties{
        .{ .opacity = 0, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 15, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 15, .faces = @splat(0) },
    };
    const registry: Registry = .{ .states = &states, .faces = 1, .occlusion = &.{0} };
    const dimensions: Dimensions = .{ .x = 32, .y = 64, .z = 32 };
    const dense = try std.testing.allocator.alloc(u16, dimensions.volume());
    defer std.testing.allocator.free(dense);
    const sparse = try std.testing.allocator.alloc(u16, dimensions.x * 32 * dimensions.z);
    defer std.testing.allocator.free(sparse);
    var actual = try Engine.init(std.testing.allocator, dimensions, registry);
    defer actual.deinit();
    var expected = try Engine.init(std.testing.allocator, dimensions, registry);
    defer expected.deinit();
    const mixed: [8]?u16 = .{ 1, null, 0, 2, null, 0, 1, 2 };
    for ([_]bool{ false, true }) |air| for ([_]bool{ false, true }) |sky| for ([_]usize{ 0, 16, 48 }) |minimum| {
        const uniforms: [8]?u16 = if (air) @splat(0) else mixed;
        @memset(sparse, std.math.maxInt(u16));
        for (dense, 0..) |*state, index| {
            const x = index % 32;
            const z = index / 32 % 32;
            const y = index / (32 * 32);
            const section = y / 16;
            if (section < 1 or section >= 3) {
                state.* = 0;
                continue;
            }
            const uniform = uniforms[(z / 16 * 2 + x / 16) * 2 + section - 1];
            state.* = uniform orelse @intCast((x + y + z) % 3);
            if (uniform == null) sparse[((y - 16) * 32 + z) * 32 + x] = state.*;
        }
        try actual.load(.{ .ring = .{ .states = sparse, .minimum_y = minimum, .sections = .{ .uniforms = &uniforms, .first = 1, .count = 2, .stride = 2 } } });
        actual.relight(sky);
        try expected.load(.{ .ring = .{ .states = dense, .minimum_y = minimum } });
        expected.relight(sky);
        try std.testing.expectEqual(expected.uniform_air, actual.uniform_air);
        for (minimum * 32 * 32..dimensions.volume()) |index| {
            try std.testing.expectEqual(expected.blockState(index), actual.blockState(index));
            try std.testing.expectEqual(expected.get(.block, index), actual.get(.block, index));
            try std.testing.expectEqual(expected.get(.sky, index), actual.get(.sky, index));
        }
    };
}

test {
    _ = patch;
}

test "an engine whose rules change lights by the new rules as a fresh engine does" {
    const bright = [_]Properties{
        .{ .opacity = 0, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 15, .emission = 0, .faces = @splat(0) },
        .{ .opacity = 0, .emission = 15, .faces = @splat(0) },
    };
    var dim = bright;
    dim[1].opacity = 2;
    dim[2].emission = 7;
    const dimensions: Dimensions = .{ .x = 48, .y = 32, .z = 48 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const blocks = try allocator.alloc(u16, dimensions.volume());
    for (blocks, 0..) |*state, index| {
        const x = index % 48;
        const y = index / (48 * 48);
        const z = index / 48 % 48;
        state.* = if (x == 20 and y == 12 and z == 20) 2 else if (y < 8 or (x == 24 and y < 20)) 1 else 0;
    }
    var engine = try Engine.init(allocator, dimensions, .{ .states = &bright, .faces = 1, .occlusion = &.{0} });
    try engine.load(.{ .dense = blocks });
    engine.relight(true);
    try engine.changeRegistry(.{ .states = &dim, .faces = 1, .occlusion = &.{0} });
    try engine.load(.{ .dense = blocks });
    engine.relight(true);
    var fresh = try Engine.init(allocator, dimensions, .{ .states = &dim, .faces = 1, .occlusion = &.{0} });
    try fresh.load(.{ .dense = blocks });
    fresh.relight(true);
    for ([_]Layer{ .block, .sky }) |layer| for (0..blocks.len) |index| {
        try std.testing.expectEqual(fresh.get(layer, index), engine.get(layer, index));
    };
    try std.testing.expectEqual(@as(u4, 7), engine.get(.block, (12 * 48 + 20) * 48 + 20));
    try std.testing.expectError(error.InvalidRegistry, engine.changeRegistry(.{ .states = dim[0..2], .faces = 1, .occlusion = &.{0} }));
}

test {
    _ = world_light;
    _ = section_views;
}
