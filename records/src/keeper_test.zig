const std = @import("std");
const records = @import("records");
const storage = @import("storage");

const testing = std.testing;
const Keeper = records.Keeper;
const DeterministicIo = storage.system.DeterministicIo;
const SimulatedDisk = storage.system.SimulatedDisk;

const keys = 400;

/// What the tables should hold: a row's value is its key's number and a count, none while gone.
const Model = struct {
    values: [2][keys]?u32 = @splat(@splat(null)),
};

fn keyOf(buffer: *[8]u8, number: usize) []const u8 {
    std.mem.writeInt(u64, buffer, number, .big);
    return buffer;
}

fn valueOf(buffer: *[2048]u8, number: usize, count: u32) []const u8 {
    // Rows of every size: some in the leaf, some in pages of their own.
    const length = 8 + (number * 37 + count) % 2000;
    std.mem.writeInt(u64, buffer[0..8], number << 32 | count, .little);
    @memset(buffer[8..length], @truncate(count));
    return buffer[0..length];
}

fn expectHolds(tables: *const [2]records.Table, model: *const Model) !void {
    for (tables, &model.values) |table, *values| for (values, 0..) |expected, number| {
        var key: [8]u8 = undefined;
        var bytes: [2048]u8 = undefined;
        const length = try table.get(keyOf(&key, number), &bytes);
        if (expected) |count| {
            var wanted: [2048]u8 = undefined;
            try testing.expectEqualSlices(u8, valueOf(&wanted, number, count), bytes[0 .. length orelse return error.TestUnexpectedResult]);
        } else try testing.expectEqual(null, length);
    };
}

/// Each file as it is now, one after another, onto another disk: as a copy made while the server
/// runs would find them.
fn copyFiles(from: std.Io, to: std.Io) !void {
    const directory = try std.Io.Dir.cwd().openDir(from, ".", .{ .iterate = true });
    defer directory.close(from);
    var iterator = directory.iterate();
    while (try iterator.next(from)) |entry| {
        const source = try directory.openFile(from, entry.name, .{});
        defer source.close(from);
        const bytes = try testing.allocator.alloc(u8, @intCast((try source.stat(from)).size));
        defer testing.allocator.free(bytes);
        const read = try source.readPositionalAll(from, bytes, 0);
        const copy = try std.Io.Dir.cwd().createFile(to, entry.name, .{});
        defer copy.close(to);
        try copy.writePositionalAll(to, bytes[0..read], 0);
    }
}

const World = struct {
    arena: std.heap.ArenaAllocator,
    store: storage.Store,
    resources: *records.Resources,
    /// The store's own, when it runs on a simulated disk.
    store_resources: ?*storage.Resources,
    keeper: *Keeper,
    tables: [2]records.Table,

    fn open(self: *World, io: std.Io) !void {
        return self.openSized(io, 4096, 2 * 1024 * 1024);
    }

    fn openSized(self: *World, io: std.Io, wal_pages: u32, checkpoint_bytes: u64) !void {
        return self.openWith(io, .{ .wal_pages = wal_pages, .checkpoint_bytes = checkpoint_bytes });
    }

    const Options = struct {
        wal_pages: u32,
        checkpoint_bytes: u64,
        /// The store's I/O completing on the simulated disk, as it draws, not at once.
        simulated: ?*SimulatedDisk = null,
        damage: ?*storage.Damage = null,
    };

    fn openWith(self: *World, io: std.Io, options: Options) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        self.store_resources = if (options.simulated) |disk| try storage.Resources.init(allocator, io, .{ .io_mode = .standard, .simulated = disk }) else null;
        errdefer if (self.store_resources) |resources| resources.deinit();
        self.store = try storage.Store.init(allocator, io, .{ .path = "world", .io_mode = .standard, .resources = self.store_resources, .maximum_wal_pages = options.wal_pages, .checkpoint_bytes = options.checkpoint_bytes, .damage = options.damage });
        errdefer self.store.deinit();
        self.keeper = try Keeper.open(allocator, io, &self.store, .{ .ring_bytes = 1024 * 1024, .buffer_bytes = 512 });
        errdefer self.keeper.close();
        self.resources = try records.Resources.init(allocator, io, .{ .readers = 2, .writers = 1 });
        self.tables = .{ records.Table.init(try self.store.openSpace("first"), self.resources), records.Table.init(try self.store.openSpace("second"), self.resources) };
    }

    fn close(self: *World) void {
        self.keeper.close();
        self.resources.deinit();
        self.store.deinit();
        if (self.store_resources) |resources| resources.deinit();
        self.arena.deinit();
    }
};

fn write(tables: *const [2]records.Table, model: *Model, random: std.Random, count: *u32) !void {
    return writeRows(tables, model, random, count, 24);
}

/// One or two rows: a disk operation or two a tick, besides the commit.
fn writeFew(tables: *const [2]records.Table, model: *Model, random: std.Random, count: *u32) !void {
    return writeRows(tables, model, random, count, 2);
}

fn writeRows(tables: *const [2]records.Table, model: *Model, random: std.Random, count: *u32, most: usize) !void {
    const which = random.uintLessThan(usize, 2);
    var key_bytes: [24][8]u8 = undefined;
    var value_bytes: [24][2048]u8 = undefined;
    var writes: [24]records.Write = undefined;
    const size = 1 + random.uintLessThan(usize, most);
    for (writes[0..size], key_bytes[0..size], value_bytes[0..size]) |*entry, *key, *value| {
        const number = random.uintLessThan(usize, keys);
        count.* += 1;
        const gone = random.uintLessThan(u8, 5) == 0;
        model.values[which][number] = if (gone) null else count.*;
        entry.* = .{ .key = keyOf(key, number), .value = if (gone) null else valueOf(value, number, count.*) };
    }
    try tables[which].putBatch(writes[0..size]);
}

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
        try world.keeper.start();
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
            try copy.keeper.start();
            var further = states.items[held];
            var later: u32 = 1 << 24;
            for (0..10) |_| try write(&copy.tables, &further, random, &later);
            try copy.store.waitDurable(try copy.store.commit(held + 1));
            try expectHolds(&copy.tables, &further);
            copy.keeper.stop();
            try copy.keeper.check();
            try expectHolds(&copy.tables, &further);
        }
        try expectHolds(&world.tables, &model);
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
            var maintenance: storage.Maintenance = .{ .store = &world.store };
            try world.keeper.startStepped();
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
                for (0..random.uintLessThan(usize, 3)) |_| _ = try maintenance.step();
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
        try world.keeper.startStepped();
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
    try keeper.startStepped();
    var maintenance: storage.Maintenance = .{ .store = &store };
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
        _ = try maintenance.step();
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

test "threads hand rows over at once and none is lost" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.open(io);
    defer world.close();
    try world.keeper.start();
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
        var maintenance: storage.Maintenance = .{ .store = &world.store };
        try world.keeper.startStepped();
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
            while (try maintenance.step() == .progressed) {}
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

// The roll: a settle commits the store's pages and the log begins its next segment, which takes
// its name once the one before is synced whole. Nothing waits on a sync for it, so a crash may come
// at any of its steps, and a store may be durable past the log.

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

/// A world written every tick on a disk whose syncs take time, with the model as of every tick.
const Rolling = struct {
    deterministic: DeterministicIo,
    world: World = undefined,
    maintenance: storage.Maintenance = undefined,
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
        self.* = .{ .deterministic = try .init(testing.allocator, .{ .seed = seed, .bounds = .{ .disks_max = 24 }, .faults = .{ .sync_ns = timing.sync_ns, .sync_block_ns = timing.sync_block_ns } }), .prng = .init(seed) };
        errdefer self.deterministic.deinit();
        var options = rolling_options;
        options.simulated = self.deterministic.disk;
        options.damage = &self.damage;
        try self.world.openWith(self.deterministic.io(), options);
        errdefer self.world.close();
        self.maintenance = .{ .store = &self.world.store };
        try self.states.append(testing.allocator, self.model);
        try self.world.keeper.startStepped();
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
        while (try self.maintenance.step() == .progressed) {}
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

/// One image of the disk at an operation, in one mode.
const Again = struct {
    target: u64,
    mode: SimulatedDisk.Mode,
    image: ?*SimulatedDisk = null,

    fn hook(self: *Again) SimulatedDisk.Hook {
        return .{ .context = self, .run = take };
    }

    fn take(context: *anyopaque, disk: *SimulatedDisk) void {
        const self: *Again = @ptrCast(@alignCast(context));
        if (disk.operations != self.target) return;
        self.image = disk.image(.{ .mode = self.mode, .seed = self.target });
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
    const held = held: {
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
        break :held held;
    };
    const operations = restarted.disk.operations - before;
    if (go_on) try goOn(restarted.disk, held, states[held], salt);
    return operations;
}

/// Ticks written after a recovery and made durable are there after a crash, and after one more:
/// nothing the log held past what the recovery took up is read as a later entry.
fn goOn(recovered: *SimulatedDisk, held: u64, from: Model, salt: u64) !void {
    var prng: std.Random.DefaultPrng = .init(salt);
    const random = prng.random();
    var model = from;
    // Values no tick before wrote.
    var count: u32 = 1 << 24;
    var tick = held;
    var disk = recovered.image(.{ .mode = .persist, .power = false });
    for (0..3) |round| {
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = salt +% round, .disk = disk, .faults = .{ .sync_ns = rolling_sync_ns } });
        defer deterministic.deinit();
        var world: World = undefined;
        try openRolling(&world, &deterministic);
        defer world.close();
        try testing.expectEqual(tick, world.store.lastTick());
        try expectHolds(&world.tables, &model);
        if (round == 2) return;
        try world.keeper.startStepped();
        for (0..3) |_| {
            try writeFew(&world.tables, &model, random, &count);
            tick += 1;
            _ = try world.store.commit(tick);
            _ = world.keeper.step(std.math.maxInt(usize));
        }
        try world.store.waitDurable(world.store.lastCommit());
        disk = deterministic.disk.image(.{ .mode = crash_modes[(salt +% round) % crash_modes.len], .seed = salt });
        world.keeper.abandon();
    }
}

/// Every image of a cut recovers and goes on, and power cut again at each operation of the
/// recovery of one of them recovers as well.
fn expectCutRecovers(cut: *const Cut, states: []const Model) !void {
    for (cut.images, 0..) |image, index| {
        const salt = cut.target *% crash_modes.len + index;
        const operations = try expectRecovery(image, cut.durable, cut.committed, states, salt, true);
        if (index != cut.target % crash_modes.len) continue;
        for (1..operations + 1) |at| {
            const second = second: {
                var restarted: DeterministicIo = try .init(testing.allocator, .{ .seed = salt, .disk = image.image(.{ .mode = .persist, .power = false }), .faults = .{ .sync_ns = rolling_sync_ns } });
                defer restarted.deinit();
                var again: Again = .{ .target = restarted.disk.operations + at, .mode = crash_modes[(cut.target + at) % crash_modes.len] };
                restarted.disk.hook = again.hook();
                var world: World = undefined;
                try openRolling(&world, &restarted);
                restarted.disk.hook = null;
                world.close();
                break :second again.image.?;
            };
            defer second.release();
            _ = try expectRecovery(second, cut.durable, cut.committed, states, salt +% at, false);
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
    for ([_]Timing{ .{}, flushing }) |timing| {
        const scenario: Scenario = try .of(seed, timing);
        for (scenario.windows[0..scenario.count]) |window| {
            var target = window.first;
            while (target <= window.last) : (target += 1) try cutAt(seed, scenario, target);
        }
        // Syncs that take as long as the data they flush end the roll before the store's commit
        // is durable: the cut waits on the store, not only on the roll.
        if (timing.sync_block_ns != 0) try testing.expect(scenario.waited_store);
    }
}

test "a store durable past the log while a roll is out recovers its commit, and the log goes on from the commit's marker" {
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

/// A world the version before wrote, when its settle synced the log and rolled it in place: each
/// file compressed, and the ticks it must recover one of. It wrote one or two rows a tick from a
/// generator seeded 61, as `writeFew` draws them, on a store of `rolling_options`.
const OldWorld = struct {
    name: []const u8,
    durable: u64,
    committed: u64,
    files: []const struct { name: []const u8, compressed: []const u8 },
};

const old_worlds = [_]OldWorld{
    // Stopped cleanly at tick 40.
    .{ .name = "stopped", .durable = 40, .committed = 40, .files = &.{
        .{ .name = "world", .compressed = @embedFile("testdata/old_layout/stopped/world.zst") },
        .{ .name = "world.wal", .compressed = @embedFile("testdata/old_layout/stopped/world.wal.zst") },
        .{ .name = "world.wal.next", .compressed = @embedFile("testdata/old_layout/stopped/world.wal.next.zst") },
        .{ .name = "world.log.000000000006", .compressed = @embedFile("testdata/old_layout/stopped/world.log.000000000006.zst") },
    } },
    // Power cut, keeping only what was synced, right after a settle: the segment it ended not yet
    // cut.
    .{ .name = "settling", .durable = 31, .committed = 31, .files = &.{
        .{ .name = "world", .compressed = @embedFile("testdata/old_layout/settling/world.zst") },
        .{ .name = "world.wal", .compressed = @embedFile("testdata/old_layout/settling/world.wal.zst") },
        .{ .name = "world.wal.next", .compressed = @embedFile("testdata/old_layout/settling/world.wal.next.zst") },
        .{ .name = "world.log.000000000003", .compressed = @embedFile("testdata/old_layout/settling/world.log.000000000003.zst") },
        .{ .name = "world.log.000000000004", .compressed = @embedFile("testdata/old_layout/settling/world.log.000000000004.zst") },
    } },
    // Power cut, tearing what was not synced, some ticks after a settle.
    .{ .name = "later", .durable = 35, .committed = 36, .files = &.{
        .{ .name = "world", .compressed = @embedFile("testdata/old_layout/later/world.zst") },
        .{ .name = "world.wal", .compressed = @embedFile("testdata/old_layout/later/world.wal.zst") },
        .{ .name = "world.wal.next", .compressed = @embedFile("testdata/old_layout/later/world.wal.next.zst") },
        .{ .name = "world.log.000000000004", .compressed = @embedFile("testdata/old_layout/later/world.log.000000000004.zst") },
    } },
};

/// The model `writeFew` leaves, with no tables.
fn writeFewModel(model: *Model, random: std.Random, count: *u32) void {
    const which = random.uintLessThan(usize, 2);
    const size = 1 + random.uintLessThan(usize, 2);
    for (0..size) |_| {
        const number = random.uintLessThan(usize, keys);
        count.* += 1;
        const gone = random.uintLessThan(u8, 5) == 0;
        model.values[which][number] = if (gone) null else count.*;
    }
}

test "worlds the version before wrote, before the roll was its own, open unchanged and go on" {
    var states: std.ArrayList(Model) = .empty;
    defer states.deinit(testing.allocator);
    {
        var prng: std.Random.DefaultPrng = .init(61);
        var model: Model = .{};
        var count: u32 = 0;
        try states.append(testing.allocator, model);
        for (0..40) |_| {
            writeFewModel(&model, prng.random(), &count);
            try states.append(testing.allocator, model);
        }
    }
    for (old_worlds, 0..) |old, index| {
        var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = index, .bounds = .{ .disks_max = 8 }, .faults = .{ .sync_ns = rolling_sync_ns } });
        defer deterministic.deinit();
        const io = deterministic.io();
        for (old.files) |file| {
            var bytes: std.Io.Writer.Allocating = .init(testing.allocator);
            defer bytes.deinit();
            var compressed: std.Io.Reader = .fixed(file.compressed);
            var decompress: std.compress.zstd.Decompress = .init(&compressed, &.{}, .{});
            _ = try decompress.reader.streamRemaining(&bytes.writer);
            const written = try std.Io.Dir.cwd().createFile(io, file.name, .{});
            defer written.close(io);
            try written.writePositionalAll(io, bytes.written(), 0);
        }
        _ = try expectRecovery(deterministic.disk, old.durable, old.committed, states.items, index, true);
    }
}
