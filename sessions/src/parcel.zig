//! What is sent of chunks: what each is, as it was chosen, and the frames they are made of. A chunk
//! goes in the output log as any packet does. The network stitches it, so it holds all that stitching
//! reads.
//!
//! Frames lie in blocks, pages that go together. Chunks of several ticks may name one. A block goes
//! once whoever filled it let go and every connection is past the last chunk that names it, so nothing
//! is counted and nobody says it is done.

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
    frame: Span,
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
        // Two cache lines with the header before it, all of which stitching reads.
        assert(@sizeOf(Chunk) == 112);
    }
};

/// A chunk's packet, compressed, and its length before that.
pub const Stitched = struct { bytes: []const u8, decoded: u32 };

/// What makes the packets of chunks, given by whoever publishes them: one for each share, called by
/// that share's thread alone.
pub const Stitcher = struct {
    pub const Calls = struct {
        /// Pages of frames read before may be those of others from here on.
        begin: *const fn (*anyopaque) void,
        stitch: *const fn (*anyopaque, *const Blocks, *const Chunk, []u8) anyerror!Stitched,
    };
    context: *anyopaque,
    calls: *const Calls,
};

/// Pages that go together.
pub const Block = struct {
    const none = std.math.maxInt(u32);
    first: u32,
    pages: u32,
    /// The page the next bytes go in, and how much of it is used.
    filling: u32,
    used: u32 = 0,
    /// The last entry that names it.
    entry: ?Position = null,
    /// Whoever filled it may name it still.
    held: bool = true,

    fn goes(self: *const Block, least: Position) bool {
        return !self.held and (self.entry == null or self.entry.? < least);
    }
};

/// The blocks frames of one log lie in. Taking, letting go and freeing are under whatever guards the log. A block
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

    /// A block for so many bytes, or none while there are not as many pages free.
    pub fn take(self: *Blocks, bytes: usize) ?*Block {
        assert(bytes > 0);
        const pages = pagesFor(bytes);
        self.memory.acquire();
        defer self.memory.release();
        if (self.memory.pool.freeCount() < pages) return null;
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
        block.* = .{ .first = first, .pages = @intCast(pages), .filling = first };
        return block;
    }

    /// Whoever took a block names it no more. What it did not fill goes back now.
    pub fn letGo(self: *Blocks, block: *Block) void {
        self.trim(block);
        block.held = false;
    }

    /// Whoever took a block puts nothing more in it. What it did not fill goes back.
    pub fn trim(self: *Blocks, block: *Block) void {
        assert(block.held);
        const spare = self.after[block.filling];
        if (spare == Block.none) return;
        self.after[block.filling] = Block.none;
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

    /// Blocks no connection is still to be given anything of go, all being at `least` or past it.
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

    pub fn idOf(self: *const Blocks, block: *const Block) u32 {
        return @intCast(block - self.blocks.ptr);
    }
};

/// The shares the connections are split in: each has as many slots, one after another.
pub const Shares = struct {
    pub const count_max = 16;
    count: usize = 1,
    slots: usize,

    pub fn first(self: Shares, share: usize) usize {
        return share * self.slots;
    }

    pub fn of(self: Shares, slot: usize) usize {
        assert(slot < self.count * self.slots);
        return slot / self.slots;
    }
};

const testing = std.testing;

test "a block goes once it was let go and everyone is past the last chunk naming it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var memory: Memory = try .init(arena.allocator(), 4 * page_bytes);
    var blocks: Blocks = try .init(arena.allocator(), &memory);
    const all = memory.pool.freeCount();
    const block = blocks.take(3 * page_bytes).?;
    // More than is free is refused, and takes nothing.
    try testing.expectEqual(null, blocks.take(page_bytes + 1));
    try testing.expectEqual(all - 3, memory.pool.freeCount());
    const bytes = try arena.allocator().alloc(u8, page_bytes + 100);
    for (bytes, 0..) |*byte, at| byte.* = @truncate(at *% 31);
    const frame = blocks.put(block, bytes);
    const scratch = try arena.allocator().alloc(u8, bytes.len);
    try testing.expectEqualSlices(u8, bytes, blocks.whole(frame, scratch));
    // Named by chunks of two ticks, it waits for the later one.
    block.entry = 100;
    blocks.free(200);
    try testing.expectEqual(1, blocks.count);
    block.entry = 300;
    blocks.letGo(block);
    // The page it did not fill is back at once.
    try testing.expectEqual(all - 2, memory.pool.freeCount());
    blocks.free(300);
    try testing.expectEqual(1, blocks.count);
    blocks.free(301);
    try testing.expectEqual(all, memory.pool.freeCount());
    try testing.expectEqual(0, blocks.count);
}
