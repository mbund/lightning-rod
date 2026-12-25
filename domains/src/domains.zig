//! Domains say which columns the server works on, as vanilla's two levels of chunk tickets do.
//! Simulation: within simulation distance of a player entities and random ticks run, one column
//! further scheduled ticks and block entities, and one more those may read and write. View: within
//! the view distance entities are in the tick order, and one column further in memory. Both are
//! squares around the player's column, and reach forced columns too. What the simulation reads is
//! in memory whatever the view distance, as vanilla has every chunk loaded that a ticket reaches. A player counts from the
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
    pub const Simulation = area.Area(Simulated, waits_for.len, there + 1);
    pub const View = area.Area(Viewed, 0, 0);
    pub const Change = Simulation.Change;
    /// What runs in a column, and the columns around it, each way, that must be there.
    pub const Run = enum(u1) { entities, blocks };
    const waits_for = [_]i32{ 2, 1 };
    /// Columns past where entities tick that ticks may read.
    const reads_beyond: i32 = @typeInfo(Simulated).@"enum".field_names.len - 1;

    /// Past the levels, the sets of columns where each run runs.
    const running_sets = @typeInfo(Simulated).@"enum".field_names.len;
    /// Marked in a column: each thing it waits for that came, then that it is there.
    const there = @bitSizeOf(Needs);

    deps: Dependencies,
    simulation: Simulation,
    view: View,
    before_moving: ?BeforeMoving = null,
    /// Players in a world, and those that were until the domains heard they left.
    followed: IndexSet,
    /// What columns wait for, a bit each: blocks, light, then rows. A column is there once all came.
    needs: Needs = 0,
    /// Rises whenever a column began or stopped being simulated.
    revision: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Domains {
        // The domains follow the players indexed as there: without an index they would see none.
        assert(deps.players.connected.capacity() == deps.players.records.len);
        const self = try allocator.create(Domains);
        const players = deps.players.config;
        const sources = deps.players.records.len;
        self.* = .{
            .deps = deps,
            .simulation = try .init(allocator, .{ .sources = sources, .maximum_radius = players.simulation_distance, .forced = config.forced }),
            .view = try .init(allocator, .{ .sources = sources, .maximum_radius = players.render_distance, .maximum_last = players.simulation_distance + reads_beyond, .forced_last = reads_beyond, .forced = config.forced }),
            .followed = try .init(allocator, sources),
        };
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
        self.needs |= blocks_bit;
    }

    /// From now on columns wait for their light too, as vanilla's chunks are lit before they tick,
    /// which whoever lights them tells of. Startup only.
    pub fn waitForLight(self: *Domains) void {
        assert(self.simulation.count() == 0 and self.needs & light_bit == 0);
        self.needs |= light_bit;
    }

    /// From now on columns wait for their rows of the store too, which whoever reads them tells of.
    /// Startup only.
    pub fn waitForRows(self: *Domains) void {
        assert(self.simulation.count() == 0 and self.needs & rows_bit == 0);
        self.needs |= rows_bit;
    }

    const Needs = u3;
    const blocks_bit: Needs = 1;
    const light_bit: Needs = 2;
    const rows_bit: Needs = 4;

    /// A column's blocks are there, from the next tick on once what else it waits for is.
    pub fn blocksCame(self: *Domains, row: u32) void {
        self.arrive(row, blocks_bit);
    }

    /// A column's light is there, as for its blocks.
    pub fn lightCame(self: *Domains, row: u32) void {
        self.arrive(row, light_bit);
    }

    /// A column's rows are there, as for its blocks.
    pub fn rowsCame(self: *Domains, row: u32) void {
        self.arrive(row, rows_bit);
    }

    fn arrive(self: *Domains, row: u32, bit: Needs) void {
        assert(self.needs != 0);
        if (self.needs & bit == 0) return;
        self.simulation.mark(@ctz(bit), self.simulation.columnOf(row));
    }

    /// The columns in which something began running this tick, in order.
    pub fn started(self: *const Domains, run: Run) []const Change {
        return self.simulation.changes(running_sets + @backingInt(run), .starting);
    }

    /// Those in which it stopped, which are to be taken first.
    pub fn stopped(self: *const Domains, run: Run) []const Change {
        return self.simulation.changes(running_sets + @backingInt(run), .stopping);
    }

    /// The columns in which something runs.
    pub fn runs(self: *const Domains, run: Run, row: u32) bool {
        return self.simulation.reachedRow(row, .readable) and self.runsIn(run, self.simulation.columnOf(row));
    }

    fn runsIn(self: *const Domains, run: Run, column: Column) bool {
        return self.simulation.has(running_sets + @backingInt(run), column);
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
        return self.simulation.marked(there, column);
    }

    /// Whether a column's entities are in memory.
    pub fn loads(self: *const Domains, column: Column) bool {
        return self.view.reached(column, .loaded);
    }

    pub fn force(self: *Domains, column: Column) !void {
        try self.simulation.force(column);
        try self.view.force(column);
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
            self.view.move(slot, .{ .world = player.world, .x = center[0], .z = center[1], .radius = players.config.render_distance, .last = players.config.simulation_distance + reads_beyond });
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
        self.simulation.follow();
        self.view.update();
        self.follow();
        self.simulation.settle();
    }

    /// Takes what the simulation reaches, and what came for columns, to what runs, a tile at a time.
    fn follow(self: *Domains) void {
        const simulation = &self.simulation;
        var changed = simulation.started(.readable).len + simulation.stopped(.readable).len > 0;
        for (0..simulation.touched_count) |index| {
            const tile = simulation.touched[index];
            const reached = &tile.sets[@backingInt(Simulated.readable)];
            var turned: u32 = 0;
            for (&tile.marks[there], reached.now, reached.stopping, 0..) |*held, now, left, line| {
                var came = now;
                // A column that went waits for everything again, also if it came back at once.
                for (tile.marks[0..there], 0..) |*arrived, need| {
                    arrived[line] &= ~left;
                    if (self.needs >> @intCast(need) & 1 != 0) came &= arrived[line];
                }
                turned |= held.* ^ came;
                held.* = came;
            }
            if (turned == 0) continue;
            changed = true;
            for ([_]i32{ -1, 0, 1 }) |x| for ([_]i32{ -1, 0, 1 }) |z| if (simulation.beside(tile, x, z)) |other| simulation.touch(other);
        }
        inline for ([_]Simulated{ .entities, .blocks }, waits_for, running_sets..) |level, reach, set| {
            for (simulation.touched[0..simulation.touched_count]) |tile| {
                const reached = &tile.sets[@backingInt(level)];
                const running = &tile.sets[set];
                for (0..reached.now.len, simulation.around(there, tile, reach)) |line, all| {
                    const should = reached.now[line] & all;
                    const kept = running.now[line] & ~reached.stopping[line];
                    running.starting[line] = should & ~kept;
                    running.stopping[line] = running.now[line] & ~(kept & should);
                    running.now[line] = should;
                }
            }
            simulation.tell(set, .starting);
            simulation.tell(set, .stopping);
            // One no longer reached may be again with another row: the one it had is as the area told.
            var left = simulation.stopped(level);
            for (simulation.changes(set, .stopping)) |*change| {
                while (left.len > 0 and columnBefore(left[0].column, change.column)) left = left[1..];
                if (left.len > 0 and std.meta.eql(left[0].column, change.column)) change.* = left[0];
            }
            changed = changed or simulation.changes(set, .starting).len + simulation.changes(set, .stopping).len > 0;
        }
        self.revision += @intFromBool(changed);
    }
};

fn playerColumn(player: Players.Player) [2]i32 {
    return .{ @intFromFloat(@floor(player.position.x / 16)), @intFromFloat(@floor(player.position.z / 16)) };
}

fn columnBefore(a: Column, b: Column) bool {
    if (a.world != b.world) return a.world < b.world;
    if (a.x != b.x) return a.x < b.x;
    return a.z < b.z;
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
                // In order, and told of wherever the area stopped, also one that runs again at once.
                for ([_][]const Domains.Change{ domains.stopped(run), domains.started(run) }) |changes| {
                    if (changes.len > 0) for (changes[0 .. changes.len - 1], changes[1..]) |a, b| try testing.expect(columnBefore(a.column, b.column));
                }
                for (domains.stopped(run)) |change| {
                    try testing.expectEqual(change.row, told.get(change.column).?);
                    _ = told.remove(change.column);
                    changed = true;
                }
                for (domains.simulation.stopped(@fromBackingInt(@backingInt(run)))) |change| try testing.expect(!told.contains(change.column));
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
