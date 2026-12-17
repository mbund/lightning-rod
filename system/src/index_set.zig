const std = @import("std");
const Reserved = @import("reserved.zig").Reserved;
const assert = std.debug.assert;

/// Small indices below a capacity, in the order they joined with the last moved into a hole.
/// Its room is reserved, not written: positions are known up to the largest index seen, members
/// below the count, so a set sized for the worst case costs nothing until it is used.
pub const IndexSet = struct {
    const absent = std.math.maxInt(usize);

    pub const Signal = struct {
        set: *IndexSet,
        index: usize,

        pub fn notify(self: Signal) void {
            self.set.insert(self.index);
        }
    };

    /// The members, valid below `count`.
    indices: []usize,
    /// Each index's place among the members, known below its high-water mark.
    positions: Reserved(usize),
    count: usize = 0,

    /// No room, for a set made later.
    pub const empty: IndexSet = .{ .indices = &.{}, .positions = .{ .room = &.{} } };

    pub fn init(allocator: std.mem.Allocator, room: usize) !IndexSet {
        assert(room > 0 and room < absent);
        var indices: Reserved(usize) = try .init(allocator, room);
        errdefer indices.deinit(allocator);
        return .{ .indices = indices.first(room), .positions = try .init(allocator, room) };
    }

    pub fn deinit(self: *IndexSet, allocator: std.mem.Allocator) void {
        self.positions.deinit(allocator);
        var indices: Reserved(usize) = .{ .room = self.indices };
        indices.deinit(allocator);
        self.* = undefined;
    }

    pub fn capacity(self: *const IndexSet) usize {
        return self.positions.capacity();
    }

    pub fn insert(self: *IndexSet, index: usize) void {
        assert(index < self.capacity());
        self.positions.fillTo(index + 1, absent) catch unreachable;
        const position = self.positions.at(index);
        if (position.* != absent) {
            assert(self.indices[position.*] == index);
            return;
        }
        assert(self.count < self.indices.len);
        position.* = self.count;
        self.indices[self.count] = index;
        self.count += 1;
    }

    pub fn remove(self: *IndexSet, index: usize) void {
        assert(index < self.capacity());
        if (index >= self.positions.high) return;
        const at = self.positions.at(index).*;
        if (at == absent) return;
        assert(at < self.count and self.indices[at] == index);
        self.count -= 1;
        const moved = self.indices[self.count];
        self.indices[at] = moved;
        self.positions.at(moved).* = at;
        self.positions.at(index).* = absent;
    }

    pub fn contains(self: *const IndexSet, index: usize) bool {
        assert(index < self.capacity());
        return index < self.positions.high and self.positions.at(index).* != absent;
    }

    /// A member's place among the members, as `values` has them.
    pub fn placeOf(self: *const IndexSet, index: usize) usize {
        assert(self.contains(index));
        return self.positions.at(index).*;
    }

    /// The slice expires at the next mutation.
    pub fn values(self: *const IndexSet) []const usize {
        return self.indices[0..self.count];
    }

    pub fn clear(self: *IndexSet) void {
        for (self.values()) |index| {
            assert(self.positions.at(index).* != absent);
            self.positions.at(index).* = absent;
        }
        self.count = 0;
    }
};

test "an index set is written only up to the largest index it has seen" {
    const allocator = std.testing.allocator;
    var set: IndexSet = try .init(allocator, 1 << 20);
    defer set.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), set.positions.high);
    try std.testing.expect(!set.contains(1000));
    set.insert(3);
    set.insert(1);
    try std.testing.expectEqual(@as(usize, 4), set.positions.high);
    set.remove(500);
    try std.testing.expectEqual(@as(usize, 4), set.positions.high);
    set.insert(9);
    try std.testing.expectEqual(@as(usize, 10), set.positions.high);
    try std.testing.expectEqualSlices(usize, &.{ 3, 1, 9 }, set.values());
    set.remove(3);
    try std.testing.expectEqualSlices(usize, &.{ 9, 1 }, set.values());
    try std.testing.expectEqual(@as(usize, 0), set.placeOf(9));
    try std.testing.expectEqual(@as(usize, 1), set.placeOf(1));
    try std.testing.expect(set.contains(9) and set.contains(1) and !set.contains(3) and !set.contains(5));
    set.clear();
    try std.testing.expectEqual(@as(usize, 0), set.count);
    for (0..10) |index| try std.testing.expect(!set.contains(index));
    // Every index up to the last of its room.
    set.insert(set.capacity() - 1);
    try std.testing.expectEqual(set.capacity(), set.positions.high);
    try std.testing.expect(set.contains(set.capacity() - 1));
}
