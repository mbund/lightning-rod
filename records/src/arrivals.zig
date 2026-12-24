//! Rows that arrive with their subject, a player or a column, so that a tick never waits for one.
//!
//! The tick asks for a subject and goes on. The ask goes to the keeper behind every row handed over
//! before it, so its answer holds each of those, and may hold some written after. The keeper reads
//! each table's rows that begin with the subject, many subjects in one pass over a table. They lie in
//! a ring until the tick that takes them ends. Asks are answered and taken in the order they were
//! made.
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

        fn write(self: Subject, subject: u128, out: *[16]u8) []u8 {
            std.mem.writeInt(u128, out, subject, switch (self) {
                .uuid_little => .little,
                .uuid_big => .big,
            });
            return out;
        }
    };

    /// Rows of one table: those whose key begins with `lead`, if any, and then the subject.
    const Source = struct { table: Table, subject: Subject, lead: ?u8 };
    const prefix_max = 1 + 16;
    const sources_max = 32;
    /// Subjects read in one pass over the tables.
    const batch_max = 64;
    const row_header = 8;

    /// One ask. The tick writes its subject, then the keeper where its rows lie.
    const Ask = struct {
        subject: u128,
        /// Where the rows of the asks answered with it begin in the ring, and those of each source
        /// from there.
        begin: u64,
        spans: [sources_max]Span,
    };
    const Span = struct { from: u32 = 0, to: u32 = 0 };

    allocator: std.mem.Allocator,
    asks: []Ask,
    ring: []align(8) u8,
    /// Those of a tick in order of their subject, the later ask last.
    order: []u32,
    order_count: usize = 0,
    sources: [sources_max]Source = undefined,
    sources_count: usize = 0,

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
        return .{
            .allocator = allocator,
            .asks = try Reserved(Ask).places(allocator, asks),
            .ring = try Ring.places(allocator, bytes),
            .order = try Reserved(u32).places(allocator, asks),
        };
    }

    pub fn deinit(self: *Arrivals) void {
        Reserved(Ask).release(self.allocator, self.asks);
        Ring.release(self.allocator, self.ring);
        Reserved(u32).release(self.allocator, self.order);
    }

    /// The table's rows come with their subject from here on, those of each lead apart. While the
    /// server starts.
    pub fn bring(self: *Arrivals, table: Table, subject: Subject, leads: []const ?u8) !Arriving {
        assert(self.asked == 0);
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
        self.slot(self.asked).subject = subject;
        self.asked += 1;
        return self.asked - 1;
    }

    /// Hands the asks made since to the keeper, in their place among the rows.
    pub fn send(self: *Arrivals) storage.Error!void {
        if (self.sources_count == 0) {
            self.answered.store(self.asked, .monotonic);
        } else if (Keeper.of(self.sources[0].table)) |keeper| {
            try keeper.ask(self, self.asked);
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

    /// Has a subject's rows here at once, with no keeper running and no tick to wait for: tests that
    /// run no server.
    pub fn now(self: *Arrivals, subject: u128) !void {
        _ = self.ask(subject) orelse return error.NoSpace;
        try self.send();
        self.take();
    }

    /// Whether an ask was answered by the time this tick began.
    pub fn arrived(self: *const Arrivals, number: u64) bool {
        return number < self.taken;
    }

    /// A tick begins: what was answered is its to read until it ends.
    pub fn take(self: *Arrivals) void {
        const until = self.answered.load(.acquire);
        const from = self.released.load(.monotonic);
        if (until == self.taken) return;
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
        self.released.store(self.taken, .release);
        if (self.asked != self.taken) if (Keeper.of(self.sources[0].table)) |keeper| keeper.wake();
    }

    /// The keeper answers no more of them, as their memory goes. Only as a server stops.
    pub fn close(self: *Arrivals) void {
        if (self.sources_count == 0) return;
        const keeper = Keeper.of(self.sources[0].table) orelse return;
        const Forget = struct {
            keeper: *Keeper,
            arrivals: *Arrivals,

            fn run(context: *anyopaque) void {
                const forget: *@This() = @ptrCast(@alignCast(context));
                forget.keeper.forget(forget.arrivals);
            }
        };
        var forget: Forget = .{ .keeper = keeper, .arrivals = self };
        var call: Keeper.Call = .{ .context = &forget, .run = Forget.run };
        keeper.call(&call);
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
        for (from..from + count) |number| self.slot(number).begin = begin;
        for (self.sources[0..self.sources_count], 0..) |source, index| {
            var sorted: [batch_max]Prefix = undefined;
            for (sorted[0..count], from..) |*prefix, number| {
                const lead: usize = @intFromBool(source.lead != null);
                if (source.lead) |byte| prefix.bytes[0] = byte;
                prefix.len = @intCast(lead + source.subject.write(self.slot(number).subject, prefix.bytes[lead..][0..16]).len);
                prefix.ask = self.slot(number);
            }
            std.mem.sortUnstable(Prefix, sorted[0..count], {}, Prefix.lessThan);
            var prefixes: [batch_max][]const u8 = undefined;
            for (prefixes[0..count], sorted[0..count]) |*prefix, *whole| prefix.* = whole.bytes[0..whole.len];
            var output: Output = .{ .arrivals = self, .sorted = sorted[0..count], .source = index, .begin = begin, .floor = floor };
            if (!try source.table.rowsUnder(prefixes[0..count], .{ .context = &output, .begin = Output.beginPrefix, .row = Output.row })) return false;
            output.end();
        }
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

    /// Takes the rows of one source, those of each subject in one piece of the ring.
    const Output = struct {
        arrivals: *Arrivals,
        sorted: []const Prefix,
        source: usize,
        begin: u64,
        floor: u64,
        /// The subject whose rows come now.
        at: ?usize = null,
        from: u64 = 0,

        fn beginPrefix(context: *anyopaque, index: usize) void {
            const self: *Output = @ptrCast(@alignCast(context));
            self.end();
            self.at = index;
            self.from = self.arrivals.write;
        }

        fn end(self: *Output) void {
            const at = self.at orelse return;
            self.sorted[at].ask.spans[self.source] = .{ .from = @intCast(self.from - self.begin), .to = @intCast(self.arrivals.write - self.begin) };
        }

        fn row(context: *anyopaque, key: []const u8, value_len: usize) ?[]u8 {
            const self: *Output = @ptrCast(@alignCast(context));
            return self.arrivals.place(self.floor, key, value_len);
        }
    };

    /// Where a row's value goes, its key and lengths written before it. A row lies in one piece: one
    /// that would not fit before the ring's end begins at its start.
    fn place(self: *Arrivals, floor: u64, key: []const u8, value_len: usize) ?[]u8 {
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

    pub const Row = struct { key: []const u8, value: []const u8 };

    /// Rows of a subject in the order of their keys, good until the tick ends.
    pub const Rows = struct {
        ring: []const u8,
        at: u64,
        end: u64,

        pub fn next(self: *Rows) ?Row {
            if (self.at == self.end) return null;
            var begin: usize = @intCast(self.at % self.ring.len);
            if (std.mem.readInt(u32, self.ring[begin..][0..4], .little) == 0) {
                self.at += self.ring.len - begin;
                begin = 0;
            }
            const key_len = std.mem.readInt(u32, self.ring[begin..][0..4], .little);
            const value_len = std.mem.readInt(u32, self.ring[begin + 4 ..][0..4], .little);
            assert(key_len > 0);
            self.at += std.mem.alignForward(usize, row_header + key_len + value_len, 8);
            return .{ .key = self.ring[begin + row_header ..][0..key_len], .value = self.ring[begin + row_header + key_len ..][0..value_len] };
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
    pub fn rows(self: Arriving, subject: u128, lead: usize) Arrivals.Rows {
        assert(lead < self.leads);
        const source = self.first + lead;
        const found = self.arrivals.find(subject) orelse {
            const table = self.arrivals.sources[source].table;
            std.debug.panic("rows of {s} read for {x}, which did not arrive this tick", .{ table.space.store.spaceName(table.space.id), subject });
        };
        const span = found.spans[source];
        return .{ .ring = self.arrivals.ring, .at = found.begin + span.from, .end = found.begin + span.to };
    }

    /// The value of the row whose key is the lead and the subject and no more.
    pub fn row(self: Arriving, subject: u128, lead: usize) ?[]const u8 {
        var each = self.rows(subject, lead);
        const first = each.next() orelse return null;
        const length = 16 + @as(usize, @intFromBool(self.arrivals.sources[self.first + lead].lead != null));
        return if (first.key.len == length) first.value else null;
    }
};
