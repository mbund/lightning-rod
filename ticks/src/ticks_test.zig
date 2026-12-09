const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const Players = @import("players").players.Players;
const Domains = @import("domains").domains.Domains;
const ticks = @import("ticks.zig");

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
    ticks: *Ticks,
    recorder: Recorder = .{},
    kind: ticks.Kind,

    fn init(self: *World, allocator: std.mem.Allocator, store: *storage.Store) !void {
        return self.initNamed(allocator, store, null);
    }

    /// Registers a kind named `before` ahead of the marking kind, as a server whose plugins changed.
    fn initNamed(self: *World, allocator: std.mem.Allocator, store: *storage.Store, before: ?[]const u8) !void {
        self.player_records = .{.{ .handle = .{ .index = 0, .generation = 1 }, .world = 0, .position = .{ .x = 8, .y = 64, .z = 8 } }};
        self.plugin = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 2 }, .spawn_world = 0, .records = &self.player_records, .dig_handlers = &.{} };
        try self.plugin.initIndexes(allocator);
        try self.plugin.rebuildIndexes();
        self.domains = try Domains.init(allocator, .{}, .{ .players = &self.plugin });
        const workspaces = try records.Workspaces.init(allocator, store.io, .{});
        self.ticks = try Ticks.init(allocator, .{ .memory = 2 * 1024 * 1024, .per_tick = 64 }, .{ .domains = self.domains, .record_workspaces = workspaces, .storage = try store.openSpace(Ticks.id) });
        self.recorder = .{ .owner = self.ticks };
        if (before) |name| _ = try self.ticks.register(name, .block, .init(Recorder, &self.recorder, Recorder.run));
        self.kind = try self.ticks.register("test:mark", .block, .init(Recorder, &self.recorder, Recorder.run));
    }

    fn step(self: *World) !void {
        self.domains.tick();
        try self.ticks.tick();
    }

    fn away(self: *World) void {
        self.player_records[0].position = .{ .x = 8000, .y = 64, .z = 8 };
    }
};

fn mark(world: *World, x: i32, priority: ticks.Priority) ticks.Event {
    return .{ .world = 0, .position = .{ .x = x, .y = 70, .z = 3 }, .kind = world.kind, .priority = priority };
}

test "scheduled ticks run in the ticking domain after their delay in vanilla order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/ticks", .{directory.sub_path}) });
    defer store.deinit();
    var world: World = undefined;
    try world.init(arena.allocator(), &store);
    try world.step();
    try world.ticks.schedule(mark(&world, 1, .normal), 3);
    try world.ticks.schedule(mark(&world, 2, .high), 3);
    try world.ticks.schedule(mark(&world, 3, .normal), 1);
    // A second tick of the kind at the block keeps the first one's time.
    try world.ticks.schedule(mark(&world, 3, .normal), 9);
    try std.testing.expect(world.ticks.scheduled(mark(&world, 1, .low)));
    const start = world.ticks.now();
    for (0..4) |_| try world.step();
    try std.testing.expectEqual(@as(usize, 3), world.recorder.count);
    try std.testing.expectEqual(@as(i32, 3), world.recorder.runs[0].x);
    try std.testing.expectEqual(start + 1, world.recorder.runs[0].tick);
    try std.testing.expectEqual([2]i32{ 2, 1 }, .{ world.recorder.runs[1].x, world.recorder.runs[2].x });
    try std.testing.expectEqual(start + 3, world.recorder.runs[1].tick);
}

test "ticks of a column that stops ticking wait, survive a restart and resume their delay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    const options: storage.Store.Options = .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/ticks-restart", .{directory.sub_path}) };
    {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
        defer store.deinit();
        var world: World = undefined;
        try world.init(arena.allocator(), &store);
        try world.step();
        try world.ticks.schedule(mark(&world, 5, .normal), 6);
        try world.step();
        try world.step();
        // Four ticks are left when the player walks away.
        world.away();
        for (0..50) |_| try world.step();
        try std.testing.expectEqual(@as(usize, 0), world.recorder.count);
        try world.ticks.checkpoint(try store.openSpace(Ticks.id));
        try store.waitDurable(try store.commit(1));
        // The saved column left memory.
        try std.testing.expectEqual(@as(u32, 0), world.ticks.queue.used);
    }
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
    defer store.deinit();
    var world: World = undefined;
    try world.init(arena.allocator(), &store);
    try world.step();
    const start = world.ticks.now();
    for (0..6) |_| try world.step();
    try std.testing.expectEqual(@as(usize, 1), world.recorder.count);
    try std.testing.expectEqual(@as(i32, 5), world.recorder.runs[0].x);
    // Read on the first tick before time moves, so the four ticks left count from the tick before.
    try std.testing.expectEqual(start + 3, world.recorder.runs[0].tick);
}

test "saved ticks keep their kind by name when kinds register in another order or go away" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    const options: storage.Store.Options = .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/ticks-kinds", .{directory.sub_path}) };
    for (0..3) |run| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
        defer store.deinit();
        var world: World = undefined;
        // The first run registers a kind the others do not, so the marking kind moves, and the
        // last registers one new to the world.
        try world.initNamed(arena.allocator(), &store, switch (run) {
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
        try store.waitDurable(try store.commit(run + 1));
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
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    const options: storage.Store.Options = .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/ticks-model", .{directory.sub_path}) };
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
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
        defer store.deinit();
        var world: World = undefined;
        try world.init(arena.allocator(), &store);
        // In view much further than blocks tick.
        world.plugin.config = .{ .render_distance = 8, .simulation_distance = 2 };
        world.domains = try Domains.init(arena.allocator(), .{}, .{ .players = &world.plugin });
        world.ticks.deps.domains = world.domains;
        world.ticks.queue.rows = try arena.allocator().alloc(@TypeOf(world.ticks.queue.rows[0]), world.domains.simulation.capacity());
        @memset(world.ticks.queue.rows, .{});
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
            world.domains.tick();
            var expected: std.ArrayList(Expected) = .empty;
            defer expected.deinit(std.testing.allocator);
            var at: usize = 0;
            while (at < model.items.len) {
                const item = &model.items[at];
                if (!world.domains.view.reached(item.column(), .loaded)) {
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
            try world.ticks.tick();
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
        try store.waitDurable(try store.commit(run + 1));
    }
    try std.testing.expect(ran_total > 500 and overdue > 100 and stood > 10_000);
}

test "imported ticks run their delays from when their column first loads, in the order listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    const options: storage.Store.Options = .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/ticks-import", .{directory.sub_path}) };
    {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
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
        try store.waitDurable(try store.commit(1));
    }
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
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
