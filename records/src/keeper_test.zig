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

test "rows handed to the keeper are read back at once, and a copy of the files holds a whole commit" {
    for (0..3) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = seed, .threads = true });
        defer deterministic.deinit();
        const io = deterministic.io();
        var world: World = undefined;
        try world.open(io);
        defer world.close();
        var running: keeper_test_fixture.Apart = undefined;
        try running.start(&world);
        defer running.stop();
        var model: Model = .{};
        var count: u32 = 0;
        // Every commit's state, to find which one a copy holds.
        var states: std.ArrayList(Model) = .empty;
        defer states.deinit(testing.allocator);
        try states.append(testing.allocator, model);
        var waited: usize = 0;
        for (1..120) |tick| {
            for (0..1 + random.uintLessThan(usize, 20)) |_| try write(&world.tables, &model, random, &count);
            if (random.uintLessThan(u8, 20) == 0) try expectHolds(&world.tables, &model);
            const commit = try world.store.commit(tick);
            try states.append(testing.allocator, model);
            try testing.expectEqual(@as(u64, tick), world.store.lastTick());
            if (random.uintLessThan(u8, 10) == 0) {
                try world.store.waitDurable(commit);
                try testing.expectEqual(@as(u64, tick), world.store.durableTick());
                waited = tick;
            }
            if (random.uintLessThan(u8, 24) != 0) continue;
            // As a crash would find the files, rows past the last commit among them.
            for (0..random.uintLessThan(usize, 4)) |_| {
                var scrap = model;
                var ignored = count;
                try write(&world.tables, &scrap, random, &ignored);
                // They are part of what comes after all the same.
                model = scrap;
                count = ignored;
            }
            // A read waits for the keeper to have taken them all.
            var key: [8]u8 = undefined;
            var value: [2048]u8 = undefined;
            _ = try world.tables[0].get(keyOf(&key, 0), &value);
            var copies: DeterministicIo = try .init(testing.allocator, .{ .seed = seed, .threads = true });
            defer copies.deinit();
            try copyFiles(io, copies.io());
            var copy: World = undefined;
            try copy.open(copies.io());
            defer copy.close();
            const held: usize = @intCast(copy.store.lastTick());
            try testing.expect(held >= waited and held <= tick);
            try expectHolds(&copy.tables, &states.items[held]);
            // It goes on from there.
            var further_running: keeper_test_fixture.Apart = undefined;
            try further_running.start(&copy);
            defer further_running.stop();
            var further = states.items[held];
            var later: u32 = 1 << 24;
            for (0..10) |_| try write(&copy.tables, &further, random, &later);
            try copy.store.waitDurable(try copy.store.commit(held + 1));
            try expectHolds(&copy.tables, &further);
            further_running.stop();
            copy.keeper.stop();
            try copy.keeper.check();
            try expectHolds(&copy.tables, &further);
        }
        try expectHolds(&world.tables, &model);
        running.stop();
        world.keeper.stop();
        try world.keeper.check();
        try expectHolds(&world.tables, &model);
    }
}

/// Disks as a power cut at an operation would leave them, each with the commits it must hold one of.
const Cuts = struct {
    const maximum = 48;
    random: std.Random,
    keeper: ?*Keeper = null,
    images: [maximum]*storage.system.SimulatedDisk = undefined,
    durable: [maximum]u64 = undefined,
    committed: [maximum]u64 = undefined,
    count: usize = 0,

    fn hook(self: *Cuts) storage.system.SimulatedDisk.Hook {
        return .{ .context = self, .run = cut };
    }

    fn cut(context: *anyopaque, disk: *storage.system.SimulatedDisk) void {
        const self: *Cuts = @ptrCast(@alignCast(context));
        const keeper = self.keeper orelse return;
        if (self.count == maximum or self.random.uintLessThan(u16, 1000) != 0) return;
        const modes = std.enums.values(storage.system.SimulatedDisk.Mode);
        const policy: storage.system.SimulatedDisk.Crash = .{ .mode = modes[self.random.uintLessThan(usize, modes.len)], .seed = self.random.int(u64) };
        self.images[self.count] = disk.image(policy);
        self.durable[self.count] = keeper.durable_tick.load(.acquire);
        self.committed[self.count] = keeper.tick.load(.acquire);
        self.count += 1;
    }
};

test "a stepped keeper leaves a whole commit, at least the last synced but for ticks with no rows, wherever power is cut" {
    for (0..3) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        // The run's disk, the cuts' images, and one restarted from an image of each in turn.
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = seed, .bounds = .{ .disks_max = Cuts.maximum + 2 } });
        defer deterministic.deinit();
        const io = deterministic.io();
        var cuts: Cuts = .{ .random = random };
        defer for (cuts.images[0..cuts.count]) |image| image.release();
        var states: std.ArrayList(Model) = .empty;
        defer states.deinit(testing.allocator);
        var had_rows: std.ArrayList(bool) = .empty;
        defer had_rows.deinit(testing.allocator);
        var model: Model = .{};
        try states.append(testing.allocator, model);
        {
            var world: World = undefined;
            // A small WAL, so the store commits its pages and maintenance replaces the WAL.
            try world.openSized(io, 256, 64 * 1024);
            defer world.close();
            try world.keeper.start();
            cuts.keeper = world.keeper;
            deterministic.disk.hook = cuts.hook();
            defer deterministic.disk.hook = null;
            var count: u32 = 0;
            for (1..160) |tick| {
                // A third of the ticks have no rows, so some follow others with none.
                const rows = random.uintLessThan(u8, 3) != 0;
                if (rows) for (0..1 + random.uintLessThan(usize, 6)) |_| try write(&world.tables, &model, random, &count);
                try had_rows.append(testing.allocator, rows);
                _ = try world.store.commit(tick);
                try states.append(testing.allocator, model);
                // The keeper and maintenance take their turns between the ticks, as many as drawn.
                for (0..random.uintLessThan(usize, 4)) |_| _ = world.keeper.step(1 + random.uintLessThan(usize, 8));
                for (0..random.uintLessThan(usize, 3)) |_| _ = try world.store.maintain();
                if (random.uintLessThan(u8, 30) == 0) try expectHolds(&world.tables, &model);
                if (random.uintLessThan(u8, 40) == 0) try world.store.waitDurable(world.store.lastCommit());
            }
            cuts.keeper = null;
            world.keeper.stop();
            try world.keeper.check();
            try expectHolds(&world.tables, &model);
        }
        try testing.expect(cuts.count > 0);
        for (cuts.images[0..cuts.count], cuts.durable[0..cuts.count], cuts.committed[0..cuts.count]) |image, durable, committed| {
            var restarted: DeterministicIo = try .init(testing.allocator, .{ .disk = image.image(.{ .mode = .persist }) });
            defer restarted.deinit();
            var copy: World = undefined;
            try copy.openSized(restarted.io(), 256, 64 * 1024);
            defer copy.close();
            const held: usize = @intCast(copy.store.lastTick());
            // Ticks with no rows after one with none are not synced: a cut may take them back.
            var lowest: usize = @intCast(durable);
            while (lowest > 0 and !had_rows.items[lowest - 1] and !(lowest >= 2 and had_rows.items[lowest - 2])) lowest -= 1;
            if (held < lowest or held > committed) {
                std.debug.print("seed {d}: a cut with ticks {d} to {d} durable held tick {d}, at least {d}\n", .{ seed, durable, committed, held, lowest });
                return error.TestUnexpectedResult;
            }
            try expectHolds(&copy.tables, &states.items[held]);
        }
    }
}

test "commits with no rows after one with none are durable unsynced, and a cut takes back only them" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = 7, .bounds = .{ .disks_max = 4 } });
    defer deterministic.deinit();
    const io = deterministic.io();
    var model: Model = .{};
    // Ticks 1 and 5 have rows. Ticks 2 and 6 are the first with none after them, so synced too.
    // Ticks 3, 4 and 7 to 40 have none after one with none: a cut that keeps nothing unsynced
    // takes those after 6 back, and every tick was durable once the next began.
    const image = image: {
        var world: World = undefined;
        try world.open(io);
        defer world.close();
        try world.keeper.start();
        var count: u32 = 0;
        for (1..41) |tick| {
            if (tick == 1 or tick == 5) for (0..4) |_| try write(&world.tables, &model, random, &count);
            _ = try world.store.commit(tick);
            try world.store.waitDurable(world.store.lastCommit());
            try testing.expectEqual(tick, world.store.durableTick());
        }
        const image = deterministic.disk.image(.{ .mode = .discard });
        world.keeper.stop();
        try world.keeper.check();
        break :image image;
    };
    defer image.release();
    var restarted: DeterministicIo = try .init(testing.allocator, .{ .disk = image.image(.{ .mode = .persist }) });
    defer restarted.deinit();
    var copy: World = undefined;
    try copy.open(restarted.io());
    defer copy.close();
    try testing.expectEqual(6, copy.store.lastTick());
    try expectHolds(&copy.tables, &model);
}

test "a WAL far smaller than what is written is committed early and waits for checkpoints, never full" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    var world: World = undefined;
    // 256 pages, about a page a row over 4,000 keys: the WAL's budget alone says when the store
    // commits its pages.
    try world.openSized(io, 256, 1 << 40);
    defer world.close();
    try world.keeper.start();
    const spread = 4000;
    var values: [spread]?u32 = @splat(null);
    var count: u32 = 0;
    for (1..700) |tick| {
        var key_bytes: [8][8]u8 = undefined;
        var value_bytes: [8][2048]u8 = undefined;
        var writes: [8]records.Write = undefined;
        for (&writes, &key_bytes, &value_bytes) |*entry, *key, *value| {
            const number = random.uintLessThan(usize, spread);
            count += 1;
            values[number] = count;
            entry.* = .{ .key = keyOf(key, number), .value = valueOf(value, number, count) };
        }
        try world.tables[0].putBatch(&writes);
        // As the simulation commits: every tick.
        _ = try world.store.commit(tick);
    }
    _ = try world.store.commit(700);
    for (values, 0..) |expected, number| {
        var key: [8]u8 = undefined;
        var bytes: [2048]u8 = undefined;
        const length = try world.tables[0].get(keyOf(&key, number), &bytes);
        if (expected) |written| {
            var wanted: [2048]u8 = undefined;
            try testing.expectEqualSlices(u8, valueOf(&wanted, number, written), bytes[0 .. length orelse return error.TestUnexpectedResult]);
        } else try testing.expectEqual(null, length);
    }
    try testing.expect(world.store.walUse().pages <= 256);
    world.keeper.stop();
    try world.keeper.check();
}

test "a tick whose pages would fill the WAL halts before its marker, and the same WAL recovers the one before" {
    // The campaign's seeds 65, 101 and 110: a tick's pages took every slot of the WAL, its marker
    // was logged, and the store's commit of it had no room for its own record, so recovery, which
    // makes that commit again, failed on the same WAL. The WAL keeps slots back for the commit.
    var deterministic: DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    const wal_pages = storage.batch_size;
    const configuration: Keeper.Configuration = .{ .ring_bytes = 1024 * 1024, .buffer_bytes = 512 };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var damage: storage.Damage = .{};
    var store = try storage.Store.init(allocator, deterministic.io(), .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = wal_pages, .damage = &damage });
    defer store.deinit();
    const keeper = try Keeper.open(allocator, deterministic.io(), &store, configuration);
    defer keeper.close();
    const resources = try records.Resources.init(allocator, deterministic.io(), .{ .readers = 1, .writers = 1 });
    defer resources.deinit();
    const table = records.Table.init(try store.openSpace("first"), resources);
    try keeper.start();
    var key: [8]u8 = undefined;
    var value: [2048]u8 = undefined;
    var wanted: [2048]u8 = undefined;
    var bytes: [2048]u8 = undefined;
    const before = 3;
    for (0..before) |number| try table.put(keyOf(&key, number), valueOf(&value, number, 1));
    _ = try store.commit(1);
    while (keeper.step(std.math.maxInt(usize))) {}
    try keeper.check();
    // Rows in key order, one at a time, until the tick's pages pass what the WAL may hold.
    var number: usize = before;
    while (number < 64 * wal_pages and !keeper.failed.load(.acquire)) : (number += 1) {
        try table.put(keyOf(&key, number), valueOf(&value, number, 2));
        _ = try store.maintain();
        while (keeper.step(std.math.maxInt(usize))) {}
    }
    try testing.expectError(error.NoSpace, keeper.check());
    try testing.expect(damage.wal and std.mem.eql(u8, damage.name().?, store.wal_name));
    // Killed there.
    const crashed = deterministic.disk.image(.{ .mode = .persist });
    keeper.abandon();
    var again: DeterministicIo = try .init(testing.allocator, .{ .disk = crashed });
    defer again.deinit();
    var halted: storage.Damage = .{};
    var reopened = try storage.Store.init(allocator, again.io(), .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = wal_pages, .damage = &halted });
    defer reopened.deinit();
    const recovering = try Keeper.open(allocator, again.io(), &reopened, configuration);
    defer recovering.close();
    try testing.expectEqual(null, halted.name());
    try testing.expectEqual(@as(u64, 1), reopened.lastTick());
    const kept = records.Table.init(try reopened.openSpace("first"), resources);
    for (0..before) |at| {
        const length = try kept.get(keyOf(&key, at), &bytes) orelse return error.TestUnexpectedResult;
        try testing.expectEqualSlices(u8, valueOf(&wanted, at, 1), bytes[0..length]);
    }
    try testing.expectEqual(null, try kept.get(keyOf(&key, before), &bytes));
}

/// Adds what it is handed to what the first table has, and keeps the same sums in the second.
const Adder = struct {
    tables: [2]records.Table,
    /// The row it fails at, if any.
    fails_at: ?usize = null,

    fn hand(self: *Adder) Keeper.Hand {
        return .{ .context = self, .run = run };
    }

    fn run(context: *anyopaque, writes: []const records.Write) anyerror!void {
        const self: *Adder = @ptrCast(@alignCast(context));
        for (writes) |entry| {
            if (self.fails_at) |number| if (number == std.mem.readInt(u64, entry.key[0..8], .big)) return error.Refused;
            var value: [8]u8 = @splat(0);
            _ = try self.tables[0].get(entry.key, &value);
            std.mem.writeInt(u64, &value, std.mem.readInt(u64, &value, .little) + std.mem.readInt(u64, entry.value.?[0..8], .little), .little);
            for (self.tables) |table| try table.put(entry.key, &value);
        }
    }

    fn sum(table: records.Table, number: usize) !u64 {
        var key: [8]u8 = undefined;
        var value: [8]u8 = @splat(0);
        _ = try table.get(keyOf(&key, number), &value);
        return std.mem.readInt(u64, &value, .little);
    }
};

test "what a hand writes is in its place among rows and commits, and a copy of the files holds it whole" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.open(io);
    defer world.close();
    var running: keeper_test_fixture.Apart = undefined;
    try running.start(&world);
    defer running.stop();
    var adder: Adder = .{ .tables = world.tables };
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var sums: [keys]u64 = @splat(0);
    // As of each commit.
    const ticks = 60;
    const states = try testing.allocator.create([ticks + 1][keys]u64);
    defer testing.allocator.destroy(states);
    states[0] = sums;
    for (1..ticks + 1) |tick| {
        for (0..4) |_| {
            // More rows than one entry holds, some of them of one key.
            var key_bytes: [500][8]u8 = undefined;
            var value_bytes: [500][8]u8 = undefined;
            var writes: [500]records.Write = undefined;
            for (&writes, &key_bytes, &value_bytes) |*entry, *key, *value| {
                const number = random.uintLessThan(usize, keys);
                const more = random.uintLessThan(u64, 100);
                sums[number] += more;
                std.mem.writeInt(u64, value, more, .little);
                entry.* = .{ .key = keyOf(key, number), .value = value };
            }
            try world.keeper.hand(adder.hand(), &writes);
            // Rows put between two hands are what the second adds to.
            const number = random.uintLessThan(usize, keys);
            sums[number] = tick;
            var key: [8]u8 = undefined;
            var value: [8]u8 = undefined;
            std.mem.writeInt(u64, &value, tick, .little);
            for (world.tables) |table| try table.put(keyOf(&key, number), &value);
        }
        _ = try world.store.commit(tick);
        states[tick] = sums;
        const number = random.uintLessThan(usize, keys);
        for (world.tables) |table| try testing.expectEqual(sums[number], try Adder.sum(table, number));
        if (tick % 15 != 0) continue;
        var copies: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
        defer copies.deinit();
        try copyFiles(io, copies.io());
        var copy: World = undefined;
        try copy.open(copies.io());
        defer copy.close();
        const held: usize = @intCast(copy.store.lastTick());
        try testing.expect(held <= tick);
        for (states[held], 0..) |wanted, at| for (copy.tables) |table| try testing.expectEqual(wanted, try Adder.sum(table, at));
    }
    running.stop();
    world.keeper.stop();
    try world.keeper.check();
}

test "rows written by work the keeper runs are uncommitted until the commit after that work is handed over" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    var world: World = undefined;
    try world.open(deterministic.io());
    defer world.close();
    try world.keeper.start();
    defer world.keeper.stop();
    var adder: Adder = .{ .tables = world.tables };
    var key: [8]u8 = undefined;
    const value: [8]u8 = @splat(1);
    const writes = [_]records.Write{.{ .key = keyOf(&key, 7), .value = &value }};
    try testing.expect(!world.keeper.uncommitted());
    try world.keeper.hand(adder.hand(), &writes);
    try testing.expect(world.keeper.uncommitted());
    // The work is still to be done as its commit is handed over, and is in it all the same.
    _ = try world.store.commit(1);
    try testing.expect(!world.keeper.uncommitted());
    while (world.keeper.step(1)) {}
    try testing.expect(!world.keeper.uncommitted() and !world.store.hasWrites());
    // Work with no rows handed over writes past that commit, as a merge does.
    const Work = struct {
        adder: *Adder,
        rows: []const records.Write,
        result: anyerror!void = {},

        fn run(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.result = Adder.run(self.adder, self.rows);
        }
    };
    var work: Work = .{ .adder = &adder, .rows = &writes };
    var call: Keeper.Call = .{ .context = &work, .run = Work.run };
    world.keeper.call(&call);
    try work.result;
    try testing.expect(world.keeper.uncommitted() and world.store.hasWrites());
    _ = try world.store.commit(2);
    try testing.expect(!world.keeper.uncommitted());
    try testing.expectEqual(std.mem.readInt(u64, &value, .little) * 2, try Adder.sum(world.tables[1], 7));
    try world.keeper.check();
}

test "a hand that fails is the keeper's failure, and calls are answered after it" {
    for ([_]bool{ false, true }) |apart| {
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
        defer deterministic.deinit();
        const io = deterministic.io();
        var world: World = undefined;
        try world.open(io);
        defer world.close();
        var running: keeper_test_fixture.Apart = undefined;
        if (apart) try running.start(&world) else try world.keeper.start();
        defer {
            if (apart) running.stop();
            world.keeper.stop();
        }
        var adder: Adder = .{ .tables = world.tables, .fails_at = 7 };
        var key: [8]u8 = undefined;
        const value: [1024]u8 = @splat(1);
        // More than the ring holds after the failure: whoever hands over is told, and never waits.
        const refused = for (0..4096) |round| {
            world.keeper.hand(adder.hand(), &.{.{ .key = keyOf(&key, if (round == 0) 7 else 8), .value = &value }}) catch |err| break err;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(error.FailedTransaction, refused);
        var out: [8]u8 = undefined;
        // It is answered, whatever it is told.
        _ = world.tables[0].get(keyOf(&key, 8), &out) catch {};
        try testing.expectError(error.Refused, world.keeper.check());
    }
}

test "threads hand rows over at once and none is lost" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.open(io);
    defer world.close();
    var running: keeper_test_fixture.Apart = undefined;
    try running.start(&world);
    defer running.stop();
    const Writer = struct {
        table: records.Table,
        first: usize,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.work() catch |err| {
                self.failure = err;
            };
        }

        fn work(self: *@This()) !void {
            for (0..300) |round| for (0..8) |offset| {
                var key: [8]u8 = undefined;
                var value: [2048]u8 = undefined;
                const number = self.first + (round * 8 + offset) % 100;
                try self.table.put(keyOf(&key, number), valueOf(&value, number, @intCast(round)));
            };
        }
    };
    var writers: [3]Writer = undefined;
    var threads: [3]std.Thread = undefined;
    for (&writers, &threads, 0..) |*writer, *thread, at| {
        writer.* = .{ .table = world.tables[at % 2], .first = at * 100 };
        thread.* = try std.Thread.spawn(.{}, Writer.run, .{writer});
    }
    for (1..20) |tick| try world.store.waitDurable(try world.store.commit(tick));
    for (&threads, &writers) |thread, writer| {
        thread.join();
        if (writer.failure) |err| return err;
    }
    for (writers) |writer| for (0..100) |offset| {
        var key: [8]u8 = undefined;
        var bytes: [2048]u8 = undefined;
        const number = writer.first + offset;
        const length = (try writer.table.get(keyOf(&key, number), &bytes)).?;
        // The last round that wrote it.
        const round = 299 - (299 * 8 + 7 - offset) % 100 / 8;
        var wanted: [2048]u8 = undefined;
        var found = false;
        for ([_]usize{ round, round -| 1, round + 1 }) |candidate| found = found or std.mem.eql(u8, valueOf(&wanted, number, @intCast(candidate)), bytes[0..length]);
        try testing.expect(found);
    };
    running.stop();
    world.keeper.stop();
    try world.keeper.check();
}

test "a log is left out once another program committed to the store it continues" {
    for ([_]bool{ false, true }) |other_commits| {
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
        defer deterministic.deinit();
        const io = deterministic.io();
        var world: World = undefined;
        try world.open(io);
        defer world.close();
        try world.keeper.start();
        var model: Model = .{};
        var count: u32 = 0;
        var prng: std.Random.DefaultPrng = .init(9);
        // Settled as it starts, so all of these are in the log alone.
        for (0..6) |_| try write(&world.tables, &model, prng.random(), &count);
        try world.store.waitDurable(try world.store.commit(40));
        var copies: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
        defer copies.deinit();
        try copyFiles(io, copies.io());
        // Killed there, and opened by a program that knows nothing of logs.
        var theirs: Model = .{};
        {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var store = try storage.Store.init(arena.allocator(), copies.io(), .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = 4096, .checkpoint_bytes = 2 * 1024 * 1024 });
            defer store.deinit();
            const resources = try records.Resources.init(arena.allocator(), copies.io(), .{ .readers = 1, .writers = 1 });
            defer resources.deinit();
            const tables: [2]records.Table = .{ records.Table.init(try store.openSpace("first"), resources), records.Table.init(try store.openSpace("second"), resources) };
            if (other_commits) {
                var theirs_count: u32 = 1 << 20;
                for (0..4) |_| try write(&tables, &theirs, prng.random(), &theirs_count);
                try store.waitDurable(try store.commit(12));
            }
        }
        var copy: World = undefined;
        try copy.open(copies.io());
        defer copy.close();
        try testing.expectEqual(other_commits, copy.keeper.left_out);
        // Theirs goes on, and where they changed nothing the log does.
        try testing.expectEqual(@as(u64, if (other_commits) 12 else 40), copy.store.lastTick());
        try expectHolds(&copy.tables, if (other_commits) &theirs else &model);
        // What was left out stays out.
        try copy.keeper.start();
        try copy.store.waitDurable(try copy.store.commit(41));
        copy.keeper.stop();
        try copy.keeper.check();
        try expectHolds(&copy.tables, if (other_commits) &theirs else &model);
        world.keeper.stop();
        try world.keeper.check();
        // A server commits once more after it stopped the keeper. The log was empty by then.
        try write(&world.tables, &model, prng.random(), &count);
        try world.store.waitDurable(try world.store.commit(42));
        var stopped_disk: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
        defer stopped_disk.deinit();
        try copyFiles(io, stopped_disk.io());
        var stopped: World = undefined;
        try stopped.open(stopped_disk.io());
        defer stopped.close();
        try testing.expect(!stopped.keeper.left_out);
        try testing.expectEqual(@as(u64, 42), stopped.store.lastTick());
        try expectHolds(&stopped.tables, &model);
    }
}

test "auditing counts the rows handed over unchanged and hashes each table as a scan of it does" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var store = try storage.Store.init(allocator, io, .{ .path = "world", .io_mode = .standard });
    defer store.deinit();
    const resources = try records.Resources.init(allocator, io, .{ .readers = 2, .writers = 1 });
    defer resources.deinit();
    const table = records.Table.init(try store.openSpace("first"), resources);
    // Rows there before the keeper starts are part of the table's hash all the same.
    try table.put("before", "kept");
    const keeper = try Keeper.open(allocator, io, &store, .{ .ring_bytes = 1024 * 1024, .audit = true });
    defer keeper.close();
    try keeper.start();
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var unchanged: u64 = 0;
    var values: [16]?u8 = @splat(null);
    for (1..40) |tick| {
        // One tick hands over more rows than the audit reads at once.
        const count: usize = if (tick == 3) 400 else 8;
        var key_bytes: [400][1]u8 = undefined;
        var bytes: [400][1]u8 = undefined;
        var writes: [400]records.Write = undefined;
        for (writes[0..count], key_bytes[0..count], bytes[0..count]) |*row, *key, *value| {
            const number = random.uintLessThan(u8, values.len);
            key.* = .{number};
            const next: ?u8 = if (random.uintLessThan(u8, 4) == 0) null else random.uintLessThan(u8, 3);
            if (std.meta.eql(values[number], next)) unchanged += 1;
            values[number] = next;
            value.* = .{next orelse 0};
            row.* = .{ .key = key, .value = if (next == null) null else value };
        }
        try table.putBatch(writes[0..count]);
        try store.waitDurable(try store.commit(tick));
        var audits: [4]Keeper.Audit = undefined;
        const seen = keeper.audited(&audits);
        try testing.expectEqual(@as(u64, tick), seen.tick);
        try testing.expectEqual(unchanged, seen.tables[0].unchanged);
        var expected: u64 = Keeper.rowHash("before", "kept");
        for (values, 0..) |value, number| if (value) |held| {
            expected +%= Keeper.rowHash(&.{@intCast(number)}, &.{held});
        };
        try testing.expectEqual(expected, seen.tables[0].rows_hash);
    }
    var handed: [4]Keeper.Handed = undefined;
    const tables = keeper.handedTables(&handed);
    try testing.expectEqual(@as(u64, 38 * 8 + 400), tables[0].rows);
    keeper.stop();
    try keeper.check();
    var value: [16]u8 = undefined;
    var audits: [4]Keeper.Audit = undefined;
    try testing.expectEqual(keeper.audited(&audits).tables[0].rows_hash, try Keeper.tableHash(table, &value));
}

test "a stepped keeper never waits on a slow sync: reads, rows and commits go on while it is out" {
    for (0..3) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        // Every sync takes 100 ms of the Io's time, two ticks.
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = seed, .faults = .{ .sync_ns = 100 * std.time.ns_per_ms } });
        defer deterministic.deinit();
        const io = deterministic.io();
        var model: Model = .{};
        var world: World = undefined;
        // A small WAL, so the store commits its pages and the log rolls many times.
        try world.openWith(io, .{ .wal_pages = 256, .checkpoint_bytes = 64 * 1024, .simulated = deterministic.disk });
        defer world.close();

        try world.keeper.start();
        const segment_before = world.keeper.log.segment;
        var count: u32 = 0;
        for (1..400) |tick| {
            // What a tick hands the keeper, reads included, waits for nothing: the Io's time moves
            // by no more than reading the clock moves it.
            const before = std.Io.Clock.now(.awake, io).nanoseconds;
            if (random.boolean()) try write(&world.tables, &model, random, &count);
            _ = try world.store.commit(tick);
            for (0..random.uintLessThan(usize, 4)) |_| _ = world.keeper.step(1 + random.uintLessThan(usize, 8));
            var key: [8]u8 = undefined;
            var bytes: [2048]u8 = undefined;
            _ = try world.tables[random.uintLessThan(usize, 2)].get(keyOf(&key, random.uintLessThan(usize, keys)), &bytes);
            try world.keeper.check();
            try testing.expect(std.Io.Clock.now(.awake, io).nanoseconds - before < std.time.ns_per_ms);
            // Maintenance has a thread of its own, which goes on while it can.
            while (try world.store.maintain() == .progressed) {}
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        // The log rolled and the store committed its pages again and again.
        try testing.expect(world.keeper.log.segment - segment_before > 2);
        try expectHolds(&world.tables, &model);
        world.keeper.stop();
        try world.keeper.check();
        try expectHolds(&world.tables, &model);
    }
}

test "the disk part sleeps once nothing is left to do, though a slow sync holds its maintenance up" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = 3, .faults = .{ .sync_ns = 100 * std.time.ns_per_ms } });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    // A small WAL, so the store commits its pages and is copied again and again.
    try world.openWith(io, .{ .wal_pages = 256, .checkpoint_bytes = 64 * 1024, .simulated = deterministic.disk });
    defer world.close();
    var disk: records.Disk = .{ .keeper = world.keeper };
    const part = disk.part();
    try disk.start(false);
    try part.begin(part.context);
    var model: Model = .{};
    var count: u32 = 0;
    var prng: std.Random.DefaultPrng = .init(3);
    for (1..200) |tick| {
        try write(&world.tables, &model, prng.random(), &count);
        _ = try world.store.commit(tick);
        // A step that says it did nothing leaves its bell unrung, or its loop would never sleep.
        // One that worked may ring it once more, as a commit does.
        var rounds: usize = 0;
        while (disk.bell.hear()) : (rounds += 1) {
            try testing.expect(rounds < 16);
            while ((try part.step(part.context, .{ .rung = true, .resting = false })).worked) {}
        }
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    while (!(try part.step(part.context, .{ .rung = true, .resting = true })).rested) try io.sleep(.fromMilliseconds(50), .awake);
    part.end(part.context);
    world.keeper.stop();
    try world.keeper.check();
    try expectHolds(&world.tables, &model);
}
