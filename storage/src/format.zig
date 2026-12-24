const std = @import("std");

pub const block_size = 4096;
pub const page_size = block_size - 32;
pub const Page = [page_size]u8;
pub const Block = [block_size]u8;
pub const Frame = [block_size + 32]u8;
pub const header_size = 64;
pub const maximum_spaces = 48;
pub const maximum_name = 63;
pub const free_owner = std.math.maxInt(u32);
pub const free_batch = 32;
pub const FreePages = struct {
    next: u64,
    next_count: u16,
    count: u16,
    ids: [free_batch - 1]u64 = undefined,

    pub const encoded_size = 12 + (free_batch - 1) * 8;

    pub fn encode(self: *const FreePages, bytes: *[encoded_size]u8) void {
        std.debug.assert(self.count > 0 and self.count <= free_batch);
        std.debug.assert((self.next == 0) == (self.next_count == 0));
        put(u64, bytes, 0, self.next);
        put(u16, bytes, 8, self.next_count);
        put(u16, bytes, 10, self.count);
        @memset(bytes[12..], 0);
        for (self.ids[0 .. self.count - 1], 0..) |id, index| put(u64, bytes, 12 + index * 8, id);
    }

    pub fn decode(bytes: []const u8, head: u64, remaining: u16, pages: u64) Error!FreePages {
        var self: FreePages = .{ .next = get(u64, bytes, 0), .next_count = get(u16, bytes, 8), .count = get(u16, bytes, 10) };
        if (self.count == 0 or self.count > free_batch or remaining == 0 or remaining > self.count or
            self.next >= pages or self.next == head or self.next_count > free_batch or (self.next == 0) != (self.next_count == 0)) return error.Corrupt;
        for (self.ids[0 .. remaining - 1], 0..) |*id, index| {
            id.* = get(u64, bytes, 12 + index * 8);
            if (id.* == 0 or id.* >= pages or id.* == head or id.* == self.next or std.mem.indexOfScalar(u64, self.ids[0..index], id.*) != null) return error.Corrupt;
        }
        return self;
    }
};
const checksum_seed = 0x4c52504147455231;
pub const PageId = enum(u64) { _ };
pub const SpaceId = enum(u32) { _ };
pub const CommitId = enum(u64) { _ };

pub const Error = error{ CachePinned, Timeout, InvalidArgument, BufferTooSmall, Corrupt, UnsupportedFormat, IoFailure, NoSpace, DiskFull, FailedTransaction, OutOfMemory };

pub fn get(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}
pub fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
pub fn checksum(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(checksum_seed, bytes);
}
pub fn seal(block: *Block, id: u64, owner: u32, sequence: u64, page: []const u8) void {
    @memcpy(block[0..4], "LRPG");
    put(u32, block, 4, owner);
    put(u64, block, 8, id);
    put(u64, block, 16, sequence);
    put(u64, block, 24, 0);
    std.debug.assert(page.len <= page_size);
    if (block[32..].ptr != page.ptr) @memcpy(block[32..][0..page.len], page);
    @memset(block[32 + page.len ..], 0);
    put(u64, block, 24, checksum(block));
}
pub fn validate(block: *Block, id: u64, owner: ?u32) Error!void {
    if (!std.mem.eql(u8, block[0..4], "LRPG") or get(u64, block, 8) != id) return error.Corrupt;
    if (owner) |expected| if (get(u32, block, 4) != expected) return error.Corrupt;
    const saved = get(u64, block, 24);
    put(u64, block, 24, 0);
    const actual = checksum(block);
    put(u64, block, 24, saved);
    if (saved != actual) return error.Corrupt;
}

pub fn validateParts(prefix: []u8, payload: []const u8, suffix: []const u8, id: u64, owner: ?u32) Error!void {
    std.debug.assert(prefix.len >= 32 and prefix.len + payload.len + suffix.len == block_size);
    if (!std.mem.eql(u8, prefix[0..4], "LRPG") or get(u64, prefix, 8) != id) return error.Corrupt;
    if (owner) |expected| if (get(u32, prefix, 4) != expected) return error.Corrupt;
    const saved = get(u64, prefix, 24);
    put(u64, prefix, 24, 0);
    var hash = std.hash.Wyhash.init(checksum_seed);
    hash.update(prefix);
    hash.update(payload);
    hash.update(suffix);
    put(u64, prefix, 24, saved);
    if (saved != hash.final()) return error.Corrupt;
}
pub fn transaction(previous: u64) std.hash.Wyhash {
    var hash = std.hash.Wyhash.init(checksum_seed);
    var bytes: [8]u8 = undefined;
    put(u64, &bytes, 0, previous);
    hash.update(&bytes);
    return hash;
}

pub fn frame(output: *Frame, block: *const Block, offset: u64, digest: ?u64) u64 {
    @memset(output[0..32], 0);
    @memcpy(output[0..8], if (digest != null) "LRCOMMIT" else "LRFRAME2");
    put(u64, output, 8, offset);
    put(u64, output, 24, digest orelse 0);
    if (output[32..].ptr != block.ptr) @memcpy(output[32..], block);
    const hash = checksum(output);
    put(u64, output, 16, hash);
    return hash;
}
pub fn validateFrame(bytes: *Frame, offset: u64) bool {
    const data = std.mem.eql(u8, bytes[0..8], "LRFRAME2");
    if (!data and !std.mem.eql(u8, bytes[0..8], "LRCOMMIT")) return false;
    if (get(u64, bytes, 8) != offset or (data and get(u64, bytes, 24) != 0)) return false;
    const saved = get(u64, bytes, 16);
    put(u64, bytes, 16, 0);
    const actual = checksum(bytes);
    put(u64, bytes, 16, saved);
    return saved == actual;
}

/// The version of a store's files, which they begin with. It is that of the rows kept in them too: it
/// goes up whenever a server could not read those an older one wrote. An older world is then refused
/// before anything in it is touched, and a server that runs on one refuses to hand over to this build.
pub const version = 4;
const metadata_magic = std.fmt.comptimePrint("LRMETA{d:0>2}", .{version});

pub const Metadata = struct {
    identity: [16]u8,
    sequence: u64 = 0,
    tick: u64 = 0,
    pages: u64 = 1,
    free: u64 = 0,
    free_count: u16 = 0,
    free_pages: u64 = 0,
    spaces: [maximum_spaces]Space = @splat(.{}),
    /// A cache's: the boot it was written in, as `system.boot` reads it. None for a database.
    boot: [16]u8 = @splat(0),

    pub const Space = struct { name: [maximum_name]u8 = @splat(0), length: u8 = 0, root: u64 = 0 };
    /// After the spaces.
    const boot_offset = 72 + maximum_spaces * 80;
    comptime {
        std.debug.assert(boot_offset + 16 <= page_size);
    }

    pub fn encode(self: *const Metadata) Page {
        var bytes: Page = @splat(0);
        @memcpy(bytes[0..8], metadata_magic);
        @memcpy(bytes[8..24], &self.identity);
        put(u64, &bytes, 24, self.sequence);
        put(u64, &bytes, 32, self.tick);
        put(u64, &bytes, 40, self.pages);
        put(u64, &bytes, 48, self.free);
        put(u64, &bytes, 56, self.free_pages);
        put(u16, &bytes, 64, self.free_count);
        for (self.spaces, 0..) |space, index| {
            const at = 72 + index * 80;
            bytes[at] = space.length;
            @memcpy(bytes[at + 1 ..][0..maximum_name], &space.name);
            put(u64, &bytes, at + 64, space.root);
        }
        @memcpy(bytes[boot_offset..][0..16], &self.boot);
        return bytes;
    }

    pub fn decode(bytes: *const Page) Error!Metadata {
        if (!std.mem.eql(u8, bytes[0..8], metadata_magic)) return error.UnsupportedFormat;
        var self: Metadata = .{ .identity = bytes[8..24].*, .sequence = get(u64, bytes, 24), .tick = get(u64, bytes, 32), .pages = get(u64, bytes, 40), .free = get(u64, bytes, 48), .free_pages = get(u64, bytes, 56), .free_count = get(u16, bytes, 64), .boot = bytes[boot_offset..][0..16].* };
        if (self.pages == 0 or self.free >= self.pages or self.free_pages >= self.pages or self.free_count > free_batch or self.free_count > self.free_pages or
            (self.free == 0) != (self.free_count == 0) or (self.free == 0) != (self.free_pages == 0)) return error.Corrupt;
        for (&self.spaces, 0..) |*space, index| {
            const at = 72 + index * 80;
            space.* = .{ .length = bytes[at], .name = bytes[at + 1 ..][0..maximum_name].*, .root = get(u64, bytes, at + 64) };
            if (space.length > maximum_name or space.root >= self.pages or (space.length == 0 and space.root != 0)) return error.Corrupt;
            if (space.length != 0) for (self.spaces[0..index]) |previous| {
                if (std.mem.eql(u8, previous.name[0..previous.length], space.name[0..space.length])) return error.Corrupt;
            };
        }
        return self;
    }
};

pub fn walHeader(identity: [16]u8, sequence: u64) [header_size]u8 {
    var bytes: [header_size]u8 = @splat(0);
    @memcpy(bytes[0..8], "LRWAL003");
    @memcpy(bytes[8..24], &identity);
    put(u64, &bytes, 24, sequence);
    put(u64, &bytes, 56, checksum(bytes[0..56]));
    return bytes;
}
