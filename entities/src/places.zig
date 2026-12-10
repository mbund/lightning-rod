//! Where entities are and which of them tick: the space every entity of every kind has a place
//! in, and the tick order of those in ticking columns, kept together as entities come, move and
//! go, and as columns start and stop ticking. As vanilla's entity sections and entity list go
//! together: an entity moving into a column that does not tick stops at once, and one coming
//! back, or in a column that starts ticking, joins the order at the end.

const std = @import("std");
const pool_module = @import("pool.zig");
const space_module = @import("space.zig");
const order_module = @import("order.zig");
const directory_module = @import("directory.zig");
const kind_table = @import("kind_table.zig");

pub const Id = u64;
pub const Column = space_module.Column;
pub const Space = space_module.Space;
pub const Shape = space_module.Shape;
pub const Kinds = space_module.Kinds;
pub const Order = order_module.Order;

/// Whether a column's entities are in the tick order, and whether they take their turns.
pub const Reach = enum { out, ordered, simulated };

pub const Reaching = struct {
    context: *anyopaque,
    function: *const fn (*anyopaque, Column) Reach,
};

/// Told of an entity that stopped ticking, as its column did or it moved out of one that ticks.
pub const Stopped = struct {
    context: *anyopaque,
    function: *const fn (*anyopaque, Id) void,
};

pub const Places = struct {
    space: Space,
    order: Order,
    /// A column's entities, sorted to join the order.
    starting: pool_module.Array(space_module.Entry),
    /// Told when entities of their kinds stop.
    stopped: [max_watchers]Watcher = undefined,
    stopped_count: usize = 0,
    /// How far columns are reached, every one simulated without.
    reaching: ?Reaching = null,
    /// While a column's entities come into memory: they join once all are there, in their order.
    arriving: bool = false,
    /// The kinds whose entities join and leave the tick order as their columns start and stop
    /// ticking. Kinds that keep their own turns, as projectiles do, and subjects that only are
    /// somewhere, as players are, are not among them.
    following: Kinds = .all,

    const max_watchers = 8;
    const Watcher = struct { kinds: Kinds, hook: Stopped };

    /// Tells `hook` of every entity of the kinds that stops ticking.
    pub fn watchStopping(self: *Places, kinds: Kinds, hook: Stopped) !void {
        if (self.stopped_count == max_watchers) return error.TooManyWatchers;
        self.stopped[self.stopped_count] = .{ .kinds = kinds, .hook = hook };
        self.stopped_count += 1;
    }

    pub fn init(allocator: std.mem.Allocator, pool: *pool_module.Pool, directory: *directory_module.Directory) !Places {
        return .{
            .space = try .init(allocator, pool, directory),
            .order = try .init(allocator, pool, directory),
            .starting = try .init(allocator, pool),
        };
    }

    fn reach(self: *const Places, column: Column) Reach {
        const reaching = self.reaching orelse return .simulated;
        return reaching.function(reaching.context, column);
    }

    /// Whether a column's entities take their turns.
    pub fn ticks(self: *const Places, column: Column) bool {
        return self.reach(column) == .simulated;
    }

    /// A new entity, or one come into memory: placed, and in an ordered column it has a place from
    /// the next tick on.
    pub fn insert(self: *Places, entity: Id, world: u32, position: [3]f64, shape: Shape) !void {
        try self.space.insert(entity, world, position, shape);
        if (!self.arriving) try self.settle(self.space.directory.slotOf(entity).?, self.reach(space_module.columnOf(world, position)));
    }

    /// An entity moved. Out of the ordered columns it leaves the order, and back in one it joins
    /// last. Where columns are not simulated its turns are passed over.
    pub fn moveById(self: *Places, entity: Id, world: u32, position: [3]f64) !void {
        return self.move(self.space.directory.slotOf(entity) orelse return error.NotPlaced, world, position);
    }

    /// As `move`, for the entity in a slot: found without its id.
    pub fn move(self: *Places, slot: u32, world: u32, position: [3]f64) !void {
        const entry = self.space.directory.entry(slot);
        if (entry.space_column == directory_module.none) return error.NotPlaced;
        const was = self.space.data(entry.space_column).column;
        try self.space.move(slot, world, position);
        const to = space_module.columnOf(world, position);
        if (std.meta.eql(was, to)) return;
        try self.settle(slot, self.reach(to));
    }

    /// Gives an entity the place in the order that the reach of its column asks for.
    fn settle(self: *Places, slot: u32, to: Reach) !void {
        switch (to) {
            .out => self.stopOne(slot),
            .ordered => {
                _ = try self.order.joinSlot(slot);
                self.pauseOne(slot);
            },
            .simulated => {
                _ = try self.order.joinSlot(slot);
                try self.order.resumeSlot(slot);
            },
        }
    }

    /// A kind keeps its own turns: its entities are left out of the columns' ticking.
    /// As `Entities.declare` says, which is where a kind says it.
    pub fn keepsOwnTurns(self: *Places, kinds: Kinds) void {
        self.following.bits.setIntersection(kinds.bits.complement());
    }

    /// An entity went, or left memory: it leaves its section at once, as vanilla's do, and the
    /// order.
    pub fn remove(self: *Places, entity: Id) void {
        self.order.leave(entity);
        self.space.remove(entity);
    }

    /// Columns' entities are in the order from now on, joined by section and then as they entered it,
    /// as vanilla's chunks do, or out of it. Vanilla's order across chunks that start together is
    /// not fixed; this one is the order given.
    pub fn orderColumns(self: *Places, columns: []const Column, on: bool) !void {
        for (columns) |column| {
            if (self.space.indexOf(column) == null) continue;
            var walk = self.space.entries(column, self.following);
            if (!on) {
                while (walk.next()) |entry| self.stopOne(entry.slot);
                continue;
            }
            var held: usize = 0;
            while (walk.next()) |entry| {
                try self.starting.ensure(held + 1);
                self.starting.at(held).* = entry;
                held += 1;
            }
            const Sort = struct {
                values: *pool_module.Array(space_module.Entry),
                pub fn lessThan(sort: @This(), a: usize, b: usize) bool {
                    return space_module.before(sort.values.at(a).*, sort.values.at(b).*);
                }
                pub fn swap(sort: @This(), a: usize, b: usize) void {
                    std.mem.swap(space_module.Entry, sort.values.at(a), sort.values.at(b));
                }
            };
            std.sort.pdqContext(0, held, Sort{ .values = &self.starting });
            const to = self.reach(column);
            for (0..held) |at| try self.settle(self.starting.at(at).slot, to);
        }
    }

    /// Columns' entities take their turns from now on, or are passed over at them.
    pub fn simulateColumns(self: *Places, columns: []const Column, on: bool) !void {
        for (columns) |column| {
            if (self.space.indexOf(column) == null) continue;
            var walk = self.space.entries(column, self.following);
            while (walk.next()) |entry| if (on) try self.order.resumeSlot(entry.slot) else self.pauseOne(entry.slot);
        }
    }

    fn stopOne(self: *Places, slot: u32) void {
        self.pauseOne(slot);
        self.order.leaveSlot(slot);
    }

    fn pauseOne(self: *Places, slot: u32) void {
        const entry = self.space.directory.entry(slot);
        if (entry.sequence == 0 or entry.paused) return;
        self.order.pauseSlot(slot);
        // Passed over, it is met at no turn: a rest the wheel would meet it at goes.
        _ = self.space.unrest(slot);
        for (self.stopped[0..self.stopped_count]) |watcher| if (watcher.kinds.has(entry.kind)) watcher.hook.function(watcher.hook.context, entry.id);
    }
};

const testing = std.testing;

const TestTable = kind_table.Table(struct { value: u8 });

const item: Shape = .{ .kind = 1, .half_width = 0.125, .height = 0.25 };

fn passIds(places: *Places, table: *TestTable, output: []Id) ![]Id {
    places.order.endTick();
    try table.maintain();
    try places.order.begin();
    defer places.order.end();
    var n: usize = 0;
    while (places.order.nextInPass()) |entry| {
        output[n] = entry.id;
        n += 1;
    }
    return output[0..n];
}

const TestReach = struct {
    columns: [2]Reach = @splat(.out),

    fn of(context: *anyopaque, column: Column) Reach {
        const self: *TestReach = @ptrCast(@alignCast(context));
        return if (column.x >= 0 and column.x < 2) self.columns[@intCast(column.x)] else .out;
    }
};

test "entities join in their columns' order, keep their place while passed over, and leave as they move out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var pool = try pool_module.Pool.init(arena.allocator(), 64 * pool_module.page_bytes);
    var directory = try directory_module.Directory.init(arena.allocator(), &pool, 16);
    var places = try Places.init(arena.allocator(), &pool, &directory);
    var table = try TestTable.init(arena.allocator(), &pool, &directory);
    try places.order.addTable(item.kind, &table.core);
    var reach: TestReach = .{};
    places.reaching = .{ .context = &reach, .function = TestReach.of };
    const a: Column = .{ .world = 0, .x = 0, .z = 0 };
    const b: Column = .{ .world = 0, .x = 1, .z = 0 };
    // Section 4 entered before section 0: section 0 comes first when the column starts.
    for ([_]Id{ 1, 2, 3 }, [_][3]f64{ .{ 1, 70, 1 }, .{ 1, 3, 1 }, .{ 17, 64, 1 } }) |entity, position| {
        const slot = try directory.add(entity, item.kind);
        try places.insert(entity, 0, position, item);
        try table.add(slot, .{ .value = 0 }, false);
    }
    var buffer: [8]Id = undefined;
    try testing.expectEqualSlices(Id, &.{}, try passIds(&places, &table, &buffer));
    reach.columns = .{ .ordered, .simulated };
    try places.orderColumns(&.{ a, b }, true);
    try testing.expectEqualSlices(Id, &.{3}, try passIds(&places, &table, &buffer));
    // Only passed over, those of the first column joined before that one.
    reach.columns[0] = .simulated;
    try places.simulateColumns(&.{a}, true);
    try testing.expectEqualSlices(Id, &.{ 2, 1, 3 }, try passIds(&places, &table, &buffer));
    // Passed over, waking changes nothing and the place stays.
    reach.columns[0] = .ordered;
    try places.simulateColumns(&.{a}, false);
    try places.order.wake(2);
    try testing.expectEqualSlices(Id, &.{3}, try passIds(&places, &table, &buffer));
    try places.moveById(2, 0, .{ 18, 3, 1 });
    try testing.expectEqualSlices(Id, &.{ 2, 3 }, try passIds(&places, &table, &buffer));
    try places.moveById(2, 0, .{ 2, 3, 1 });
    reach.columns[0] = .simulated;
    try places.simulateColumns(&.{a}, true);
    try testing.expectEqualSlices(Id, &.{ 2, 1, 3 }, try passIds(&places, &table, &buffer));
    // Out of the ordered columns it leaves, and back it joins last.
    try places.moveById(2, 0, .{ 90, 3, 1 });
    try testing.expectEqualSlices(Id, &.{ 1, 3 }, try passIds(&places, &table, &buffer));
    try places.moveById(2, 0, .{ 2, 3, 1 });
    try testing.expectEqualSlices(Id, &.{ 1, 3, 2 }, try passIds(&places, &table, &buffer));
    reach.columns[0] = .out;
    try places.orderColumns(&.{a}, false);
    try testing.expectEqualSlices(Id, &.{3}, try passIds(&places, &table, &buffer));
    // Arriving, nothing joins until its column does, whichever kind came first.
    places.arriving = true;
    const slot = try directory.add(4, item.kind);
    try places.insert(4, 0, .{ 3, 0, 3 }, item);
    try table.add(slot, .{ .value = 0 }, false);
    places.arriving = false;
    try testing.expectEqual(null, places.order.sequenceOf(4));
    reach.columns[0] = .simulated;
    try places.orderColumns(&.{a}, true);
    try testing.expectEqualSlices(Id, &.{ 3, 2, 4, 1 }, try passIds(&places, &table, &buffer));
    places.remove(3);
    try testing.expectEqualSlices(Id, &.{ 2, 4, 1 }, try passIds(&places, &table, &buffer));
    try testing.expectEqual(@as(usize, 3), places.space.count());
}
