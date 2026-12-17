//! Collision shapes grouped by the space they cover, as Shapes.joinIsNotEmpty with NOT_SAME
//! compares them. Two states share a class when their collision shapes with no entity cover the
//! same space at every position, which is when ServerLevel.sendBlockUpdated leaves paths alone.

const std = @import("std");
const game_data = @import("game_data");

const physics = game_data.physics;
const Boxes = physics.Boxes;
const assert = std.debug.assert;

/// The class of every state without a collision shape.
pub const empty: u16 = 0;

/// The most boxes one shape holds, which bounds the grid two shapes are compared on.
const boxes_max = 32;

/// BlockState.getCollisionShape with no entity (CollisionContext.empty): scaffolding is stable,
/// since the empty context counts as above every block, and powder snow has no shape.
pub fn contextFreeBoxes(state: u16, x: i32, z: i32) game_data.physics.Boxes {
    const registry = game_data.registry;
    const scaffolding = registry.block_state_to_block[registry.block_scaffolding_default_state];
    if (registry.block_state_to_block[state] == scaffolding) return game_data.physics.spawnCollision(state, x, -1, z);
    return game_data.physics.spawnCollision(state, x, 0, z);
}

/// Fills each state's class. The build runs it (`fixed_states.derive`): it compares shapes that
/// share bounds cell by cell.
/// Shapes and classes are numbered in the order their first state comes.
pub fn classify(allocator: std.mem.Allocator, classes: []u16) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // Each state with a shape: its box list, the bounds that list has, and how it moves.
    const Shaped = struct { state: u16, boxes: Boxes, bounds: [6]u64, limits: [2]u32, list: u32 = 0, shape: u32 = 0 };
    var shaped: std.ArrayList(Shaped) = .empty;
    for (classes, 0..) |*class, index| {
        const state: u16 = @intCast(index);
        var boxes = contextFreeBoxes(state, 0, 0);
        boxes.translation = @splat(0);
        if (boxes.count == 0) {
            class.* = empty;
            continue;
        }
        if (boxes.count > boxes_max) return error.ShapeTooComplex;
        const limits = physics.offsetLimits(state);
        try shaped.append(scratch, .{ .state = state, .boxes = boxes, .bounds = boundsKey(boxes), .limits = .{ @bitCast(limits[0]), @bitCast(limits[1]) } });
    }
    const all = shaped.items;
    // Distinct box lists, by where they start in the box table: a state's list is the first state
    // with the same start.
    const by_list = try scratch.alloc(u32, all.len);
    for (by_list, 0..) |*at, index| at.* = @intCast(index);
    // Ties by index, as a stable sort of the indices in order keeps them.
    std.sort.pdq(u32, by_list, all, struct {
        fn before(items: []const Shaped, a: u32, b: u32) bool {
            if (items[a].boxes.offset != items[b].boxes.offset) return items[a].boxes.offset < items[b].boxes.offset;
            return a < b;
        }
    }.before);
    for (by_list, 0..) |at, position| all[at].list = if (position > 0 and all[by_list[position - 1]].boxes.offset == all[at].boxes.offset) all[by_list[position - 1]].list else at;
    // Lists by their bounds, so a list is compared only with those of the same bounds: each group
    // keeps a chain of the shapes found in it, as their first lists came.
    const firsts = try scratch.alloc(u32, all.len);
    var list_count: usize = 0;
    for (all, 0..) |item, at| if (item.list == at) {
        firsts[list_count] = @intCast(at);
        list_count += 1;
    };
    const by_bounds = try scratch.dupe(u32, firsts[0..list_count]);
    // Ties by index: the firsts came in order.
    std.sort.pdq(u32, by_bounds, all, struct {
        fn before(items: []const Shaped, a: u32, b: u32) bool {
            return switch (std.mem.order(u64, &items[a].bounds, &items[b].bounds)) {
                .lt => true,
                .gt => false,
                .eq => a < b,
            };
        }
    }.before);
    const group_of = try scratch.alloc(u32, all.len);
    var groups: u32 = 0;
    for (by_bounds, 0..) |at, position| {
        if (position == 0 or !std.mem.eql(u64, &all[by_bounds[position - 1]].bounds, &all[at].bounds)) groups += 1;
        group_of[at] = groups - 1;
    }
    const heads = try scratch.alloc(?u32, groups);
    @memset(heads, null);
    var representatives: std.ArrayList(struct { boxes: Boxes, next: ?u32 }) = .empty;
    for (firsts[0..list_count]) |at| {
        const group = group_of[at];
        var found: ?u32 = null;
        var candidate = heads[group];
        while (candidate) |shape| : (candidate = representatives.items[shape].next) {
            if (sameSpace(representatives.items[shape].boxes, all[at].boxes)) {
                found = shape;
                break;
            }
        }
        all[at].shape = found orelse made: {
            const shape: u32 = @intCast(representatives.items.len);
            try representatives.append(scratch, .{ .boxes = all[at].boxes, .next = heads[group] });
            heads[group] = shape;
            break :made shape;
        };
    }
    for (all) |*item| item.shape = all[item.list].shape;
    // A state's class is its shape and how that shape moves with position, numbered as each first
    // comes: sorted by class, each class takes the first state of it, and those firsts in order.
    const Key = struct {
        fn of(item: Shaped) [3]u32 {
            return .{ item.shape, item.limits[0], item.limits[1] };
        }
    };
    const by_class = try scratch.alloc(u32, all.len);
    for (by_class, 0..) |*at, index| at.* = @intCast(index);
    // Ties by index, as a stable sort of the indices in order keeps them.
    std.sort.pdq(u32, by_class, all, struct {
        fn before(items: []const Shaped, a: u32, b: u32) bool {
            return switch (std.mem.order(u32, &Key.of(items[a]), &Key.of(items[b]))) {
                .lt => true,
                .gt => false,
                .eq => a < b,
            };
        }
    }.before);
    const first_of = try scratch.alloc(u32, all.len);
    for (by_class, 0..) |at, position| first_of[at] = if (position > 0 and std.mem.eql(u32, &Key.of(all[by_class[position - 1]]), &Key.of(all[at]))) first_of[by_class[position - 1]] else at;
    const number = try scratch.alloc(u16, all.len);
    var class_count: u32 = 1;
    for (all, 0..) |item, at| {
        if (first_of[at] == at) {
            if (class_count > std.math.maxInt(u16)) return error.TooManyShapeClasses;
            number[at] = @intCast(class_count);
            class_count += 1;
        }
        classes[item.state] = number[first_of[at]];
    }
}

fn boundsKey(boxes: Boxes) [6]u64 {
    var bounds: [6]f64 = .{ std.math.inf(f64), std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
    for (0..boxes.count) |index| {
        const box = boxes.get(index);
        for (0..3) |axis| {
            bounds[axis] = @min(bounds[axis], box[axis]);
            bounds[axis + 3] = @max(bounds[axis + 3], box[axis + 3]);
        }
    }
    var key: [6]u64 = undefined;
    for (bounds, &key) |value, *bits| bits.* = @bitCast(value);
    return key;
}

/// Whether two box lists cover the same space: on the grid of every coordinate either names,
/// each cell is inside both or neither.
fn sameSpace(a: Boxes, b: Boxes) bool {
    assert(a.count <= boxes_max and b.count <= boxes_max);
    if (a.offset == b.offset and a.count == b.count) return true;
    var grid: [3][4 * boxes_max]f64 = undefined;
    var lengths: [3]usize = .{ 0, 0, 0 };
    for (0..3) |axis| {
        for ([_]Boxes{ a, b }) |boxes| for (0..boxes.count) |index| {
            const box = boxes.get(index);
            grid[axis][lengths[axis]] = box[axis];
            grid[axis][lengths[axis] + 1] = box[axis + 3];
            lengths[axis] += 2;
        };
        const values = grid[axis][0..lengths[axis]];
        std.sort.insertion(f64, values, {}, std.sort.asc(f64));
        var unique: usize = 0;
        for (values) |value| {
            if (unique > 0 and values[unique - 1] == value) continue;
            values[unique] = value;
            unique += 1;
        }
        lengths[axis] = unique;
    }
    for (0..lengths[0] - 1) |i| for (0..lengths[1] - 1) |j| for (0..lengths[2] - 1) |k| {
        const middle: [3]f64 = .{ (grid[0][i] + grid[0][i + 1]) / 2, (grid[1][j] + grid[1][j + 1]) / 2, (grid[2][k] + grid[2][k + 1]) / 2 };
        if (covers(a, middle) != covers(b, middle)) return false;
    };
    return true;
}

fn covers(boxes: Boxes, point: [3]f64) bool {
    for (0..boxes.count) |index| {
        const box = boxes.get(index);
        if (point[0] > box[0] and point[0] < box[3] and point[1] > box[1] and point[1] < box[4] and point[2] > box[2] and point[2] < box[5]) return true;
    }
    return false;
}
