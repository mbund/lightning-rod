const records = @import("records");
const metrics = @import("metrics");
const std = @import("std");
const Cache = @import("records").Cache;
const Store = @import("storage").Store;
test "a failed cache load cannot become a cached missing record" {
    const table_resources = try records.Resources.init(std.testing.allocator, std.testing.io, .{ .readers = 1, .writers = 1 });
    defer table_resources.deinit();
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_bytes: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_bytes, ".zig-cache/tmp/{s}/oversized", .{directory.sub_path});
    var owner = try Store.init(allocator, io, .{ .path = path });
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const transaction = owner.transaction();
    defer transaction.fail();
    const space = try transaction.openSpace("test");
    try records.Table.init(space, table_resources).put("a", "oversized");
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 32 });
    defer registry.deinit();
    var cache = try Cache.init(arena.allocator(), io, records.Table.init(space, table_resources), .{ .metrics = &registry, .slots = 2, .value_bytes = 4 });
    try std.testing.expectError(error.BufferTooSmall, cache.acquire("a"));
    try std.testing.expectError(error.FailedTransaction, cache.acquire("a"));
    try std.testing.expectError(error.FailedTransaction, owner.commit(1));
    for (cache.entries) |entry| try std.testing.expectEqual(@as(usize, 0), entry.pins);
}

test "unpublished fills pin final buffers without poisoning temporary readers or checkpoints" {
    const Backend = struct {
        pub const write_batch_size = 192;
        writes: usize = 0,
        pub fn getBatch(_: *@This(), _: []const records.Get, lengths: []?usize) !void {
            @memset(lengths, null);
        }
        pub fn putBatch(self: *@This(), writes: []const records.Write) !void {
            self.writes += writes.len;
        }
        pub fn fail(_: *@This()) void {}
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cache = try records.CacheFor(Backend).init(arena.allocator(), std.testing.io, .{}, .{ .slots = 1, .key_bytes = 1, .value_bytes = 8193 });
    const initial = try cache.acquire("a");
    const canceled = initial.reserve();
    initial.release();
    try cache.flush();
    try std.testing.expectEqual(@as(usize, 0), cache.backend.writes);
    try std.testing.expectError(error.CachePinned, cache.acquire("b"));
    canceled.cancel();
    const next = try cache.acquire("b");
    const fill = next.reserve();
    next.release();
    @memset(fill.bytes, 7);
    fill.publish(fill.bytes.len);
    const read = try cache.acquire("b");
    try std.testing.expectEqual(fill.bytes.ptr, read.read().?.ptr);
    try std.testing.expectEqual(@as(u8, 7), read.read().?[8192]);
    read.release();
    try cache.flush();
    try std.testing.expectEqual(@as(usize, 1), cache.backend.writes);
}

test "reservation transfers only selected dirty victims without backend writes" {
    const Backend = struct {
        pub const write_batch_size = 192;
        writes: usize = 0,
        pub fn getBatch(_: *@This(), _: []const records.Get, lengths: []?usize) !void {
            @memset(lengths, null);
        }
        pub fn putBatch(self: *@This(), entries: []const records.Write) !void {
            self.writes += entries.len;
        }
        pub fn fail(_: *@This()) void {}
    };
    const TestCache = records.CacheFor(Backend);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cache = try TestCache.init(arena.allocator(), std.testing.io, .{}, .{ .slots = 4, .value_bytes = 1 });
    for ([_][]const u8{ "a", "b", "c", "d" }) |key| {
        const lease = try cache.acquire(key);
        lease.edit()[0] = key[0];
        lease.commit(1);
        lease.release();
    }
    var leases: [1]TestCache.Lease = undefined;
    var victims: [1]TestCache.Lease = undefined;
    const reservation = try cache.reserveMany(&.{"e"}, &leases, &victims, cache.entries.len);
    try std.testing.expect(reservation == .writeback);
    try std.testing.expectEqual(@as(usize, 1), reservation.writeback.len);
    try std.testing.expectEqual(@as(usize, 0), cache.backend.writes);
    const victim = reservation.writeback[0];
    try std.testing.expectEqual(@as(usize, 1), cache.entries[victim.index].pins);
    const old = victim.read().?[0];
    const replacement = try cache.acquire("e");
    defer replacement.release();
    try std.testing.expect(replacement.index != victim.index);
    try std.testing.expectEqual(old, victim.read().?[0]);
    victim.release();
}

