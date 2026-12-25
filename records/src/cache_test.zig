const records = @import("records");
const std = @import("std");

/// A cache in front of a backend that holds nothing, and whose slots a test fills itself.
const Backend = struct {
    failed: bool = false,
    pub fn putBatch(_: *Backend, _: []const records.Write) !void {}
    pub fn fail(self: *Backend) void {
        self.failed = true;
    }
};
const Cache = records.CacheFor(Backend);

fn acquire(cache: *Cache, key: []const u8) !Cache.Lease {
    var leases: [1]Cache.Lease = undefined;
    var victims: [1]Cache.Lease = undefined;
    if (try cache.reserveMany(&.{key}, &leases, &victims) != .ready) return error.NotReady;
    return leases[0];
}

test "a slot being filled stays its key's until the fill is over, and is published where it was filled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cache = try Cache.init(arena.allocator(), .{}, .{ .slots = 1, .key_bytes = 1, .value_bytes = 8193 });
    const initial = try acquire(&cache, "a");
    const canceled = initial.reserve();
    initial.release();
    try std.testing.expectError(error.NotReady, acquire(&cache, "b"));
    canceled.cancel();
    const next = try acquire(&cache, "b");
    const fill = next.reserve();
    next.release();
    @memset(fill.bytes, 7);
    fill.publish(fill.bytes.len);
    const read = try acquire(&cache, "b");
    defer read.release();
    try std.testing.expectEqual(fill.bytes.ptr, read.read().?.ptr);
    try std.testing.expectEqual(@as(u8, 7), read.read().?[8192]);
    try std.testing.expectEqual(@as(usize, 1), cache.dirty_entries.count);
}

test "a dirty record in the way is handed out pinned, and stays until it is written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cache = try Cache.init(arena.allocator(), .{}, .{ .slots = 4, .key_bytes = 1, .value_bytes = 1 });
    for ([_][]const u8{ "a", "b", "c", "d" }) |key| {
        const lease = try acquire(&cache, key);
        lease.edit()[0] = key[0];
        lease.commit(1);
        lease.release();
    }
    var leases: [2]Cache.Lease = undefined;
    var victims: [2]Cache.Lease = undefined;
    // Asked for twice, a key takes one slot.
    const reservation = try cache.reserveMany(&.{ "e", "e" }, &leases, &victims);
    try std.testing.expectEqual(@as(usize, 1), reservation.writeback.len);
    const victim = reservation.writeback[0];
    try std.testing.expectEqual(@as(usize, 1), cache.pinned_entries);
    try std.testing.expectEqual(victim.key()[0], victim.read().?[0]);
    victim.markWritten();
    victim.release();
    try std.testing.expect(try cache.reserveMany(&.{ "e", "e" }, &leases, &victims) == .ready);
    try std.testing.expectEqual(victim.index, leases[0].index);
    try std.testing.expectEqual(leases[0].index, leases[1].index);
    for (leases) |lease| lease.release();
    try std.testing.expectEqual(@as(usize, 0), cache.pinned_entries);
}

test "an edit let go without a commit fails the cache and what is behind it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cache = try Cache.init(arena.allocator(), .{}, .{ .slots = 1, .key_bytes = 1, .value_bytes = 1 });
    const lease = try acquire(&cache, "a");
    _ = lease.edit();
    lease.release();
    try std.testing.expect(cache.backend.failed);
    try std.testing.expectError(error.FailedTransaction, acquire(&cache, "a"));
}
