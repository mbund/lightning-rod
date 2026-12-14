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
const sleep_module = @import("sleep.zig");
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

pub const Places = struct {
    space: Space,
    order: Order,
    /// A column's entities, sorted to join the order.
    starting: pool_module.Array(space_module.Entry),
    /// Where sleeps are kept, which end as their entities stop or go.
    sleeping: ?*sleep_module.Sleep = null,
    /// How far columns are reached, every one simulated without.
    reaching: ?Reaching = null,
    /// While a column's entities come into memory: they join once all are there, in their order.
    arriving: bool = false,
    /// The kinds whose entities join and leave the tick order as their columns start and stop
    /// ticking. Kinds that keep their own turns, as projectiles do, and subjects that only are
    /// somewhere, as players are, are not among them.
    following: Kinds = .all,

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

    /// Whether every column feet anywhere from `feet.low` to `feet.high` stand in takes its turns.
    pub fn ticksAcross(self: *const Places, world: u32, feet: space_module.Feet) bool {
        if (self.reaching == null) return true;
        const low = space_module.columnOf(world, feet.low);
        const high = space_module.columnOf(world, feet.high);
        var x = low.x;
        while (x <= high.x) : (x += 1) {
            var z = low.z;
            while (z <= high.z) : (z += 1) if (!self.ticks(.{ .world = world, .x = x, .z = z })) return false;
        }
        return true;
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
            .out => try self.stopOne(slot),
            .ordered => {
                _ = try self.order.joinSlot(slot);
                try self.pauseOne(slot);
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
    /// order, and a sleep it had ends.
    pub fn remove(self: *Places, entity: Id) void {
        if (self.sleeping) |sleeping| if (self.space.directory.slotOf(entity)) |slot| sleeping.remove(slot);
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
                while (walk.next()) |entry| try self.stopOne(entry.slot);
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
            while (walk.next()) |entry| if (on) try self.order.resumeSlot(entry.slot) else try self.pauseOne(entry.slot);
        }
    }

    fn stopOne(self: *Places, slot: u32) !void {
        try self.pauseOne(slot);
        self.order.leaveSlot(slot);
    }

    fn pauseOne(self: *Places, slot: u32) !void {
        const entry = self.space.directory.entry(slot);
        if (entry.sequence == 0 or entry.paused) return;
        self.order.pauseSlot(slot);
        // Passed over, it is met at no turn: a sleep the wheel would meet it at ends.
        if (self.sleeping) |sleeping| try sleeping.pause(slot);
    }
};
