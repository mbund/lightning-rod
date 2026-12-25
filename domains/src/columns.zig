//! What the store keeps of a column comes into memory with it. A column the domains reach is asked
//! for as the tick ends, once all the tick wrote is handed over, and those that came are read by
//! whoever keeps something by column, in the tick they are taken in and in the order they were asked
//! for. Nothing waits for one but what runs in it.
//!
//! A column gone before its rows come is passed over. Back by then, it takes those on their way:
//! what was written since is laid over them, so they are as the table stands.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const records = lightning_rod.records;
const domains_module = @import("domains.zig");

const Arrivals = records.Arrivals;
const Domains = domains_module.Domains;
const Column = domains_module.Column;
const Reserved = lightning_rod.system.Reserved;
const assert = std.debug.assert;

pub const Columns = struct {
    pub const id = "lightning_rod:columns";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        domains: *Domains,
        record_workspaces: *records.Workspaces,
        /// Rows come when they come: each tick records how many it took.
        inputs: *lightning_rod.Inputs,
    };

    /// Whoever keeps something by column that may be asked for before its own turn in a tick, as
    /// what a block holds is: told of columns as they come and go.
    pub const Follower = struct {
        context: *anyopaque,
        /// Columns loaded no more, whether or not their rows had come.
        left: *const fn (context: *anyopaque, columns: []const Domains.View.Change) anyerror!void,
        /// Columns whose rows came, to be read now.
        came: *const fn (context: *anyopaque, columns: []const Column) anyerror!void,

        pub fn init(comptime Context: type, context: *Context, comptime left: fn (*Context, []const Domains.View.Change) anyerror!void, comptime came_: fn (*Context, []const Column) anyerror!void) Follower {
            const Adapter = struct {
                fn callLeft(raw: *anyopaque, columns: []const Domains.View.Change) anyerror!void {
                    return left(@ptrCast(@alignCast(raw)), columns);
                }
                fn callCame(raw: *anyopaque, columns: []const Column) anyerror!void {
                    return came_(@ptrCast(@alignCast(raw)), columns);
                }
            };
            return .{ .context = context, .left = Adapter.callLeft, .came = Adapter.callCame };
        }
    };

    allocator: std.mem.Allocator,
    deps: Dependencies,
    followers: std.ArrayList(Follower) = .empty,
    arrivals: *Arrivals,
    /// By row of the view, whether the column's rows came.
    here: std.DynamicBitSetUnmanaged,
    /// Columns to ask for, in the order they were reached, a ring. One may be in it that went since,
    /// or twice, having come back.
    wanted: []Column,
    wanted_first: usize = 0,
    wanted_count: usize = 0,
    /// Whose rows came this tick, and how many asks were looked at.
    arrived: []Column,
    arrived_count: usize = 0,
    looked: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*Columns {
        const self = try allocator.create(Columns);
        const arrivals = &deps.record_workspaces.columns;
        const rows = deps.domains.view.capacity();
        self.* = .{
            .allocator = allocator,
            .deps = deps,
            .arrivals = arrivals,
            .here = try .initEmpty(allocator, rows),
            // A column in it twice went between, and one ask follows another within a tick unless as
            // many are on their way as there may be: then what went is passed over as room comes.
            .wanted = try Reserved(Column).places(allocator, 2 * rows),
            .arrived = try Reserved(Column).places(allocator, arrivals.room()),
        };
        deps.domains.waitForRows();
        deps.inputs.reserve(1);
        return self;
    }

    /// Tells it of columns from now on, after those that began to follow before.
    pub fn follow(self: *Columns, follower: Follower) !void {
        try self.followers.append(self.allocator, follower);
    }

    pub fn subject(column: Column) u128 {
        return Arrivals.column(column.world, column.x, column.z);
    }

    /// Whose rows came this tick, to be read in it: columns loaded, in the order they were asked for.
    pub fn came(self: *const Columns) []const Column {
        return self.arrived[0..self.arrived_count];
    }

    /// Whether a column is loaded and its rows were read.
    pub fn loaded(self: *const Columns, column: Column) bool {
        const row = self.deps.domains.view.find(column);
        return row != domains_module.none and self.here.isSet(row);
    }

    /// After the domains moved, and before whoever keeps something by column.
    pub fn tick(self: *Columns) !void {
        const domains = self.deps.domains;
        const stopped = domains.view.stopped(.loaded);
        for (stopped) |change| self.here.unset(change.row);
        if (stopped.len != 0) for (self.followers.items) |follower| try follower.left(follower.context, stopped);
        for (domains.view.started(.loaded)) |change| self.want(change.column);
        try self.takeRows();
        if (self.arrived_count != 0) for (self.followers.items) |follower| try follower.came(follower.context, self.came());
    }

    fn takeRows(self: *Columns) !void {
        const domains = self.deps.domains;
        // One simulated from now on whose rows came as it was only in view waits for them no more.
        for (domains.simulation.started(.readable)) |change| if (self.loaded(change.column)) domains.rowsCame(change.row);
        self.arrived_count = 0;
        try self.deps.inputs.takeRows(.column_rows, self.arrivals);
        while (self.arrivals.arrived(self.looked)) : (self.looked += 1) {
            const at = self.arrivals.columnOf(self.looked);
            self.arrive(.{ .world = at.world, .x = at.x, .z = at.z });
        }
    }

    fn arrive(self: *Columns, column: Column) void {
        const domains = self.deps.domains;
        const row = domains.view.find(column);
        if (row == domains_module.none or self.here.isSet(row)) return;
        self.here.set(row);
        self.arrived[self.arrived_count] = column;
        self.arrived_count += 1;
        const simulated = domains.simulation.find(column);
        if (simulated != domains_module.none) domains.rowsCame(simulated);
    }

    fn want(self: *Columns, column: Column) void {
        assert(self.wanted_count < self.wanted.len);
        self.wanted[(self.wanted_first + self.wanted_count) % self.wanted.len] = column;
        self.wanted_count += 1;
    }

    /// Asks for the columns wanted, as the tick ends. What the rest of the checkpoint writes for them
    /// is laid over what comes.
    pub fn checkpoint(self: *Columns, _: lightning_rod.storage.Space) !void {
        const domains = self.deps.domains;
        while (self.wanted_count > 0) {
            const column = self.wanted[self.wanted_first];
            const row = domains.view.find(column);
            if (row != domains_module.none and !self.here.isSet(row) and !self.arrivals.coming(subject(column))) {
                _ = self.arrivals.ask(subject(column)) orelse break;
            }
            self.wanted_first = (self.wanted_first + 1) % self.wanted.len;
            self.wanted_count -= 1;
        }
        try self.arrivals.send();
    }
};

const testing = std.testing;
const storage = lightning_rod.storage;
const Players = @import("players").players.Players;

/// A world whose player jumps about, a column's row counting the ticks that wrote to it.
const Walked = struct {
    arena: std.heap.ArenaAllocator,
    deterministic: storage.system.DeterministicIo,
    store: storage.Store,
    space: storage.Space,
    keeper: ?*records.Keeper,
    workspaces: *records.Workspaces,
    table: records.Table,
    rows: records.Arriving,
    inputs: lightning_rod.Inputs,
    /// Turns its keeper took because a tick waited.
    steps: usize,
    player_records: [1]Players.Player,
    players: Players,
    domains: *Domains,
    columns: *Columns,

    /// With a keeper, rows come once it was stepped. Without one they are there at once.
    fn init(self: *Walked, seed: u64, kept: bool) !void {
        self.arena = .init(testing.allocator);
        const allocator = self.arena.allocator();
        self.deterministic = try .init(testing.allocator, .{ .seed = seed });
        const io = self.deterministic.io();
        self.store = try .init(testing.allocator, io, .{ .path = "columns", .io_mode = .standard });
        self.space = try self.store.openSpace("rows");
        self.keeper = null;
        self.steps = 0;
        self.workspaces = try .init(allocator, io, .{});
        self.table = .init(self.space, self.workspaces.resources);
        self.rows = try self.workspaces.columns.bring(self.table, .column, &.{null});
        self.player_records = .{.{ .handle = .{ .index = 0, .generation = 1 }, .world = 0, .position = .{ .x = 8, .y = 64, .z = 8 } }};
        self.players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = 0, .records = &self.player_records, .dig_handlers = &.{} };
        try self.players.initIndexes(allocator);
        try self.players.rebuildIndexes();
        self.domains = try .init(allocator, .{}, .{ .players = &self.players });
        self.inputs = .{ .keep = true };
        self.columns = try .init(allocator, .{}, .{ .domains = self.domains, .record_workspaces = self.workspaces, .inputs = &self.inputs });
        try self.inputs.allocate(allocator, io);
        if (!kept) return;
        self.keeper = try .open(allocator, io, &self.store, .{ .ring_bytes = 1024 * 1024 });
        try self.keeper.?.start();
        self.inputs.stepper = .init(Walked, self, stepKeeper);
    }

    fn stepKeeper(self: *Walked) !bool {
        self.steps += 1;
        return self.keeper.?.step(1);
    }

    fn deinit(self: *Walked) void {
        if (self.keeper) |keeper| {
            self.workspaces.closeArrivals();
            keeper.stop();
            keeper.close();
        }
        self.store.deinit();
        self.deterministic.deinit();
        self.arena.deinit();
    }

    /// One tick at a place, a row written wherever `written` says, before and after the columns
    /// tick. What came and what its rows hold goes into the digest.
    fn tick(self: *Walked, place: i32, written: [2]Column, number: u32, came: *std.ArrayList(Column)) !u64 {
        self.player_records[0].position.x = @floatFromInt(place * 16 + 8);
        self.domains.tick();
        try self.write(written[0], number);
        try self.columns.tick();
        var hash: std.hash.Wyhash = .init(0);
        for (self.columns.came()) |column| {
            try testing.expect(self.columns.loaded(column) and self.domains.loads(column));
            try came.append(testing.allocator, column);
            hash.update(std.mem.asBytes(&column));
            var rows = self.rows.rows(Columns.subject(column), 0);
            while (rows.next()) |row| hash.update(row.value);
        }
        try self.write(written[1], number + 1000);
        try self.columns.checkpoint(self.space);
        try self.inputs.finish();
        self.workspaces.release();
        return hash.final();
    }

    fn write(self: *Walked, column: Column, number: u32) !void {
        const bytes: [4]u8 = @bitCast(number);
        try self.table.put(&records.Arrivals.columnKey(column.world, column.x, column.z), &bytes);
    }
};

test "each column loaded comes once, with its rows as they are, and a replay takes the same" {
    for (0..12) |seed| {
        var live: Walked = undefined;
        try live.init(seed, true);
        defer live.deinit();
        // What replays has every answer at once, or its keeper takes the live one's turns, or none
        // but those a tick waits for.
        const Pace = enum { ahead, same, behind };
        const pace: Pace = @fromBackingInt(@intCast(seed % 3));
        var again: Walked = undefined;
        try again.init(seed, pace != .ahead);
        defer again.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var here: std.ArrayList(Column) = .empty;
        defer here.deinit(testing.allocator);
        var came: std.ArrayList(Column) = .empty;
        defer came.deinit(testing.allocator);
        var replayed: std.ArrayList(Column) = .empty;
        defer replayed.deinit(testing.allocator);
        var place: i32 = 0;
        var late: usize = 0;
        for (1..300) |number| {
            if (random.uintLessThan(u8, 4) == 0) place = random.intRangeAtMost(i32, -4, 4);
            var written: [2]Column = undefined;
            for (&written) |*column| column.* = .{ .world = 0, .x = random.intRangeAtMost(i32, -7, 7), .z = random.intRangeAtMost(i32, -3, 3) };
            live.inputs.begin(number, 0);
            came.clearRetainingCapacity();
            const digest = try live.tick(place, written, @intCast(number), &came);
            // Each that came was not here, and each here is loaded still.
            var at: usize = 0;
            while (at < here.items.len) {
                const gone = for (live.domains.view.stopped(.loaded)) |change| {
                    if (std.meta.eql(change.column, here.items[at])) break true;
                } else false;
                if (gone) _ = here.swapRemove(at) else at += 1;
            }
            for (came.items) |column| {
                for (here.items) |held| try testing.expect(!std.meta.eql(held, column));
                try here.append(testing.allocator, column);
            }
            late += @intFromBool(here.items.len < live.domains.view.count());
            const turns = random.uintLessThan(usize, 6);
            for (0..turns) |_| _ = live.keeper.?.step(1);
            try live.keeper.?.check();

            try again.inputs.load(live.inputs.record());
            replayed.clearRetainingCapacity();
            try testing.expectEqual(digest, try again.tick(place, written, @intCast(number), &replayed));
            try testing.expectEqualSlices(Column, came.items, replayed.items);
            try testing.expectEqual(live.workspaces.columns.asked, again.workspaces.columns.asked);
            if (pace == .same) for (0..turns) |_| {
                _ = again.keeper.?.step(1);
            };
        }
        try testing.expect(late > 20);
        try testing.expectEqual(pace == .behind, again.steps > 0);
        if (pace == .same) try testing.expectEqual(live.keeper.?.log.end(), again.keeper.?.log.end());
        // Standing still, all of them come.
        for (300..310) |number| {
            while (live.keeper.?.step(1)) {}
            live.inputs.begin(number, 0);
            came.clearRetainingCapacity();
            _ = try live.tick(place, @splat(.{ .world = 1, .x = 0, .z = 0 }), 0, &came);
        }
        var each = live.domains.view.iterator(.loaded);
        while (each.next()) |held| try testing.expect(live.columns.loaded(held.column));
    }
}
