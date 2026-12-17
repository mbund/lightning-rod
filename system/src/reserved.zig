//! Room for values a bound gives, taken from the allocator and never written whole: only what is
//! below the high-water mark `high` holds values, and what rises past it is written as it is
//! reached. A bound sized for the worst case then costs address space alone until it is used, in
//! safe builds too, where `Allocator.alloc` would write every byte at start and again at free.

const std = @import("std");

const assert = std.debug.assert;

pub fn Reserved(comptime T: type) type {
    return ReservedAligned(T, .of(T));
}

/// Room whose first value lies at `alignment`, as values read a cache line at a time want.
pub fn ReservedAligned(comptime T: type, comptime alignment: std.mem.Alignment) type {
    comptime assert(alignment.compare(.gte, .of(T)));
    return struct {
        const Self = @This();
        const Slice = []align(alignment.toByteUnits()) T;

        /// All the room, valid below `high` alone.
        room: Slice,
        high: usize = 0,

        pub fn init(allocator: std.mem.Allocator, room: usize) error{OutOfMemory}!Self {
            if (room == 0) return .{ .room = &.{} };
            const bytes = std.math.mul(usize, room, @sizeOf(T)) catch return error.OutOfMemory;
            const raw = allocator.rawAlloc(bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
            const values: [*]align(alignment.toByteUnits()) T = @ptrCast(@alignCast(raw));
            return .{ .room = values[0..room] };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            if (self.room.len != 0) allocator.rawFree(std.mem.sliceAsBytes(self.room), alignment, @returnAddress());
            self.* = undefined;
        }

        /// Room for a queue or a stack, never written here: its owner keeps the count and writes each
        /// place before it reads it.
        pub fn places(allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!Slice {
            var room: Self = try .init(allocator, count);
            return room.first(count);
        }

        /// Gives back what `places` took, unwritten.
        pub fn release(allocator: std.mem.Allocator, values: Slice) void {
            var room: Self = .{ .room = values };
            room.deinit(allocator);
        }

        pub fn capacity(self: *const Self) usize {
            return self.room.len;
        }

        /// Values valid below `count`, those new among them `value`. Past the room is running out.
        pub fn fillTo(self: *Self, count: usize, value: T) error{Exhausted}!void {
            assert(self.high <= self.room.len);
            if (count > self.room.len) return error.Exhausted;
            if (count <= self.high) return;
            @memset(self.room[self.high..count], value);
            self.high = count;
        }

        /// The values below the high-water mark.
        pub fn valid(self: *const Self) []T {
            return self.room[0..self.high];
        }

        pub fn at(self: *const Self, index: usize) *T {
            assert(index < self.high);
            return &self.room[index];
        }

        /// The first `count` places, for an owner that keeps its own count and writes each place
        /// before it reads it, as a queue or a stack does.
        pub fn first(self: *const Self, count: usize) Slice {
            assert(count <= self.room.len);
            return self.room[0..count];
        }
    };
}

test "reserved room is written only as its high-water mark rises" {
    const allocator = std.testing.allocator;
    var room: Reserved(u32) = try .init(allocator, 1 << 20);
    defer room.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1 << 20), room.capacity());
    try std.testing.expectEqual(@as(usize, 0), room.valid().len);
    try room.fillTo(3, 7);
    try std.testing.expectEqualSlices(u32, &.{ 7, 7, 7 }, room.valid());
    room.at(1).* = 9;
    // A lower mark keeps what is there.
    try room.fillTo(2, 0);
    try room.fillTo(5, 1);
    try std.testing.expectEqualSlices(u32, &.{ 7, 9, 7, 1, 1 }, room.valid());
    // A queue's places, written before they are read, whatever the mark.
    const places = room.first(8);
    places[7] = 4;
    try std.testing.expectEqual(@as(u32, 4), places[7]);
    try std.testing.expectEqual(@as(usize, 5), room.high);
    // A stack's places, taken and given back unwritten.
    const stack = try Reserved(u64).places(allocator, 1 << 20);
    defer Reserved(u64).release(allocator, stack);
    stack[0] = 1;
    try std.testing.expectEqual(@as(usize, 1 << 20), stack.len);
    // Room for values read a cache line at a time begins on one.
    const lines = try ReservedAligned(u8, .@"64").places(allocator, 100);
    defer ReservedAligned(u8, .@"64").release(allocator, lines);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(lines.ptr) % 64);
}

test "past its room a reserved slice has run out, and the mark stays" {
    const allocator = std.testing.allocator;
    var room: Reserved(u64) = try .init(allocator, 4);
    defer room.deinit(allocator);
    try room.fillTo(4, 2);
    try std.testing.expectError(error.Exhausted, room.fillTo(5, 0));
    try std.testing.expectEqual(@as(usize, 4), room.high);
    try std.testing.expectEqualSlices(u64, &.{ 2, 2, 2, 2 }, room.valid());
    var none: Reserved(u64) = try .init(allocator, 0);
    defer none.deinit(allocator);
    try std.testing.expectError(error.Exhausted, none.fillTo(1, 0));
    try none.fillTo(0, 0);
}
