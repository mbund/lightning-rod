//! Everything the tick sends, in the order it was sent: one list of packets in pages, each with whom
//! it is for. The tick appends and hands over what it appended at its end. The network thread reads:
//! a connection has a cursor, and has been given everything for it before that. Pages go back once
//! every cursor is past them.
//!
//! Sending never fails and nothing is dropped. A client that does not read falls behind, as in
//! vanilla, and its cursor keeps the pages from where it stands. When memory runs short as a tick
//! ends, the connection furthest behind is cut off, then the next. What one tick alone may add is
//! bounded by the memory kept free for it: more fails the tick.
//!
//! Whom packets are for is written once where many follow for the same: a packet says where in its
//! own page its recipients are, so they are there as long as it is. Several logs may draw on one
//! memory, as those of worlds that tick on threads of their own.
//!
//! What another thread prepares goes in a side log of its own, which no connection reads, and the
//! tick splices it in whole where it chooses: its pages join the log as they are, nothing is copied.

const std = @import("std");
const system = @import("system");

const assert = std.debug.assert;

pub const Pages = system.Pages(64 * 1024);

/// A connection, as a packet's recipients are kept.
pub const Handle = extern struct { index: u32, generation: u32 };

/// A recipient a packet is no longer for: no connection has this generation.
pub const forgotten = std.math.maxInt(u32);

/// A place in the log. Places only rise, so a later one is later sent.
pub const Position = u64;

/// Before each packet: its length, who it is for, and how its bytes are framed.
const Header = extern struct {
    length: u32,
    /// How many it is for, and where in its page they are, by connection.
    recipients: u32,
    audience: u32,
    protocol: i32,
    decoded: u32,
    pieces: u16,
    kind: Kind,
    padding: [1]u8 = @splat(0),
};

/// How a packet's bytes are framed, as whoever reads it has to know.
pub const Meta = struct {
    /// The protocol they are encoded for, where that matters to their frame.
    protocol: i32 = 0,
    /// Their length decoded, of bytes prepared compressed.
    decoded: u32 = 0,
    /// Packets they hold one after another, each after a header of its own. One alone has none.
    pieces: u16 = 0,
};

/// Memory logs draw their pages from.
pub const Memory = struct {
    pool: Pages.Pool,
    /// Held a moment, as pages are taken and given: logs of other threads may draw from it.
    lock: std.atomic.Value(bool) = .init(false),

    pub fn init(allocator: std.mem.Allocator, bytes: usize) !Memory {
        return .{ .pool = try .init(allocator, bytes) };
    }

    fn acquire(self: *Memory) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(self: *Memory) void {
        self.lock.store(false, .release);
    }

    fn freeCount(self: *Memory) usize {
        self.acquire();
        defer self.release();
        return self.pool.freeCount();
    }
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
    meta: Meta,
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

    memory: *Memory,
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
    /// The most pages a side log may hold.
    limit: usize = std.math.maxInt(usize),
    /// Recipients written in the page being filled, the last of them, for those that follow.
    audiences: [audiences_max]struct { at: Position, count: u32 } = undefined,
    audience_count: usize = 0,

    const page_bytes = Pages.page_bytes;
    const audiences_max = 8;

    pub fn init(allocator: std.mem.Allocator, connections: usize, memory: *Memory, reserve: usize) !OutputLog {
        const pages = memory.pool.pageCount();
        const kept = std.math.divCeil(usize, reserve, page_bytes) catch unreachable;
        if (connections == 0 or kept == 0 or pages <= kept) return error.InvalidConfiguration;
        const self: OutputLog = .{
            .memory = memory,
            .held = try allocator.alloc(u32, pages),
            .slots = try allocator.alloc(Slot, connections),
            .reserve = kept,
        };
        for (self.slots) |*slot| slot.* = .{};
        return self;
    }

    /// A log another thread fills for the tick to splice in, holding at most `limit` bytes.
    pub fn initSide(allocator: std.mem.Allocator, memory: *Memory, limit: usize) !OutputLog {
        const pages = std.math.divCeil(usize, limit, page_bytes) catch unreachable;
        if (pages == 0 or pages > memory.pool.pageCount()) return error.InvalidConfiguration;
        return .{ .memory = memory, .held = try allocator.alloc(u32, pages), .slots = &.{}, .reserve = 0, .limit = pages };
    }

    /// The tick. A connection reads from here on.
    pub fn open(self: *OutputLog, handle: Handle) void {
        const slot = &self.slots[handle.index];
        assert(!slot.open);
        assert(handle.generation != forgotten);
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
    pub fn append(self: *OutputLog, recipients: []const Handle, meta: Meta, packet: []const u8) error{MemoryExhausted}!void {
        if (recipients.len == 0) return;
        for (recipients[1..], recipients[0 .. recipients.len - 1]) |handle, before| assert(order(before, handle) == .lt);
        assert(packet.len <= std.math.maxInt(u32) and packet.len > 0);
        const listed = recipients.len * @sizeOf(Handle);
        assert(listed + @sizeOf(Header) <= page_bytes);
        var start = std.mem.alignForward(Position, self.end, 8);
        var audience = self.audienceAt(start, recipients);
        // Whom it is for and what it is lie in one page, so both are read where they are, and the one
        // is there as long as the other.
        const lead = @sizeOf(Header) + if (audience == null) listed else 0;
        const room = page_bytes - start % page_bytes;
        const skipped = start;
        if (lead > room) {
            start += room;
            audience = null;
        }
        const header_at = if (audience == null) start + @sizeOf(Header) + listed else start + @sizeOf(Header);
        try self.hold(header_at + packet.len);
        if (start != skipped and room >= @sizeOf(Header)) self.headerAt(skipped).* = .{ .length = 0, .recipients = 0, .audience = 0, .protocol = 0, .decoded = 0, .pieces = 0, .kind = .skip };
        const bytes = header_at;
        if (audience == null) {
            audience = start + @sizeOf(Header);
            @memcpy(self.recipientsAt(audience.?, recipients.len), recipients);
            self.remember(audience.?, @intCast(recipients.len));
        }
        self.headerAt(start).* = .{
            .length = @intCast(packet.len),
            .recipients = @intCast(recipients.len),
            .audience = @intCast(audience.? % page_bytes),
            .protocol = meta.protocol,
            .decoded = meta.decoded,
            .pieces = meta.pieces,
            .kind = .packet,
        };
        var done: usize = 0;
        while (done < packet.len) {
            const into = self.part(bytes + done, packet.len - done);
            @memcpy(@constCast(into), packet[done..][0..into.len]);
            done += into.len;
        }
        self.end = bytes + packet.len;
    }

    /// Where the same recipients are in the page a packet begins in.
    fn audienceAt(self: *OutputLog, start: Position, recipients: []const Handle) ?Position {
        if (start % page_bytes == 0) return null;
        for (self.audiences[0..self.audience_count]) |known| {
            if (known.at / page_bytes != start / page_bytes or known.count != recipients.len) continue;
            if (std.mem.eql(u8, std.mem.sliceAsBytes(self.recipientsAt(known.at, recipients.len)), std.mem.sliceAsBytes(recipients))) return known.at;
        }
        return null;
    }

    fn remember(self: *OutputLog, at: Position, count: u32) void {
        if (self.audience_count == audiences_max) {
            std.mem.copyForwards(@TypeOf(self.audiences[0]), self.audiences[0 .. audiences_max - 1], self.audiences[1..]);
            self.audience_count -= 1;
        }
        self.audiences[self.audience_count] = .{ .at = at, .count = count };
        self.audience_count += 1;
    }

    /// The tick. What `side` holds follows what this log holds, its pages with it, and `side` is
    /// empty after. A packet keeps its offset in its page, so it lies as written.
    pub fn splice(self: *OutputLog, side: *OutputLog) void {
        assert(side.slots.len == 0 and side.first == 0 and self.slots.len != 0);
        if (side.end == 0) return;
        var at = self.end;
        if (at % page_bytes != 0) {
            // The rest of the page being written is passed over.
            const start = std.mem.alignForward(Position, at, 8);
            if (start % page_bytes != 0 and page_bytes - start % page_bytes >= @sizeOf(Header))
                self.headerAt(start).* = .{ .length = 0, .recipients = 0, .audience = 0, .protocol = 0, .decoded = 0, .pieces = 0, .kind = .skip };
            at = std.mem.alignForward(Position, at, page_bytes);
        }
        const pages = std.math.divCeil(u64, side.end, page_bytes) catch unreachable;
        assert(pages <= side.held.len);
        for (0..pages) |number| self.held[@intCast((at / page_bytes + number) % self.held.len)] = side.held[number];
        self.end = at + side.end;
        self.audience_count = 0;
        side.end = 0;
        side.audience_count = 0;
    }

    /// What this log holds is no longer for a connection slot, whatever its generation.
    pub fn forget(self: *OutputLog, index: u32) void {
        var at: Position = self.first * page_bytes;
        while (self.nextBefore(&at, self.end)) |entry| {
            const recipients = @constCast(entry.recipients);
            const found = std.sort.lowerBound(Handle, recipients, Handle{ .index = index, .generation = 0 }, order);
            if (found < recipients.len and recipients[found].index == index) recipients[found].generation = forgotten;
        }
    }

    /// What was appended so far may be read, as by whoever sends between ticks.
    pub fn publish(self: *OutputLog) void {
        self.published.store(self.end, .release);
    }

    /// The tick's end: what it appended may be read, and what everyone has read goes. Connections
    /// to be cut off, so that the next tick has its room, are put in `cut`, the furthest behind
    /// first, and how many. Their pages go once the network thread has let go of them.
    pub fn finishTick(self: *OutputLog, cut: []Handle) usize {
        self.published.store(self.end, .release);
        self.free();
        var count: usize = 0;
        // Cut off already, a connection holds pages only until the network thread looks.
        while (self.memory.freeCount() + self.pending() < self.reserve and count < cut.len) {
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

    /// Whether everyone was given everything published for them.
    pub fn drained(self: *const OutputLog) bool {
        for (self.slots) |*slot| if (slot.open) {
            const stands = slot.cursor.load(.acquire);
            if (stands != nobody and stands < self.published.load(.monotonic)) return false;
        };
        return true;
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

    /// Pages wholly before a place go, for whoever reads a log that nobody else does.
    pub fn dropBefore(self: *OutputLog, place: Position) void {
        self.memory.acquire();
        defer self.memory.release();
        while (self.first < place / page_bytes) : (self.first += 1) self.memory.pool.give(self.held[@intCast(self.first % self.held.len)]);
    }

    fn free(self: *OutputLog) void {
        var least: Position = self.end;
        for (self.slots) |*slot| if (slot.open) {
            least = @min(least, slot.cursor.load(.acquire));
        };
        if (self.first >= least / page_bytes) return;
        self.memory.acquire();
        defer self.memory.release();
        while (self.first < least / page_bytes) : (self.first += 1) self.memory.pool.give(self.held[@intCast(self.first % self.held.len)]);
    }

    /// Pages up to a place. What is taken when memory runs out goes back, so nothing changes.
    fn hold(self: *OutputLog, after: Position) error{MemoryExhausted}!void {
        const have = std.math.divCeil(u64, self.end, page_bytes) catch unreachable;
        const want = std.math.divCeil(u64, after, page_bytes) catch unreachable;
        if (want <= have) return;
        self.memory.acquire();
        defer self.memory.release();
        if (want > self.limit or want - have > self.memory.pool.freeCount()) return error.MemoryExhausted;
        for (have..want) |number| self.held[number % self.held.len] = self.memory.pool.take() catch unreachable;
    }

    fn pageAt(self: *const OutputLog, at: Position) Pages.Page {
        return self.memory.pool.bytes(self.held[@intCast(at / page_bytes % self.held.len)]);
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
        return self.nextBefore(at, self.published.load(.acquire));
    }

    fn nextBefore(self: *const OutputLog, at: *Position, published: Position) ?Entry {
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
            // Recipients of its own lie between, unless it goes by some written before.
            const own = header.audience == (start + @sizeOf(Header)) % page_bytes;
            const bytes = start + @sizeOf(Header) + if (own) header.recipients * @sizeOf(Handle) else 0;
            at.* = bytes + header.length;
            const meta: Meta = .{ .protocol = header.protocol, .decoded = header.decoded, .pieces = header.pieces };
            return .{ .at = start, .recipients = self.recipientsAt(start - start % page_bytes + header.audience, header.recipients), .meta = meta, .bytes = .{ .log = self, .at = bytes, .length = header.length } };
        }
    }

    /// Whether a connection reads here.
    pub fn isOpen(self: *const OutputLog, handle: Handle) bool {
        const slot = &self.slots[handle.index];
        return slot.open and slot.generation == handle.generation and slot.cursor.load(.monotonic) != nobody;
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

fn metaOf(number: u32) Meta {
    return .{ .protocol = @intCast(700 + number % 5), .decoded = number % 3, .pieces = @truncate(number % 7) };
}

test "each connection is given exactly what is for it, in order, however far behind, and pages go" {
    for (0..4) |seed| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const connections = 6;
        var memory = try Memory.init(allocator, 64 * Pages.page_bytes);
        var log = try OutputLog.init(allocator, connections, &memory, 16 * Pages.page_bytes);
        // What another thread prepares, spliced in as each tick ends, less what was forgotten.
        var side = try OutputLog.initSide(allocator, &memory, 8 * Pages.page_bytes);
        var side_due: [connections]std.ArrayList(u32) = @splat(.empty);
        var spliced: usize = 0;
        var forgotten_count: usize = 0;
        var reused: usize = 0;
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
                const before = log.end;
                const packet = packetOf(number, buffer);
                try log.append(recipients[0..count], metaOf(number), packet);
                if (count > 0) reused += @intFromBool(log.end - before < @sizeOf(Header) + count * @sizeOf(Handle) + packet.len);
                number += 1;
            }
            for (0..random.uintLessThan(usize, 6)) |_| {
                var recipients: [connections]Handle = undefined;
                var count: usize = 0;
                for (&clients, 0..) |*client, index| if (client.open and random.boolean()) {
                    recipients[count] = .{ .index = @intCast(index), .generation = client.generation };
                    count += 1;
                };
                side.append(recipients[0..count], metaOf(number), packetOf(number, buffer)) catch |err| switch (err) {
                    error.MemoryExhausted => continue,
                };
                for (recipients[0..count]) |handle| try side_due[handle.index].append(allocator, number);
                number += 1;
            }
            if (random.uintLessThan(u8, 4) == 0) {
                const index = random.uintLessThan(u32, connections);
                side.forget(index);
                forgotten_count += side_due[index].items.len;
                side_due[index].clearRetainingCapacity();
            }
            spliced += @intFromBool(side.end != 0);
            log.splice(&side);
            try testing.expectEqual(@as(Position, 0), side.end);
            for (&clients, &side_due) |*client, *due| {
                try client.due.appendSlice(allocator, due.items);
                due.clearRetainingCapacity();
            }
            var cut: [connections]Handle = undefined;
            const gone = cut[0..log.finishTick(&cut)];
            // Those cut off come furthest behind first, and nobody who lags is left while room is short.
            for (gone, 0..) |handle, at| if (at > 0) try testing.expect(log.cursor(gone[at - 1]) <= log.cursor(handle));
            if (memory.pool.freeCount() + log.pending() < log.reserve) for (log.slots) |*slot| {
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
                        try testing.expectEqual(metaOf(expected), entry.meta);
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
        try testing.expect(memory.pool.pageCount() - memory.pool.freeCount() <= 1);
        try testing.expect(cuts > 0 and spanned > 20 and reused > 500 and spliced > 500 and forgotten_count > 100);
    }
}

test "a tick that adds more than there is memory for fails, and adds nothing by it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var memory = try Memory.init(arena.allocator(), 8 * Pages.page_bytes);
    var log = try OutputLog.init(arena.allocator(), 2, &memory, Pages.page_bytes);
    const handle: Handle = .{ .index = 1, .generation = 3 };
    log.open(handle);
    const packet = try arena.allocator().alloc(u8, 3 * Pages.page_bytes);
    @memset(packet, 7);
    try log.append(&.{handle}, .{}, packet);
    try log.append(&.{handle}, .{}, packet);
    const before = log.position();
    const free = memory.pool.freeCount();
    try testing.expectError(error.MemoryExhausted, log.append(&.{handle}, .{}, packet));
    try testing.expectEqual(before, log.position());
    try testing.expectEqual(free, memory.pool.freeCount());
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
    try log.append(&.{handle}, .{}, packet);
}

test "a thread reads what another sends, in order and whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var memory = try Memory.init(arena.allocator(), 32 * Pages.page_bytes);
    var log = try OutputLog.init(arena.allocator(), 1, &memory, 4 * Pages.page_bytes);
    const handle: Handle = .{ .index = 0, .generation = 1 };
    log.open(handle);
    const total = 20_000;
    const Reader = struct {
        log: *OutputLog,
        wrong: bool = false,

        fn run(self: *@This()) void {
            var at = self.log.cursor(.{ .index = 0, .generation = 1 });
            var expected: u32 = 0;
            var scratch: [256]u8 = @splat(0);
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
            // Room is made as the reader gets on: here the tick waits for it, and drops nothing.
            while (true) {
                log.append(&.{handle}, .{}, buffer[0..length]) catch {
                    _ = log.finishTick(&.{});
                    std.Thread.yield() catch {};
                    continue;
                };
                break;
            }
            number += 1;
            if (number == total) break;
        }
        _ = log.finishTick(&.{});
    }
    thread.join();
    try testing.expect(!reader.wrong);
}

test "logs of two threads draw on one memory, and neither sees the other's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var memory = try Memory.init(arena.allocator(), 24 * Pages.page_bytes);
    const Sender = struct {
        log: OutputLog,
        mark: u8,
        wrong: bool = false,
        exhausted: usize = 0,

        fn run(self: *@This()) void {
            const handle: Handle = .{ .index = 0, .generation = 1 };
            var packet: [5000]u8 = @splat(0);
            @memset(&packet, self.mark);
            for (0..20_000) |_| {
                self.log.append(&.{handle}, .{ .decoded = self.mark }, &packet) catch {
                    self.exhausted += 1;
                };
                _ = self.log.finishTick(&.{});
                var at = self.log.cursor(handle);
                while (self.log.next(&at)) |entry| {
                    var bytes = entry.bytes;
                    while (bytes.length > 0) for (bytes.next()) |byte| if (byte != self.mark or entry.meta.decoded != self.mark) {
                        self.wrong = true;
                    };
                    // Now and then it reads nothing for a while, so both have run short.
                    if (at % 11 == 3) break;
                }
                self.log.advance(handle, at);
            }
            self.log.letGo(handle);
            self.log.close(handle);
            _ = self.log.finishTick(&.{});
        }
    };
    var senders: [2]Sender = undefined;
    for (&senders, 1..) |*sender, mark| {
        sender.* = .{ .log = try .init(arena.allocator(), 1, &memory, Pages.page_bytes), .mark = @intCast(mark) };
        sender.log.open(.{ .index = 0, .generation = 1 });
    }
    const thread = try std.Thread.spawn(.{}, Sender.run, .{&senders[0]});
    senders[1].run();
    thread.join();
    for (senders) |sender| try testing.expect(!sender.wrong);
    try testing.expect(memory.pool.pageCount() - memory.pool.freeCount() <= 2);
}

test "a packet whose header begins the next page has its recipients there, whatever room was left" {
    for (0..24) |left| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var memory = try Memory.init(arena.allocator(), 8 * Pages.page_bytes);
        var log = try OutputLog.init(arena.allocator(), 3, &memory, Pages.page_bytes);
        var handles: [3]Handle = undefined;
        for (&handles, 0..) |*handle, index| {
            handle.* = .{ .index = @intCast(index), .generation = 7 };
            log.open(handle.*);
        }
        const first = try arena.allocator().alloc(u8, Pages.page_bytes - 2 * @sizeOf(Header) - 2 * @sizeOf(Handle) - 8 - left * 8);
        @memset(first, 1);
        // Two go to two, the second by the recipients of the first, up to where so much is left.
        try log.append(handles[0..2], .{}, first);
        try log.append(handles[0..2], .{}, &.{ 2, 2 });
        const room = Pages.page_bytes - std.mem.alignForward(Position, log.end, 8);
        try testing.expectEqual(left * 8, room);
        try log.append(handles[0..2], .{}, &.{ 3, 3, 3 });
        try log.append(handles[1..3], .{}, &.{4});
        try log.append(handles[0..2], .{}, &.{5});
        _ = log.finishTick(&.{});
        var at = log.cursor(handles[0]);
        var scratch: [16]u8 = undefined;
        for ([_]struct { []const Handle, []const u8 }{ .{ handles[0..2], first }, .{ handles[0..2], &.{ 2, 2 } }, .{ handles[0..2], &.{ 3, 3, 3 } }, .{ handles[1..3], &.{4} }, .{ handles[0..2], &.{5} } }) |expected| {
            const entry = log.next(&at).?;
            try testing.expectEqualSlices(Handle, expected[0], entry.recipients);
            try testing.expectEqualSlices(u8, expected[1], entry.bytes.whole(&scratch));
        }
        try testing.expect(log.next(&at) == null and at == log.end);
    }
}
