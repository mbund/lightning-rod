//! Memory in pages of one size, taken whole at startup, every byte written once so it is the
//! process's from the start. Every table draws whole pages from it and gives them back as it
//! shrinks, so no table has a room of its own and the pool cannot fragment: any free page fits any
//! table. Nothing asks the system for memory after. A pool belongs to one thread, which takes and
//! gives: pages another thread is done with come back to it through a list.

const std = @import("std");

const assert = std.debug.assert;

/// What every byte holds until a table writes it, so a read of memory never written stands out.
pub const poison: u8 = 0xaa;
/// Cache lines a page of a level-one cache spans, across which page tables are spread.
const table_colors = 4096 / std.atomic.cache_line;

pub fn Pages(comptime bytes_in_page: usize) type {
    comptime assert(std.math.isPowerOfTwo(bytes_in_page) and bytes_in_page >= 4096);
    return struct {
        pub const page_bytes = bytes_in_page;
        pub const Page = *align(page_bytes) [page_bytes]u8;

        pub const Pool = struct {
            memory: []align(page_bytes) u8,
            free: []u32,
            free_count: usize,
            /// Page tables handed out, each begun a cache line further than the last.
            tables: usize = 0,

            pub fn init(allocator: std.mem.Allocator, size: usize) !Pool {
                const count = size / page_bytes;
                if (count == 0 or count >= std.math.maxInt(u32)) return error.InvalidConfiguration;
                const memory = try allocator.alignedAlloc(u8, .fromByteUnits(page_bytes), count * page_bytes);
                errdefer allocator.free(memory);
                const self: Pool = .{
                    .memory = memory,
                    .free = try allocator.alloc(u32, count),
                    .free_count = count,
                };
                // Touched throughout: the memory is the process's from now on, and not the system's to
                // find later.
                @memset(self.memory, poison);
                // Taken from the back, the lowest first.
                for (self.free, 0..) |*page, at| page.* = @intCast(count - 1 - at);
                return self;
            }

            pub fn deinit(self: *Pool, allocator: std.mem.Allocator) void {
                allocator.free(self.memory);
                allocator.free(self.free);
                self.* = undefined;
            }

            pub fn pageCount(self: *const Pool) usize {
                return self.free.len;
            }

            pub fn freeCount(self: *const Pool) usize {
                return self.free_count;
            }

            pub fn take(self: *Pool) error{MemoryExhausted}!u32 {
                if (self.free_count == 0) return error.MemoryExhausted;
                self.free_count -= 1;
                return self.free[self.free_count];
            }

            pub fn give(self: *Pool, page: u32) void {
                assert(page < self.free.len and self.free_count < self.free.len);
                self.free[self.free_count] = page;
                self.free_count += 1;
            }

            pub fn bytes(self: *const Pool, page: u32) Page {
                return @alignCast(self.memory[@as(usize, page) * page_bytes ..][0..page_bytes]);
            }
        };

        /// A dense array of values in pool pages, growing a page at a time and giving pages back
        /// as it shrinks. Pointers into it hold while it does not shrink past them.
        pub fn Array(comptime T: type) type {
            return struct {
                const Self = @This();
                pub const Value = T;
                pub const per_page = page_bytes / @sizeOf(T);
                comptime {
                    assert(per_page > 0 and @alignOf(T) <= page_bytes);
                }

                pool: *Pool,
                pages: []u32,
                /// The table `pages` lies in, for whoever frees it.
                table: []u32,
                page_count: usize = 0,
                len: usize = 0,

                pub fn init(allocator: std.mem.Allocator, pool: *Pool) !Self {
                    // Every table would begin a page in, so the same entry of each would share one
                    // set of the cache, and the tables of arrays read together would put each
                    // other out: each begins a line further on than the last, across every set.
                    const line_words = std.atomic.cache_line / @sizeOf(u32);
                    const color = pool.tables % table_colors;
                    pool.tables += 1;
                    const table = try allocator.alloc(u32, pool.pageCount() + (table_colors - 1) * line_words);
                    return .{ .pool = pool, .pages = table[color * line_words ..][0..pool.pageCount()], .table = table };
                }

                /// Its pages back to the pool, and its table to the allocator.
                pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
                    self.clear();
                    allocator.free(self.table);
                    self.* = undefined;
                }

                /// The bytes its table takes beside the pages.
                pub fn tableBytes(self: *const Self) usize {
                    return self.table.len * @sizeOf(u32);
                }

                pub fn at(self: *const Self, index: usize) *T {
                    assert(index < self.len);
                    const page = self.pool.bytes(self.pages[index / per_page]);
                    const values: *[per_page]T = @ptrCast(page);
                    return &values[index % per_page];
                }

                /// Room for one more at the end, a page taken if need be: its index.
                pub fn grow(self: *Self) !usize {
                    if (self.len == self.page_count * per_page) {
                        if (self.page_count == self.pages.len) return error.MemoryExhausted;
                        self.pages[self.page_count] = try self.pool.take();
                        self.page_count += 1;
                    }
                    self.len += 1;
                    return self.len - 1;
                }

                pub fn append(self: *Self, value: T) !usize {
                    const index = try self.grow();
                    self.at(index).* = value;
                    return index;
                }

                /// The values from `start` to `end` as one slice, if they share a page.
                pub fn run(self: *const Self, start: usize, end: usize) ?[]T {
                    assert(start <= end and end <= self.len);
                    if (start == end) return &.{};
                    if (start / per_page != (end - 1) / per_page) return null;
                    return @as([*]T, @ptrCast(self.at(start)))[0 .. end - start];
                }

                /// At least `count` values, those added undefined.
                pub fn ensure(self: *Self, count: usize) !void {
                    if (count <= self.len) return;
                    try self.reserve(count - self.len);
                    self.len = count;
                }

                /// Room for `extra` more, pages taken if need be, its length unchanged.
                pub fn reserve(self: *Self, extra: usize) !void {
                    while (self.page_count * per_page < self.len + extra) {
                        if (self.page_count == self.pages.len) return error.MemoryExhausted;
                        self.pages[self.page_count] = try self.pool.take();
                        self.page_count += 1;
                    }
                }

                /// At least `count` values, those added set to `value`.
                pub fn ensureFilled(self: *Self, count: usize, value: T) !void {
                    while (self.len < count) self.at(try self.grow()).* = value;
                }

                /// `n` values from `first` in a row, as one copy where they share a page.
                pub fn loadRun(self: *const Self, comptime n: usize, first: usize) [n]T {
                    assert(first + n <= self.len);
                    if (first % per_page + n <= per_page) return @as(*const [n]T, @ptrCast(self.at(first))).*;
                    var values: [n]T = undefined;
                    for (&values, first..) |*value, index| value.* = self.at(index).*;
                    return values;
                }

                pub fn storeRun(self: *Self, comptime n: usize, first: usize, values: [n]T) void {
                    assert(first + n <= self.len);
                    if (first % per_page + n <= per_page) {
                        @as(*[n]T, @ptrCast(self.at(first))).* = values;
                        return;
                    }
                    for (values, first..) |value, index| self.at(index).* = value;
                }

                /// The last value goes, and its page with it once empty.
                pub fn pop(self: *Self) void {
                    assert(self.len > 0);
                    self.len -= 1;
                    if (self.len == (self.page_count - 1) * per_page) {
                        self.page_count -= 1;
                        self.pool.give(self.pages[self.page_count]);
                    }
                }

                pub fn clear(self: *Self) void {
                    while (self.len > 0) self.pop();
                }

                /// Empty again, its pages kept for what comes next, as for a list filled every tick.
                pub fn reset(self: *Self) void {
                    self.len = 0;
                }

                /// Its first `count` kept, its pages too.
                pub fn shrink(self: *Self, count: usize) void {
                    assert(count <= self.len);
                    self.len = count;
                }

                /// The bytes its pages hold, for measuring.
                pub fn memoryBytes(self: *const Self) usize {
                    return self.page_count * page_bytes;
                }
            };
        }

        /// A set of small indices in pool pages, in the order they joined with the last moved into
        /// a hole, as `IndexSet` keeps them, growing with the largest index and the most members.
        pub const IndexSet = struct {
            const absent = std.math.maxInt(u32);

            indices: Array(u32),
            positions: Array(u32),
            count: usize = 0,

            pub fn init(allocator: std.mem.Allocator, pool: *Pool) !@This() {
                return .{ .indices = try .init(allocator, pool), .positions = try .init(allocator, pool) };
            }

            pub fn insert(self: *@This(), index: u32) !void {
                try self.positions.ensureFilled(@as(usize, index) + 1, absent);
                if (self.positions.at(index).* != absent) return;
                try self.indices.ensure(self.count + 1);
                self.positions.at(index).* = @intCast(self.count);
                self.indices.at(self.count).* = index;
                self.count += 1;
            }

            pub fn remove(self: *@This(), index: u32) void {
                if (index >= self.positions.len) return;
                const position = self.positions.at(index).*;
                if (position == absent) return;
                self.count -= 1;
                const moved = self.indices.at(self.count).*;
                self.indices.at(position).* = moved;
                self.positions.at(moved).* = position;
                self.positions.at(index).* = absent;
            }

            pub fn contains(self: *const @This(), index: u32) bool {
                return index < self.positions.len and self.positions.at(index).* != absent;
            }

            /// The member at a position, below `count`.
            pub fn at(self: *const @This(), position: usize) u32 {
                assert(position < self.count);
                return self.indices.at(position).*;
            }
        };
    };
}

const testing = std.testing;

test "arrays take and give pages as they grow and shrink, of any page size" {
    inline for (.{ 4096, 8 * 1024, 64 * 1024 }) |size| {
        const P = Pages(size);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var pool = try P.Pool.init(arena.allocator(), 4 * size);
        var values = try P.Array(u64).init(arena.allocator(), &pool);
        const per_page = P.Array(u64).per_page;
        for (0..per_page * 3) |at| _ = try values.append(at);
        try testing.expectEqual(@as(usize, 1), pool.freeCount());
        try testing.expectEqual(@as(u64, per_page + 5), values.at(per_page + 5).*);
        for (0..per_page + 1) |_| values.pop();
        try testing.expectEqual(@as(usize, 2), pool.freeCount());
        _ = try values.append(1);
        for (0..per_page * 2) |_| _ = try values.append(2);
        try testing.expectError(error.MemoryExhausted, values.append(3));
    }
}

test "an index set keeps join order, the last filling a hole" {
    const P = Pages(64 * 1024);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var pool = try P.Pool.init(arena.allocator(), 4 * P.page_bytes);
    var set = try P.IndexSet.init(arena.allocator(), &pool);
    for ([_]u32{ 5, 2, 9, 2 }) |index| try set.insert(index);
    set.remove(5);
    try testing.expectEqual(@as(usize, 2), set.count);
    try testing.expectEqual(@as(u32, 9), set.at(0));
    try testing.expectEqual(@as(u32, 2), set.at(1));
    try testing.expect(!set.contains(5) and set.contains(9));
}
