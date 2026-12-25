const std = @import("std");
const lightning_rod = @import("lightning_rod");
const storage = @import("storage");

const Database = struct {
    deterministic: *storage.system.DeterministicIo,
    path: []const u8 = "world",
    store: storage.Store,

    fn init() !Database {
        const deterministic = try std.testing.allocator.create(storage.system.DeterministicIo);
        errdefer std.testing.allocator.destroy(deterministic);
        deterministic.* = try .init(std.testing.allocator, .{ .threads = true });
        errdefer deterministic.deinit();
        return .{ .deterministic = deterministic, .store = try storage.Store.init(std.testing.allocator, deterministic.io(), .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = 1024 }) };
    }
    fn deinit(self: *Database) void {
        self.store.deinit();
        self.deterministic.deinit();
        std.testing.allocator.destroy(self.deterministic);
    }
};
fn deadline() std.Io.Clock.Timestamp {
    return .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromSeconds(5) });
}

test "scoped simulations stage each tick for one coordinated commit" {
    var database = try Database.init();
    defer database.deinit();
    const directory = try database.store.openSpace("worlds");
    var scopes = [_]storage.Scope{ try .create(directory), try .create(directory) };
    const plugins = .{lightning_rod.plugin.configured(Probe, .{})};
    const Simulation = lightning_rod.Simulation(@TypeOf(plugins));
    var simulations: [2]*Simulation = undefined;
    var initialized: usize = 0;
    defer for (simulations[0..initialized]) |simulation| {
        simulation.unload(deadline()) catch unreachable;
        simulation.deinit(std.testing.allocator);
    };
    for (&simulations, &scopes) |*simulation, *scope| {
        simulation.* = try Simulation.init(std.testing.allocator, database.store.io, &database.store, .{
            .scope = scope,
        });
        initialized += 1;
        try simulation.*.initialize(plugins, .{});
    }
    try simulations[0].tick(.{ .milliseconds = 0 });
    try simulations[1].tick(.{ .milliseconds = 0 });
    try simulations[1].tick(.{ .milliseconds = 0 });
    // Each tick staged, none committed: the owner commits them together.
    try std.testing.expectEqual(@as(u64, 0), database.store.lastTick());
    try std.testing.expectEqual(@as(u64, 1), scopes[0].tick);
    try std.testing.expectEqual(@as(u64, 2), scopes[1].tick);
    try database.store.waitDurable(try database.store.commit(1));
    try std.testing.expectEqual(@as(usize, 1), simulations[0].get(Probe).checkpoints);
    try std.testing.expectEqual(@as(usize, 2), simulations[1].get(Probe).checkpoints);
    for (&scopes, 0..) |scope, index| {
        const restored = try storage.Scope.open(directory, scope.page);
        try std.testing.expectEqual(@as(u64, index + 1), restored.tick);
    }
}
const Probe = struct {
    pub const id = "test:checkpoint";
    pub const Configuration = struct {};
    pub const Dependencies = struct { persistence: *storage.Store };
    deps: Dependencies,
    value: u64 = 0,
    saved: u64 = 0,
    checkpoints: usize = 0,
    fail_at: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *Probe) !void {
        self.value += 1;
        if (self.value == self.fail_at) return error.TickFailed;
    }

    pub fn checkpoint(self: *Probe) !void {
        self.saved = self.value;
        self.checkpoints += 1;
    }
};

test "shutdown does not save state from a failed tick" {
    var database = try Database.init();
    defer database.deinit();
    const plugins = .{lightning_rod.plugin.configured(Probe, .{})};
    const simulation = try lightning_rod.Simulation(@TypeOf(plugins)).init(std.testing.allocator, database.store.io, &database.store, .{ .memory_bytes = 16 * 1024, .temporary_bytes = 1024, .metrics = .{ .enabled = false } });
    defer simulation.deinit(std.testing.allocator);
    try simulation.initialize(plugins, .{});
    const probe = simulation.get(Probe);
    probe.fail_at = 3;
    try simulation.tick(.{ .milliseconds = 0 });
    try simulation.tick(.{ .milliseconds = 0 });
    try std.testing.expectError(error.TickFailed, simulation.tick(.{ .milliseconds = 0 }));
    try simulation.close(deadline());
    try std.testing.expectEqual(@as(u64, 2), database.store.durableTick());
    try std.testing.expectEqual(@as(u64, 2), probe.saved);
}

const FirstSave = struct {
    pub const id = "test:first_save";
    pub const Configuration = struct {};
    value: u8 = 0,

    pub fn init(allocator: std.mem.Allocator) !*FirstSave {
        const self = try allocator.create(FirstSave);
        self.* = .{};
        return self;
    }
    pub fn tick(self: *FirstSave) void {
        self.value += 1;
    }
    pub fn checkpoint(self: *FirstSave, space: storage.Space) !void {
        const root = try space.getRoot() orelse blk: {
            var ids: [1]storage.PageId = undefined;
            try space.allocatePages(&ids);
            try space.setRoot(ids[0]);
            break :blk ids[0];
        };
        const page: storage.Page = @splat(self.value);
        try space.writePages(&.{.{ .id = root, .source = &page }});
    }
};
const SecondSave = struct {
    pub const id = "test:second_save";
    pub const Configuration = struct {};
    pub const Dependencies = struct { first: *FirstSave };
    deps: Dependencies,
    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*SecondSave {
        const self = try allocator.create(SecondSave);
        self.* = .{ .deps = deps };
        return self;
    }
    pub fn checkpoint(self: *SecondSave) !void {
        if (self.deps.first.value == 2) return error.InjectedCheckpointFailure;
    }
};

test "a failed plugin save cannot publish an earlier plugin's staged pages" {
    var database = try Database.init();
    defer database.deinit();
    const plugins = .{ lightning_rod.plugin.configured(FirstSave, .{}), lightning_rod.plugin.configured(SecondSave, .{}) };
    const simulation = try lightning_rod.Simulation(@TypeOf(plugins)).init(std.testing.allocator, database.store.io, &database.store, .{ .memory_bytes = 16 * 1024, .temporary_bytes = 1024, .metrics = .{ .enabled = false } });
    try simulation.initialize(plugins, .{});
    try simulation.tick(.{ .milliseconds = 0 });
    try std.testing.expectError(error.InjectedCheckpointFailure, simulation.tick(.{ .milliseconds = 0 }));
    try simulation.close(deadline());
    simulation.deinit(std.testing.allocator);
    database.store.deinit();
    database.store = try storage.Store.init(std.testing.allocator, database.deterministic.io(), .{ .path = database.path, .io_mode = .standard, .maximum_wal_pages = 1024 });
    try std.testing.expectEqual(@as(u64, 1), database.store.lastTick());
    const space = try database.store.openSpace(FirstSave.id);
    var page: storage.Page = undefined;
    try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &page }});
    for (page) |byte| try std.testing.expectEqual(@as(u8, 1), byte);
}

/// Commits nothing, as a keeper on another thread takes a tick's commit and nobody waits for it.
const Handed = struct {
    tick: u64 = 0,

    fn owned(_: *anyopaque) bool {
        return false;
    }
    fn commit(context: *anyopaque, tick: u64) storage.Error!storage.CommitId {
        const self: *Handed = @ptrCast(@alignCast(context));
        self.tick = tick;
        return @fromBackingInt(@intCast(tick));
    }
    fn wait(_: *anyopaque, _: storage.CommitId, _: ?std.Io.Clock.Timestamp) storage.Error!void {}
    fn state(context: *anyopaque) storage.Journal.State {
        const self: *Handed = @ptrCast(@alignCast(context));
        return .{ .tick = self.tick, .durable = self.tick, .commits = self.tick, .written = true };
    }
};
const SpaceSave = struct {
    pub const id = "test:space_save";
    pub const Configuration = struct {};
    saved_in: ?storage.Space = null,

    pub fn init(allocator: std.mem.Allocator) !*SpaceSave {
        const self = try allocator.create(SpaceSave);
        self.* = .{};
        return self;
    }
    pub fn checkpoint(self: *SpaceSave, space: storage.Space) !void {
        self.saved_in = space;
    }
};

test "a tick ends while another thread writes pages of the store" {
    var database = try Database.init();
    defer database.deinit();
    const plugins = .{ lightning_rod.plugin.configured(Probe, .{}), lightning_rod.plugin.configured(SpaceSave, .{}) };
    const Simulation = lightning_rod.Simulation(@TypeOf(plugins));
    const simulation = try Simulation.init(std.testing.allocator, database.store.io, &database.store, .{ .memory_bytes = 16 * 1024, .temporary_bytes = 1024, .metrics = .{ .enabled = false } });
    defer simulation.deinit(std.testing.allocator);
    try simulation.initialize(plugins, .{});
    const saving = simulation.get(SpaceSave);

    var handed: Handed = .{};
    const journal: storage.Journal = .{ .context = &handed, .owned = Handed.owned, .commit = Handed.commit, .wait = Handed.wait, .state = Handed.state };
    database.store.journal = &journal;
    // As while the keeper's write is with the disk: the store's lock is free, its writer is not.
    database.store.writer = std.math.maxInt(std.Thread.Id);
    const Ticking = struct {
        simulation: *Simulation,
        ended: std.Io.Event = .unset,
        result: anyerror!void = {},

        fn run(self: *@This()) void {
            self.result = self.simulation.tick(.{ .milliseconds = 0 });
            self.ended.set(std.testing.io);
        }
    };
    var ticking: Ticking = .{ .simulation = simulation };
    const thread = try std.Thread.spawn(.{}, Ticking.run, .{&ticking});
    const waited = ticking.ended.waitTimeout(std.testing.io, .{ .deadline = deadline() });
    // Gone before anything is expected, so a tick that did wait ends too.
    database.store.mutex.lockUncancelable(database.store.io);
    database.store.writer = 0;
    database.store.writer_available.broadcast(database.store.io);
    database.store.mutex.unlock(database.store.io);
    thread.join();
    database.store.journal = null;
    try simulation.unload(deadline());
    try waited;
    try ticking.result;
    try std.testing.expectEqual(@as(u64, 1), handed.tick);
    try std.testing.expectEqual((try database.store.openSpace(SpaceSave.id)).id, saving.saved_in.?.id);
}
