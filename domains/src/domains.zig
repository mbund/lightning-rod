//! Domains say which columns the server works on, as vanilla's two levels of chunk tickets do.
//! Simulation: within simulation distance of a player entities and random ticks run, one column
//! further scheduled ticks and block entities, and one more those may read and write. View: within
//! the view distance entities are in the tick order, and one column further in memory. Both are
//! squares around the player's column, and reach forced columns too. A player counts from the
//! moment they are placed in a world, as vanilla adds the player ticket then. What a client shows is
//! a circle, as vanilla measures it.
//!
//! Where blocks are brought into memory, a column waits for them, as vanilla's chunks do: scheduled
//! ticks and block entities run once the columns around it are there, entities and random ticks once
//! those around them are too.
//!
//! They move at their turn in the tick, and whoever keeps something by column reads what began and
//! what stopped at its own turn after that: what stopped first, as a column may do both.

const std = @import("std");
const Players = @import("players").players.Players;
const area = @import("area.zig");
const IndexSet = @import("lightning_rod").system.IndexSet;

const assert = std.debug.assert;

pub const Column = area.Column;
pub const none = area.none;

/// What runs in a column simulated, each a column further out than the one before it.
pub const Simulated = enum(u2) { entities, blocks, readable };
/// What of a column in view is kept, the second a column further out than the first.
pub const Viewed = enum(u1) { ordered, loaded };

pub const Domains = struct {
    pub const id = "lightning_rod:domains";
    pub const Configuration = struct {
        /// Columns commands and plugins may force at once.
        forced: usize = 256,
    };
    pub const Dependencies = struct { players: *Players };
    pub const Simulation = area.Area(Simulated);
    pub const View = area.Area(Viewed);
    pub const Change = Simulation.Change;
    /// What runs in a column, and the columns around it, each way, that must be there.
    pub const Run = enum(u1) { entities, blocks };
    const waits_for = [_]i32{ 2, 1 };

    const Running = struct {
        rows: std.DynamicBitSetUnmanaged,
        started: []Change,
        started_count: usize = 0,
        stopped: []Change,
        stopped_count: usize = 0,
    };

    deps: Dependencies,
    simulation: Simulation,
    view: View,
    before_moving: ?BeforeMoving = null,
    /// Players in a world, and those that were until the domains heard they left.
    followed: IndexSet,
    running: [2]Running,
    /// Whether columns wait for their blocks, by row whether they are there, and how many of those
    /// around a column are, at each distance waited for.
    waiting: bool = false,
    /// What columns wait for, a bit each: blocks, then light. A column is there once all came.
    needs: u2 = 0,
    arrived: []u2,
    there: std.DynamicBitSetUnmanaged,
    around: [][2]u8,
    /// Rows whose blocks came since the last tick, and those to look at again this one.
    came: []Change,
    came_count: usize = 0,
    look: IndexSet,
    /// Rows given to columns by the update under way: what was counted for the last column is not theirs.
    fresh: IndexSet,
    /// Rises whenever a column began or stopped being simulated.
    revision: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Domains {
        // The domains follow the players indexed as there: without an index they would see none.
        assert(deps.players.connected.positions.len == deps.players.records.len);
        const self = try allocator.create(Domains);
        const players = deps.players.config;
        const sources = deps.players.records.len;
        self.* = .{
            .deps = deps,
            .simulation = try .init(allocator, .{ .sources = sources, .maximum_radius = players.simulation_distance, .forced = config.forced }),
            .view = try .init(allocator, .{ .sources = sources, .maximum_radius = players.render_distance, .forced = config.forced }),
            .followed = try .init(allocator, sources),
            .running = undefined,
            .there = undefined,
            .arrived = undefined,
            .around = undefined,
            .came = undefined,
            .look = undefined,
            .fresh = undefined,
        };
        const rows = self.simulation.capacity();
        for (&self.running) |*running| running.* = .{ .rows = try .initEmpty(allocator, rows), .started = try allocator.alloc(Change, rows), .stopped = try allocator.alloc(Change, rows) };
        self.there = try .initEmpty(allocator, rows);
        self.arrived = try allocator.alloc(u2, rows);
        @memset(self.arrived, 0);
        self.around = try allocator.alloc([2]u8, rows);
        @memset(self.around, @splat(0));
        self.came = try allocator.alloc(Change, rows);
        self.look = try .init(allocator, rows);
        self.fresh = try .init(allocator, rows);
        return self;
    }

    pub const BeforeMoving = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque) void,

        pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context) void) BeforeMoving {
            const Adapter = struct {
                fn call(raw: *anyopaque) void {
                    run(@ptrCast(@alignCast(raw)));
                }
            };
            return .{ .context = context, .run = Adapter.call };
        }
    };

    /// From now on columns wait for their blocks, which whoever brings them in tells of. Startup only.
    pub fn waitForBlocks(self: *Domains) void {
        assert(self.simulation.count() == 0 and self.needs & blocks_bit == 0);
        self.waiting = true;
        self.needs |= blocks_bit;
    }

    /// From now on columns wait for their light too, as vanilla's chunks are lit before they tick,
    /// which whoever lights them tells of. Startup only.
    pub fn waitForLight(self: *Domains) void {
        assert(self.simulation.count() == 0 and self.needs & light_bit == 0);
        self.waiting = true;
        self.needs |= light_bit;
    }

    const blocks_bit: u2 = 1;
    const light_bit: u2 = 2;

    /// A column's blocks are there, from the next tick on once what else it waits for is.
    pub fn blocksCame(self: *Domains, row: u32) void {
        self.arrive(row, blocks_bit);
    }

    /// A column's light is there, as for its blocks.
    pub fn lightCame(self: *Domains, row: u32) void {
        self.arrive(row, light_bit);
    }

    fn arrive(self: *Domains, row: u32, bit: u2) void {
        assert(self.waiting);
        if (self.needs & bit == 0 or self.arrived[row] & bit != 0) return;
        self.arrived[row] |= bit;
        if (self.arrived[row] != self.needs) return;
        self.came[self.came_count] = .{ .column = self.simulation.columnOf(row), .row = row };
        self.came_count += 1;
    }

    /// The columns in which something began running this tick, in order.
    pub fn started(self: *const Domains, run: Run) []const Change {
        const running = &self.running[@backingInt(run)];
        return running.started[0..running.started_count];
    }

    /// Those in which it stopped, which are to be taken first.
    pub fn stopped(self: *const Domains, run: Run) []const Change {
        const running = &self.running[@backingInt(run)];
        return running.stopped[0..running.stopped_count];
    }

    /// The columns in which something runs.
    pub fn runs(self: *const Domains, run: Run, row: u32) bool {
        return self.running[@backingInt(run)].rows.isSet(row);
    }

    fn runsIn(self: *const Domains, run: Run, column: Column) bool {
        const row = self.simulation.find(column);
        return row != none and self.runs(run, row);
    }

    /// Whether entities tick in a column this tick, and blocks tick randomly.
    pub fn ticks(self: *const Domains, column: Column) bool {
        return self.runsIn(.entities, column);
    }

    /// Whether scheduled ticks and block entities run in a column, as they do one column past
    /// where entities tick.
    pub fn ticksBlocks(self: *const Domains, column: Column) bool {
        return self.runsIn(.blocks, column);
    }

    /// Columns that ticking systems may read.
    pub fn readable(self: *const Domains, column: Column) bool {
        const row = self.simulation.find(column);
        return row != none and (!self.waiting or self.there.isSet(row));
    }

    /// Whether a column's entities are in memory.
    pub fn loads(self: *const Domains, column: Column) bool {
        return self.view.reached(column, .loaded);
    }

    pub fn force(self: *Domains, column: Column) !void {
        try self.simulation.force(column);
        try self.view.force(column);
    }

    pub fn unforce(self: *Domains, column: Column) !void {
        try self.simulation.unforce(column);
        try self.view.unforce(column);
    }

    /// Whether a player's client shows a column: vanilla's view distance from the nearest edge of
    /// the player's column, by strict squared distance.
    pub fn viewed(self: *const Domains, slot: usize, column: Column) bool {
        assert(slot < self.deps.players.records.len);
        const player = self.deps.players.records[slot];
        if (!player.inWorld() or player.world != column.world) return false;
        return viewContains(self.deps.players.viewDistanceOf(player), playerColumn(player), .{ column.x, column.z });
    }

    /// Players are positioned by the time plugins after Players tick, so the domains move first.
    pub fn tick(self: *Domains) void {
        const players = self.deps.players;
        for (players.activeSlots()) |slot| self.followed.insert(slot);
        var at: usize = 0;
        while (at < self.followed.count) {
            const slot = self.followed.indices[at];
            const player = &players.records[slot];
            if (!player.inWorld()) {
                self.simulation.move(slot, null);
                self.view.move(slot, null);
                self.followed.remove(slot);
                continue;
            }
            const center = playerColumn(player.*);
            self.simulation.move(slot, .{ .world = player.world, .x = center[0], .z = center[1], .radius = players.config.simulation_distance });
            self.view.move(slot, .{ .world = player.world, .x = center[0], .z = center[1], .radius = players.config.render_distance });
            at += 1;
        }
        self.update();
    }

    /// Moves the areas to where their sources were told to be, and what runs with them.
    /// Startup only: what is done before columns move, while every one still has its row.
    pub fn beforeMoving(self: *Domains, before: BeforeMoving) void {
        assert(self.before_moving == null);
        self.before_moving = before;
    }

    pub fn update(self: *Domains) void {
        if (self.before_moving) |before| before.run(before.context);
        self.simulation.update();
        self.view.update();
        self.follow();
    }

    /// Takes what the areas reach, and the blocks that came, to what runs.
    fn follow(self: *Domains) void {
        const before = self.revision;
        for (&self.running, [_]Simulated{ .entities, .blocks }) |*running, level| {
            running.started_count = 0;
            running.stopped_count = 0;
            for (self.simulation.stopped(level)) |change| if (running.rows.isSet(change.row)) {
                running.rows.unset(change.row);
                running.stopped[running.stopped_count] = change;
                running.stopped_count += 1;
            };
        }
        for (self.simulation.started(.readable)) |change| self.fresh.insert(change.row);
        for (self.simulation.stopped(.readable)) |change| {
            if (self.there.isSet(change.row)) self.count(change.column, -1);
            self.there.unset(change.row);
            self.arrived[change.row] = 0;
            self.revision += 1;
        }
        for (self.simulation.started(.readable)) |change| {
            self.around[change.row] = @splat(0);
            self.arrived[change.row] = 0;
            if (self.waiting) self.eachAround(change.column, change.row, 0);
            self.look.insert(change.row);
            self.revision += 1;
        }
        for ([_]Simulated{ .entities, .blocks }) |level| for (self.simulation.started(level)) |change| self.look.insert(change.row);
        // Counted for each column around, those new among them. Its own column may have gone since it
        // came, and even come back, to wait for its blocks again.
        for (self.came[0..self.came_count]) |*came| {
            if (self.fresh.contains(came.row) or self.simulation.find(came.column) != came.row) came.row = none;
        }
        while (self.fresh.count > 0) self.fresh.remove(self.fresh.indices[self.fresh.count - 1]);
        for (self.came[0..self.came_count]) |came| {
            if (came.row == none) continue;
            assert(!self.there.isSet(came.row));
            self.there.set(came.row);
            self.count(came.column, 1);
            self.revision += 1;
        }
        self.came_count = 0;
        while (self.look.count > 0) {
            const row: u32 = @intCast(self.look.indices[self.look.count - 1]);
            self.look.remove(row);
            const column = self.simulation.columnOf(row);
            for (&self.running, [_]Simulated{ .entities, .blocks }, 0..) |*running, level, which| {
                const full = (2 * waits_for[which] + 1) * (2 * waits_for[which] + 1);
                const should = self.simulation.reachedRow(row, level) and (!self.waiting or self.around[row][which] == full);
                if (should == running.rows.isSet(row)) continue;
                running.rows.setValue(row, should);
                if (should) {
                    running.started[running.started_count] = .{ .column = column, .row = row };
                    running.started_count += 1;
                } else {
                    running.stopped[running.stopped_count] = .{ .column = column, .row = row };
                    running.stopped_count += 1;
                }
            }
        }
        for (&self.running) |*running| {
            std.sort.pdq(Change, running.started[0..running.started_count], {}, changeBefore);
            std.sort.pdq(Change, running.stopped[0..running.stopped_count], {}, changeBefore);
            if (running.started_count + running.stopped_count > 0) self.revision += 1;
        }
        if (self.revision != before) self.revision = before + 1;
    }

    /// A column came or went, as each of those around it counts.
    fn count(self: *Domains, column: Column, by: i8) void {
        self.eachAround(column, none, by);
    }

    /// Counts a column for each of those around it, or, for a row of its own, those around it that
    /// are there.
    fn eachAround(self: *Domains, column: Column, own: u32, by: i8) void {
        var z: i32 = -waits_for[0];
        while (z <= waits_for[0]) : (z += 1) {
            var x: i32 = -waits_for[0];
            while (x <= waits_for[0]) : (x += 1) {
                const row = self.simulation.find(.{ .world = column.world, .x = column.x +| x, .z = column.z +| z });
                if (row == none or (own == none and self.fresh.contains(row))) continue;
                for (waits_for, 0..) |reach, which| {
                    if (@abs(x) > reach or @abs(z) > reach) continue;
                    if (own != none) {
                        self.around[own][which] += @intFromBool(self.there.isSet(row));
                    } else self.around[row][which] = @intCast(@as(i16, self.around[row][which]) + by);
                }
                if (own == none) self.look.insert(row);
            }
        }
    }

    fn changeBefore(_: void, a: Change, b: Change) bool {
        if (a.column.world != b.column.world) return a.column.world < b.column.world;
        if (a.column.x != b.column.x) return a.column.x < b.column.x;
        return a.column.z < b.column.z;
    }
};
fn playerColumn(player: Players.Player) [2]i32 {
    return .{ @intFromFloat(@floor(player.position.x / 16)), @intFromFloat(@floor(player.position.z / 16)) };
}

pub fn viewContains(radius: i32, center: [2]i32, at: [2]i32) bool {
    assert(radius >= 0);
    const x = @abs(@as(i64, at[0]) - center[0]);
    const z = @abs(@as(i64, at[1]) - center[1]);
    const r: u64 = @intCast(radius);
    if (x > r or z > r) return false;
    if (radius == 0) return true;
    return (x -| 1) * (x -| 1) + (z -| 1) * (z -| 1) < r * r;
}

test "view containment measures from the nearest edge like vanilla" {
    try std.testing.expect(viewContains(2, .{ 0, 0 }, .{ 2, 0 }));
    try std.testing.expect(viewContains(2, .{ 0, 0 }, .{ 2, 2 }));
    try std.testing.expect(!viewContains(2, .{ 0, 0 }, .{ 3, 0 }));
    try std.testing.expect(viewContains(0, .{ 5, 5 }, .{ 5, 5 }));
}

test "columns run while reached and the columns around them are there, however they come and go" {
    const testing = std.testing;
    for ([_]u2{ 0, 1, 3 }) |needs| for (0..6) |seed| {
        const waiting = needs != 0;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var records: [3]Players.Player = @splat(.{});
        var players: Players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 2 }, .spawn_world = 0, .records = &records, .dig_handlers = &.{} };
        try players.initIndexes(allocator);
        const domains = try Domains.init(allocator, .{ .forced = 2 }, .{ .players = &players });
        if (waiting) domains.waitForBlocks();
        if (needs == 3) domains.waitForLight();
        // What came, by column, as whoever brings blocks in keeps it.
        var there: std.AutoHashMapUnmanaged(Column, void) = .empty;
        // Columns whose blocks, or light, came and that wait for the other.
        var blocks_came: std.AutoHashMapUnmanaged(Column, void) = .empty;
        var light_came: std.AutoHashMapUnmanaged(Column, void) = .empty;
        var coming: std.AutoHashMapUnmanaged(Column, void) = .empty;
        var running: [2]std.AutoHashMapUnmanaged(Column, u32) = @splat(.empty);
        for (0..400) |_| {
            for (0..3) |slot| {
                if (random.uintLessThan(u8, 3) != 0) continue;
                const place: area.Source = .{ .world = random.uintLessThan(u32, 2), .x = random.intRangeAtMost(i32, -5, 5), .z = random.intRangeAtMost(i32, -5, 5), .radius = 2 };
                const from = domains.simulation.sources[slot];
                domains.simulation.move(slot, switch (random.uintLessThan(u8, 8)) {
                    0 => null,
                    1 => place,
                    else => if (from) |at| .{ .world = at.world, .x = at.x + random.intRangeAtMost(i32, -1, 1), .z = at.z + random.intRangeAtMost(i32, -1, 1), .radius = 2 } else place,
                });
            }
            const before = domains.revision;
            domains.update();
            for (domains.simulation.stopped(.readable)) |change| {
                _ = there.remove(change.column);
                _ = coming.remove(change.column);
                _ = blocks_came.remove(change.column);
                _ = light_came.remove(change.column);
            }
            // What was told of last tick is there, unless its column went with this one, come back or not.
            var arrived = coming.keyIterator();
            while (arrived.next()) |column| try there.put(allocator, column.*, {});
            coming.clearRetainingCapacity();
            var changed = false;
            for (std.enums.values(Domains.Run)) |run| {
                const told = &running[@backingInt(run)];
                for (domains.stopped(run)) |change| {
                    try testing.expectEqual(change.row, told.get(change.column).?);
                    _ = told.remove(change.column);
                    changed = true;
                }
                for (domains.started(run)) |change| {
                    try testing.expect(!told.contains(change.column));
                    try told.put(allocator, change.column, change.row);
                    changed = true;
                }
            }
            if (changed) try testing.expectEqual(before + 1, domains.revision);
            for (domains.simulation.rows, 0..) |row, at| {
                const reached = row.sources[2] != 0;
                for (std.enums.values(Domains.Run), [_]usize{ 0, 1 }, [_]i32{ 2, 1 }) |run, level, reach| {
                    var expected = reached and row.sources[level] != 0;
                    if (waiting and expected) {
                        var z = -reach;
                        while (z <= reach) : (z += 1) {
                            var x = -reach;
                            while (x <= reach) : (x += 1) expected = expected and there.contains(.{ .world = row.column.world, .x = row.column.x + x, .z = row.column.z + z });
                        }
                    }
                    try testing.expectEqual(expected, domains.runs(run, @intCast(at)));
                    if (reached) try testing.expectEqual(expected, running[@backingInt(run)].contains(row.column));
                }
                // Blocks come for some of those still waited for.
                if (waiting and reached and !there.contains(row.column) and !coming.contains(row.column)) {
                    // Each comes once, in either order, and light may come again as a column is relit.
                    if (random.uintLessThan(u8, 3) == 0 and !blocks_came.contains(row.column)) {
                        domains.blocksCame(@intCast(at));
                        try blocks_came.put(allocator, row.column, {});
                    }
                    if (needs == 3 and random.uintLessThan(u8, 3) == 0) {
                        domains.lightCame(@intCast(at));
                        try light_came.put(allocator, row.column, {});
                    }
                    if (blocks_came.contains(row.column) and (needs != 3 or light_came.contains(row.column))) {
                        try coming.put(allocator, row.column, {});
                        _ = blocks_came.remove(row.column);
                        _ = light_came.remove(row.column);
                    }
                }
            }
        }
    };
}
