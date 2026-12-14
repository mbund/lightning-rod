const std = @import("std");
const assert = std.debug.assert;
const absent = std.math.maxInt(usize);

/// Single-owner grouping index. Entries and borrowed keys expire at clear.
pub fn BatchIndex(comptime K: type, comptime V: type, comptime Context: type) type {
    return struct {
        const Self = @This();
        const Slot = struct { hash: u64, bucket: usize };
        pub const Result = struct { found_existing: bool, key_ptr: *K, value_ptr: *V };

        keys: []K,
        data: []V,
        slots: []Slot,
        buckets: []usize,
        length: usize = 0,

        pub fn init(allocator: std.mem.Allocator, maximum: usize) !Self {
            assert(maximum > 0);
            const bucket_count = try std.math.ceilPowerOfTwo(usize, try std.math.mul(usize, maximum, 2));
            const keys = try allocator.alloc(K, maximum);
            errdefer allocator.free(keys);
            const data = try allocator.alloc(V, maximum);
            errdefer allocator.free(data);
            const slots = try allocator.alloc(Slot, maximum);
            errdefer allocator.free(slots);
            const buckets = try allocator.alloc(usize, bucket_count);
            @memset(buckets, absent);
            return .{ .keys = keys, .data = data, .slots = slots, .buckets = buckets };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.buckets);
            allocator.free(self.slots);
            allocator.free(self.data);
            allocator.free(self.keys);
            self.* = undefined;
        }

        pub fn count(self: *const Self) usize {
            return self.length;
        }

        pub fn values(self: *Self) []V {
            return self.data[0..self.length];
        }

        pub fn clear(self: *Self) void {
            // Recorded positions avoid hashing keys whose backing storage is about to be reused.
            for (self.slots[0..self.length], 0..) |slot, index| {
                assert(self.buckets[slot.bucket] == index);
                self.buckets[slot.bucket] = absent;
            }
            self.length = 0;
        }

        pub fn get(self: *const Self, key: K) ?V {
            const context: Context = .{};
            const hash = context.hash(key);
            var bucket: usize = @intCast(hash & (self.buckets.len - 1));
            var examined: usize = 0;
            while (self.buckets[bucket] != absent) : (bucket = (bucket + 1) & (self.buckets.len - 1)) {
                assert(examined < self.length);
                examined += 1;
                const index = self.buckets[bucket];
                assert(index < self.length);
                if (self.slots[index].hash == hash and context.eql(self.keys[index], key)) return self.data[index];
            }
            return null;
        }

        pub fn getOrPut(self: *Self, key: K) Result {
            const context: Context = .{};
            const hash = context.hash(key);
            var bucket: usize = @intCast(hash & (self.buckets.len - 1));
            var examined: usize = 0;
            while (self.buckets[bucket] != absent) : (bucket = (bucket + 1) & (self.buckets.len - 1)) {
                assert(examined < self.length);
                examined += 1;
                const index = self.buckets[bucket];
                assert(index < self.length);
                if (self.slots[index].hash == hash and context.eql(self.keys[index], key))
                    return .{ .found_existing = true, .key_ptr = &self.keys[index], .value_ptr = &self.data[index] };
            }
            assert(self.length < self.keys.len and self.buckets.len / 2 >= self.keys.len);
            const index = self.length;
            self.length += 1;
            self.keys[index] = key;
            self.slots[index] = .{ .hash = hash, .bucket = bucket };
            self.buckets[bucket] = index;
            assert(self.count() <= self.keys.len and self.buckets[bucket] == index);
            return .{ .found_existing = false, .key_ptr = &self.keys[index], .value_ptr = &self.data[index] };
        }
    };
}
