//! Keys known all at once, as definitions are at startup or as a datapack reloads: put in, sorted
//! once, then only found, by a search through them in order. It stands where a hash table of names or
//! ids built once would, and holds nothing but the keys and their numbers.

const std = @import("std");

const assert = std.debug.assert;

/// `Key` is a byte string: a slice of bytes, or an array of them.
pub fn Lookup(comptime Key: type) type {
    return struct {
        const Self = @This();
        pub const Entry = struct { key: Key, index: u32 };

        entries: []Entry = &.{},
        count: usize = 0,
        sealed: bool = false,

        /// None, and found at once: nothing is in it.
        pub const empty: Self = .{ .sealed = true };

        /// Room for `capacity` keys, put in before it is sealed.
        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            return .{ .entries = try allocator.alloc(Entry, capacity) };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.entries);
            self.* = undefined;
        }

        /// A slice key is borrowed until the lookup goes.
        pub fn put(self: *Self, key: Key, index: u32) void {
            assert(!self.sealed and self.count < self.entries.len);
            self.entries[self.count] = .{ .key = key, .index = index };
            self.count += 1;
        }

        /// Sorted, and found from now on. The same key twice is an error of whoever put them.
        pub fn seal(self: *Self) error{DuplicateKey}!void {
            assert(!self.sealed);
            const held = self.entries[0..self.count];
            std.sort.pdq(Entry, held, {}, struct {
                fn before(_: void, a: Entry, b: Entry) bool {
                    return order(bytes(&a.key), bytes(&b.key)) == .lt;
                }
            }.before);
            if (held.len > 1) for (held[1..], held[0 .. held.len - 1]) |entry, previous| {
                if (order(bytes(&entry.key), bytes(&previous.key)) == .eq) return error.DuplicateKey;
            };
            self.sealed = true;
        }

        /// Sorted, and found from now on: of keys put more than once, the last put stands, as a
        /// later definition of a name replaces an earlier one.
        pub fn sealLastWins(self: *Self) void {
            assert(!self.sealed);
            const held = self.entries[0..self.count];
            // lint: stable sort, those of one key stay in the order they were put.
            std.sort.block(Entry, held, {}, struct {
                fn before(_: void, a: Entry, b: Entry) bool {
                    return order(bytes(&a.key), bytes(&b.key)) == .lt;
                }
            }.before);
            var kept: usize = 0;
            for (held, 0..) |entry, at| {
                if (at + 1 < held.len and order(bytes(&entry.key), bytes(&held[at + 1].key)) == .eq) continue;
                held[kept] = entry;
                kept += 1;
            }
            self.count = kept;
            self.sealed = true;
        }

        pub fn get(self: *const Self, key: Key) ?u32 {
            assert(self.sealed);
            const held = self.entries[0..self.count];
            const at = std.sort.lowerBound(Entry, held, bytes(&key), struct {
                fn compare(sought: []const u8, entry: Entry) std.math.Order {
                    return order(sought, bytes(&entry.key));
                }
            }.compare);
            if (at == held.len or order(bytes(&key), bytes(&held[at].key)) != .eq) return null;
            return held[at].index;
        }

        fn bytes(key: *const Key) []const u8 {
            return switch (@typeInfo(Key)) {
                .pointer => key.*,
                .array => key,
                else => @compileError("a lookup key is bytes"),
            };
        }

        fn order(a: []const u8, b: []const u8) std.math.Order {
            return std.mem.order(u8, a, b);
        }
    };
}

const testing = std.testing;

test "a lookup finds every key it was given, and nothing else" {
    var names = try Lookup([]const u8).init(testing.allocator, 4);
    defer names.deinit(testing.allocator);
    for ([_][]const u8{ "minecraft:stone", "minecraft:dirt", "a", "minecraft:stone_bricks" }, 0..) |name, index| names.put(name, @intCast(index));
    try names.seal();
    try testing.expectEqual(@as(?u32, 0), names.get("minecraft:stone"));
    try testing.expectEqual(@as(?u32, 3), names.get("minecraft:stone_bricks"));
    try testing.expectEqual(@as(?u32, 2), names.get("a"));
    try testing.expectEqual(@as(?u32, null), names.get("minecraft:ston"));
    try testing.expectEqual(@as(?u32, null), names.get(""));

    var ids = try Lookup([32]u8).init(testing.allocator, 300);
    defer ids.deinit(testing.allocator);
    for (0..300) |index| {
        var id: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(std.mem.asBytes(&index), &id, .{});
        ids.put(id, @intCast(index));
    }
    try ids.seal();
    for (0..300) |index| {
        var id: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(std.mem.asBytes(&index), &id, .{});
        try testing.expectEqual(@as(?u32, @intCast(index)), ids.get(id));
    }
    try testing.expectEqual(@as(?u32, null), ids.get(@splat(0)));

    var twice = try Lookup([]const u8).init(testing.allocator, 2);
    defer twice.deinit(testing.allocator);
    twice.put("same", 0);
    twice.put("same", 1);
    try testing.expectError(error.DuplicateKey, twice.seal());
}

test "of a key put twice, the last stands when that is asked for" {
    var names = try Lookup([]const u8).init(testing.allocator, 5);
    defer names.deinit(testing.allocator);
    for ([_][]const u8{ "b", "a", "b", "c", "b" }, 0..) |name, index| names.put(name, @intCast(index));
    names.sealLastWins();
    try testing.expectEqual(@as(?u32, 4), names.get("b"));
    try testing.expectEqual(@as(?u32, 1), names.get("a"));
    try testing.expectEqual(@as(?u32, 3), names.get("c"));
    try testing.expectEqual(@as(usize, 3), names.count);
}
