const std = @import("std");
const records = @import("records");
const storage = @import("storage");
const metrics = @import("metrics");
const structure = @import("structure_test.zig");
const testing = @import("storage_testing");
const fault = @import("fault_disk");

test "record decoding rejects invalid inline prefixes and older node versions" {
    const table_resources = try records.Resources.init(std.testing.allocator, std.testing.io, .{ .readers = 1, .writers = 1 });
    defer table_resources.deinit();
    const io = std.testing.io;
    var temporary = try testing.directory(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/prefix", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    const options: storage.Store.Options = .{ .path = path };
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        const table = records.Table.init(try store.openSpace("records"), table_resources);
        const value: [5964]u8 = @splat(17);
        try table.put("key", &value);
        try store.waitDurable(try store.commit(1));
    }
    const Invalid = struct { representation: u16, length: u32 = 5964, version: u8 = 2 };
    const cases = [_]Invalid{
        .{ .representation = 3 | (5000 << 2) },
        .{ .representation = 3 | (6000 << 2) },
        .{ .representation = 1 | (1 << 2) },
        .{ .representation = 0 | (1 << 2) },
        .{ .representation = 3 | (1900 << 2), .length = 1900 },
        .{ .representation = 3 | (1900 << 2), .version = 1 },
    };
    for (cases) |invalid| {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        const space = try store.openSpace("records");
        const root = (try space.getRoot()).?;
        var page: storage.Page = undefined;
        try space.readPages(&.{.{ .id = root, .destination = &page }});
        page[5] = invalid.version;
        std.mem.writeInt(u16, page[18..20], invalid.representation, .little);
        std.mem.writeInt(u32, page[20..24], invalid.length, .little);
        try space.writePages(&.{.{ .id = root, .source = &page }});
        var value: [5964]u8 = undefined;
        try std.testing.expectError(error.Corrupt, records.Table.init(space, table_resources).get("key", &value));
    }
}

test "bulk sorting bounds writes and preserves last writes across sorting windows" {
    const table_resources = try records.Resources.init(std.testing.allocator, std.testing.io, .{ .readers = 1, .writers = 1 });
    defer table_resources.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/bulk", .{temporary.sub_path});
    defer allocator.free(path);
    const options: storage.Store.Options = .{ .path = path };
    var registry = try metrics.Registry.init(allocator, io, .{ .capacity = 64 });
    defer registry.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = path, .metrics = &registry });
    defer store.deinit();
    var table = records.Table.init(try store.openSpace("records"), table_resources);
    const keys = try allocator.alloc([16]u8, 4096);
    defer allocator.free(keys);
    const writes = try allocator.alloc(records.Write, 8192);
    defer allocator.free(writes);
    var order: [4096]u16 = undefined;
    const value: [519]u8 = @splat(17);
    for (keys, &order, 0..) |*key, *id, at| {
        std.mem.writeInt(u128, key, at, .big);
        id.* = @intCast(at);
    }
    var prng = std.Random.DefaultPrng.init(0x6261746368);
    prng.random().shuffle(u16, &order);
    for (writes[0..4096], order) |*write, id| write.* = .{ .key = &keys[id], .value = &value };
    try table.putBatch(writes[0..4096]);
    try std.testing.expect(store.wal_bytes.value() < 4096 * value.len * 2);
    for (writes[4096..], order) |*write, id| write.* = .{ .key = &keys[id], .value = if (id % 3 == 0) null else "last" };
    try table.putBatch(writes);
    _ = try structure.inspect(table);
    try store.waitDurable(try store.commit(1));
    store.deinit();
    store = try storage.Store.init(allocator, io, options);
    table = records.Table.init(try store.openSpace("records"), table_resources);
    _ = try structure.inspect(table);
    var bytes: [519]u8 = undefined;
    for (keys, 0..) |*key, id| {
        const length = try table.get(key, &bytes);
        if (id % 3 == 0) {
            try std.testing.expectEqual(null, length);
        } else {
            try std.testing.expectEqual(@as(?usize, 4), length);
            try std.testing.expectEqualStrings("last", bytes[0..length.?]);
        }
    }
}

test "independent lookups and mutations progress around a paused read on small stacks" {
    const Actor = struct {
        table: records.Table,
        length: usize,
        expected: u8,
        write: bool = false,
        gate: ?*fault.Disk.IoGate = null,
        bytes: [8193]u8 = undefined,
        done: std.Io.Event = .unset,
        result: anyerror!void = {},
        fn run(self: *@This()) void {
            if (self.gate) |gate| gate.thread.store(std.Thread.getCurrentId(), .release);
            self.result = self.execute();
            self.done.set(std.testing.io);
        }
        fn execute(self: *@This()) !void {
            if (self.write) {
                @memset(self.bytes[0..self.length], self.expected);
                try self.table.put("key", self.bytes[0..self.length]);
            }
            try std.testing.expectEqual(@as(?usize, self.length), try self.table.get("key", &self.bytes));
            try std.testing.expect(std.mem.allEqual(u8, self.bytes[0..self.length], self.expected));
        }
    };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = try testing.directory(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/readers", .{temporary.sub_path});
    defer allocator.free(path);
    const pages = try storage.Resources.init(allocator, io, .{ .cache_pages = 1, .readers = 2, .io_mode = .standard });
    defer pages.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard, .resources = pages, .maximum_wal_pages = 128 });
    defer store.deinit();
    const resources = try records.Resources.init(allocator, io, .{ .readers = 2, .writers = 1 });
    defer resources.deinit();
    const a = try store.openSpace("a");
    const b = try store.openSpace("b");
    const c = try store.openSpace("c");
    const first = records.Table.init(a, resources);
    const second = records.Table.init(b, resources);
    const third = records.Table.init(c, resources);
    const large: [8193]u8 = @splat(31);
    const small: [32]u8 = @splat(22);
    try first.put("key", &large);
    try second.put("key", &small);
    const root = (try a.getRoot()).?;
    const offset = store.locations.get(@backingInt(root)).?.current;
    var disk = try fault.Disk.init(allocator, io, &.{ store.database, store.wal }, std.math.maxInt(usize), false);
    defer disk.deinit();
    const modeled = disk.interface();
    defer disk.detach();
    store.bindIo(modeled);
    var gate: fault.Disk.IoGate = .{ .file = store.wal, .offset = offset + 32 };
    disk.read_gate = &gate;
    var paused: Actor = .{ .table = first, .length = large.len, .expected = 31, .gate = &gate };
    const background = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Actor.run, .{&paused});
    defer background.join();
    defer gate.release.set(io);
    try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var lookup: Actor = .{ .table = second, .length = small.len, .expected = 22 };
    const reader = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Actor.run, .{&lookup});
    defer reader.join();
    defer gate.release.set(io);
    try lookup.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try lookup.result;
    var mutation: Actor = .{ .table = third, .length = 32, .expected = 17, .write = true };
    const writer = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Actor.run, .{&mutation});
    defer writer.join();
    defer gate.release.set(io);
    try mutation.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try mutation.result;
    try std.testing.expect(!paused.done.isSet());
    gate.release.set(io);
    try paused.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try paused.result;
}

test "cached record locations preserve collisions deletion and root replacement" {
    const io = std.testing.io;
    for ([_]usize{ 0, 1, 5 }) |capacity| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/locations", .{temporary.sub_path});
        var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
        defer store.deinit();
        const resources = try records.Resources.init(std.testing.allocator, io, .{ .cached_locations = capacity });
        defer resources.deinit();
        const space = try store.openSpace("records");
        const table = records.Table.init(space, resources);
        try table.putBatch(&.{ .{ .key = "first", .value = "one" }, .{ .key = "second", .value = "two" } });
        var bytes: [4][32]u8 = undefined;
        var requests: [4]records.Get = undefined;
        var lengths: [4]?usize = undefined;
        for ([_][]const u8{ "first", "second", "first", "missing" }, &bytes, &requests) |key, *output, *request| request.* = .{ .key = key, .destination = output };
        for (0..4) |_| {
            try table.prefixesBatch(&requests, &lengths);
            try std.testing.expectEqual([4]?usize{ 3, 3, 3, null }, lengths);
            try std.testing.expectEqualStrings("one", bytes[0][0..3]);
            try std.testing.expectEqualStrings("two", bytes[1][0..3]);
            try std.testing.expectEqualStrings("one", bytes[2][0..3]);
        }
        if (capacity == 1) {
            try std.testing.expectEqual(@as(?usize, 3), try table.get("first", &bytes[0]));
            resources.locations[0].hash = std.hash.Wyhash.hash(0, "second");
            try std.testing.expectEqual(@as(?usize, 3), try table.get("second", &bytes[1]));
            try std.testing.expectEqualStrings("two", bytes[1][0..3]);
        }
        const root = try space.getRoot();
        try space.setRoot(null);
        try table.getBatch(&requests, &lengths);
        try std.testing.expectEqual([4]?usize{ null, null, null, null }, lengths);
        try space.setRoot(root);
        try table.getBatch(&requests, &lengths);
        try std.testing.expectEqual([4]?usize{ 3, 3, 3, null }, lengths);
        try table.putBatch(&.{ .{ .key = "first", .value = null }, .{ .key = "second", .value = "replacement" } });
        for (0..4) |_| {
            try table.getBatch(&requests, &lengths);
            try std.testing.expectEqual([4]?usize{ null, 11, null, null }, lengths);
            try std.testing.expectEqualStrings("replacement", bytes[1][0..11]);
        }
        try table.put("first", "new");
        try table.getBatch(&requests, &lengths);
        try std.testing.expectEqual([4]?usize{ 3, 11, 3, null }, lengths);
        try std.testing.expectEqualStrings("new", bytes[0][0..3]);
        try std.testing.expectEqualStrings("new", bytes[2][0..3]);
    }
}

test "compound record changes exclude concurrent commits" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_bytes: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_bytes, ".zig-cache/tmp/{s}/compound", .{temporary.sub_path});
    const io = std.testing.io;
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 128 });
    var closed = false;
    defer if (!closed) store.deinit();
    const resources = try records.Resources.init(std.testing.allocator, io, .{ .readers = 1 });
    defer resources.deinit();
    const space = try store.openSpace("test");
    const table = records.Table.init(space, resources);
    const Commit = struct {
        store: *storage.Store,
        started: std.Io.Event = .unset,
        result: anyerror!void = error.CommitNotRun,
        fn run(self: *@This()) void {
            self.started.set(self.store.io);
            self.result = blk: {
                _ = self.store.commit(1) catch |err| break :blk err;
                break :blk {};
            };
        }
    };
    var commit: Commit = .{ .store = &store };
    var thread: ?std.Thread = null;
    defer if (thread) |active| active.join();
    {
        const mutation = space.mutate();
        defer mutation.end();
        try table.putBatch(&.{.{ .key = "block", .value = "moved" }});
        thread = try std.Thread.spawn(.{}, Commit.run, .{&commit});
        commit.started.waitUncancelable(io);
        try table.putBatch(&.{.{ .key = "inventory", .value = "moved" }});
    }
    thread.?.join();
    thread = null;
    try commit.result;
    try store.waitDurable(store.lastCommit());
    try std.testing.expectEqual(@as(u64, 1), store.lastTick());
    store.deinit();
    closed = true;
    var reopened = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 128 });
    defer reopened.deinit();
    const persisted = records.Table.init(try reopened.openSpace("test"), resources);
    var block: [16]u8 = undefined;
    var inventory: [16]u8 = undefined;
    var lengths: [2]?usize = undefined;
    try persisted.getBatch(&.{ .{ .key = "block", .destination = &block }, .{ .key = "inventory", .destination = &inventory } }, &lengths);
    try std.testing.expectEqualStrings("moved", block[0..lengths[0].?]);
    try std.testing.expectEqualStrings("moved", inventory[0..lengths[1].?]);
}

