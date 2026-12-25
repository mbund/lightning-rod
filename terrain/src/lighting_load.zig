const test_blocks = @import("test_blocks.zig");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const Domains = @import("domains").domains.Domains;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const BlockEdit = @import("world_blocks").world_blocks.Edit;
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
const BlockChanges = @import("block_changes.zig").BlockChanges;
const Preparing = @import("preparing.zig").Preparing;
const Terrain = @import("terrain.zig").Terrain;
const section_views = @import("lighting").section_views;
const chunk_horizon = @import("occlusion").chunk_horizon;

/// Sections streaming and the lighting solver each read at once in these pipelines.
const load_budget = 24;
/// The default edit and simulation budgets, streaming, the solver, and one column more that nothing
/// holds.
const load_cache = 24 + 64 + 2 * load_budget + 24;
const wire = @import("wire_1_21_5");

// Prepared packets are zlib streams. The oracle needs only the id and coordinates at their start.
var prefix_history: [std.compress.flate.max_window_len]u8 = undefined;
var prefix_bytes: [16]u8 = undefined;

/// Inputs as outside a simulation, where nothing is recorded.
fn idleInputs(allocator: std.mem.Allocator) !*lightning_rod.Inputs {
    const inputs = try allocator.create(lightning_rod.Inputs);
    inputs.* = .{};
    return inputs;
}

/// A tick with nothing in it but what streaming does as it begins and as it ends.
fn streamingTick(service: *sessions.Service, streaming: *Streaming) !void {
    service.beginTick();
    try streaming.tick();
    try streaming.endTick();
    service.endTick(true);
}

/// The sections of a column hidden from a player who holds it.
fn hiddenFrom(streaming: *const Streaming, player: usize, at: Streaming.Position) u32 {
    return streaming.choosing.occluded[streaming.choosing.index(player, at)];
}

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
    /// A column whose section 3 is stone round a glowstone at the middle of its top, under a pocket
    /// of air in section 4's floor capped with stone, and another at the middle of its west face: a
    /// lit cave nobody sees into, whose glow lights the pocket across the face it shares with section
    /// 4, and section 3 of the column west of it across the face they share.
    cave: ?[2]i32 = null,

    pub const buried_ore: usize = 8 * 256 + 8 * 16 + 8;
    /// The glowstone at the top of the cave, and the pocket over it in section 4's floor.
    pub const cave_glow: usize = 15 * 256 + 8 * 16 + 8;
    pub const cave_pocket: usize = 8 * 16 + 8;
    pub const cave_side: usize = 8 * 256 + 8 * 16;

    fn inCave(self: *const @This(), section: chunks.Section) bool {
        const cave = self.cave orelse return false;
        return section.x == cave[0] and section.z == cave[1];
    }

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
            if (self.inCave(request.section) and request.section.y == 3) {
                blocks[0] = 1;
                for (0..4096) |local| {
                    const value: u16 = if (local == cave_glow or local == cave_side) @intCast(game_data.registry.block_glowstone_default_state) else @intCast(game_data.registry.block_stone_default_state);
                    std.mem.writeInt(u16, blocks[1 + local * 2 ..][0..2], value, .little);
                }
                request.result = chunks.encoding.maximum_decoded_bytes;
                continue;
            }
            if (self.empty or request.section.y != 4) {
                request.result = chunks.encoding.biome_header_bytes + chunks.uniform(0, blocks);
                continue;
            }
            blocks[0] = 1;
            const cave = self.inCave(request.section);
            for (0..4096) |local| {
                const value: u16 = if (cave and local == cave_pocket)
                    0
                else if (cave and local == cave_pocket + 256)
                    @intCast(game_data.registry.block_stone_default_state)
                else
                    state(request.section, local);
                std.mem.writeInt(u16, blocks[1 + local * 2 ..][0..2], value, .little);
            }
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
    pub fn poll(_: *Sink, _: std.Io, _: []network.Event) !usize {
        unreachable;
    }
};

const DeterministicIo = storage.system.DeterministicIo;

test "cold lighting streams do not block a ready player behind a paused generator" {
    // The solver holds two windows of these one-section worlds, so one waiting on the paused
    // generator leaves room for the other.
    const light_budget = 2 * section_views.window_columns * section_views.window_columns;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = bounded.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{});
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = "independent-streams", .io_mode = .standard });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 2 }, .{ .storage = try store.openSpace("worlds"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    for ([_][]const u8{ "test:cold", "test:ready" }) |name| _ = try dimensions.create(.{ .name = name, .dimension = .{ .name = name, .minimum_section = 0, .section_count = 1, .skylight = false } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 2, .page_bytes = 128 * 1024, .protocols = &catalog.values });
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
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget, .occlusion = false, .fallback_biome = @intCast(game_data.registry.biomeId("minecraft:plains").?) }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .inputs = try idleInputs(allocator), .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = light_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer streaming.close(undefined);
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .io = io };
    background.start();
    defer background.stop();
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    try streamingTick(service, streaming);
    var deliveries: [2]usize = @splat(0);
    var chunk_id: ?i32 = null;
    inline for (protocols.implementations) |Version| if (Version.protocol_number == catalog.values[0].number) {
        chunk_id = Version.Protocol.play.toClient.packetId(.level_chunk_with_light);
    };
    for (0..2) |phase| {
        for (0..32) |_| {
            if (phase == 1) {
                _ = try terrain.generation.processBatch(io);
                try terrain.poll();
            }
            try streamingTick(service, streaming);
            try background.pass();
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

/// What one client holds for a column, by layer and light section. Section zero is the
/// one below the world.
const ClientLight = struct {
    const sections_max = 8;
    layers: [2][sections_max][2048]u8,

    /// Applies one light update exactly as a client does. Sections the packet does not
    /// name keep what the client had. Answers how many it held just so.
    fn apply(self: *ClientLight, data: []const u8, count: usize) !u32 {
        var repeated: u32 = 0;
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
                    const levels = try reader.take(2048);
                    repeated += @intFromBool(std.mem.eql(u8, &self.layers[layer][section], levels));
                    @memcpy(&self.layers[layer][section], levels);
                } else if (masks[order + 2] & bit != 0) @memset(&self.layers[layer][section], 0);
            }
        }
        if (reader.seek != data.len) return error.TrailingLightData;
        return repeated;
    }
};

test "edited light reaches holders at the edge of their view exactly, and only where it changed" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    const count = 2;
    const radius = 3;
    const window = 2 * radius + 1;
    // Within both views, not on their border, and past the columns around the players, whose
    // sections are never hidden: there the section under the floor is hidden.
    const cave = [2]i32{ 2, 0 };
    const dark = [2]i32{ -2, 1 };
    const path = "edited-light";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const resources = try records.Workspaces.init(allocator, io, .{});
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds"), .record_workspaces = resources });
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 3, .section_count = 3, .skylight = true };
    const world = try dimensions.create(.{ .name = "test:edited", .dimension = dimension });
    const light_sections = dimension.sectionCount() + 2;
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = count, .page_bytes = 128 * 1024, .protocols = &catalog.values });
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
    var source: Scene = .{ .cave = cave };
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const light_rules = try test_blocks.vanilla(allocator);
    const domains = try Domains.init(allocator, .{}, .{ .players = &players });
    const digests = try allocator.create(lightning_rod.Digests);
    digests.* = .{};
    const inputs = try idleInputs(allocator);
    const loaded = try WorldBlocks.init(allocator, .{ .memory = 64 * 1024 * 1024, .loads = 8, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = terrain, .domains = domains, .worlds = dimensions, .digests = digests, .inputs = inputs });
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget, .occlusion = true, .fallback_biome = @intCast(game_data.registry.biomeId("minecraft:plains").?) }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .inputs = try idleInputs(allocator), .worlds = dimensions, .blocks = light_rules, .world_blocks = loaded, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = light_rules, .chunks = terrain, .worlds = dimensions, .world_blocks = loaded }) });
    defer streaming.close(undefined);
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .io = io };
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

        /// The column whose hidden cave feeds the section over it: its clients hold the cave as air
        /// lit 0 and cannot relight what its glow reaches. Every other column within the border
        /// has a hidden section too, the dark one under its floor, which feeds nothing.
        fn fed(x: i32, z: i32) bool {
            return x == cave[0] and z == cave[1];
        }
    };

    // Deliver the whole horizon to both players before any edit. Light in memory still comes for
    // the rest of the land, a tile solved at a time, as the first edits do.
    const passes_max = 2048;
    var delivered = false;
    for (0..passes_max) |_| {
        service.beginTick();
        domains.tick();
        try loaded.tick();
        try streaming.tick();
        try streaming.endTick();
        service.endTick(true);
        try background.poll();
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        var output = service.outputBatch();
        while (output.next()) |taken| streaming.clientsTook(taken);
        delivered = true;
        for (streaming.choosing.delivered) |sent| delivered = delivered and sent == Streaming.Horizon.count(radius);
        if (delivered and streaming.allSettled()) break;
    }
    try std.testing.expect(delivered);
    // The section under the floor is hidden from both players but in the columns around them,
    // whose sections are never hidden.
    for (0..count) |player| for (0..window * window) |index| {
        const at: Streaming.Position = .{ .x = @as(i32, @intCast(index % window)) - radius, .z = @as(i32, @intCast(index / window)) - radius };
        const near = @abs(at.x) <= 1 and @abs(at.z) <= 1;
        try std.testing.expectEqual(!near, hiddenFrom(streaming, player, at) & 1 != 0);
    };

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
        // Over the cave's pocket, in a column within the border. The section the light changes in
        // is fed by the cave, which its clients hold as air lit 0.
        &.{&.{.{ .x = cave[0] * 16 + 8, .y = 67, .z = cave[1] * 16 + 8, .state = glowstone }}},
        &.{&.{.{ .x = cave[0] * 16 + 8, .y = 67, .z = cave[1] * 16 + 8, .state = 0 }}},
        // Over the dark column's floor, under which the hidden section is lit 0: its clients
        // relight it themselves.
        &.{&.{.{ .x = dark[0] * 16 + 8, .y = 66, .z = dark[1] * 16 + 8, .state = glowstone }}},
        &.{&.{.{ .x = dark[0] * 16 + 8, .y = 66, .z = dark[1] * 16 + 8, .state = 0 }}},
        // The cave's glow on its west face goes and comes back, a change in a section hidden from
        // the players. It changed the light of section 3 west of it, which the players see, and
        // where their clients cannot follow it: they hold the cave as air lit 0.
        &.{&.{.{ .x = cave[0] * 16, .y = 56, .z = cave[1] * 16 + 8, .state = stone }}},
        &.{&.{.{ .x = cave[0] * 16, .y = 56, .z = cave[1] * 16 + 8, .state = glowstone }}},
    };
    // The rounds over the cave, whose holders are each owed its light.
    const cave_rounds = [_]usize{ scripted.len - 6, scripted.len - 5 };
    // The rounds of the cave's west face, whose holders are each owed the light west of it.
    const side_rounds = [_]usize{ scripted.len - 2, scripted.len - 1 };
    const west_of_cave = [2]i32{ cave[0] - 1, cave[1] };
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
                    // Half cluster around the borders of the centre column, where light crosses,
                    // half spread over the view, its border and the columns hidden sections lie in.
                    // All over the floors, which keep what lies under them hidden.
                    const spread = (random >> 32) % 2 == 0;
                    const span: u64, const from: i32 = if (spread) .{ 16 * window, -16 * radius } else .{ 26, -5 };
                    edit.* = .{
                        .x = @as(i32, @intCast(random % span)) + from,
                        .y = 65 + @as(i32, @intCast((random >> 8) % 29)),
                        .z = @as(i32, @intCast((random >> 16) % span)) + from,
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
            try streaming.tick();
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
            try streaming.endTick();
            service.endTick(true);
        }
        edited_columns += touched_count;
        // The players sent the cave column's light this round, and the light of the column west of it.
        var fed_holders: [count]bool = @splat(false);
        var side_holders: [count]bool = @splat(false);
        const side_round = std.mem.indexOfScalar(usize, &side_rounds, round) != null;
        const west = struct {
            fn of(x: i32, z: i32) bool {
                return x == west_of_cave[0] and z == west_of_cave[1];
            }
        }.of;
        var settled = false;
        for (0..passes_max) |_| {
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
                    // Within the border only where a hidden section feeds what changed. The cave's west
                    // face lights the air under the floors around the players, whose section 3 they
                    // see, and beside those the hidden air under the floors past them.
                    const around = @abs(x) <= 1 and @abs(z) <= 1;
                    try std.testing.expect(Harness.border(x, z) or Harness.fed(x, z) or (side_round and around));
                    if (Harness.fed(x, z)) fed_holders[handle.index] = true;
                    if (west(x, z)) side_holders[handle.index] = true;
                    _ = try clients[Harness.slot(handle.index, x, z)].apply(header.body[body.seek..], light_sections);
                }
            }
            settled = streaming.allSettled() and streaming.lightSettled();
            if (settled) break;
            service.beginTick();
            domains.tick();
            try loaded.tick();
            try streaming.tick();
            try streaming.endTick();
            service.endTick(true);
        }
        try std.testing.expect(settled);
        if (std.mem.indexOfScalar(usize, &cave_rounds, round) != null) {
            for (fed_holders) |fed| try std.testing.expect(fed);
        }
        if (side_round) for (side_holders) |fed| try std.testing.expect(fed);
        for (0..window * window) |index| {
            const x = @as(i32, @intCast(index % window)) - radius;
            const z = @as(i32, @intCast(index / window)) - radius;
            try solveColumn(reference, terrain, io, world, x, z, dimension, truth);
            for (0..count) |player| {
                try std.testing.expect(streaming.choosing.hasSent(player, .{ .x = x, .z = z }));
                const client = &clients[Harness.slot(player, x, z)];
                // The client relit it from the block changes it was sent.
                if (!Harness.border(x, z)) client.* = truth.*;
                // Light section i lies over world section i - 1. One hidden from the player the
                // client holds as air lit 0, which nothing shows it.
                const hidden = hiddenFrom(streaming, player, .{ .x = x, .z = z }) << 1;
                for (0..2) |layer| for (0..light_sections) |section| {
                    if (hidden & (@as(u32, 1) << @intCast(section)) != 0) continue;
                    if (std.mem.eql(u8, &truth.layers[layer][section], &client.layers[layer][section])) continue;
                    std.debug.print("stale light round={d} player={d} column={d},{d} layer={d} section={d}\n", .{ round, player, x, z, layer, section });
                    return error.StaleClientLight;
                };
            }
        }
    }
    // Updating all nine columns around each edit for both players would take far more.
    try std.testing.expect(light_packets != 0);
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
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = "large-column", .io_mode = .standard });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    const world = try dimensions.create(.{ .name = "test:large", .dimension = .{ .name = "test:dimension", .minimum_section = -4, .section_count = 24, .skylight = true } });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    // A page block changes still fit in, and the noisy column does not.
    const page_bytes = 20 * 1024;
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 1, .page_bytes = page_bytes, .protocols = &catalog.values });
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
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .inputs = try idleInputs(allocator), .worlds = dimensions, .blocks = block_properties, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions }) });
    defer streaming.close(undefined);
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .io = io };
    background.start();
    defer background.stop();
    var largest: usize = 0;
    for (0..2048) |_| {
        try streamingTick(service, streaming);
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
        try background.poll();
        var taken = service.outputBatch();
        while (taken.next()) |packet| {
            largest = @max(largest, packet.bytes.len);
            streaming.clientsTook(packet);
        }
        // The first column a player is sent is the one it stands in.
        if (streaming.choosing.delivered[0] != 0) break;
    } else return error.ColumnNeverSent;
    try std.testing.expect(largest > page_bytes);
    try std.testing.expectEqual(@as(u64, 0), service.oversized.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), service.disconnects[0].load(.acquire));
}

test "a stalled flood reads again once the tile it named is kept, or a frame is kept beside it" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = "stalled-flood", .io_mode = .standard });
    defer store.deinit();
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 8, .skylight = true };
    const world = try dimensions.create(.{ .name = "test:flood", .dimension = dimension });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 1, .page_bytes = 128 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        var remaining = service.outputBatch();
        while (remaining.next()) |_| {}
        service.deinit();
    }
    var player_records: [1]Players.Player = .{.{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 8.5, .y = 80, .z = 8.5 }, .protocol = catalog.values[0].number }};
    service.credit[0].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = 1, .render_distance = 2 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache, .cache_groups = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    var source: Scene = .{};
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    const block_properties = try test_blocks.vanilla(allocator);
    const lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = block_properties, .chunks = terrain, .worlds = dimensions });
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .inputs = try idleInputs(allocator), .worlds = dimensions, .blocks = block_properties, .lighting = lighting });
    defer streaming.close(undefined);
    terrain.attach();
    defer terrain.stop();
    const flooding = &streaming.preparing.floods;
    const Pass = struct {
        /// A tick, generation and the store's work, then the producer's steps if asked, frames and floods.
        fn run(server: *sessions.Service, streams: *Streaming, store_: *chunks.Chunks, producing: bool) !void {
            try streamingTick(server, streams);
            while (try store_.generation.processOne(std.testing.io)) {}
            try store_.poll();
            if (producing) for (std.enums.values(Preparing.Produce)) |stage| {
                _ = try streams.preparing.produce(stage);
            };
            _ = try streams.preparing.prepare();
            var taken = server.outputBatch();
            while (taken.next()) |packet| streams.clientsTook(packet);
        }

        /// The flood stalled and the columns it read, at most one batch.
        fn stalled(streams: *Streaming, server: *sessions.Service, store_: *chunks.Chunks, batch: []chunks.classification.Column) !struct { @TypeOf(streams.preparing.floods.stalled.?), usize } {
            const floods = &streams.preparing.floods;
            for (0..256) |_| {
                if (floods.stalled) |stall| {
                    const read = floods.geometry.missing[0..floods.geometry.missing_count];
                    @memcpy(batch[0..read.len], read);
                    return .{ stall, read.len };
                }
                try run(server, streams, store_, false);
            }
            return error.FloodNeverStalled;
        }

        /// What the flood knows of each column.
        fn known(streams: *const Streaming, columns: []const chunks.classification.Column, output: []u32) void {
            for (columns, output[0..columns.len]) |column, *mask| mask.* = streams.preparing.floods.geometry.knownTopology(.{ .world = column.world, .x = column.x, .z = column.z, .minimum = column.minimum }, column.count);
        }
    };
    var batch: [chunks.classification.column_batch_max]chunks.classification.Column = undefined;
    var before: [chunks.classification.column_batch_max]u32 = undefined;
    var after: [chunks.classification.column_batch_max]u32 = undefined;

    // With no tile made, the flood names one and waits on it. Generation it asked for wakes it to
    // read again, and once none is queued, it reads nothing meanwhile.
    for (0..256) |_| {
        if (flooding.stalled) |stall| if (terrain.generation.queued_count == 0 and stall.generated == terrain.generation.version()) break;
        try Pass.run(service, streaming, terrain, false);
    } else return error.GenerationNeverDone;
    const named, const count = try Pass.stalled(streaming, service, terrain, &batch);
    try std.testing.expect(flooding.holdsTile(named.world, named.at));
    Pass.known(streaming, batch[0..count], &before);
    for (0..4) |_| try Pass.run(service, streaming, terrain, false);
    try std.testing.expectEqual(named, flooding.stalled.?);
    // Producer steps keep its tile, and the read after learns its columns.
    for (0..256) |_| {
        if (!flooding.holdsTile(named.world, named.at)) break;
        try Pass.run(service, streaming, terrain, true);
    } else return error.TileNeverKept;
    try Pass.run(service, streaming, terrain, false);
    if (flooding.stalled) |stall| try std.testing.expect(stall.kept != named.kept);
    Pass.known(streaming, batch[0..count], &after);
    try std.testing.expect(!std.mem.eql(u32, before[0..count], after[0..count]));

    // While the tile it named next waits, a frame kept for another column of its batch is read at once.
    const waiting, const next_count = try Pass.stalled(streaming, service, terrain, &batch);
    const beside = for (batch[0..next_count]) |column| {
        if (@divFloor(column.x, section_views.tile) != waiting.at.x or @divFloor(column.z, section_views.tile) != waiting.at.z) break column;
    } else return error.NoColumnBeside;
    Pass.known(streaming, &.{beside}, &before);
    for (0..256) |_| {
        const status = try lighting.prepareTile(world, beside.x - @mod(beside.x, section_views.tile), beside.z - @mod(beside.z, section_views.tile), dimension, .{ .urgency = .occupied });
        if (status == .kept) break;
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
    } else return error.TileNeverKept;
    try std.testing.expect(flooding.holdsTile(waiting.world, waiting.at));
    try Pass.run(service, streaming, terrain, false);
    if (flooding.stalled) |stall| try std.testing.expect(stall.kept != waiting.kept);
    Pass.known(streaming, &.{beside}, &after);
    try std.testing.expect(before[0] != after[0]);

    // While the window of a flood's tile generates, the tile a column asked for is parked on is made.
    const preparing = &streaming.preparing;
    for (0..256) |_| {
        if (flooding.producing == null and flooding.named == null and preparing.parked_count == 0) break;
        try Pass.run(service, streaming, terrain, true);
    } else return error.TileNeverKept;
    const far = 64;
    for (0..8) |_| {
        if (try lighting.prepareTile(world, far * section_views.tile, 0, dimension, .{}) == .generating) break;
    } else return error.NotGenerating;
    flooding.named = .{ .world = world, .at = .{ .x = far, .z = 0 }, .priority = .{}, .flood = true };
    preparing.parked[0] = .{ .ask = .{ .slot = 0, .world = named.world, .x = named.at.x * section_views.tile, .z = named.at.z * section_views.tile, .player = 0, .lit = false }, .memory = false };
    preparing.parked_count = 1;
    for (0..8) |_| {
        for (std.enums.values(Preparing.Produce)) |stage| _ = try preparing.produce(stage);
    }
    try std.testing.expectEqual(@as(usize, 0), preparing.parked_count);
    try std.testing.expect(flooding.named != null);
}

/// Players whose views are floods of one server, each terrain step of a pass run by the test.
fn Viewers(comptime count: usize) type {
    return struct {
        const Self = @This();

        deterministic: DeterministicIo,
        arena: std.heap.ArenaAllocator,
        registry: metrics.Registry,
        store: storage.Store,
        catalog: protocols.Default,
        sink: Sink,
        service: *sessions.Service,
        records: [count]Players.Player,
        players: Players,
        source: Scene,
        world: u32,
        terrain: *chunks.Chunks,
        streaming: *Streaming,
        /// The columns each player was sent.
        columns: [count]usize,
        column_id: i32,
        /// The blocks around players, and those who tell clients of what changes in them.
        memory: ?struct { domains: *Domains, blocks: *WorldBlocks, changes: *BlockChanges },
        digests: lightning_rod.Digests,

        fn init(self: *Self, in_memory: bool) !void {
            self.columns = @splat(0);
            self.deterministic = try .init(std.testing.allocator, .{});
            errdefer self.deterministic.deinit();
            const io = self.deterministic.io();
            self.arena = .init(std.testing.allocator);
            errdefer self.arena.deinit();
            const allocator = self.arena.allocator();
            self.registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
            errdefer self.registry.deinit();
            self.store = try storage.Store.init(std.testing.allocator, io, .{ .path = "viewers", .io_mode = .standard });
            errdefer self.store.deinit();
            const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try self.store.openSpace("worlds"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
            self.world = try dimensions.create(.{ .name = "test:views", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 8, .skylight = true } });
            self.catalog = try protocols.Default.init(allocator);
            inline for (protocols.implementations) |Version| if (Version.protocol_number == self.catalog.values[0].number) {
                self.column_id = Version.Protocol.play.toClient.packetId(.level_chunk_with_light);
            };
            self.sink = .{};
            self.service = try sessions.Service.init(allocator, io, .{ .context = &self.sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = count, .page_bytes = 128 * 1024, .protocols = &self.catalog.values });
            errdefer self.service.deinit();
            for (&self.records, 0..) |*player, index| {
                player.* = .{ .handle = .{ .index = index, .generation = 1 }, .uuid = index + 1, .world = self.world, .stage = .ready, .loaded = true, .position = .{ .x = 8.5, .y = 71, .z = 8.5 }, .protocol = self.catalog.values[0].number };
                self.service.credit[index].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
            }
            self.players = .{ .deps = undefined, .config = .{ .maximum = count, .render_distance = 2 }, .spawn_world = self.world, .records = &self.records, .dig_handlers = &.{} };
            try self.players.initIndexes(allocator);
            try self.players.rebuildIndexes();
            const loads: usize = if (in_memory) chunks.Chunks.sections_ahead else 0;
            self.terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache + loads, .cache_groups = 4 }, .{ .metrics = &self.registry, .storage = try self.store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
            self.source = .{};
            self.terrain.setSource(chunks.Source.init(&self.source, Scene.read));
            const encoding = try packets.Packets.init(allocator, .{ .sessions = self.service });
            const properties = try test_blocks.vanilla(allocator);
            self.digests = .{};
            const domains = try Domains.init(allocator, .{}, .{ .players = &self.players });
            const loaded: ?*WorldBlocks = if (in_memory) try WorldBlocks.init(allocator, .{ .memory = 64 * 1024 * 1024, .loads = 8, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = self.terrain, .domains = domains, .worlds = dimensions, .digests = &self.digests, .inputs = try idleInputs(allocator) }) else null;
            const lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &self.registry, .blocks = properties, .chunks = self.terrain, .worlds = dimensions, .world_blocks = loaded });
            self.streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget }, .{ .metrics = &self.registry, .players = &self.players, .chunks = self.terrain, .sessions = self.service, .packets = encoding, .inputs = try idleInputs(allocator), .worlds = dimensions, .blocks = properties, .lighting = lighting, .world_blocks = loaded });
            self.memory = if (loaded) |blocks| .{ .domains = domains, .blocks = blocks, .changes = try BlockChanges.init(allocator, .{ .world_blocks = blocks, .streaming = self.streaming, .players = &self.players, .sessions = self.service, .packets = encoding }) } else null;
            self.terrain.attach();
        }

        fn deinit(self: *Self) void {
            self.terrain.stop();
            self.streaming.close(undefined);
            if (self.service.tick_active) self.service.endTick(false);
            var remaining = self.service.outputBatch();
            while (remaining.next()) |_| {}
            self.service.deinit();
            self.catalog.deinit(self.arena.allocator());
            self.store.deinit();
            self.registry.deinit();
            self.arena.deinit();
            self.deterministic.deinit();
        }

        /// Every terrain step once. The packets sent since the last.
        fn pass(self: *Self) !usize {
            while (try self.terrain.generation.processOne(std.testing.io)) {}
            try self.terrain.poll();
            for (std.enums.values(Preparing.Produce)) |stage| _ = try self.streaming.preparing.produce(stage);
            _ = try self.streaming.preparing.prepare();
            _ = self.streaming.deps.lighting.readColumns();
            var taken = self.service.outputBatch();
            var sent: usize = 0;
            while (taken.next()) |packet| : (sent += 1) {
                self.streaming.clientsTook(packet);
                const header = try wire.play.toClient.readHeader(try packetPrefix(packet));
                if (header.id != self.column_id) continue;
                var recipients = packet.recipients.iterator();
                while (recipients.next()) |handle| self.columns[handle.index] += 1;
            }
            return sent;
        }

        fn tick(self: *Self) !void {
            return self.tickWith(&.{});
        }

        /// A tick in a tick's order, blocks in memory changed in it.
        fn tickWith(self: *Self, edits: []const BlockEdit) !void {
            const memory = self.memory orelse return streamingTick(self.service, self.streaming);
            self.service.beginTick();
            memory.domains.tick();
            try memory.blocks.tick();
            try self.streaming.tick();
            if (edits.len != 0) {
                try memory.blocks.set(self.world, edits, .{});
                try memory.blocks.write();
            }
            try memory.changes.finish();
            try self.streaming.endTick();
            self.service.endTick(true);
            try self.terrain.checkpoint();
        }

        /// Ticks, with a pass in each gap, until each player's stream sent its whole view.
        fn settle(self: *Self) !void {
            for (0..4096) |_| {
                try self.tick();
                _ = try self.pass();
                if (self.streaming.allSettled() and self.seeing() == count) return;
            }
            var text: [16 * 1024]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&text);
            self.streaming.choosing.explain(&writer) catch {};
            std.debug.print("{s}", .{writer.buffered()});
            return error.NeverSettled;
        }

        fn sees(self: *const Self, index: usize) bool {
            return self.streaming.preparing.floods.knows(index);
        }

        fn seeing(self: *const Self) usize {
            var result: usize = 0;
            for (0..count) |index| result += @intFromBool(self.sees(index));
            return result;
        }

        /// The passes after a tick until everyone sees.
        fn passes(self: *Self) !ViewWait {
            const before = self.streaming.preparing.floods.geometry.completed;
            try self.tick();
            for (0..count + 256) |sent| {
                if (sent != 0 and self.seeing() == count) return .{ .passes = sent, .floods = self.streaming.preparing.floods.geometry.completed - before };
                _ = try self.pass();
            }
            return error.NeverSeen;
        }
    };
}

/// Puts a player in one of three sections in a row that are only theirs, so none shares a flood.
fn putViewer(player: *Players.Player, index: usize, at: usize) void {
    player.position = .{ .x = @floatFromInt(16 * (3 * (index % 4) + at) + 8), .y = @floatFromInt(16 * (index / 4 % 8) + 8), .z = @floatFromInt(16 * (index / 32) + 8) };
}

const ViewWait = struct { passes: usize, floods: u64 };
const ViewWaits = struct { arriving: ViewWait, together: ViewWait, apart: ViewWait, kept: ViewWait };

/// The terrain passes until every player has the view from where their head is, each time once every
/// one is due at the same tick: arriving, then together in one place, then each in a place of their
/// own, then with a block changed that no view goes through.
fn viewWaits(comptime count: usize) !ViewWaits {
    const viewers = try std.testing.allocator.create(Viewers(count));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(false);
    defer viewers.deinit();
    var waits: ViewWaits = undefined;
    try viewers.settle();
    // Beside a block a flood begins where the head is, and not from the whole section.
    try viewers.terrain.setBlock(viewers.world, .{ .x = 8, .y = 79, .z = 8 }, game_data.registry.block_stone_default_state);
    try viewers.settle();
    // The frames around it are made again first, so nothing below waits for one.
    for (&viewers.records) |*player| player.position.y = 67;
    _ = try viewers.passes();
    try viewers.settle();
    // Everyone's client comes anew where the terrain is known.
    for (&viewers.records) |*player| player.life += 1;
    waits.arriving = try viewers.passes();
    try viewers.settle();
    for (&viewers.records) |*player| player.position.y = 75;
    waits.together = try viewers.passes();
    try viewers.settle();
    // Each head in a cell of its own, 4 blocks from the next, in the one section so none is fast.
    for (&viewers.records, 0..) |*player, index| player.position = .{ .x = 2.5 + 4 * @as(f64, @floatFromInt(index % 4)), .y = 64 + 4 * @as(f64, @floatFromInt(index / 16)), .z = 2.5 + 4 * @as(f64, @floatFromInt(index / 4 % 4)) };
    waits.apart = try viewers.passes();
    try viewers.settle();
    try viewers.terrain.setBlock(viewers.world, .{ .x = 9, .y = 79, .z = 8 }, game_data.registry.block_stone_default_state);
    waits.kept = try viewers.passes();
    return waits;
}

test "a flood goes on in every pass while players cross column borders and are sent columns" {
    const count = 64;
    const viewers = try std.testing.allocator.create(Viewers(count));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(false);
    defer viewers.deinit();
    // Each in a section of their own of three in a row, which they go round, so none shares a flood.
    var place: [count]usize = @splat(0);
    // Once round, so the terrain is known in every place.
    for (0..3) |round| {
        for (&viewers.records, 0..) |*player, index| putViewer(player, index, (round + 1) % 3);
        try viewers.settle();
    }
    // Every pass a player in four crosses, and every player crosses each four passes.
    const passes = 4 * count;
    const before = viewers.streaming.preparing.floods.geometry.completed;
    var unseeing: [count]usize = @splat(0);
    var longest: usize = 0;
    var sent: usize = 0;
    for (0..passes) |turn| {
        for (&viewers.records, &place, 0..) |*player, *at, index| if (index % 4 == turn % 4) {
            at.* = (at.* + 1) % 3;
            putViewer(player, index, at.*);
        };
        try viewers.tick();
        sent += @intFromBool(try viewers.pass() != 0);
        for (&unseeing, 0..) |*waited, index| {
            waited.* = if (viewers.sees(index)) 0 else waited.* + 1;
            longest = @max(longest, waited.*);
        }
    }
    const floods = viewers.streaming.preparing.floods.geometry.completed - before;
    try std.testing.expect(floods >= passes - 1);
    try std.testing.expect(longest <= count);
    try std.testing.expectEqual(passes, sent);
}

/// The first player walls themselves in with their feet at a height, in a hole one block wide of so
/// many blocks from `bottom` up. Every column is theirs all the same, as in vanilla: those they had
/// stay, and a client that comes anew is sent each. Only what nobody in the hole can see is left
/// out, and with the wall open they see the land again. A hole that meets a section's face or the
/// world's shows more than it must, never less. The others stand in the open near them.
fn walledIn(comptime count: usize, feet: f64, bottom: i32, blocks: i32) !void {
    const viewers = try std.testing.allocator.create(Viewers(count));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(false);
    defer viewers.deinit();
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    const floods = &viewers.streaming.preparing.floods;
    const own: chunk_horizon.Position = .{ .x = 0, .z = 0 };
    const beside = [_]chunk_horizon.Position{ .{ .x = 1, .z = 0 }, .{ .x = -1, .z = 0 }, .{ .x = 0, .z = 1 }, .{ .x = 0, .z = -1 } };
    for (viewers.records[1..], 1..) |*player, index| player.position = .{ .x = 8.5, .y = 71, .z = 8.5 + 3 * @as(f64, @floatFromInt(index)) };
    viewers.records[0].position.y = feet;
    try viewers.settle();
    var open: [count]u32 = undefined;
    for (&open, 0..) |*seen, index| seen.* = floods.visible(index, beside[0]);
    for (open) |seen| try std.testing.expect(seen != 0);

    var y = bottom - 1;
    while (y <= bottom + blocks) : (y += 1) {
        // Past the world's height there is nothing to wall off.
        if (y < 0 or y >= 128) continue;
        if (y < bottom or y == bottom + blocks) {
            try viewers.terrain.setBlock(viewers.world, .{ .x = 8, .y = y, .z = 8 }, stone);
            continue;
        }
        for ([_][2]i32{ .{ 7, 8 }, .{ 9, 8 }, .{ 8, 7 }, .{ 8, 9 } }) |at| try viewers.terrain.setBlock(viewers.world, .{ .x = at[0], .y = y, .z = at[1] }, stone);
    }
    try viewers.settle();
    const eye: i32 = @intFromFloat(@floor(feet + 1.62));
    const shut = @divFloor(bottom - 1, 16) == @divFloor(bottom + blocks, 16);
    const section = @as(u32, 1) << @intCast(@divFloor(eye, 16));
    for (0..2) |round| {
        try std.testing.expect(floods.visible(0, own) & section != 0);
        for (beside) |at| {
            try std.testing.expect(floods.decided(0, at));
            if (shut) try std.testing.expectEqual(@as(u32, 0), floods.visible(0, at));
        }
        for (open[1..], 1..) |seen, index| try std.testing.expectEqual(seen, floods.visible(index, beside[0]));
        if (round == 1) break;
        // Their client comes anew inside the wall, and nobody else's does.
        viewers.columns = @splat(0);
        viewers.records[0].life += 1;
        try viewers.settle();
        try std.testing.expectEqual(Streaming.Horizon.count(viewers.players.config.render_distance), viewers.columns[0]);
        for (viewers.columns[1..]) |sent| try std.testing.expectEqual(@as(usize, 0), sent);
    }
    try viewers.terrain.setBlock(viewers.world, .{ .x = 9, .y = eye, .z = 8 }, 0);
    try viewers.settle();
    try std.testing.expect(floods.visible(0, beside[0]) != 0);
}

test "a player walled in within one section is sent every column and sees the land once out" {
    try walledIn(1, 67, 67, 2);
}

test "a player walled in across a section border is sent every column and sees the land once out" {
    try walledIn(1, 78, 78, 3);
    try walledIn(1, 79, 79, 2);
}

test "a player walled in at the bottom or the top of the world is sent every column and sees the land once out" {
    try walledIn(1, 0, 0, 2);
    try walledIn(1, 1, 1, 2);
    try walledIn(1, 126, 126, 2);
    try walledIn(1, 125, 125, 2);
}

test "a player walled in beside others leaves what they see as it was" {
    try walledIn(4, 67, 67, 2);
}

test "a player walled in with a block about their head is sent every column" {
    const viewers = try std.testing.allocator.create(Viewers(1));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(false);
    defer viewers.deinit();
    try viewers.settle();
    try viewers.terrain.setBlock(viewers.world, .{ .x = 8, .y = 72, .z = 8 }, game_data.registry.block_stone_default_state);
    viewers.columns = @splat(0);
    viewers.records[0].life += 1;
    try viewers.settle();
    try std.testing.expectEqual(Streaming.Horizon.count(viewers.players.config.render_distance), viewers.columns[0]);
}

const busy_asks = 16;

/// The passes until a player who comes to land nobody made yet was sent all of their view, another
/// standing far off. If `busy`, a lamp in the floor under the other goes on and off every tick, and
/// the frames of half the columns about them are asked for in turn, so light in memory waits to be made
/// into frames in every pass. What the other sees stays, so no flood of theirs takes a turn.
fn coldView(busy: bool) !usize {
    const viewers = try std.testing.allocator.create(Viewers(2));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(true);
    defer viewers.deinit();
    try viewers.settle();
    const lamp: u16 = @intCast(game_data.registry.block_glowstone_default_state);
    const lighting = viewers.streaming.deps.lighting;
    viewers.records[1].position.x += 16 * 64;
    viewers.columns = @splat(0);
    var made: usize = 0;
    for (1..512) |passes| {
        const before = lighting.handed_frames.value();
        if (busy) for (0..busy_asks) |index| if (index % 2 == passes % 2) {
            _ = lighting.frameComing(viewers.world, @as(i32, @intCast(index % 4)) - 2, @as(i32, @intCast(index / 4)) - 2);
        };
        try viewers.tickWith(if (busy) &.{.{ .position = .{ .x = 8, .y = 56, .z = 8 }, .state = if (passes % 2 == 0) 0 else lamp }} else &.{});
        _ = try viewers.pass();
        made += @intFromBool(lighting.handed_frames.value() != before);
        if (viewers.columns[1] < Streaming.Horizon.count(viewers.players.config.render_distance)) continue;
        // Light was there to make a frame of in every pass, but as the first asks wait for a tick to end.
        if (busy) try std.testing.expect(made + 2 >= passes);
        return passes;
    }
    return error.NeverViewed;
}

test "land nobody made yet goes on coming while light handed for frames never runs out" {
    // Tiles go on in every pass. A column of the player's own that light in memory answers waits for
    // the frames asked for before it at most, of which a pass makes one or more.
    try std.testing.expect(try coldView(true) <= try coldView(false) + busy_asks);
}

test "one player's asks for tiles do not put off another's, and each has their nearest first" {
    const viewers = try std.testing.allocator.create(Viewers(2));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(false);
    defer viewers.deinit();
    const preparing = &viewers.streaming.preparing;
    for (0..20) |index| preparing.parked[index] = .{ .ask = .{ .slot = @intCast(index), .world = viewers.world, .x = 20 - @as(i32, @intCast(index)), .z = 0, .player = @intFromBool(index == 5), .lit = false }, .memory = false };
    preparing.parked_count = 20;
    defer preparing.parked_count = 0;
    preparing.served = 0;
    try std.testing.expectEqual(5, preparing.askedTile().?.slot);
    preparing.served = 1;
    try std.testing.expectEqual(19, preparing.askedTile().?.slot);
}

test "a long pass has many floods, for as long as the rest of it took and no longer" {
    const count = 64;
    const viewers = try std.testing.allocator.create(Viewers(count));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(false);
    defer viewers.deinit();
    // Once in each place, so the terrain is known in both, then everyone is due where none shares.
    for ([_]usize{ 1, 0 }) |at| {
        for (&viewers.records, 0..) |*player, index| putViewer(player, index, at);
        try viewers.settle();
    }
    for (&viewers.records, 0..) |*player, index| putViewer(player, index, 1);
    try viewers.tick();
    // The clock moves by a nanosecond when read, which is once a flood at least.
    const long = 16;
    const before = viewers.streaming.preparing.floods.geometry.completed;
    const began = viewers.deterministic.elapsed;
    viewers.streaming.preparing.spent = long;
    _ = try viewers.pass();
    const floods = viewers.streaming.preparing.floods.geometry.completed - before;
    const took: u64 = @intCast(viewers.deterministic.elapsed - began);
    try std.testing.expect(floods > 1);
    try std.testing.expect(floods < count);
    // They took what the pass took before them, and one flood more at most.
    try std.testing.expect(floods <= long + took);
}

test "players due a view at once each have it in a pass where it can be shared or kept, and in the passes of their own floods where not" {
    const few = try viewWaits(4);
    const many = try viewWaits(32);
    try std.testing.expectEqual(few.arriving, many.arriving);
    try std.testing.expectEqual(few.together, many.together);
    try std.testing.expectEqual(few.kept, many.kept);
    inline for (.{ few, many }, .{ 4, 32 }) |waits, count| {
        try std.testing.expectEqual(1, waits.together.floods);
        try std.testing.expectEqual(count, waits.apart.floods);
        try std.testing.expectEqual(0, waits.kept.floods);
        try std.testing.expect(waits.apart.passes <= count * few.together.passes);
    }
}

/// How long 64 who join at once take to have their views, half in each of two places, where a player
/// stands already and a block of every column in view changes every tick or none does.
const Crowded = struct { ticks: usize, left: u64 };

/// What the tick changes meanwhile: nothing, a block of every column in view, or lamps in the air at
/// the corners of one column in four, which light the three beside them, so most columns stay as they
/// are but for their light.
const Busy = enum { quiet, blocks, lamps };

fn joinCrowded(busy: Busy) !Crowded {
    const standing = 2;
    const count = standing + 64;
    const radius = 2;
    const apart = 2 * radius + 3;
    const viewers = try std.testing.allocator.create(Viewers(count));
    defer std.testing.allocator.destroy(viewers);
    try viewers.init(true);
    defer viewers.deinit();
    const streaming = viewers.streaming;
    for (&viewers.records, 0..) |*player, index| {
        player.position.x += @floatFromInt(16 * apart * (index % 2));
        if (index >= standing) player.handle = null;
    }
    try viewers.players.rebuildIndexes();
    var buffer: [2 * (2 * radius + 1) * (2 * radius + 1)]BlockEdit = undefined;
    var edits: std.ArrayList(BlockEdit) = .initBuffer(&buffer);
    for (0..buffer.len) |index| {
        const side = 2 * radius + 1;
        const x = index / 2 % side;
        const z = index / 2 / side;
        // Under the floor or far over it, where no view is worked out again meanwhile.
        const within: i32, const y: i32 = switch (busy) {
            .quiet, .blocks => .{ 8, 56 },
            .lamps => if (x % 2 == 0 and z % 2 == 0) .{ 14, 90 } else continue,
        };
        edits.appendAssumeCapacity(.{ .position = .{ .x = 16 * (@as(i32, @intCast(x + apart * (index % 2))) - radius) + within, .y = y, .z = 16 * (@as(i32, @intCast(z)) - radius) + within }, .state = undefined });
    }
    const memory = viewers.memory.?;
    for (0..4096) |_| {
        const there = for (edits.items) |edit| {
            const row = memory.domains.simulation.find(.{ .world = viewers.world, .x = @divFloor(edit.position.x, 16), .z = @divFloor(edit.position.z, 16) });
            if (row == @import("domains").domains.none or !memory.blocks.thereRow(row)) break false;
        } else true;
        if (there and streaming.allSettled() and streaming.lightSettled()) break;
        try viewers.tick();
        _ = try viewers.pass();
    } else return error.NeverSettled;
    // As after a tile that took long, so all the frames a tick's asks are answered with are made in
    // one pass: here a clock moves only as it is read.
    streaming.preparing.tile_time = std.time.ns_per_s;
    const left = streaming.counts.left.value();
    for (0..1024) |ticks| {
        // They join once the ticks that edit are under way.
        if (ticks == 4) {
            for (viewers.records[standing..], standing..) |*player, index| player.handle = .{ .index = index, .generation = 1 };
            try viewers.players.rebuildIndexes();
        }
        const placed = if (busy == .lamps) game_data.registry.block_glowstone_default_state else game_data.registry.block_stone_default_state;
        for (edits.items) |*edit| edit.state = if (ticks % 2 == 0) @intCast(placed) else 0;
        try viewers.tickWith(if (busy == .quiet) &.{} else edits.items);
        _ = try viewers.pass();
        const viewed = ticks >= 4 and for (streaming.choosing.delivered) |delivered| {
            if (delivered != Streaming.Horizon.count(radius)) break false;
        } else true;
        if (viewed) return .{ .ticks = ticks, .left = streaming.counts.left.value() - left };
    } else return error.NeverViewed;
}

test "64 who join where every column is edited every tick have their views as many ticks later as making them current takes" {
    const still = try joinCrowded(.quiet);
    try std.testing.expectEqual(0, still.left);
    const edited = try joinCrowded(.blocks);
    // Every column landed behind, more of them at once than one tick makes current.
    try std.testing.expect(edited.left != 0);
    // A column is asked for once, and made current in the tick it is sent, those asked for first
    // before the others. The first, that a player stands in, goes a tick ahead of the rest.
    const columns = 2 * Streaming.Horizon.count(2);
    try std.testing.expect(edited.ticks <= still.ticks + 1 + try std.math.divCeil(usize, columns, @import("repair.zig").Repair.columns_max));
}

test "64 who join where the light of most columns changes every tick have their views as soon as where nothing does" {
    const still = try joinCrowded(.quiet);
    const lit = try joinCrowded(.lamps);
    try std.testing.expectEqual(0, lit.left);
    try std.testing.expectEqual(still.ticks, lit.ticks);
}

const join_radius = 2;

/// What the joining player's client holds of the light of its view, as the packets it is sent set
/// it: a chunk packet's light, then light updates. A client relights what block changes reach
/// itself, which this does not, so it holds only where no block change came after the column.
const JoinClient = struct {
    const side = 2 * join_radius + 1;
    light: [side * side]ClientLight = undefined,
    held: [side * side]bool = @splat(false),
    inflated: []u8,
    history: [std.compress.flate.max_window_len]u8 = undefined,
    chunk_id: i32,
    light_id: i32,
    sections: usize,
    /// The player whose client this is.
    player: usize = 1,
    /// Light packets sent either player.
    light_packets: u32 = 0,
    /// Columns whose chunk came in this step, and the light sections sent right after one that were
    /// just as in it.
    fresh: [side * side]bool = @splat(false),
    repeated: u32 = 0,

    fn slot(x: i32, z: i32) ?usize {
        if (@abs(x) > join_radius or @abs(z) > join_radius) return null;
        return @as(usize, @intCast(z + join_radius)) * side + @as(usize, @intCast(x + join_radius));
    }

    fn took(self: *JoinClient, packet: sessions.Service.Taken) !void {
        var recipients = packet.recipients.iterator();
        var ours = false;
        while (recipients.next()) |handle| ours = ours or handle.index == self.player;
        const header = try wire.play.toClient.readHeader(try self.body(packet));
        if (header.id == self.light_id) self.light_packets += 1;
        if (!ours) return;
        var reader = std.Io.Reader.fixed(header.body);
        if (header.id == self.light_id) {
            const x: i32 = @bitCast(try reader.takeLeb128(u32));
            const z: i32 = @bitCast(try reader.takeLeb128(u32));
            const at = slot(x, z) orelse return;
            try std.testing.expect(self.held[at]);
            const repeated = try self.light[at].apply(header.body[reader.seek..], self.sections);
            if (self.fresh[at]) self.repeated += repeated;
            return;
        }
        if (header.id != self.chunk_id) return;
        const x = try reader.takeInt(i32, .big);
        const z = try reader.takeInt(i32, .big);
        for (0..try reader.takeLeb128(u32)) |_| {
            _ = try reader.takeLeb128(u32);
            _ = try reader.take(8 * @as(usize, try reader.takeLeb128(u32)));
        }
        _ = try reader.take(try reader.takeLeb128(u32));
        // The scene has no block entities.
        try std.testing.expectEqual(@as(u32, 0), try reader.takeLeb128(u32));
        const at = slot(x, z) orelse return;
        // A client that holds nothing reads the sky over the sections it is not sent as open.
        if (!self.held[at]) for (0..self.sections) |section| {
            @memset(&self.light[at].layers[0][section], 0);
            @memset(&self.light[at].layers[1][section], 0xff);
        };
        self.held[at] = true;
        self.fresh[at] = true;
        _ = try self.light[at].apply(header.body[reader.seek..], self.sections);
    }

    fn body(self: *JoinClient, packet: sessions.Service.Taken) ![]const u8 {
        if (packet.meta.decoded == 0) return packet.bytes;
        var input: std.Io.Reader = .fixed(packet.bytes);
        var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &self.history);
        const bytes = self.inflated[0..packet.meta.decoded];
        try inflate.reader.readSliceAll(bytes);
        return bytes;
    }
};

const JoinOptions = struct {
    /// Ticks between two passes of the terrain thread once the block changes.
    period: u32,
    /// Where the block changes: over the players' heads in the column they stand in, two columns
    /// east, past the column beside theirs, or under the floor two columns east, a glowstone lit and
    /// put out, where nobody sees it. On the border: over their heads on the west face of the column
    /// east of theirs, which changes their column's light and the blocks its frame hides by.
    place: enum { under, beside, cellar, border } = .under,
    /// Once quiet, every frame kept around the block that says it is current is held to light solved
    /// fresh.
    frames: bool = false,
    /// As the block stops changing both players go far away, so the columns around it leave
    /// memory while their frames are behind, and the frames are held to light solved fresh.
    leave: bool = false,
    /// Once the second player has its view, the block changes for a while, then a hole is made in
    /// the floor over it, which shows the player the section under. What its client then holds of
    /// that section is held to light solved fresh at every pass.
    reveal: bool = false,
    /// Whether the block changes at all.
    edits: bool = true,
    /// The block stops changing once a column landed behind its blocks and was sent the joining
    /// player as they are, and what its client then holds is held to light solved fresh.
    quiet: bool = false,
    /// The block starts changing before the first player was sent the light of its columns, so the
    /// patches of the edits queue behind those of the light still coming in.
    cold: bool = false,
    /// With quiet, the block goes on changing this many ticks after the joining player has its
    /// view, before it stops.
    lasting: u32 = 0,
    /// While the block changes, the log has no room but what it keeps for the rest of a tick by the
    /// time light is patched, as where clients are far behind.
    tight: bool = false,
};

/// The ticks the joining player's view took, those that sent some of it, and the frames that landed
/// behind and were made current as they were sent.
const Joined = struct { ticks: u32, batches: u32, repaired: u64 };

/// A player stands where a block changes every tick and a second joins there.
fn joinWhereEdited(options: JoinOptions) !Joined {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    const radius = join_radius;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    var path_buffer: [64]u8 = undefined;
    const flags = [_]bool{ options.edits, options.quiet, options.cold, options.reveal, options.frames, options.leave, options.tight };
    var named: [flags.len]u8 = undefined;
    for (flags, &named) |flag, *letter| letter.* = if (flag) '1' else '0';
    const path = try std.fmt.bufPrint(&path_buffer, "edited-{d}-{t}-{s}-{d}", .{ options.period, options.place, &named, options.lasting });
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const resources = try records.Workspaces.init(allocator, io, .{});
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds"), .record_workspaces = resources });
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 3, .section_count = 3, .skylight = true };
    const world = try dimensions.create(.{ .name = "test:edited", .dimension = dimension });
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    var sink: Sink = .{};
    const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 2, .page_bytes = 128 * 1024, .protocols = &catalog.values });
    defer {
        if (service.tick_active) service.endTick(false);
        service.deinit();
    }
    const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
    // The first player stands under the block or beside it. The second joins there once it changes
    // every tick.
    const standing: Players.Player = .{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 8, .y = 70, .z = 8 }, .protocol = catalog.values[0].number };
    var player_records: [2]Players.Player = .{ standing, .{} };
    for (0..2) |index| service.credit[index].store((@as(u64, 1) << 32) | sessions.Service.active, .release);
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = 2, .render_distance = radius, .simulation_distance = 6 }, .spawn_world = world, .records = &player_records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const chunk_space = try store.openSpace("chunks");
    const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = load_cache + 144, .cache_groups = 8 }, .{ .metrics = &registry, .storage = chunk_space, .record_workspaces = resources });
    var source: Scene = .{};
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const light_rules = try test_blocks.vanilla(allocator);
    const domains = try Domains.init(allocator, .{}, .{ .players = &players });
    const digests = try allocator.create(lightning_rod.Digests);
    digests.* = .{};
    const loaded = try WorldBlocks.init(allocator, .{ .memory = 64 * 1024 * 1024, .loads = 8, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = terrain, .domains = domains, .worlds = dimensions, .digests = digests, .inputs = try idleInputs(allocator) });
    const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = load_budget, .occlusion = true, .fallback_biome = @intCast(game_data.registry.biomeId("minecraft:plains").?) }, .{ .metrics = &registry, .players = &players, .chunks = terrain, .sessions = service, .packets = encoding, .inputs = try idleInputs(allocator), .worlds = dimensions, .blocks = light_rules, .world_blocks = loaded, .lighting = try Lighting.init(allocator, .{ .chunk_sections = load_budget }, .{ .metrics = &registry, .blocks = light_rules, .chunks = terrain, .worlds = dimensions, .world_blocks = loaded }) });
    defer streaming.close(undefined);
    const changes = try BlockChanges.init(allocator, .{ .world_blocks = loaded, .streaming = streaming, .players = &players, .sessions = service, .packets = encoding });
    var background: Terrain = .{ .chunks = terrain, .streaming = streaming, .io = io };
    background.start();
    defer background.stop();
    var client: JoinClient = .{ .inflated = try allocator.alloc(u8, sessions.packet_bytes_max), .chunk_id = undefined, .light_id = undefined, .sections = dimension.sectionCount() + 2 };
    inline for (protocols.implementations) |Version| if (Version.protocol_number == catalog.values[0].number) {
        client.chunk_id = Version.Protocol.play.toClient.packetId(.level_chunk_with_light);
        client.light_id = Version.Protocol.play.toClient.packetId(.light_update);
    };
    const first = try allocator.create(JoinClient);
    first.* = client;
    first.player = 0;
    first.inflated = try allocator.alloc(u8, sessions.packet_bytes_max);
    const Run = struct {
        server: *sessions.Service,
        domains: *Domains,
        memory: *WorldBlocks,
        streams: *Streaming,
        changes: *BlockChanges,
        terrain: *chunks.Chunks,
        background: *Terrain,
        client: *JoinClient,
        /// The client of the player who stood there first.
        first: *JoinClient,
        world: u32,
        period: u32,
        editing: bool = false,
        ticks: u32 = 0,
        /// Where the block changes, and what it is every other tick, air between.
        x: i32,
        y: i32,
        state: u16,
        /// A block of the floor to take away this tick.
        hole: ?[3]i32 = null,
        tight: bool,
        /// Whether a client was owed light as a tick that changed the block ended.
        owed: bool = false,

        /// A tick in a tick's order: the block put or taken away and written, light patched and
        /// handed, then committed. Then, once a period, one pass of the terrain thread, all a thread
        /// busy with many players gets between two ticks.
        fn step(self: *@This(), io_: std.Io) !void {
            self.server.beginTick();
            self.domains.tick();
            try self.memory.tick();
            try self.streams.tick();
            if (self.editing) {
                const state: u16 = if (self.ticks % 2 == 0) self.state else 0;
                try self.memory.set(self.world, &.{.{ .position = .{ .x = self.x, .y = self.y, .z = 8 }, .state = state }}, .{});
                try self.memory.write();
            }
            if (self.hole) |at| {
                try self.memory.set(self.world, &.{.{ .position = .{ .x = at[0], .y = at[1], .z = at[2] }, .state = 0 }}, .{});
                try self.memory.write();
                self.hole = null;
            }
            self.ticks += 1;
            const log = &self.server.log;
            const reserve = log.reserve;
            if (self.tight and self.editing) log.reserve = log.memory.pool.pageCount();
            try self.changes.finish();
            try self.streams.endTick();
            log.reserve = reserve;
            self.owed = self.owed or (self.editing and !self.streams.lightSettled());
            self.server.endTick(true);
            try self.terrain.checkpoint();
            if (self.ticks % self.period != 0) return;
            try self.background.poll();
            while (try self.terrain.generation.processOne(io_)) {}
            try self.terrain.poll();
            var output = self.server.outputBatch();
            self.client.fresh = @splat(false);
            while (output.next()) |taken| {
                self.streams.clientsTook(taken);
                try self.client.took(taken);
                try self.first.took(taken);
            }
        }

        fn viewed(self: *const @This(), index: usize) bool {
            return self.streams.choosing.delivered[index] == Streaming.Horizon.count(radius);
        }
    };
    var run: Run = .{ .server = service, .domains = domains, .memory = loaded, .streams = streaming, .changes = changes, .terrain = terrain, .background = &background, .client = &client, .first = first, .world = world, .period = 1, .tight = options.tight, .x = switch (options.place) {
        .under => 8,
        .beside, .cellar => 40,
        .border => 16,
    }, .y = if (options.place == .cellar) 56 else 72, .state = @intCast(if (options.place == .cellar) game_data.registry.block_glowstone_default_state else game_data.registry.block_stone_default_state) };
    // The block's column is in memory, where the tick changes it, the first player has its view, and
    // unless cold, all the light the tick holds was sent.
    for (0..2048) |_| {
        const edited = domains.simulation.find(.{ .world = world, .x = @divFloor(run.x, 16), .z = 0 });
        if (run.viewed(0) and edited != @import("domains").domains.none and loaded.thereRow(edited) and (options.cold or (streaming.lightSettled() and streaming.allSettled()))) break;
        try run.step(io);
    } else return error.NeverReady;
    run.editing = options.edits;
    run.period = options.period;
    for (0..64) |_| try run.step(io);
    // The second player asks for the columns around the block, whose handed light each tick's edit
    // leaves stale by the next pass.
    player_records[1] = standing;
    player_records[1].handle = .{ .index = 1, .generation = 1 };
    player_records[1].uuid = 2;
    try players.rebuildIndexes();
    const joined = run.ticks;
    const repaired_before = streaming.counts.repaired.value();
    var batches: u32 = 0;
    for (0..1024) |_| {
        if (run.viewed(1)) break;
        const delivered = streaming.choosing.delivered[1];
        try run.step(io);
        batches += @intFromBool(streaming.choosing.delivered[1] != delivered);
        if (options.quiet and options.lasting == 0 and streaming.counts.repaired.value() != repaired_before) run.editing = false;
    } else return error.NeverViewed;
    const result: Joined = .{ .ticks = run.ticks - joined, .batches = batches, .repaired = streaming.counts.repaired.value() - repaired_before };
    // Light that follows a column is what differs from the light in it, and no more.
    try std.testing.expectEqual(0, client.repeated);
    if (options.reveal) {
        // The glowstone starts changing once the player holds its column, and the patches, which
        // the player does not see, queue behind each other.
        run.editing = true;
        for (0..48) |_| try run.step(io);
        run.editing = false;
        // The section under the floor is hidden from the player until the hole.
        try std.testing.expect(hiddenFrom(streaming, 1, .{ .x = 2, .z = 0 }) & 1 != 0);
        run.hole = .{ 40, 64, 8 };
        try run.step(io);
        const reference = try @import("lighting.zig").Workspace.init(allocator, try terrain.client(.{ .name = "lighting", .sections = @min(192, terrain.unbudgeted()) }), light_rules.light);
        const truth = try allocator.create(ClientLight);
        try solveColumn(reference, terrain, io, world, 2, 0, dimension, truth);
        // Light section 1 is the section under the floor. Once the client holds it as solved, it is
        // sent nothing older.
        const held = &client.light[JoinClient.slot(2, 0).?];
        var revealed = false;
        for (0..512) |_| {
            try run.step(io);
            const same = for (0..2) |layer| {
                if (!std.mem.eql(u8, &truth.layers[layer][1], &held.layers[layer][1])) break false;
            } else true;
            if (revealed and !same) return error.RevealedLightSetBack;
            revealed = revealed or same;
            if (revealed and streaming.allSettled() and streaming.lightSettled()) break;
        }
        try std.testing.expect(revealed and streaming.lightSettled());
        return result;
    }
    if (!options.quiet) return result;
    // A column of it landed behind its blocks, and was sent as they are.
    try std.testing.expect(result.repaired != 0);
    // Building goes on a while, as players who never stop do, in the columns it was sent.
    if (options.lasting != 0) {
        run.editing = true;
        run.owed = false;
        for (0..options.lasting) |_| try run.step(io);
        // Light patched for whoever has their view goes as it is, and is owed only without room.
        if (options.place == .beside) try std.testing.expectEqual(options.tight, run.owed);
    }
    run.editing = false;
    run.period = 1;
    const quiet_from = run.ticks;
    if (options.leave) {
        for (&player_records) |*record| record.position.x += 16 * 64;
        try players.rebuildIndexes();
    }
    var settled = false;
    for (0..if (options.leave) 1024 else 256) |_| {
        try run.step(io);
        settled = streaming.allSettled() and streaming.lightSettled() and (!options.leave or (run.viewed(0) and run.viewed(1)));
        if (settled) break;
    }
    try std.testing.expect(settled);
    // Light is sent in the tick that patched it, so what is left once it is quiet is a view on its way.
    if (!options.cold and !options.leave and !options.tight) try std.testing.expect(run.ticks - quiet_from <= 4);
    // Once quiet, nobody is sent light again: a column with nothing changing owes none.
    if (!options.leave) {
        const sent = client.light_packets;
        for (0..100) |_| try run.step(io);
        try std.testing.expectEqual(sent, client.light_packets);
    }
    if (options.leave) try std.testing.expectEqual(@import("domains").domains.none, domains.simulation.find(.{ .world = world, .x = 0, .z = 0 }));
    const reference = try @import("lighting.zig").Workspace.init(allocator, try terrain.client(.{ .name = "lighting", .sections = @min(192, terrain.unbudgeted()) }), light_rules.light);
    const truth = try allocator.create(ClientLight);
    // Every frame kept around the block is of its neighbourhood as it is, with the light solved
    // fresh: made again as its column went. While the column is here, one that is behind says so.
    if (options.frames or options.leave) for (0..JoinClient.side * JoinClient.side) |index| {
        const x = @as(i32, @intCast(index % JoinClient.side)) - radius;
        const z = @as(i32, @intCast(index / JoinClient.side)) - radius;
        try solveColumn(reference, terrain, io, world, x, z, dimension, truth);
        const frame = (try streaming.deps.lighting.storedFrame(world, x, z, dimension)) orelse {
            if (!options.leave) continue;
            std.debug.print("frame behind period={d} place={t} column={d},{d}\n", .{ options.period, options.place, x, z });
            return error.FrameBehind;
        };
        if (frame.header.trailing and !options.leave) continue;
        try std.testing.expect(!frame.header.trailing);
        const levels = try allocator.create([2048]u8);
        for (0..2) |layer| for (0..client.sections) |section| {
            try frame.layer(layer, section).write(levels);
            if (std.mem.eql(u8, &truth.layers[layer][section], levels)) continue;
            std.debug.print("stale frame period={d} place={t} column={d},{d} layer={d} section={d}\n", .{ options.period, options.place, x, z, layer, section });
            return error.StaleFrame;
        };
    };
    if (options.leave) return result;
    for (0..JoinClient.side * JoinClient.side) |index| {
        const x = @as(i32, @intCast(index % JoinClient.side)) - radius;
        const z = @as(i32, @intCast(index / JoinClient.side)) - radius;
        try solveColumn(reference, terrain, io, world, x, z, dimension, truth);
        // The player there first was sent the deltas before the other joined, the other the light
        // of the frames it was sent and what came after.
        for ([_]*JoinClient{ first, &client }) |model| {
            try std.testing.expect(model.held[index]);
            // Inside the view a client relights from the block changes it is sent, from the light
            // it held: exact if that was, which light owed, all of it sent once settled, makes sure
            // of. Here nothing hidden feeds what it sees: the stone floor shuts off the dark section
            // under it, so no column inside is owed light for an edit, and the client relights
            // them all. The joining player's is held to all of it unless the building went on.
            const inside = @abs(x) < radius and @abs(z) < radius;
            if (inside and (model.player == 0 or options.lasting != 0)) model.light[index] = truth.*;
            // Light section i lies over world section i - 1. One hidden from the player the client
            // holds as air lit 0, which nothing shows it.
            const hidden = hiddenFrom(streaming, model.player, .{ .x = x, .z = z }) << 1;
            for (0..2) |layer| for (0..model.sections) |section| {
                if (hidden & (@as(u32, 1) << @intCast(section)) != 0) continue;
                if (std.mem.eql(u8, &truth.layers[layer][section], &model.light[index].layers[layer][section])) continue;
                std.debug.print("stale light period={d} place={t} player={d} column={d},{d} layer={d} section={d}\n", .{ options.period, options.place, model.player, x, z, layer, section });
                return error.StaleClientLight;
            };
        }
    }
    return result;
}

/// The second player's view as long as it takes with nothing changing, a terrain pass each period.
fn joinUnedited(period: u32) !Joined {
    const joined = try joinWhereEdited(.{ .period = period, .edits = false });
    try std.testing.expectEqual(@as(u64, 0), joined.repaired);
    return joined;
}

test "a player joining where a block changes every tick gets its view from one terrain pass a tick, every other or every third" {
    for ([_]u32{ 1, 2, 3 }) |period| {
        const unedited = try joinUnedited(period);
        const edited = try joinWhereEdited(.{ .period = period });
        // The view goes out in the batches it goes in unedited, and each batch waits longer. Each
        // holds columns around the block, whose frames each tick's edit leaves stale: such a column
        // asks memory, which hands its light as the tick ends, and the next pass makes its frame,
        // which the tick makes current as it sends it. That is one pass for the first batch. What
        // the players see is worked out from the section their heads are in, which holds the block,
        // so each edit has it worked out again, two passes, which each later batch waits for as
        // well.
        try std.testing.expect(edited.ticks <= unedited.ticks + period * (1 + 3 * (unedited.batches - 1)));
        if (period > 1) try std.testing.expect(edited.repaired != 0);
    }
}

test "a player joining beside a block that changes every tick gets each batch of its view a pass later at most" {
    for ([_]u32{ 1, 2, 3 }) |period| {
        const unedited = try joinUnedited(period);
        const edited = try joinWhereEdited(.{ .period = period, .place = .beside });
        // Two columns east of the players, the block is not in the section their view is worked
        // out from, and the first batch, the column the player stands in, is not around it. Each
        // later batch waits a pass for light at most.
        try std.testing.expect(edited.ticks <= unedited.ticks + period * (unedited.batches - 1));
        if (period > 1) try std.testing.expect(edited.repaired != 0);
    }
}

test "a player joining where a block changes holds the light of its blocks once it is quiet" {
    for ([_]u32{ 2, 3 }) |period| {
        // Cold, the second player is sent columns while patches older than their frames still
        // queue, and is not sent those.
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .cold = true });
        _ = try joinWhereEdited(.{ .period = period, .quiet = true });
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .place = .beside });
    }
}

test "light there is no room to send is owed, and clients hold the light of their blocks once there is" {
    for ([_]bool{ false, true }) |tight| _ = try joinWhereEdited(.{ .period = 2, .quiet = true, .lasting = 20, .place = .beside, .tight = tight });
}

test "a section shown a player after newer light was sent it is not sent older light" {
    for ([_]u32{ 1, 2, 3 }) |period| _ = try joinWhereEdited(.{ .period = period, .place = .cellar, .edits = false, .reveal = true });
}

test "a block changed on a column border leaves every client and kept frame equal to light solved fresh once quiet" {
    for ([_]u32{ 2, 3 }) |period| {
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .place = .border, .frames = true });
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .place = .border, .frames = true, .cold = true });
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .frames = true });
    }
}

test "columns that leave memory while their frames are behind keep frames of light solved fresh" {
    for ([_]u32{ 2, 3 }) |period| _ = try joinWhereEdited(.{ .period = period, .quiet = true, .place = .border, .leave = true });
}

test "a player who joins while a block changes and the building goes on holds light solved fresh once quiet, then is sent none" {
    for ([_]u32{ 1, 2, 3 }) |period| {
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .lasting = 200 });
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .lasting = 200, .place = .beside });
        _ = try joinWhereEdited(.{ .period = period, .quiet = true, .lasting = 200, .place = .border, .frames = true });
    }
}
