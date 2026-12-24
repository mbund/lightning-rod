//! What is sent of chunks: a parcel, everything one pass chose, in the order it goes out. The network
//! stitches it, so it holds all that stitching reads. The output log has one entry a parcel, which
//! says whom it is for and where each share of the connections begins to read.
//!
//! Its bytes lie in blocks, pages of the output memory that go together. A frame's block may be named
//! by parcels of several ticks. A block goes once whoever filled it let go and every connection is
//! past the last entry that names it, so nothing is counted and nobody says it is done.

const std = @import("std");
const system = @import("system");
const output_log = @import("output_log.zig");

const assert = std.debug.assert;
const Reserved = system.Reserved;
const Memory = output_log.Memory;
const Pages = output_log.Pages;
const Position = output_log.Position;
const page_bytes = Pages.page_bytes;

/// Bytes in a block, over as many of its pages as they take.
pub const Span = extern struct {
    page: u32 = 0,
    offset: u32 = 0,
    length: u32 = 0,
};

/// A column for some players, as it was chosen: nothing here is looked up again.
pub const Chunk = extern struct {
    world: u32,
    x: i32,
    z: i32,
    protocol: i32,
    /// The biome of sections that show none.
    biome: u16,
    /// The biomes about it are not looked at, as where nothing is hidden.
    whole_biomes: bool = false,
    padding: u8 = 0,
    /// Sections shown, those whose biomes are, and those painted at the edge of what is.
    disclosure: u32,
    biome_disclosure: u32,
    frontier: u32,
    /// The sections whose biomes are known, of the column and the eight about it.
    biome_neighbors: [9]u32,
    light: Light,
    /// Sections sent as they are in place of the frame's, whose bytes `truths` holds, lowest first.
    truth: u32,
    frame: Span,
    truths: Span = .{},
    /// What clients are sent of its block entities, in the packet's order.
    entities: Span = .{},

    pub const Light = extern struct {
        disclosure: u32,
        /// Light sections sent, every one of a new column.
        selection: u32,
        /// Those selected the clients hold already, block light first.
        retained: [2]u32 = .{ 0, 0 },
        /// Lit sky at the top left for the clients to know.
        implied: u32 = 0,
    };

    comptime {
        // Two cache lines, all of which stitching reads.
        assert(@sizeOf(Chunk) == 128);
    }
};

/// A chunk's packet, compressed, and its length before that.
pub const Stitched = struct { bytes: []const u8, decoded: u32 };

/// What makes the packets of chunks, given by whoever publishes them: one for each share, called by
/// that share's thread alone.
pub const Stitcher = struct {
    pub const Calls = struct {
        /// Another parcel is read from here on.
        begin: *const fn (*anyopaque) void,
        stitch: *const fn (*anyopaque, *const Blocks, *const Chunk, []u8) anyerror!Stitched,
    };
    context: *anyopaque,
    calls: *const Calls,
};

/// One thing sent, for connections of one share.
pub const Item = union(enum) {
    chunk: *const Chunk,
    /// A packet ready to be framed, in order with the chunks: a batch's start and end, an unload, light.
    packet: Span,
};

/// Before each record. Its connections' slots follow what it is.
const Header = extern struct {
    /// The next record of its share, none at zero length.
    next: Span = .{},
    kind: enum(u32) { chunk, packet },
    recipients: u32,

    fn bodyBytes(self: Header) usize {
        return switch (self.kind) {
            .chunk => @sizeOf(Chunk),
            .packet => @sizeOf(Span),
        };
    }
};

fn recordBytes(kind: @FieldType(Header, "kind"), recipients: usize) usize {
    const header: Header = .{ .kind = kind, .recipients = 0 };
    return std.mem.alignForward(usize, @sizeOf(Header) + header.bodyBytes() + recipients * @sizeOf(u16), 8);
}

/// Pages that go together.
pub const Block = struct {
    const none = std.math.maxInt(u32);
    first: u32,
    last: u32,
    pages: u32,
    /// Where the next bytes go, in `last_filled`.
    filling: u32,
    used: u32 = 0,
    /// The last entry that names it.
    entry: ?Position = null,
    /// Whoever filled it may name it still.
    held: bool = true,
    /// Parcels naming it that no entry holds yet.
    waiting: u32 = 0,
    /// Of a parcel: where each share begins, whom it is for, a bit a connection, the blocks it names
    /// besides its own, and the parcel that waits after it.
    firsts: [Shares.count_max]Span = undefined,
    audience: Span = .{},
    names: Span = .{},
    next: ?*Block = null,

    fn goes(self: *const Block, least: Position) bool {
        return !self.held and self.waiting == 0 and (self.entry == null or self.entry.? < least);
    }
};

/// The blocks of one log. Taking, letting go and freeing are under whatever guards the log. A block
/// is filled with nothing held, by whoever took it, and read by the network once an entry names it.
pub const Blocks = struct {
    memory: *Memory,
    /// By page of the memory: the one after it in its block.
    after: []u32,
    blocks: []Block,
    /// Those there are, then those there are not.
    order: []u32,
    count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, memory: *Memory) !Blocks {
        const pages = memory.pool.pageCount();
        const order = try allocator.alloc(u32, pages);
        errdefer allocator.free(order);
        for (order, 0..) |*id, at| id.* = @intCast(at);
        const after = try Reserved(u32).places(allocator, pages);
        errdefer Reserved(u32).release(allocator, after);
        // No block is without a page, so there are never more of them than pages.
        return .{ .memory = memory, .after = after, .blocks = try Reserved(Block).places(allocator, pages), .order = order };
    }

    pub fn deinit(self: *Blocks, allocator: std.mem.Allocator) void {
        Reserved(Block).release(allocator, self.blocks);
        Reserved(u32).release(allocator, self.after);
        allocator.free(self.order);
        self.* = undefined;
    }

    /// Pages so many bytes take at the most, however they are put.
    pub fn pagesFor(bytes: usize) usize {
        return std.math.divCeil(usize, bytes, page_bytes) catch unreachable;
    }

    /// A block for so many bytes, or none unless `keep` pages stay free beside it.
    pub fn take(self: *Blocks, bytes: usize, keep: usize) ?*Block {
        assert(bytes > 0);
        const pages = pagesFor(bytes);
        self.memory.acquire();
        defer self.memory.release();
        if (self.memory.pool.freeCount() < pages + keep) return null;
        const block = &self.blocks[self.order[self.count]];
        self.count += 1;
        const first = self.memory.pool.take() catch unreachable;
        var last = first;
        for (1..pages) |_| {
            const page = self.memory.pool.take() catch unreachable;
            self.after[last] = page;
            last = page;
        }
        self.after[last] = Block.none;
        block.* = .{ .first = first, .last = last, .pages = @intCast(pages), .filling = first };
        return block;
    }

    /// Whoever took a block names it no more. What it did not fill goes back now.
    pub fn letGo(self: *Blocks, block: *Block) void {
        assert(block.held);
        block.held = false;
        const spare = self.after[block.filling];
        if (spare == Block.none) return;
        self.after[block.filling] = Block.none;
        block.last = block.filling;
        block.pages -= @intCast(self.give(spare));
        assert(block.pages > 0);
    }

    /// The pages from one on, to the end of its block.
    fn give(self: *Blocks, first: u32) usize {
        self.memory.acquire();
        defer self.memory.release();
        var page = first;
        var count: usize = 0;
        while (page != Block.none) : (count += 1) {
            const next = self.after[page];
            self.memory.pool.give(page);
            page = next;
        }
        return count;
    }

    /// Blocks no connection has still to read go, every connection being at `least` or past it.
    pub fn free(self: *Blocks, least: Position) void {
        var at: usize = 0;
        while (at < self.count) {
            const id = self.order[at];
            const block = &self.blocks[id];
            if (!block.goes(least)) {
                at += 1;
                continue;
            }
            assert(self.give(block.first) == block.pages);
            self.count -= 1;
            self.order[at] = self.order[self.count];
            self.order[self.count] = id;
        }
    }

    /// Pages that go once every connection is at `least`.
    pub fn pending(self: *const Blocks, least: Position) usize {
        var pages: usize = 0;
        for (self.order[0..self.count]) |id| {
            if (self.blocks[id].goes(least)) pages += self.blocks[id].pages;
        }
        return pages;
    }

    /// Whether whoever stands at a place keeps a block from going.
    pub fn keeps(self: *const Blocks, stands: Position) bool {
        for (self.order[0..self.count]) |id| {
            const block = &self.blocks[id];
            if (!block.held and block.waiting == 0 and !block.goes(stands)) return true;
        }
        return false;
    }

    fn pageAt(self: *const Blocks, index: u32) Pages.Page {
        return self.memory.pool.bytes(index);
    }

    /// Bytes put in a block, over its pages as they come. Room for them was taken with it.
    pub fn put(self: *Blocks, block: *Block, bytes: []const u8) Span {
        assert(block.held and bytes.len > 0);
        if (block.used == page_bytes) self.turn(block);
        const span: Span = .{ .page = block.filling, .offset = block.used, .length = @intCast(bytes.len) };
        var done: usize = 0;
        while (done < bytes.len) {
            if (block.used == page_bytes) self.turn(block);
            const count = @min(bytes.len - done, page_bytes - block.used);
            @memcpy(self.pageAt(block.filling)[block.used..][0..count], bytes[done..][0..count]);
            block.used += @intCast(count);
            done += count;
        }
        return span;
    }

    /// Room in one page, aligned for a record.
    fn place(self: *Blocks, block: *Block, length: usize) Span {
        assert(block.held and length > 0 and length <= page_bytes);
        const start = std.mem.alignForward(u32, block.used, 8);
        if (start + length > page_bytes) self.turn(block) else block.used = start;
        const span: Span = .{ .page = block.filling, .offset = block.used, .length = @intCast(length) };
        block.used += @intCast(length);
        return span;
    }

    fn turn(self: *Blocks, block: *Block) void {
        const next = self.after[block.filling];
        // Whoever took it asked for less than it puts in.
        assert(next != Block.none);
        block.filling = next;
        block.used = 0;
    }

    /// The bytes of a span in one piece, where they lie if one page holds them, else in `scratch`.
    pub fn whole(self: *const Blocks, span: Span, scratch: []u8) []const u8 {
        const first = @min(span.length, page_bytes - span.offset);
        const bytes = self.pageAt(span.page)[span.offset..][0..first];
        if (first == span.length) return bytes;
        @memcpy(scratch[0..first], bytes);
        var done: usize = first;
        var index = span.page;
        while (done < span.length) {
            index = self.after[index];
            const count = @min(span.length - done, page_bytes);
            @memcpy(scratch[done..][0..count], self.pageAt(index)[0..count]);
            done += count;
        }
        return scratch[0..done];
    }

    /// Values placed in a block, where they lie.
    pub fn values(self: *const Blocks, comptime T: type, span: Span) []T {
        return @alignCast(std.mem.bytesAsSlice(T, self.pageAt(span.page)[span.offset..][0..span.length]));
    }

    pub fn idOf(self: *const Blocks, block: *const Block) u32 {
        return @intCast(block - self.blocks.ptr);
    }

    /// The records of one share, from one of them on.
    pub fn records(self: *const Blocks, first: Span) Records {
        return .{ .blocks = self, .at = first };
    }
};

pub const Records = struct {
    blocks: *const Blocks,
    at: Span,

    /// `at` is where it lies, to read on from later.
    pub const Record = struct { at: Span, item: Item, recipients: []const u16 };

    pub fn next(self: *Records) ?Record {
        if (self.at.length == 0) return null;
        const bytes = self.blocks.pageAt(self.at.page)[self.at.offset..][0..self.at.length];
        const header: *const Header = @ptrCast(@alignCast(bytes.ptr));
        const at = self.at;
        self.at = header.next;
        const body = bytes[@sizeOf(Header)..];
        const slots: [*]const u16 = @ptrCast(@alignCast(body[header.bodyBytes()..].ptr));
        return .{ .at = at, .recipients = slots[0..header.recipients], .item = switch (header.kind) {
            .chunk => .{ .chunk = @ptrCast(@alignCast(body.ptr)) },
            .packet => .{ .packet = @as(*const Span, @ptrCast(@alignCast(body.ptr))).* },
        } };
    }
};

/// The shares the connections are split in: each has as many slots, one after another.
pub const Shares = struct {
    pub const count_max = 16;
    count: usize = 1,
    slots: usize,

    pub fn of(self: Shares, slot: usize) usize {
        assert(slot < self.count * self.slots);
        return slot / self.slots;
    }
};

/// Writes a parcel in a block, a record at a time, in the order they go out.
pub const Writer = struct {
    blocks: *Blocks,
    block: *Block,
    shares: Shares,
    /// Each share's first record, which the log's entry holds, and the last so far.
    firsts: [Shares.count_max]Span = @splat(.{}),
    lasts: [Shares.count_max]Span = @splat(.{}),
    /// What is left of the run each share writes its records in, so they lie side by side.
    runs: [Shares.count_max]Span = @splat(.{}),

    /// A run is a machine page, or the one record longer than that.
    const run_bytes = 4096;

    /// The most blocks a parcel names besides its own.
    pub const names_max = 64;

    /// What a parcel holds at most: its records, how many connections those are for in all, each
    /// counted once for every record it is named in, and the bytes they name.
    pub const Content = struct { chunks: usize = 0, packets: usize = 0, recipients: usize, bytes: usize };

    /// The most that takes in its block: a record for every share that has someone it is for, the
    /// bytes, what is left of each run, and what is left at the end of a page by a run that did not
    /// fit there.
    pub fn bytesFor(content: Content, connections: usize, shares: usize) usize {
        const longest = @max(recordBytes(.chunk, connections), run_bytes);
        assert(longest <= page_bytes);
        const chunk_records = @min(content.chunks * shares, content.recipients);
        const packet_records = @min(content.packets * shares, content.recipients);
        // Each record ends on eight bytes, and what it names begins on as many. What a run has left
        // is less than the record that did not fit, so runs take twice their records at most, and
        // each share's last one.
        const records = chunk_records * (recordBytes(.chunk, 0) + 8) + packet_records * (recordBytes(.packet, 0) + 8) + content.recipients * @sizeOf(u16);
        const total = 2 * records + @min(shares, content.recipients) * run_bytes + (content.chunks + content.packets) * 8 + content.bytes +
            output_log.audienceWords(connections) * 8 + names_max * 4 + 16;
        // A page is left with less than the longest record free.
        const filled = page_bytes - longest + 1;
        return (std.math.divCeil(usize, total, filled) catch unreachable) * page_bytes;
    }

    pub fn chunk(self: *Writer, value: *const Chunk, recipients: []const u16) void {
        self.record(.chunk, std.mem.asBytes(value), recipients);
    }

    pub fn packet(self: *Writer, bytes: []const u8, recipients: []const u16) void {
        const span = self.blocks.put(self.block, bytes);
        self.record(.packet, std.mem.asBytes(&span), recipients);
    }

    /// Whom it is for and what it names, as it is done.
    pub fn finish(self: *Writer, audience: []const u64, names: []const *Block) void {
        assert(names.len <= names_max);
        const block = self.block;
        block.firsts = self.firsts;
        block.audience = self.blocks.place(block, audience.len * 8);
        @memcpy(self.blocks.values(u64, block.audience), audience);
        block.names = .{};
        if (names.len == 0) return;
        block.names = self.blocks.place(block, names.len * 4);
        for (self.blocks.values(u32, block.names), names) |*id, named| {
            assert(named.held);
            named.waiting += 1;
            id.* = self.blocks.idOf(named);
        }
    }

    /// One record for each share some of them are in.
    fn record(self: *Writer, kind: @FieldType(Header, "kind"), body: []const u8, recipients: []const u16) void {
        assert(recipients.len > 0);
        var counts: [Shares.count_max]u32 = @splat(0);
        for (recipients) |slot| counts[self.shares.of(slot)] += 1;
        for (counts[0..self.shares.count], 0..) |count, share| {
            if (count == 0) continue;
            const length: u32 = @intCast(recordBytes(kind, count));
            const run = &self.runs[share];
            if (run.length < length) run.* = self.blocks.place(self.block, @max(length, run_bytes));
            const span: Span = .{ .page = run.page, .offset = run.offset, .length = length };
            run.offset += length;
            run.length -= length;
            const bytes = self.blocks.pageAt(span.page)[span.offset..][0..span.length];
            const header: *Header = @ptrCast(@alignCast(bytes.ptr));
            header.* = .{ .kind = kind, .recipients = count };
            @memcpy(bytes[@sizeOf(Header)..][0..body.len], body);
            const slots: [*]u16 = @ptrCast(@alignCast(bytes[@sizeOf(Header) + body.len ..].ptr));
            var filled: usize = 0;
            for (recipients) |slot| {
                if (self.shares.of(slot) != share) continue;
                slots[filled] = slot;
                filled += 1;
            }
            const last = self.lasts[share];
            if (last.length == 0) self.firsts[share] = span else {
                const before: *Header = @ptrCast(@alignCast(self.blocks.pageAt(last.page)[last.offset..].ptr));
                before.next = span;
            }
            self.lasts[share] = span;
        }
    }
};

const testing = std.testing;

fn testChunk(x: i32, frame: Span) Chunk {
    return .{ .world = 0, .x = x, .z = 0, .protocol = 770, .biome = 1, .disclosure = 1, .biome_disclosure = 1, .frontier = 0, .biome_neighbors = @splat(0), .light = .{ .disclosure = 1, .selection = 7 }, .truth = 0, .frame = frame };
}

test "each share reads its records in the order they were written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var memory: Memory = try .init(arena.allocator(), 16 * page_bytes);
    var blocks: Blocks = try .init(arena.allocator(), &memory);
    const shares: Shares = .{ .count = 2, .slots = 4 };
    const block = blocks.take(Writer.bytesFor(.{ .chunks = 700, .packets = 2, .recipients = 702 * 8, .bytes = 7 }, 8, 2), 0).?;
    var writer: Writer = .{ .blocks = &blocks, .block = block, .shares = shares };
    writer.packet("begin", &.{ 1, 6 });
    // Enough of them that they go over several pages.
    for (0..700) |x| {
        const both = [_]u16{ 6, 1, 2 };
        writer.chunk(&testChunk(@intCast(x), .{}), if (x % 2 == 0) &both else both[0..1]);
    }
    writer.packet("ok", &.{1});
    for ([_]usize{ 0, 1 }) |share| {
        var records = blocks.records(writer.firsts[share]);
        const start = records.next().?;
        try testing.expectEqualStrings("begin", blocks.whole(start.item.packet, &.{}));
        try testing.expectEqualSlices(u16, if (share == 0) &.{1} else &.{6}, start.recipients);
        for (0..700) |x| {
            if (share == 0 and x % 2 == 1) continue;
            const found = records.next().?;
            try testing.expectEqual(@as(i32, @intCast(x)), found.item.chunk.x);
            try testing.expectEqualSlices(u16, if (share == 0) &.{ 1, 2 } else &.{6}, found.recipients);
        }
        if (share == 0) try testing.expectEqualStrings("ok", blocks.whole(records.next().?.item.packet, &.{}));
        try testing.expectEqual(null, records.next());
    }
}

test "a block goes once it was let go and everyone is past the last entry naming it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var memory: Memory = try .init(arena.allocator(), 4 * page_bytes);
    var blocks: Blocks = try .init(arena.allocator(), &memory);
    const all = memory.pool.freeCount();
    const block = blocks.take(3 * page_bytes, 0).?;
    // More than is free beside what has to stay free is refused, and takes nothing.
    try testing.expectEqual(null, blocks.take(1, 1));
    try testing.expectEqual(all - 3, memory.pool.freeCount());
    const bytes = try arena.allocator().alloc(u8, page_bytes + 100);
    for (bytes, 0..) |*byte, at| byte.* = @truncate(at *% 31);
    const frame = blocks.put(block, bytes);
    const scratch = try arena.allocator().alloc(u8, bytes.len);
    try testing.expectEqualSlices(u8, bytes, blocks.whole(frame, scratch));
    // Named by parcels of two ticks, it waits for the later one.
    block.entry = 100;
    blocks.free(200);
    try testing.expectEqual(1, blocks.count);
    block.entry = 300;
    blocks.letGo(block);
    // The page it did not fill is back at once.
    try testing.expectEqual(all - 2, memory.pool.freeCount());
    blocks.free(300);
    try testing.expect(blocks.keeps(300) and !blocks.keeps(301));
    try testing.expectEqual(2, blocks.pending(301));
    blocks.free(301);
    try testing.expectEqual(all, memory.pool.freeCount());
    try testing.expectEqual(0, blocks.count);
}

test "a parcel at its bound fits the room taken for it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const connections = 4096;
    var recipients: [connections]u16 = undefined;
    for (&recipients, 0..) |*slot, at| slot.* = @intCast(at);
    var memory: Memory = try .init(arena.allocator(), 1024 * page_bytes);
    for ([_]usize{ 1, 4, 16 }) |count| {
        var blocks: Blocks = try .init(arena.allocator(), &memory);
        const block = blocks.take(Writer.bytesFor(.{ .chunks = 32, .packets = 32 + 2 * connections, .recipients = (64 + 2) * connections, .bytes = 32 * 100 + 2 * connections * 10 }, connections, count), 0).?;
        var writer: Writer = .{ .blocks = &blocks, .block = block, .shares = .{ .count = count, .slots = connections / count } };
        for (0..32) |x| {
            writer.chunk(&testChunk(@intCast(x), .{}), &recipients);
            writer.packet(&@as([100]u8, @splat(1)), &recipients);
        }
        // Each connection's own start and end of a batch of chunks.
        for (0..2) |_| for (recipients) |slot| writer.packet(&@as([10]u8, @splat(2)), &.{slot});
        blocks.letGo(block);
        blocks.free(0);
        try testing.expectEqual(memory.pool.pageCount(), memory.pool.freeCount());
    }
}
