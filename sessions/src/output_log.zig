//! Everything the tick sends, in the order it was sent: packets and chunks one after another in
//! pages, and apart from them, for each share of the connections, lists of whom each is for. The
//! tick appends and hands over what it appended at its end. Each share's network thread turns its
//! lists, many at once, into what each of its connections is given, so it looks at a connection once
//! for all it gets and not once for each packet.
//!
//! Sending never fails and nothing is dropped. A client that does not read falls behind, as in
//! vanilla: its thread keeps what it is owed (`owed.zig`), and the log its pages from the oldest of
//! that. When memory runs short as a tick ends, the connection furthest behind is cut off, then the
//! next. What one tick alone may add is bounded by the memory kept free for it: more fails the tick.
//!
//! Pages of lists go once their share turned them. Several logs may draw on one memory, as those of
//! worlds that tick on threads of their own.

const std = @import("std");
const system = @import("system");
const parcel = @import("parcel.zig");

const assert = std.debug.assert;
const Chunk = parcel.Chunk;
const Shares = parcel.Shares;

pub const Pages = system.Pages(64 * 1024);
const page_bytes = Pages.page_bytes;

/// A place in the log. Places only rise, so a later one is later sent.
pub const Position = u64;
/// A place within what the log can hold, which names it in four bytes.
pub const Short = u32;
const unit = 8;
/// Pages a short place tells apart.
const pages_max = (1 << 32) * unit / page_bytes - 1;

/// Before each packet, on eight bytes: its length and how its bytes are framed.
const Header = extern struct {
    length: u32,
    protocol: i32,
    decoded: u32,
    pieces: u16,
    kind: Kind,
    padding: u8 = 0,
};

pub const Kind = enum(u8) {
    packet,
    /// What stitching reads, in one page.
    chunk,
};

/// The least a packet takes.
pub const packet_bytes_min = std.mem.alignForward(usize, @sizeOf(Header) + 1, unit);

/// Before the slots a packet is for. None of them ends what a page has.
const ListHeader = extern struct { place: Short, count: u32 };

fn listBytes(count: usize) usize {
    return std.mem.alignForward(usize, @sizeOf(ListHeader) + count * @sizeOf(u16), @alignOf(ListHeader));
}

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

    pub fn acquire(self: *Memory) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    pub fn release(self: *Memory) void {
        self.lock.store(false, .release);
    }

    fn freeCount(self: *Memory) usize {
        self.acquire();
        defer self.release();
        return self.pool.freeCount();
    }
};

/// What is sent at once: how much, for how many in all, each counted for everything it is for, and
/// the packets' bytes.
pub const Content = struct { packets: usize = 0, chunks: usize = 0, recipients: usize, bytes: usize = 0 };

/// Pages that takes at the most.
pub fn pagesFor(content: Content, connections: usize, shares: usize) usize {
    // What lies in one page leaves less than itself where the page before ends.
    const chunk = @sizeOf(Header) + @sizeOf(Chunk);
    const bytes = content.chunks * chunk + content.packets * (@sizeOf(Header) + unit - 1) + content.bytes;
    const lists = @min((content.chunks + content.packets) * shares, content.recipients) * listBytes(1) + content.recipients * @sizeOf(u16);
    return bytes / (page_bytes - chunk) + 1 + lists / (page_bytes - listBytes(connections)) + shares;
}

/// Pages the largest packet takes, for everyone.
fn reservePages(connections: usize, packet_max: usize, shares: usize) usize {
    return pagesFor(.{ .packets = 1, .recipients = connections, .bytes = packet_max }, connections, shares);
}

/// Memory for the logs of so many connections: a largest packet for every connection to be behind
/// by, and what each log keeps free for its next tick, see `OutputLog.tickRoom`.
pub fn memoryBytes(connections: usize, packet_max: usize, shares: usize, logs: usize) usize {
    return (connections + 3 * logs) * reservePages(connections, packet_max, shares) * page_bytes;
}

/// What frames are guaranteed of the pages of the process: the largest taken at once, and a page a
/// connection, so the nearest column of each can be on its way whatever else takes memory.
///
/// How many are held is not reserved, as everyone who gets a column shares its frame:
///     min(sum over connections of min((2 r + 1)^2, asked ahead + 10 unanswered ticks * columns a tick),
///         columns in all views together)
/// With everyone apart the first decides, and in a crowd the second, one view however many stand
/// in it. The pages lend what is free, and once they do not, fewer columns are asked for.
pub fn frameBytes(connections: usize, largest: usize) usize {
    return (connections + parcel.Blocks.pagesFor(largest)) * page_bytes;
}

/// Bytes one after another in pages. Places only rise, and pages go from the front.
const Stream = struct {
    memory: *Memory,
    /// The pages held, a ring by number, a power of two long: every place is looked up in it.
    held: []u32,
    /// The first page not freed and the first not taken, by number, and where the next bytes go.
    first: u64 = 0,
    taken: u64 = 0,
    end: Position = 0,

    /// Where so many bytes lie in one page, at a place or in the page after.
    fn fit(at: Position, length: usize) Position {
        const room = page_bytes - at % page_bytes;
        return if (length > room) at + room else at;
    }

    /// Pages to take for the bytes before a place, or none if they would be more than it holds.
    fn lacks(self: *const Stream, before: Position) ?usize {
        const want = std.math.divCeil(u64, before, page_bytes) catch unreachable;
        if (want - self.first > @min(self.held.len, pages_max)) return null;
        return @intCast(want -| self.taken);
    }

    /// With the memory acquired, which has them.
    fn take(self: *Stream, count: usize) void {
        for (0..count) |_| {
            self.held[self.index(self.taken)] = self.memory.pool.take() catch unreachable;
            self.taken += 1;
        }
    }

    /// Pages wholly before a place go.
    fn drop(self: *Stream, place: Position) void {
        if (self.first >= place / page_bytes) return;
        self.memory.acquire();
        defer self.memory.release();
        while (self.first < place / page_bytes) : (self.first += 1) self.memory.pool.give(self.held[self.index(self.first)]);
    }

    fn index(self: *const Stream, page: u64) usize {
        return @intCast(page & (self.held.len - 1));
    }

    /// The bytes from a place on, as many of `length` as lie in its page.
    fn part(self: *const Stream, at: Position, length: usize) []u8 {
        const offset: usize = @intCast(at % page_bytes);
        return self.memory.pool.bytes(self.held[self.index(at / page_bytes)])[offset..][0..@min(length, page_bytes - offset)];
    }

    /// A value that lies in one page.
    fn value(self: *const Stream, comptime T: type, place: Position) *T {
        return @ptrCast(@alignCast(self.part(place, @sizeOf(T)).ptr));
    }
};

pub const Entry = struct {
    kind: Kind,
    meta: Meta,
    bytes: Bytes,

    pub fn chunk(self: Entry) *const Chunk {
        assert(self.kind == .chunk and self.bytes.length == @sizeOf(Chunk));
        return self.bytes.stream.value(Chunk, self.bytes.at);
    }
};

/// A packet's bytes, in as many parts as it spans pages.
pub const Bytes = struct {
    stream: *const Stream,
    at: Position,
    length: usize,

    /// The next part, empty once there is none.
    pub fn next(self: *Bytes) []const u8 {
        const part = self.stream.part(self.at, self.length);
        self.at += part.len;
        self.length -= part.len;
        return part;
    }

    /// In one piece, where they lie if one page holds them, else in `scratch`.
    pub fn whole(self: Bytes, scratch: []u8) []const u8 {
        const first = self.stream.part(self.at, self.length);
        return if (first.len == self.length) first else self.copy(scratch);
    }

    pub fn copy(self: Bytes, into: []u8) []u8 {
        var rest = self;
        var done: usize = 0;
        while (rest.length > 0) {
            const part = rest.next();
            @memcpy(into[done..][0..part.len], part);
            done += part.len;
        }
        return into[0..done];
    }
};

pub const OutputLog = struct {
    const nobody = std.math.maxInt(Position);

    /// Its connection's thread opens and closes it, under whatever guards the log.
    const Slot = struct {
        generation: u32 = 0,
        open: bool = false,
        /// Cut off by the tick, whose it is: its thread closes it when it next looks.
        cut: bool = false,
        /// Where it opened: what is before was for whoever had the slot then.
        opened: Position = 0,
        /// The oldest packet it is owed, `nobody` with none. Its thread's, read by the tick.
        owed: std.atomic.Value(Position) = .init(nobody),
    };

    /// For one share, whom packets are for.
    const Lists = struct {
        stream: Stream,
        published: std.atomic.Value(Position) = .init(0),
        /// Its thread's: how far it read them, and the packet up to which everyone was given or is
        /// owed what is theirs.
        read: std.atomic.Value(Position) = .init(0),
        turned: std.atomic.Value(Position) = .init(0),
    };

    memory: *Memory,
    stream: Stream,
    lists: []Lists,
    shares: Shares,
    slots: []Slot,
    /// How far the packets may be read. Stored after how far the lists may.
    published: std.atomic.Value(Position) = .init(0),
    /// Pages the largest packet takes, and that packet.
    reserve: usize,
    packet_max: usize,
    /// Where the frames chunks name lie, in pages of another memory: nobody is cut off for them. And
    /// the most taken at once.
    frames: parcel.Blocks,
    frames_max: usize,

    /// A log for connections in shares, none of whose packets is longer than `packet_max`.
    pub fn init(allocator: std.mem.Allocator, shares: Shares, memory: *Memory, frame_memory: *Memory, packet_max: usize, frames_max: usize) !OutputLog {
        const connections = shares.count * shares.slots;
        const pages = memory.pool.pageCount();
        // Half a page for a list at the most, so its pages are half filled at the least.
        if (connections == 0 or connections > std.math.maxInt(u16) + 1 or listBytes(connections) > page_bytes / 2) return error.InvalidConfiguration;
        const reserve = reservePages(connections, packet_max, shares.count);
        if (pages <= reserve) return error.InvalidConfiguration;
        const ring = try std.math.ceilPowerOfTwo(usize, @min(pages, pages_max));
        const slots = try allocator.alloc(Slot, connections);
        for (slots) |*slot| slot.* = .{};
        const lists = try allocator.alloc(Lists, shares.count);
        for (lists) |*each| each.* = .{ .stream = .{ .memory = memory, .held = try allocator.alloc(u32, ring) } };
        return .{
            .memory = memory,
            .stream = .{ .memory = memory, .held = try allocator.alloc(u32, ring) },
            .lists = lists,
            .shares = shares,
            .slots = slots,
            .reserve = reserve,
            .packet_max = packet_max,
            .frames = try .init(allocator, frame_memory),
            .frames_max = frames_max,
        };
    }

    /// A connection is given what is sent from here on.
    pub fn open(self: *OutputLog, index: usize, generation: u32) void {
        const slot = &self.slots[index];
        assert(!slot.open);
        slot.* = .{ .generation = generation, .open = true, .opened = self.stream.end };
    }

    /// A connection is given nothing more, and what it was owed is nobody's.
    pub fn close(self: *OutputLog, index: usize, generation: u32) void {
        const slot = &self.slots[index];
        if (!slot.open or slot.generation != generation) return;
        slot.open = false;
        slot.owed.store(nobody, .release);
    }

    /// The tick. Where what is sent next will be, which a later answer to it is told from.
    pub fn position(self: *const OutputLog) Position {
        return self.stream.end;
    }

    /// The tick. A packet for the connections in slots, each once.
    pub fn append(self: *OutputLog, slots: []const u16, meta: Meta, packet: []const u8) error{MemoryExhausted}!void {
        assert(packet.len > 0 and packet.len <= self.packet_max);
        _ = try self.enter(.packet, slots, meta, packet);
    }

    /// The tick. A chunk whose frame lies in a block, which stays until everyone was given it.
    pub fn appendChunk(self: *OutputLog, slots: []const u16, chunk: *const Chunk, block: *parcel.Block) error{MemoryExhausted}!void {
        assert(block.held);
        block.entry = try self.enter(.chunk, slots, .{}, std.mem.asBytes(chunk));
    }

    fn enter(self: *OutputLog, kind: Kind, slots: []const u16, meta: Meta, packet: []const u8) error{MemoryExhausted}!Position {
        assert(slots.len > 0);
        const start = Stream.fit(std.mem.alignForward(Position, self.stream.end, unit), @sizeOf(Header) + if (kind == .chunk) packet.len else 0);
        const bytes = start + @sizeOf(Header);
        try self.hold(bytes + packet.len, listBytes(slots.len));
        self.stream.value(Header, start).* = .{ .length = @intCast(packet.len), .protocol = meta.protocol, .decoded = meta.decoded, .pieces = meta.pieces, .kind = kind };
        var done: usize = 0;
        while (done < packet.len) {
            const into = self.stream.part(bytes + done, packet.len - done);
            @memcpy(into, packet[done..][0..into.len]);
            done += into.len;
        }
        self.stream.end = bytes + packet.len;
        for (self.lists, 0..) |*lists, share| list(&lists.stream, @truncate(start / unit), slots, @intCast(self.shares.first(share)), self.shares.slots);
        return start;
    }

    /// Of the slots those of a share, in its lists.
    fn list(stream: *Stream, place: Short, slots: []const u16, first: u32, count: usize) void {
        const start = Stream.fit(stream.end, listBytes(slots.len));
        const into: [*]u16 = @ptrCast(@alignCast(stream.part(start + @sizeOf(ListHeader), slots.len * @sizeOf(u16)).ptr));
        var kept: u32 = 0;
        for (slots) |slot| {
            into[kept] = slot;
            kept += @intFromBool(@as(u32, slot) -% first < count);
        }
        if (kept == 0) return;
        if (start != stream.end and start - stream.end >= @sizeOf(ListHeader)) stream.value(ListHeader, stream.end).count = 0;
        stream.value(ListHeader, start).* = .{ .place = place, .count = kept };
        stream.end = start + listBytes(kept);
    }

    /// Pages for the packets before a place and one more list of each share. All or none.
    fn hold(self: *OutputLog, before: Position, list_bytes: usize) error{MemoryExhausted}!void {
        var lacks: [1 + Shares.count_max]usize = @splat(0);
        lacks[0] = self.stream.lacks(before) orelse return error.MemoryExhausted;
        var count = lacks[0];
        for (self.lists, lacks[1..][0..self.lists.len]) |*lists, *lack| {
            lack.* = lists.stream.lacks(Stream.fit(lists.stream.end, list_bytes) + list_bytes) orelse return error.MemoryExhausted;
            count += lack.*;
        }
        if (count == 0) return;
        self.memory.acquire();
        defer self.memory.release();
        if (count > self.memory.pool.freeCount()) return error.MemoryExhausted;
        self.stream.take(lacks[0]);
        for (self.lists, lacks[1..][0..self.lists.len]) |*lists, lack| lists.stream.take(lack);
    }

    /// Whether a tick may always send that much at once.
    pub fn fits(self: *const OutputLog, content: Content) bool {
        return pagesFor(content, self.slots.len, self.lists.len) <= self.reserve;
    }

    /// Whether there is room for that much now, beside what the tick sends after it. It fills up as
    /// a tick sends more before than is kept for it, and the end of the tick makes room again.
    pub fn hasRoom(self: *OutputLog, content: Content) bool {
        const pages = pagesFor(content, self.slots.len, self.lists.len) + self.reserve;
        if (self.room() >= pages) return true;
        self.free();
        return self.room() >= pages;
    }

    /// Pages there is room for: free ones, and as many as short places tell apart.
    fn room(self: *const OutputLog) usize {
        return @min(self.memory.freeCount(), @min(self.stream.held.len, pages_max) - @as(usize, @intCast(self.stream.taken - self.stream.first)));
    }

    /// What was appended so far may be read, as by whoever sends between ticks.
    pub fn publish(self: *OutputLog) void {
        for (self.lists) |*lists| lists.published.store(lists.stream.end, .release);
        self.published.store(self.stream.end, .release);
    }

    /// Pages free as a tick begins: for the most it sends at once, and as much for what it sends
    /// before that and after.
    fn tickRoom(self: *const OutputLog) usize {
        return 3 * self.reserve;
    }

    /// The tick's end: what it appended may be read, and what everyone was given goes. Slots to be
    /// cut off, so that the next tick has its room, are put in `cut`, the furthest behind first, and
    /// how many. Their pages go once their thread has closed them.
    pub fn finishTick(self: *OutputLog, cut: []u16) usize {
        self.publish();
        self.free();
        var count: usize = 0;
        // Cut off already, a connection holds pages only until its thread looks.
        while (self.room() + self.pending() < self.tickRoom() and count < cut.len) {
            const turned = self.turnedTo();
            var worst: ?usize = null;
            var least: Position = nobody;
            for (self.slots, 0..) |*slot, at| {
                if (!slot.open or slot.cut or slot.owed.load(.acquire) >= least) continue;
                least = slot.owed.load(.acquire);
                worst = at;
            }
            const found = worst orelse break;
            // One in the page read last holds nothing that could go.
            if (least / page_bytes >= turned / page_bytes) break;
            self.slots[found].cut = true;
            cut[count] = @intCast(found);
            count += 1;
        }
        return count;
    }

    /// Whether everyone was given everything published for them.
    pub fn drained(self: *const OutputLog) bool {
        for (self.slots, 0..) |*slot, at| {
            if (slot.open and self.standsAt(at) < self.published.load(.monotonic)) return false;
        }
        return true;
    }

    /// Up to where every share turned what is sent.
    fn turnedTo(self: *const OutputLog) Position {
        var least = self.stream.end;
        for (self.lists) |*lists| least = @min(least, lists.turned.load(.acquire));
        return least;
    }

    /// The oldest packet someone is still to be given, of those not cut off alone if `kept`. What a
    /// share turned is read before what its connections are owed, which it says first.
    fn oldest(self: *const OutputLog, kept: bool) Position {
        var least = self.turnedTo();
        for (self.slots) |*slot| {
            if (slot.open and !(kept and slot.cut)) least = @min(least, slot.owed.load(.acquire));
        }
        return least;
    }

    /// Pages that go once those cut off are closed.
    fn pending(self: *const OutputLog) usize {
        return @intCast(self.oldest(true) / page_bytes -| self.stream.first);
    }

    pub fn free(self: *OutputLog) void {
        const least = self.oldest(false);
        self.frames.free(least);
        self.stream.drop(least);
        for (self.lists) |*lists| lists.stream.drop(lists.read.load(.acquire));
    }

    /// Room for frames chunks will name, or none when their memory has no more: whoever asks takes
    /// fewer, and more once some were sent.
    pub fn takeFrames(self: *OutputLog, bytes: usize) ?*parcel.Block {
        // The memory is sized by the largest there is.
        assert(bytes <= self.frames_max);
        if (self.frames.take(bytes)) |block| return block;
        // What the network was done with since the tick ended.
        self.free();
        return self.frames.take(bytes);
    }

    // The network threads'.

    /// How far a share may read its lists, and the packets those are of.
    pub const Reach = struct { lists: Position, packets: Position };

    pub fn reach(self: *const OutputLog, share: usize) Reach {
        // In this order: every list of a packet before the place read is then among those read.
        const packets = self.published.load(.acquire);
        return .{ .packets = packets, .lists = self.lists[share].published.load(.acquire) };
    }

    /// A packet and whom of a share it is for.
    pub const List = struct { at: Position, slots: []const u16 };

    /// The list at a place of a share's lists, and the place moved past it. Null at `until`.
    pub fn next(self: *const OutputLog, share: usize, at: *Position, until: Position) ?List {
        const stream = &self.lists[share].stream;
        while (at.* < until) {
            const rest = page_bytes - at.* % page_bytes;
            const header: ListHeader = if (rest < @sizeOf(ListHeader)) .{ .place = 0, .count = 0 } else stream.value(ListHeader, at.*).*;
            if (header.count == 0) {
                at.* += rest;
                continue;
            }
            const slots: [*]const u16 = @ptrCast(@alignCast(stream.part(at.* + @sizeOf(ListHeader), header.count * @sizeOf(u16)).ptr));
            at.* += listBytes(header.count);
            return .{ .at = self.placeOf(header.place), .slots = slots[0..header.count] };
        }
        return null;
    }

    pub fn entry(self: *const OutputLog, at: Position) Entry {
        const header = self.stream.value(Header, at).*;
        return .{
            .kind = header.kind,
            .meta = .{ .protocol = header.protocol, .decoded = header.decoded, .pieces = header.pieces },
            .bytes = .{ .stream = &self.stream, .at = at + @sizeOf(Header), .length = header.length },
        };
    }

    pub fn shortOf(at: Position) Short {
        assert(at % unit == 0);
        return @truncate(at / unit);
    }

    /// The place a short one names, before what is published.
    pub fn placeOf(self: *const OutputLog, short: Short) Position {
        const near = self.published.load(.monotonic) / unit;
        return (near - (@as(Short, @truncate(near)) -% short)) * unit;
    }

    /// Where the connection of a slot begins to be given anything, if there is one.
    pub fn openedAt(self: *const OutputLog, slot: usize) ?Position {
        return if (self.slots[slot].open) self.slots[slot].opened else null;
    }

    /// The oldest packet a connection is owed from now on. Of a packet just turned, told before
    /// `turn` says it was.
    pub fn owes(self: *OutputLog, slot: usize, oldest_owed: ?Position) void {
        self.slots[slot].owed.store(oldest_owed orelse nobody, .release);
    }

    /// A share read its lists that far: everyone was given what those are of, or is owed it.
    pub fn turn(self: *OutputLog, share: usize, to: Reach) void {
        const lists = &self.lists[share];
        assert(to.lists >= lists.read.load(.monotonic) and to.packets >= lists.turned.load(.monotonic));
        lists.read.store(to.lists, .release);
        lists.turned.store(to.packets, .release);
    }

    /// A connection was given everything for it before this place.
    pub fn standsAt(self: *const OutputLog, slot: usize) Position {
        const turned = self.lists[self.shares.of(slot)].turned.load(.acquire);
        return @min(turned, self.slots[slot].owed.load(.acquire));
    }
};

/// Lists of a share turned: for each of its connections, what those name it in, in order.
pub const Turned = struct {
    /// The first slot of the share turned last, and how many it has.
    first: usize = 0,
    count: usize = 0,
    /// By connection, where its references begin and where they end so far.
    starts: []u32,
    ends: []u32,
    references: []u32,

    /// For shares of so many slots at the most.
    pub fn init(allocator: std.mem.Allocator, slots: usize) !Turned {
        const starts = try allocator.alloc(u32, slots);
        errdefer allocator.free(starts);
        const ends = try allocator.alloc(u32, slots);
        errdefer allocator.free(ends);
        // As many as a page of lists names, and enough that looking at every connection is paid for.
        const most = @max(page_bytes / @sizeOf(u16), 16 * slots);
        return .{ .starts = starts, .ends = ends, .references = try allocator.alloc(u32, most) };
    }

    pub fn deinit(self: *Turned, allocator: std.mem.Allocator) void {
        allocator.free(self.references);
        allocator.free(self.ends);
        allocator.free(self.starts);
        self.* = undefined;
    }

    pub fn memoryBytes(self: *const Turned) usize {
        return (self.starts.len + self.ends.len + self.references.len) * @sizeOf(u32);
    }

    /// Room for what a share's lists from a place on name, as many as there are references for, and
    /// where those end. Each is then referred to in the same order, or left out.
    pub fn begin(self: *Turned, log: *const OutputLog, share: usize, from: Position, until: Position) Position {
        self.first = log.shares.first(share);
        self.count = log.shares.slots;
        @memset(self.starts[0..self.count], 0);
        var at = from;
        var count: usize = 0;
        const end = while (true) {
            const before = at;
            const found = log.next(share, &at, until) orelse break until;
            count += found.slots.len;
            if (count > self.references.len) break before;
            for (found.slots) |slot| self.starts[slot - self.first] += 1;
        };
        assert(end > from or from == until);
        var sum: u32 = 0;
        for (self.starts[0..self.count], self.ends[0..self.count]) |*start, *reaches| {
            const own = start.*;
            start.* = sum;
            reaches.* = sum;
            sum += own;
        }
        return end;
    }

    pub fn refer(self: *Turned, slots: []const u16, reference: u32) void {
        for (slots) |slot| {
            const end = &self.ends[slot - self.first];
            self.references[end.*] = reference;
            end.* += 1;
        }
    }

    pub fn of(self: *const Turned, slot: usize) []const u32 {
        return self.references[self.starts[slot - self.first]..self.ends[slot - self.first]];
    }
};

const testing = std.testing;

/// What each connection should be given, kept plainly, and what it is owed.
const Client = struct {
    generation: u32 = 0,
    open: bool = false,
    /// Read at all, or standing still.
    reading: bool = true,
    due: std.ArrayList(u32) = .empty,
    owed: std.ArrayList(Position) = .empty,
    given: usize = 0,
};

fn packetOf(number: u32, buffer: []u8) []u8 {
    // Some longer than a page, many short.
    const length = 4 + if (number % 37 == 5) @as(usize, number * 7919) % 200_000 else @as(usize, number * 31) % 900;
    std.mem.writeInt(u32, buffer[0..4], number, .little);
    for (buffer[4..length], 0..) |*byte, at| byte.* = @truncate(number +% at *% 13);
    return buffer[0..length];
}

/// Whether a packet is for a connection: half the time, or always and only when it is the one.
fn aimed(random: std.Random, only: ?usize, index: usize) bool {
    return if (only) |one| one == index else random.boolean();
}

fn metaOf(number: u32) Meta {
    return .{ .protocol = @intCast(700 + number % 5), .decoded = number % 3, .pieces = @truncate(number % 7) };
}

fn testChunk(frame: parcel.Span) Chunk {
    var chunk = std.mem.zeroes(Chunk);
    chunk.frame = frame;
    return chunk;
}

test "each connection is given exactly what is for it, in order, however far behind, and pages go" {
    for (0..4) |seed| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const connections = 6;
        const shares: Shares = .{ .count = 1 + seed % 3, .slots = connections / (1 + seed % 3) };
        var memory = try Memory.init(allocator, 64 * page_bytes);
        var frame_memory = try Memory.init(allocator, 512 * page_bytes);
        var log = try OutputLog.init(allocator, shares, &memory, &frame_memory, 256 * 1024, 256 * 1024);
        const turned = try allocator.alloc(Turned, shares.count);
        for (turned) |*each| {
            each.* = try .init(allocator, shares.slots);
            // Few at once, so what a tick sent is turned in several goes.
            each.references = each.references[0 .. shares.slots + 1];
        }
        var clients: [connections]Client = @splat(.{});
        const buffer = try allocator.alloc(u8, 256 * 1024);
        const scratch = try allocator.alloc(u8, 256 * 1024);
        const truth = try allocator.alloc(u8, 256 * 1024);
        var number: u32 = 0;
        var chunks: usize = 0;
        var refused: usize = 0;
        var cuts: usize = 0;
        var spanned: usize = 0;
        for (0..1500) |_| {
            for (&clients, 0..) |*client, index| {
                if (!client.open and random.uintLessThan(u8, 4) == 0) {
                    client.generation += 1;
                    client.open = true;
                    client.reading = random.uintLessThan(u8, 3) != 0;
                    client.due.clearRetainingCapacity();
                    client.owed.clearRetainingCapacity();
                    client.given = 0;
                    log.open(index, client.generation);
                } else if (client.open and random.uintLessThan(u8, 150) == 0) {
                    log.close(index, client.generation);
                    client.open = false;
                }
            }
            // Some ticks send to one connection alone.
            const only: ?usize = if (random.boolean()) random.uintLessThan(usize, connections) else null;
            for (0..random.uintLessThan(usize, 17)) |_| {
                var slots: [connections]u16 = undefined;
                var count: usize = 0;
                // In no order of theirs, and some who are not there.
                for (0..connections) |offset| if (aimed(random, only, (offset * 5 + 1) % connections)) {
                    slots[count] = @intCast((offset * 5 + 1) % connections);
                    count += 1;
                };
                if (count == 0) continue;
                const packet = packetOf(number, buffer);
                if (random.uintLessThan(u8, 3) != 0) {
                    try log.append(slots[0..count], metaOf(number), packet);
                } else {
                    const block = log.takeFrames(packet.len) orelse {
                        refused += 1;
                        continue;
                    };
                    try log.appendChunk(slots[0..count], &testChunk(log.frames.put(block, packet)), block);
                    log.frames.letGo(block);
                    chunks += 1;
                }
                for (slots[0..count]) |slot| if (clients[slot].open) try clients[slot].due.append(allocator, number);
                number += 1;
            }
            var cut: [connections]u16 = undefined;
            const gone = cut[0..log.finishTick(&cut)];
            // Those cut off come furthest behind first, and nobody who lags is left while room is short.
            for (gone, 0..) |slot, at| if (at > 0) try testing.expect(log.standsAt(gone[at - 1]) <= log.standsAt(slot));
            for (&clients, 0..) |*client, index| if (client.open and !log.slots[index].cut) {
                const stands = log.standsAt(index);
                for (gone) |slot| try testing.expect(log.standsAt(slot) <= stands);
                if (log.room() + log.pending() < log.tickRoom()) try testing.expect(stands / page_bytes >= log.turnedTo() / page_bytes);
            };
            for (gone) |slot| {
                cuts += 1;
                log.close(slot, clients[slot].generation);
                clients[slot].open = false;
            }
            // The network threads' turn, now and then late: each connection is owed its own, then
            // reads as far as it likes.
            for (turned, 0..) |*each, share| {
                if (random.uintLessThan(u8, 8) == 0) continue;
                const reach = log.reach(share);
                var at = log.lists[share].read.load(.monotonic);
                while (at != reach.lists) {
                    const end = each.begin(&log, share, at, reach.lists);
                    while (log.next(share, &at, end)) |found| each.refer(found.slots, OutputLog.shortOf(found.at));
                    try testing.expectEqual(end, at);
                    for (each.first..each.first + shares.slots) |slot| for (each.of(slot)) |short| {
                        const opened = log.openedAt(slot) orelse break;
                        if (log.placeOf(short) >= opened) try clients[slot].owed.append(allocator, log.placeOf(short));
                    };
                }
                for (each.first..each.first + shares.slots) |slot| {
                    const client = &clients[slot];
                    if (!client.open) continue;
                    if (client.owed.items.len > 0) log.owes(slot, client.owed.items[0]);
                }
                log.turn(share, reach);
            }
            for (&clients, 0..) |*client, index| {
                if (!client.open or !client.reading) continue;
                for (0..random.uintLessThan(usize, 60)) |_| {
                    if (client.owed.items.len == 0) break;
                    const entry = log.entry(client.owed.orderedRemove(0));
                    const expected = client.due.items[client.given];
                    const found = switch (entry.kind) {
                        .packet => entry.bytes.whole(scratch),
                        .chunk => log.frames.whole(entry.chunk().frame, scratch),
                    };
                    try testing.expectEqualSlices(u8, packetOf(expected, truth), found);
                    if (entry.kind == .packet) try testing.expectEqual(metaOf(expected), entry.meta);
                    spanned += @intFromBool(found.ptr == scratch.ptr);
                    client.given += 1;
                }
                log.owes(index, if (client.owed.items.len == 0) null else client.owed.items[0]);
            }
        }
        for (&clients, 0..) |*client, index| if (client.open) {
            if (log.lists[shares.of(index)].turned.load(.monotonic) == log.position()) try testing.expectEqual(client.due.items.len, client.given + client.owed.items.len);
            log.close(index, client.generation);
        };
        for (0..shares.count) |share| log.turn(share, log.reach(share));
        _ = log.finishTick(&.{});
        // The pages being written, and one taken ahead of each share's lists, are all that stays.
        try testing.expect(memory.pool.pageCount() - memory.pool.freeCount() <= 1 + 2 * shares.count);
        try testing.expectEqual(0, log.frames.count);
        errdefer std.debug.print("seed {d}: {d} cut off, {d} spanned, {d} chunks, {d} refused\n", .{ seed, cuts, spanned, chunks, refused });
        try testing.expect(cuts > 0 and spanned > 20 and chunks > 500 and refused < chunks);
    }
}

test "a tick that adds more than there is memory for fails, and adds nothing by it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var memory = try Memory.init(arena.allocator(), 8 * page_bytes);
    var log = try OutputLog.init(arena.allocator(), .{ .slots = 2 }, &memory, &memory, 3 * page_bytes, page_bytes);
    log.open(1, 3);
    const packet = try arena.allocator().alloc(u8, 3 * page_bytes);
    @memset(packet, 7);
    try log.append(&.{1}, .{}, packet);
    try log.append(&.{1}, .{}, packet);
    const before = log.position();
    const free = memory.pool.freeCount();
    try testing.expectError(error.MemoryExhausted, log.append(&.{1}, .{}, packet));
    try testing.expectEqual(before, log.position());
    try testing.expectEqual(free, memory.pool.freeCount());
    // What was sent is still whole, and once read there is room again.
    _ = log.finishTick(&.{});
    const reach = log.reach(0);
    var at: Position = 0;
    var seen: usize = 0;
    while (log.next(0, &at, reach.lists)) |found| {
        seen += 1;
        var bytes = log.entry(found.at).bytes;
        while (bytes.length > 0) for (bytes.next()) |byte| try testing.expectEqual(@as(u8, 7), byte);
    }
    try testing.expectEqual(@as(usize, 2), seen);
    log.turn(0, reach);
    _ = log.finishTick(&.{});
    try log.append(&.{1}, .{}, packet);
}

test "a thread reads what another sends, in order and whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var memory = try Memory.init(arena.allocator(), 32 * page_bytes);
    var log = try OutputLog.init(arena.allocator(), .{ .slots = 1 }, &memory, &memory, 256, page_bytes);
    log.open(0, 1);
    const total = 20_000;
    const Reader = struct {
        log: *OutputLog,
        wrong: bool = false,

        fn run(self: *@This()) void {
            var at: Position = 0;
            var expected: u32 = 0;
            var scratch: [256]u8 = @splat(0);
            while (expected < total) {
                const reach = self.log.reach(0);
                while (self.log.next(0, &at, reach.lists)) |found| {
                    const packet = self.log.entry(found.at).bytes.whole(&scratch);
                    if (std.mem.readInt(u32, packet[0..4], .little) != expected or packet.len != 4 + expected % 200) self.wrong = true;
                    for (packet[4..]) |byte| if (byte != @as(u8, @truncate(expected))) {
                        self.wrong = true;
                    };
                    expected += 1;
                }
                self.log.turn(0, reach);
                std.Thread.yield() catch {};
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
                log.append(&.{0}, .{}, buffer[0..length]) catch {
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
    var memory = try Memory.init(arena.allocator(), 24 * page_bytes);
    const Sender = struct {
        log: OutputLog,
        mark: u8,
        wrong: bool = false,

        fn run(self: *@This()) void {
            var packet: [5000]u8 = @splat(0);
            @memset(&packet, self.mark);
            for (0..20_000) |round| {
                self.log.append(&.{0}, .{ .decoded = self.mark }, &packet) catch {};
                _ = self.log.finishTick(&.{});
                // Now and then it reads nothing for a while, so both have run short.
                if (round % 200 < 60) continue;
                const reach = self.log.reach(0);
                var at = self.log.lists[0].read.load(.monotonic);
                while (self.log.next(0, &at, reach.lists)) |found| {
                    const entry = self.log.entry(found.at);
                    var bytes = entry.bytes;
                    while (bytes.length > 0) for (bytes.next()) |byte| if (byte != self.mark or entry.meta.decoded != self.mark) {
                        self.wrong = true;
                    };
                }
                self.log.turn(0, reach);
            }
            _ = self.log.finishTick(&.{});
        }
    };
    var senders: [2]Sender = undefined;
    for (&senders, 1..) |*sender, mark| {
        sender.* = .{ .log = try .init(arena.allocator(), .{ .slots = 1 }, &memory, &memory, 5000, page_bytes), .mark = @intCast(mark) };
        sender.log.open(0, 1);
    }
    const thread = try std.Thread.spawn(.{}, Sender.run, .{&senders[0]});
    senders[1].run();
    thread.join();
    for (senders) |sender| try testing.expect(!sender.wrong);
    try testing.expect(memory.pool.pageCount() - memory.pool.freeCount() <= 6);
}

test "the tick finds room for the most it sends at once after packets of its own, whoever is behind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const connections = 4;
    const reserve = reservePages(connections, 5 * page_bytes, 1);
    // What is kept free for a tick, and the pages being written: nothing to spare.
    var memory: Memory = try .init(allocator, (3 * reserve + 3) * page_bytes);
    var frame_memory: Memory = try .init(allocator, 2 * page_bytes);
    var log: OutputLog = try .init(allocator, .{ .slots = connections }, &memory, &frame_memory, 5 * page_bytes, page_bytes);
    // As many chunks for two as a tick may always send.
    var chunks: usize = 0;
    while (log.fits(.{ .chunks = chunks + 1, .recipients = 2 * (chunks + 1) })) chunks += 1;
    try testing.expect(chunks * (@sizeOf(Header) + @sizeOf(Chunk)) > 5 * page_bytes);
    const block = log.takeFrames(5).?;
    const chunk = testChunk(log.frames.put(block, "frame"));
    for (0..2) |slot| log.open(slot, 1);
    var readers: []const u16 = &.{ 0, 1 };
    var cut: [connections]u16 = undefined;
    for (0..40) |_| {
        try log.append(readers, .{}, &@as([1000]u8, @splat(1)));
        const content: Content = .{ .chunks = chunks, .recipients = 2 * chunks };
        try testing.expect(log.hasRoom(content));
        for (0..chunks) |_| try log.appendChunk(readers, &chunk, block);
        try log.append(readers, .{}, &@as([1000]u8, @splat(2)));
        // The second reads everything, the first nothing.
        const reach = log.reach(0);
        if (readers.len == 2 and log.standsAt(0) == log.lists[0].turned.load(.monotonic)) log.owes(0, 0);
        log.turn(0, reach);
        for (cut[0..log.finishTick(&cut)]) |slot| {
            try testing.expectEqual(0, slot);
            readers = &.{1};
            log.close(slot, 1);
        }
    }
    try testing.expectEqual(1, readers.len);
}

test "what is sent at once takes no more pages than were asked for, for one each or for everyone" {
    const connections = 4096;
    var slots: [connections]u16 = undefined;
    for (&slots, 0..) |*slot, at| slot.* = @intCast(at);
    for ([_]usize{ 1, 4, 16 }) |count| for ([_]usize{ 1, 64, connections }) |each| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var memory: Memory = try .init(arena.allocator(), 1024 * page_bytes);
        var log: OutputLog = try .init(arena.allocator(), .{ .count = count, .slots = connections / count }, &memory, &memory, 1000, page_bytes);
        const block = log.takeFrames(5).?;
        const chunk = testChunk(log.frames.put(block, "frame"));
        const rounds = 2 * connections / each;
        const before = memory.pool.freeCount();
        for (0..rounds) |round| {
            const to = slots[round * each % connections ..][0..each];
            try log.append(to, .{}, &@as([1000]u8, @splat(1)));
            try log.appendChunk(to, &chunk, block);
            try log.append(to, .{}, "end");
        }
        const pages = pagesFor(.{ .packets = 2 * rounds, .chunks = rounds, .recipients = 3 * rounds * each, .bytes = 1003 * rounds }, connections, count);
        try testing.expect(before - memory.pool.freeCount() <= pages);
    };
}

test "a chunk there is no memory for is not sent, and holds nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var memory: Memory = try .init(arena.allocator(), 8 * page_bytes);
    var frame_memory: Memory = try .init(arena.allocator(), 2 * page_bytes);
    var log: OutputLog = try .init(arena.allocator(), .{ .slots = 2 }, &memory, &frame_memory, 1000, page_bytes);
    log.open(1, 1);
    const block = log.takeFrames(5).?;
    const chunk = testChunk(log.frames.put(block, "frame"));
    while (true) log.append(&.{1}, .{}, &@as([1000]u8, @splat(1))) catch break;
    while (true) log.append(&.{1}, .{}, "x") catch break;
    const before = log.position();
    try testing.expectError(error.MemoryExhausted, log.appendChunk(&.{1}, &chunk, block));
    try testing.expectEqual(before, log.position());
    log.frames.letGo(block);
    log.free();
    try testing.expectEqual(0, log.frames.count);
}

test "frames come from the pages shared, as many as they are guaranteed at least, and nobody goes for them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var shared: Pages.Pool = try .init(allocator, 10 * page_bytes);
    var other: Pages.Pool = undefined;
    try other.begin(allocator, .{ .name = "other", .fixed = null, .shared = &shared, .guaranteed = 0 });
    var frame_memory: Memory = .{ .pool = undefined };
    try frame_memory.pool.begin(allocator, .{ .name = "frames", .fixed = null, .shared = &shared, .guaranteed = 4 * page_bytes });
    var memory: Memory = try .init(allocator, memoryBytes(2, 1000, 1, 1));
    var log: OutputLog = try .init(allocator, .{ .slots = 2 }, &memory, &frame_memory, 1000, page_bytes);
    log.open(0, 1);
    // Another owner takes all it can, and what is guaranteed stays.
    var taken: usize = 0;
    while (other.freeCount() != 0) : (taken += 1) _ = try other.take();
    try testing.expectEqual(6, taken);
    var cut: [2]u16 = undefined;
    var frames: [4]*parcel.Block = undefined;
    var first: parcel.Span = undefined;
    for (&frames, 0..) |*frame, at| {
        frame.* = log.takeFrames(5).?;
        const span = log.frames.put(frame.*, "frame");
        if (at == 0) first = span;
        log.frames.trim(frame.*);
    }
    try testing.expectEqual(null, log.takeFrames(5));
    try testing.expectEqual(0, log.finishTick(&cut));
    // A chunk names one of them: it stays until the slow one was given it, though let go of.
    try log.appendChunk(&.{0}, &testChunk(first), frames[0]);
    for (&frames) |frame| log.frames.letGo(frame);
    try testing.expectEqual(0, log.finishTick(&cut));
    try testing.expectEqual(1, log.frames.count);
    log.owes(0, frames[0].entry.?);
    log.turn(0, log.reach(0));
    try testing.expectEqual(0, log.finishTick(&cut));
    try testing.expectEqual(1, log.frames.count);
    log.owes(0, null);
    try testing.expectEqual(0, log.finishTick(&cut));
    try testing.expectEqual(0, log.frames.count);
    try testing.expectEqual(4, frame_memory.pool.freeCount());
}

test {
    _ = @import("owed.zig");
}
