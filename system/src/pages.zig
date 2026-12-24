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

        /// A page of the pool, and whether nothing was ever written to it: whoever writes it first
        /// poisons it.
        const Blank = packed struct(u32) { page: u31, unused: bool };

        pub const Pool = struct {
            memory: []align(page_bytes) u8,
            /// Pages given back, a stack valid below `freed_count` and taken before any never
            /// used, and of a sharer the pages it holds, below `held`, all given back as it leaves.
            /// Its room is reserved, not written.
            freed: []Blank,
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
            /// Pages it holds for work that can wait, which whoever cannot takes back.
            spare: ?*Stock = null,

            threadlocal var thread_marker: u8 = 0;

            pub fn init(allocator: std.mem.Allocator, size: usize) !Pool {
                const count = size / page_bytes;
                if (count == 0 or count > std.math.maxInt(u31)) return error.InvalidConfiguration;
                // Raw, as the poison at a page's first take is the only write: safe builds would
                // write every byte at start, and again on free.
                const memory: []align(page_bytes) u8 = @alignCast((allocator.rawAlloc(count * page_bytes, .fromByteUnits(page_bytes), @returnAddress()) orelse return error.OutOfMemory)[0 .. count * page_bytes]);
                errdefer allocator.rawFree(memory, .fromByteUnits(page_bytes), @returnAddress());
                const freed = try Reserved(Blank).places(allocator, count);
                errdefer Reserved(Blank).release(allocator, freed);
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
                self.* = .{ .memory = source.memory, .freed = try Reserved(Blank).places(allocator, source.pageCount()), .name = owner.name, .source = source, .guaranteed = pages, .next = source.sharers };
                source.sharers = self;
                source.protected += pages;
            }

            /// A sharer whose owner goes, as a world that closes: every page it holds goes back,
            /// and what it was promised is anyone's to be promised. It is not used after.
            pub fn leave(self: *Pool) void {
                const source = self.source orelse return;
                source.onItsThread();
                for (self.freed[0..self.held]) |blank| {
                    source.freed[source.freed_count] = blank;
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
                Reserved(Blank).release(allocator, self.freed);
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
                if (self.freeCount() == 0) self.reclaim();
                const blank = try self.takeBlank();
                if (blank.unused) @memset(self.bytes(blank.page), poison);
                return blank.page;
            }

            /// Takes a page back from what holds some for work that can wait, its own or another's.
            fn reclaim(self: *Pool) void {
                if (self.source == null) {
                    if (self.spare) |stock| _ = stock.lose(self);
                    return;
                }
                var sharer = self.source.?.sharers;
                while (sharer) |each| : (sharer = each.next) if (each.spare) |stock| if (stock.lose(each)) return;
            }

            /// A page for another thread to write, which poisons one never taken before, so the
            /// thread that takes it pays nothing for its bytes.
            fn takeBlank(self: *Pool) error{MemoryExhausted}!Blank {
                const source = self.source orelse self;
                if (self.source != null) source.onItsThread();
                source.refresh();
                if (self.source != null and self.freeCount() == 0) return self.tell();
                assert(source.freed_count <= source.next_unused and source.next_unused <= source.freed.len);
                const blank: Blank = blank: {
                    if (source.freed_count > 0) {
                        source.freed_count -= 1;
                        break :blank source.freed[source.freed_count];
                    }
                    if (source.newPages() == 0) return self.tell();
                    source.next_unused += 1;
                    break :blank .{ .page = @intCast(source.next_unused - 1), .unused = true };
                };
                if (self.source != null) {
                    self.freed[self.held] = .{ .page = blank.page, .unused = false };
                    source.places[blank.page] = @intCast(self.held);
                }
                self.protect(self.held + 1, self.kept);
                self.exhausted = false;
                return blank;
            }

            pub fn give(self: *Pool, page: u32) void {
                self.giveBlank(.{ .page = @intCast(page), .unused = false });
            }

            fn giveBlank(self: *Pool, blank: Blank) void {
                const page = blank.page;
                const source = self.source orelse self;
                if (self.source != null) source.onItsThread();
                assert(page < source.next_unused and source.freed_count < source.next_unused);
                source.freed[source.freed_count] = blank;
                source.freed_count += 1;
                if (self.source != null) {
                    const at = source.places[page];
                    assert(self.freed[at].page == page);
                    const last = self.freed[self.held - 1];
                    self.freed[at] = last;
                    source.places[last.page] = at;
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

            /// Pages that several share are taken and given by one thread.
            pub fn onItsThread(self: *Pool) void {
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

                /// Takes the values another thread wrote into pages of the pool, dense from the first,
                /// and their pages with them. The last of them fill the page this ends in, so less than
                /// a page is copied however many come, and a page left empty goes back.
                pub fn adopt(self: *Self, filled: *Filled(T)) Adopted {
                    const open = self.page_count * per_page - self.len;
                    assert(open < per_page);
                    const moved = @min(open, filled.len);
                    const kept = filled.len - moved;
                    const adopted: Adopted = .{ .first = self.len + moved, .kept = kept, .rest = self.len };
                    self.len += moved;
                    for (0..moved) |index| self.at(adopted.rest + index).* = filled.at(self.pool.memory, kept + index).*;
                    const whole = std.math.divCeil(usize, kept, per_page) catch unreachable;
                    @memcpy(self.pages[self.page_count..][0..whole], filled.pages[0..whole]);
                    self.page_count += whole;
                    self.len += kept;
                    for (filled.pages[whole..filled.page_count]) |page| self.pool.give(page);
                    filled.page_count = 0;
                    filled.len = 0;
                    return adopted;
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

        /// Where values an array took over lie in it, by their index as they were written: the
        /// first `kept` one after another, the rest where the array had room before them.
        pub const Adopted = struct {
            first: usize,
            kept: usize,
            rest: usize,

            pub fn of(self: Adopted, index: usize) usize {
                return if (index < self.kept) self.first + index else self.rest + (index - self.kept);
            }
        };

        /// Pages a pool gave out for another thread to write values into, which it takes from as it
        /// writes and the pool's thread fills up again. Whoever shares it guards it.
        pub const Stock = struct {
            memory: []align(page_bytes) u8,
            pages: []Blank,
            count: usize = 0,
            /// Held by whoever takes pages of it and by the pool's thread as it changes it.
            mutex: *std.Io.Mutex,
            io: std.Io,

            /// Holds at most `room` pages.
            pub fn init(allocator: std.mem.Allocator, pool: *const Pool, room: usize, mutex: *std.Io.Mutex, io: std.Io) !Stock {
                return .{ .memory = pool.memory, .pages = try Reserved(Blank).places(allocator, room), .mutex = mutex, .io = io };
            }

            /// The pool's thread. Gives a page back, if it holds any.
            fn lose(self: *Stock, pool: *Pool) bool {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.count == 0) return false;
                self.count -= 1;
                pool.giveBlank(self.pages[self.count]);
                return true;
            }

            /// The pool's thread. Holds `count` pages from now on, or as many as the pool has.
            pub fn refill(self: *Stock, pool: *Pool, count: usize) void {
                assert(count <= self.pages.len);
                while (self.count > count) {
                    self.count -= 1;
                    pool.giveBlank(self.pages[self.count]);
                }
                while (self.count < count and pool.freeCount() > 0) {
                    self.pages[self.count] = pool.takeBlank() catch return;
                    self.count += 1;
                }
            }

            fn take(self: *Stock) u32 {
                self.count -= 1;
                const blank = self.pages[self.count];
                if (blank.unused) @memset(self.memory[@as(usize, blank.page) * page_bytes ..][0..page_bytes], poison);
                return blank.page;
            }
        };

        /// Values written away from the pool's thread into pages of a stock, for an array there to
        /// take over whole.
        pub fn Filled(comptime T: type) type {
            return struct {
                const Self = @This();
                const per_page = Array(T).per_page;

                pages: []u32,
                page_count: usize = 0,
                len: usize = 0,

                /// For pages of a stock of at most `room`.
                pub fn init(allocator: std.mem.Allocator, room: usize) !Self {
                    return .{ .pages = try Reserved(u32).places(allocator, room) };
                }

                /// Pages `count` values more take of the stock.
                pub fn needs(self: *const Self, count: usize) usize {
                    return (std.math.divCeil(usize, self.len + count, per_page) catch unreachable) - self.page_count;
                }

                /// The index of one more, which the stock has the page for.
                pub fn add(self: *Self, stock: *Stock, value: *const T) usize {
                    if (self.len == self.page_count * per_page) {
                        self.pages[self.page_count] = stock.take();
                        self.page_count += 1;
                    }
                    self.len += 1;
                    self.at(stock.memory, self.len - 1).* = value.*;
                    return self.len - 1;
                }

                /// The pool's thread. Nobody takes it over: its pages go back.
                pub fn discard(self: *Self, pool: *Pool) void {
                    for (self.pages[0..self.page_count]) |page| pool.give(page);
                    self.page_count = 0;
                    self.len = 0;
                }

                fn at(self: *const Self, memory: []align(page_bytes) u8, index: usize) *T {
                    assert(index < self.len);
                    const page: Page = @alignCast(memory[@as(usize, self.pages[index / per_page]) * page_bytes ..][0..page_bytes]);
                    return &@as(*[per_page]T, @ptrCast(page))[index % per_page];
                }
            };
        }

        /// The ref a value is held by, and how much of the value is used, if that varies.
        pub const Holder = struct { ref: u32, used: u16 = 0 };

        /// Values in pool pages, dense, each held by a ref that says where it lies: whoever holds
        /// one is told where it went when another goes and the last takes its place.
        pub fn Held(comptime T: type) type {
            return struct {
                const Self = @This();
                pub const Moved = struct { ref: u32, to: usize };
                const nobody = std.math.maxInt(u32);

                values: Array(T),
                holders: Array(Holder),

                pub fn init(allocator: std.mem.Allocator, pool: *Pool) !Self {
                    return .{ .values = try .init(allocator, pool), .holders = try .init(allocator, pool) };
                }

                pub fn at(self: *const Self, index: usize) *T {
                    return self.values.at(index);
                }

                /// One more at the end, for whoever adds it to write.
                pub fn add(self: *Self, holder: Holder) !usize {
                    const index = try self.values.grow();
                    errdefer self.values.pop();
                    _ = try self.holders.append(holder);
                    return index;
                }

                /// Takes over what another thread wrote. Each is held by nobody until `hold`, and
                /// those left so are let go with `drop`, once all others are held.
                pub fn adopt(self: *Self, filled: *Filled(T)) !Adopted {
                    try self.holders.ensureFilled(self.values.len + filled.len, .{ .ref = nobody });
                    return self.values.adopt(filled);
                }

                pub fn hold(self: *Self, index: usize, holder: Holder) void {
                    assert(self.holders.at(index).ref == nobody);
                    self.holders.at(index).* = holder;
                }

                /// A value goes, the last one held taking its place: whose that is, and where it
                /// lies now. Those held by nobody at the end go before it.
                pub fn drop(self: *Self, index: usize) ?Moved {
                    if (index < self.values.len) self.holders.at(index).ref = nobody;
                    while (self.values.len > 0 and self.holders.at(self.values.len - 1).ref == nobody) {
                        self.values.pop();
                        self.holders.pop();
                    }
                    // Gone with those at the end, now or before.
                    if (index >= self.values.len) return null;
                    const last = self.values.len - 1;
                    self.values.at(index).* = self.values.at(last).*;
                    const holder = self.holders.at(last).*;
                    self.holders.at(index).* = holder;
                    self.values.pop();
                    self.holders.pop();
                    return .{ .ref = holder.ref, .to = index };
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

test "a take that finds no page free has one another thread was to fill, its own or another sharer's" {
    const Small = Pages(4096);
    const allocator = std.testing.allocator;
    var shared: Small.Pool = try .init(allocator, 8 * Small.page_bytes);
    defer shared.deinit(allocator);
    var pools: [2]Small.Pool = undefined;
    for (&pools) |*pool| try pool.begin(allocator, .{ .name = "sharer", .fixed = null, .shared = &shared, .guaranteed = 0 });
    defer for (&pools) |*pool| pool.deinit(allocator);
    var mutex: std.Io.Mutex = .init;
    var stock: Small.Stock = try .init(allocator, &pools[0], 8, &mutex, std.testing.io);
    defer Reserved(Small.Blank).release(allocator, stock.pages);
    pools[0].spare = &stock;
    stock.refill(&pools[0], 8);
    try std.testing.expectEqual(@as(usize, 0), shared.freeCount());
    for (0..8) |at| {
        _ = try pools[at % 2].take();
        try std.testing.expectEqual(7 - at, stock.count);
    }
    try std.testing.expectError(error.MemoryExhausted, pools[1].take());
}

test "values written away from the pool's thread are taken over with their pages, less than a page copied, and those nobody holds go" {
    const Small = Pages(4096);
    const allocator = std.testing.allocator;
    var pool: Small.Pool = try .init(allocator, 64 * Small.page_bytes);
    defer pool.deinit(allocator);
    const Value = [128]u64;
    const per_page = Small.Array(Value).per_page;
    var mutex: std.Io.Mutex = .init;
    var stock: Small.Stock = try .init(allocator, &pool, 32, &mutex, std.testing.io);
    defer Reserved(Small.Blank).release(allocator, stock.pages);
    var filled: Small.Filled(Value) = try .init(allocator, 32);
    defer Reserved(u32).release(allocator, filled.pages);
    var held: Small.Held(Value) = try .init(allocator, &pool);
    defer held.values.deinit(allocator);
    defer held.holders.deinit(allocator);
    // By ref, where its value lies: each value is its ref all through.
    var refs: [1024]?usize = @splat(null);
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var count: u32 = 0;
    while (count + 40 < refs.len) {
        stock.refill(&pool, 24);
        const added = random.uintAtMost(usize, 40);
        try std.testing.expect(filled.needs(added) <= stock.count);
        for (0..added) |index| try std.testing.expectEqual(index, filled.add(&stock, &@as(Value, @splat(count + index))));
        const pages = held.values.page_count;
        const adopted = try held.adopt(&filled);
        // Those that lay whole in their pages lie where they were written.
        try std.testing.expect(adopted.kept + per_page > added and held.values.page_count - pages <= added / per_page + 1);
        const wanted = random.uintAtMost(usize, 4);
        for (0..added) |index| if (index % 4 < wanted) {
            const at = adopted.of(index);
            held.hold(at, .{ .ref = @intCast(count + index) });
            refs[count + index] = at;
        };
        for (0..added) |index| if (index % 4 >= wanted) if (held.drop(adopted.of(index))) |moved| {
            refs[moved.ref] = moved.to;
        };
        count += @intCast(added);
        // Some go later.
        for (refs[0..count]) |*ref| if (ref.* != null and random.uintLessThan(u8, 3) == 0) {
            const at = ref.*.?;
            ref.* = null;
            if (held.drop(at)) |moved| refs[moved.ref] = moved.to;
        };
        var live: usize = 0;
        for (refs[0..count], 0..) |ref, value| if (ref) |at| {
            live += 1;
            try std.testing.expectEqual(@as(Value, @splat(value)), held.at(at).*);
        };
        try std.testing.expectEqual(live, held.values.len);
    }
    for (&refs) |*ref| if (ref.*) |at| {
        ref.* = null;
        if (held.drop(at)) |moved| refs[moved.ref] = moved.to;
    };
    // Every page is the pool's again, one never written still to be poisoned.
    stock.refill(&pool, 0);
    try std.testing.expectEqual(pool.pageCount(), pool.freeCount());
    while (pool.take()) |page| {
        const bytes = pool.bytes(page);
        try std.testing.expect(bytes[4095] == poison or bytes[4095] < 4);
    } else |_| {}
}
