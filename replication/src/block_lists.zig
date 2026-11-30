//! A short list for each of many owners, in blocks they all draw from one table of the entity
//! memory. A list takes a block at its first value and one more as each fills, and gives them all
//! back when emptied, so owners cost what they hold, where a table each would cost a page each.

const std = @import("std");
const entities = @import("entities");
const Pool = entities.pool.Pool;
const Array = entities.pool.Array;
const assert = std.debug.assert;

pub fn BlockLists(comptime T: type) type {
    return struct {
        const Self = @This();
        /// Blocks are about this long: short for a list of a few, long for one of hundreds to be
        /// walked mostly in order.
        const block_bytes = 768;
        pub const block_values = (block_bytes - 2 * @sizeOf(u32)) / @sizeOf(T);
        const none = std.math.maxInt(u32);

        const Block = struct { values: [block_values]T, count: u32, next: u32 };
        comptime {
            assert(block_values >= 8);
            assert(@sizeOf(Block) <= block_bytes);
        }

        /// A list's first and last blocks, or none of either while it is empty.
        const List = struct { first: u32 = none, last: u32 = none, count: u32 = 0 };

        lists: []List,
        blocks: Array(Block),
        free: u32 = none,
        free_count: usize = 0,

        pub fn init(allocator: std.mem.Allocator, pool: *Pool, owners: usize) !Self {
            const lists = try allocator.alloc(List, owners);
            @memset(lists, .{});
            return .{ .lists = lists, .blocks = try .init(allocator, pool) };
        }

        pub fn append(self: *Self, owner: usize, value: T) !void {
            const list = &self.lists[owner];
            assert((list.first == none) == (list.count == 0) and (list.last == none) == (list.count == 0));
            if (list.last == none or self.blocks.at(list.last).count == block_values) {
                const taken = try self.take();
                if (list.last == none) list.first = taken else self.blocks.at(list.last).next = taken;
                list.last = taken;
            }
            const block = self.blocks.at(list.last);
            assert(block.count < block_values and block.next == none);
            block.values[block.count] = value;
            block.count += 1;
            list.count += 1;
        }

        fn take(self: *Self) !u32 {
            const index: u32 = if (self.free != none) index: {
                const index = self.free;
                self.free = self.blocks.at(index).next;
                assert(self.free_count > 0);
                self.free_count -= 1;
                break :index index;
            } else @intCast(try self.blocks.grow());
            const block = self.blocks.at(index);
            block.count = 0;
            block.next = none;
            return index;
        }

        /// Empties a list, its blocks free for any owner.
        pub fn reset(self: *Self, owner: usize) void {
            const list = &self.lists[owner];
            if (list.first == none) {
                assert(list.count == 0 and list.last == none);
                return;
            }
            const held = std.math.divCeil(usize, list.count, block_values) catch unreachable;
            self.blocks.at(list.last).next = self.free;
            self.free = list.first;
            self.free_count += held;
            assert(self.free_count <= self.blocks.len);
            list.* = .{};
        }

        pub fn count(self: *const Self, owner: usize) usize {
            return self.lists[owner].count;
        }

        /// A list's values in the order they were appended. Good until the list changes.
        pub fn iterate(self: *const Self, owner: usize) Iterator {
            return .{ .lists = self, .block = self.lists[owner].first, .left = self.lists[owner].count };
        }

        pub const Iterator = struct {
            lists: *const Self,
            block: u32,
            at: u32 = 0,
            left: u32,

            pub fn next(self: *Iterator) ?T {
                if (self.left == 0) {
                    assert(self.block == none);
                    return null;
                }
                const block = self.lists.blocks.at(self.block);
                assert(self.at < block.count);
                const value = block.values[self.at];
                self.at += 1;
                self.left -= 1;
                if (self.at == block.count) {
                    assert((block.next == none) == (self.left == 0));
                    self.block = block.next;
                    self.at = 0;
                }
                return value;
            }
        };
    };
}

test "lists hold what was appended in order, and give their blocks back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Value = struct { owner: u32, number: u32, tail: u32 };
    const Lists = BlockLists(Value);
    const owners = 1100;
    // Room for far fewer pages than owners.
    const held = try entities.Entities.allocate(allocator, std.testing.io, .{ .memory = 64 * entities.pool.page_bytes }, undefined);
    var lists = try Lists.init(allocator, &held.pool, owners);
    const model = try allocator.alloc(std.ArrayList(u32), owners);
    for (model) |*list| list.* = .empty;
    var random = std.Random.DefaultPrng.init(0x5ca1ab1e);
    const draw = random.random();
    for (0..6000) |step| {
        const owner = draw.uintLessThan(usize, owners);
        switch (draw.uintLessThan(u8, 8)) {
            0 => {
                lists.reset(owner);
                model[owner].clearRetainingCapacity();
            },
            else => for (0..draw.uintLessThan(usize, 6)) |_| {
                const number: u32 = @intCast(step);
                try lists.append(owner, .{ .owner = @intCast(owner), .number = number, .tail = 7 });
                try model[owner].append(allocator, number);
            },
        }
        if (step % 97 != 0) continue;
        var blocks: usize = 0;
        for (model, 0..) |*expected, index| {
            try std.testing.expectEqual(expected.items.len, lists.count(index));
            var each = lists.iterate(index);
            for (expected.items) |number| {
                const value = each.next() orelse return error.ListTooShort;
                try std.testing.expectEqual(Value{ .owner = @intCast(index), .number = number, .tail = 7 }, value);
            }
            try std.testing.expectEqual(null, each.next());
            blocks += std.math.divCeil(usize, expected.items.len, Lists.block_values) catch unreachable;
        }
        // Every block is in a list or free.
        try std.testing.expectEqual(lists.blocks.len, blocks + lists.free_count);
    }
    for (0..owners) |owner| lists.reset(owner);
    try std.testing.expectEqual(lists.blocks.len, lists.free_count);
    // Out of memory, what was held stays, and what is given back can be had again.
    var filled: usize = 0;
    while (true) : (filled += 1) lists.append(0, .{ .owner = 0, .number = 0, .tail = 0 }) catch |err| {
        try std.testing.expectEqual(error.EntityMemoryExhausted, err);
        break;
    };
    try std.testing.expectEqual(filled, lists.count(0));
    try std.testing.expectError(error.EntityMemoryExhausted, lists.append(1, .{ .owner = 1, .number = 0, .tail = 0 }));
    try std.testing.expectEqual(@as(usize, 0), lists.count(1));
    lists.reset(0);
    try lists.append(1, .{ .owner = 1, .number = 5, .tail = 0 });
    try std.testing.expectEqual(@as(usize, 1), lists.count(1));
}
