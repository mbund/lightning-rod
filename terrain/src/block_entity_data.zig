//! What clients are sent of block entities after a block or section update tells them the blocks:
//! the data each stored, read in batches as it is now, `{}` where none is stored.

const std = @import("std");
const chunks = @import("chunks");
const records = @import("records");
const BlockProperties = @import("block_properties").BlockProperties;
const WorldBlocks = @import("world_blocks").WorldBlocks;

const assert = std.debug.assert;

pub const empty_compound = [_]u8{ 10, 0 };

pub const Reader = struct {
    pub const batch_max = chunks.Chunks.block_entity_batch_max;

    pub const Entry = struct { position: chunks.Position, name: []const u8, tag: []const u8 };

    blocks: *const BlockProperties,
    world: u32 = 0,
    positions: []chunks.Position,
    states: []u16,
    values: []?[]const u8,
    complete: []bool,
    /// Room for the largest data at the least, so the first of a read is always whole.
    bytes: []u8,
    count: usize = 0,
    /// The entries before it are taken, those from it to `read_end` are read.
    taken: usize = 0,
    read_end: usize = 0,

    /// Null where no block entity sends clients data. What each type sends is fixed from here on.
    pub fn init(allocator: std.mem.Allocator, blocks: ?*BlockProperties) !?Reader {
        const properties = blocks orelse return null;
        properties.seal();
        if (properties.data_max == 0) return null;
        return .{
            .blocks = properties,
            .positions = try allocator.alloc(chunks.Position, batch_max),
            .states = try allocator.alloc(u16, batch_max),
            .values = try allocator.alloc(?[]const u8, batch_max),
            .complete = try allocator.alloc(bool, batch_max),
            .bytes = try allocator.alloc(u8, @as(usize, properties.data_max) * 4),
        };
    }

    pub fn carries(self: *const Reader, state: u16) bool {
        return self.blocks.carriesData(state);
    }

    /// Starts a batch of one world's block entities, after the last was taken whole.
    pub fn begin(self: *Reader, world: u32) void {
        assert(self.count == 0);
        self.world = world;
    }

    pub fn full(self: *const Reader) bool {
        return self.count == batch_max;
    }

    pub fn add(self: *Reader, position: chunks.Position, state: u16) void {
        assert(self.carries(state) and !self.full() and self.taken == 0);
        self.positions[self.count] = position;
        self.states[self.count] = state;
        self.count += 1;
    }

    /// The batch's next block entity and its data, in the order added, valid until the next call.
    /// Null once all are taken, and the batch is empty again.
    pub fn next(self: *Reader, source: *WorldBlocks) !?Entry {
        if (self.taken == self.count) {
            self.count = 0;
            self.taken = 0;
            self.read_end = 0;
            return null;
        }
        if (self.taken == self.read_end) {
            const positions = self.positions[self.taken..self.count];
            var output: records.PackedRead = .{ .bytes = self.bytes, .values = self.values[0..positions.len], .complete = self.complete[0..positions.len] };
            try source.data(self.world, positions, &output);
            assert(self.complete[0]);
            var whole: usize = 0;
            while (whole < positions.len and self.complete[whole]) whole += 1;
            // Values are kept from the start of the arrays: shift the batch to meet them.
            std.mem.copyForwards(chunks.Position, self.positions[0..positions.len], positions);
            std.mem.copyForwards(u16, self.states[0 .. self.count - self.taken], self.states[self.taken..self.count]);
            self.count -= self.taken;
            self.taken = 0;
            self.read_end = whole;
        }
        const index = self.taken;
        self.taken += 1;
        const value = self.values[index];
        if (value) |bytes| assert(bytes.len <= self.blocks.entityType(self.states[index]).?.data_max);
        return .{ .position = self.positions[index], .name = self.blocks.entityName(self.states[index]).?, .tag = value orelse &empty_compound };
    }
};

test "a batch reads what each block entity stored, in order, across reads the buffer splits" {
    const metrics = @import("metrics");
    const storage = @import("storage");
    var deterministic: storage.system.DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = "data";
    var registry_metrics = try metrics.Registry.init(allocator, io, .{ .enabled = false });
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const source = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 2 }, .{ .metrics = &registry_metrics, .storage = try store.openSpace(chunks.Chunks.id), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    // State 1 is a chest that sends data of at most 8 bytes, state 2 a furnace that sends none.
    const lighting = @import("lighting");
    const light: [3]lighting.Properties = @splat(.{ .opacity = 15, .emission = 0, .faces = @splat(0) });
    const entities = [_]?u8{ null, 0, 1 };
    var types = [_]BlockProperties.EntityType{ .{ .name = "test:chest", .data_max = 8 }, .{ .name = "test:furnace" } };
    var blocks: BlockProperties = .init(.{ .states = &light, .faces = 1, .occlusion = &.{0} }, &entities, &types);
    try std.testing.expect(try Reader.init(allocator, null) == null);
    var reader = (try Reader.init(allocator, &blocks)).?;
    try std.testing.expect(reader.carries(1) and !reader.carries(2) and !reader.carries(0));
    // Ten chests, every other with data as large as allowed: the buffer holds four, so it takes reads.
    var tags: [10][8]u8 = undefined;
    for (&tags, 0..) |*tag, index| {
        tag.* = .{ 10, 1, 0, 1, 'a', @intCast(index), 0, 0 };
        if (index % 2 == 0) try source.setBlockEntities(5, &.{.{ .position = .{ .x = @intCast(index), .y = -3, .z = 7 }, .state = 1, .bytes = tag }});
    }
    // Blocks with nothing in memory, which read the store.
    const loaded = try allocator.create(WorldBlocks);
    loaded.deps.chunks = source;
    loaded.entity_data = null;
    loaded.removal_count = 0;
    for (0..2) |_| {
        reader.begin(5);
        for (0..10) |index| reader.add(.{ .x = @intCast(index), .y = -3, .z = 7 }, 1);
        for (0..10) |index| {
            const entry = (try reader.next(loaded)).?;
            try std.testing.expectEqual(@as(i32, @intCast(index)), entry.position.x);
            try std.testing.expectEqualStrings("test:chest", entry.name);
            try std.testing.expectEqualSlices(u8, if (index % 2 == 0) &tags[index] else &empty_compound, entry.tag);
        }
        try std.testing.expect(try reader.next(loaded) == null);
    }
}
