//! The roll: a settle commits the store's pages and the log begins its next segment, which takes
//! its name once the one before is synced whole. Nothing waits on a sync for it, so a crash may come
//! at any of its steps, and a store may be durable past the log. Each operation is a case of its
//! own, and the cases are dealt to `roll.shards` test binaries that run side by side.

const std = @import("std");
const records = @import("records");
const storage = @import("storage");
const keeper_test_fixture = @import("keeper_test_fixture.zig");

const testing = std.testing;
const Keeper = records.Keeper;
const DeterministicIo = storage.system.DeterministicIo;
const SimulatedDisk = storage.system.SimulatedDisk;
const keys = keeper_test_fixture.keys;
const Model = keeper_test_fixture.Model;
const World = keeper_test_fixture.World;
const keyOf = keeper_test_fixture.keyOf;
const valueOf = keeper_test_fixture.valueOf;
const expectHolds = keeper_test_fixture.expectHolds;
const copyFiles = keeper_test_fixture.copyFiles;
const write = keeper_test_fixture.write;
const writeFew = keeper_test_fixture.writeFew;

const roll = @import("roll");

/// Whether the `index`th case is this binary's.
fn mine(index: usize) bool {
    return index % roll.shards == roll.shard;
}

/// Syncs take two ticks and the WAL is small: a settle comes every few dozen ticks, and the roll
/// it begins outlives it by several.
const rolling_sync_ns = 100 * std.time.ns_per_ms;
/// How long the syncs of a rolling world take.
const Timing = struct { sync_ns: u64 = rolling_sync_ns, sync_block_ns: u64 = 0 };
/// Syncs that take as long as the blocks they flush: the store's commit, a WAL of dirty pages,
/// outlasts a roll, a block or two of the log.
const flushing: Timing = .{ .sync_ns = 10 * std.time.ns_per_ms, .sync_block_ns = 20 * std.time.ns_per_ms };
const rolling_options: World.Options = .{ .wal_pages = 32, .checkpoint_bytes = 1 << 40 };
/// Writes a tick after the first settle until a settle comes while a roll is under way.
const burst_writes = 4;
const crash_modes = std.enums.values(SimulatedDisk.Mode);
const next_name = "world.log.next";
/// Images of a recovery cut again, taken in one open of it.
const again_max = 24;
/// Disks at once: the world, its cut in every mode, the copy each recovers from, and the images
/// of a recovery cut again with the copy that recovers each.
const rolling_disks = 1 + crash_modes.len + 1 + again_max + 2;

/// A world written every tick on a disk whose syncs take time, with the model as of every tick.
const Rolling = struct {
    deterministic: DeterministicIo,
    world: World = undefined,
    damage: storage.Damage = .{},
    prng: std.Random.DefaultPrng,
    model: Model = .{},
    states: std.ArrayList(Model) = .empty,
    count: u32 = 0,
    tick: u64 = 0,
    /// Settles seen, and whether one came while a roll was under way.
    settles: usize = 0,
    settled_in_roll: bool = false,
    running: bool = false,

    fn init(self: *Rolling, seed: u64, timing: Timing) !void {
        self.* = .{ .deterministic = try .init(testing.allocator, .{ .seed = seed, .bounds = .{ .disks_max = rolling_disks }, .faults = .{ .sync_ns = timing.sync_ns, .sync_block_ns = timing.sync_block_ns } }), .prng = .init(seed) };
        errdefer self.deterministic.deinit();
        var options = rolling_options;
        options.simulated = self.deterministic.disk;
        options.damage = &self.damage;
        try self.world.openWith(self.deterministic.io(), options);
        errdefer self.world.close();
        try self.states.append(testing.allocator, self.model);
        try self.world.keeper.start();
        self.running = true;
    }

    /// As a crash leaves the files.
    fn deinit(self: *Rolling) void {
        if (self.running) self.world.keeper.abandon();
        self.world.close();
        self.states.deinit(testing.allocator);
        self.deterministic.deinit();
    }

    /// One tick: rows, a commit, the keeper's and maintenance's turns, then 50 ms.
    fn step(self: *Rolling) !void {
        const random = self.prng.random();
        const keeper = self.world.keeper;
        const segment = keeper.log.segment;
        const settled = keeper.settled_end;
        const writes: usize = if (self.settles >= 1 and !self.settled_in_roll) burst_writes else 1;
        for (0..writes) |_| try writeFew(&self.world.tables, &self.model, random, &self.count);
        self.tick += 1;
        _ = try self.world.store.commit(self.tick);
        try self.states.append(testing.allocator, self.model);
        for (0..1 + random.uintLessThan(usize, 3)) |_| _ = keeper.step(1 + random.uintLessThan(usize, 8));
        while (try self.world.store.maintain() == .progressed) {}
        try self.deterministic.io().sleep(.fromMilliseconds(50), .awake);
        try keeper.check();
        if (keeper.settled_end != settled) {
            self.settles += 1;
            // A settle with no roll under way begins one.
            if (keeper.log.segment == segment) self.settled_in_roll = true;
        }
    }

    /// No roll under way, the store's last commit durable, and the segments before the one
    /// written cut.
    fn rolled(self: *Rolling) bool {
        const keeper = self.world.keeper;
        return keeper.roll == .none and keeper.settling == null and keeper.log.oldest == keeper.log.segment;
    }
};

/// Disk operations from the first of the tick a settle came in to the cut that ended its roll.
const Window = struct { first: u64, last: u64, first_tick: u64, last_tick: u64 };

/// The run every test of the roll repeats: the window of the first settle, and if no settle came
/// in the middle of its roll, the window of the first roll one came in the middle of.
const Scenario = struct {
    windows: [2]Window,
    count: usize,
    ticks: u64,
    timing: Timing,
    /// Whether a roll ever ended with the store's commit not yet durable.
    waited_store: bool,

    fn of(seed: u64, timing: Timing) !Scenario {
        var rolling: Rolling = undefined;
        try rolling.init(seed, timing);
        defer rolling.deinit();
        var result: Scenario = undefined;
        result.count = 0;
        result.timing = timing;
        result.waited_store = false;
        // A roll that ends before the store's commit is durable never has a settle come in it.
        var covered = timing.sync_block_ns != 0;
        var open: ?Window = null;
        var had_settle_in_roll = false;
        while (result.count == 0 or !covered) {
            try testing.expect(rolling.tick < 400);
            const before = rolling.deterministic.disk.operations;
            const settles = rolling.settles;
            const in_roll = rolling.settled_in_roll;
            try rolling.step();
            const keeper = rolling.world.keeper;
            if (keeper.roll == .none and keeper.settling != null and keeper.log.oldest < keeper.log.segment) result.waited_store = true;
            if (rolling.settles != settles) {
                if (open == null) open = .{ .first = before + 1, .last = 0, .first_tick = rolling.tick, .last_tick = 0 };
                if (rolling.settled_in_roll and !in_roll) had_settle_in_roll = true;
            }
            if (open) |*window| if (rolling.rolled()) {
                window.last = rolling.deterministic.disk.operations;
                window.last_tick = rolling.tick;
                if (result.count == 0 or had_settle_in_roll) {
                    result.windows[result.count] = window.*;
                    result.count += 1;
                    covered = covered or had_settle_in_roll;
                }
                open = null;
                had_settle_in_roll = false;
            };
        }
        result.ticks = rolling.tick;
        return result;
    }
};

/// The disk as a power cut at one operation leaves it, in every mode, and the ticks a recovery
/// must give one of: at least the last acknowledged durable, at most the last committed.
const Cut = struct {
    target: u64,
    keeper: *Keeper,
    images: [crash_modes.len]*SimulatedDisk = undefined,
    durable: u64 = 0,
    committed: u64 = 0,
    taken: bool = false,

    fn hook(self: *Cut) SimulatedDisk.Hook {
        return .{ .context = self, .run = take };
    }

    fn take(context: *anyopaque, disk: *SimulatedDisk) void {
        const self: *Cut = @ptrCast(@alignCast(context));
        if (disk.operations != self.target) return;
        for (&self.images, crash_modes) |*image, mode| image.* = disk.image(.{ .mode = mode, .seed = self.target });
        self.durable = self.keeper.durable_tick.load(.acquire);
        self.committed = self.keeper.tick.load(.acquire);
        self.taken = true;
    }
};

/// Images of a recovery at each of its operations from `first` on, in one open: the `at`th
/// operation of the recovery in the mode `crash_modes[(base + at) % crash_modes.len]`.
const Again = struct {
    /// The disk's operations as the recovery began.
    start: u64,
    first: u64,
    count: usize,
    base: u64,
    images: [again_max]?*SimulatedDisk = @splat(null),

    fn hook(self: *Again) SimulatedDisk.Hook {
        return .{ .context = self, .run = take };
    }

    fn take(context: *anyopaque, disk: *SimulatedDisk) void {
        const self: *Again = @ptrCast(@alignCast(context));
        const at = disk.operations - self.start;
        if (at < self.first or at >= self.first + self.count) return;
        self.images[at - self.first] = disk.image(.{ .mode = crash_modes[(self.base + at) % crash_modes.len], .seed = disk.operations });
    }
};

fn exists(io: std.Io, name: []const u8) !bool {
    const file = std.Io.Dir.cwd().openFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    file.close(io);
    return true;
}

fn openRolling(world: *World, deterministic: *DeterministicIo) !void {
    var options = rolling_options;
    options.simulated = deterministic.disk;
    try world.openWith(deterministic.io(), options);
}

/// What a crash left recovers one tick from `durable` to `committed`, exactly as the model was
/// then, with no next segment left over, and goes on from there if asked. The disk operations
/// the recovery took.
fn expectRecovery(image: *SimulatedDisk, durable: u64, committed: u64, states: []const Model, salt: u64, go_on: bool) !u64 {
    var restarted: DeterministicIo = try .init(testing.allocator, .{ .seed = salt, .disk = image.image(.{ .mode = .persist, .power = false }), .faults = .{ .sync_ns = rolling_sync_ns } });
    defer restarted.deinit();
    const before = restarted.disk.operations;
    var world: World = undefined;
    try openRolling(&world, &restarted);
    defer world.close();
    const held = world.store.lastTick();
    if (held < durable or held > committed) {
        std.debug.print("recovered tick {d}, wanted {d} to {d}\n", .{ held, durable, committed });
        return error.TestUnexpectedResult;
    }
    try expectHolds(&world.tables, &states[held]);
    try testing.expect(!try exists(restarted.io(), next_name));
    const operations = restarted.disk.operations - before;
    if (go_on) try goOn(&world, restarted.disk, held, states[held], salt);
    return operations;
}

/// Ticks written after a recovery and made durable are there after a crash, and after one more:
/// nothing the log held past what the recovery took up is read as a later entry. From the world
/// as it was recovered.
fn goOn(recovered: *World, recovered_disk: *SimulatedDisk, held: u64, from: Model, salt: u64) !void {
    var prng: std.Random.DefaultPrng = .init(salt);
    const random = prng.random();
    var model = from;
    // Values no tick before wrote.
    var count: u32 = 1 << 24;
    var tick = held;
    var disk = try writeAndCrash(recovered, recovered_disk, &model, random, &count, &tick, salt);
    for (1..3) |round| {
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = salt +% round, .disk = disk, .faults = .{ .sync_ns = rolling_sync_ns } });
        defer deterministic.deinit();
        var world: World = undefined;
        try openRolling(&world, &deterministic);
        defer world.close();
        try testing.expectEqual(tick, world.store.lastTick());
        try expectHolds(&world.tables, &model);
        if (round == 2) return;
        disk = try writeAndCrash(&world, deterministic.disk, &model, random, &count, &tick, salt +% round);
    }
}

/// Three ticks written and made durable, then a crash in a mode the salt chooses: the disk it
/// leaves. The keeper is abandoned, as a crash leaves it.
fn writeAndCrash(world: *World, disk: *SimulatedDisk, model: *Model, random: std.Random, count: *u32, tick: *u64, salt: u64) !*SimulatedDisk {
    try world.keeper.start();
    for (0..3) |_| {
        try writeFew(&world.tables, model, random, count);
        tick.* += 1;
        _ = try world.store.commit(tick.*);
        _ = world.keeper.step(std.math.maxInt(usize));
    }
    try world.store.waitDurable(world.store.lastCommit());
    const image = disk.image(.{ .mode = crash_modes[salt % crash_modes.len], .seed = salt });
    world.keeper.abandon();
    return image;
}

/// Every image of a cut recovers and goes on, and power cut again at each operation of the
/// recovery of one of them recovers as well.
fn expectCutRecovers(cut: *const Cut, states: []const Model) !void {
    for (cut.images, 0..) |image, index| {
        const salt = cut.target *% crash_modes.len + index;
        const operations = try expectRecovery(image, cut.durable, cut.committed, states, salt, true);
        if (index != cut.target % crash_modes.len) continue;
        // The recovery again, imaged at a run of its operations in one open, each image then
        // recovered on its own.
        var first: u64 = 1;
        while (first <= operations) : (first += again_max) {
            var again: Again = .{ .start = 0, .first = first, .count = @min(again_max, operations + 1 - first), .base = cut.target };
            defer for (again.images[0..again.count]) |second| if (second) |taken| taken.release();
            {
                var restarted: DeterministicIo = try .init(testing.allocator, .{ .seed = salt, .disk = image.image(.{ .mode = .persist, .power = false }), .faults = .{ .sync_ns = rolling_sync_ns } });
                defer restarted.deinit();
                again.start = restarted.disk.operations;
                restarted.disk.hook = again.hook();
                var world: World = undefined;
                try openRolling(&world, &restarted);
                restarted.disk.hook = null;
                world.close();
            }
            for (again.images[0..again.count], first..) |second, at| {
                _ = try expectRecovery(second.?, cut.durable, cut.committed, states, salt +% at, false);
            }
        }
    }
}

/// The scenario run to an operation, cut there in every mode.
fn cutAt(seed: u64, scenario: Scenario, target: u64) !void {
    var rolling: Rolling = undefined;
    try rolling.init(seed, scenario.timing);
    defer rolling.deinit();
    var cut: Cut = .{ .target = target, .keeper = rolling.world.keeper };
    rolling.deterministic.disk.hook = cut.hook();
    while (!cut.taken) {
        try testing.expect(rolling.tick < scenario.ticks);
        try rolling.step();
    }
    rolling.deterministic.disk.hook = null;
    defer for (cut.images) |image| image.release();
    try expectCutRecovers(&cut, rolling.states.items);
}

test "a power cut at every operation of a settle and its roll recovers, in every mode, also when cut again while recovering" {
    const seed = 21;
    var case: usize = 0;
    for ([_]Timing{ .{}, flushing }) |timing| {
        const scenario: Scenario = try .of(seed, timing);
        for (scenario.windows[0..scenario.count]) |window| {
            var target = window.first;
            while (target <= window.last) : ({
                target += 1;
                case += 1;
            }) if (mine(case)) try cutAt(seed, scenario, target);
        }
        // Syncs that take as long as the data they flush end the roll before the store's commit
        // is durable: the cut waits on the store, not only on the roll.
        if (timing.sync_block_ns != 0) try testing.expect(scenario.waited_store);
    }
}

test "a store durable past the log while a roll is out recovers its commit, and the log goes on from the commit's marker" {
    if (!mine(1)) return error.SkipZigTest;
    var rolling: Rolling = undefined;
    try rolling.init(31, .{});
    defer rolling.deinit();
    const keeper = rolling.world.keeper;
    // A settle, and the store's commit made durable with the log's syncs left out.
    while (true) {
        try testing.expect(rolling.tick < 400);
        const settles = rolling.settles;
        try rolling.step();
        if (rolling.settles != settles) break;
    }
    const settling = keeper.settling.?;
    while (!rolling.world.store.isDurable(settling.commit)) {
        try rolling.world.store.progress();
        try rolling.deterministic.io().sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(keeper.synced.load(.acquire) < keeper.logged);
    try testing.expect(keeper.durable_tick.load(.acquire) < rolling.tick);
    for (crash_modes, 0..) |mode, index| {
        const image = rolling.deterministic.disk.image(.{ .mode = mode, .seed = index });
        defer image.release();
        _ = try expectRecovery(image, rolling.tick, rolling.tick, rolling.states.items, index, true);
    }
}

test "a next segment left over is never read and goes at the next open: half written, from a roll that never finished, or beside the segment it became" {
    if (!mine(2)) return error.SkipZigTest;
    var rolling: Rolling = undefined;
    try rolling.init(41, .{});
    defer rolling.deinit();
    const keeper = rolling.world.keeper;
    const io = rolling.deterministic.io();
    // Half written, beside a world that runs.
    for (0..5) |_| try rolling.step();
    {
        const file = try std.Io.Dir.cwd().createFile(io, next_name, .{});
        defer file.close(io);
        try file.writePositionalAll(io, "LRLOG half a header", 0);
        const image = rolling.deterministic.disk.image(.{ .mode = .persist, .power = false });
        defer image.release();
        _ = try expectRecovery(image, rolling.tick, rolling.tick, rolling.states.items, 1, false);
    }
    // From a roll that never finished: commits written to it are not read, and none of them
    // was acknowledged.
    while (!(keeper.roll != .none and keeper.logged > keeper.roll_logged)) {
        try testing.expect(rolling.tick < 400);
        try rolling.step();
    }
    try testing.expect(try exists(io, next_name));
    try testing.expect(keeper.durable_tick.load(.acquire) <= keeper.roll_tick);
    {
        const image = rolling.deterministic.disk.image(.{ .mode = .persist, .power = false });
        defer image.release();
        _ = try expectRecovery(image, keeper.roll_tick, keeper.roll_tick, rolling.states.items, 2, false);
    }
    // Beside the segment it became: a copy of that segment under the next one's name.
    while (!rolling.rolled()) {
        try testing.expect(rolling.tick < 400);
        try rolling.step();
    }
    try testing.expect(!try exists(io, next_name));
    {
        var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const segment = try std.Io.Dir.cwd().openFile(io, keeper.log.fileName(&name_buffer), .{});
        defer segment.close(io);
        const bytes = try testing.allocator.alloc(u8, @intCast((try segment.stat(io)).size));
        defer testing.allocator.free(bytes);
        try testing.expectEqual(bytes.len, try segment.readPositionalAll(io, bytes, 0));
        const copy = try std.Io.Dir.cwd().createFile(io, next_name, .{});
        defer copy.close(io);
        try copy.writePositionalAll(io, bytes, 0);
        const image = rolling.deterministic.disk.image(.{ .mode = .persist, .power = false });
        defer image.release();
        _ = try expectRecovery(image, rolling.tick, rolling.tick, rolling.states.items, 3, false);
    }
}

const Failure = enum { kernel, full };

/// The scenario run to an operation, from which on the kernel is dead or the disk full: the
/// server halts, the error names itself, and the next start recovers.
fn failAt(seed: u64, scenario: Scenario, target: u64, failure: Failure) !void {
    var rolling: Rolling = undefined;
    try rolling.init(seed, scenario.timing);
    defer rolling.deinit();
    const disk = rolling.deterministic.disk;
    switch (failure) {
        .kernel => disk.cut = target,
        .full => disk.fill_from = target,
    }
    while (true) {
        try testing.expect(rolling.tick < scenario.ticks + 40);
        rolling.step() catch break;
    }
    switch (failure) {
        // Whatever failed first, store or log, the server stopped.
        .kernel => {},
        .full => {
            try testing.expect(rolling.damage.full and rolling.damage.name() != null);
        },
    }
    const durable = rolling.world.keeper.durable_tick.load(.acquire);
    const committed = rolling.world.keeper.tick.load(.acquire);
    rolling.world.keeper.abandon();
    rolling.running = false;
    for (crash_modes, 0..) |mode, index| {
        // A full disk was a process that stopped, on a disk with room again.
        if (failure == .full and mode != .persist) continue;
        const image = disk.image(.{ .mode = mode, .seed = target, .power = failure == .kernel });
        defer image.release();
        _ = try expectRecovery(image, durable, committed, rolling.states.items, target *% crash_modes.len + index, false);
    }
}

test "a dead kernel or a full disk at every operation of a settle and its roll halts the server, which then recovers" {
    const seed = 21;
    const scenario: Scenario = try .of(seed, .{});
    for (scenario.windows[0..scenario.count]) |window| {
        var target = window.first;
        while (target <= window.last) : (target += 1) {
            if (!mine(target)) continue;
            try failAt(seed, scenario, target, .kernel);
            try failAt(seed, scenario, target, .full);
        }
    }
}

test "a tick waited durable while a roll is under way is durable, and a clean stop then holds every tick" {
    const seed = 21;
    const scenario: Scenario = try .of(seed, .{});
    for (scenario.windows[0..scenario.count]) |window| {
        for (window.first_tick..window.last_tick + 1) |at| {
            if (!mine(at)) continue;
            for ([_]bool{ false, true }) |stop| {
                var rolling: Rolling = undefined;
                try rolling.init(seed, scenario.timing);
                defer rolling.deinit();
                while (rolling.tick < at) try rolling.step();
                if (rolling.world.keeper.roll == .none) continue;
                if (stop) {
                    rolling.world.keeper.stop();
                    rolling.running = false;
                    try rolling.world.keeper.check();
                } else {
                    try rolling.world.store.waitDurable(rolling.world.store.lastCommit());
                    try testing.expect(rolling.world.store.durableTick() >= rolling.tick);
                }
                const image = rolling.deterministic.disk.image(.{ .mode = .discard, .seed = at });
                defer image.release();
                _ = try expectRecovery(image, rolling.tick, rolling.tick, rolling.states.items, at, false);
            }
        }
    }
}

/// A world an older version wrote, each file compressed.
const OldWorld = struct {
    files: []const struct { name: []const u8, compressed: []const u8 },
};

const old_worlds = [_]OldWorld{
    // Stopped cleanly at tick 40.
    .{ .files = &.{
        .{ .name = "world", .compressed = @embedFile("testdata/old_layout/stopped/world.zst") },
        .{ .name = "world.wal", .compressed = @embedFile("testdata/old_layout/stopped/world.wal.zst") },
        .{ .name = "world.wal.next", .compressed = @embedFile("testdata/old_layout/stopped/world.wal.next.zst") },
        .{ .name = "world.log.000000000006", .compressed = @embedFile("testdata/old_layout/stopped/world.log.000000000006.zst") },
    } },
    // Power cut, keeping only what was synced, right after a settle: the segment it ended not yet
    // cut.
    .{ .files = &.{
        .{ .name = "world", .compressed = @embedFile("testdata/old_layout/settling/world.zst") },
        .{ .name = "world.wal", .compressed = @embedFile("testdata/old_layout/settling/world.wal.zst") },
        .{ .name = "world.wal.next", .compressed = @embedFile("testdata/old_layout/settling/world.wal.next.zst") },
        .{ .name = "world.log.000000000003", .compressed = @embedFile("testdata/old_layout/settling/world.log.000000000003.zst") },
        .{ .name = "world.log.000000000004", .compressed = @embedFile("testdata/old_layout/settling/world.log.000000000004.zst") },
    } },
    // Power cut, tearing what was not synced, some ticks after a settle.
    .{ .files = &.{
        .{ .name = "world", .compressed = @embedFile("testdata/old_layout/later/world.zst") },
        .{ .name = "world.wal", .compressed = @embedFile("testdata/old_layout/later/world.wal.zst") },
        .{ .name = "world.wal.next", .compressed = @embedFile("testdata/old_layout/later/world.wal.next.zst") },
        .{ .name = "world.log.000000000004", .compressed = @embedFile("testdata/old_layout/later/world.log.000000000004.zst") },
    } },
};

/// What each file in a directory holds, by name.
fn filesOf(allocator: std.mem.Allocator, io: std.Io) !std.StringArrayHashMapUnmanaged([]const u8) {
    var files: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    const directory = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        const file = try directory.openFile(io, entry.name, .{});
        defer file.close(io);
        const bytes = try allocator.alloc(u8, @intCast((try file.stat(io)).size));
        try testing.expectEqual(bytes.len, try file.readPositionalAll(io, bytes, 0));
        try files.put(allocator, try allocator.dupe(u8, entry.name), bytes);
    }
    return files;
}

test "worlds an older version wrote are refused, with every file as it was" {
    if (!mine(3)) return error.SkipZigTest;
    // Stopped or cut short, and with its first page torn, which its WAL would bring back.
    for (old_worlds, 0..) |old, index| for ([_]bool{ false, true }) |torn| {
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = index });
        defer deterministic.deinit();
        const io = deterministic.io();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for (old.files) |file| {
            var bytes: std.Io.Writer.Allocating = .init(arena.allocator());
            var compressed: std.Io.Reader = .fixed(file.compressed);
            var decompress: std.compress.zstd.Decompress = .init(&compressed, &.{}, .{});
            _ = try decompress.reader.streamRemaining(&bytes.writer);
            if (torn and std.mem.eql(u8, file.name, "world")) @memset(bytes.written()[512..4096], 0xa5);
            const written = try std.Io.Dir.cwd().createFile(io, file.name, .{});
            defer written.close(io);
            try written.writePositionalAll(io, bytes.written(), 0);
        }
        const before = try filesOf(arena.allocator(), io);
        try testing.expectEqual(old.files.len, before.count());
        for (0..2) |_| {
            if (storage.Store.init(testing.allocator, io, .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = rolling_options.wal_pages })) |opened| {
                var store = opened;
                store.deinit();
                return error.OldWorldOpened;
            } else |err| if (!torn) try testing.expectEqual(error.UnsupportedFormat, err);
        }
        const after = try filesOf(arena.allocator(), io);
        try testing.expectEqual(before.count(), after.count());
        for (before.keys(), before.values()) |name, bytes| try testing.expectEqualSlices(u8, bytes, after.get(name).?);
    };
}
