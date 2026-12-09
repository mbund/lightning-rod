const vanilla_content = @import("vanilla_definitions").defaults;
const Visibility = @import("replication").visibility.Visibility;
const Streaming = @import("terrain").streaming.Streaming;
const Lighting = @import("terrain").lighting.Lighting;
const std = @import("std");
const Domains = @import("domains").domains.Domains;
const EntityColumns = @import("domains").entity_columns.EntityColumns;
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const inventories = @import("inventories");
const entities = @import("entities");
const worlds = @import("worlds");
const test_levels = @import("test_levels.zig");
const chunks = @import("chunks");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const network = @import("networking");
const game_data = @import("game_data");
const packets = @import("minecraft_packets");
const minecraft = @import("minecraft_model");
const Experience = @import("vanilla_survival").experience.Experience;
const StatusEffects = @import("vanilla_survival").status_effects.StatusEffects;
const ItemPhysics = @import("vanilla_item_entities").item_physics.ItemPhysics;
const Enchantments = @import("vanilla_items").enchantments.Enchantments;
const item_data = @import("vanilla_items").item_data;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const Mining = @import("vanilla_blocks").mining.Mining;
const Items = @import("vanilla_items").items.Items;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const Durability = @import("vanilla_items").item_properties.Durability;
const EquipmentSlots = @import("vanilla_items").item_properties.EquipmentSlots;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Input = @import("players").input.Input;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const Blocks = @import("terrain").block_sync.BlockSynchronization;
const BlockLoot = @import("vanilla_blocks").block_loot.BlockLoot;
const Levels = @import("vanilla_bodies").levels.Levels;
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;
const PlayerTicks = @import("players").player_ticks.PlayerTicks;
const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;
const Protocol = protocols.implementations[0].Protocol;
const selected_protocols = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
const position: minecraft.BlockPosition = .{ .x = 8, .y = 65, .z = 8 };
/// A clock this far on counts any dig in these tests done: the slowest, a spawner by hand, gains
/// 0.002 a tick and is done at 0.7, after 350 ticks.
const finished_ticks: u64 = 1 << 16;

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

const Client = struct { stage: i8 = -1, position: minecraft.BlockPosition = .{ .x = 0, .y = 0, .z = 0 } };
const Delivery = struct { packets: usize = 0, recipients: []usize };
const Fixture = struct {
    service: *sessions.Service,
    mining: *Mining,
    clients: []Client,
    received: []usize,
    other_world: u32,

    fn init(allocator: std.mem.Allocator, store: *storage.Store, registry: *metrics.Registry, count: usize) !Fixture {
        const sink = try allocator.create(Sink);
        sink.* = .{};
        const service = try sessions.Service.init(allocator, std.testing.io, .{ .context = sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = count, .pages = @max(1024, count * 4), .page_bytes = 32768, .protocols = &selected_protocols });
        errdefer service.deinit();
        const input = try Input.init(allocator, .{ .sessions = service });
        const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
        const workspaces = try records.Workspaces.init(allocator, std.testing.io, .{});
        const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 2 }, .{ .storage = try store.openSpace("worlds") });
        const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 };
        const world = try dimensions.create(.{ .name = "test:first", .dimension = dimension });
        const other_world = try dimensions.create(.{ .name = "test:second", .dimension = dimension });
        // Players are entities: the space comes first.
        const bodies = try entities.Entities.init(allocator, std.testing.io, .{}, .{ .metrics = registry, .storage = try store.openSpace("entities"), .record_workspaces = workspaces });
        const players = try Players.init(allocator, .{ .maximum = count, .world = world, .render_distance = 2, .simulation_distance = 2 }, .{ .record_workspaces = workspaces, .sessions = service, .packets = encoding, .input = input, .storage = try store.openSpace("players"), .worlds = dimensions, .entities = bodies });
        for (players.records, 0..) |*player, at| player.* = .{ .handle = .{ .index = @intCast(at), .generation = 1 }, .uuid = at + 1, .world = world, .stage = .ready, .protocol = selected_protocols[0].number, .position = .{ .x = 8, .y = 65, .z = 6.5 }, .on_ground = true };
        try players.rebuildIndexes();
        // Kinds size their resident columns by the loaded domain, so the domain comes first.
        const domains = try Domains.init(allocator, .{}, .{ .players = players });
        const entity_columns = try EntityColumns.init(allocator, .{}, .{ .domains = domains, .entities = bodies });
        const gameplay_definitions = try vanilla_content.prepare(allocator);
        const gameplay_definitions_kinds = try RecipeKinds.init(allocator, gameplay_definitions);
        const world_border = try WorldBorder.init(allocator, .{}, .{ .storage = try store.openSpace(WorldBorder.id), .worlds = dimensions, .dimensions = gameplay_definitions.dimensions, .players = players });
        const player_states = try PlayerStates.init(allocator, .{ .gamemode = .survival }, .{ .record_workspaces = workspaces, .players = players, .input = input, .packets = encoding, .storage = try store.openSpace(PlayerStates.id), .worlds = dimensions, .vanilla_worlds = undefined, .world_border = world_border });
        for (player_states.records, 0..) |*state, at| state.* = .{ .uuid = at + 1, .gamemode = .survival };
        const ownership = try inventories.Inventories.init(allocator, std.testing.io, .{ .format = @import("vanilla_items").item_data.format, .cache_slots = 1024, .cache_items = 8, .max_item_bytes = 1024 }, .{ .metrics = registry, .storage = try store.openSpace("inventory"), .record_workspaces = workspaces });
        const items = try Items.init(allocator, .{}, .{ .definitions = gameplay_definitions.items, .inventories = ownership, .registry_identity = undefined });
        const dropped = try ItemEntities.init(allocator, std.testing.io, .{}, .{
            .entities = bodies,
            .inventories = ownership,
            .items = items,
            .worlds = dimensions,
            .storage = try store.openSpace("drops"),
            .metrics = registry,
            .record_workspaces = workspaces,
        });
        const menus = try PlayerInventory.init(allocator, .{}, .{ .crafting = gameplay_definitions_kinds.crafting, .furnaces = gameplay_definitions_kinds.furnaces, .players = players, .player_states = player_states, .inventories = ownership, .items = items, .equipment = try EquipmentSlots.init(allocator, .{ .items = items, .enchantments = gameplay_definitions.enchantments }), .dropped = dropped });
        const terrain = try chunks.Chunks.init(allocator, std.testing.io, .{ .cache_sections = 256, .cache_groups = 8 }, .{ .metrics = registry, .storage = try store.openSpace("chunks"), .record_workspaces = workspaces });
        const light = try Lighting.init(allocator, .{ .chunk_sections = 24 }, .{ .metrics = registry, .blocks = &gameplay_definitions.blocks.published, .chunks = terrain, .worlds = dimensions });
        const streaming = try Streaming.init(allocator, std.testing.io, .{ .chunk_sections = 24, .occlusion = false }, .{ .metrics = registry, .players = players, .chunks = terrain, .sessions = service, .packets = encoding, .worlds = dimensions, .lighting = light, .blocks = &gameplay_definitions.blocks.published });
        const physics = try test_levels.itemPhysics(allocator, gameplay_definitions.blocks, terrain, dimensions);
        const blocks = try @import("terrain").block_changes.BlockChanges.init(allocator, .{ .world_blocks = physics.deps.levels.deps.world_blocks, .streaming = streaming, .players = players, .sessions = service, .packets = encoding });
        const experience = try Experience.init(allocator, .{}, .{ .enchantments = gameplay_definitions.enchantments, .dimensions = gameplay_definitions.dimensions, .players = players, .player_states = player_states, .world_border = world_border, .entities = bodies, .physics = physics, .block_edits = try test_levels.blockEdits(allocator, physics, players), .rain = try test_levels.dryRain(allocator), .inventories = ownership, .inventory = menus, .storage = try store.openSpace("experience"), .record_workspaces = workspaces });
        // Orbs hear of the columns that tick from the first tick on.
        domains.tick();
        try entity_columns.tick();
        // Turns are taken by hand here: the handlers are only kept.
        const turns = try allocator.create(PlayerTicks);
        turns.* = .{ .deps = .{ .players = players }, .joined = &.{}, .taken = &.{} };
        // Only what digging asks of effects, which a player here has none of.
        const status_effects = try allocator.create(StatusEffects);
        status_effects.store = try .init(allocator, &bodies.pool);
        status_effects.heads = try allocator.alloc(u32, players.records.len);
        @memset(status_effects.heads, @import("vanilla_survival").effects.none);
        const mining = try Mining.allocate(allocator, .{}, .{ .status_effects = status_effects, .enchantments = gameplay_definitions.enchantments, .block_definitions = gameplay_definitions.blocks, .attributes = try EquipmentAttributes.init(allocator, .{}, .{ .players = players, .player_states = player_states, .items = items, .enchantments = gameplay_definitions.enchantments, .client = gameplay_definitions.client }), .definitions = gameplay_definitions.mining, .visibility = try Visibility.init(allocator, .{}, .{ .players = players }), .metrics = registry, .storage = try store.openSpace("mining"), .players = players, .player_states = player_states, .world_border = world_border, .input = input, .inventories = ownership, .items = items, .durability = try Durability.init(allocator, .{ .items = items, .inventories = ownership, .enchantments = gameplay_definitions.enchantments }), .worlds = dimensions, .chunks = terrain, .world_blocks = physics.deps.levels.deps.world_blocks, .menus = menus, .loot = try BlockLoot.init(allocator, .{}, .{ .loot = gameplay_definitions.loot, .mining = gameplay_definitions.mining, .levels = physics.deps.levels, .world_blocks = physics.deps.levels.deps.world_blocks, .inventories = ownership, .items = items, .dropped = dropped, .experience = experience }), .levels = physics.deps.levels, .blocks = blocks, .actions = try BlockActions.init(allocator, .{}), .player_ticks = turns });
        const tool: inventories.Stack = .{ .item = try items.define("minecraft:diamond_pickaxe"), .count = 1 };
        for (players.records) |player| try std.testing.expect(try ownership.set(.{ .owner = player.uuid, .index = 36 }, 0, tool));
        try terrain.setBlock(world, .{ .x = position.x, .y = position.y, .z = position.z }, game_data.registry.block_obsidian_default_state);
        try terrain.setBlock(world, .{ .x = position.x + 1, .y = position.y, .z = position.z }, game_data.registry.block_obsidian_default_state);
        const clients = try allocator.alloc(Client, count * count);
        @memset(clients, .{});
        var fixture: Fixture = .{ .service = service, .mining = mining, .clients = clients, .received = try allocator.alloc(usize, count), .other_world = other_world };
        for (0..count) |index| fixture.open(index);
        return fixture;
    }

    /// Its connection is the one its player now has.
    fn open(self: *Fixture, index: usize) void {
        const handle = self.mining.deps.players.records[index].handle.?;
        self.service.credit[index].store((@as(u64, handle.generation) << 32) | sessions.Service.active, .release);
    }

    fn deinit(self: *Fixture) void {
        const streaming = self.mining.deps.blocks.deps.streaming;
        self.service.unsubscribeOutput(streaming.changed);
        self.mining.deps.chunks.unsubscribeReady(streaming.changed);
        self.service.deinit();
    }

    fn dig(self: *Fixture, index: usize, status: i32, at: minecraft.BlockPosition) !void {
        var buffer: [128]u8 = undefined;
        const packet = try Protocol.play.toServer.write(&buffer).player_action();
        const action = try packet.action(status);
        const located = try action.pos(.{ .x = at.x, .y = @intCast(at.y), .z = at.z });
        const bytes = (try (try located.data3d(1)).sequence(0)).finish();
        const incoming = [_][]const u8{bytes};
        const events = [_]sessions.Event{.{ .input = .{ .handle = self.mining.deps.players.records[index].handle.?, .protocol = selected_protocols[0].number, .packets = .{ .packets = &incoming } } }};
        self.service.input_events = &events;
        defer self.service.input_events = &.{};
        try self.mining.deps.input.tick(std.testing.failing_allocator);
    }

    /// Finishes a player's dig as its client does once the block is done: started at tick zero,
    /// so a clock moved on by `finished_ticks` counts any dig here done.
    fn finishDig(self: *Fixture, index: usize, at: minecraft.BlockPosition) !void {
        std.debug.assert(self.mining.deps.players.ticks >= finished_ticks);
        self.mining.states[index].started = 0;
        try self.dig(index, 2, at);
    }

    fn tick(self: *Fixture) !Delivery {
        self.service.beginTick();
        return self.finishTick();
    }

    fn finishTick(self: *Fixture) !Delivery {
        self.mining.deps.players.ticks += 1;
        {
            errdefer self.service.endTick(false);
            self.mining.deps.visibility.tick();
            try self.mining.tick();
            // Every player's turn, as the entities' pass gives them.
            try self.mining.turn(self.mining.deps.players.activeSlots());
            try self.mining.afterEntities(self.mining.deps.players.activeSlots());
        }
        self.service.endTick(true);
        self.service.flush();
        @memset(self.received, 0);
        var result: Delivery = .{ .recipients = self.received };
        var batch = self.service.outputBatch();
        while (batch.next()) |packet| {
            const header = try Protocol.play.toClient.readHeader(packet.bytes);
            if (header.id != Protocol.play.toClient.packetId(.block_destruction)) continue;
            const reader = Protocol.play.toClient.packet_block_destruction.read(header.body);
            const entity, const located = try reader.id();
            const at, const staged = try located.pos();
            const stage, const done = try staged.progress();
            try done.finish();
            const subject: usize = @intCast(entity - 1);
            try std.testing.expect(subject < self.mining.states.len);
            const current: minecraft.BlockPosition = .{ .x = at.x, .y = at.y, .z = at.z };
            var recipient_iterator = packet.recipients.iterator();
            while (recipient_iterator.next()) |recipient| {
                try std.testing.expect(recipient.index != subject);
                const client = &self.clients[recipient.index * self.mining.states.len + subject];
                if (stage < 0) {
                    client.stage = -1;
                } else {
                    client.* = .{ .stage = stage, .position = current };
                }
                result.recipients[recipient.index] += 1;
            }
            result.packets += 1;
        }
        return result;
    }

    fn clearClient(self: *Fixture, index: usize) void {
        const count = self.mining.states.len;
        @memset(self.clients[index * count ..][0..count], .{});
    }
};

pub fn benchmarkReplication() !void {
    var output_buffer: [1024]u8 = undefined;
    var output = std.Io.File.stdout().writer(std.testing.io, &output_buffer);
    for ([_]usize{ 16, 64, 256, 513 }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = failing.allocator();
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/mining", .{temporary.sub_path});
        var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
        defer registry.deinit();
        var fixture = try Fixture.init(allocator, &store, &registry, count);
        defer fixture.deinit();
        failing.fail_index = failing.alloc_index;
        fixture.service.beginTick();
        for (0..count) |index| try fixture.dig(index, 0, position);
        const initial = try fixture.finishTick();
        try std.testing.expectEqual(count, initial.packets);
        for (initial.recipients[0..count]) |received| try std.testing.expectEqual(count - 1, received);
        for (0..count) |recipient| for (0..count) |subject| {
            if (recipient != subject) try std.testing.expectEqual(@as(i8, 0), fixture.clients[recipient * count + subject].stage);
        };
        const pairs = fixture.mining.pair_checks.value();
        const audience = fixture.mining.audience_checks.value();
        const observers = fixture.mining.observer_checks.value();
        const ownership = fixture.mining.deps.inventories;
        const terrain = fixture.mining.deps.chunks;
        const reads = ownership.items.metrics.reads.value() + ownership.cache.metrics.reads.value() + terrain.cache.metrics.reads.value();
        for (0..16) |_| try std.testing.expectEqual(@as(usize, 0), (try fixture.tick()).packets);
        try std.testing.expectEqual(pairs, fixture.mining.pair_checks.value());
        try std.testing.expectEqual(audience, fixture.mining.audience_checks.value());
        try std.testing.expectEqual(@as(u64, @intCast(count * 16)), fixture.mining.observer_checks.value() - observers);
        try std.testing.expectEqual(reads, ownership.items.metrics.reads.value() + ownership.cache.metrics.reads.value() + terrain.cache.metrics.reads.value());
        try output.interface.print("mining players={d} ticks=16 observer_checks={d} progress_pairs=0 changed_audience_checks=0 packets=0 storage_reads=0\n", .{ count, count * 16 });
    }
    try output.interface.flush();
}

pub fn verifyDelivery() !void {
    const count = 8;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = failing.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/mining", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry, count);
    defer fixture.deinit();
    const exclusion = try fixture.mining.deps.visibility.createLayer();
    failing.fail_index = failing.alloc_index;
    const players = fixture.mining.deps.players;
    fixture.service.beginTick();
    for (0..count) |index| try fixture.dig(index, 0, position);
    _ = try fixture.finishTick();
    const hidden_subject = players.records[0].handle.?;
    try exclusion.updateMany(&.{.{ .subjects = &.{hidden_subject}, .observers = .{ .players = .{ .words = &.{6}, .capacity = players.records.len } }, .channels = &.{fixture.mining.deps.visibility.player_entity}, .excluded = true }});
    const hidden = try fixture.tick();
    try std.testing.expectEqual(@as(usize, 2), hidden.recipients[1] + hidden.recipients[2]);
    try std.testing.expectEqual(@as(i8, -1), fixture.clients[count].stage);
    try std.testing.expectEqual(@as(i8, -1), fixture.clients[2 * count].stage);
    try exclusion.updateMany(&.{.{ .subjects = &.{hidden_subject}, .observers = .{ .players = .{ .words = &.{6}, .capacity = players.records.len } }, .channels = &.{fixture.mining.deps.visibility.player_entity}, .excluded = false }});
    const revealed = try fixture.tick();
    try std.testing.expectEqual(@as(usize, 2), revealed.recipients[1] + revealed.recipients[2]);
    try std.testing.expectEqual(@as(i8, 0), fixture.clients[count].stage);
    try std.testing.expectEqual(@as(i8, 0), fixture.clients[2 * count].stage);
    const block = game_data.registry.blocks[game_data.registry.block_state_to_block[game_data.registry.block_obsidian_default_state]];
    const loot = fixture.mining.deps.definitions.evaluate(game_data.registry.block_obsidian_default_state, fixture.mining.states[0].tool.kind);
    const stage_ticks: u64 = @intFromFloat(@ceil(block.hardness * @as(f32, if (loot.harvest) 30 else 100) / loot.speed / 10));
    players.ticks = stage_ticks;
    _ = try fixture.tick();
    for (0..count) |recipient| for (0..count) |subject| {
        if (recipient != subject) try std.testing.expectEqual(@as(i8, 1), fixture.clients[recipient * count + subject].stage);
    };

    players.ticks = 2 * stage_ticks;
    _ = try fixture.tick();
    for (0..count) |recipient| for (0..count) |subject| {
        if (recipient != subject) try std.testing.expectEqual(@as(i8, 2), fixture.clients[recipient * count + subject].stage);
    };
    const pairs = fixture.mining.pair_checks.value();
    for (0..3) |_| try std.testing.expectEqual(@as(usize, 0), (try fixture.tick()).packets);
    try std.testing.expectEqual(pairs, fixture.mining.pair_checks.value());

    const next: minecraft.BlockPosition = .{ .x = position.x + 1, .y = position.y, .z = position.z };
    fixture.service.beginTick();
    try fixture.dig(0, 0, next);
    const retarget = try fixture.finishTick();
    for (1..count) |recipient| {
        try std.testing.expectEqual(@as(usize, 1), retarget.recipients[recipient]);
        try std.testing.expectEqual(@as(i8, 0), fixture.clients[recipient * count].stage);
        try std.testing.expectEqual(next, fixture.clients[recipient * count].position);
    }
    const added = try fixture.tick();
    try std.testing.expectEqual(@as(usize, 0), added.packets);
    try std.testing.expectEqual(@as(usize, 0), added.recipients[1]);
    try std.testing.expectEqual(next, fixture.clients[count].position);
    fixture.service.beginTick();
    try fixture.dig(0, 1, next);
    try fixture.dig(2, 1, position);
    _ = try fixture.finishTick();
    for (0..count) |recipient| {
        try std.testing.expectEqual(@as(i8, -1), fixture.clients[recipient * count].stage);
        try std.testing.expectEqual(@as(i8, -1), fixture.clients[recipient * count + 2].stage);
    }

    const audience = fixture.mining.audience_checks.value();
    players.records[2].position.x = 256;
    try players.rebuildIndexes();
    const departed = try fixture.tick();
    try std.testing.expectEqual(count - 2, departed.recipients[2]);
    try std.testing.expectEqual(@as(u64, 1), fixture.mining.audience_checks.value() - audience);
    for (fixture.clients[2 * count ..][0..count]) |client| try std.testing.expectEqual(@as(i8, -1), client.stage);
    players.records[2].position.x = 8;
    try players.rebuildIndexes();
    const returned = try fixture.tick();
    try std.testing.expectEqual(count - 2, returned.recipients[2]);
    for (returned.recipients[0..count], 0..) |received, recipient| if (recipient != 2) try std.testing.expectEqual(@as(usize, 0), received);

    const home = players.records[2].world;
    players.records[2].world = fixture.other_world;
    fixture.clearClient(2);
    try players.rebuildIndexes();
    try std.testing.expectEqual(@as(usize, 0), (try fixture.tick()).packets);
    players.records[2].world = home;
    fixture.clearClient(2);
    try players.rebuildIndexes();
    try std.testing.expectEqual(count - 2, (try fixture.tick()).recipients[2]);

    players.records[3].handle.?.generation += 1;
    fixture.clearClient(3);
    fixture.open(3);
    try players.rebuildIndexes();
    const rejoined = try fixture.tick();
    try std.testing.expectEqual(count - 3, rejoined.recipients[3]);
    for (0..count) |recipient| try std.testing.expectEqual(@as(i8, -1), fixture.clients[recipient * count + 3].stage);

    players.records[4].life += 1;
    fixture.clearClient(4);
    const respawned = try fixture.tick();
    try std.testing.expectEqual(count - 4, respawned.recipients[4]);
    for (respawned.recipients[0..count], 0..) |received, recipient| if (recipient != 4) try std.testing.expectEqual(@as(usize, 0), received);

    fixture.service.beginTick();
    try fixture.dig(5, 1, position);
    _ = try fixture.finishTick();
    players.records[5].stage = .awaiting_teleport;
    _ = try fixture.tick();
    players.ticks = 3 * stage_ticks;
    _ = try fixture.tick();
    players.records[5].stage = .ready;
    const ready = try fixture.tick();
    try std.testing.expectEqual(count - 4, ready.recipients[5]);
    for (ready.recipients[0..count], 0..) |received, recipient| if (recipient != 5) try std.testing.expectEqual(@as(usize, 0), received);

    players.records[6].handle = null;
    try players.rebuildIndexes();
    const disconnected = try fixture.tick();
    try std.testing.expectEqual(@as(usize, 0), disconnected.recipients[6]);
    for (0..count) |recipient| {
        if (recipient != 6) try std.testing.expectEqual(@as(i8, -1), fixture.clients[recipient * count + 6].stage);
    }
}

pub fn verifyReadWindow() !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/mining-window", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry, 2);
    defer fixture.deinit();
    fixture.mining.deps.players.ticks = finished_ticks;
    const Action = struct {
        terrain: *chunks.Chunks,
        calls: usize = 0,

        fn apply(self: *@This(), request: BlockActions.Request) !BlockActions.Result {
            try std.testing.expectEqual(@as(usize, 0), self.terrain.cache.pinned_entries);
            self.calls += 1;
            try self.terrain.setBlock(request.player.world, request.position, 0);
            try self.terrain.setBlock(request.player.world, .{ .x = request.position.x + 1, .y = request.position.y, .z = request.position.z }, 0);
            return .applied;
        }
    };
    var action: Action = .{ .terrain = fixture.mining.deps.chunks };
    const obsidian: u16 = @intCast(game_data.registry.block_obsidian_default_state);
    try fixture.mining.deps.actions.register(BlockActions.Handler.init(&action, obsidian, obsidian, Action.apply));
    for (0..fixture.mining.deps.players.records.len) |index| {
        fixture.mining.deps.player_states.records[index].gamemode = .creative;
        try fixture.dig(index, 0, .{ .x = position.x + @as(i32, @intCast(index)), .y = position.y, .z = position.z });
    }
    // Broken as the dig is handled, before any move after it in the same input is checked.
    try std.testing.expectEqual(@as(usize, 1), action.calls);
    _ = try fixture.tick();
    try std.testing.expectEqual(@as(usize, 1), action.calls);
    for (fixture.mining.states) |state| {
        try std.testing.expect(!state.active);
        try std.testing.expectEqual(@as(i8, -1), state.stage);
    }
    try std.testing.expectEqual(@as(usize, 0), action.terrain.cache.pinned_entries);
    const dropped = fixture.mining.deps.loot.deps.dropped;
    try std.testing.expectEqual(@as(usize, 0), dropped.count());

    const player = &fixture.mining.deps.players.records[0];
    fixture.mining.deps.player_states.records[0].gamemode = .survival;
    const ownership = fixture.mining.deps.inventories;
    const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
    const before = (try ownership.get(slot)).stack.?;
    const at: chunks.Position = .{ .x = position.x, .y = position.y, .z = position.z };
    try action.terrain.setBlock(player.world, at, game_data.registry.block_stone_default_state);
    try fixture.dig(0, 0, position);
    try fixture.finishDig(0, position);
    _ = try fixture.tick();
    try std.testing.expectEqual(@as(u16, 0), (try fixture.mining.deps.world_blocks.read(1, player.world, .{at}))[0]);
    try std.testing.expectEqual(@as(usize, 1), action.calls);
    try std.testing.expectEqual(@as(usize, 1), dropped.count());
    const worn = (try ownership.get(slot)).stack.?;
    try std.testing.expectEqual(@as(u16, 1), worn.count);
    try std.testing.expect(!inventories.Stack.sameItem(before, worn));
    var rows = dropped.rows();
    const row = (try rows.next()).?;
    try std.testing.expect((try rows.next()) == null);
    try std.testing.expect(row.metadata.alive);
    const body = (try dropped.deps.entities.getById(row.id)).?;
    const loot = (try ownership.get(ItemEntities.slot(body))).stack.?;
    try std.testing.expectEqual(@as(u16, 1), loot.count);
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:cobblestone").?)), try fixture.mining.deps.items.kind(loot));
}

pub fn verifyNeighborhoods() !void {
    for ([_]usize{ 16, 64, 256 }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = failing.allocator();
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/mining-neighborhoods", .{temporary.sub_path});
        var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
        defer registry.deinit();
        var fixture = try Fixture.init(allocator, &store, &registry, count);
        defer fixture.deinit();
        const players = fixture.mining.deps.players;
        const terrain = fixture.mining.deps.chunks;
        const target: minecraft.BlockPosition = .{ .x = 16, .y = position.y, .z = position.z };
        try terrain.setBlock(players.records[0].world, .{ .x = target.x, .y = target.y, .z = target.z }, game_data.registry.block_obsidian_default_state);
        try terrain.setBlock(fixture.other_world, .{ .x = target.x, .y = target.y, .z = target.z }, game_data.registry.block_obsidian_default_state);
        for (players.records) |*player| player.position.x = 15.9;
        try players.rebuildIndexes();
        const layer = try fixture.mining.deps.visibility.createLayer();
        const hidden = players.records[0].handle.?;
        const excluded = try allocator.alloc(usize, std.math.divCeil(usize, count, @bitSizeOf(usize)) catch unreachable);
        @memset(excluded, 0);
        excluded[0] = 2;
        try layer.updateMany(&.{.{ .subjects = &.{hidden}, .observers = .{ .players = .{ .words = excluded, .capacity = players.records.len } }, .channels = &.{fixture.mining.deps.visibility.player_entity}, .excluded = true }});
        failing.fail_index = failing.alloc_index;
        fixture.service.beginTick();
        for (0..count) |index| try fixture.dig(index, 0, target);
        _ = try fixture.finishTick();
        for (0..4) |step| {
            for (players.records, 0..) |*player, index| switch (step) {
                0 => player.position.x = 16.1,
                1 => {
                    if (index % 2 == 0) player.position.x += 1024;
                },
                2 => {
                    if (index % 2 == 0) player.world = fixture.other_world;
                },
                3 => {
                    player.world = try players.spawnWorld();
                    player.position.x = -16.1;
                },
                else => unreachable,
            };
            try players.rebuildIndexes();
            _ = try fixture.tick();
            for (players.records, fixture.mining.views, 0..) |subject, view, index| {
                for (players.records, 0..) |observer, other| {
                    const expected = index != other and subject.world == observer.world and
                        @abs(@floor(subject.position.x / 16) - @floor(observer.position.x / 16)) <= @as(f64, @floatFromInt(players.config.render_distance)) and
                        @abs(@floor(subject.position.z / 16) - @floor(observer.position.z / 16)) <= @as(f64, @floatFromInt(players.config.render_distance)) and
                        fixture.mining.deps.visibility.player_entity.allows(subject.handle.?, other);
                    try std.testing.expectEqual(expected, view.interested.view().contains(other));
                }
            }
            try std.testing.expectEqual(@as(usize, 0), terrain.cache.pinned_entries);
        }
    }
}

pub fn verifyExperience() !void {
    var definitions_memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer definitions_memory.deinit();
    const definitions = try vanilla_content.prepare(definitions_memory.allocator());
    const Case = struct { block: []const u8, minimum: i32, maximum: i32 };
    for ([_]Case{
        .{ .block = "minecraft:coal_ore", .minimum = 0, .maximum = 2 },
        .{ .block = "minecraft:deepslate_coal_ore", .minimum = 0, .maximum = 2 },
        .{ .block = "minecraft:diamond_ore", .minimum = 3, .maximum = 7 },
        .{ .block = "minecraft:deepslate_diamond_ore", .minimum = 3, .maximum = 7 },
        .{ .block = "minecraft:emerald_ore", .minimum = 3, .maximum = 7 },
        .{ .block = "minecraft:lapis_ore", .minimum = 2, .maximum = 5 },
        .{ .block = "minecraft:redstone_ore[lit=false]", .minimum = 1, .maximum = 5 },
        .{ .block = "minecraft:deepslate_redstone_ore[lit=true]", .minimum = 1, .maximum = 5 },
        .{ .block = "minecraft:nether_quartz_ore", .minimum = 2, .maximum = 5 },
        .{ .block = "minecraft:nether_gold_ore", .minimum = 0, .maximum = 1 },
        .{ .block = "minecraft:iron_ore", .minimum = 0, .maximum = 0 },
        .{ .block = "minecraft:copper_ore", .minimum = 0, .maximum = 0 },
        .{ .block = "minecraft:gold_ore", .minimum = 0, .maximum = 0 },
        .{ .block = "minecraft:spawner", .minimum = 15, .maximum = 43 },
    }) |case| {
        const state: u16 = @intCast(game_data.registry.blockStateId(case.block).?);
        const reward = game_data.physics.experience(game_data.registry.block_state_to_block[state]);
        try std.testing.expectEqual(case.minimum, reward.minimum);
        try std.testing.expectEqual(case.maximum, reward.maximum());
        // Only the level's random and the mining definitions are read in sampling.
        var levels: Levels = undefined;
        var level_random: JavaRandom = .init(19);
        levels.random = &level_random;
        var loot: BlockLoot = undefined;
        loot.deps.mining = definitions.mining;
        loot.deps.levels = &levels;
        var expected: JavaRandom = .init(19);
        for (0..1024) |_| {
            const amount = loot.experience(state);
            // SpawnerBlock's 15 and two draws of 15, DropExperienceBlock's UniformInt, or its
            // ConstantInt with no draw.
            const reference = if (std.mem.eql(u8, case.block, "minecraft:spawner"))
                15 + expected.nextIntBounded(15) + expected.nextIntBounded(15)
            else if (case.minimum == case.maximum)
                case.minimum
            else
                expected.nextIntBounded(case.maximum - case.minimum + 1) + case.minimum;
            try std.testing.expectEqual(reference, amount);
        }
        try std.testing.expectEqual(expected.state(), levels.random.state());
    }
    for ([_]i32{ game_data.registry.block_sculk_default_state, game_data.registry.block_sculk_catalyst_default_state, game_data.registry.block_sculk_sensor_default_state, game_data.registry.block_calibrated_sculk_sensor_default_state, game_data.registry.block_sculk_shrieker_default_state }, [_]i32{ 1, 5, 5, 5, 5 }) |state, expected| {
        const reward = game_data.physics.experience(game_data.registry.block_state_to_block[@intCast(state)]);
        try std.testing.expectEqual(expected, reward.minimum);
        try std.testing.expectEqual(expected, reward.maximum());
        try std.testing.expect(reward.enchantments);
        const ordinary = definitions.mining.evaluate(@intCast(state), null);
        try std.testing.expect(ordinary.harvest);
        try std.testing.expectEqual(expected, ordinary.experience.maximum());
    }
    const Break = struct { tool: ?[]const u8 = "minecraft:diamond_pickaxe", enchantment: ?[]const u8 = null, block: []const u8 = "minecraft:diamond_ore", mode: minecraft.GameMode = .survival, minimum: i32 = 0, maximum: i32 = 0, crowded: bool = false, denied: bool = false, break_tool: bool = false };
    for ([_]Break{
        .{ .minimum = 3, .maximum = 7 },
        .{ .enchantment = "minecraft:fortune", .minimum = 3, .maximum = 7 },
        .{ .enchantment = "minecraft:silk_touch" },
        .{ .enchantment = "minecraft:silk_touch", .break_tool = true },
        .{ .tool = null },
        .{ .tool = "minecraft:wooden_pickaxe" },
        .{ .tool = "minecraft:stone_pickaxe" },
        .{ .tool = "minecraft:golden_pickaxe" },
        .{ .tool = "minecraft:iron_pickaxe", .minimum = 3, .maximum = 7 },
        .{ .tool = "minecraft:netherite_pickaxe", .minimum = 3, .maximum = 7 },
        .{ .tool = "minecraft:wooden_pickaxe", .enchantment = "minecraft:silk_touch" },
        .{ .mode = .creative },
        .{ .mode = .spectator },
        .{ .mode = .adventure },
        .{ .block = "minecraft:spawner", .enchantment = "minecraft:silk_touch", .minimum = 15, .maximum = 43 },
        .{ .block = "minecraft:spawner", .tool = null },
        .{ .block = "minecraft:spawner", .tool = "minecraft:wooden_pickaxe", .minimum = 15, .maximum = 43 },
        // Orbs everywhere already: mining goes ahead all the same, as nothing is refused for room.
        .{ .crowded = true, .minimum = 3 + 64, .maximum = 7 + 64 },
        .{ .denied = true },
    }, 0..) |case, ordinal| {
        var directory = std.testing.tmpDir(.{});
        defer directory.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/mining-xp-{d}", .{ directory.sub_path, ordinal });
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .capacity = 256 });
        defer registry.deinit();
        var fixture = try Fixture.init(allocator, &store, &registry, 1);
        defer fixture.deinit();
        fixture.mining.deps.players.ticks = finished_ticks;
        const player = &fixture.mining.deps.players.records[0];
        fixture.mining.deps.player_states.records[0].gamemode = case.mode;
        const world = player.world;
        const state: u16 = @intCast(game_data.registry.blockStateId(case.block).?);
        const target: chunks.Position = .{ .x = position.x, .y = position.y, .z = position.z };
        try fixture.mining.deps.chunks.setBlock(world, target, state);
        const item_kind: u32 = if (case.tool) |name| @intCast(game_data.registry.itemId(name).?) else 0;
        var components: [2]item_data.Component = undefined;
        var component_count: usize = 0;
        var enchantment_bytes: [128]u8 = undefined;
        if (case.enchantment) |name| {
            var entries = [_]Enchantments.Entry{.{ .name = name, .level = 1 }};
            components[component_count] = .{ .key = item_data.key(.enchantments), .value = try Enchantments.encode(&entries, &enchantment_bytes) };
            component_count += 1;
        }
        var damage_bytes: [5]u8 = undefined;
        if (case.break_tool) {
            const rest = try game_data.encoding.write_varint(&damage_bytes, game_data.registry.items[item_kind].max_durability - 1);
            components[component_count] = .{ .key = item_data.key(.damage), .value = damage_bytes[0 .. damage_bytes.len - rest.len] };
            component_count += 1;
        }
        const tool: ?inventories.Stack = if (case.tool != null) .{ .item = try item_data.define(fixture.mining.deps.inventories, item_kind, components[0..component_count]), .count = 1 } else null;
        const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
        const held = try fixture.mining.deps.inventories.get(slot);
        try std.testing.expect(try fixture.mining.deps.inventories.set(slot, held.revision, tool));
        const xp = fixture.mining.deps.loot.deps.experience;
        if (case.crowded) {
            for (0..64) |index| try xp.award(world, .{ @as(f64, @floatFromInt(index)) * 2 + 32, 65, 0 }, 1);
        }
        const Reject = struct {
            fn apply(_: *@This(), _: BlockActions.Request) !BlockActions.Result {
                return .denied;
            }
        };
        var rejection: Reject = .{};
        if (case.denied) try fixture.mining.deps.actions.register(BlockActions.Handler.init(&rejection, state, state, Reject.apply));
        const random_before = fixture.mining.deps.levels.random.state();
        bounded.fail_index = bounded.alloc_index;
        try fixture.dig(0, 0, position);
        if (fixture.mining.states[0].active) try fixture.finishDig(0, position);
        _ = try fixture.tick();
        var total: i32 = 0;
        var live: [128]u64 = undefined;
        for (try xp.live(&live)) |entity| {
            const found = (try xp.get(entity)).?;
            total += found.orb.value * found.orb.count;
            if (!case.crowded) try std.testing.expectEqual(@as([3]f64, .{ 8.5, 65.5, 8.5 }), found.body.?.position);
        }
        try std.testing.expect(total >= case.minimum and total <= case.maximum);
        if (ordinal <= 1) {
            // Vanilla's draws in its order: fortune's ApplyBonusCount.OreDrops, the diamond's
            // popResource, then the ore's UniformInt of 3 to 7.
            var replay: JavaRandom = .restore(random_before);
            if (ordinal == 1) _ = replay.nextIntBounded(3);
            for (0..5) |_| _ = replay.nextDouble();
            try std.testing.expectEqual(replay.nextIntBounded(5) + 3, total);
            try std.testing.expectEqual(replay.state(), fixture.mining.deps.levels.random.state());
        }
        const refused = case.denied or case.mode == .spectator or case.mode == .adventure;
        try std.testing.expectEqual(if (refused) state else @as(u16, 0), (try fixture.mining.deps.world_blocks.read(1, world, .{target}))[0]);
        if (refused) {
            try std.testing.expectEqual(tool, (try fixture.mining.deps.inventories.get(slot)).stack);
            try std.testing.expectEqual(random_before, fixture.mining.deps.levels.random.state());
        }
        if (case.break_tool) try std.testing.expect((try fixture.mining.deps.inventories.get(slot)).stack == null);
        const loot = fixture.mining.deps.definitions.evaluate(state, fixture.mining.states[0].tool.kind);
        const dropped = fixture.mining.deps.loot.deps.dropped;
        const should_drop = !refused and case.mode != .creative and loot.harvest and !std.mem.eql(u8, case.block, "minecraft:spawner");
        try std.testing.expectEqual(@as(usize, @intFromBool(should_drop)), dropped.count());
        var drops = dropped.rows();
        while ((try drops.next())) |row| if (row.metadata.alive) {
            const body = (try dropped.deps.entities.getById(row.id)).?;
            const stack = (try fixture.mining.deps.inventories.get(ItemEntities.slot(body))).stack.?;
            try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId(if (case.enchantment != null and std.mem.eql(u8, case.enchantment.?, "minecraft:silk_touch")) "minecraft:diamond_ore" else "minecraft:diamond").?)), try fixture.mining.deps.items.kind(stack));
        };
        const completed_random = fixture.mining.deps.levels.random.state();
        try fixture.dig(0, 2, position);
        _ = try fixture.tick();
        var repeated: i32 = 0;
        for (try xp.live(&live)) |entity| {
            const found = (try xp.get(entity)).?;
            repeated += found.orb.value * found.orb.count;
        }
        try std.testing.expectEqual(total, repeated);
        try std.testing.expectEqual(completed_random, fixture.mining.deps.levels.random.state());
    }
}
