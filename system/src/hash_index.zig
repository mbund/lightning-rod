//! Integer keys to values in pages of a pool, found by hashing: for keys asked for at random, where
//! a sorted set's walk down its nodes costs more (measured 3 to 6 times on a cache's pattern). It is
//! never more than half full, so a probe ends soon: past that it doubles, taking pages from its
//! pool, as many as its keys need and no more. Two tables of pages are made with it, one for the
//! keys now and one to double into, so growing asks nothing of the allocator.

const std = @import("std");

const assert = std.debug.assert;

pub fn HashIndex(comptime P: type, comptime Key: type, comptime Value: type) type {
    comptime assert(@typeInfo(Key).int.signedness == .unsigned);
    return struct {
        const Self = @This();
        const Bucket = struct { key: Key, value: Value, used: bool };
        const first_room = 16;

        tables: [2]P.Array(Bucket),
        /// Which of `tables` holds the keys.
        current: u1 = 0,
        len: usize = 0,

        pub fn init(allocator: std.mem.Allocator, pool: *P.Pool) !Self {
            var first: P.Array(Bucket) = try .init(allocator, pool);
            errdefer first.deinit(allocator);
            var second: P.Array(Bucket) = try .init(allocator, pool);
            errdefer second.deinit(allocator);
            return .{ .tables = .{ first, second } };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (&self.tables) |*each| each.deinit(allocator);
            self.* = undefined;
        }

        /// The bytes it takes beside the pages of its pool.
        pub fn tableBytes(self: *const Self) usize {
            return self.tables[0].tableBytes() + self.tables[1].tableBytes();
        }

        fn table(self: *const Self) *const P.Array(Bucket) {
            return &self.tables[self.current];
        }

        /// A multiply for each half, folded: keys are mostly small integers packed side by side.
        fn spread(key: Key) u64 {
            const wide: u128 = key;
            const mixed = @as(u64, @truncate(wide)) *% 0x9e3779b97f4a7c15 ^ @as(u64, @truncate(wide >> 64)) *% 0xc2b2ae3d27d4eb4f;
            return mixed ^ (mixed >> 29);
        }

        /// Where a key is, or the first empty bucket where it would go.
        fn place(self: *const Self, key: Key) usize {
            const buckets = self.table();
            const mask = buckets.len - 1;
            var at: usize = @as(usize, @truncate(spread(key))) & mask;
            while (true) : (at = (at + 1) & mask) {
                const bucket = buckets.at(at);
                if (!bucket.used or bucket.key == key) return at;
            }
        }

        pub fn get(self: *const Self, key: Key) ?*Value {
            if (self.len == 0) return null;
            const bucket = self.table().at(self.place(key));
            return if (bucket.used) &bucket.value else null;
        }

        /// The key's value, made if it was not there, when it is for the caller to write. Running
        /// out of pages leaves it as it was.
        pub fn getOrAdd(self: *Self, key: Key) !struct { value: *Value, existing: bool } {
            if ((self.len + 1) * 2 > self.table().len) try self.grow();
            const bucket = self.table().at(self.place(key));
            if (bucket.used) return .{ .value = &bucket.value, .existing = true };
            bucket.* = .{ .key = key, .value = undefined, .used = true };
            self.len += 1;
            return .{ .value = &bucket.value, .existing = false };
        }

        /// The value taken out, if the key was there. What follows in its run moves up, so no
        /// probe ever passes a hole.
        pub fn remove(self: *Self, key: Key) ?Value {
            if (self.len == 0) return null;
            const buckets = self.table();
            const mask = buckets.len - 1;
            var hole = self.place(key);
            if (!buckets.at(hole).used) return null;
            const value = buckets.at(hole).value;
            var at = hole;
            while (true) {
                at = (at + 1) & mask;
                const bucket = buckets.at(at);
                if (!bucket.used) break;
                const home = @as(usize, @truncate(spread(bucket.key))) & mask;
                // It stays if its home lies after the hole, up to where it is.
                const stays = if (hole <= at) (home > hole and home <= at) else (home > hole or home <= at);
                if (stays) continue;
                buckets.at(hole).* = bucket.*;
                hole = at;
            }
            buckets.at(hole).used = false;
            self.len -= 1;
            return value;
        }

        /// Empty again, the pages of its buckets given back.
        pub fn clear(self: *Self) void {
            self.tables[0].clear();
            self.tables[1].clear();
            self.len = 0;
        }

        fn grow(self: *Self) !void {
            const old = &self.tables[self.current];
            const new = &self.tables[self.current ^ 1];
            assert(new.len == 0);
            errdefer new.clear();
            try new.ensureFilled(@max(first_room, 2 * old.len), .{ .key = 0, .value = undefined, .used = false });
            self.current ^= 1;
            for (0..old.len) |at| {
                const bucket = old.at(at).*;
                if (bucket.used) self.table().at(self.place(bucket.key)).* = bucket;
            }
            old.clear();
        }

        /// Every key with its value, in no order. Adding or taking out a key ends it.
        pub fn iterator(self: *const Self) Iterator {
            return .{ .buckets = self.table(), .at = 0 };
        }

        pub const Iterator = struct {
            buckets: *const P.Array(Bucket),
            at: usize,

            pub fn next(self: *Iterator) ?struct { key: Key, value: *Value } {
                while (self.at < self.buckets.len) {
                    const bucket = self.buckets.at(self.at);
                    self.at += 1;
                    if (bucket.used) return .{ .key = bucket.key, .value = &bucket.value };
                }
                return null;
            }
        };
    };
}

const testing = std.testing;
const pages = @import("pages.zig");

test "a hash index holds what a plain map would, through growth, removals and clears" {
    const P = pages.Pages(8 * 1024);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var pool = try P.Pool.init(arena.allocator(), 256 * P.page_bytes);
    var index = try HashIndex(P, u64, u32).init(arena.allocator(), &pool);
    var model: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer model.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    for (0..60_000) |step| {
        // A narrow spread, so keys come back and runs form; a growing phase, then a shrinking one.
        const key = random.uintLessThan(u64, 5000) * 64;
        if (step % 20_000 == 19_999) {
            index.clear();
            model.clearRetainingCapacity();
            try testing.expectEqual(pool.pageCount(), pool.freeCount());
        } else if (random.uintLessThan(u8, 10) < @as(u8, if (step % 20_000 < 10_000) 7 else 3)) {
            const found = try index.getOrAdd(key);
            const expected = try model.getOrPut(testing.allocator, key);
            try testing.expectEqual(expected.found_existing, found.existing);
            found.value.* = @truncate(step);
            expected.value_ptr.* = @truncate(step);
        } else {
            const expected: ?u32 = if (model.fetchRemove(key)) |entry| entry.value else null;
            try testing.expectEqual(expected, index.remove(key));
        }
        try testing.expectEqual(model.count(), index.len);
        if (step % 997 != 0) continue;
        var walk = model.iterator();
        while (walk.next()) |entry| try testing.expectEqual(entry.value_ptr.*, index.get(entry.key_ptr.*).?.*);
        var seen: usize = 0;
        var all = index.iterator();
        while (all.next()) |entry| : (seen += 1) try testing.expectEqual(model.get(entry.key).?, entry.value.*);
        try testing.expectEqual(model.count(), seen);
    }
}

test "running out of pages while doubling leaves a hash index as it was" {
    // Three pages: the table that doubles to two pages fits, the one after takes a page and fails.
    const P = pages.Pages(4096);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var pool = try P.Pool.init(arena.allocator(), 3 * P.page_bytes);
    var index = try HashIndex(P, u64, u32).init(arena.allocator(), &pool);
    var count: u32 = 0;
    while (index.getOrAdd(count)) |found| : (count += 1) {
        found.value.* = count;
    } else |err| try testing.expectEqual(error.MemoryExhausted, err);
    const free = pool.freeCount();
    try testing.expect(free > 0);
    // Again, and nothing is lost or kept.
    try testing.expectError(error.MemoryExhausted, index.getOrAdd(count));
    try testing.expectEqual(free, pool.freeCount());
    try testing.expectEqual(@as(usize, count), index.len);
    for (0..count) |key| try testing.expectEqual(@as(u32, @intCast(key)), index.get(key).?.*);
}
