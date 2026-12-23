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

/// Who hears that an entity starts or stops ticking: its column starting or stopping, or it moving
/// into a column that does the other.
pub const Turning = struct {
    context: *anyopaque,
    function: *const fn (*anyopaque, slot: u32) void,
};

pub const Places = struct {
    space: Space,
    order: Order,
    /// A column's entities, sorted to join the order.
    starting: pool_module.Array(space_module.Entry),
    /// How far columns are reached, every one simulated without.
    reaching: ?Reaching = null,
    turning: ?Turning = null,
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

    /// Whether the entity in a slot takes its turns, where it is now. One with no place does.
    pub fn ticksSlot(self: *const Places, slot: u32) bool {
        const entry = self.space.directory.entry(slot);
        if (entry.space_column == directory_module.none) return true;
        return self.ticks(self.space.data(entry.space_column).column);
    }

    fn turned(self: *const Places, slot: u32) void {
        const turning = self.turning orelse return;
        turning.function(turning.context, slot);
    }

    /// A new entity, or one come into memory: placed, and in an ordered column it has a place from
    /// the next tick on. Failing, it is neither placed nor in the order.
    pub fn insert(self: *Places, entity: Id, world: u32, position: [3]f64, shape: Shape) !void {
        try self.space.insert(entity, world, position, shape);
        errdefer self.remove(entity);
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
        const reached = self.reach(to);
        if ((self.reach(was) == .simulated) != (reached == .simulated)) self.turned(slot);
        try self.settle(slot, reached);
    }

    /// Gives an entity the place in the order that the reach of its column asks for.
    fn settle(self: *Places, slot: u32, to: Reach) !void {
        switch (to) {
            .out => self.order.leaveSlot(slot),
            .ordered => {
                _ = try self.order.joinSlot(slot);
                self.order.pauseSlot(slot);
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
                while (walk.next()) |entry| self.order.leaveSlot(entry.slot);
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
            while (walk.next()) |entry| {
                if (on) try self.order.resumeSlot(entry.slot) else self.order.pauseSlot(entry.slot);
                self.turned(entry.slot);
            }
            // Kinds that keep their own turns see to them themselves: a still one of theirs takes
            // its next turn in full, which finds whether its column ticks.
            var own = self.space.entries(column, .{ .bits = self.following.bits.complement() });
            while (own.next()) |entry| {
                self.order.stirSlot(entry.slot);
                self.turned(entry.slot);
            }
        }
    }
};
