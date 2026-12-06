//! Level.clip: the first block shape or fluid a segment meets, as BlockGetter.clip walks the cells
//! it crosses with ClipContext's shapes, VoxelShape.clip in each, and AABB.clip's arithmetic for
//! where it enters, so the point is vanilla's to the bit. Every trace through the world goes
//! through here: looks and items with outlines, projectiles and sight with collision shapes, and
//! a fall with the blocks that end it.

const std = @import("std");
const game_data = @import("game_data");
const mth = @import("mth.zig");
const body = @import("body.zig");

const assert = std.debug.assert;

/// ClipContext.Block: the shape each block gives a clip.
pub const Block = enum {
    /// Its collision shape, for the entity of the clip's context.
    collider,
    /// Its outline, as a look picks.
    outline,
    /// A whole block for those that end a fall, none for the rest.
    fall_damage_resetting,
};

/// ClipContext.Fluid: the fluids a clip meets besides the shapes.
pub const Fluids = enum { none, source_only, any, water };

/// Direction, in vanilla's order.
pub const Face = enum(u3) {
    down,
    up,
    north,
    south,
    west,
    east,

    pub fn opposite(self: Face) Face {
        return switch (self) {
            .down => .up,
            .up => .down,
            .north => .south,
            .south => .north,
            .west => .east,
            .east => .west,
        };
    }
};

/// BlockHitResult of a hit: where the segment met the shape, the block, the face it entered
/// through, and whether it started inside the shape.
pub const Hit = struct { location: [3]f64, cell: [3]i32, face: Face, inside: bool };

/// BlockGetter.clip from `from` to `to` through the shapes of `block` and the `fluids`, for the
/// entity `context` names, or null for ClipContext's miss.
pub fn clip(level: *const body.Level, from: [3]f64, to: [3]f64, block: Block, fluids: Fluids, context: body.Context) !?Hit {
    if (std.mem.eql(u64, @ptrCast(&from), @ptrCast(&to))) return null;
    var walk: Walk = .init(from, to);
    // Against colliders alone, cells in sections that hold nothing with a shape are passed
    // unread, and a path through none of those is clear: every cell it crosses, and one more each
    // way for an end on a boundary.
    const grid: ?*body.Grid = if (block == .collider and fluids == .none and level.grid != null) grid: {
        const first = walk.cell;
        const last: [3]i32 = .{ mth.floor(walk.end[0]), mth.floor(walk.end[1]), mth.floor(walk.end[2]) };
        const low: [3]i32 = .{ @min(first[0], last[0]) - 1, @min(first[1], last[1]) - 1, @min(first[2], last[2]) - 1 };
        const high: [3]i32 = .{ @max(first[0], last[0]) + 1, @max(first[1], last[1]) + 1, @max(first[2], last[2]) + 1 };
        const holding = level.gridHolding(low, high) orelse break :grid null;
        if (holding.shapeless(low, high)) return null;
        break :grid holding;
    } else null;
    // In debug builds, each cell is checked to lie where `axisCells` says the walk goes.
    const bounds: [3][2]i32 = if (verify_cells) .{ axisCells(from[0], to[0]), axisCells(from[1], to[1]), axisCells(from[2], to[2]) } else undefined;
    var found: Hit = undefined;
    var cell = walk.cell;
    while (true) {
        if (verify_cells) for (cell, bounds) |at, range| assert(at >= range[0] and at <= range[1]);
        const passed = if (grid) |held| held.clear(cell, level.blocks) else false;
        if (!passed and try visit(level, from, to, cell, block, fluids, context, &found)) return found;
        cell = walk.next() orelse return null;
    }
}

const verify_cells = @import("builtin").mode == .debug;

/// BlockGetter.traverseBlocks' walk: from a start pulled 1e-7 back from the end to an end pulled
/// 1e-7 back from the start, the cells in the order it crosses them.
const Walk = struct {
    end: [3]f64,
    cell: [3]i32,
    axes: [3]Axis,

    fn init(from: [3]f64, to: [3]f64) Walk {
        const start: [3]f64 = .{ lerp(-1.0e-7, from[0], to[0]), lerp(-1.0e-7, from[1], to[1]), lerp(-1.0e-7, from[2], to[2]) };
        const end: [3]f64 = .{ lerp(-1.0e-7, to[0], from[0]), lerp(-1.0e-7, to[1], from[1]), lerp(-1.0e-7, to[2], from[2]) };
        return .{
            .end = end,
            .cell = .{ mth.floor(start[0]), mth.floor(start[1]), mth.floor(start[2]) },
            .axes = .{ .of(start[0], end[0]), .of(start[1], end[1]), .of(start[2], end[2]) },
        };
    }

    /// The cell after the last, none past the end.
    fn next(self: *Walk) ?[3]i32 {
        const axes = &self.axes;
        if (!(axes[0].next <= 1.0 or axes[1].next <= 1.0 or axes[2].next <= 1.0)) return null;
        const axis: usize = if (axes[0].next < axes[1].next)
            (if (axes[0].next < axes[2].next) 0 else 2)
        else if (axes[1].next < axes[2].next) 1 else 2;
        self.cell[axis] += axes[axis].step;
        axes[axis].next += axes[axis].increment;
        return self.cell;
    }
};

/// One axis of traverseBlocks' walk: which way it steps, how much of the path a cell takes, and
/// how far along it the next step is due.
const Axis = struct {
    step: i32,
    increment: f64,
    next: f64,

    fn of(start: f64, end: f64) Axis {
        const span = end - start;
        const step: i32 = if (span > 0) 1 else if (span < 0) -1 else 0;
        const increment = if (step == 0) std.math.floatMax(f64) else @as(f64, @floatFromInt(step)) / span;
        const fraction = start - @floor(start);
        return .{ .step = step, .increment = increment, .next = increment * (if (step > 0) 1.0 - fraction else fraction) };
    }
};

/// Along one axis, the lowest and highest cells a clip from `from` to `to` passes. The walk steps
/// each axis on its own, every time that axis is next due within the path, whatever the others
/// do, so counting those steps here with the same arithmetic gives the cells exactly.
pub fn axisCells(from: f64, to: f64) [2]i32 {
    const start = lerp(-1.0e-7, from, to);
    const first = mth.floor(start);
    var axis: Axis = .of(start, lerp(-1.0e-7, to, from));
    var last = first;
    while (axis.next <= 1.0) : (axis.next += axis.increment) last += axis.step;
    return .{ @min(first, last), @max(first, last) };
}

/// BlockGetter.clip's visitor for a cell: the nearer of the block's shape and its fluid's, into
/// `found`, and whether there is one. Most cells meet neither, so no optional is copied out for
/// them, which costs a stalled store forward on every cell.
fn visit(level: *const body.Level, from: [3]f64, to: [3]f64, cell: [3]i32, block: Block, fluids: Fluids, context: body.Context, found: *Hit) !bool {
    const state = try level.state(cell[0], cell[1], cell[2]);
    const hit = try shapeHit(level, from, to, cell, state, block, context);
    if (fluids == .none) {
        found.* = hit orelse return false;
        return true;
    }
    const nearest = nearer(from, to, cell, state, fluids, hit) orelse return false;
    found.* = nearest;
    return true;
}

/// The nearer of a cell's shape hit and its fluid's, as the visitor picks.
fn nearer(from: [3]f64, to: [3]f64, cell: [3]i32, state: u16, fluids: Fluids, hit: ?Hit) ?Hit {
    const physics = game_data.physics.get(state);
    const picks = switch (fluids) {
        .none => false,
        .source_only => physics.fluid != .none and physics.amount == 8 and !physics.falling,
        .any => physics.fluid != .none,
        .water => physics.fluid == .water,
    };
    const fluid = if (picks) fluid: {
        // FlowingFluid.getShape keeps one shape a state, as tall as the first it was asked for
        // stood: a fluid open to the air, its own height, which every clip then traces.
        const box: body.Box = .{ .min = .{ 0, 0, 0 }, .max = .{ 1, physics.height(), 1 } };
        break :fluid shapeClip(from, to, cell, &.{box});
    } else null;
    const block_distance = if (hit) |found| distanceSquared(from, found.location) else std.math.floatMax(f64);
    const fluid_distance = if (fluid) |found| distanceSquared(from, found.location) else std.math.floatMax(f64);
    return if (block_distance <= fluid_distance) hit else fluid;
}

/// Where the segment meets the cell's shape of `block`. Most cells a clip crosses have none, so
/// those are passed before any room for boxes is made, which release builds would fill.
fn shapeHit(level: *const body.Level, from: [3]f64, to: [3]f64, cell: [3]i32, state: u16, block: Block, context: body.Context) !?Hit {
    switch (block) {
        .outline => {
            if (game_data.physics.outline(state, cell[0], cell[2]).count == 0) return null;
            var boxes: [box_capacity]body.Box = undefined;
            return shapeClip(from, to, cell, outlineOf(state, cell, &boxes));
        },
        .collider => {
            if (!level.blocks.mayCollide(state)) return null;
            const found = body.collisionBoxes(level, state, cell[0], cell[1], cell[2], context);
            if (found.count == 0) return null;
            var boxes: [box_capacity]body.Box = undefined;
            return shapeClip(from, to, cell, colliderFrom(found, cell, &boxes));
        },
        .fall_damage_resetting => return if (level.blocks.get(state).flags.fall_damage_resetting) shapeClip(from, to, cell, whole[0..]) else null,
    }
}

/// The most boxes a block's shape has.
const box_capacity = 32;

const whole = [1]body.Box{.{ .min = .{ 0, 0, 0 }, .max = .{ 1, 1, 1 } }};

/// A state's collision shape for the entity, as boxes within its cell.
fn colliderFrom(boxes: game_data.physics.Boxes, cell: [3]i32, output: *[box_capacity]body.Box) []const body.Box {
    assert(boxes.count <= output.len);
    const shape: body.Shape = .{ .boxes = boxes, .x = cell[0], .y = cell[1], .z = cell[2] };
    const origin: [3]f64 = .{ @floatFromInt(cell[0]), @floatFromInt(cell[1]), @floatFromInt(cell[2]) };
    for (output[0..boxes.count], 0..) |*box, index| {
        const placed = shape.get(index);
        box.* = .{ .min = .{ placed.min[0] - origin[0], placed.min[1] - origin[1], placed.min[2] - origin[2] }, .max = .{ placed.max[0] - origin[0], placed.max[1] - origin[1], placed.max[2] - origin[2] } };
    }
    return output[0..boxes.count];
}

/// A state's outline shape as boxes within its cell.
fn outlineOf(state: u16, cell: [3]i32, output: *[box_capacity]body.Box) []const body.Box {
    const outline = game_data.physics.outline(state, cell[0], cell[2]);
    assert(outline.count <= output.len);
    const count = outline.count;
    for (output[0..count], 0..) |*box, index| {
        const value = outline.get(index);
        box.* = .{ .min = .{ value[0], value[1], value[2] }, .max = .{ value[3], value[4], value[5] } };
    }
    return output[0..count];
}

/// VoxelShape.clip of a shape whose boxes lie within the cell: a hit just past the start when
/// that is inside the shape, or where AABB.clip enters it first.
fn shapeClip(from: [3]f64, to: [3]f64, cell: [3]i32, boxes: []const body.Box) ?Hit {
    if (boxes.len == 0) return null;
    const delta: [3]f64 = .{ to[0] - from[0], to[1] - from[1], to[2] - from[2] };
    if (delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2] < 1.0e-7) return null;
    const origin: [3]f64 = .{ @floatFromInt(cell[0]), @floatFromInt(cell[1]), @floatFromInt(cell[2]) };
    const probe: [3]f64 = .{ from[0] + delta[0] * 0.001, from[1] + delta[1] * 0.001, from[2] + delta[2] * 0.001 };
    for (boxes) |box| {
        const inside = for (0..3) |axis| {
            const at = probe[axis] - origin[axis];
            if (!(at >= box.min[axis] and at < box.max[axis])) break false;
        } else true;
        if (inside) return .{ .location = probe, .cell = cell, .face = nearestFace(delta).opposite(), .inside = true };
    }
    // AABB.clip: the least time over every box's faces facing the segment.
    var time: f64 = 1.0;
    var face: ?Face = null;
    for (boxes) |relative| {
        const box: body.Box = .{ .min = .{ origin[0] + relative.min[0], origin[1] + relative.min[1], origin[2] + relative.min[2] }, .max = .{ origin[0] + relative.max[0], origin[1] + relative.max[1], origin[2] + relative.max[2] } };
        face = facing(box, from, delta, &time, face);
    }
    const entered = face orelse return null;
    return .{ .location = .{ from[0] + time * delta[0], from[1] + time * delta[1], from[2] + time * delta[2] }, .cell = cell, .face = entered, .inside = false };
}

/// AABB.clip: how far along the segment, as a fraction, it first enters the box through a face it
/// moves toward; none where it misses or starts inside.
pub fn boxClip(box: body.Box, from: [3]f64, to: [3]f64) ?f64 {
    const delta: [3]f64 = .{ to[0] - from[0], to[1] - from[1], to[2] - from[2] };
    var time: f64 = 1.0;
    _ = facing(box, from, delta, &time, null) orelse return null;
    return time;
}

/// AABB.getDirection: each face the segment moves toward, tried as AABB.clipPoint tries it.
fn facing(box: body.Box, from: [3]f64, delta: [3]f64, time: *f64, found: ?Face) ?Face {
    var face = found;
    if (delta[0] > 1.0e-7) {
        face = clipPoint(time, face, delta, 0, box.min[0], box, .west, from);
    } else if (delta[0] < -1.0e-7) face = clipPoint(time, face, delta, 0, box.max[0], box, .east, from);
    if (delta[1] > 1.0e-7) {
        face = clipPoint(time, face, delta, 1, box.min[1], box, .down, from);
    } else if (delta[1] < -1.0e-7) face = clipPoint(time, face, delta, 1, box.max[1], box, .up, from);
    if (delta[2] > 1.0e-7) {
        face = clipPoint(time, face, delta, 2, box.min[2], box, .north, from);
    } else if (delta[2] < -1.0e-7) face = clipPoint(time, face, delta, 2, box.max[2], box, .south, from);
    return face;
}

/// AABB.clipPoint: where the segment crosses the plane of a face, if sooner than any yet and on
/// the face, within 1e-7.
fn clipPoint(time: *f64, found: ?Face, delta: [3]f64, axis: usize, plane: f64, box: body.Box, face: Face, from: [3]f64) ?Face {
    const a = (axis + 1) % 3;
    const b = (axis + 2) % 3;
    const at = (plane - from[axis]) / delta[axis];
    const along_a = from[a] + at * delta[a];
    const along_b = from[b] + at * delta[b];
    if (0.0 < at and at < time.* and box.min[a] - 1.0e-7 < along_a and along_a < box.max[a] + 1.0e-7 and box.min[b] - 1.0e-7 < along_b and along_b < box.max[b] + 1.0e-7) {
        time.* = at;
        return face;
    }
    return found;
}

/// Direction.getApproximateNearest: the direction whose normal is nearest, the first of equals.
fn nearestFace(vector: [3]f64) Face {
    const faces = [_]struct { face: Face, normal: [3]f64 }{
        .{ .face = .down, .normal = .{ 0, -1, 0 } },
        .{ .face = .up, .normal = .{ 0, 1, 0 } },
        .{ .face = .north, .normal = .{ 0, 0, -1 } },
        .{ .face = .south, .normal = .{ 0, 0, 1 } },
        .{ .face = .west, .normal = .{ -1, 0, 0 } },
        .{ .face = .east, .normal = .{ 1, 0, 0 } },
    };
    var best: Face = .north;
    var best_dot = -std.math.floatMax(f32);
    for (faces) |each| {
        const dot: f32 = @floatCast(vector[0] * each.normal[0] + vector[1] * each.normal[1] + vector[2] * each.normal[2]);
        if (dot > best_dot) {
            best_dot = dot;
            best = each.face;
        }
    }
    return best;
}

fn distanceSquared(a: [3]f64, b: [3]f64) f64 {
    return (b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]) + (b[2] - a[2]) * (b[2] - a[2]);
}

/// Mth.lerp: from start toward end by delta.
fn lerp(delta: f64, start: f64, end: f64) f64 {
    return start + delta * (end - start);
}

test "the cells a walk crosses lie where axisCells says, to its ends" {
    var prng: std.Random.DefaultPrng = .init(0x636c6970);
    const random = prng.random();
    for (0..200_000) |round| {
        var from: [3]f64 = undefined;
        var to: [3]f64 = undefined;
        for (&from, &to) |*a, *b| {
            // Some on cell boundaries and some along one plane, where the pulls back matter.
            a.* = switch (round % 4) {
                0 => @floatFromInt(random.intRangeAtMost(i32, -20, 20)),
                else => (random.float(f64) - 0.5) * 40,
            };
            b.* = switch (round % 5) {
                0 => a.*,
                1 => @floatFromInt(random.intRangeAtMost(i32, -20, 20)),
                else => (random.float(f64) - 0.5) * 40,
            };
        }
        if (std.mem.eql(f64, &from, &to)) continue;
        var walk: Walk = .init(from, to);
        var low = walk.cell;
        var high = walk.cell;
        while (walk.next()) |cell| for (0..3) |axis| {
            low[axis] = @min(low[axis], cell[axis]);
            high[axis] = @max(high[axis], cell[axis]);
        };
        for (0..3) |axis| {
            const range = axisCells(from[axis], to[axis]);
            try std.testing.expectEqual(low[axis], range[0]);
            try std.testing.expectEqual(high[axis], range[1]);
        }
    }
}
