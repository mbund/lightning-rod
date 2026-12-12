const test_blocks = @import("test_blocks.zig");
const std = @import("std");
const Domains = @import("domains").domains.Domains;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const chunks = @import("chunks");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const worlds = @import("worlds");
const game_data = @import("game_data");
const network = @import("networking");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const packets = @import("minecraft_packets");
const Players = @import("players").players.Players;
const Lighting = @import("lighting.zig").Lighting;
const Streaming = @import("streaming.zig").Streaming;
const BlockSynchronization = @import("block_sync.zig").BlockSynchronization;
const Terrain = @import("terrain.zig").Terrain;
const section_views = @import("lighting").section_views;

/// Sections streaming and the lighting solver each read at once in these pipelines.
const load_budget = 24;
/// The default edit and simulation budgets, streaming, the solver and block sync, and one
/// column more that nothing holds.
const load_cache = 24 + 64 + 2 * load_budget + 8 + 24;
const wire = @import("wire_1_21_5");

// Prepared packets are zlib streams. The oracle needs only the id and coordinates at their start.
var prefix_history: [std.compress.flate.max_window_len]u8 = undefined;
var prefix_bytes: [16]u8 = undefined;

fn packetPrefix(packet: sessions.Service.Taken) ![]const u8 {
    if (packet.meta.decoded == 0) return packet.bytes;
    var input: std.Io.Reader = .fixed(packet.bytes);
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &prefix_history);
    const length = @min(prefix_bytes.len, packet.meta.decoded);
    inflate.reader.readSliceAll(prefix_bytes[0..length]) catch return error.InvalidPreparedHeader;
    return prefix_bytes[0..length];
}

pub const Scene = struct {
    empty: bool = false,
    /// The column at the origin holds noise in eight sections, too much for a small page.
    noisy: bool = false,
    /// Section 4 of every column is stone round a coal ore at its middle, which the hull hides.
    buried: bool = false,

    pub const buried_ore: usize = 8 * 256 + 8 * 16 + 8;

    pub fn read(self: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| {
            request.output[0] = 3;
            for (0..64) |cell| std.mem.writeInt(u16, request.output[1 + cell * 2 ..][0..2], @intCast(game_data.registry.biomeId("minecraft:plains").?), .little);
            const blocks = request.output[chunks.encoding.biome_header_bytes..];
            if (self.buried and request.section.y == 4) {
                blocks[0] = 1;
                for (0..4096) |local| {
                    const value = if (local == buried_ore) game_data.registry.blockStateId("minecraft:coal_ore").? else game_data.registry.block_stone_default_state;
                    std.mem.writeInt(u16, blocks[1 + local * 2 ..][0..2], @intCast(value), .little);
                }
                request.result = chunks.encoding.maximum_decoded_bytes;
                continue;
            }
            if (self.buried) {
                request.result = chunks.encoding.biome_header_bytes + chunks.uniform(0, blocks);
                continue;
            }
            if (self.noisy and request.section.x == 0 and request.section.z == 0 and request.section.y >= 0 and request.section.y < 8) {
                blocks[0] = 1;
                var prng: std.Random.DefaultPrng = .init(@intCast(request.section.y + 1));
                for (0..4096) |local| std.mem.writeInt(u16, blocks[1 + local * 2 ..][0..2], prng.random().intRangeAtMost(u16, 1, 4000), .little);
                request.result = chunks.encoding.maximum_decoded_bytes;
                continue;
            }
            if (self.empty or request.section.y != 4) {
                request.result = chunks.encoding.biome_header_bytes + chunks.uniform(0, blocks);
                continue;
            }
            blocks[0] = 1;
            for (0..4096) |local| std.mem.writeInt(u16, blocks[1 + local * 2 ..][0..2], state(request.section, local), .little);
            request.result = chunks.encoding.maximum_decoded_bytes;
        }
    }

    pub fn state(section: chunks.Section, local: usize) u16 {
        if (section.y != 4) return 0;
        if (local / 256 == 0) return @intCast(game_data.registry.block_stone_default_state);
        const seed = @as(i64, section.x) * 31 + @as(i64, section.z) * 17 + section.world;
        if (local == 8 * 256 + 8 * 16 + 8 and @mod(seed, 3) == 0) return @intCast(game_data.registry.block_glowstone_default_state);
        if (local / 256 == 1 and @mod(seed + @as(i64, @intCast(local)), 7) == 0) return @intCast(game_data.registry.block_glass_default_state);
        return 0;
    }
};

const Sink = struct {
    pub fn notify(_: *Sink, _: std.Io) void {}
    pub fn queueReceive(_: *Sink, _: std.Io, _: network.Handle, _: []u8) network.QueueError!void {
        unreachable;
    }
    pub fn queueSend(_: *Sink, _: std.Io, _: network.Handle, _: []const std.posix.iovec_const) network.QueueError!void {
        unreachable;
    }
    pub fn close(_: *Sink, _: std.Io, _: network.Handle, _: network.CloseReason) void {
        unreachable;
    }
    pub fn releaseConnection(_: *Sink, _: std.Io, _: network.Handle) void {
        unreachable;
    }
    pub fn submit(_: *Sink, _: std.Io) !void {
        unreachable;
    }
    pub fn poll(_: *Sink, _: std.Io, _: ?std.Io.Timeout, _: []network.Event) !usize {
        unreachable;
    }
};

test "cold lighting streams progress across separated player groups" {
    var buffer: [256]u8 = undefined;
    var output: std.Io.Writer.Discarding = .init(&buffer);
    try lightingLoad(.{ .players = 8, .spread = true, .sections = 24 }, &output.writer);
}

test "cold lighting streams do not block a ready player behind a paused generator" {
    // The solver holds two windows of these one-section worlds, so one waiting on the paused
    // generator leaves room for the other.
    const light_budget = 2 * section_views.window_columns * section_views.window_columns;
    for ([_]usize{ 1, 16 }) |pages| {
        const io = std.testing.io;
        var directory = std.testing.tmpDir(.{});
        defer directory.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{});
        defer registry.deinit();
        var path: [256]u8 = undefined;
        var store = try storage.Store.init(std.testing.allocator, io, .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/independent-streams", .{directory.sub_path}) });
        defer store.deinit();
        const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 2 }, .{ .storage = try store.openSpace("worlds") });
        for ([_][]const u8{ "test:cold", "test:ready" }) |name| _ = try dimensions.create(.{ .name = name, .dimension = .{ .name = name, .minimum_section = 0, .section_count = 1, .skylight = false } });
        var catalog = try protocols.Default.init(allocator);
        defer catalog.deinit(allocator);
        var sink: Sink = .{};
        const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 2, .pages = pages, .page_bytes = 128 * 1024, .protocols = &catalog.values });
        defer service.deinit();
        var player_records: [2]Players.Player = undefined;
        for (&player_records, 0..) |*player, index| {
            player.* = .{ .handle = .{ .index = index, .generation = 1 }, .uuid = index + 1, .world = @intCast(index), .stage = .ready, .loaded = true, .position = .{ .x = 0.5, .y = 8, .z = 0.5 }, .protocol = catalog.values[0].number };
            service.credit[index].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
        }
        var players: Players = .{ .deps = undefined, .config = .{ .maximum = player_records.len, .render_distance = 1 }, .spawn_world = 0, .records = &player_records, .dig_handlers = &.{} };
        try players.initIndexes(allocator);
        try players.rebuildIndexes();
        const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache - load_budget + light_budget, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace(chunks.Chunks.id), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
        // The ready world holds every column the tile windows of its player's view read.
        for (0..100) |index| {
            const position: chunks.Position = .{ .x = (@as(i32, @intCast(index % 10)) - 5) * 16, .y = 0, .z = (@as(i32, @intCast(index / 10)) - 5) * 16 };
            try terrain.setBlock(1, position, game_data.registry.block_stone_default_state);
            try terrain.setBlock(1, position, 0);
        }
        var source: Scene = .{ .empty = true };
        terrain.setSource(chunks.Source.init(&source, Scene.read));
        const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
        const block_properties = try test_blocks.vanilla(allocator);
        const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget, .occlusion = false, .fallback_biome = @intCast(game_data.registry.biomeId("minecraft:plains").?) }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = light_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
        defer service.unsubscribeOutput(streaming.changed);
        defer terrain.unsubscribeReady(streaming.changed);
        terrain.attach();
        defer terrain.stop();
        terrain.generation.parallel.store(true, .release);
        bounded.fail_index = bounded.alloc_index;
        bounded.resize_fail_index = bounded.resize_index;
        service.beginTick();
        streaming.endTick(true);
        service.endTick(true);
        var deliveries: [2]usize = @splat(0);
        var chunk_id: ?i32 = null;
        inline for (protocols.implementations) |Version| if (Version.protocol_number == catalog.values[0].number) {
            chunk_id = Version.Protocol.play.toClient.packetId(.level_chunk_with_light);
        };
        for (0..2) |phase| {
            if (phase == 1) terrain.generation.parallel.store(false, .release);
            for (0..32) |_| {
                if (phase == 1) {
                    _ = try terrain.generation.processBatch(io);
                    try terrain.poll();
                }
                service.beginTick();
                streaming.endTick(true);
                service.endTick(true);
                _ = try streaming.poll(io);
                var output = service.outputBatch();
                while (output.next()) |packet| {
                    streaming.clientsTook(packet);
                    const header = try wire.play.toClient.readHeader(try packetPrefix(packet));
                    var recipients = packet.recipients.iterator();
                    while (recipients.next()) |handle| {
                        if (header.id == chunk_id.?) deliveries[handle.index] += 1;
                    }
                }
            }
            try std.testing.expectEqual(if (phase == 0) @as(usize, 0) else Streaming.Horizon.count(players.config.render_distance), deliveries[0]);
            try std.testing.expectEqual(Streaming.Horizon.count(players.config.render_distance), deliveries[1]);
            try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
            if (phase == 0) try std.testing.expect(terrain.generation.queued_count > 0);
        }
        try std.testing.expect(!bounded.has_induced_failure);
    }
}

const LightingLoad = struct { players: usize, spread: bool, sections: u16 };

fn lightingLoad(scenario: LightingLoad, output: *std.Io.Writer) !void {
    const io = std.testing.io;
    const count = scenario.players;
    const spread = scenario.spread;
    const section_count = scenario.sections;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/lighting-load", .{directory.sub_path});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = bounded.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256, .detailed_timers = true });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const resources = try records.Workspaces.init(allocator, io, .{});
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:lighting", .dimension = .{ .name = "test:dimension", .minimum_section = if (section_count == 1) 4 else -4, .section_count = section_count, .skylight = true } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = count, .pages = 32, .page_bytes = 128 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        service.deinit();
    }
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    const player_records = try allocator.alloc(Players.Player, count);
    for (player_records, 0..) |*player, index| {
        const group = if (spread) index % 4 else 0;
        player.* = .{ .handle = .{ .index = index, .generation = 1 }, .uuid = index + 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = @as(f64, @floatFromInt(group * 256)), .y = 65, .z = 0 }, .protocol = catalog.values[index % catalog.values.len].number };
        service.credit[index].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    }
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = count, .render_distance = 2 }, .spawn_world = world, .records = player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = resources });
    var source: Scene = .{};
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const block_properties = try test_blocks.vanilla(allocator);
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer service.unsubscribeOutput(streaming.changed);
    defer terrain.unsubscribeReady(streaming.changed);
    const blocks = try BlockSynchronization.init(allocator, io, .{ .metrics = &registry, .chunks = terrain, .players = &players, .streaming = streaming, .sessions = service, .packets = encoding, .worlds = dimensions }, .{});
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .blocks = blocks, .io = io };
    background.start();
    defer background.stop();
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    const started = std.Io.Clock.now(.cpu_thread, io).nanoseconds;
    var passes: usize = 0;
    var packet_count: usize = 0;
    var deliveries: usize = 0;
    for (0..2) |phase| {
        if (phase != 0) {
            for (player_records) |*player| player.position.x += 16;
            try players.rebuildIndexes();
        }
        var complete = false;
        for (0..1024) |_| {
            passes += 1;
            service.beginTick();
            const groups = if (spread) @min(count, 4) else 1;
            for (0..groups) |group| try terrain.setBlock(world, .{ .x = @intCast(group * 256 + 8), .y = 72, .z = 8 }, if (passes % 2 == 0) 0 else @intCast(game_data.registry.block_glowstone_default_state));
            streaming.endTick(true);
            blocks.endTick(true);
            service.endTick(true);
            // Each observer gets a background turn before the next simulation mutation.
            for (0..count) |_| {
                try background.poll();
                while (try terrain.generation.processOne(io)) {}
                try terrain.poll();
                var output_batch = service.outputBatch();
                while (output_batch.next()) |packet| {
                    streaming.clientsTook(packet);
                    packet_count += 1;
                    deliveries += packet.recipients.len;
                }
                try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
            }
            complete = true;
            for (streaming.streams, player_records) |stream, player| {
                const center = Streaming.View.capture(player).center;
                complete = complete and stream.setup == .streaming and stream.cursor == 25 and stream.center.x == center.x and stream.center.z == center.z;
            }
            if (complete) break;
        }
        if (!complete) {
            std.debug.print("stream stalled players={d} spread={} sections={d} phase={d} cursor={d} queued={d} copied={d} decoded={d}\n", .{ count, spread, section_count, phase, streaming.streams[0].cursor, terrain.generation.queued_count, std.mem.count(bool, &streaming.deps.lighting.tiles.copied, &.{true}), streaming.deps.lighting.tiles.work.decoded_sections });
            return error.LightingStreamStalled;
        }
    }
    // Stop edits and drain the remaining light notifications to check eventual delivery.
    var settled = false;
    for (0..512) |_| {
        service.beginTick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        try background.poll();
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        var output_batch = service.outputBatch();
        while (output_batch.next()) |packet| {
            streaming.clientsTook(packet);
            packet_count += 1;
            deliveries += packet.recipients.len;
        }
        settled = streaming.lightSettled();
        if (settled) break;
    }
    try std.testing.expect(settled);
    try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
    const elapsed = std.Io.Clock.now(.cpu_thread, io).nanoseconds - started;
    const work = streaming.deps.lighting.tiles.work;
    try output.print("{d:>7} {s:<9} {d:>8} {d:>6} {d:>7} {d:>10} {d:>8} {d:>7} {d:>8} {d:>6.2}\n", .{ count, if (spread) "spread" else "clustered", section_count, passes, packet_count, deliveries, work.relights, work.decoded_sections, work.retained_columns, @as(f64, @floatFromInt(elapsed)) / 1_000_000 });
    try output.flush();
}

/// What one client holds for a column, by layer and light section. Section zero is the
/// one below the world.
const ClientLight = struct {
    const sections_max = 8;
    layers: [2][sections_max][2048]u8,

    /// Applies one light update exactly as a client does. Sections the packet does not
    /// name keep what the client had.
    fn apply(self: *ClientLight, data: []const u8, count: usize) !void {
        var reader = std.Io.Reader.fixed(data);
        var masks: [4]u64 = undefined;
        for (&masks) |*mask| {
            if (try reader.takeLeb128(u32) != 1) return error.InvalidLightMask;
            mask.* = try reader.takeInt(u64, .big);
        }
        // Sky arrays come first on the wire. Layer one is sky.
        for ([_]usize{ 1, 0 }, 0..) |layer, order| {
            if (masks[order] & masks[order + 2] != 0 or (masks[order] | masks[order + 2]) >> @intCast(count) != 0) return error.InvalidLightMask;
            if (try reader.takeLeb128(u32) != @popCount(masks[order])) return error.InvalidLightCount;
            for (0..count) |section| {
                const bit = @as(u64, 1) << @intCast(section);
                if (masks[order] & bit != 0) {
                    if (try reader.takeLeb128(u32) != 2048) return error.InvalidLightArray;
                    @memcpy(&self.layers[layer][section], try reader.take(2048));
                } else if (masks[order + 2] & bit != 0) @memset(&self.layers[layer][section], 0);
            }
        }
        if (reader.seek != data.len) return error.TrailingLightData;
    }
};

test "edited light reaches holders at the edge of their view exactly, and only where it changed" {
    const io = std.testing.io;
    const count = 2;
    const radius = 2;
    const window = 2 * radius + 1;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/edited-light", .{directory.sub_path});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const resources = try records.Workspaces.init(allocator, io, .{});
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 3, .section_count = 3, .skylight = true };
    const world = try dimensions.create(.{ .name = "test:edited", .dimension = dimension });
    const light_sections = dimension.sectionCount() + 2;
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = count, .pages = 32, .page_bytes = 128 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        service.deinit();
    }
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    const player_records = try allocator.alloc(Players.Player, count);
    for (player_records, 0..) |*player, index| {
        player.* = .{ .handle = .{ .index = index, .generation = 1 }, .uuid = index + 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 8, .y = 70, .z = 8 }, .protocol = catalog.values[0].number };
        service.credit[index].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    }
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = count, .render_distance = radius, .simulation_distance = radius }, .spawn_world = world, .records = player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache + 144, .cache_groups = 8 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = resources });
    var source: Scene = .{};
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const light_rules = try test_blocks.vanilla(allocator);
    const domains = try Domains.init(allocator, .{}, .{ .players = &players });
    const loaded = try WorldBlocks.init(allocator, .{ .memory = 64 * 1024 * 1024, .loads = 8, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = terrain, .domains = domains, .worlds = dimensions });
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget, .occlusion = false, .fallback_biome = @intCast(game_data.registry.biomeId("minecraft:plains").?) }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = light_rules, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = light_rules, .chunks = terrain, .worlds = dimensions, .world_blocks = loaded }) });
    defer service.unsubscribeOutput(streaming.changed);
    defer terrain.unsubscribeReady(streaming.changed);
    const blocks = try BlockSynchronization.init(allocator, io, .{ .metrics = &registry, .chunks = terrain, .players = &players, .streaming = streaming, .sessions = service, .packets = encoding, .worlds = dimensions }, .{});
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .blocks = blocks, .io = io };
    background.start();
    defer background.stop();
    var light_id: ?i32 = null;
    inline for (protocols.implementations) |Version| if (Version.protocol_number == catalog.values[0].number) {
        light_id = Version.Protocol.play.toClient.packetId(.light_update);
    };
    const reference = try @import("lighting.zig").Workspace.init(allocator, try terrain.client(.{ .name = "lighting", .sections = @min(192, terrain.unbudgeted()) }), light_rules.light);
    const clients = try allocator.alloc(ClientLight, count * window * window);
    const truth = try allocator.create(ClientLight);
    const Harness = struct {
        fn slot(player: usize, x: i32, z: i32) usize {
            return player * window * window + @as(usize, @intCast(z + radius)) * window + @as(usize, @intCast(x + radius));
        }

        /// A column with a neighbour the players are not sent, whose light their clients cannot
        /// work out: vanilla's tracked border. Clients relight the rest from block changes.
        fn border(x: i32, z: i32) bool {
            return @abs(x) == radius or @abs(z) == radius;
        }
    };

    // Deliver the whole horizon to both players before any edit.
    var delivered = false;
    for (0..2048) |_| {
        service.beginTick();
        domains.tick();
        try loaded.tick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        try background.poll();
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        var output = service.outputBatch();
        while (output.next()) |taken| streaming.clientsTook(taken);
        delivered = true;
        for (streaming.streams) |stream| delivered = delivered and stream.setup == .streaming and stream.cursor == Streaming.Horizon.count(radius);
        if (delivered and !streaming.pending) break;
    }
    try std.testing.expect(delivered);

    const glowstone: u16 = @intCast(game_data.registry.block_glowstone_default_state);
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    const glass: u16 = @intCast(game_data.registry.block_glass_default_state);
    const Edit = struct { x: i32, y: i32, z: i32, state: u16 };
    // Each round is one tick, or two ticks the streaming thread sees together.
    const scripted = [_][]const []const Edit{
        // Two sources in neighbouring columns in one tick. Each alone would hide the other's
        // effect on the cells between them.
        &.{&.{ .{ .x = 15, .y = 70, .z = 8, .state = glowstone }, .{ .x = 17, .y = 70, .z = 8, .state = glowstone } }},
        // The same pair again, split over two ticks whose patches are sent together.
        &.{ &.{.{ .x = 15, .y = 70, .z = 8, .state = 0 }}, &.{.{ .x = 17, .y = 70, .z = 8, .state = 0 }} },
        &.{ &.{.{ .x = 0, .y = 75, .z = 15, .state = glowstone }}, &.{.{ .x = -1, .y = 75, .z = 16, .state = glowstone }} },
        // A cell written twice before its light is sent.
        &.{ &.{.{ .x = 0, .y = 75, .z = 15, .state = stone }}, &.{.{ .x = 0, .y = 75, .z = 15, .state = 0 }} },
        // Glass lights like air. A roof block dims only what is under it.
        &.{&.{ .{ .x = 5, .y = 80, .z = 5, .state = glass }, .{ .x = 20, .y = 90, .z = 20, .state = stone } }},
        &.{&.{ .{ .x = -1, .y = 75, .z = 16, .state = 0 }, .{ .x = 20, .y = 90, .z = 20, .state = 0 } }},
        // One tick with a patch where light is stored and an edit where none is. The
        // mail then carries sections for some columns and only the names of others.
        &.{&.{ .{ .x = 8, .y = 72, .z = 8, .state = glowstone }, .{ .x = 40, .y = 72, .z = 40, .state = glowstone } }},
        &.{&.{ .{ .x = 8, .y = 72, .z = 8, .state = 0 }, .{ .x = 40, .y = 72, .z = 40, .state = stone }, .{ .x = -24, .y = 72, .z = 40, .state = glowstone } }},
    };
    var random: u64 = 0x1f2e3d4c5b6a7988;
    var light_packets: usize = 0;
    var edited_columns: usize = 0;
    var generated: [2][6]Edit = undefined;
    for (0..scripted.len + 14) |round| {
        // The model starts from the truth once. Afterwards only packets may change it.
        if (round == 0) for (0..count) |player| {
            for (0..window * window) |index| {
                const x = @as(i32, @intCast(index % window)) - radius;
                const z = @as(i32, @intCast(index / window)) - radius;
                try solveColumn(reference, terrain, io, world, x, z, dimension, &clients[Harness.slot(player, x, z)]);
            }
        };
        var ticks: [2][]const Edit = undefined;
        var tick_count: usize = 0;
        if (round < scripted.len) {
            for (scripted[round]) |tick| {
                ticks[tick_count] = tick;
                tick_count += 1;
            }
        } else {
            tick_count = 1 + (round % 2);
            for (generated[0..tick_count], ticks[0..tick_count]) |*list, *tick| {
                for (list) |*edit| {
                    random ^= random << 13;
                    random ^= random >> 7;
                    random ^= random << 17;
                    // Cluster around the borders of the centre column, where light crosses.
                    edit.* = .{
                        .x = @as(i32, @intCast(random % 26)) - 5,
                        .y = 64 + @as(i32, @intCast((random >> 8) % 30)),
                        .z = @as(i32, @intCast((random >> 16) % 26)) - 5,
                        .state = switch ((random >> 24) % 5) {
                            0, 1 => glowstone,
                            2 => stone,
                            3 => glass,
                            else => 0,
                        },
                    };
                }
                tick.* = list;
            }
        }
        var touched: [2 * 6][2]i32 = undefined;
        var touched_count: usize = 0;
        for (ticks[0..tick_count]) |tick| {
            service.beginTick();
            domains.tick();
            try loaded.tick();
            for (tick) |edit| {
                try terrain.setBlock(world, .{ .x = edit.x, .y = edit.y, .z = edit.z }, edit.state);
                const column = [2]i32{ @divFloor(edit.x, 16), @divFloor(edit.z, 16) };
                var seen = false;
                for (touched[0..touched_count]) |other| seen = seen or std.meta.eql(other, column);
                if (!seen) {
                    touched[touched_count] = column;
                    touched_count += 1;
                }
            }
            streaming.endTick(true);
            blocks.endTick(true);
            service.endTick(true);
        }
        edited_columns += touched_count;
        var settled = false;
        for (0..512) |_| {
            try background.poll();
            while (try terrain.generation.processOne(io)) {}
            try terrain.poll();
            var output = service.outputBatch();
            while (output.next()) |packet| {
                streaming.clientsTook(packet);
                const header = try wire.play.toClient.readHeader(try packetPrefix(packet));
                var body = std.Io.Reader.fixed(header.body);
                const is_light = header.id == light_id.?;
                const x: i32 = if (is_light) @bitCast(try body.takeLeb128(u32)) else 0;
                const z: i32 = if (is_light) @bitCast(try body.takeLeb128(u32)) else 0;
                light_packets += @intFromBool(is_light);
                var recipients = packet.recipients.iterator();
                while (recipients.next()) |handle| {
                    if (!is_light) continue;
                    // An update may only name a column around an edit of this round.
                    var near = false;
                    for (touched[0..touched_count]) |column| near = near or (@abs(x - column[0]) <= 1 and @abs(z - column[1]) <= 1);
                    try std.testing.expect(near);
                    try std.testing.expect(Harness.border(x, z));
                    try clients[Harness.slot(handle.index, x, z)].apply(header.body[body.seek..], light_sections);
                }
            }
            settled = !streaming.pending and streaming.lightSettled();
            if (settled) break;
            service.beginTick();
            domains.tick();
            try loaded.tick();
            streaming.endTick(true);
            blocks.endTick(true);
            service.endTick(true);
        }
        try std.testing.expect(settled);
        for (0..window * window) |index| {
            const x = @as(i32, @intCast(index % window)) - radius;
            const z = @as(i32, @intCast(index / window)) - radius;
            try solveColumn(reference, terrain, io, world, x, z, dimension, truth);
            for (0..count) |player| {
                try std.testing.expect(streaming.visibleView(player, streaming.views[player], world, x, z));
                const client = &clients[Harness.slot(player, x, z)];
                // The client relit it from the block changes it was sent.
                if (!Harness.border(x, z)) client.* = truth.*;
                for (0..2) |layer| for (0..light_sections) |section| {
                    if (std.mem.eql(u8, &truth.layers[layer][section], &client.layers[layer][section])) continue;
                    std.debug.print("stale light round={d} player={d} column={d},{d} layer={d} section={d}\n", .{ round, player, x, z, layer, section });
                    return error.StaleClientLight;
                };
            }
        }
    }
    // Updating all nine columns around each edit for both players would take far more.
    try std.testing.expect(light_packets != 0);
    try std.testing.expect(streaming.light_edit_counts.relit_by_client.value() != 0);
    try std.testing.expect(light_packets < edited_columns * 4);
    try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
}

fn solveColumn(workspace: *@import("lighting.zig").Workspace, terrain: *chunks.Chunks, io: std.Io, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, output: *ClientLight) !void {
    var solved = false;
    for (0..256) |_| {
        solved = try workspace.prepare(terrain, world, x, z, dimension, 0);
        if (solved) break;
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
    }
    if (!solved) return error.LightingDidNotSettle;
    for (0..2) |layer| for (0..dimension.sectionCount() + 2) |section| {
        workspace.engine.packSection(if (layer == 0) .block else .sky, workspace.targetSection(section), &output.layers[layer][section]);
    };
}

test "a column larger than a page goes alone with room for it, and its player stays" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var path: [256]u8 = undefined;
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/large-column", .{directory.sub_path}) });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:large", .dimension = .{ .name = "test:dimension", .minimum_section = -4, .section_count = 24, .skylight = true } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    // A page block changes still fit in, and the noisy column does not.
    const page_bytes = 20 * 1024;
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 1, .pages = 16, .page_bytes = page_bytes, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        var remaining = service.outputBatch();
        while (remaining.next()) |_| {}
        service.deinit();
    }
    var player_records: [1]Players.Player = .{.{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 8.5, .y = 140, .z = 8.5 }, .protocol = catalog.values[0].number }};
    service.credit[0].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = 1, .render_distance = 2 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    var source: Scene = .{ .noisy = true };
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    const block_properties = try test_blocks.vanilla(allocator);
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer service.unsubscribeOutput(streaming.changed);
    defer terrain.unsubscribeReady(streaming.changed);
    const blocks = try BlockSynchronization.init(allocator, io, .{ .metrics = &registry, .chunks = terrain, .players = &players, .streaming = streaming, .sessions = service, .packets = encoding, .worlds = dimensions }, .{});
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .blocks = blocks, .io = io };
    background.start();
    defer background.stop();
    var largest: usize = 0;
    for (0..2048) |_| {
        service.beginTick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        try background.poll();
        var taken = service.outputBatch();
        while (taken.next()) |packet| {
            largest = @max(largest, packet.bytes.len);
            streaming.clientsTook(packet);
        }
        // The first column a player is sent is the one it stands in.
        if (streaming.streams[0].delivered != 0) break;
    } else return error.ColumnNeverSent;
    try std.testing.expect(largest > page_bytes);
    try std.testing.expectEqual(@as(u64, 0), streaming.deliveries.oversized_columns.value());
    try std.testing.expectEqual(@as(u32, 0), service.disconnects[0].load(.acquire));
}

test "a column within reach goes out with the true blocks the hull would hide" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var path: [256]u8 = undefined;
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/reach-truth", .{directory.sub_path}) });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:reach", .dimension = .{ .name = "test:dimension", .minimum_section = -4, .section_count = 24, .skylight = true } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 1, .pages = 16, .page_bytes = 64 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        var remaining = service.outputBatch();
        while (remaining.next()) |_| {}
        service.deinit();
    }
    // Standing on section 4, whose ore is within reach of its eyes.
    var player_records: [1]Players.Player = .{.{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 8.5, .y = 80, .z = 8.5 }, .protocol = catalog.values[0].number }};
    service.credit[0].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = 1, .render_distance = 2 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    var source: Scene = .{ .buried = true };
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    const block_properties = try test_blocks.vanilla(allocator);
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer service.unsubscribeOutput(streaming.changed);
    defer terrain.unsubscribeReady(streaming.changed);
    const blocks = try BlockSynchronization.init(allocator, io, .{ .metrics = &registry, .chunks = terrain, .players = &players, .streaming = streaming, .sessions = service, .packets = encoding, .worlds = dimensions }, .{});
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .blocks = blocks, .io = io };
    background.start();
    defer background.stop();
    for (0..2048) |_| {
        service.beginTick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        try background.poll();
        var taken = service.outputBatch();
        while (taken.next()) |packet| streaming.clientsTook(packet);
        // The first column a player is sent is the one it stands in.
        if (streaming.streams[0].delivered != 0) break;
    } else return error.ColumnNeverSent;
    const offset = 4 - -4;
    const held = streaming.heldColumn(0, Streaming.View.capture(player_records[0]), .{ .x = 0, .z = 0 }) orelse return error.ColumnNotHeld;
    // Its eye block at 81 reaches 76 to 86: section 4 and the air of section 5 above it.
    try std.testing.expectEqual(@as(u32, 0b11) << offset, held.truthful);
    // The section the packet was written from, word for word.
    const section = streaming.truth_frame.terrain[offset].?.view();
    const words = try std.testing.allocator.create([8192]u8);
    defer std.testing.allocator.destroy(words);
    const states = try std.testing.allocator.create([4096]u16);
    defer std.testing.allocator.destroy(states);
    try section.materialize(&streaming.encoding.word_decoder, words, states);
    try std.testing.expectEqual(@as(u16, @intCast(game_data.registry.blockStateId("minecraft:coal_ore").?)), states[Scene.buried_ore]);
    try std.testing.expectEqual(@as(u16, @intCast(game_data.registry.block_stone_default_state)), states[Scene.buried_ore + 1]);
}

test "a player falling through an opened section holds every section around its eyes" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var path: [256]u8 = undefined;
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/falling-near", .{directory.sub_path}) });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const minimum = -4;
    const world = try dimensions.create(.{ .name = "test:falling", .dimension = .{ .name = "test:dimension", .minimum_section = minimum, .section_count = 24, .skylight = true } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 1, .pages = 16, .page_bytes = 64 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        var remaining = service.outputBatch();
        while (remaining.next()) |_| {}
        service.deinit();
    }
    // Standing on section 4, all stone but for its ore, so the sections under it are hidden.
    var player_records: [1]Players.Player = .{.{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 8.5, .y = 80, .z = 8.5 }, .protocol = catalog.values[0].number }};
    service.credit[0].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = 1, .render_distance = 2 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    var source: Scene = .{ .buried = true };
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    const block_properties = try test_blocks.vanilla(allocator);
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer service.unsubscribeOutput(streaming.changed);
    defer terrain.unsubscribeReady(streaming.changed);
    const blocks = try BlockSynchronization.init(allocator, io, .{ .metrics = &registry, .chunks = terrain, .players = &players, .streaming = streaming, .sessions = service, .packets = encoding, .worlds = dimensions }, .{});
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .blocks = blocks, .io = io };
    background.start();
    defer background.stop();
    const below = 3 - minimum;
    for (0..4096) |_| {
        service.beginTick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        try background.poll();
        var taken = service.outputBatch();
        while (taken.next()) |packet| streaming.clientsTook(packet);
        const held = streaming.heldColumn(0, Streaming.View.capture(player_records[0]), .{ .x = 0, .z = 0 }) orelse continue;
        // Settled: its visibility solved, every column it is owed sent and nothing left to make.
        const settled = streaming.sources[0].known and streaming.geometry.ready(0) and streaming.producing == null and !streaming.pending;
        if (settled and held.ready and held.occluded & (@as(u32, 1) << below) != 0) break;
    } else return error.SectionBelowNeverHidden;

    // The section under its feet opens all at once, and it falls as vanilla's gravity takes it.
    const edits = try allocator.create([4096]chunks.BlockEdit);
    for (edits, 0..) |*edit, index| edit.* = .{ .index = @intCast(index), .state = 0 };
    try terrain.setBlocks(.{ .world = world, .x = 0, .y = 4, .z = 0 }, edits);
    var velocity: f64 = 0;
    while (player_records[0].position.y > 40) {
        player_records[0].position.y += velocity;
        velocity = (velocity - 0.08) * 0.98;
        try players.rebuildIndexes();
        service.beginTick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        try background.poll();
        var taken = service.outputBatch();
        while (taken.next()) |packet| streaming.clientsTook(packet);
        const view = Streaming.View.capture(player_records[0]);
        const eye = view.eyeSection().y - minimum;
        const near = @as(u32, 0b111) << @intCast(eye - 1);
        const held = streaming.heldColumn(0, view, .{ .x = 0, .z = 0 }) orelse return error.ColumnNotHeld;
        if (held.occluded & near != 0) return error.FellIntoHiddenSection;
    }
}

test "streaming movement preserves planned owners while delivery catches up" {
    const render_distance = 4;
    const columns = (render_distance * 2 + 1) * (render_distance * 2 + 1);
    const movement_ticks = 256;
    const background_polls_per_tick = 8;
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = bounded.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256, .detailed_timers = true });
    defer registry.deinit();
    var path: [256]u8 = undefined;
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/moving-stream", .{directory.sub_path}) });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:moving", .dimension = .{ .name = "test:dimension", .minimum_section = -4, .section_count = 24, .skylight = true } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 2, .pages = 16, .page_bytes = 128 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        var remaining = service.outputBatch();
        while (remaining.next()) |_| {}
        service.deinit();
    }
    var player_records: [2]Players.Player = undefined;
    for (&player_records, 0..) |*player, index| {
        player.* = .{ .handle = .{ .index = index, .generation = 1 }, .uuid = index + 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 0.5, .y = 65, .z = 0.5 }, .protocol = catalog.values[0].number };
        service.credit[index].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    }
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = player_records.len, .render_distance = render_distance }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    var source: Scene = .{ .empty = true };
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    // Delivered counts are compared with the horizon, which holds only when columns unload at
    // the delivery radius. The client storage band has its own streaming test.
    const block_properties = try test_blocks.vanilla(allocator);
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer service.unsubscribeOutput(streaming.changed);
    defer terrain.unsubscribeReady(streaming.changed);
    const blocks = try BlockSynchronization.init(allocator, io, .{ .metrics = &registry, .chunks = terrain, .players = &players, .streaming = streaming, .sessions = service, .packets = encoding, .worlds = dimensions }, .{});
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .blocks = blocks, .io = io };
    background.start();
    defer background.stop();
    bounded.fail_index = bounded.alloc_index;
    var movements: usize = 0;
    var delivered: usize = 0;
    var initialized = false;
    try background.poll();
    try std.testing.expect(streaming.pending);
    try std.testing.expectEqual(@as(u64, 0), streaming.geometry.builds);
    var first_terrain: [player_records.len]bool = @splat(false);
    for (0..streaming.geometry.views.len * streaming.geometry.views[0].masks.len * 8 + 1) |_| {
        // Columns go a batch a tick, each acknowledged as it comes.
        service.beginTick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        try background.poll();
        var taken = service.outputBatch();
        while (taken.next()) |packet| {
            streaming.clientsTook(packet);
            delivered += 1;
        }
        for (streaming.streams, &first_terrain, 0..) |stream, *received, index| {
            if (received.* or stream.delivered == 0) continue;
            const occupied: u32 = 1 << 8;
            try std.testing.expectEqual(occupied, streaming.disclosed[index * streaming.grid.columns + streaming.grid.at(stream.center)] & occupied);
            try std.testing.expectEqual(occupied, ~streaming.occluded[index * streaming.grid.columns + streaming.grid.at(stream.center)] & occupied);
            // Sent before any sweep decided it, only the section the player stands in shows.
            if (!streaming.sources[index].known and streaming.columnView(index, stream.center) == null) {
                try std.testing.expectEqual(occupied, streaming.disclosed[index * streaming.grid.columns + streaming.grid.at(stream.center)]);
                try std.testing.expectEqual(occupied, ~streaming.occluded[index * streaming.grid.columns + streaming.grid.at(stream.center)] & ((1 << 24) - 1));
            }
            received.* = true;
        }
        var ready = true;
        for (streaming.sources) |region| ready = ready and region.known;
        if (ready) break;
    } else return error.SourcePreparationStalled;
    for (first_terrain) |received| try std.testing.expect(received);
    for (0..1024) |_| {
        if (initialized and movements < movement_ticks) {
            const step: f64 = @floatFromInt(movements);
            player_records[0].position = .{ .x = 0.5 + step * 0.75, .y = 65 + step * 0.25, .z = 0.5 - step * 0.5 };
            player_records[1].position = .{ .x = 0.5 - step * 0.5, .y = 65, .z = 0.5 + step * 0.75 };
            movements += 1;
            try players.rebuildIndexes();
        }
        service.beginTick();
        streaming.endTick(true);
        blocks.endTick(true);
        service.endTick(true);
        for (0..background_polls_per_tick) |_| {
            try background.poll();
            while (try terrain.generation.processOne(io)) {}
            try terrain.poll();
            var batch = service.outputBatch();
            while (batch.next()) |taken| {
                streaming.clientsTook(taken);
                delivered += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
        var complete = true;
        for (streaming.streams, player_records) |stream, player| {
            const center = Streaming.View.capture(player).center;
            complete = complete and stream.setup == .streaming and stream.cursor == columns and stream.delivered == Streaming.Horizon.count(render_distance) and stream.center.x == center.x and stream.center.z == center.z;
        }
        if (!initialized) {
            if (!complete) continue;
            const side = render_distance * 2 + 1;
            for (streaming.streams, 0..) |stream, recipient| for (0..columns) |index| {
                const at: Streaming.Position = .{ .x = stream.center.x + @as(i32, @intCast(index % side)) - render_distance, .z = stream.center.z + @as(i32, @intCast(index / side)) - render_distance };
                // The per-player grid covers the client storage band, which is wider than the horizon.
                const slot = recipient * streaming.grid.columns + streaming.grid.at(at);
                const expected: u32 = if (Streaming.Horizon.contains(render_distance, stream.center, at)) 0 else std.math.maxInt(u32);
                try std.testing.expectEqual(expected, streaming.occluded[slot]);
            };
            initialized = true;
            continue;
        }
        if (movements == movement_ticks and complete) break;
    } else return error.MovingStreamDidNotSettle;
    try std.testing.expectEqual(@as(usize, movement_ticks), movements);
    try std.testing.expect(delivered > columns * player_records.len);
}

test "streams send each player the view distance it asks for, and follow changes to it" {
    const render_distance = 6;
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256, .detailed_timers = true });
    defer registry.deinit();
    var path: [256]u8 = undefined;
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/view-distance", .{directory.sub_path}) });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:distance", .dimension = .{ .name = "test:dimension", .minimum_section = -4, .section_count = 24, .skylight = true } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 2, .pages = 16, .page_bytes = 128 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        var remaining = service.outputBatch();
        while (remaining.next()) |_| {}
        service.deinit();
    }
    var player_records: [2]Players.Player = undefined;
    for (&player_records, 0..) |*player, index| {
        player.* = .{ .handle = .{ .index = index, .generation = 1 }, .uuid = index + 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 0.5, .y = 65, .z = 0.5 }, .protocol = catalog.values[0].number };
        service.credit[index].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    }
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = player_records.len, .render_distance = render_distance }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    // The first player sees as far as the server sends; the second asks for less.
    player_records[0].view_distance = players.viewDistance(32);
    player_records[1].view_distance = players.viewDistance(3);
    try std.testing.expectEqual(@as(i32, render_distance), player_records[0].view_distance);
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    var source: Scene = .{ .empty = true };
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    const block_properties = try test_blocks.vanilla(allocator);
    // Columns unload at the delivery radius, so what was sent is exactly what the view holds.
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer service.unsubscribeOutput(streaming.changed);
    defer terrain.unsubscribeReady(streaming.changed);
    const blocks = try BlockSynchronization.init(allocator, io, .{ .metrics = &registry, .chunks = terrain, .players = &players, .streaming = streaming, .sessions = service, .packets = encoding, .worlds = dimensions }, .{});
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .blocks = blocks, .io = io };
    background.start();
    defer background.stop();

    const Settle = struct {
        /// Runs ticks until each stream holds exactly the columns within its player's distance.
        fn run(context: anytype, expected: [2]i32) !void {
            for (0..4096) |_| {
                context.service.beginTick();
                context.streaming.endTick(true);
                context.blocks.endTick(true);
                context.service.endTick(true);
                for (0..8) |_| {
                    try context.background.poll();
                    while (try context.terrain.generation.processOne(context.io)) {}
                    try context.terrain.poll();
                    var batch = context.service.outputBatch();
                    while (batch.next()) |taken| context.streaming.clientsTook(taken);
                }
                var settled = true;
                for (context.streaming.streams, expected, 0..) |stream, distance, index| {
                    if (stream.setup != .streaming or stream.view_distance != distance) {
                        settled = false;
                        continue;
                    }
                    const sent = sentColumns(context.streaming, index, render_distance);
                    settled = settled and sent.inside == Streaming.Horizon.count(distance) and sent.outside == 0;
                }
                if (settled) return;
            }
            return error.ViewDistanceDidNotSettle;
        }

        fn sentColumns(streaming_: *const Streaming, index: usize, radius: i32) struct { inside: usize, outside: usize } {
            const stream = streaming_.streams[index];
            var inside: usize = 0;
            var outside: usize = 0;
            var z = -radius;
            while (z <= radius) : (z += 1) {
                var x = -radius;
                while (x <= radius) : (x += 1) {
                    const at: Streaming.Position = .{ .x = stream.center.x + x, .z = stream.center.z + z };
                    const bit = streaming_.grid.bit(index, at);
                    if (streaming_.sent[bit.word] & bit.mask == 0) continue;
                    if (Streaming.Horizon.contains(stream.view_distance, stream.center, at)) inside += 1 else outside += 1;
                }
            }
            return .{ .inside = inside, .outside = outside };
        }
    };
    const context = .{ .service = service, .streaming = streaming, .blocks = blocks, .background = &background, .terrain = terrain, .io = io };
    try Settle.run(context, .{ render_distance, 3 });
    // Asking for more sends the ring it adds; asking for less unloads the ring it drops.
    player_records[1].view_distance = players.viewDistance(5);
    try Settle.run(context, .{ render_distance, 5 });
    player_records[1].view_distance = players.viewDistance(1);
    try Settle.run(context, .{ render_distance, 2 });
}
