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
//! Whom a packet is for is a bit for each connection, written before it in the same page, so it is
//! there as long as the packet is, and costs the same for one recipient as for all. Several logs may
//! draw on one memory, as those of worlds that tick on threads of their own.
//!
//! What is sent of chunks goes in parcels, in pages of the same memory (`parcel.zig`), and the log has
//! an entry for each, which is all that is written for it here.

const std = @import("std");
const system = @import("system");
const parcel = @import("parcel.zig");

const assert = std.debug.assert;

pub const Pages = system.Pages(64 * 1024);

/// A connection, as a packet is appended for it.
pub const Handle = extern struct { index: u32, generation: u32 };

/// A place in the log. Places only rise, so a later one is later sent.
pub const Position = u64;

/// Before each packet: its length and how its bytes are framed. Its audience follows, a bit for
/// each connection, then the packet.
const Header = extern struct {
    length: u32,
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

pub const Kind = enum(u8) {
    /// Filled up to the page's end, for whoever reads to pass by.
    skip,
    packet,
    /// What a pass chose, its bytes saying where each share reads on.
    parcel,
};

pub const Entry = struct {
    at: Position,
    /// A bit for each connection slot it is for. Whoever opened a slot after the packet was
    /// written reads from past it, so a slot's bit is for whoever reads there.
    audience: []const u64,
    meta: Meta,
    kind: Kind = .packet,
    /// The packet, in as many parts as it spans pages.
    bytes: Bytes,

    pub fn has(self: Entry, index: u32) bool {
        return self.audience[index / 64] >> @intCast(index % 64) & 1 != 0;
    }

    /// The slots it is for, in order.
    pub fn slots(self: Entry) Slots {
        return .{ .audience = self.audience, .bits = self.audience[0] };
    }

    pub const Slots = struct {
        audience: []const u64,
        word: usize = 0,
        bits: u64,

        pub fn next(self: *Slots) ?u32 {
            while (self.bits == 0) {
                self.word += 1;
                if (self.word == self.audience.len) return null;
                self.bits = self.audience[self.word];
            }
            const bit = @ctz(self.bits);
            self.bits &= self.bits - 1;
            return @intCast(self.word * 64 + bit);
        }
    };
};

/// The words of an audience for so many connections.
pub fn audienceWords(connections: usize) usize {
    return std.math.divCeil(usize, connections, 64) catch unreachable;
}

/// Memory one append may take: a header, an audience and the largest packet. It is kept free for
/// what one tick adds, and a log draws on that much for each connection it holds back besides.
pub fn reserveBytes(connections: usize, packet_max: usize) usize {
    const pages = std.math.divCeil(usize, @sizeOf(Header) + audienceWords(connections) * 8 + packet_max, Pages.page_bytes) catch unreachable;
    return pages * Pages.page_bytes;
}

/// Memory for the logs of so many connections: a largest packet for every connection to be behind
/// by, and what each log keeps free for its next tick, see `OutputLog.tickRoom`.
pub fn memoryBytes(connections: usize, packet_max: usize, parcel_bytes: usize, logs: usize) usize {
    const reserve = reserveBytes(connections, packet_max);
    return (connections + 2 * logs) * reserve + logs * parcel.Blocks.pagesFor(parcel_bytes) * Pages.page_bytes;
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
    return (connections + parcel.Blocks.pagesFor(largest)) * Pages.page_bytes;
}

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

pub const OutputLog = struct {
    /// What a connection's cursor says: where it stands, or that it reads no more.
    pub const nobody = std.math.maxInt(Position);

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
    /// For each page held, at its place in `held`: whom the packets whose headers lie in it are
    /// for, all together, where the last of them ends, and the page the two are of, `untagged`
    /// until a header is written in it. Whoever reads for one connection passes over a page with
    /// nothing for it at a glance, not packet by packet: a connection behind otherwise walks every
    /// packet for everyone else.
    summaries: []u64,
    ends: []std.atomic.Value(Position),
    tags: []std.atomic.Value(u64),
    slots: []Slot,
    /// The words of every packet's audience, a bit for each connection.
    words: usize,
    /// The first page not freed, by number, and where the next packet goes. The tick's.
    first: u64 = 0,
    end: Position = 0,
    /// Where the last packet begins.
    last: Position = 0,
    /// How far the network thread may read.
    published: std.atomic.Value(Position) = .init(0),
    /// Pages kept free for what the next tick may add.
    reserve: usize,
    /// Where the parcels its entries name lie, and pages kept free for the largest of them besides
    /// those for a tick, so a pass that found no room finds it a tick later.
    blocks: parcel.Blocks,
    parcel_reserve: usize = 0,
    /// Where the frames parcels name lie, in pages of another memory: nobody is cut off for them.
    frames: parcel.Blocks,
    /// Where whoever takes what is sent by hand stands, with no network thread to read it.
    hand: Position = nobody,
    /// The longest packet, which the reserve holds.
    packet_max: usize = std.math.maxInt(usize),

    const page_bytes = Pages.page_bytes;
    const untagged = std.math.maxInt(u64);

    /// A log for so many connections, none of whose packets is longer than `packet_max`.
    pub fn init(allocator: std.mem.Allocator, connections: usize, memory: *Memory, frame_memory: *Memory, packet_max: usize) !OutputLog {
        const pages = memory.pool.pageCount();
        if (connections == 0 or @sizeOf(Header) + audienceWords(connections) * 8 > page_bytes) return error.InvalidConfiguration;
        const kept = reserveBytes(connections, packet_max) / page_bytes;
        if (pages <= kept) return error.InvalidConfiguration;
        var self = try initPages(allocator, connections, memory, frame_memory, pages);
        self.slots = try allocator.alloc(Slot, connections);
        self.reserve = kept;
        self.packet_max = packet_max;
        for (self.slots) |*slot| slot.* = .{};
        return self;
    }

    fn initPages(allocator: std.mem.Allocator, connections: usize, memory: *Memory, frame_memory: *Memory, pages: usize) !OutputLog {
        const words = audienceWords(connections);
        const self: OutputLog = .{
            .memory = memory,
            .held = try allocator.alloc(u32, pages),
            .summaries = try allocator.alloc(u64, pages * words),
            .ends = try allocator.alloc(std.atomic.Value(Position), pages),
            .tags = try allocator.alloc(std.atomic.Value(u64), pages),
            .slots = &.{},
            .words = words,
            .reserve = 0,
            .blocks = try .init(allocator, memory),
            .frames = try .init(allocator, frame_memory),
        };
        for (self.tags) |*tag| tag.* = .init(untagged);
        return self;
    }

    fn summaryAt(self: *const OutputLog, place: usize) []u64 {
        return self.summaries[place * self.words ..][0..self.words];
    }

    /// The tick. A packet whose header is in a page, for an audience, and ending at a place, joins
    /// what the page's summary says: its first starts the summary anew.
    fn summarize(self: *OutputLog, page: u64, audience: []const u64, end: Position) void {
        const place: usize = @intCast(page % self.held.len);
        const begun = self.tags[place].load(.monotonic) == page;
        for (self.summaryAt(place), audience) |*word, bits| {
            const before = if (begun) @atomicLoad(u64, word, .monotonic) else 0;
            @atomicStore(u64, word, before | bits, .monotonic);
        }
        // Whoever reads an end reads the summary of every packet up to it.
        self.ends[place].store(end, .release);
        if (!begun) self.tags[place].store(page, .release);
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

    /// The tick. A packet for the connections, each once.
    pub fn append(self: *OutputLog, recipients: []const Handle, meta: Meta, packet: []const u8) error{MemoryExhausted}!void {
        return self.enter(.packet, .{ .handles = recipients }, meta, packet);
    }

    const Whom = union(enum) { handles: []const Handle, audience: []const u64 };

    fn enter(self: *OutputLog, kind: Kind, whom: Whom, meta: Meta, packet: []const u8) error{MemoryExhausted}!void {
        if (whom == .handles and whom.handles.len == 0) return;
        assert(packet.len <= std.math.maxInt(u32) and packet.len > 0 and packet.len <= self.packet_max);
        var start = std.mem.alignForward(Position, self.end, 8);
        // Whom it is for and what it is lie in one page, so both are read where they are, and the one
        // is there as long as the other.
        const lead = @sizeOf(Header) + self.words * 8;
        const room = page_bytes - start % page_bytes;
        const skipped = start;
        if (lead > room) start += room;
        const bytes = start + lead;
        try self.hold(bytes + packet.len);
        if (start != skipped and room >= @sizeOf(Header)) self.headerAt(skipped).* = .{ .length = 0, .protocol = 0, .decoded = 0, .pieces = 0, .kind = .skip };
        self.headerAt(start).* = .{ .length = @intCast(packet.len), .protocol = meta.protocol, .decoded = meta.decoded, .pieces = meta.pieces, .kind = kind };
        const audience = self.audienceAt(start);
        switch (whom) {
            .audience => |bits| @memcpy(audience, bits),
            .handles => |recipients| {
                @memset(audience, 0);
                for (recipients) |handle| {
                    assert(handle.index < self.words * 64 and audience[handle.index / 64] >> @intCast(handle.index % 64) & 1 == 0);
                    audience[handle.index / 64] |= @as(u64, 1) << @intCast(handle.index % 64);
                }
            },
        }
        var done: usize = 0;
        while (done < packet.len) {
            const into = self.part(bytes + done, packet.len - done);
            @memcpy(@constCast(into), packet[done..][0..into.len]);
            done += into.len;
        }
        self.summarize(start / page_bytes, audience, bytes + packet.len);
        self.last = start;
        self.end = bytes + packet.len;
    }

    /// What was appended so far may be read, as by whoever sends between ticks.
    pub fn publish(self: *OutputLog) void {
        self.published.store(self.end, .release);
    }

    /// Pages free as a tick begins: what it adds before its parcel, the largest parcel, and what is
    /// kept beside a parcel for what the tick adds after.
    fn tickRoom(self: *const OutputLog) usize {
        return 2 * self.reserve + self.parcel_reserve;
    }

    /// The tick's end: what it appended may be read, and what everyone has read goes. Connections
    /// to be cut off, so that the next tick has its room, are put in `cut`, the furthest behind
    /// first, and how many. Their pages go once the network thread has let go of them.
    pub fn finishTick(self: *OutputLog, cut: []Handle) usize {
        self.published.store(self.end, .release);
        self.free();
        var count: usize = 0;
        // Cut off already, a connection holds pages only until the network thread looks.
        while (self.memory.freeCount() + self.pending() < self.tickRoom() and count < cut.len) {
            var worst: ?usize = null;
            for (self.slots, 0..) |*slot, at| {
                if (!slot.open or slot.cut.load(.monotonic)) continue;
                const stands = slot.cursor.load(.acquire);
                if (stands == nobody) continue;
                if (worst == null or stands < self.slots[worst.?].cursor.load(.acquire)) worst = at;
            }
            const found = worst orelse break;
            // One in the page being written holds nothing that could go, but for parcels.
            const stands = self.slots[found].cursor.load(.acquire);
            if (stands / page_bytes >= self.end / page_bytes and !self.blocks.keeps(stands)) break;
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
        var least: Position = @min(self.end, self.hand);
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
        return @as(usize, @intCast(least / page_bytes - @min(self.first, least / page_bytes))) + self.blocks.pending(least);
    }

    /// Pages wholly before a place go, for whoever reads a log that nobody else does.
    pub fn dropBefore(self: *OutputLog, place: Position) void {
        self.blocks.free(place);
        self.frames.free(place);
        self.memory.acquire();
        defer self.memory.release();
        while (self.first < place / page_bytes) : (self.first += 1) self.memory.pool.give(self.held[@intCast(self.first % self.held.len)]);
    }

    fn free(self: *OutputLog) void {
        var least: Position = @min(self.end, self.hand);
        for (self.slots) |*slot| if (slot.open) {
            least = @min(least, slot.cursor.load(.acquire));
        };
        self.blocks.free(least);
        self.frames.free(least);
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
        if (want - have > self.memory.pool.freeCount()) return error.MemoryExhausted;
        for (have..want) |number| {
            self.held[number % self.held.len] = self.memory.pool.take() catch unreachable;
            // A page the bytes of a long packet fill has no header, nor a summary.
            self.tags[number % self.held.len].store(untagged, .monotonic);
        }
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

    /// The audience of the packet whose header is at a place, after it in its page.
    fn audienceAt(self: *const OutputLog, start: Position) []u64 {
        const bytes = self.pageAt(start)[@intCast(start % page_bytes + @sizeOf(Header))..][0 .. self.words * 8];
        return @alignCast(std.mem.bytesAsSlice(u64, bytes));
    }

    /// Room for a parcel of so many bytes. None while others hold it: what a tick may add is never
    /// lent. Whoever is refused asks again next tick, and the end of this one cuts off whoever is in
    /// the way.
    pub fn takeBlock(self: *OutputLog, bytes: usize) ?*parcel.Block {
        return self.takeFrom(&self.blocks, bytes, self.reserve);
    }

    /// Room for frames parcels will name, or none when their memory has no more: whoever asks takes
    /// fewer, and more once some were sent.
    pub fn takeFrames(self: *OutputLog, bytes: usize) ?*parcel.Block {
        return self.takeFrom(&self.frames, bytes, 0);
    }

    fn takeFrom(self: *OutputLog, blocks: *parcel.Blocks, bytes: usize, keep: usize) ?*parcel.Block {
        // The room is sized by the largest there is.
        assert(parcel.Blocks.pagesFor(bytes) <= self.parcel_reserve);
        if (blocks.take(bytes, keep)) |block| return block;
        // What the network was done with since the tick ended.
        self.free();
        return blocks.take(bytes, keep);
    }

    /// A parcel for the connections whose bits are set, whose chunks lie in the frames named. It
    /// follows what was sent so far. With no memory for its entry nothing of it is sent, as for a
    /// packet.
    pub fn appendParcel(self: *OutputLog, writer: *const parcel.Writer, names: []const *parcel.Block, audience: []const u64) error{MemoryExhausted}!void {
        assert(audience.len == self.words);
        try self.enter(.parcel, .{ .audience = audience }, .{}, std.mem.sliceAsBytes(&writer.firsts));
        writer.block.entry = self.last;
        for (names) |named| {
            assert(named.held);
            named.entry = self.last;
        }
    }

    // The network thread's.

    /// What a parcel holds for one share, in order.
    pub fn recordsOf(self: *const OutputLog, entry: Entry, share: usize) parcel.Records {
        assert(entry.kind == .parcel);
        var scratch: [parcel.Shares.count_max * @sizeOf(parcel.Span)]u8 align(@alignOf(parcel.Span)) = undefined;
        const at = share * @sizeOf(parcel.Span);
        assert(at < entry.bytes.length);
        return self.blocks.records(std.mem.bytesToValue(parcel.Span, entry.bytes.whole(&scratch)[at..][0..@sizeOf(parcel.Span)]));
    }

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
            const bytes = start + @sizeOf(Header) + self.words * 8;
            at.* = bytes + header.length;
            const meta: Meta = .{ .protocol = header.protocol, .decoded = header.decoded, .pieces = header.pieces };
            return .{ .at = start, .audience = self.audienceAt(start), .meta = meta, .kind = header.kind, .bytes = .{ .log = self, .at = bytes, .length = header.length } };
        }
    }

    /// The next packet before `until`, at most what is published, for a connection slot, and the
    /// place moved past it. Null once there is none, the place moved past what was not for it. A
    /// page with nothing for it is passed over by its summary.
    pub fn nextFor(self: *const OutputLog, at: *Position, index: u32, until: Position) ?Entry {
        assert(until <= self.published.load(.acquire) and index < self.words * 64);
        while (true) {
            const start = std.mem.alignForward(Position, at.*, 8);
            if (start >= until) return null;
            const page = start / page_bytes;
            const place: usize = @intCast(page % self.held.len);
            if (self.tags[place].load(.acquire) == page) {
                // Every packet up to the end read is in the summary read after it.
                const end = self.ends[place].load(.acquire);
                const word = @atomicLoad(u64, &self.summaryAt(place)[index / 64], .monotonic);
                if (end > start and end <= until and word >> @intCast(index % 64) & 1 == 0) {
                    at.* = end;
                    continue;
                }
            }
            const entry = self.nextBefore(at, until) orelse return null;
            if (entry.has(index)) return entry;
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

/// Whether a packet is for a connection: half the time, or always and only when it is the one.
fn aimed(random: std.Random, only: ?usize, index: usize) bool {
    return if (only) |one| one == index else random.boolean();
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
        var log = try OutputLog.init(allocator, connections, &memory, &memory, 256 * 1024);
        // Packets and parcels, one after another in any order, as a tick sends them.
        const room = parcel.Writer.bytesFor(.{ .packets = 1, .recipients = connections, .bytes = 256 * 1024 }, connections, 1);
        log.parcel_reserve = parcel.Blocks.pagesFor(room);
        var refused: usize = 0;
        var parcels: usize = 0;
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
            // Some ticks send to one connection alone, so that pages hold nothing for the rest.
            const only: ?usize = if (random.boolean()) random.uintLessThan(usize, connections) else null;
            for (0..random.uintLessThan(usize, 17)) |_| {
                var recipients: [connections]Handle = undefined;
                var count: usize = 0;
                for (&clients, 0..) |*client, index| if (client.open and aimed(random, only, index)) {
                    recipients[count] = .{ .index = @intCast(index), .generation = client.generation };
                    count += 1;
                };
                if (random.uintLessThan(u8, 3) != 0) {
                    for (recipients[0..count]) |handle| try clients[handle.index].due.append(allocator, number);
                    try log.append(recipients[0..count], metaOf(number), packetOf(number, buffer));
                    number += 1;
                    continue;
                }
                if (count == 0) continue;
                const block = log.takeBlock(room) orelse {
                    refused += 1;
                    continue;
                };
                var writer: parcel.Writer = .{ .blocks = &log.blocks, .block = block, .shares = .{ .slots = connections } };
                var slots: [connections]u16 = undefined;
                for (recipients[0..count], slots[0..count]) |handle, *slot| slot.* = @intCast(handle.index);
                writer.packet(packetOf(number, buffer), slots[0..count]);
                var bits: u64 = 0;
                for (slots[0..count]) |slot| bits |= @as(u64, 1) << @intCast(slot);
                try log.appendParcel(&writer, &.{}, &.{bits});
                log.blocks.letGo(block);
                for (recipients[0..count]) |handle| try clients[handle.index].due.append(allocator, number);
                parcels += 1;
                number += 1;
            }
            var cut: [connections]Handle = undefined;
            const gone = cut[0..log.finishTick(&cut)];
            // Those cut off come furthest behind first, and nobody who lags is left while room is short.
            for (gone, 0..) |handle, at| if (at > 0) try testing.expect(log.cursor(gone[at - 1]) <= log.cursor(handle));
            if (memory.pool.freeCount() + log.pending() < log.tickRoom()) for (log.slots) |*slot| {
                if (slot.open and !slot.cut.load(.monotonic)) try testing.expect(slot.cursor.load(.monotonic) / Pages.page_bytes >= log.end / Pages.page_bytes and !log.blocks.keeps(slot.cursor.load(.monotonic)));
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
                    const entry = (if (index % 2 == 0) log.next(&at) else log.nextFor(&at, handle.index, log.published.load(.acquire))) orelse break;
                    if (entry.kind == .parcel) {
                        var records = log.recordsOf(entry, 0);
                        while (records.next()) |record| {
                            if (!entry.has(handle.index) or std.mem.indexOfScalar(u16, record.recipients, @intCast(handle.index)) == null) continue;
                            try testing.expectEqualSlices(u8, packetOf(client.due.items[client.given], truth), log.blocks.whole(record.item.packet, scratch));
                            client.given += 1;
                        }
                    } else if (entry.has(handle.index)) {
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
            while (log.nextFor(&at, handle.index, log.published.load(.acquire))) |_| client.given += 1;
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
        try testing.expect(cuts > 0 and spanned > 20 and parcels > 500 and refused < parcels);
    }
}

test "a tick that adds more than there is memory for fails, and adds nothing by it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var memory = try Memory.init(arena.allocator(), 8 * Pages.page_bytes);
    var log = try OutputLog.init(arena.allocator(), 2, &memory, &memory, 3 * Pages.page_bytes);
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
    var log = try OutputLog.init(arena.allocator(), 1, &memory, &memory, 256);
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
        sender.* = .{ .log = try .init(arena.allocator(), 1, &memory, &memory, 5000), .mark = @intCast(mark) };
        sender.log.open(.{ .index = 0, .generation = 1 });
    }
    const thread = try std.Thread.spawn(.{}, Sender.run, .{&senders[0]});
    senders[1].run();
    thread.join();
    for (senders) |sender| try testing.expect(!sender.wrong);
    try testing.expect(memory.pool.pageCount() - memory.pool.freeCount() <= 2);
}

test "a parcel is read in order with the packets about it, by each share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var memory: Memory = try .init(arena.allocator(), 32 * Pages.page_bytes);
    var log: OutputLog = try .init(arena.allocator(), 8, &memory, &memory, 1000);
    const room = parcel.Writer.bytesFor(.{ .packets = 2, .recipients = 16, .bytes = 8 }, 8, 2);
    log.parcel_reserve = parcel.Blocks.pagesFor(room);
    const both = [_]Handle{ .{ .index = 1, .generation = 1 }, .{ .index = 6, .generation = 1 } };
    for (both) |handle| log.open(handle);
    try log.append(&both, .{}, "before");
    const block = log.takeBlock(room).?;
    var writer: parcel.Writer = .{ .blocks = &log.blocks, .block = block, .shares = .{ .count = 2, .slots = 4 } };
    writer.packet("one", &.{ 1, 6 });
    writer.packet("two", &.{6});
    try log.appendParcel(&writer, &.{}, &.{0b100_0010});
    log.blocks.letGo(block);
    try log.append(&both, .{}, "after");
    log.publish();
    for ([_]usize{ 0, 1 }) |share| {
        var at: Position = 0;
        try testing.expectEqualStrings("before", log.next(&at).?.bytes.whole(&.{}));
        var records = log.recordsOf(log.next(&at).?, share);
        for (@as([]const []const u8, if (share == 0) &.{"one"} else &.{ "one", "two" })) |expected|
            try testing.expectEqualStrings(expected, log.blocks.whole(records.next().?.item.packet, &.{}));
        try testing.expectEqual(null, records.next());
        try testing.expectEqualStrings("after", log.next(&at).?.bytes.whole(&.{}));
        try testing.expectEqual(null, log.next(&at));
    }
}

test "a slow client in the way of the largest parcel holds the others up one tick at most" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const largest = 5 * Pages.page_bytes;
    // What is kept free for a tick, and the page being written: nothing to spare.
    const pages = 2 * reserveBytes(4, 1000) / Pages.page_bytes + 5 + 1;
    var memory: Memory = try .init(arena.allocator(), pages * Pages.page_bytes);
    var log: OutputLog = try .init(arena.allocator(), 4, &memory, &memory, 1000);
    log.parcel_reserve = 5;
    const slow: Handle = .{ .index = 0, .generation = 1 };
    const quick: Handle = .{ .index = 1, .generation = 1 };
    log.open(slow);
    log.open(quick);
    var cut: [4]Handle = undefined;
    // The slow one reads nothing, and all are sent parcels as large as there are, one after another.
    var refused_in_a_row: usize = 0;
    var sent: usize = 0;
    var slow_reads = true;
    for (0..40) |_| {
        if (log.takeBlock(largest)) |block| {
            refused_in_a_row = 0;
            sent += 1;
            var writer: parcel.Writer = .{ .blocks = &log.blocks, .block = block, .shares = .{ .slots = 4 } };
            for (0..4) |_| writer.packet(&@as([60_000]u8, @splat(3)), if (slow_reads) &.{ 0, 1 } else &.{1});
            try log.appendParcel(&writer, &.{}, if (slow_reads) &.{0b11} else &.{0b10});
            log.blocks.letGo(block);
        } else {
            refused_in_a_row += 1;
            try testing.expect(refused_in_a_row <= 1);
        }
        // The one that reads has all there was before the tick ends.
        log.publish();
        log.advance(quick, log.published.load(.monotonic));
        for (cut[0..log.finishTick(&cut)]) |handle| {
            // Never the one that reads.
            try testing.expectEqual(slow, handle);
            slow_reads = false;
            log.letGo(handle);
            log.close(handle);
        }
    }
    try testing.expect(!slow_reads and sent >= 38);
}

test "the tick finds room for its largest parcel after packets of its own, whoever is behind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const largest = 5 * Pages.page_bytes;
    const pages = 2 * reserveBytes(4, 1000) / Pages.page_bytes + 5 + 1;
    var memory: Memory = try .init(arena.allocator(), pages * Pages.page_bytes);
    var log: OutputLog = try .init(arena.allocator(), 4, &memory, &memory, 1000);
    log.parcel_reserve = 5;
    const both = [_]Handle{ .{ .index = 0, .generation = 1 }, .{ .index = 1, .generation = 1 } };
    for (both) |handle| log.open(handle);
    var cut: [4]Handle = undefined;
    var readers: []const Handle = &both;
    for (0..40) |_| {
        try log.append(readers, .{}, &@as([1000]u8, @splat(1)));
        const block = log.takeBlock(largest).?;
        var writer: parcel.Writer = .{ .blocks = &log.blocks, .block = block, .shares = .{ .slots = 4 } };
        for (0..4) |_| writer.packet(&@as([60_000]u8, @splat(3)), if (readers.len == 2) &.{ 0, 1 } else &.{1});
        try log.appendParcel(&writer, &.{}, if (readers.len == 2) &.{0b11} else &.{0b10});
        log.blocks.letGo(block);
        try log.append(readers, .{}, &@as([1000]u8, @splat(2)));
        // The second reads everything, the first nothing.
        log.publish();
        log.advance(both[1], log.published.load(.monotonic));
        for (cut[0..log.finishTick(&cut)]) |handle| {
            try testing.expectEqual(both[0], handle);
            readers = both[1..];
            log.letGo(handle);
            log.close(handle);
        }
    }
    try testing.expectEqual(1, readers.len);
}

test "a parcel there is no memory to enter is not sent, and holds nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var memory: Memory = try .init(arena.allocator(), 8 * Pages.page_bytes);
    var log: OutputLog = try .init(arena.allocator(), 2, &memory, &memory, 1000);
    log.parcel_reserve = 1;
    const handle: Handle = .{ .index = 1, .generation = 1 };
    log.open(handle);
    const frame = log.takeFrames(5).?;
    _ = log.frames.put(frame, "frame");
    const block = log.takeBlock(1000).?;
    var writer: parcel.Writer = .{ .blocks = &log.blocks, .block = block, .shares = .{ .slots = 2 } };
    writer.packet("lost", &.{1});
    while (true) log.append(&.{handle}, .{}, "x") catch break;
    const before = log.position();
    try testing.expectError(error.MemoryExhausted, log.appendParcel(&writer, &.{frame}, &.{0b10}));
    try testing.expectEqual(before, log.position());
    log.blocks.letGo(block);
    log.frames.letGo(frame);
    log.free();
    try testing.expectEqual(0, log.blocks.count + log.frames.count);
}

test "frames come from the pages shared, as many as they are guaranteed at least, and nobody goes for them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var shared: Pages.Pool = try .init(allocator, 10 * Pages.page_bytes);
    var other: Pages.Pool = undefined;
    try other.begin(allocator, .{ .name = "other", .fixed = null, .shared = &shared, .guaranteed = 0 });
    var frame_memory: Memory = .{ .pool = undefined };
    try frame_memory.pool.begin(allocator, .{ .name = "frames", .fixed = null, .shared = &shared, .guaranteed = 4 * Pages.page_bytes });
    var memory: Memory = try .init(allocator, (2 + 2 * 1 + 1) * Pages.page_bytes);
    var log: OutputLog = try .init(allocator, 2, &memory, &frame_memory, 1000);
    log.parcel_reserve = 1;
    const slow: Handle = .{ .index = 0, .generation = 1 };
    log.open(slow);
    // Another owner takes all it can, and what is guaranteed stays.
    var taken: usize = 0;
    while (other.freeCount() != 0) : (taken += 1) _ = try other.take();
    try testing.expectEqual(6, taken);
    var cut: [2]Handle = undefined;
    var frames: [4]*parcel.Block = undefined;
    for (&frames) |*frame| {
        frame.* = log.takeFrames(5).?;
        _ = log.frames.put(frame.*, "frame");
        log.frames.trim(frame.*);
    }
    try testing.expectEqual(null, log.takeFrames(5));
    try testing.expectEqual(0, log.finishTick(&cut));
    // A parcel names one of them: it stays until the slow one has read it, though let go of.
    const block = log.takeBlock(1000).?;
    var writer: parcel.Writer = .{ .blocks = &log.blocks, .block = block, .shares = .{ .slots = 2 } };
    writer.packet("read", &.{0});
    try log.appendParcel(&writer, frames[0..1], &.{0b01});
    log.blocks.letGo(block);
    for (&frames) |frame| log.frames.letGo(frame);
    try testing.expectEqual(0, log.finishTick(&cut));
    try testing.expectEqual(1, log.frames.count);
    log.advance(slow, log.published.load(.monotonic));
    try testing.expectEqual(0, log.finishTick(&cut));
    try testing.expectEqual(0, log.frames.count);
    try testing.expectEqual(4, frame_memory.pool.freeCount());
}
