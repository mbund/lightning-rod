const std = @import("std");
const metrics = @import("metrics");
const records = @import("records");
const storage = @import("storage");
const chunks = @import("chunks.zig");
const Loader = chunks.Loader;

const testing = std.testing;
const room = 9;

/// Every section of one state by its place, but every third of two, and the fifth air.
const Source = struct {
    generated: usize = 0,

    fn stateAt(section: chunks.Section, cell: usize) u16 {
        if (@mod(section.y, 5) == 4) return 0;
        const base: u16 = @intCast(100 + @mod(section.x * 7 + section.z * 3 + section.y, 50));
        return if (@mod(section.y, 3) == 0 and cell % 2 == 1) base + 100 else base;
    }

    fn read(self: *Source, _: std.Io, batch: chunks.Source.Batch) void {
        self.generated += batch.requests.len;
        for (batch.requests) |*request| {
            if (@mod(request.section.y, 3) != 0) {
                request.result = chunks.uniform(stateAt(request.section, 0), request.output);
                continue;
            }
            request.output[0] = 1;
            for (0..4096) |cell| std.mem.writeInt(u16, request.output[1 + cell * 2 ..][0..2], stateAt(request.section, cell), .little);
            request.result = 8193;
        }
    }
};

fn stateOf(section: chunks.section_tables.Packed, cell: u12) u16 {
    return section.blocks.get(cell);
}

const World = struct {
    arena: std.heap.ArenaAllocator,
    store: storage.Store,
    registry: metrics.Registry,
    owner: *chunks.Chunks,
    loader: *Loader,
    source: Source = .{},

    fn init(self: *World, path: []const u8) !void {
        self.* = .{ .arena = .init(testing.allocator), .store = undefined, .registry = undefined, .owner = undefined, .loader = undefined };
        const allocator = self.arena.allocator();
        self.store = try storage.Store.init(testing.allocator, testing.io, .{ .path = path });
        self.registry = try metrics.Registry.init(allocator, testing.io, .{ .enabled = false });
        self.owner = try chunks.Chunks.init(allocator, testing.io, .{ .edit_sections = 1, .simulation_sections = 1, .cache_sections = 40, .generation_slots = 8, .cache_groups = 2 }, .{
            .metrics = &self.registry,
            .storage = try self.store.openSpace(chunks.Chunks.id),
            .record_workspaces = try records.Workspaces.init(allocator, testing.io, .{}),
        });
        self.owner.setSource(chunks.Source.init(&self.source, Source.read));
        self.loader = try Loader.init(allocator, self.owner, room);
        self.owner.attach();
    }

    fn deinit(self: *World) void {
        self.owner.stop();
        self.store.deinit();
        self.arena.deinit();
    }

    /// The next column that arrives, the terrain thread's work done here.
    fn next(self: *World) !chunks.loader.Loaded {
        for (0..5_000) |_| {
            if (try self.loader.take()) |loaded| return loaded;
            _ = try self.owner.generation.processBatch(testing.io);
            try self.owner.poll();
        }
        return error.TestNothingArrived;
    }
};

fn columnAt(x: i32, z: i32) chunks.loader.Request {
    return .{ .column = .{ .world = 0, .x = x, .z = z, .minimum = -4, .count = 24 }, .distance = @intCast(@abs(x)) };
}

test "columns asked for arrive whole, however many there are and whatever generation holds at once" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    var world: World = undefined;
    try world.init(try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/loads", .{directory.sub_path}));
    defer world.deinit();
    var asked: [70]chunks.loader.Request = undefined;
    for (&asked, 0..) |*column, at| column.* = columnAt(@intCast(at % 5), @as(i32, @intCast(at / 5)) - 2);
    var sent: usize = 0;
    var arrived: [70]bool = @splat(false);
    // No player moving away takes them back.
    for (0..4) |player| world.owner.generation.update(player, null);
    // There is room for no more until one is taken and let go of.
    sent += world.loader.request(asked[sent..]);
    try testing.expectEqual(room, sent);
    try testing.expectEqual(@as(usize, 0), world.loader.request(asked[sent..]));
    for (0..asked.len) |_| {
        const loaded = try world.next();
        const at = for (asked, 0..) |column, at| {
            if (std.meta.eql(column.column, loaded.column)) break at;
        } else return error.TestUnexpectedResult;
        try testing.expect(!arrived[at]);
        arrived[at] = true;
        for (0..loaded.column.count) |offset| {
            const section: chunks.Section = .{ .world = 0, .x = loaded.column.x, .z = loaded.column.z, .y = loaded.column.minimum + @as(i32, @intCast(offset)) };
            for ([_]u12{ 0, 1, 2, 777, 4095 }) |cell| try testing.expectEqual(Source.stateAt(section, cell), stateOf(loaded.sections[offset], cell));
        }
        try testing.expectEqual(@as(usize, loaded.column.count), loaded.sections.len);
        world.loader.release(loaded);
        sent += world.loader.request(asked[sent..]);
    }
    try testing.expectEqual(asked.len, sent);
    try testing.expectEqual(null, try world.loader.take());
    try testing.expectEqual(asked.len * 24, world.source.generated);
}

test "what is asked for after an edit has it" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    var world: World = undefined;
    try world.init(try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/edited", .{directory.sub_path}));
    defer world.deinit();
    const column = columnAt(3, 1);
    try testing.expectEqual(@as(usize, 1), world.loader.request(&.{column}));
    const first = try world.next();
    // Taken, its bytes are its own: the edit waits for nothing and changes nothing in them.
    try world.owner.setBlock(0, .{ .x = 3 * 16 + 5, .y = 9, .z = 16 + 2 }, 77);
    const index = chunks.localIndex(.{ .x = 5, .y = 9, .z = 2 });
    try testing.expectEqual(Source.stateAt(.{ .world = 0, .x = 3, .y = 0, .z = 1 }, index), stateOf(first.sections[4], index));
    try testing.expectEqual(@as(usize, 1), world.loader.request(&.{column}));
    const second = try world.next();
    try testing.expectEqual(@as(u16, 77), stateOf(second.sections[4], index));
    world.loader.release(first);
    world.loader.release(second);
}

test "stored palettes come in as the tables they fit, with every cell where it was" {
    const loader = try testing.allocator.create(Loader);
    defer testing.allocator.destroy(loader);
    loader.packer = .{};
    const space = try testing.allocator.create(chunks.section_tables.Packed.Space);
    defer testing.allocator.destroy(space);
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var dense: [chunks.encoding.dense_block_bytes]u8 = undefined;
    var stored: [chunks.encoding.maximum_decoded_bytes]u8 = undefined;
    var states: [4096]u16 = undefined;
    for ([_]u16{ 2, 3, 16, 17, 100, 256, 257, 1000 }) |distinct| {
        for (&states, 0..) |*state, cell| state.* = 7 + if (cell < distinct) @as(u16, @intCast(cell)) else random.uintLessThan(u16, distinct);
        dense[0] = 1;
        for (states, 0..) |state, cell| std.mem.writeInt(u16, dense[1 + cell * 2 ..][0..2], state, .little);
        const encoded = try chunks.encoding.encode(&dense, &stored);
        const view: chunks.View = if (encoded[0] == 2) .{ .palette = try chunks.encoding.Packed.init(encoded) } else .{ .dense = encoded[1..8193] };
        const section = loader.pack(view, space);
        const width: std.meta.Tag(chunks.section_tables.Cells) = if (distinct <= 16) .four else if (distinct <= 256) .eight else .sixteen;
        try testing.expectEqual(width, std.meta.activeTag(section.blocks));
        for (states, 0..) |state, cell| try testing.expectEqual(state, section.blocks.get(@intCast(cell)));
    }
}
