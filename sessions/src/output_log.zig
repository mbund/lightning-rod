//! Everything the tick sends, in the order it was sent: one list of packets in pages, each with whom
//! it is for. The tick appends and hands over what it appended at its end. The network thread reads:
//! a connection has a cursor, and has been given everything for it before that. Pages go back once
//! every cursor is past them.
//!
//! Sending never fails and nothing is dropped. A client that does not read falls behind, as in
//! vanilla, and its cursor keeps the pages from where it stands. When memory runs short as a tick
//! ends, the connection furthest behind is cut off, then the next. What one tick alone may add is
//! bounded by the memory kept free for it: more fails the tick.

const std = @import("std");
const system = @import("system");

const assert = std.debug.assert;

pub const Pages = system.Pages(64 * 1024);

/// A connection, as a packet's recipients are kept.
pub const Handle = extern struct { index: u32, generation: u32 };

/// A place in the log. Places only rise, so a later one is later sent.
pub const Position = u64;

/// Before each packet: its length, how many it is for, and how its bytes are framed. Its recipients
/// follow, by connection, then its bytes.
const Header = extern struct {
    length: u32,
    recipients: u32,
    kind: Kind,
    padding: [7]u8 = @splat(0),
};

pub const Kind = enum(u8) {
    /// Filled up to the page's end, for whoever reads to pass by.
    skip,
    packet,
    _,
};

pub const Entry = struct {
    at: Position,
    recipients: []const Handle,
    /// The packet, in as many parts as it spans pages.
    bytes: Bytes,

    pub fn has(self: Entry, handle: Handle) bool {
        const at = std.sort.lowerBound(Handle, self.recipients, handle, order);
        return at < self.recipients.len and std.meta.eql(self.recipients[at], handle);
    }
};

pub const Bytes = struct {
    log: *const OutputLog,
    at: Position,
    length: usize,

    /// The next part, empty once there is none.
    pub fn next(self: *Bytes) []const u8 {
        const part = self.log.part(self.at, self.length);
        self.at += part.len;
        self.length -= part.len;
        return part;
    }

    /// The packet in one piece, where it lies if it lies in one, else gathered in `scratch`.
    pub fn whole(self: Bytes, scratch: []u8) []const u8 {
        var parts = self;
        const first = parts.next();
        if (parts.length == 0) return first;
        @memcpy(scratch[0..first.len], first);
        var used = first.len;
        while (parts.length > 0) {
            const part = parts.next();
            @memcpy(scratch[used..][0..part.len], part);
            used += part.len;
        }
        return scratch[0..used];
    }
};

fn order(a: Handle, b: Handle) std.math.Order {
    return std.math.order(a.index, b.index).differ() orelse std.math.order(a.generation, b.generation);
}

pub const OutputLog = struct {
    /// What a connection's cursor says: where it stands, or that it reads no more.
    const nobody = std.math.maxInt(Position);

    const Slot = struct {
        /// The network thread's, read by the tick to free pages. Whose it is, the tick's.
        cursor: std.atomic.Value(Position) = .init(nobody),
        generation: u32 = 0,
        open: bool = false,
        /// Cut off by the tick: the network thread lets go of it when it next looks.
        cut: std.atomic.Value(bool) = .init(false),
    };

    pool: Pages.Pool,
    /// The pages held, a ring by number.
    held: []u32,
    slots: []Slot,
    /// The first page not freed, by number, and where the next packet goes. The tick's.
    first: u64 = 0,
    end: Position = 0,
    /// How far the network thread may read.
    published: std.atomic.Value(Position) = .init(0),
    /// Pages kept free for what the next tick may add.
    reserve: usize,

    const page_bytes = Pages.page_bytes;

    pub fn init(allocator: std.mem.Allocator, connections: usize, memory: usize, reserve: usize) !OutputLog {
        const pages = memory / page_bytes;
        const kept = std.math.divCeil(usize, reserve, page_bytes) catch unreachable;
        if (connections == 0 or kept == 0 or pages <= kept) return error.InvalidConfiguration;
        const self: OutputLog = .{
            .pool = try .init(allocator, memory),
            .held = try allocator.alloc(u32, pages),
            .slots = try allocator.alloc(Slot, connections),
            .reserve = kept,
        };
        for (self.slots) |*slot| slot.* = .{};
        return self;
    }

    /// The tick. A connection reads from here on.
    pub fn open(self: *OutputLog, handle: Handle) void {
        const slot = &self.slots[handle.index];
        assert(!slot.open);
        slot.* = .{ .cursor = .init(self.end), .generation = handle.generation, .open = true };
    }

    /// The tick, once the network thread has let go of it: what it did not read is nobody's.
    pub fn close(self: *OutputLog, handle: Handle) void {
        const slot = &self.slots[handle.index];
        assert(slot.open and slot.generation == handle.generation);
        slot.open = false;
        slot.cursor.store(nobody, .release);
    }

    /// The tick. Where what is sent next will be, which a later answer to it is told from.
    pub fn position(self: *const OutputLog) Position {
        return self.end;
    }

    /// The tick. A packet for the connections, in order by connection, each once.
    pub fn append(self: *OutputLog, recipients: []const Handle, packet: []const u8) error{MemoryExhausted}!void {
        if (recipients.len == 0) return;
        for (recipients[1..], recipients[0 .. recipients.len - 1]) |handle, before| assert(order(before, handle) == .lt);
        assert(packet.len <= std.math.maxInt(u32));
        const lead = @sizeOf(Header) + recipients.len * @sizeOf(Handle);
        assert(lead <= page_bytes);
        const start = std.mem.alignForward(Position, self.end, 8);
        // What says whom a packet is for lies in one page, so it is read where it is.
        const room = page_bytes - start % page_bytes;
        const at = if (lead <= room) start else start + room;
        const after = at + lead + packet.len;
        try self.hold(after);
        if (at != start) {
            if (room >= @sizeOf(Header)) self.headerAt(start).* = .{ .length = 0, .recipients = 0, .kind = .skip };
        }
        self.headerAt(at).* = .{ .length = @intCast(packet.len), .recipients = @intCast(recipients.len), .kind = .packet };
        @memcpy(self.recipientsAt(at + @sizeOf(Header), recipients.len), recipients);
        var done: usize = 0;
        while (done < packet.len) {
            const into = self.part(at + lead + done, packet.len - done);
            @memcpy(@constCast(into), packet[done..][0..into.len]);
            done += into.len;
        }
        self.end = after;
    }

    /// The tick's end: what it appended may be read, and what everyone has read goes. Connections
    /// to be cut off, so that the next tick has its room, are put in `cut`, the furthest behind
    /// first, and how many. Their pages go once the network thread has let go of them.
    pub fn finishTick(self: *OutputLog, cut: []Handle) usize {
        self.published.store(self.end, .release);
        self.free();
        var count: usize = 0;
        // Cut off already, a connection holds pages only until the network thread looks.
        while (self.pool.freeCount() + self.pending() < self.reserve and count < cut.len) {
            var worst: ?usize = null;
            for (self.slots, 0..) |*slot, at| {
                if (!slot.open or slot.cut.load(.monotonic)) continue;
                const stands = slot.cursor.load(.acquire);
                if (stands == nobody) continue;
                if (worst == null or stands < self.slots[worst.?].cursor.load(.acquire)) worst = at;
            }
            const found = worst orelse break;
            // One in the page being written holds nothing that could go.
            if (self.slots[found].cursor.load(.acquire) / page_bytes >= self.end / page_bytes) break;
            self.slots[found].cut.store(true, .release);
            cut[count] = .{ .index = @intCast(found), .generation = self.slots[found].generation };
            count += 1;
        }
        return count;
    }

    /// Pages that go once those cut off are let go of.
    fn pending(self: *const OutputLog) usize {
        var least: Position = self.end;
        var any = false;
        for (self.slots) |*slot| {
            if (!slot.open) continue;
            if (slot.cut.load(.monotonic)) {
                any = true;
                continue;
            }
            least = @min(least, slot.cursor.load(.acquire));
        }
        if (!any) return 0;
        return @intCast(least / page_bytes - @min(self.first, least / page_bytes));
    }

    fn free(self: *OutputLog) void {
        var least: Position = self.end;
        for (self.slots) |*slot| if (slot.open) {
            least = @min(least, slot.cursor.load(.acquire));
        };
        while (self.first < least / page_bytes) : (self.first += 1) self.pool.give(self.held[@intCast(self.first % self.held.len)]);
    }

    /// Pages up to a place. What is taken when memory runs out goes back, so nothing changes.
    fn hold(self: *OutputLog, after: Position) error{MemoryExhausted}!void {
        const have = std.math.divCeil(u64, self.end, page_bytes) catch unreachable;
        const want = std.math.divCeil(u64, after, page_bytes) catch unreachable;
        if (want > have and want - have > self.pool.freeCount()) return error.MemoryExhausted;
        for (@max(have, self.first)..want) |number| self.held[number % self.held.len] = self.pool.take() catch unreachable;
    }

    fn pageAt(self: *const OutputLog, at: Position) Pages.Page {
        return self.pool.bytes(self.held[@intCast(at / page_bytes % self.held.len)]);
    }

    /// The bytes from a place on, as many of `length` as lie in its page.
    fn part(self: *const OutputLog, at: Position, length: usize) []u8 {
        const offset: usize = @intCast(at % page_bytes);
        return self.pageAt(at)[offset..][0..@min(length, page_bytes - offset)];
    }

    fn headerAt(self: *const OutputLog, at: Position) *Header {
        return @ptrCast(@alignCast(self.pageAt(at)[@intCast(at % page_bytes)..][0..@sizeOf(Header)]));
    }

    fn recipientsAt(self: *const OutputLog, at: Position, count: usize) []Handle {
        const bytes = self.pageAt(at)[@intCast(at % page_bytes)..][0 .. count * @sizeOf(Handle)];
        return @alignCast(std.mem.bytesAsSlice(Handle, bytes));
    }

    // The network thread's.

    /// The packet at a place, and the place moved past it. Null at the end of what is published.
    pub fn next(self: *const OutputLog, at: *Position) ?Entry {
        const published = self.published.load(.acquire);
        while (true) {
            const start = std.mem.alignForward(Position, at.*, 8);
            if (start >= published) return null;
            const room = page_bytes - start % page_bytes;
            if (room < @sizeOf(Header) or self.headerAt(start).kind == .skip) {
                at.* = start + room;
                continue;
            }
            const header = self.headerAt(start).*;
            assert(header.kind == .packet and header.recipients > 0);
            const bytes = start + @sizeOf(Header) + header.recipients * @sizeOf(Handle);
            at.* = bytes + header.length;
            return .{ .at = start, .recipients = self.recipientsAt(start + @sizeOf(Header), header.recipients), .bytes = .{ .log = self, .at = bytes, .length = header.length } };
        }
    }

    pub fn cursor(self: *const OutputLog, handle: Handle) Position {
        return self.slots[handle.index].cursor.load(.monotonic);
    }

    /// A connection has been given everything for it before a place.
    pub fn advance(self: *OutputLog, handle: Handle, to: Position) void {
        const slot = &self.slots[handle.index];
        assert(to >= slot.cursor.load(.monotonic) and to <= self.published.load(.monotonic));
        slot.cursor.store(to, .release);
    }

    /// Whether the tick cut a connection off.
    pub fn isCut(self: *const OutputLog, handle: Handle) bool {
        return self.slots[handle.index].cut.load(.acquire);
    }

    /// A connection reads no more.
    pub fn letGo(self: *OutputLog, handle: Handle) void {
        self.slots[handle.index].cursor.store(nobody, .release);
    }
};

const testing = std.testing;

/// What each connection should be given, kept plainly, and what it was.
const Client = struct {
    open: bool = false,
    generation: u32 = 0,
    /// Read at all, or standing still.
    reading: bool = true,
    due: std.ArrayList(u32) = .empty,
    given: usize = 0,
};

fn packetOf(number: u32, buffer: []u8) []u8 {
    // Some longer than a page, many short.
    const length = 4 + if (number % 37 == 5) @as(usize, number * 7919) % 200_000 else @as(usize, number * 31) % 900;
    std.mem.writeInt(u32, buffer[0..4], number, .little);
    for (buffer[4..length], 0..) |*byte, at| byte.* = @truncate(number +% at *% 13);
    return buffer[0..length];
}

test "each connection is given exactly what is for it, in order, however far behind, and pages go" {
    for (0..4) |seed| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const connections = 6;
        var log = try OutputLog.init(allocator, connections, 64 * Pages.page_bytes, 16 * Pages.page_bytes);
        var clients: [connections]Client = @splat(.{});
        const buffer = try allocator.alloc(u8, 256 * 1024);
        const scratch = try allocator.alloc(u8, 256 * 1024);
        const truth = try allocator.alloc(u8, 256 * 1024);
        var number: u32 = 0;
        var cuts: usize = 0;
        var spanned: usize = 0;
        for (0..1500) |_| {
            for (&clients, 0..) |*client, index| {
                const handle: Handle = .{ .index = @intCast(index), .generation = client.generation };
                if (!client.open and random.uintLessThan(u8, 4) == 0) {
                    client.generation += 1;
                    client.open = true;
                    client.reading = random.uintLessThan(u8, 3) != 0;
                    client.due.clearRetainingCapacity();
                    client.given = 0;
                    log.open(.{ .index = @intCast(index), .generation = client.generation });
                } else if (client.open and random.uintLessThan(u8, 150) == 0) {
                    log.letGo(handle);
                    log.close(handle);
                    client.open = false;
                }
            }
            for (0..random.uintLessThan(usize, 12)) |_| {
                var recipients: [connections]Handle = undefined;
                var count: usize = 0;
                for (&clients, 0..) |*client, index| if (client.open and random.boolean()) {
                    recipients[count] = .{ .index = @intCast(index), .generation = client.generation };
                    count += 1;
                    try client.due.append(allocator, number);
                };
                try log.append(recipients[0..count], packetOf(number, buffer));
                number += 1;
            }
            var cut: [connections]Handle = undefined;
            const gone = cut[0..log.finishTick(&cut)];
            // Those cut off come furthest behind first, and nobody who lags is left while room is short.
            for (gone, 0..) |handle, at| if (at > 0) try testing.expect(log.cursor(gone[at - 1]) <= log.cursor(handle));
            if (log.pool.freeCount() + log.pending() < log.reserve) for (log.slots) |*slot| {
                if (slot.open and !slot.cut.load(.monotonic)) try testing.expect(slot.cursor.load(.monotonic) / Pages.page_bytes >= log.end / Pages.page_bytes);
            };
            for (gone) |handle| {
                cuts += 1;
                // Whoever is cut off is the furthest behind.
                for (&clients, 0..) |*client, index| if (client.open and !log.slots[index].cut.load(.monotonic)) try testing.expect(log.cursor(handle) <= log.slots[index].cursor.load(.monotonic));
            }
            // The network thread's turn: each reads as far as it likes.
            for (&clients, 0..) |*client, index| {
                if (!client.open) continue;
                const handle: Handle = .{ .index = @intCast(index), .generation = client.generation };
                if (log.isCut(handle)) {
                    log.letGo(handle);
                    log.close(handle);
                    client.open = false;
                    continue;
                }
                if (!client.reading) continue;
                var at = log.cursor(handle);
                for (0..random.uintLessThan(usize, 60)) |_| {
                    const entry = log.next(&at) orelse break;
                    if (entry.has(handle)) {
                        const expected = client.due.items[client.given];
                        const packet = entry.bytes.whole(scratch);
                        try testing.expectEqualSlices(u8, packetOf(expected, truth), packet);
                        spanned += @intFromBool(packet.ptr == scratch.ptr);
                        client.given += 1;
                    }
                    log.advance(handle, at);
                }
            }
        }
        // Everyone reads to the end, and nothing is owed.
        for (&clients, 0..) |*client, index| {
            if (!client.open or log.slots[index].cut.load(.monotonic)) continue;
            const handle: Handle = .{ .index = @intCast(index), .generation = client.generation };
            var at = log.cursor(handle);
            while (log.next(&at)) |entry| client.given += @intFromBool(entry.has(handle));
            log.advance(handle, at);
            try testing.expectEqual(client.due.items.len, client.given);
        }
        for (&clients, 0..) |*client, index| if (client.open) {
            const handle: Handle = .{ .index = @intCast(index), .generation = client.generation };
            log.letGo(handle);
            log.close(handle);
        };
        _ = log.finishTick(&.{});
        // The page being written is all that stays.
        try testing.expect(log.pool.pageCount() - log.pool.freeCount() <= 1);
        try testing.expect(cuts > 0 and spanned > 20);
    }
}

test "a tick that adds more than there is memory for fails, and adds nothing by it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var log = try OutputLog.init(arena.allocator(), 2, 8 * Pages.page_bytes, Pages.page_bytes);
    const handle: Handle = .{ .index = 1, .generation = 3 };
    log.open(handle);
    const packet = try arena.allocator().alloc(u8, 3 * Pages.page_bytes);
    @memset(packet, 7);
    try log.append(&.{handle}, packet);
    try log.append(&.{handle}, packet);
    const before = log.position();
    const free = log.pool.freeCount();
    try testing.expectError(error.MemoryExhausted, log.append(&.{handle}, packet));
    try testing.expectEqual(before, log.position());
    try testing.expectEqual(free, log.pool.freeCount());
    // What was sent is still whole, and once read there is room again.
    _ = log.finishTick(&.{});
    var at = log.cursor(handle);
    var seen: usize = 0;
    while (log.next(&at)) |entry| {
        seen += 1;
        var bytes = entry.bytes;
        while (bytes.length > 0) for (bytes.next()) |byte| try testing.expectEqual(@as(u8, 7), byte);
    }
    try testing.expectEqual(@as(usize, 2), seen);
    log.advance(handle, at);
    _ = log.finishTick(&.{});
    try log.append(&.{handle}, packet);
}

test "a thread reads what another sends, in order and whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var log = try OutputLog.init(arena.allocator(), 1, 32 * Pages.page_bytes, 4 * Pages.page_bytes);
    const handle: Handle = .{ .index = 0, .generation = 1 };
    log.open(handle);
    const total = 20_000;
    const Reader = struct {
        log: *OutputLog,
        wrong: bool = false,

        fn run(self: *@This()) void {
            var at = self.log.cursor(.{ .index = 0, .generation = 1 });
            var expected: u32 = 0;
            var scratch: [256]u8 = undefined;
            while (expected < total) {
                const entry = self.log.next(&at) orelse {
                    std.Thread.yield() catch {};
                    continue;
                };
                const first = entry.bytes.whole(&scratch);
                if (std.mem.readInt(u32, first[0..4], .little) != expected or first.len != 4 + expected % 200) self.wrong = true;
                for (first[4..]) |byte| if (byte != @as(u8, @truncate(expected))) {
                    self.wrong = true;
                };
                expected += 1;
                self.log.advance(.{ .index = 0, .generation = 1 }, at);
            }
        }
    };
    var reader: Reader = .{ .log = &log };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    var number: u32 = 0;
    while (number < total) {
        for (0..50) |_| {
            var buffer: [4 + 200]u8 = undefined;
            std.mem.writeInt(u32, buffer[0..4], number, .little);
            const length = 4 + number % 200;
            @memset(buffer[4..length], @truncate(number));
            // Room is made as the reader gets on: here the tick waits for it.
            while (log.append(&.{handle}, buffer[0..length])) |_| break else |_| _ = log.finishTick(&.{});
            number += 1;
            if (number == total) break;
        }
        _ = log.finishTick(&.{});
    }
    thread.join();
    try testing.expect(!reader.wrong);
}
