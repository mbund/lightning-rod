//! Rows that arrive with their subject, a player or a column, so that a tick never waits for one.
//!
//! The tick asks for a subject and goes on. The ask goes to the keeper behind every row handed over
//! before it, so its answer holds each of those, and may hold some written after. The keeper reads
//! each table's rows that begin with the subject, many subjects and all tables in one pass. They lie in
//! a ring until the tick that takes them ends. Asks are answered and taken in the order they were
//! made.
//!
//! What a tick writes for a subject on its way is laid over the answer, the last write of a key being
//! the one read: rows read are those that would be in the table with everything written so far. So a
//! later write adds to an answer and never puts it off, and no answer is ever too old to use.
//!
//! With the ring full the keeper goes on with rows and answers when a tick lets go of what it took.
//! With no keeper running, as while a store is imported or tested, an ask is answered at once.

const std = @import("std");
const storage = @import("storage");
const key_order = @import("key_order.zig");
const table_module = @import("table.zig");
const Keeper = @import("keeper.zig").Keeper;
const Table = table_module.Table;
const Reserved = storage.system.Reserved;
const Ring = storage.system.ReservedAligned(u8, .@"8");

const assert = std.debug.assert;

pub const Arrivals = struct {
    /// How a subject is written at the front of a row's key.
    pub const Subject = enum {
        uuid_little,
        uuid_big,
        /// World, x and z, each four bytes and big, the last two flipped to sort as unsigned.
        column,

        fn write(self: Subject, subject: u128, out: *[16]u8) []u8 {
            switch (self) {
                .uuid_little => std.mem.writeInt(u128, out, subject, .little),
                .uuid_big => std.mem.writeInt(u128, out, subject, .big),
                .column => std.mem.writeInt(u96, out[0..12], @intCast(subject), .big),
            }
            return out[0..self.bytes()];
        }

        fn read(self: Subject, bytes_: []const u8) u128 {
            return switch (self) {
                .uuid_little => std.mem.readInt(u128, bytes_[0..16], .little),
                .uuid_big => std.mem.readInt(u128, bytes_[0..16], .big),
                .column => std.mem.readInt(u96, bytes_[0..12], .big),
            };
        }

        fn bytes(self: Subject) usize {
            return if (self == .column) 12 else 16;
        }
    };

    /// Rows of one table: those whose key begins with `lead`, if any, and then the subject.
    const Source = struct { table: Table, subject: Subject, lead: ?u8 };
    const prefix_max = 1 + 16;
    const sources_max = 32;
    /// Subjects read in one pass over the tables.
    const batch_max = 64;
    const row_header = 8;
    const none = std.math.maxInt(u32);
    /// What is written since lies behind the asks in the keeper's ring, or came in the tick going on
    /// as the last was answered: more than this is more than the keeper takes.
    const since_bytes = 64 * 1024 * 1024;

    const flipped = 1 << 63 | 1 << 31;

    /// A column as a subject.
    pub fn column(world: u32, x: i32, z: i32) u128 {
        return @as(u128, world) << 64 | (@as(u64, @as(u32, @bitCast(x))) << 32 | @as(u32, @bitCast(z))) ^ flipped;
    }

    /// A column as it is written in a key.
    pub fn columnKey(world: u32, x: i32, z: i32) [12]u8 {
        var bytes: [16]u8 = undefined;
        return Subject.column.write(column(world, x, z), &bytes)[0..12].*;
    }

    /// A block by number: its column as a subject, then its height, z and x, so those of a column lie
    /// together.
    pub fn place(world: u32, x: i32, y: i32, z: i32) u128 {
        const height: u24 = @bitCast(@as(i24, @intCast(y)));
        return column(world, x >> 4, z >> 4) << 32 | @as(u32, height ^ 1 << 23) << 8 | @as(u8, @intCast((z & 15) << 4 | (x & 15)));
    }

    /// A block as it is written in a key.
    pub fn placeKey(world: u32, x: i32, y: i32, z: i32) [16]u8 {
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u128, &bytes, place(world, x, y, z), .big);
        return bytes;
    }

    /// The block a number is.
    pub fn placeOf(number: u128) struct { world: u32, x: i32, y: i32, z: i32 } {
        const of: u64 = @as(u64, @truncate(number >> 32)) ^ flipped;
        const height: u24 = @truncate(number >> 8);
        return .{
            .world = @intCast(number >> 96),
            .x = @as(i32, @bitCast(@as(u32, @truncate(of >> 32)))) * 16 + @as(i32, @intCast(number & 15)),
            .y = @as(i24, @bitCast(height ^ 1 << 23)),
            .z = @as(i32, @bitCast(@as(u32, @truncate(of)))) * 16 + @as(i32, @intCast(number >> 4 & 15)),
        };
    }

    /// One ask. The tick writes its subject, then the keeper where its rows lie.
    const Ask = struct {
        subject: u128,
        /// Where the rows of the asks answered with it begin in the ring, and those of each source
        /// from there.
        begin: u64,
        spans: [sources_max]Span,
        /// The tick's own: the next ask in its bucket, and what was written since for the subject,
        /// the last first, then as the ask is taken where that lies in `laid`.
        next: u32,
        since: u64,
        laid: Span,
    };
    const Span = struct { from: u32 = 0, to: u32 = 0 };

    allocator: std.mem.Allocator,
    asks: []Ask,
    ring: []align(8) u8,
    /// Those of a tick in order of their subject, the later ask last.
    order: []u32,
    order_count: usize = 0,
    /// The asks on their way by a hash of their subject, `none` where there is none.
    buckets: []u32,
    /// What was written for subjects on their way, a ring in the order written. Its room is kept
    /// until every ask before the one it was written for is taken.
    since: []align(8) u8,
    since_begin: u64 = 0,
    since_end: u64 = 0,
    /// What was written since for each subject taken, by source and key, each key once.
    laid: []u64,
    laid_count: usize = 0,
    sources: [sources_max]Source = undefined,
    sources_count: usize = 0,
    /// The keeper's: what a pass reads, and the pages it goes to at one level and the next.
    under: []Table.Under,
    prefixes: []Prefix,
    places: [2][]Table.Place,

    /// The tick's: how many were asked for, and how many a tick has taken.
    asked: u64 = 0,
    taken: u64 = 0,
    /// The keeper's: how many it may answer, and where the next row goes.
    wanted: u64 align(std.atomic.cache_line) = 0,
    write: u64 = 0,
    answered: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    released: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),

    /// Room for `asks` subjects on their way at once, a power of two, and `bytes` of their rows. One
    /// subject whose rows are more than that stops the server.
    pub fn init(allocator: std.mem.Allocator, asks: usize, bytes: usize) !Arrivals {
        assert(std.math.isPowerOfTwo(asks) and std.math.isPowerOfTwo(bytes) and bytes <= std.math.maxInt(u32));
        const buckets = try allocator.alloc(u32, asks);
        const pass_max = sources_max * batch_max;
        const places = Table.placesFor(pass_max, bytes, row_header + @sizeOf(u96));
        @memset(buckets, none);
        return .{
            .allocator = allocator,
            .asks = try Reserved(Ask).places(allocator, asks),
            .ring = try Ring.places(allocator, bytes),
            .order = try Reserved(u32).places(allocator, asks),
            .buckets = buckets,
            .since = try Ring.places(allocator, since_bytes),
            .laid = try Reserved(u64).places(allocator, since_bytes / @sizeOf(Since)),
            .under = try Reserved(Table.Under).places(allocator, pass_max),
            .prefixes = try Reserved(Prefix).places(allocator, pass_max),
            .places = .{ try Reserved(Table.Place).places(allocator, places), try Reserved(Table.Place).places(allocator, places) },
        };
    }

    pub fn deinit(self: *Arrivals) void {
        Reserved(Ask).release(self.allocator, self.asks);
        Ring.release(self.allocator, self.ring);
        Reserved(u32).release(self.allocator, self.order);
        self.allocator.free(self.buckets);
        Ring.release(self.allocator, self.since);
        Reserved(u64).release(self.allocator, self.laid);
        Reserved(Table.Under).release(self.allocator, self.under);
        Reserved(Prefix).release(self.allocator, self.prefixes);
        for (self.places) |places| Reserved(Table.Place).release(self.allocator, places);
    }

    /// The table's rows come with their subject from here on, those of each lead apart. While the
    /// server starts.
    pub fn bring(self: *Arrivals, table: Table, subject: Subject, leads: []const ?u8) !Arriving {
        assert(self.asked == self.released.load(.monotonic));
        if (self.sources_count + leads.len > sources_max) return error.TooManyArrivingTables;
        const first = self.sources_count;
        for (leads) |lead| {
            self.sources[self.sources_count] = .{ .table = table, .subject = subject, .lead = lead };
            self.sources_count += 1;
        }
        return .{ .arrivals = self, .first = first, .leads = leads.len };
    }

    // The tick's side.

    /// Asks for a subject's rows as they stand behind everything handed over so far. Null with as
    /// many on their way as there is room for. The answer is the ask's number, for `arrived`.
    pub fn ask(self: *Arrivals, subject: u128) ?u64 {
        if (self.asked - self.released.load(.monotonic) == self.asks.len) return null;
        const bucket = self.bucketOf(subject);
        const made = self.slot(self.asked);
        made.subject = subject;
        made.since = 0;
        made.next = bucket.*;
        bucket.* = @intCast(self.asked % self.asks.len);
        self.asked += 1;
        return self.asked - 1;
    }

    fn bucketOf(self: *Arrivals, subject: u128) *u32 {
        const mixed = (@as(u64, @truncate(subject)) ^ @as(u64, @truncate(subject >> 64)) *% 0x9e3779b97f4a7c15) *% 0xd6e8feb86659fd93;
        return &self.buckets[@intCast(mixed >> 32 & (self.buckets.len - 1))];
    }

    /// Whether a subject was asked for and not taken yet.
    pub fn coming(self: *Arrivals, subject: u128) bool {
        var at = self.bucketOf(subject).*;
        while (at != none) : (at = self.asks[at].next) if (self.asks[at].subject == subject) return true;
        return false;
    }

    /// What was written for a subject on its way.
    const Since = extern struct {
        /// The ask before which its room is needed, and what was written before it for the same ask,
        /// one past where it lies.
        ask: u64,
        before: u64,
        source: u32,
        key_len: u32,
        /// `gone` for a row removed.
        value_len: u32,
        length: u32,

        const gone = std.math.maxInt(u32);
    };

    /// Rows are being written: those of subjects on their way are kept for when they come.
    pub fn wrote(self: *Arrivals, table: Table, writes: []const table_module.Write) storage.Error!void {
        if (self.asked == self.taken) return;
        for (self.sources[0..self.sources_count], 0..) |source, index| {
            if (!std.meta.eql(source.table.identity(), table.identity())) continue;
            const lead: usize = @intFromBool(source.lead != null);
            const wanted = lead + source.subject.bytes();
            for (writes) |entry| {
                if (entry.key.len < wanted or lead == 1 and entry.key[0] != source.lead.?) continue;
                const subject = source.subject.read(entry.key[lead..]);
                var at = self.bucketOf(subject).*;
                while (at != none) : (at = self.asks[at].next) {
                    if (self.asks[at].subject == subject) try self.keep(&self.asks[at], @intCast(index), entry);
                }
            }
        }
    }

    fn keep(self: *Arrivals, asked: *Ask, source: u32, entry: table_module.Write) storage.Error!void {
        const value = entry.value orelse &.{};
        const length = std.mem.alignForward(usize, @sizeOf(Since) + entry.key.len + value.len, 8);
        const left = self.since.len - @as(usize, @intCast(self.since_end % self.since.len));
        if (left < length) {
            // Too little before the end for this one: a piece of none skips to the start.
            if (self.since_end + left - self.since_begin > self.since.len) return error.NoSpace;
            if (left >= @sizeOf(Since)) self.sinceAt(self.since_end).* = .{ .ask = self.taken, .before = 0, .source = 0, .key_len = 0, .value_len = Since.gone, .length = @intCast(left) };
            self.since_end += left;
        }
        if (self.since_end + length - self.since_begin > self.since.len) return error.NoSpace;
        const kept = self.sinceAt(self.since_end);
        kept.* = .{ .ask = self.asked, .before = asked.since, .source = source, .key_len = @intCast(entry.key.len), .value_len = if (entry.value) |held| @intCast(held.len) else Since.gone, .length = @intCast(length) };
        const bytes = self.since[@intCast(self.since_end % self.since.len)..][@sizeOf(Since)..];
        @memcpy(bytes[0..entry.key.len], entry.key);
        @memcpy(bytes[entry.key.len..][0..value.len], value);
        asked.since = self.since_end + 1;
        self.since_end += length;
    }

    fn sinceAt(self: *const Arrivals, at: u64) *Since {
        return @ptrCast(@alignCast(self.since[@intCast(at % self.since.len)..][0..@sizeOf(Since)]));
    }

    fn sinceKey(self: *const Arrivals, at: u64) []const u8 {
        return self.since[@intCast(at % self.since.len)..][@sizeOf(Since)..][0..self.sinceAt(at).key_len];
    }

    fn sinceValue(self: *const Arrivals, at: u64) ?[]const u8 {
        const held = self.sinceAt(at);
        if (held.value_len == Since.gone) return null;
        return self.since[@intCast(at % self.since.len)..][@sizeOf(Since) + held.key_len ..][0..held.value_len];
    }

    fn sinceBefore(self: *const Arrivals, a: u64, b: u64) bool {
        const one = self.sinceAt(a);
        const other = self.sinceAt(b);
        if (one.source != other.source) return one.source < other.source;
        return switch (key_order.compare(self.sinceKey(a), self.sinceKey(b))) {
            .lt => true,
            .gt => false,
            // The last written first.
            .eq => a > b,
        };
    }

    /// An ask is taken: it is on its way no more, and what was written since is put in order.
    fn lay(self: *Arrivals, index: u32) void {
        const asked = &self.asks[index];
        var link = self.bucketOf(asked.subject);
        while (link.* != index) link = &self.asks[link.*].next;
        link.* = asked.next;
        const from = self.laid_count;
        var at = asked.since;
        while (at != 0) : (at = self.sinceAt(at - 1).before) {
            self.laid[self.laid_count] = at - 1;
            self.laid_count += 1;
        }
        const all = self.laid[from..self.laid_count];
        std.mem.sortUnstable(u64, all, @as(*const Arrivals, self), sinceBefore);
        var kept: usize = 0;
        for (all) |place_| {
            if (kept > 0) {
                const last = all[kept - 1];
                if (self.sinceAt(last).source == self.sinceAt(place_).source and std.mem.eql(u8, self.sinceKey(last), self.sinceKey(place_))) continue;
            }
            all[kept] = place_;
            kept += 1;
        }
        self.laid_count = from + kept;
        asked.laid = .{ .from = @intCast(from), .to = @intCast(self.laid_count) };
    }

    /// Hands the asks made since to the keeper, in their place among the rows.
    pub fn send(self: *Arrivals) storage.Error!void {
        if (self.sources_count == 0) {
            self.answered.store(self.asked, .monotonic);
        } else if (self.keeper()) |running| {
            try running.ask(self, self.asked);
        } else {
            self.wanted = self.asked;
            while (try self.answer()) {}
            if (self.answered.load(.monotonic) != self.asked) return error.NoSpace;
        }
    }

    /// Has the rows of all of these here for the first tick, whatever room they need, as a server
    /// starts and before its keeper runs. Each is answered by its place among them.
    pub fn askAtStart(self: *Arrivals, subjects: []const u128) !void {
        const allocator = self.allocator;
        assert(self.asked == 0);
        if (subjects.len > self.asks.len) {
            const asks = try std.math.ceilPowerOfTwo(usize, subjects.len);
            Reserved(Ask).release(allocator, self.asks);
            self.asks = &.{};
            self.asks = try Reserved(Ask).places(allocator, asks);
            Reserved(u32).release(allocator, self.order);
            self.order = &.{};
            self.order = try Reserved(u32).places(allocator, asks);
            self.buckets = try allocator.realloc(self.buckets, asks);
            @memset(self.buckets, none);
        }
        for (subjects) |subject| _ = self.ask(subject).?;
        while (true) {
            self.send() catch |err| {
                if (err != error.NoSpace or self.ring.len > std.math.maxInt(u32) / 2) return err;
                // Nothing was taken yet, so all are read again, into twice the room.
                const bytes = 2 * self.ring.len;
                Ring.release(allocator, self.ring);
                self.ring = &.{};
                self.ring = try Ring.places(allocator, bytes);
                self.write = 0;
                self.answered.store(0, .monotonic);
                continue;
            };
            return;
        }
    }

    /// Has a subject's rows here at once, waiting for the keeper: for what runs outside a tick, as
    /// tests do and benches that restart a plugin in place.
    pub fn now(self: *Arrivals, subject: u128) !void {
        _ = self.ask(subject) orelse return error.NoSpace;
        try self.send();
        if (self.keeper()) |running| {
            var turn: Keeper.Call = .{ .context = self, .run = struct {
                fn run(_: *anyopaque) void {}
            }.run };
            running.call(&turn);
        }
        self.take();
    }

    /// Whether an ask was answered by the time this tick began.
    pub fn arrived(self: *const Arrivals, number: u64) bool {
        return number < self.taken;
    }

    /// What was answered is the tick's to read until it ends. A simulation takes it through its
    /// `Inputs.takeRows`, which records how much that was.
    pub fn take(self: *Arrivals) void {
        self.takeUntil(self.answered.load(.acquire));
    }

    /// Whether as many were answered in all, for a tick replayed to take no fewer and no more.
    pub fn answeredUntil(self: *const Arrivals, until: u64) bool {
        return self.answered.load(.acquire) >= until;
    }

    pub fn takeUntil(self: *Arrivals, until: u64) void {
        assert(until >= self.taken and self.answeredUntil(until));
        const from = self.released.load(.monotonic);
        if (until == self.taken) return;
        for (self.taken..until) |number| self.lay(@intCast(number % self.asks.len));
        self.taken = until;
        self.order_count = @intCast(until - from);
        for (self.order[0..self.order_count], from..) |*at, number| at.* = @intCast(number % self.asks.len);
        std.mem.sortUnstable(u32, self.order[0..self.order_count], self, inOrder);
    }

    fn inOrder(self: *const Arrivals, a: u32, b: u32) bool {
        if (self.asks[a].subject != self.asks[b].subject) return self.asks[a].subject < self.asks[b].subject;
        const from: usize = @intCast(self.released.load(.monotonic) % self.asks.len);
        return (a -% from) % self.asks.len < (b -% from) % self.asks.len;
    }

    /// The tick ends: the room of what it read is the keeper's again.
    pub fn release(self: *Arrivals) void {
        if (self.released.load(.monotonic) == self.taken) return;
        self.order_count = 0;
        self.laid_count = 0;
        // Room is held in the order written, so what was written while an ask on its way was not made
        // yet is let go of with all before it.
        while (self.since_begin < self.since_end) {
            const left = self.since.len - @as(usize, @intCast(self.since_begin % self.since.len));
            if (left < @sizeOf(Since)) {
                self.since_begin += left;
                continue;
            }
            const first = self.sinceAt(self.since_begin);
            if (first.ask > self.taken) break;
            self.since_begin += first.length;
        }
        self.released.store(self.taken, .release);
        if (self.asked != self.taken) if (self.keeper()) |running| running.wake();
    }

    fn keeper(self: *const Arrivals) ?*Keeper {
        return if (self.sources_count == 0) null else Keeper.of(self.sources[0].table);
    }

    /// The most asks on their way at once.
    pub fn room(self: *const Arrivals) usize {
        return self.asks.len;
    }

    /// The number the next ask gets.
    pub fn nextNumber(self: *const Arrivals) u64 {
        return self.asked;
    }

    /// World, x and z of a column a tick took, by the number of its ask.
    pub fn columnOf(self: *Arrivals, number: u64) struct { world: u32, x: i32, z: i32 } {
        assert(number >= self.released.load(.monotonic) and number < self.taken);
        const of = self.slot(number).subject ^ flipped;
        return .{ .world = @intCast(of >> 64), .x = @bitCast(@as(u32, @truncate(of >> 32))), .z = @bitCast(@as(u32, @truncate(of))) };
    }

    /// The keeper answers no more of them, as their memory goes. Only as a server stops.
    pub fn close(self: *Arrivals) void {
        const running = self.keeper() orelse return;
        const Forget = struct {
            running: *Keeper,
            arrivals: *Arrivals,

            fn run(context: *anyopaque) void {
                const forget: *@This() = @ptrCast(@alignCast(context));
                forget.running.forget(forget.arrivals);
            }
        };
        var forget: Forget = .{ .running = running, .arrivals = self };
        var call: Keeper.Call = .{ .context = &forget, .run = Forget.run };
        running.call(&call);
    }

    /// The last ask a tick took for a subject.
    fn find(self: *const Arrivals, subject: u128) ?*const Ask {
        const order = self.order[0..self.order_count];
        const after = std.sort.upperBound(u32, order, Wanted{ .arrivals = self, .subject = subject }, Wanted.compare);
        if (after == 0) return null;
        const found = &self.asks[order[after - 1]];
        return if (found.subject == subject) found else null;
    }

    const Wanted = struct {
        arrivals: *const Arrivals,
        subject: u128,

        fn compare(self: Wanted, at: u32) std.math.Order {
            return std.math.order(self.subject, self.arrivals.asks[at].subject);
        }
    };

    fn slot(self: *Arrivals, number: u64) *Ask {
        return &self.asks[@intCast(number % self.asks.len)];
    }

    // The keeper's side.

    /// Answers the next asks there is room for: whether there were any. What does not fit waits for
    /// a tick to let go of what it took.
    pub fn answer(self: *Arrivals) storage.Error!bool {
        const from = self.answered.load(.monotonic);
        if (from == self.wanted) return false;
        var count: usize = @intCast(@min(self.wanted - from, batch_max));
        while (true) {
            const empty = self.released.load(.acquire) == from;
            // With nothing else in it, the ring begins again, and only as much of it is ever touched
            // as was once needed.
            if (empty) self.write = std.mem.alignForward(u64, self.write, self.ring.len);
            const floor = if (empty) self.write else self.slot(self.released.load(.monotonic)).begin;
            const begin = self.write;
            if (try self.read(from, count, floor)) {
                self.answered.store(from + count, .release);
                return true;
            }
            self.write = begin;
            if (!empty) return false;
            if (count == 1) {
                std.log.warn("event=arriving_rows_too_large subject={x} room={d}", .{ self.slot(from).subject, self.ring.len });
                return error.NoSpace;
            }
            count /= 2;
        }
    }

    /// Reads what each source holds of `count` asks into the ring, which is in use from `floor` on.
    /// False once a row does not fit.
    fn read(self: *Arrivals, from: u64, count: usize, floor: u64) storage.Error!bool {
        const begin = self.write;
        for (from..from + count) |number| {
            const asked = self.slot(number);
            asked.begin = begin;
            @memset(asked.spans[0..self.sources_count], .{});
        }
        for (self.sources[0..self.sources_count], 0..) |source, index| {
            const sorted = self.prefixes[index * count ..][0..count];
            for (sorted, from..) |*prefix, number| {
                const lead: usize = @intFromBool(source.lead != null);
                if (source.lead) |byte| prefix.bytes[0] = byte;
                prefix.len = @intCast(lead + source.subject.write(self.slot(number).subject, prefix.bytes[lead..][0..16]).len);
                prefix.ask = self.slot(number);
            }
            std.mem.sortUnstable(Prefix, sorted, {}, Prefix.lessThan);
            for (self.under[index * count ..][0..count], sorted) |*one, *prefix| one.* = .{ .table = source.table, .prefix = prefix.bytes[0..prefix.len] };
        }
        var output: Output = .{ .arrivals = self, .count = count, .begin = begin, .floor = floor };
        if (!try Table.rowsUnder(self.under[0 .. self.sources_count * count], self.places, .{ .context = &output, .row = Output.row })) return false;
        output.end();
        return true;
    }

    const Prefix = struct {
        bytes: [prefix_max]u8,
        len: u8,
        ask: *Ask,

        fn lessThan(_: void, a: Prefix, b: Prefix) bool {
            return key_order.compare(a.bytes[0..a.len], b.bytes[0..b.len]) == .lt;
        }
    };

    /// Takes the rows of a pass, those of each subject and source in one piece of the ring.
    const Output = struct {
        arrivals: *Arrivals,
        /// Subjects in the pass.
        count: usize,
        begin: u64,
        floor: u64,
        /// The prefix whose rows come now.
        at: ?usize = null,
        from: u64 = 0,

        fn end(self: *Output) void {
            const at = self.at orelse return;
            self.arrivals.prefixes[at].ask.spans[at / self.count] = .{ .from = @intCast(self.from - self.begin), .to = @intCast(self.arrivals.write - self.begin) };
        }

        fn row(context: *anyopaque, under: usize, key: []const u8, value_len: usize) ?[]u8 {
            const self: *Output = @ptrCast(@alignCast(context));
            if (self.at != under) {
                self.end();
                self.at = under;
                self.from = self.arrivals.write;
            }
            return self.arrivals.makeRoom(self.floor, key, value_len);
        }
    };

    /// Where a row's value goes, its key and lengths written before it. A row lies in one piece: one
    /// that would not fit before the ring's end begins at its start.
    fn makeRoom(self: *Arrivals, floor: u64, key: []const u8, value_len: usize) ?[]u8 {
        const length = std.mem.alignForward(usize, row_header + key.len + value_len, 8);
        const at: usize = @intCast(self.write % self.ring.len);
        const left = self.ring.len - at;
        const skipped = if (left < length) left else 0;
        if (self.write + skipped + length - floor > self.ring.len) return null;
        // No key is empty, so a length of none says to go on at the start.
        if (skipped > 0) std.mem.writeInt(u32, self.ring[at..][0..4], 0, .little);
        self.write += skipped;
        const bytes = self.ring[@intCast(self.write % self.ring.len)..][0..length];
        self.write += length;
        std.mem.writeInt(u32, bytes[0..4], @intCast(key.len), .little);
        std.mem.writeInt(u32, bytes[4..8], @intCast(value_len), .little);
        @memcpy(bytes[row_header..][0..key.len], key);
        return bytes[row_header + key.len ..][0..value_len];
    }

    /// What was written since of a source's rows, in the order of their keys.
    fn writtenSince(self: *const Arrivals, found: *const Ask, source: usize) []const u64 {
        const all = self.laid[found.laid.from..found.laid.to];
        if (all.len == 0) return all;
        const Of = struct {
            arrivals: *const Arrivals,
            source: usize,

            fn compare(of: @This(), at: u64) std.math.Order {
                return std.math.order(of.source, of.arrivals.sinceAt(at).source);
            }
        };
        const from, const to = std.sort.equalRange(u64, all, Of{ .arrivals = self, .source = source }, Of.compare);
        return all[from..to];
    }

    pub const Row = struct { key: []const u8, value: []const u8 };

    /// Rows of a subject in the order of their keys, good until the tick ends.
    pub const Rows = struct {
        arrivals: *const Arrivals,
        /// Where the answer goes on in the ring, and what was written since.
        at: u64,
        end: u64,
        since: []const u64,
        read: ?Row = null,

        pub fn next(self: *Rows) ?Row {
            while (true) {
                if (self.read == null) self.read = self.answered();
                const since = if (self.since.len > 0) self.since[0] else {
                    defer self.read = null;
                    return self.read;
                };
                const key = self.arrivals.sinceKey(since);
                const order = if (self.read) |row| key_order.compare(row.key, key) else .gt;
                if (order == .lt) {
                    defer self.read = null;
                    return self.read;
                }
                if (order == .eq) self.read = null;
                self.since = self.since[1..];
                if (self.arrivals.sinceValue(since)) |value| return .{ .key = key, .value = value };
            }
        }

        fn answered(self: *Rows) ?Row {
            if (self.at == self.end) return null;
            const ring = self.arrivals.ring;
            var begin: usize = @intCast(self.at % ring.len);
            if (std.mem.readInt(u32, ring[begin..][0..4], .little) == 0) {
                self.at += ring.len - begin;
                begin = 0;
            }
            const key_len = std.mem.readInt(u32, ring[begin..][0..4], .little);
            const value_len = std.mem.readInt(u32, ring[begin + 4 ..][0..4], .little);
            assert(key_len > 0);
            self.at += std.mem.alignForward(usize, row_header + key_len + value_len, 8);
            return .{ .key = ring[begin + row_header ..][0..key_len], .value = ring[begin + row_header + key_len ..][0..value_len] };
        }
    };
};

/// A table whose rows arrive with their subject.
pub const Arriving = struct {
    arrivals: *Arrivals,
    first: usize,
    leads: usize,

    /// The rows of a subject that arrived this tick, those of the lead at an index. One that did not
    /// is a bug of whoever reads it.
    pub fn rows(self: Arriving, of: u128, lead: usize) Arrivals.Rows {
        assert(lead < self.leads);
        const source = self.first + lead;
        const found = self.arrivals.find(of) orelse {
            const table = self.arrivals.sources[source].table;
            std.debug.panic("rows of {s} read for {x}, which did not arrive this tick", .{ table.space.store.spaceName(table.space.id), of });
        };
        const span = found.spans[source];
        return .{ .arrivals = self.arrivals, .at = found.begin + span.from, .end = found.begin + span.to, .since = self.arrivals.writtenSince(found, source) };
    }

    /// The value of the row whose key is the lead and the subject and no more.
    pub fn row(self: Arriving, subject: u128, lead: usize) ?[]const u8 {
        var each = self.rows(subject, lead);
        const first = each.next() orelse return null;
        const source = &self.arrivals.sources[self.first + lead];
        const length = source.subject.bytes() + @as(usize, @intFromBool(source.lead != null));
        return if (first.key.len == length) first.value else null;
    }
};
