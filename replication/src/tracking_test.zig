//! The tracking layer against a brute-force oracle: players and entities moving, spawning,
//! leaving, reconnecting, respawning and changing view distance at random, with every change
//! accepted, partly accepted, or more of them than the work holds.

const std = @import("std");
const entities = @import("entities");
const Players = @import("players").players.Players;
const Tracking = @import("tracking.zig").Tracking;
const minecraft = @import("minecraft_model");

const Fixture = struct {
    entities: *entities.Entities,
    records: []Players.Player,
    players: Players,
    tracking: *Tracking,
    modes: []minecraft.GameMode,
    random: std.Random.DefaultPrng,
    next_id: u64 = 1,
    live: std.ArrayList(u64) = .empty,
    allocator: std.mem.Allocator,
    /// Entities of kind 3 sleep along straight paths, boxed, as arrows do.
    plans: []Plan,
    now: u64 = 0,
    sleepy: bool = false,
    /// How far players walk a tick at most, before any jump.
    stride: f64 = 6,

    const Plan = struct { start: [3]f64 = .{ 0, 0, 0 }, velocity: [3]f64 = .{ 0, 0, 0 }, since: u64 = 0 };
    const swept_kind = 3;
    fn init(self: *Fixture, allocator: std.mem.Allocator, count: usize, work: u32, seed: u64) !void {
        const records = try allocator.alloc(Players.Player, count);
        for (records, 0..) |*player, index| player.* = .{ .handle = .{ .index = @intCast(index), .generation = 1 }, .uuid = index + 1, .stage = .ready, .position = .{ .x = 0, .y = 64, .z = 0 } };
        self.* = .{
            .entities = try entities.Entities.allocate(allocator, std.testing.io, .{ .memory = 1024 * entities.pool.page_bytes }, undefined),
            .records = records,
            .players = .{ .deps = undefined, .config = .{ .maximum = count, .render_distance = 6 }, .spawn_world = 0, .records = records, .dig_handlers = &.{} },
            .tracking = undefined,
            .modes = try allocator.alloc(minecraft.GameMode, count),
            .plans = undefined,
            .random = .init(seed),
            .allocator = allocator,
        };
        @memset(self.modes, .survival);
        try self.entities.sleeping.register(.of(&.{swept_kind}), .{ .context = self, .now = sleeperNow, .woken = sleepersWoken, .present = sleeperPresent });
        self.players.setRules(.init(Fixture, self, gameMode, spawnWorld, spawnPoint));
        // Its players place themselves among these entities.
        self.players.entities = self.entities;
        try self.players.initIndexes(allocator);
        try self.players.rebuildIndexes();
        self.tracking = try Tracking.init(allocator, .{ .work = work }, .{ .entities = self.entities, .players = &self.players });
        _ = try self.tracking.register(.{ .kinds = .of(&.{1}), .range = 96 });
        _ = try self.tracking.register(.{ .kinds = .of(&.{2}), .range = 160, .max_range = 240 });
        self.plans = try allocator.alloc(Plan, self.entities.directory.capacity());
        @memset(self.plans, .{});
        _ = try self.tracking.register(.{ .kinds = .of(&.{swept_kind}), .range = 64 });
    }

    fn sleeperNow(context: *anyopaque) u64 {
        const self: *Fixture = @ptrCast(@alignCast(context));
        return self.now;
    }

    fn sleepersWoken(_: *anyopaque, _: []const u32) anyerror!void {}

    /// Where a sleeping entity is now, along its plan.
    fn sleeperPresent(context: *anyopaque, slot: u32) anyerror![3]f64 {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const plan = self.plans[slot];
        const ticks: f64 = @floatFromInt(self.now - plan.since);
        return .{ plan.start[0] + plan.velocity[0] * ticks, plan.start[1], plan.start[2] + plan.velocity[2] * ticks };
    }

    fn gameMode(self: *Fixture, slot: usize) minecraft.GameMode {
        return self.modes[slot];
    }

    fn spawnWorld(_: *Fixture) u32 {
        return 0;
    }

    fn spawnPoint(_: *Fixture, _: *const Players.Player) anyerror!?Players.Rules.Spawn {
        return null;
    }

    fn point(self: *Fixture) [3]f64 {
        const random = self.random.random();
        return .{ (random.float(f64) - 0.5) * 600, 64, (random.float(f64) - 0.5) * 600 };
    }

    fn spawn(self: *Fixture) !void {
        const id = self.next_id;
        self.next_id += 1;
        const kind: u32 = if (self.sleepy and self.random.random().uintLessThan(u8, 3) == 0) swept_kind else if (self.random.random().boolean()) 1 else 2;
        _ = try self.entities.enter(id, kind);
        try self.entities.places.insert(id, 0, self.point(), .{ .kind = kind, .half_width = 0.25, .height = 0.5 });
        self.plans[self.entities.directory.slotOf(id).?] = .{};
        try self.live.append(self.allocator, id);
    }

    fn despawn(self: *Fixture, at: usize) void {
        const id = self.live.swapRemove(at);
        const slot = self.entities.directory.slotOf(id).?;
        _ = self.entities.places.space.unbox(slot);
        self.entities.places.remove(id);
        self.entities.leave(slot);
    }

    /// One tick of random change.
    fn shake(self: *Fixture) !void {
        const random = self.random.random();
        for (self.records) |*player| {
            switch (random.uintLessThan(u8, 40)) {
                0 => player.position = .{ .x = (random.float(f64) - 0.5) * 600, .y = 64, .z = (random.float(f64) - 0.5) * 600 },
                1 => player.view_distance = random.intRangeAtMost(i32, 2, 10),
                2 => player.stage = if (player.stage == .ready) .respawn else .ready,
                3 => player.life += 1,
                4 => player.handle.?.generation += 1,
                else => {
                    player.position.x += (random.float(f64) - 0.5) * self.stride;
                    player.position.z += (random.float(f64) - 0.5) * self.stride;
                },
            }
        }
        try self.players.rebuildIndexes();
        self.now += 1;
        try self.stir();
    }

    /// Entities alone move, come and go, as they do while they tick.
    fn stir(self: *Fixture) !void {
        const random = self.random.random();
        for (self.live.items) |id| {
            if (random.uintLessThan(u8, 3) != 0) continue;
            // A sleeping one moves along its plan alone.
            const at = (self.entities.places.space.get(id) orelse continue).position;
            const far = random.uintLessThan(u8, 50) == 0;
            const next: [3]f64 = if (far) self.point() else .{ at[0] + (random.float(f64) - 0.5) * 2, at[1], at[2] + (random.float(f64) - 0.5) * 2 };
            try self.entities.places.moveById(id, 0, next);
        }
        for (0..random.uintLessThan(usize, 4)) |_| try self.spawn();
        if (self.live.items.len > 0 and random.boolean()) self.despawn(random.uintLessThan(usize, self.live.items.len));
    }

    /// Accepts every change, or only those for some players.
    fn deliver(self: *Fixture, accept: *const fn (usize) bool) void {
        const tracking = self.tracking;
        const words = tracking.row_words;
        var spawned: [32]usize = undefined;
        var removed: [32]usize = undefined;
        for (0..tracking.tracker_count) |tracker| {
            var changes = tracking.changesOf(@intCast(tracker));
            while (changes.next()) |change| {
                @memset(spawned[0..words], 0);
                @memset(removed[0..words], 0);
                for (0..self.records.len) |player| {
                    if (!accept(player)) continue;
                    if (change.spawn.contains(player)) spawned[player / 64] |= @as(usize, 1) << @intCast(player % 64);
                    if (change.remove.contains(player)) removed[player / 64] |= @as(usize, 1) << @intCast(player % 64);
                }
                tracking.confirm(change.slot, .{ .words = spawned[0..words], .capacity = self.records.len }, .{ .words = removed[0..words], .capacity = self.records.len });
            }
        }
    }
};

fn everyone(_: usize) bool {
    return true;
}

test "more changes than the work holds sweep everything near every player" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(arena.allocator(), 6, 4, 11);
    for (0..150) |_| try fixture.spawn();
    for (0..120) |_| {
        try fixture.shake();
        try fixture.tracking.tick();
        fixture.deliver(&everyone);
        try fixture.tracking.check();
    }
}

test "past 512 players, with as many ranges as a server has, a tile takes more than a page" {
    for ([_]usize{ 513, 641, 1100 }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fixture: Fixture = undefined;
        try fixture.init(arena.allocator(), count, 1 << 20, count);
        for ([_]u32{ 32, 48, 80, 112 }, 4..) |range, kind| _ = try fixture.tracking.register(.{ .kinds = .of(&.{@intCast(kind)}), .range = range });
        for (0..30) |_| try fixture.spawn();
        for (0..2) |_| {
            try fixture.shake();
            try fixture.tracking.tick();
            fixture.deliver(&everyone);
            try fixture.tracking.check();
        }
    }
}
