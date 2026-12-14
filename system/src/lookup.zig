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
