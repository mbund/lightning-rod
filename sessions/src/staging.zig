//! Where packets are written before they go into the output log: a lane for each thread that
//! sends, taken by the thread the first time it does. A lane is a stack of the bytes its thread
//! is writing, given back in any order and freed once whatever lies above it is. Publishing copies
//! a packet into the log, so a packet holds its lane only while it is written.
//!
//! A lane holds the most its thread writes at once, which its senders bound: a tick's group of
//! packets, or a background batch of columns a page each, so lanes are of two roles. Taking more is a bound broken, not a
//! state to wait out, so nothing that sends can fail for room.

const std = @import("std");
const Reserved = @import("system").Reserved;
const assert = std.debug.assert;

pub const Staging = struct {
    lanes: []Lane,
    /// Packets a lane holds at once at the most.
    entries_max: usize,

    pub const Role = enum { tick, background };

    pub const Lane = struct {
        role: Role,
        /// The thread writing in it, zero while none has.
        thread: std.atomic.Value(u64) = .init(0),
        bytes: []u8,
        used: usize = 0,
        entries: []Entry,
        count: usize = 0,
        /// The most it held at once, which sizes it.
        peak: usize = 0,
    };

    const Entry = struct { start: usize, freed: bool };

    pub const Configuration = struct {
        /// The bytes of each lane, one a thread that sends, and what the thread does.
        lanes: []const struct { bytes: usize, role: Role },
        entries: usize = 256,
    };

    pub fn init(allocator: std.mem.Allocator, config: Configuration) !Staging {
        assert(config.lanes.len > 0 and config.entries > 0);
        const lanes = try allocator.alloc(Lane, config.lanes.len);
        errdefer allocator.free(lanes);
        var made: usize = 0;
        errdefer for (lanes[0..made]) |each| {
            Reserved(u8).release(allocator, each.bytes);
            Reserved(Entry).release(allocator, each.entries);
        };
        // A lane is written before it is read, below what it holds, so its room is reserved.
        for (lanes, config.lanes) |*each, wanted| {
            const memory = try Reserved(u8).places(allocator, wanted.bytes);
            errdefer Reserved(u8).release(allocator, memory);
            each.* = .{ .role = wanted.role, .bytes = memory, .entries = try Reserved(Entry).places(allocator, config.entries) };
            made += 1;
        }
        return .{ .lanes = lanes, .entries_max = config.entries };
    }

    pub fn deinit(self: *Staging, allocator: std.mem.Allocator) void {
        for (self.lanes) |each| {
            assert(each.count == 0);
            Reserved(u8).release(allocator, each.bytes);
            Reserved(Entry).release(allocator, each.entries);
        }
        allocator.free(self.lanes);
        self.* = undefined;
    }

    pub fn memoryBytes(self: *const Staging) usize {
        var total: usize = 0;
        for (self.lanes) |each| total += each.bytes.len + each.entries.len * @sizeOf(Entry);
        return total;
    }

    /// The lane of the calling thread in `role`, taken for it the first time.
    pub fn lane(self: *Staging, role: Role) *Lane {
        const id: u64 = std.Thread.getCurrentId();
        assert(id != 0);
        for (self.lanes) |*each| if (each.role == role and each.thread.load(.acquire) == id) return each;
        for (self.lanes) |*each| {
            if (each.role == role and each.thread.cmpxchgStrong(0, id, .acq_rel, .acquire) == null) return each;
        }
        // More threads send than there are lanes: a bound of the server broken.
        @panic("staging: a thread sends with no lane left for it");
    }

    /// The calling thread sends no more in `role`: its lane is for whichever thread goes on with it.
    pub fn leave(self: *Staging, role: Role) void {
        const id: u64 = std.Thread.getCurrentId();
        for (self.lanes) |*each| if (each.role == role and each.thread.load(.acquire) == id) {
            assert(each.count == 0);
            each.thread.store(0, .release);
        };
    }

    /// `length` bytes on top of the calling thread's lane.
    pub fn take(self: *Staging, role: Role, length: usize) []u8 {
        const own = self.lane(role);
        assert(length > 0);
        // A lane overrun is a sender holding more than it was sized for.
        assert(own.used + length <= own.bytes.len);
        assert(own.count < own.entries.len);
        own.entries[own.count] = .{ .start = own.used, .freed = false };
        own.count += 1;
        own.used += length;
        own.peak = @max(own.peak, own.used);
        return own.bytes[own.used - length .. own.used];
    }

    /// Gives back bytes `take` gave the calling thread, freed once all above them are.
    pub fn give(self: *Staging, role: Role, bytes: []u8) void {
        const own = self.lane(role);
        assert(own.count > 0);
        const start = @intFromPtr(bytes.ptr) - @intFromPtr(own.bytes.ptr);
        assert(start < own.bytes.len);
        var at = own.count;
        while (at > 0) {
            at -= 1;
            if (own.entries[at].start != start) continue;
            assert(!own.entries[at].freed);
            own.entries[at].freed = true;
            break;
        } else unreachable;
        while (own.count > 0 and own.entries[own.count - 1].freed) {
            own.count -= 1;
            own.used = own.entries[own.count].start;
        }
    }
};

test "a lane gives back what is freed once all above it is, in any order" {
    var staging = try Staging.init(std.testing.allocator, .{ .lanes = &.{ .{ .bytes = 4096, .role = .tick }, .{ .bytes = 4096, .role = .background } }, .entries = 64 });
    defer staging.deinit(std.testing.allocator);
    var random = std.Random.DefaultPrng.init(17);
    // A model: the bytes held, each with its length, in the order taken.
    var held: [64][]u8 = undefined;
    var tags: [64]u8 = undefined;
    var count: usize = 0;
    var next_tag: u8 = 0;
    for (0..20_000) |_| {
        const own = staging.lane(.tick);
        if (count < held.len and (count == 0 or random.random().boolean())) {
            const room: usize = own.bytes.len - own.used;
            if (room == 0) continue;
            const length = random.random().intRangeAtMost(usize, 1, @min(room, 300));
            const bytes = staging.take(.tick, length);
            next_tag +%= 1;
            @memset(bytes, next_tag);
            held[count] = bytes;
            tags[count] = next_tag;
            count += 1;
        } else {
            const at = random.random().uintLessThan(usize, count);
            staging.give(.tick, held[at]);
            held[at] = held[count - 1];
            tags[at] = tags[count - 1];
            count -= 1;
        }
        // The lane is used up to the end of the last thing held, and no further.
        var end: usize = 0;
        for (held[0..count]) |bytes| end = @max(end, @intFromPtr(bytes.ptr) + bytes.len - @intFromPtr(own.bytes.ptr));
        try std.testing.expectEqual(end, own.used);
        // What is still held is as it was written, and overlaps nothing else held.
        for (held[0..count], tags[0..count]) |bytes, tag| for (bytes) |byte| try std.testing.expectEqual(tag, byte);
        for (held[0..count], 0..) |a, i| for (held[i + 1 .. count]) |b| {
            const a_start = @intFromPtr(a.ptr);
            const b_start = @intFromPtr(b.ptr);
            try std.testing.expect(a_start + a.len <= b_start or b_start + b.len <= a_start);
        };
    }
    while (count > 0) : (count -= 1) staging.give(.tick, held[count - 1]);
    try std.testing.expectEqual(@as(usize, 0), staging.lane(.tick).used);
}
