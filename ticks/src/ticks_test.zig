const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const Players = @import("players").players.Players;
const Columns = @import("domains").columns.Columns;
const Domains = @import("domains").domains.Domains;
const lightning_rod = @import("lightning_rod");
const Inputs = lightning_rod.Inputs;
const ticks = @import("ticks.zig");
const queue = @import("queue.zig");

const Ticks = ticks.Ticks;

const Recorder = struct {
    runs: [16]struct { tick: u64, x: i32 } = undefined,
    count: usize = 0,
    owner: *Ticks = undefined,

    fn run(self: *Recorder, event: ticks.Event) !void {
        self.runs[self.count] = .{ .tick = self.owner.now(), .x = event.position.x };
        self.count += 1;
    }
};

const World = struct {
    player_records: [1]Players.Player,
    plugin: Players,
    domains: *Domains,
    columns: *Columns,
    workspaces: *records.Workspaces,
    space: storage.Space,
    ticks: *Ticks,
    recorder: Recorder = .{},
    kind: ticks.Kind,
    /// The simulation's tick, which the store resumes from and each step advances.
    inputs: Inputs,

    fn init(self: *World, allocator: std.mem.Allocator, store: *storage.Store) !void {
        return self.initNamed(allocator, store, null, null);
    }

    /// Registers a kind named `before` ahead of the marking kind, as a server whose plugins changed.
    fn initNamed(self: *World, allocator: std.mem.Allocator, store: *storage.Store, memory: ?*lightning_rod.Memory, before: ?[]const u8) !void {
        return self.initWith(allocator, store, memory, before, .{});
    }

    const Options = struct {
        /// How far is in view, or as far as ticks read where that is further.
        view: i32 = 2,
        kinds: u16 = (Ticks.Configuration{}).kinds,
    };

    fn initWith(self: *World, allocator: std.mem.Allocator, store: *storage.Store, memory: ?*lightning_rod.Memory, before: ?[]const u8, options: Options) !void {
        self.player_records = .{.{ .handle = .{ .index = 0, .generation = 1 }, .world = 0, .position = .{ .x = 8, .y = 64, .z = 8 } }};
        self.plugin = .{ .deps = undefined, .config = .{ .render_distance = options.view, .simulation_distance = 2 }, .spawn_world = 0, .records = &self.player_records, .dig_handlers = &.{} };
        try self.plugin.initIndexes(allocator);
        try self.plugin.rebuildIndexes();
        self.domains = try Domains.init(allocator, .{}, .{ .players = &self.plugin });
        self.workspaces = try records.Workspaces.init(allocator, store.io, .{});
        self.inputs = .{ .tick = store.lastTick() };
        self.space = try store.openSpace(Ticks.id);
        self.columns = try Columns.init(allocator, .{}, .{ .domains = self.domains, .record_workspaces = self.workspaces, .inputs = &self.inputs });
        self.ticks = try Ticks.init(allocator, .{ .memory = if (memory == null) 2 * 1024 * 1024 else null, .per_tick = 64, .kinds = options.kinds }, .{ .domains = self.domains, .columns = self.columns, .record_workspaces = self.workspaces, .storage = self.space, .inputs = &self.inputs, .memory = memory });
        self.recorder = .{ .owner = self.ticks };
        if (before) |name| _ = try self.ticks.register(name, .block, .init(Recorder, &self.recorder, Recorder.run));
        self.kind = try self.ticks.register("test:mark", .block, .init(Recorder, &self.recorder, Recorder.run));
    }

    fn step(self: *World) !void {
        try self.move();
        try self.tick();
    }

    fn move(self: *World) !void {
        self.domains.tick();
        try self.columns.tick();
    }

    /// After the columns moved. Rows are asked for as it ends and here in the next.
    fn tick(self: *World) !void {
        self.inputs.tick += 1;
        try self.ticks.tick();
        try self.columns.checkpoint(self.space);
        self.workspaces.release();
    }

    fn away(self: *World) void {
        self.player_records[0].position = .{ .x = 8000, .y = 64, .z = 8 };
    }
};

fn mark(world: *World, x: i32, priority: ticks.Priority) ticks.Event {
    return .{ .world = 0, .position = .{ .x = x, .y = 70, .z = 3 }, .kind = world.kind, .priority = priority };
}

const DeterministicIo = storage.system.DeterministicIo;

test "saved ticks keep their kind by name when kinds register in another order or go away" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const options: storage.Store.Options = .{ .path = "ticks-kinds", .io_mode = .standard };
    for (0..3) |run| {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        var world: World = undefined;
        // The first run registers a kind the others do not, so the marking kind moves, and the
        // last registers one new to the world.
        try world.initNamed(arena.allocator(), &store, null, switch (run) {
            0 => "test:gone",
            1 => null,
            else => "test:fresh",
        });
        try world.step();
        if (run == 0) {
            try world.ticks.schedule(mark(&world, 7, .normal), 2);
            try world.ticks.schedule(.{ .world = 0, .position = .{ .x = 9, .y = 70, .z = 3 }, .kind = 0 }, 40);
            world.away();
            try world.step();
        } else {
            for (0..3) |_| try world.step();
            // The gone kind's tick is dropped, the marking tick runs under its new index.
            try std.testing.expectEqual(@as(usize, if (run == 1) 1 else 0), world.recorder.count);
            if (run == 1) try std.testing.expectEqual(@as(i32, 7), world.recorder.runs[0].x);
        }
        try world.ticks.checkpoint(try store.openSpace(Ticks.id));
        try store.waitDurable(try store.commit(world.inputs.tick));
    }
}

/// What a tick scheduled is to vanilla: when it runs by its level's time, moved on while its chunk is
/// not loaded, and where it stands among the rest of its chunk.
const Expected = struct {
    x: i32,
    z: i32,
    priority: ticks.Priority,
    trigger: u64,
    order: u64,

    fn column(self: Expected) @import("domains").domains.Column {
        return .{ .world = 0, .x = self.x >> 4, .z = self.z >> 4 };
    }

    fn before(_: void, a: Expected, b: Expected) bool {
        if (a.x >> 4 != b.x >> 4) return a.x >> 4 < b.x >> 4;
        if (a.z >> 4 != b.z >> 4) return a.z >> 4 < b.z >> 4;
        if (a.trigger != b.trigger) return a.trigger < b.trigger;
        if (a.priority != b.priority) return @backingInt(a.priority) < @backingInt(b.priority);
        return a.order < b.order;
    }
};

const Ran = struct {
    runs: std.ArrayList(ticks.Event) = .empty,

    fn run(self: *Ran, event: ticks.Event) !void {
        try self.runs.append(std.testing.allocator, event);
    }

    /// By column alone, so what ran first in one stays first.
    fn before(_: void, a: ticks.Event, b: ticks.Event) bool {
        if (a.position.x >> 4 != b.position.x >> 4) return a.position.x >> 4 < b.position.x >> 4;
        return a.position.z >> 4 < b.position.z >> 4;
    }
};

test "delays run on while a column is in view and stand still while it is not, across restarts" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const options: storage.Store.Options = .{ .path = "ticks-model", .io_mode = .standard };
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    var model: std.ArrayList(Expected) = .empty;
    defer model.deinit(std.testing.allocator);
    var now: u64 = 0;
    var order: u64 = 0;
    var overdue: usize = 0;
    var stood: usize = 0;
    var ran_total: usize = 0;
    for (0..40) |run| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        var world: World = undefined;
        // In view much further than blocks tick.
        try world.initWith(arena.allocator(), &store, null, null, .{ .view = 8 });
        var ran: Ran = .{};
        defer ran.runs.deinit(std.testing.allocator);
        world.ticks.kinds[world.kind].handler = .init(Ran, &ran, Ran.run);
        // Short runs as well, that see little of what an earlier one left.
        for (0..if (run % 4 == 0) 300 else random.uintLessThan(usize, 20)) |_| {
            if (random.uintLessThan(u8, 12) == 0) world.player_records[0].position.x = @floatFromInt(random.intRangeAtMost(i32, -2, 2) * @as(i32, 16 * 5) + 8);
            if (random.boolean()) {
                const x = random.intRangeAtMost(i32, -14, 14) * 16 + random.intRangeAtMost(i32, 0, 1);
                const z = random.intRangeAtMost(i32, 0, 1) * 16;
                const priority: ticks.Priority = @fromBackingInt(random.intRangeAtMost(i8, -1, 1));
                const delay = random.uintLessThan(u32, 40);
                const held = for (model.items) |item| {
                    if (item.x == x and item.z == z) break true;
                } else false;
                try world.ticks.schedule(.{ .world = 0, .position = .{ .x = x, .y = -64, .z = z }, .kind = world.kind, .priority = priority }, delay);
                if (!held) try model.append(std.testing.allocator, .{ .x = x, .z = z, .priority = priority, .trigger = now + delay, .order = order });
                order += 1;
            }
            try world.move();
            var expected: std.ArrayList(Expected) = .empty;
            defer expected.deinit(std.testing.allocator);
            var at: usize = 0;
            while (at < model.items.len) {
                const item = &model.items[at];
                // One coming is loaded once its rows are here: its delays stand still until then.
                if (!world.columns.loaded(item.column())) {
                    item.trigger += 1;
                    stood += 1;
                }
                if (item.trigger <= now + 1 and world.domains.ticksBlocks(item.column())) {
                    overdue += @intFromBool(item.trigger <= now);
                    try expected.append(std.testing.allocator, model.swapRemove(at));
                } else at += 1;
            }
            std.mem.sort(Expected, expected.items, {}, Expected.before);
            ran.runs.clearRetainingCapacity();
            try world.tick();
            now += 1;
            try std.testing.expectEqual(now, world.ticks.now());
            std.mem.sort(ticks.Event, ran.runs.items, {}, Ran.before);
            try std.testing.expectEqual(expected.items.len, ran.runs.items.len);
            ran_total += ran.runs.items.len;
            for (expected.items, ran.runs.items) |item, event| {
                try std.testing.expectEqual([2]i32{ item.x, item.z }, .{ event.position.x, event.position.z });
                try std.testing.expectEqual(item.priority, event.priority);
            }
            if (random.uintLessThan(u8, 60) == 0) try world.ticks.checkpoint(try store.openSpace(Ticks.id));
        }
        try world.ticks.checkpoint(try store.openSpace(Ticks.id));
        try store.waitDurable(try store.commit(now));
    }
    try std.testing.expect(ran_total > 500 and overdue > 100 and stood > 10_000);
}

test "imported ticks run their delays from when their column first loads, in the order listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const options: storage.Store.Options = .{ .path = "ticks-import", .io_mode = .standard };
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        const workspaces = try records.Workspaces.init(arena.allocator(), store.io, .{});
        var import = try Ticks.Import.init(arena.allocator(), records.Table.init(try store.openSpace(Ticks.id), workspaces.resources));
        // A kind no plugin registers is dropped as the column loads. An overdue tick runs at once.
        try import.column(.{ .world = 0, .x = 0, .z = 0 }, &.{
            .{ .name = "test:mark", .position = .{ .x = 1, .y = 70, .z = 3 }, .delay = 3, .priority = .normal },
            .{ .name = "test:gone", .position = .{ .x = 4, .y = 70, .z = 3 }, .delay = 1, .priority = .normal },
            .{ .name = "test:mark", .position = .{ .x = 2, .y = 70, .z = 3 }, .delay = 3, .priority = .high },
            .{ .name = "test:mark", .position = .{ .x = 3, .y = 70, .z = 3 }, .delay = -5, .priority = .normal },
        });
        try std.testing.expectError(error.InvalidTick, import.column(.{ .world = 0, .x = 1, .z = 0 }, &.{.{ .name = "test:mark", .position = .{ .x = 1, .y = 70, .z = 3 }, .delay = 0, .priority = .normal }}));
        try import.finish();
        try store.waitDurable(try store.commit(0));
    }
    var store = try storage.Store.init(std.testing.allocator, io, options);
    defer store.deinit();
    var world: World = undefined;
    try world.init(arena.allocator(), &store);
    for (0..8) |_| try world.step();
    try std.testing.expectEqual(@as(usize, 3), world.recorder.count);
    try std.testing.expectEqual([3]i32{ 3, 2, 1 }, .{ world.recorder.runs[0].x, world.recorder.runs[1].x, world.recorder.runs[2].x });
    // Delays count from the tick the column loaded on, which the overdue one runs the tick after.
    try std.testing.expectEqual(world.recorder.runs[0].tick + 2, world.recorder.runs[1].tick);
    try std.testing.expectEqual(world.recorder.runs[1].tick, world.recorder.runs[2].tick);
}

test "scheduled ticks share the pages of the process past what they once had, and at the end of them fail naming themselves" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    for ([_]usize{ 64 * 1024 * 1024, Ticks.Configuration.guaranteed }, 0..) |budget, run| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var store = try storage.Store.init(std.testing.allocator, io, .{ .path = if (run == 0) "ticks-shared" else "ticks-small", .io_mode = .standard });
        defer store.deinit();
        var memory: lightning_rod.Memory = .init(std.heap.page_allocator, io);
        defer memory.deinit();
        memory.budget = budget;
        var world: World = undefined;
        try world.initNamed(arena.allocator(), &store, &memory, "test:other");
        try world.step();
        try std.testing.expectEqualStrings("ticks", world.ticks.pool.name);
        // Every block of the column the player stands in, ticked by both kinds, until there is no room.
        var scheduled: usize = 0;
        const failed = for (0..queue.column_cells * 2) |index| {
            const cell = index / 2;
            const position: ticks.Position = .{ .x = @intCast(cell % 16), .z = @intCast(cell / 16 % 16), .y = @as(i32, @intCast(cell / 256)) + queue.y_min };
            world.ticks.schedule(.{ .world = 0, .position = position, .kind = world.kind - @as(ticks.Kind, @intCast(index % 2)) }, 1000) catch |err| break err;
            scheduled += 1;
        } else unreachable;
        try std.testing.expectEqual(error.TickCapacity, failed);
        try std.testing.expect(world.ticks.pool.exhausted);
        const before = queue.Queue.mostIn(Ticks.Configuration.guaranteed);
        if (run == 0) try std.testing.expect(scheduled > before) else try std.testing.expect(scheduled <= before and scheduled > before / 2);
        // Out of room is a tick dropped, not a server stopped.
        try world.step();
    }
}

test "a column keeps room for one tick of each kind at each of its blocks, however many pages the process has" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = "ticks-column", .io_mode = .standard });
    defer store.deinit();
    var memory: lightning_rod.Memory = .init(std.heap.page_allocator, io);
    defer memory.deinit();
    // Pages for more ticks than a column of one kind can hold.
    memory.budget = 256 * 1024 * 1024;
    var world: World = undefined;
    try world.initWith(arena.allocator(), &store, &memory, null, .{ .kinds = 1 });
    try std.testing.expect(queue.Queue.mostIn(memory.budget.?) > queue.column_cells);
    try std.testing.expectEqual(queue.column_cells, world.ticks.pending.len);
    for (0..2) |_| try world.step();
    for (0..queue.column_cells) |cell| {
        const position: ticks.Position = .{ .x = @intCast(cell % 16), .z = @intCast(cell / 16 % 16), .y = @as(i32, @intCast(cell / 256)) + queue.y_min };
        try world.ticks.schedule(.{ .world = 0, .position = position, .kind = world.kind }, 1000);
    }
    // The whole column is saved as it leaves and read back as it comes again.
    world.away();
    try world.step();
    try std.testing.expectEqual(@as(u32, 0), world.ticks.queue.used);
    world.player_records[0].position = .{ .x = 8, .y = 64, .z = 8 };
    for (0..2) |_| try world.step();
    try std.testing.expectEqual(@as(u32, queue.column_cells), world.ticks.queue.used);
    for ([_]i32{ queue.y_min, queue.y_end - 1 }) |y| try std.testing.expect(world.ticks.scheduled(.{ .world = 0, .position = .{ .x = 15, .y = y, .z = 15 }, .kind = world.kind }));
}
