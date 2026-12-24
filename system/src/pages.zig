//! Memory in pages of one size, reserved whole at startup and written with poison when a page is
//! first taken. Every table draws whole pages from it and gives them back as it
//! shrinks, so no table has a room of its own and the pool cannot fragment: any free page fits any
//! table. Nothing asks the system for memory after. A pool belongs to one thread, which takes and
//! gives: pages another thread is done with come back to it through a list.

const std = @import("std");

const assert = std.debug.assert;
const Reserved = @import("reserved.zig").Reserved;
const machine = @import("machine.zig");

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
            /// Pages given back, a stack valid below `freed_count` and taken before any never
            /// used, and of a sharer the pages it holds, below `held`, all given back as it leaves.
            /// Its room is reserved, not written.
            freed: []u32,
            freed_count: usize = 0,
            /// Where each page taken by a sharer is in that sharer's `freed`, reserved too.
            places: []u32 = &.{},
            /// Pages below it were taken at some time and poisoned then. Those from it on never were,
            /// and are never read.
            next_unused: usize = 0,
            /// Page tables handed out, each begun a cache line further than the last.
            tables: usize = 0,
            /// Who takes from it, named where a take fails.
            name: []const u8 = "pages",
            /// Of one sharing another's pages: that pool, where it takes and gives them, what it
            /// holds there, what it is guaranteed, and what it keeps free for what it asked for
            /// and has not come. No sharer takes the last free pages another is guaranteed and does
            /// not hold yet, or keeps, so one that cannot wait for memory always has what it was
            /// promised whatever those that can wait took, and one that waits has room for what
            /// it waits on.
            source: ?*Pool = null,
            held: usize = 0,
            guaranteed: usize = 0,
            kept: usize = 0,
            /// A take failed: told once, until one succeeds again.
            exhausted: bool = false,
            /// Of a pool others share: the last to join, each joined before it after it in `next`,
            /// the pages they keep from each other, and the one thread they take and give on,
            /// checked in safe builds. However many there are, none is counted.
            sharers: ?*Pool = null,
            next: ?*Pool = null,
            protected: usize = 0,
            thread: usize = 0,
            /// Of the pages of the process, how it reads what the machine has left, null for a pool
            /// of a size given, which never looks. No page from `limit` on is taken new while the
            /// machine has no more, and the page taken new at `look_at` looks again.
            io: ?std.Io = null,
            limit: usize = std.math.maxInt(usize),
            look_at: usize = std.math.maxInt(usize),

            threadlocal var thread_marker: u8 = 0;

            pub fn init(allocator: std.mem.Allocator, size: usize) !Pool {
                const count = size / page_bytes;
                if (count == 0 or count >= std.math.maxInt(u32)) return error.InvalidConfiguration;
                // Raw, as the poison at a page's first take is the only write: safe builds would
                // write every byte at start, and again on free.
                const memory: []align(page_bytes) u8 = @alignCast((allocator.rawAlloc(count * page_bytes, .fromByteUnits(page_bytes), @returnAddress()) orelse return error.OutOfMemory)[0 .. count * page_bytes]);
                errdefer allocator.rawFree(memory, .fromByteUnits(page_bytes), @returnAddress());
                const freed = try Reserved(u32).places(allocator, count);
                errdefer Reserved(u32).release(allocator, freed);
                return .{ .memory = memory, .freed = freed, .places = try Reserved(u32).places(allocator, count) };
            }

            /// The pages of one owner: `fixed` bytes of its own when given, as tests and embedders
            /// size it so runs are alike on any machine. Else a share of the pages of the process
            /// with `guaranteed` bytes kept for it, refused and told if they cannot keep every
            /// promise made, or with none to share that many of its own, or `alone` if it needs more
            /// by itself.
            pub fn begin(self: *Pool, allocator: std.mem.Allocator, owner: struct { name: []const u8, fixed: ?usize, shared: ?*Pool, guaranteed: usize, alone: ?usize = null }) !void {
                const source = (if (owner.fixed == null) owner.shared else null) orelse {
                    self.* = try .init(allocator, owner.fixed orelse owner.alone orelse owner.guaranteed);
                    self.name = owner.name;
                    return;
                };
                assert(source.source == null);
                const pages = std.math.divCeil(usize, owner.guaranteed, page_bytes) catch unreachable;
                // Refused only if what is promised and not held yet does not fit what is there.
                const room = source.freed_count + if (source.io != null) source.look() else source.newPages();
                if (source.protected + pages > room) {
                    std.log.warn("event=page_budget_short asked={s} left_bytes={d} guaranteed_bytes={d}", .{ owner.name, room * page_bytes, (source.protected + pages) * page_bytes });
                    return error.PageBudgetShort;
                }
                self.* = .{ .memory = source.memory, .freed = try Reserved(u32).places(allocator, source.pageCount()), .name = owner.name, .source = source, .guaranteed = pages, .next = source.sharers };
                source.sharers = self;
                source.protected += pages;
            }

            /// A sharer whose owner goes, as a world that closes: every page it holds goes back,
            /// and what it was promised is anyone's to be promised. It is not used after.
            pub fn leave(self: *Pool) void {
                const source = self.source orelse return;
                source.onItsThread();
                for (self.freed[0..self.held]) |page| {
                    source.freed[source.freed_count] = page;
                    source.freed_count += 1;
                }
                self.protect(0, 0);
                source.protected -= self.guaranteed;
                var link = &source.sharers;
                while (link.* != self) link = &link.*.?.next;
                link.* = self.next;
                self.source = null;
            }

            pub fn deinit(self: *Pool, allocator: std.mem.Allocator) void {
                // Only a pool that is no sharer has places of its own.
                if (self.places.len > 0) {
                    allocator.rawFree(self.memory, .fromByteUnits(page_bytes), @returnAddress());
                    Reserved(u32).release(allocator, self.places);
                } else self.leave();
                Reserved(u32).release(allocator, self.freed);
                self.* = undefined;
            }

            pub fn pageCount(self: *const Pool) usize {
                return (self.source orelse self).freed.len;
            }

            /// Pages never taken that it may take new: of the pages of the process, those the
            /// machine had left as it last looked.
            fn newPages(self: *const Pool) usize {
                return @min(self.limit, self.freed.len) -| self.next_unused;
            }

            /// Of the pages of the process, looks at what the machine has left once it took half of
            /// what it last had new, or once none was left then, as the machine may have more now.
            /// Whoever waits for room asks for it before looking at `freeCount`.
            pub fn refresh(self: *Pool) void {
                const source = self.source orelse self;
                if (source.io != null and source.freed_count == 0 and (source.next_unused >= source.look_at or source.newPages() == 0)) _ = source.look();
            }

            /// The pages of the process read what the machine has left from here on.
            pub fn follow(self: *Pool, io: std.Io) void {
                self.io = io;
                _ = self.look();
            }

            /// Reads the pages the machine has left, and answers them. It looks again once it took
            /// half of them new, so it takes more than there is only if the rest of the machine took
            /// more than it did in the time, and looks more often as they run short. Pages promised
            /// to sharers and not held yet stay theirs, whatever the machine has.
            fn look(self: *Pool) usize {
                const left = machine.memoryLeft(self.io.?) orelse return self.newPages();
                const pages: usize = @intCast(@min(left.bytes / page_bytes, self.freed.len - self.next_unused));
                self.limit = self.next_unused + @max(pages, self.protected -| self.freed_count);
                self.look_at = self.next_unused + @max(1, pages / 2);
                return pages;
            }

            /// Pages it may take: of a sharer, the free pages no other sharer is guaranteed or keeps.
            pub fn freeCount(self: *const Pool) usize {
                const source = self.source orelse return self.freed_count + self.newPages();
                // What it was guaranteed and does not hold yet comes before what others keep.
                const free = source.freeCount();
                return @max(free -| (source.protected - self.protection()), @min(free, self.guaranteed -| self.held));
            }

            /// The last given back, else the lowest never used.
            pub fn take(self: *Pool) error{MemoryExhausted}!u32 {
                const source = self.source orelse self;
                if (self.source != null) source.onItsThread();
                source.refresh();
                if (self.source != null and self.freeCount() == 0) return self.tell();
                assert(source.freed_count <= source.next_unused and source.next_unused <= source.freed.len);
                const page: u32 = page: {
                    if (source.freed_count > 0) {
                        source.freed_count -= 1;
                        break :page source.freed[source.freed_count];
                    }
                    if (source.newPages() == 0) return self.tell();
                    const page: u32 = @intCast(source.next_unused);
                    source.next_unused += 1;
                    // Never taken before: it holds poison from here on until a table writes it.
                    @memset(source.bytes(page), poison);
                    break :page page;
                };
                if (self.source != null) {
                    self.freed[self.held] = page;
                    source.places[page] = @intCast(self.held);
                }
                self.protect(self.held + 1, self.kept);
                self.exhausted = false;
                return page;
            }

            pub fn give(self: *Pool, page: u32) void {
                const source = self.source orelse self;
                if (self.source != null) source.onItsThread();
                assert(page < source.next_unused and source.freed_count < source.next_unused);
                source.freed[source.freed_count] = page;
                source.freed_count += 1;
                if (self.source != null) {
                    const at = source.places[page];
                    assert(self.freed[at] == page);
                    const last = self.freed[self.held - 1];
                    self.freed[at] = last;
                    source.places[last] = at;
                }
                self.protect(self.held - 1, self.kept);
            }

            /// A page taken at some time: one never taken was never written.
            pub fn bytes(self: *const Pool, page: u32) Page {
                assert(page < (self.source orelse self).next_unused);
                return @alignCast(self.memory[@as(usize, page) * page_bytes ..][0..page_bytes]);
            }

            /// Keeps this many pages free for what it asked for and has not come, at most what it is
            /// guaranteed: no other sharer takes them.
            pub fn keep(self: *Pool, pages: usize) void {
                assert(self.source == null or pages <= self.guaranteed);
                self.protect(self.held, pages);
            }

            fn protection(self: *const Pool) usize {
                return @max(self.guaranteed -| self.held, self.kept);
            }

            fn protect(self: *Pool, held: usize, kept: usize) void {
                const source = self.source orelse self;
                source.protected -= self.protection();
                self.held = held;
                self.kept = kept;
                source.protected += self.protection();
            }

            /// A take failed: told once as it begins to, naming who asked and who holds the most.
            fn tell(self: *Pool) error{MemoryExhausted} {
                if (self.exhausted) return error.MemoryExhausted;
                self.exhausted = true;
                const source = self.source orelse self;
                var most = self;
                var sharer = source.sharers;
                while (sharer) |each| : (sharer = each.next) {
                    if (each.held > most.held) most = each;
                }
                std.log.warn("event=pages_exhausted asked={s} asked_bytes={d} held_bytes={d} guaranteed_bytes={d} held_most={s} held_most_bytes={d} budget_bytes={d}", .{ self.name, page_bytes, self.held * page_bytes, self.guaranteed * page_bytes, most.name, most.held * page_bytes, self.memory.len });
                return error.MemoryExhausted;
            }

            fn onItsThread(self: *Pool) void {
                if (!std.debug.runtime_safety) return;
                const thread = @intFromPtr(&thread_marker);
                if (self.thread == 0) self.thread = thread;
                assert(self.thread == thread);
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
                    const table = try Reserved(u32).places(allocator, pool.pageCount() + (table_colors - 1) * line_words);
                    return .{ .pool = pool, .pages = table[color * line_words ..][0..pool.pageCount()], .table = table };
                }

                /// Its pages back to the pool, and its table to the allocator.
                pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
                    self.clear();
                    Reserved(u32).release(allocator, self.table);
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

test "a pool hands out its lowest pages first, those given back before them, and then runs out" {
    const Small = Pages(4096);
    var pool: Small.Pool = try .init(std.testing.allocator, 4 * Small.page_bytes);
    defer pool.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), pool.freeCount());
    try std.testing.expectEqual(@as(u32, 0), try pool.take());
    try std.testing.expectEqual(@as(u32, 1), try pool.take());
    try std.testing.expectEqual(@as(u32, 2), try pool.take());
    pool.give(0);
    pool.give(2);
    try std.testing.expectEqual(@as(usize, 3), pool.freeCount());
    try std.testing.expectEqual(@as(u32, 2), try pool.take());
    try std.testing.expectEqual(@as(u32, 0), try pool.take());
    try std.testing.expectEqual(@as(u32, 3), try pool.take());
    try std.testing.expectEqual(@as(usize, 0), pool.freeCount());
    try std.testing.expectError(error.MemoryExhausted, pool.take());
    pool.give(1);
    try std.testing.expectEqual(@as(u32, 1), try pool.take());
    try std.testing.expectError(error.MemoryExhausted, pool.take());
    try std.testing.expectEqual(poison, pool.bytes(3)[100]);
}

test "sharers of one pool each keep what they are guaranteed whatever the others take, and no more is promised than it holds" {
    const Small = Pages(4096);
    var shared: Small.Pool = try .init(std.testing.allocator, 16 * Small.page_bytes);
    defer shared.deinit(std.testing.allocator);
    var waits: Small.Pool = undefined;
    var cannot: Small.Pool = undefined;
    try waits.begin(std.testing.allocator, .{ .name = "waits", .fixed = null, .shared = &shared, .guaranteed = 4 * Small.page_bytes });
    try cannot.begin(std.testing.allocator, .{ .name = "cannot", .fixed = null, .shared = &shared, .guaranteed = 4 * Small.page_bytes });
    defer waits.deinit(std.testing.allocator);
    defer cannot.deinit(std.testing.allocator);
    // One that takes all it can leaves what the other was promised.
    try std.testing.expectEqual(@as(usize, 12), waits.freeCount());
    var taken: usize = 0;
    while (waits.take()) |_| taken += 1 else |_| {}
    try std.testing.expectEqual(@as(usize, 12), taken);
    try std.testing.expect(waits.exhausted and !cannot.exhausted);
    try std.testing.expectEqual(@as(usize, 4), cannot.freeCount());
    for (0..4) |_| _ = try cannot.take();
    try std.testing.expectError(error.MemoryExhausted, cannot.take());
    // Past its promise, a page given back is anyone's.
    waits.give(0);
    _ = try cannot.take();
    try std.testing.expectEqual(@as(usize, 11), waits.held);
    // What one keeps for what it waits on no other takes.
    cannot.keep(1);
    waits.give(1);
    try std.testing.expectError(error.MemoryExhausted, waits.take());
    _ = try cannot.take();
    // A third promised more than is left unpromised is refused.
    var third: Small.Pool = undefined;
    try std.testing.expectError(error.PageBudgetShort, third.begin(std.testing.allocator, .{ .name = "third", .fixed = null, .shared = &shared, .guaranteed = 9 * Small.page_bytes }));
    // A size given is a pool of its own.
    try third.begin(std.testing.allocator, .{ .name = "third", .fixed = 2 * Small.page_bytes, .shared = &shared, .guaranteed = 9 * Small.page_bytes });
    defer third.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), third.freeCount());
    // One that goes, as its world closes, gives back all it holds and what it was promised.
    const free = shared.freeCount();
    const held = waits.held;
    waits.leave();
    try std.testing.expectEqual(free + held, shared.freeCount());
    var fourth: Small.Pool = undefined;
    try fourth.begin(std.testing.allocator, .{ .name = "fourth", .fixed = null, .shared = &shared, .guaranteed = 9 * Small.page_bytes });
    defer fourth.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 9), fourth.freeCount());
}
