//! A list that is only appended to, read by whoever keeps a place in it. Readers come at their own
//! time and take what came since. Its pages go once nobody will read them again, which its owner
//! says. Places only rise, so one is never mistaken for another.

const std = @import("std");
const pages = @import("pages.zig");
const Reserved = @import("reserved.zig").Reserved;

const assert = std.debug.assert;

/// A place in a list: whoever holds it has read all before it.
pub const Cursor = struct { at: u64 = 0 };

pub fn CursorList(comptime P: type, comptime T: type) type {
    return struct {
        const Self = @This();
        pub const per_page = P.page_bytes / @sizeOf(T);

        pool: *P.Pool,
        /// The pages held, a ring by the number of the page of values each holds.
        held: []u32,
        /// The first value still held, and where the next one goes.
        first: u64 = 0,
        end: u64 = 0,

        pub fn init(allocator: std.mem.Allocator, pool: *P.Pool) !Self {
            comptime assert(per_page > 0);
            return .{ .pool = pool, .held = try Reserved(u32).places(allocator, pool.pageCount()) };
        }

        fn pageAt(self: *const Self, place: u64) *[per_page]T {
            return @ptrCast(self.pool.bytes(self.held[@intCast((place / per_page) % self.held.len)]));
        }

        /// Room for one more at the end. What it points at is the caller's to write at once.
        pub fn add(self: *Self) !*T {
            if (self.end % per_page == 0) {
                const taken = self.end / per_page - self.first / per_page;
                if (taken == self.held.len) return error.MemoryExhausted;
                self.held[@intCast((self.end / per_page) % self.held.len)] = try self.pool.take();
            }
            self.end += 1;
            return &self.pageAt(self.end - 1)[@intCast((self.end - 1) % per_page)];
        }

        pub fn append(self: *Self, values: []const T) !void {
            for (values) |given| (try self.add()).* = given;
        }

        /// A value still held.
        pub fn at(self: *const Self, place: u64) *T {
            assert(place >= self.first and place < self.end);
            return &self.pageAt(place)[@intCast(place % per_page)];
        }

        /// The values since a place, as many as lie together, and the place moved past them. Empty
        /// once it reached the end.
        pub fn next(self: *const Self, cursor: *Cursor) []T {
            assert(cursor.at >= self.first and cursor.at <= self.end);
            if (cursor.at == self.end) return &.{};
            const start: usize = @intCast(cursor.at % per_page);
            const count: usize = @intCast(@min(per_page - start, self.end - cursor.at));
            const values = self.pageAt(cursor.at)[start..][0..count];
            cursor.at += count;
            return values;
        }

        /// A place at the end, for a reader that begins now.
        pub fn now(self: *const Self) Cursor {
            return .{ .at = self.end };
        }

        /// Nobody reads what is before a place again: the pages wholly before it go.
        pub fn drop(self: *Self, before: u64) void {
            assert(before >= self.first and before <= self.end);
            while (self.first / per_page < before / per_page) {
                self.pool.give(self.held[@intCast((self.first / per_page) % self.held.len)]);
                self.first = (self.first / per_page + 1) * per_page;
            }
            self.first = @max(self.first, before);
        }

        pub fn pagesHeld(self: *const Self) usize {
            if (self.end == 0) return 0;
            const last = (self.end + per_page - 1) / per_page;
            const begin = self.first / per_page;
            return @intCast(if (self.first == self.end and self.end % per_page == 0) 0 else last - begin);
        }
    };
}

const testing = std.testing;

test "readers take what came since, and pages go once all have read them" {
    const P = pages.Pages(4096);
    const List = CursorList(P, u64);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var pool = try P.Pool.init(arena.allocator(), 5 * P.page_bytes);
    var list = try List.init(arena.allocator(), &pool);
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var readers: [3]struct { cursor: Cursor = .{}, next: u64 = 0 } = @splat(.{});
    var written: u64 = 0;
    for (0..20_000) |_| {
        switch (random.uintLessThan(u8, 8)) {
            0...4 => for (0..random.uintLessThan(usize, 40)) |_| {
                const slot = list.add() catch |err| {
                    try testing.expectEqual(error.MemoryExhausted, err);
                    try testing.expectEqual(@as(usize, 0), pool.freeCount());
                    break;
                };
                slot.* = written;
                written += 1;
            },
            5, 6 => {
                const reader = &readers[random.uintLessThan(usize, readers.len)];
                while (true) {
                    const values = list.next(&reader.cursor);
                    if (values.len == 0) break;
                    for (values) |found| {
                        try testing.expectEqual(reader.next, found);
                        reader.next += 1;
                    }
                }
                try testing.expectEqual(written, reader.next);
            },
            else => {
                var least = list.end;
                for (readers) |reader| least = @min(least, reader.cursor.at);
                list.drop(least);
                if (least < list.end) try testing.expectEqual(least, list.at(least).*);
            },
        }
        try testing.expectEqual(pool.pageCount() - pool.freeCount(), list.pagesHeld());
    }
    list.drop(list.end);
    try testing.expect(list.pagesHeld() <= 1);
    const late = list.now();
    (try list.add()).* = written;
    var begins = late;
    try testing.expectEqualSlices(u64, &.{written}, list.next(&begins));
}
