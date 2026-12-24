const std = @import("std");
const lightning_rod = @import("lightning_rod");
const chunks = @import("chunks");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const Worlds = @import("worlds").Worlds;
const Players = @import("players").players.Players;
const Domains = @import("domains").domains.Domains;
const RandomTicks = @import("random_ticks.zig").RandomTicks;
const Hit = @import("random_ticks.zig").Hit;
const WorldBlocks = @import("world_blocks").WorldBlocks;

/// Section 0 of every column ticks on its even cells, section 1 is empty.
const Source = struct {
    fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| {
            if (request.section.y != 0) {
                request.result = chunks.uniform(0, request.output);
                continue;
            }
            request.output[0] = 1;
            for (0..4096) |index| std.mem.writeInt(u16, request.output[1 + index * 2 ..][0..2], @intFromBool(index % 2 == 0), .little);
            request.result = chunks.encoding.dense_block_bytes;
        }
    }
};

/// Sections that differ by world and place: some all air, the rest tickable and marker cells
/// scattered, so what acts depends on the sections around.
const Varied = struct {
    fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| {
            const at = request.section;
            const seed = std.hash.Wyhash.hash(at.world, std.mem.asBytes(&[3]i32{ at.x, at.y, at.z }));
            if (seed % 4 == 0) {
                request.result = chunks.uniform(0, request.output);
                continue;
            }
            request.output[0] = 1;
            for (0..4096) |index| {
                const state: u16 = switch (std.hash.Wyhash.hash(seed, std.mem.asBytes(&index)) % 64) {
                    0 => 2,
                    1...15 => 1,
                    else => 0,
                };
                std.mem.writeInt(u16, request.output[1 + index * 2 ..][0..2], state, .little);
            }
            request.result = chunks.encoding.dense_block_bytes;
        }
    }
};

const Counter = struct {
    hits: usize = 0,
    misplaced: usize = 0,
    /// Section 1 of the centre column may act once an edit gives it work.
    upper_allowed: bool = false,
    upper: usize = 0,

    fn run(self: *Counter, hit: Hit) !void {
        self.hits += 1;
        const cell = chunks.localIndex(hit.position);
        if (hit.position.y >= 16) self.upper += 1;
        const upper_ok = hit.position.y < 16 or (self.upper_allowed and hit.position.x >= 0 and hit.position.x < 16 and hit.position.z >= 0 and hit.position.z < 16);
        if (hit.state != 1 or cell % 2 != 0 or !upper_ok or hit.position.x < -16 or hit.position.x >= 32) self.misplaced += 1;
    }
};

const DeterministicIo = storage.system.DeterministicIo;

test "hits land on tickable cells at vanilla's rate, follow edits and read counts from the store" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = "random-ticks", .io_mode = .standard });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
    defer registry.deinit();
    const space = try store.openSpace(chunks.Chunks.id);
    const terrain = try chunks.Chunks.init(arena.allocator(), io, .{ .edit_sections = 1, .simulation_sections = 27, .cache_sections = 96 }, .{
        .metrics = &registry,
        .storage = space,
        .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}),
    });
    var source: Source = .{};
    terrain.setSource(chunks.Source.init(&source, Source.read));
    const catalog = try Worlds.allocate(arena.allocator(), .{ .maximum = 1 });
    const world = try catalog.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 2 } });
    var player_records = [_]Players.Player{.{ .handle = .{ .index = 0, .generation = 1 }, .world = world, .position = .{ .x = 8, .y = 4, .z = 8 } }};
    var player_plugin: Players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try player_plugin.initIndexes(arena.allocator());
    try player_plugin.rebuildIndexes();
    const domains = try Domains.init(arena.allocator(), .{}, .{ .players = &player_plugin });
    var digests: lightning_rod.Digests = .{};
    var inputs: lightning_rod.Inputs = .{};
    var generators: lightning_rod.Generators = .{};
    const loaded = try WorldBlocks.init(arena.allocator(), .{ .memory = 8 * 1024 * 1024, .loads = 8, .blocks_of = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 } }, .{ .chunks = terrain, .domains = domains, .worlds = catalog, .digests = &digests, .inputs = &inputs });
    const handlers = try RandomTicks.Registry.init(arena.allocator(), .{ .states = 16 });
    const tickable = try handlers.addSet();
    handlers.include(tickable, 1);
    var counter: Counter = .{};
    try handlers.register(.{ .selected = tickable }, .init(Counter, &counter, Counter.run));
    const random = try RandomTicks.init(arena.allocator(), .{}, .{ .domains = domains, .chunks = terrain, .world_blocks = loaded, .worlds = catalog, .registry = handlers, .generators = &generators, .inputs = &inputs });
    try std.testing.expectError(error.RandomTicksStarted, handlers.register(.{ .selected = tickable }, .init(Counter, &counter, Counter.run)));
    terrain.attach();
    defer terrain.stop();

    // The ticking columns are written, so their counts come from records rather than memory.
    const reader = try terrain.client(.{ .name = "test", .sections = 2 });
    for (0..9) |x| for (0..9) |z| for (0..2) |y| {
        const lease = try reader.acquire(.{ .world = world, .x = @as(i32, @intCast(x)) - 4, .z = @as(i32, @intCast(z)) - 4, .y = @intCast(y) });
        lease.release();
    };
    try terrain.checkpoint(space);
    // Every column's blocks come into memory, and its counts with them.
    for (0..2000) |_| {
        domains.tick();
        try loaded.tick();
        _ = try terrain.generation.processBatch(io);
        try terrain.poll();
        _ = loaded.arrivals.poll();
        try random.tick();
    }
    for (0..3) |x| for (0..3) |z| try std.testing.expect(domains.ticks(.{ .world = world, .x = @as(i32, @intCast(x)) - 1, .z = @as(i32, @intCast(z)) - 1 }));

    counter.hits = 0;
    const ticks = 2000;
    for (0..ticks) |_| {
        domains.tick();
        try loaded.tick();
        try terrain.poll();
        _ = loaded.arrivals.poll();
        try random.tick();
    }
    // Nine columns of 2048 tickable cells, three picks of 4096 cells a tick.
    const expected: f64 = ticks * 9 * 2048 * 3.0 / 4096.0;
    const deviation = @sqrt(expected);
    const hits: f64 = @floatFromInt(counter.hits);
    try std.testing.expect(@abs(hits - expected) < 6 * deviation + 9 * 3 * 2);
    try std.testing.expectEqual(@as(usize, 0), counter.misplaced);

    // Clearing the centre column's section stops its hits at once. Its count is taken again on
    // the simulation thread, so terrain, which answers topology requests, is not polled.
    var edits: [2048]chunks.BlockEdit = undefined;
    for (&edits, 0..) |*edit, index| edit.* = .{ .index = @intCast(index * 2), .state = 0 };
    try terrain.setBlocks(.{ .world = world, .x = 0, .y = 0, .z = 0 }, &edits);
    const before = counter.hits;
    for (0..ticks) |_| {
        domains.tick();
        try loaded.tick();
        try random.tick();
    }
    const after: f64 = @floatFromInt(counter.hits - before);
    const remaining = expected * 8 / 9;
    try std.testing.expect(@abs(after - remaining) < 6 * @sqrt(remaining) + 8 * 3 * 2);
    try std.testing.expectEqual(@as(usize, 0), counter.misplaced);

    // Giving the empty section above work makes it act from the next tick, still with terrain
    // silent: it had no acting cells, so only a count taken on this thread finds them.
    counter.upper_allowed = true;
    for (&edits) |*edit| edit.state = 1;
    try terrain.setBlocks(.{ .world = world, .x = 0, .y = 1, .z = 0 }, &edits);
    for (0..ticks) |_| {
        domains.tick();
        try loaded.tick();
        try random.tick();
    }
    const upper_expected: f64 = ticks * 2048 * 3.0 / 4096.0;
    const upper: f64 = @floatFromInt(counter.upper);
    try std.testing.expect(@abs(upper - upper_expected) < 6 * @sqrt(upper_expected) + 3 * 2);
    try std.testing.expectEqual(@as(usize, 0), counter.misplaced);
}

const Marked = struct {
    loaded: *WorldBlocks = undefined,
    hits: usize = 0,
    misplaced: usize = 0,

    fn run(self: *Marked, hit: Hit) !void {
        self.hits += 1;
        // Only cells under a marker act, and the blocks around the hit read as stored.
        const above = self.loaded.get(hit.world, .{ .x = hit.position.x, .y = hit.position.y + 1, .z = hit.position.z });
        if (hit.state != 1 or above != 2 or hit.position.y != 3 or hit.position.z != 0) self.misplaced += 1;
    }
};

test "rules that read around a cell wake only the cells an edit gives work, and save what they found" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = "random-ticks-layers", .io_mode = .standard });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
    defer registry.deinit();
    const space = try store.openSpace(chunks.Chunks.id);
    const terrain = try chunks.Chunks.init(arena.allocator(), io, .{ .edit_sections = 1, .simulation_sections = 27, .cache_sections = 96 }, .{
        .metrics = &registry,
        .storage = space,
        .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}),
    });
    var source: Source = .{};
    terrain.setSource(chunks.Source.init(&source, Source.read));
    const catalog = try Worlds.allocate(arena.allocator(), .{ .maximum = 1 });
    const world = try catalog.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 2 } });
    var player_records = [_]Players.Player{.{ .handle = .{ .index = 0, .generation = 1 }, .world = world, .position = .{ .x = 8, .y = 4, .z = 8 } }};
    var player_plugin: Players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try player_plugin.initIndexes(arena.allocator());
    try player_plugin.rebuildIndexes();
    const domains = try Domains.init(arena.allocator(), .{}, .{ .players = &player_plugin });
    var digests: lightning_rod.Digests = .{};
    var inputs: lightning_rod.Inputs = .{};
    var generators: lightning_rod.Generators = .{};
    const loaded = try WorldBlocks.init(arena.allocator(), .{ .memory = 8 * 1024 * 1024, .loads = 8, .blocks_of = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 } }, .{ .chunks = terrain, .domains = domains, .worlds = catalog, .digests = &digests, .inputs = &inputs });
    const handlers = try RandomTicks.Registry.init(arena.allocator(), .{ .states = 16 });
    const tickable = try handlers.addSet();
    const marker = try handlers.addSet();
    handlers.include(tickable, 1);
    handlers.include(marker, 2);
    var marked: Marked = .{ .loaded = loaded };
    try handlers.register(.{ .selected = tickable, .nodes = &.{ .{ .set = marker }, .{ .offset = .{ .of = 0, .by = .{ 0, 1, 0 } } } } }, .init(Marked, &marked, Marked.run));
    const random = try RandomTicks.init(arena.allocator(), .{ .speed = 255 }, .{ .domains = domains, .chunks = terrain, .world_blocks = loaded, .worlds = catalog, .registry = handlers, .generators = &generators, .inputs = &inputs });
    terrain.attach();
    defer terrain.stop();
    const reader = try terrain.client(.{ .name = "test", .sections = 2 });
    for (0..9) |x| for (0..9) |z| for (0..2) |y| {
        const lease = try reader.acquire(.{ .world = world, .x = @as(i32, @intCast(x)) - 4, .z = @as(i32, @intCast(z)) - 4, .y = @intCast(y) });
        lease.release();
    };
    try terrain.checkpoint(space);
    // Every column's blocks come into memory, and its counts with them.
    for (0..2000) |_| {
        domains.tick();
        try loaded.tick();
        _ = try terrain.generation.processBatch(io);
        try terrain.poll();
        _ = loaded.arrivals.poll();
        try random.tick();
    }
    for (0..3) |x| for (0..3) |z| try std.testing.expect(domains.ticks(.{ .world = world, .x = @as(i32, @intCast(x)) - 1, .z = @as(i32, @intCast(z)) - 1 }));
    for (0..200) |_| {
        domains.tick();
        try loaded.tick();
        try terrain.poll();
        _ = loaded.arrivals.poll();
        try random.tick();
    }
    // No cell has a marker above it, so nothing acts in a world full of tickable cells.
    try std.testing.expectEqual(@as(usize, 0), marked.hits);

    // Markers on eight cells give the eight below them work, and only those.
    var edits: [8]chunks.BlockEdit = undefined;
    for (&edits, 0..) |*edit, index| edit.* = .{ .index = @intCast(4 * 256 + index * 2), .state = 2 };
    try terrain.setBlocks(.{ .world = world, .x = 0, .y = 0, .z = 0 }, &edits);
    for (0..400) |_| {
        domains.tick();
        try loaded.tick();
        try terrain.poll();
        _ = loaded.arrivals.poll();
        try random.tick();
    }
    // Eight cells at 255 picks of 4096 a tick for about 400 ticks.
    try std.testing.expect(marked.hits > 100 and marked.hits < 300);
    try std.testing.expectEqual(@as(usize, 0), marked.misplaced);

    // Columns nothing edited were counted from clean blocks, and their counts were saved.
    var bytes: [chunks.topology.record_max]u8 = undefined;
    var values: [1]?[]const u8 = undefined;
    var complete: [1]bool = undefined;
    var read: records.PackedRead = .{ .bytes = &bytes, .values = &values, .complete = &complete };
    terrain.cache.backend.store.columnRecords(.layer, &.{.{ .world = world, .x = 1, .z = 1 }}, &read);
    try std.testing.expect(values[0] != null);
}

test "every column the store holds is counted once in the background, its record a lone column's count" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = "random-ticks-saved", .io_mode = .standard });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
    defer registry.deinit();
    const space = try store.openSpace(chunks.Chunks.id);
    const terrain = try chunks.Chunks.init(arena.allocator(), io, .{ .edit_sections = 1, .simulation_sections = 27, .cache_sections = 96 }, .{
        .metrics = &registry,
        .storage = space,
        .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}),
    });
    var source: Varied = .{};
    terrain.setSource(chunks.Source.init(&source, Varied.read));
    // Dimensions of different heights, each counted in its own runs.
    const catalog = try Worlds.allocate(arena.allocator(), .{ .maximum = 3 });
    const shapes = [_]struct { name: []const u8, minimum: i32, count: u8 }{ .{ .name = "test:low", .minimum = 0, .count = 2 }, .{ .name = "test:tall", .minimum = -1, .count = 3 }, .{ .name = "test:high", .minimum = 4, .count = 1 } };
    var worlds: [shapes.len]u32 = undefined;
    for (&worlds, shapes) |*id, shape| id.* = try catalog.create(.{ .name = shape.name, .dimension = .{ .name = shape.name, .minimum_section = shape.minimum, .section_count = shape.count } });
    const world = worlds[0];
    // Far from every column saved: none is asked for.
    var player_records = [_]Players.Player{.{ .handle = .{ .index = 0, .generation = 1 }, .world = world, .position = .{ .x = 1608, .y = 4, .z = 1608 } }};
    var player_plugin: Players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try player_plugin.initIndexes(arena.allocator());
    try player_plugin.rebuildIndexes();
    const domains = try Domains.init(arena.allocator(), .{}, .{ .players = &player_plugin });
    var digests: lightning_rod.Digests = .{};
    var inputs: lightning_rod.Inputs = .{};
    var generators: lightning_rod.Generators = .{};
    const loaded = try WorldBlocks.init(arena.allocator(), .{ .memory = 8 * 1024 * 1024, .loads = 8, .blocks_of = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 } }, .{ .chunks = terrain, .domains = domains, .worlds = catalog, .digests = &digests, .inputs = &inputs });
    const handlers = try RandomTicks.Registry.init(arena.allocator(), .{ .states = 16 });
    const tickable = try handlers.addSet();
    const marker = try handlers.addSet();
    handlers.include(tickable, 1);
    handlers.include(marker, 2);
    var quiet: Quiet = .{};
    // A tickable cell acts beside a marker in any of the 26 cells around, in this section or the
    // one above, below or beside.
    try handlers.register(.{ .selected = tickable, .nodes = &.{ .{ .set = marker }, .{ .any = .{ .of = 0, .low = .{ -1, -1, -1 }, .high = .{ 1, 1, 1 } } } } }, .init(Quiet, &quiet, Quiet.run));
    const requests = 16;
    const random = try RandomTicks.init(arena.allocator(), .{ .requests = requests }, .{ .domains = domains, .chunks = terrain, .world_blocks = loaded, .worlds = catalog, .registry = handlers, .generators = &generators, .inputs = &inputs });
    // Counts the same rules under another name, so no record of the server's holds for it.
    const fresh = try terrain.openTopology(arena.allocator(), &handlers.layer, "test:fresh", 16, 64);
    try std.testing.expect(!std.mem.eql(u8, &fresh.fingerprint, &random.topology.fingerprint));
    terrain.attach();
    defer terrain.stop();
    // Saved as an import saves them: written, with no records. Columns either side of zero, as
    // the walk takes them out of order there, and some left out, so runs break and columns
    // beside them hold air.
    const reader = try terrain.client(.{ .name = "test", .sections = 2 });
    const side = 9;
    var saved: usize = 0;
    for (worlds, shapes) |id, shape| for (0..side) |x| for (0..side) |z| {
        if ((x * 7 + z * 3 + id) % 5 == 0) continue;
        saved += 1;
        for (0..shape.count) |y| {
            const lease = try reader.acquire(.{ .world = id, .x = @as(i32, @intCast(x)) - 4, .z = @as(i32, @intCast(z)) - 4, .y = shape.minimum + @as(i32, @intCast(y)) });
            lease.release();
        }
    };
    try terrain.checkpoint(space);

    // However often the terrain thread passes, a tick lets it look at no more columns than may
    // be asked for at once.
    var ticks: usize = 0;
    while (!random.topology.savedDone()) : (ticks += 1) {
        if (ticks == 1000) return error.TestBackgroundCountDidNotFinish;
        domains.tick();
        try loaded.tick();
        try random.tick();
        // Each pass, as a terrain pass where nothing else had work.
        for (0..8) |_| {
            try terrain.poll();
            _ = loaded.arrivals.poll();
            _ = try terrain.countSaved();
        }
    }
    try std.testing.expect(ticks > saved / requests);

    // Each record equals the count of its column asked for alone, which reads every section
    // around it for itself.
    var bytes: [chunks.topology.record_max]u8 = undefined;
    var values: [1]?[]const u8 = undefined;
    var complete: [1]bool = undefined;
    var counts: [chunks.topology.sections_max]u16 = undefined;
    var masks: [chunks.topology.sections_max]chunks.topology.Mask = undefined;
    var fresh_masks: [chunks.topology.sections_max]chunks.topology.Mask = undefined;
    var acted: usize = 0;
    for (worlds, shapes) |id, shape| for (0..side) |x| for (0..side) |z| {
        if ((x * 7 + z * 3 + id) % 5 == 0) continue;
        const column: chunks.topology.Column = .{ .world = id, .x = @as(i32, @intCast(x)) - 4, .z = @as(i32, @intCast(z)) - 4, .minimum = shape.minimum, .count = shape.count };
        const place: chunks.Light.Column = .{ .world = id, .x = column.x, .z = column.z };
        var dependencies: [1]chunks.Light.Dependencies = undefined;
        try terrain.lightDependencies(&.{.{ .column = place, .minimum = shape.minimum, .count = shape.count }}, &dependencies);
        var read: records.PackedRead = .{ .bytes = &bytes, .values = &values, .complete = &complete };
        terrain.cache.backend.store.columnRecords(.layer, &.{place}, &read);
        // Saved under the server's own rules, for the blocks as they are.
        const acting = chunks.topology.decodeRecord(values[0] orelse return error.TestRecordMissing, random.topology.fingerprint, dependencies[0].revisions, column, &counts, &masks) orelse return error.TestRecordStale;
        try std.testing.expectEqual(@as(usize, 1), fresh.request(&.{column}));
        const answer = for (0..200) |_| {
            try terrain.poll();
            if (fresh.take(&fresh_masks)) |found| break found;
        } else return error.TestFreshCountDidNotCome;
        try std.testing.expectEqual(.counted, answer.result);
        try std.testing.expectEqualSlices(u16, answer.counts[0..shape.count], counts[0..shape.count]);
        try std.testing.expectEqual(answer.masks, acting);
        for (fresh_masks[0..acting], masks[0..acting]) |expected, kept| try std.testing.expectEqualSlices(u64, &expected, &kept);
        acted += acting;
    };
    try std.testing.expect(acted > saved);
}

const Across = struct {
    loaded: *WorldBlocks = undefined,
    hits: usize = 0,
    misplaced: usize = 0,
    /// The cells acting only for a marker in another section, one for each axis and one across
    /// a column and a section at once.
    seen: [4]bool = @splat(false),

    const cells = [4]chunks.Position{ .{ .x = 14, .y = 5, .z = 3 }, .{ .x = 4, .y = 15, .z = 7 }, .{ .x = 6, .y = 4, .z = 15 }, .{ .x = 14, .y = 15, .z = 8 } };
    const offsets = [4][3]i8{ .{ 2, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 2, 1, 0 } };

    fn run(self: *Across, hit: Hit) !void {
        self.hits += 1;
        const at = hit.position;
        const acts = for (offsets) |by| {
            if (self.loaded.get(hit.world, .{ .x = at.x + by[0], .y = at.y + by[1], .z = at.z + by[2] }) == 2) break true;
        } else false;
        if (!acts or hit.state != self.loaded.get(hit.world, at)) self.misplaced += 1;
        for (cells, &self.seen) |cell, *seen| if (std.meta.eql(cell, at)) {
            seen.* = true;
        };
    }
};

const Quiet = struct {
    fn run(_: *Quiet, _: Hit) !void {}
};

test "counts kept up by the rows edits reach equal counting every section again" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = "random-ticks-rows", .io_mode = .standard });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
    defer registry.deinit();
    const terrain = try chunks.Chunks.init(arena.allocator(), io, .{ .edit_sections = 1, .simulation_sections = 27, .cache_sections = 96 }, .{
        .metrics = &registry,
        .storage = try store.openSpace(chunks.Chunks.id),
        .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}),
    });
    var source: Source = .{};
    terrain.setSource(chunks.Source.init(&source, Source.read));
    const catalog = try Worlds.allocate(arena.allocator(), .{ .maximum = 1 });
    const world = try catalog.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 2 } });
    var player_records = [_]Players.Player{.{ .handle = .{ .index = 0, .generation = 1 }, .world = world, .position = .{ .x = 8, .y = 4, .z = 8 } }};
    var player_plugin: Players = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try player_plugin.initIndexes(arena.allocator());
    try player_plugin.rebuildIndexes();
    const domains = try Domains.init(arena.allocator(), .{}, .{ .players = &player_plugin });
    var digests: lightning_rod.Digests = .{};
    var inputs: lightning_rod.Inputs = .{};
    var generators: lightning_rod.Generators = .{};
    const loaded = try WorldBlocks.init(arena.allocator(), .{ .memory = 8 * 1024 * 1024, .loads = 8, .blocks_of = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 } }, .{ .chunks = terrain, .domains = domains, .worlds = catalog, .digests = &digests, .inputs = &inputs });
    const handlers = try RandomTicks.Registry.init(arena.allocator(), .{ .states = 16 });
    const tickable = try handlers.addSet();
    const marker = try handlers.addSet();
    const cover = try handlers.addSet();
    handlers.include(tickable, 1);
    handlers.include(marker, 2);
    handlers.include(cover, 3);
    var quiet: Quiet = .{};
    // Grass's shape: a marker in a box around it that nothing covers.
    try handlers.register(.{ .selected = tickable, .nodes = &.{
        .{ .set = marker },
        .{ .set = cover },
        .{ .offset = .{ .of = 1, .by = .{ 0, 1, 0 } } },
        .{ .not = 2 },
        .{ .both = .{ 0, 3 } },
        .{ .any = .{ .of = 4, .low = .{ -2, -3, -1 }, .high = .{ 1, 2, 2 } } },
    } }, .init(Quiet, &quiet, Quiet.run));
    const random = try RandomTicks.init(arena.allocator(), .{ .speed = 3 }, .{ .domains = domains, .chunks = terrain, .world_blocks = loaded, .worlds = catalog, .registry = handlers, .generators = &generators, .inputs = &inputs });
    terrain.attach();
    defer terrain.stop();
    for (0..1500) |_| {
        domains.tick();
        try loaded.tick();
        _ = try terrain.generation.processBatch(io);
        try terrain.poll();
        _ = loaded.arrivals.poll();
        try random.tick();
    }
    var prng: std.Random.DefaultPrng = .init(0x726f7773);
    const draw = prng.random();
    const workspace = try arena.allocator().create(chunks.layer.Workspace);
    var checked: usize = 0;
    var acting: usize = 0;
    for (0..200) |_| {
        // Edits near borders of the columns that tick, several in a section at times.
        var edits: [12]@import("world_blocks").Edit = undefined;
        const count = 1 + draw.uintLessThan(usize, edits.len);
        for (edits[0..count]) |*edit| edit.* = .{
            .position = .{ .x = draw.intRangeLessThan(i32, -20, 36), .y = draw.intRangeLessThan(i32, 0, 32), .z = draw.intRangeLessThan(i32, -20, 36) },
            .state = draw.uintLessThan(u16, 4),
        };
        try loaded.set(world, edits[0..count], .{});
        domains.tick();
        try loaded.tick();
        try random.tick();
        for (random.column_states, 0..) |state, index| {
            if (!random.live.isSet(index) or state.asking) continue;
            for (0..state.count) |offset| {
                const y = state.minimum + @as(i32, @intCast(offset));
                var around: chunks.layer.Neighbourhood = @splat(null);
                for (&around, 0..) |*section, at| {
                    const found = loaded.place(state.world, state.x + @as(i32, @intCast(at % 3)) - 1, y + @as(i32, @intCast(at / 9)) - 1, state.z + @as(i32, @intCast(at / 3 % 3)) - 1) orelse continue;
                    section.* = .{ .cells = loaded.view(found).blocks };
                }
                var expected: [64]u64 = undefined;
                const expected_count = handlers.layer.evaluate(workspace, &around, &expected);
                try std.testing.expectEqual(expected_count, state.counts[offset]);
                if (expected_count != 0) try std.testing.expectEqualSlices(u64, &expected, &random.slots.at(state.slots[offset]).mask);
                checked += 1;
                acting += @intFromBool(expected_count != 0);
            }
        }
    }
    try std.testing.expect(checked > 2000 and acting > 500);
}
