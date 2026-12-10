const vanilla_content = @import("vanilla_definitions").defaults;
const std = @import("std");
const test_levels = @import("test_levels.zig");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const entities = @import("entities");
const inventories = @import("inventories");
const worlds = @import("worlds");
const chunks = @import("chunks");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const game_data = @import("game_data");
const packets = @import("minecraft_packets");
const Items = @import("vanilla_items").items.Items;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Input = @import("players").input.Input;
const Placement = @import("vanilla_blocks").placement.Placement;
const minecraft_model = @import("minecraft_model");
const ItemActions = @import("vanilla_items").item_actions.ItemActions;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const BlockSynchronization = @import("terrain").block_sync.BlockSynchronization;
const Streaming = @import("terrain").streaming.Streaming;
const Lighting = @import("terrain").lighting.Lighting;
const Doors = @import("vanilla_blocks").doors.Doors;
const Cake = @import("vanilla_blocks").cake.Cake;
const Candles = @import("vanilla_blocks").candles.Candles;
const Signs = @import("vanilla_blocks").signs.Signs;
const SignEntities = @import("vanilla_blocks").signs.SignEntities;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const sign_text = @import("vanilla_blocks").sign_text;
const Campfires = @import("vanilla_campfires").campfires.Campfires;
const Hits = @import("vanilla_bodies").hits.Hits;
const Containers = @import("vanilla_containers").containers.Containers;
const fluids = @import("vanilla_blocks").fluids;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;
const selected_protocols = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};

const Fixture = struct {
    service: *sessions.Service,
    input: *Input,
    players: *Players,
    player_states: *PlayerStates,
    terrain: *chunks.Chunks,
    /// Reads blocks and traces rays for the test.
    reader: chunks.Chunks.Client,
    streaming: *Streaming,
    inventories: *inventories.Inventories,
    items: *Items,
    other_world: u32,
    world_blocks: *WorldBlocks,
    signs: *Signs,

    fn init(allocator: std.mem.Allocator, store: *storage.Store, registry: *metrics.Registry) !Fixture {
        const io = std.testing.io;
        const service = try sessions.Service.init(allocator, io, undefined, .{ .connections = 2, .pages = 2, .page_bytes = 64 * 1024, .protocols = &selected_protocols });
        const input = try Input.init(allocator, .{ .sessions = service });
        const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
        const workspaces = try records.Workspaces.init(allocator, io, .{});
        const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 2 }, .{ .storage = try store.openSpace("worlds") });
        const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 };
        const world = try dimensions.create(.{ .name = "test:first", .dimension = dimension });
        const other_world = try dimensions.create(.{ .name = "test:second", .dimension = dimension });
        // Players are entities: the space comes first.
        const bodies = try entities.Entities.init(allocator, io, .{}, .{ .metrics = registry, .storage = try store.openSpace("entities"), .record_workspaces = workspaces });
        const players = try Players.init(allocator, .{ .maximum = 2, .world = world, .render_distance = 2 }, .{
            .record_workspaces = workspaces,
            .sessions = service,
            .packets = encoding,
            .input = input,
            .storage = try store.openSpace("players"),
            .worlds = dimensions,
            .entities = bodies,
        });
        for (players.records, 0..) |*player, index| player.* = .{
            .handle = .{ .index = @intCast(index), .generation = 1 },
            .uuid = index + 1,
            .world = world,
            .stage = .ready,
        };
        const gameplay_definitions = try vanilla_content.prepare(allocator);
        const gameplay_definitions_kinds = try RecipeKinds.init(allocator, gameplay_definitions);
        const world_border = try WorldBorder.init(allocator, .{}, .{ .storage = try store.openSpace(WorldBorder.id), .worlds = dimensions, .dimensions = gameplay_definitions.dimensions, .players = players });
        const player_states = try PlayerStates.init(allocator, .{}, .{
            .record_workspaces = workspaces,
            .players = players,
            .input = input,
            .packets = encoding,
            .storage = try store.openSpace(PlayerStates.id),
            .worlds = dimensions,
            .vanilla_worlds = undefined,
            .world_border = world_border,
        });
        for (player_states.records, 0..) |*state, index| state.* = .{ .uuid = index + 1 };
        const ownership = try inventories.Inventories.init(allocator, io, .{ .format = @import("vanilla_items").item_data.format, .cache_slots = Containers.minimum_inventory_cache_slots, .cache_items = 8, .max_item_bytes = 1024 }, .{
            .metrics = registry,
            .storage = try store.openSpace("inventory"),
            .record_workspaces = workspaces,
        });
        const items = try Items.init(allocator, .{}, .{ .definitions = gameplay_definitions.items, .inventories = ownership, .registry_identity = undefined });
        const menus = try PlayerInventory.init(allocator, .{}, .{
            .crafting = gameplay_definitions_kinds.crafting,
            .players = players,
            .player_states = player_states,
            .inventories = ownership,
            .items = items,
            .equipment = undefined,
            .dropped = undefined,
        });
        const terrain = try chunks.Chunks.init(allocator, io, .{ .cache_sections = 256, .cache_groups = 8 }, .{
            .metrics = registry,
            .storage = try store.openSpace("chunks"),
            .record_workspaces = workspaces,
        });
        const actions = try BlockActions.init(allocator, .{});
        const hits = try Hits.init(allocator, .{});
        const loaded = try test_levels.worldBlocks(allocator, gameplay_definitions.blocks, terrain, dimensions);
        // Without recipes, drops or held items: food on campfires is in menu_test.
        const containers = try Containers.init(allocator, .{}, .{ .players = players, .domains = undefined, .player_states = player_states, .inventory = menus, .inventories = ownership, .world_blocks = loaded, .dropped = undefined, .levels = undefined, .sessions = service, .packets = encoding });
        _ = try Campfires.init(allocator, .{ .actions = actions, .hits = hits, .world_blocks = loaded, .blocks = gameplay_definitions.blocks, .levels = try test_levels.levelsOver(allocator, gameplay_definitions.blocks, terrain, dimensions, loaded), .damage_types = try test_levels.damageTypes(allocator, gameplay_definitions.client), .players = players, .player_states = player_states, .containers = containers, .campfire_recipes = undefined, .inventory = menus, .inventories = ownership, .held_items = undefined, .storage = try store.openSpace(Campfires.id), .record_workspaces = workspaces });
        _ = try SignEntities.init(allocator, .{ .blocks = gameplay_definitions.blocks });
        const streaming = try Streaming.init(allocator, io, .{ .chunk_sections = 24 }, .{
            .metrics = registry,
            .chunks = terrain,
            .players = players,
            .sessions = service,
            .packets = encoding,
            .worlds = dimensions,
            .blocks = &gameplay_definitions.blocks.published,
            .lighting = try Lighting.init(allocator, .{ .chunk_sections = 24 }, .{ .metrics = registry, .blocks = &gameplay_definitions.blocks.published, .chunks = terrain, .worlds = dimensions }),
        });
        const blocks = try @import("terrain").block_changes.BlockChanges.init(allocator, .{ .world_blocks = loaded, .streaming = streaming, .players = players, .sessions = service, .packets = encoding });
        _ = try Doors.init(allocator, .{ .actions = actions, .chunks = terrain, .world_blocks = loaded, .players = players, .player_states = player_states, .worlds = dimensions, .synchronization = blocks });
        // Without held items or loot: candles on cakes and what cakes drop are in menu_test.
        _ = try Cake.init(allocator, .{ .actions = actions, .hits = hits, .world_blocks = loaded, .players = players, .player_states = player_states, .items = items, .held_items = undefined, .loot = undefined });
        // Without loot: a candle that loses its support drops what it holds, which menu_test checks.
        _ = try Candles.init(allocator, .{ .actions = actions, .hits = hits, .world_blocks = loaded, .players = players, .player_states = player_states, .loot = undefined, .block_definitions = gameplay_definitions.blocks });
        // Without loot, held items or commands: what signs drop, and what dyes, ink and wax do to
        // them, are in menu_test.
        const signs = try Signs.init(allocator, .{
            .actions = actions,
            .world_blocks = loaded,
            .players = players,
            .player_states = player_states,
            .loot = undefined,
            .input = input,
            .blocks = blocks,
            .held_items = undefined,
            .items = items,
            .attributes = try EquipmentAttributes.init(allocator, .{}, .{ .players = players, .player_states = player_states, .items = items, .enchantments = gameplay_definitions.enchantments, .client = gameplay_definitions.client }),
            .commands = undefined,
        });
        _ = try Placement.init(allocator, .{
            .item_actions = try ItemActions.init(allocator, .{}, .{ .player_states = player_states, .items = items }),
            .definitions = gameplay_definitions.placement,
            .menus = menus,
            .players = players,
            .player_states = player_states,
            .world_border = world_border,
            .input = input,
            .inventories = ownership,
            .items = items,
            .worlds = dimensions,
            .chunks = terrain,
            .world_blocks = loaded,
            .blocks = blocks,
            .actions = actions,
        });
        return .{ .service = service, .input = input, .players = players, .player_states = player_states, .terrain = terrain, .reader = try terrain.client(.{ .name = "test", .sections = 8 }), .streaming = streaming, .inventories = ownership, .items = items, .other_world = other_world, .world_blocks = loaded, .signs = signs };
    }

    fn deinit(self: *Fixture) void {
        self.service.unsubscribeOutput(self.streaming.changed);
        self.terrain.unsubscribeReady(self.streaming.changed);
        self.service.deinit();
    }

    fn place(self: *Fixture, position: chunks.Position, item: inventories.Item) !u16 {
        const player = &self.players.records[0];
        player.position = .{ .x = @as(f64, @floatFromInt(position.x)) - 1.5, .y = @floatFromInt(position.y), .z = @as(f64, @floatFromInt(position.z)) + 0.5 };
        try self.players.rebuildIndexes();
        const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
        const held = try self.inventories.get(slot);
        try std.testing.expect(try self.inventories.set(slot, held.revision, .{ .item = item, .count = 64 }));
        try self.terrain.setBlock(player.world, position, 0);
        try self.terrain.setBlock(player.world, .{ .x = position.x, .y = position.y + 1, .z = position.z }, 0);
        try self.terrain.setBlock(player.world, .{ .x = position.x, .y = position.y - 1, .z = position.z }, game_data.registry.block_stone_default_state);
        var buffer: [128]u8 = undefined;
        const packet = try protocols.implementations[0].Protocol.play.toServer.write(&buffer).use_item_on();
        const hand = try packet.hand(0);
        const location = try hand.blockPos(.{ .x = position.x, .y = @intCast(position.y - 1), .z = position.z });
        const face = try location.direction(1);
        const x = try face.x(0.5);
        const y = try x.y(1);
        const z = try y.z(0.5);
        const inside = try z.inside(false);
        const border = try inside.worldBorderHit(false);
        const bytes = (try border.sequence(0)).finish();
        const incoming = [_][]const u8{bytes};
        const events = [_]sessions.Event{.{ .input = .{ .handle = player.handle.?, .protocol = protocols.implementations[0].protocol_number, .packets = .{ .packets = &incoming } } }};
        self.service.input_events = &events;
        defer self.service.input_events = &.{};
        try self.input.tick(std.testing.failing_allocator);
        return self.reader.getBlock(player.world, position);
    }

    /// The player uses a face of a block with a stack of an item in the main hand, what is around
    /// left as the test set it.
    fn placeAgainst(self: *Fixture, clicked: chunks.Position, face: i32, item: inventories.Item) !void {
        const player = &self.players.records[0];
        const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
        const held = try self.inventories.get(slot);
        try std.testing.expect(try self.inventories.set(slot, held.revision, .{ .item = item, .count = 64 }));
        var buffer: [128]u8 = undefined;
        const packet = try protocols.implementations[0].Protocol.play.toServer.write(&buffer).use_item_on();
        const location = try (try packet.hand(0)).blockPos(.{ .x = clicked.x, .y = @intCast(clicked.y), .z = clicked.z });
        const point = try (try (try (try location.direction(face)).x(0.5)).y(0.5)).z(0.5);
        const bytes = (try (try (try point.inside(false)).worldBorderHit(false)).sequence(0)).finish();
        const incoming = [_][]const u8{bytes};
        const events = [_]sessions.Event{.{ .input = .{ .handle = player.handle.?, .protocol = protocols.implementations[0].protocol_number, .packets = .{ .packets = &incoming } } }};
        self.service.input_events = &events;
        defer self.service.input_events = &.{};
        try self.input.tick(std.testing.failing_allocator);
    }

    /// The player sends a sign the four lines of one side.
    fn signUpdate(self: *Fixture, position: chunks.Position, front: bool, lines: [4][]const u8) !void {
        const player = &self.players.records[0];
        var buffer: [4096]u8 = undefined;
        const packet = try protocols.implementations[0].Protocol.play.toServer.write(&buffer).sign_update();
        const sided = try (try packet.pos(.{ .x = position.x, .y = @intCast(position.y), .z = position.z })).isFrontText(front);
        const bytes = (try (try (try (try sided.lines(lines[0])).lines2(lines[1])).lines3(lines[2])).lines4(lines[3])).finish();
        const incoming = [_][]const u8{bytes};
        const events = [_]sessions.Event{.{ .input = .{ .handle = player.handle.?, .protocol = protocols.implementations[0].protocol_number, .packets = .{ .packets = &incoming } } }};
        self.service.input_events = &events;
        defer self.service.input_events = &.{};
        try self.input.tick(std.testing.failing_allocator);
    }

    const Opened = struct { chunks.Position, bool };

    /// The editors the first player was told to open since the last look, each only after the
    /// block it opens on: where, and on which side.
    fn editorsOpened(self: *Fixture, output: []Opened) !usize {
        const Protocol = protocols.implementations[0].Protocol;
        var count: usize = 0;
        var updated: ?chunks.Position = null;
        while (self.service.take()) |packet| {
            const header = try Protocol.play.toClient.readHeader(packet.bytes);
            if (header.id == Protocol.play.toClient.packetId(.block_update)) {
                const position, _ = try Protocol.play.toClient.packet_block_update.read(header.body).pos();
                updated = .{ .x = position.x, .y = position.y, .z = position.z };
            } else if (header.id == Protocol.play.toClient.packetId(.open_sign_editor)) {
                const position, const rest = try Protocol.play.toClient.packet_open_sign_editor.read(header.body).pos();
                const front, const done = try rest.isFrontText();
                try done.finish();
                const at: chunks.Position = .{ .x = position.x, .y = position.y, .z = position.z };
                try std.testing.expectEqual(@as(?chunks.Position, at), updated);
                output[count] = .{ at, front };
                count += 1;
            }
        }
        return count;
    }

    /// The player uses the top of the block at a position with a hand, and the block there after.
    fn use(self: *Fixture, position: chunks.Position, hand: i32) !u16 {
        const player = &self.players.records[0];
        var buffer: [128]u8 = undefined;
        const packet = try protocols.implementations[0].Protocol.play.toServer.write(&buffer).use_item_on();
        const location = try (try packet.hand(hand)).blockPos(.{ .x = position.x, .y = @intCast(position.y), .z = position.z });
        const point = try (try (try (try location.direction(1)).x(0.5)).y(0.5)).z(0.5);
        const bytes = (try (try (try point.inside(false)).worldBorderHit(false)).sequence(0)).finish();
        const incoming = [_][]const u8{bytes};
        const events = [_]sessions.Event{.{ .input = .{ .handle = player.handle.?, .protocol = protocols.implementations[0].protocol_number, .packets = .{ .packets = &incoming } } }};
        self.service.input_events = &events;
        defer self.service.input_events = &.{};
        try self.input.tick(std.testing.failing_allocator);
        return (try self.world_blocks.read(1, player.world, .{position}))[0];
    }
};

test "block and door placement retain collision boundaries across chunk edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = failing.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/placement", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry);
    defer fixture.deinit();
    const stone = try fixture.items.define("minecraft:stone");
    const door = try fixture.items.define("minecraft:oak_door");
    failing.fail_index = failing.alloc_index;
    const epsilon = 0.0001;
    for ([_]i32{ 0, 15, 16, -1, -16 }) |coordinate| for ([_]inventories.Item{ stone, door }, 0..) |item, kind| {
        const position: chunks.Position = .{ .x = coordinate, .y = 65, .z = coordinate };
        const observer = &fixture.players.records[1];
        observer.handle = null;
        const state = try fixture.place(position, item);
        try std.testing.expect(state != 0);
        const shape = game_data.registry.collision_shapes[game_data.registry.block_state_collision_shape[state]];
        try std.testing.expectEqual(@as(usize, 1), shape.count);
        const box = game_data.registry.collision_boxes[shape.offset];
        const low_x: f64 = @as(f64, @floatFromInt(box.min_x)) / 64;
        const high_x: f64 = @as(f64, @floatFromInt(box.max_x)) / 64;
        const low_z: f64 = @as(f64, @floatFromInt(box.min_z)) / 64;
        const high_z: f64 = @as(f64, @floatFromInt(box.max_z)) / 64;
        const center_x = (low_x + high_x) / 2;
        const center_z = (low_z + high_z) / 2;
        const height: f64 = if (kind == 0) 1 else 2;
        const Case = struct { offset: [3]f64, blocked: bool, spectator: bool = false, elsewhere: bool = false, connected: bool = true };
        const cases = [_]Case{
            .{ .offset = .{ center_x, 0, center_z }, .blocked = true },
            .{ .offset = .{ low_x - 0.3 + epsilon, 0, center_z }, .blocked = true },
            .{ .offset = .{ low_x - 0.3 - epsilon, 0, center_z }, .blocked = false },
            .{ .offset = .{ high_x + 0.3 - epsilon, 0, center_z }, .blocked = true },
            .{ .offset = .{ high_x + 0.3 + epsilon, 0, center_z }, .blocked = false },
            .{ .offset = .{ center_x, 0, low_z - 0.3 + epsilon }, .blocked = true },
            .{ .offset = .{ center_x, 0, low_z - 0.3 - epsilon }, .blocked = false },
            .{ .offset = .{ center_x, 0, high_z + 0.3 - epsilon }, .blocked = true },
            .{ .offset = .{ center_x, 0, high_z + 0.3 + epsilon }, .blocked = false },
            .{ .offset = .{ center_x, height + epsilon, center_z }, .blocked = false },
            .{ .offset = .{ center_x, -1.8 + epsilon, center_z }, .blocked = true },
            .{ .offset = .{ center_x, -1.8 - epsilon, center_z }, .blocked = false },
            .{ .offset = .{ center_x, 0, center_z }, .blocked = false, .spectator = true },
            .{ .offset = .{ center_x, 0, center_z }, .blocked = false, .elsewhere = true },
            .{ .offset = .{ center_x, 0, center_z }, .blocked = false, .connected = false },
        };
        for (cases) |case| {
            observer.* = .{
                .handle = if (case.connected) .{ .index = 1, .generation = 1 } else null,
                .uuid = 2,
                .world = if (case.elsewhere) fixture.other_world else fixture.players.records[0].world,
                .position = .{ .x = @as(f64, @floatFromInt(coordinate)) + case.offset[0], .y = 65 + case.offset[1], .z = @as(f64, @floatFromInt(coordinate)) + case.offset[2] },
            };
            fixture.player_states.records[1] = .{ .uuid = 2, .gamemode = if (case.spectator) .spectator else .survival };
            const placed = try fixture.place(position, item);
            try std.testing.expectEqual(!case.blocked, placed != 0);
            const upper = try fixture.reader.getBlock(fixture.players.records[0].world, .{ .x = coordinate, .y = 66, .z = coordinate });
            try std.testing.expectEqual(!case.blocked and kind == 1, upper != 0);
        }
    };
}

test "cake is bitten from the main hand by who can eat, and goes with its last bite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/cake", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry);
    defer fixture.deinit();
    const player = &fixture.players.records[0];
    const world = player.world;
    try test_levels.bringIn(fixture.world_blocks, world, 0);
    for (fixture.players.records) |*record| record.protocol = protocols.implementations[0].protocol_number;
    const cake: u16 = @intCast(game_data.registry.blockStateId("minecraft:cake[bites=0]").?);
    const stone = game_data.registry.block_stone_default_state;
    const at: chunks.Position = .{ .x = 3, .y = 65, .z = 3 };
    const below: chunks.Position = .{ .x = 3, .y = 64, .z = 3 };
    try fixture.world_blocks.set(world, &.{ .{ .position = below, .state = stone }, .{ .position = at, .state = cake } }, .{});
    player.position = .{ .x = 1.5, .y = 65, .z = 3.5 };
    try fixture.players.rebuildIndexes();
    const state = fixture.player_states.of(player);
    state.gamemode = .survival;

    // FoodData.eat(2, 0.1): two food, and saturation of 2 * 0.1 * 2.
    state.food.level = 10;
    state.food.saturation = 0;
    try std.testing.expectEqual(cake + 1, try fixture.use(at, 0));
    try std.testing.expectEqual(@as(i32, 12), state.food.level);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), state.food.saturation, 0.0001);
    // The off hand never gets the empty hand's turn.
    try std.testing.expectEqual(cake + 1, try fixture.use(at, 1));
    // Full and in survival, nothing is eaten. In creative it is.
    state.food.level = 20;
    try std.testing.expectEqual(cake + 1, try fixture.use(at, 0));
    state.gamemode = .creative;
    try std.testing.expectEqual(cake + 2, try fixture.use(at, 0));
    for (3..7) |bites| try std.testing.expectEqual(cake + @as(u16, @intCast(bites)), try fixture.use(at, 0));
    // The seventh bite leaves the plate empty.
    try std.testing.expectEqual(@as(u16, 0), try fixture.use(at, 0));
}

test "campfires face the placer, signal over hay, and are placed out in water" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/campfires", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry);
    defer fixture.deinit();
    const player = &fixture.players.records[0];
    fixture.players.records[1].handle = null;
    const campfire = try fixture.items.define("minecraft:campfire");
    const soul_campfire = try fixture.items.define("minecraft:soul_campfire");
    const at: chunks.Position = .{ .x = 1, .y = 65, .z = 1 };
    const name = struct {
        fn of(state: u16) []const u8 {
            return game_data.registry.blockStateName(state).?;
        }
    }.of;

    // Direction.fromYRot: south at no turn, then west, north and east a quarter turn apart.
    for ([_]f32{ 0, 90, 180, -90 }, [_][]const u8{ "south", "west", "north", "east" }) |yaw, facing| {
        player.rotation.yaw = yaw;
        var expected: [96]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "minecraft:campfire[facing={s},lit=true,signal_fire=false,waterlogged=false]", .{facing}), name(try fixture.place(at, campfire)));
    }
    player.rotation.yaw = 0;
    try std.testing.expectEqualStrings("minecraft:soul_campfire[facing=south,lit=true,signal_fire=false,waterlogged=false]", name(try fixture.place(at, soul_campfire)));

    // The signal fire follows a hay bale coming and going below.
    const world = player.world;
    const below: chunks.Position = .{ .x = at.x, .y = at.y - 1, .z = at.z };
    const hay: u16 = @intCast(game_data.registry.blockStateId("minecraft:hay_block[axis=y]").?);
    try fixture.world_blocks.set(world, &.{.{ .position = below, .state = hay }}, .{});
    try std.testing.expectEqualStrings("minecraft:soul_campfire[facing=south,lit=true,signal_fire=true,waterlogged=false]", name((try fixture.world_blocks.read(1, world, .{at}))[0]));
    try fixture.world_blocks.set(world, &.{.{ .position = below, .state = game_data.registry.block_stone_default_state }}, .{});
    try std.testing.expectEqualStrings("minecraft:soul_campfire[facing=south,lit=true,signal_fire=false,waterlogged=false]", name((try fixture.world_blocks.read(1, world, .{at}))[0]));

    // Still water lets itself in and puts the fire out, whether placed into or filling it.
    const lit: u16 = @intCast(game_data.registry.blockStateId("minecraft:campfire[facing=east,lit=true,signal_fire=true,waterlogged=false]").?);
    const water: u16 = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?);
    try std.testing.expectEqualStrings("minecraft:campfire[facing=east,lit=false,signal_fire=true,waterlogged=true]", name(fluids.placedIn(lit, water)));
    const candle: u16 = @intCast(game_data.registry.blockStateId("minecraft:candle[candles=2,lit=true,waterlogged=false]").?);
    try std.testing.expectEqualStrings("minecraft:candle[candles=2,lit=false,waterlogged=true]", name(fluids.placedIn(candle, water)));
}

test "candles stack to four unless sneaking, stand where a center holds them, and an empty hand puts them out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/candles", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry);
    defer fixture.deinit();
    const player = &fixture.players.records[0];
    fixture.players.records[1].handle = null;
    const world = player.world;
    // Putting a candle out is heard.
    for (fixture.players.records) |*record| record.protocol = protocols.implementations[0].protocol_number;
    const candle = try fixture.items.define("minecraft:candle");
    const at: chunks.Position = .{ .x = 1, .y = 65, .z = 1 };
    const above: chunks.Position = .{ .x = at.x, .y = at.y + 1, .z = at.z };
    const name = struct {
        fn of(state: u16) []const u8 {
            return game_data.registry.blockStateName(state).?;
        }
    }.of;
    const state = struct {
        fn of(text: []const u8) u16 {
            return @intCast(game_data.registry.blockStateId(text).?);
        }
    }.of;

    // The same candle used on a candle goes into it, up to four. A fifth goes above, where a
    // candle's top holds nothing.
    try std.testing.expectEqualStrings("minecraft:candle[candles=1,lit=false,waterlogged=false]", name(try fixture.place(at, candle)));
    for (2..5) |count| {
        var expected: [96]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "minecraft:candle[candles={d},lit=false,waterlogged=false]", .{count}), name(try fixture.use(at, 0)));
    }
    try std.testing.expectEqualStrings("minecraft:candle[candles=4,lit=false,waterlogged=false]", name(try fixture.use(at, 0)));
    try std.testing.expectEqual(@as(u16, 0), (try fixture.world_blocks.read(1, world, .{above}))[0]);
    // Lit candles stay lit with one more. Sneaking places against them instead.
    try fixture.world_blocks.set(world, &.{.{ .position = at, .state = state("minecraft:candle[candles=1,lit=true,waterlogged=false]") }}, .{});
    try std.testing.expectEqualStrings("minecraft:candle[candles=2,lit=true,waterlogged=false]", name(try fixture.use(at, 0)));
    player.flags.sneaking = true;
    try std.testing.expectEqualStrings("minecraft:candle[candles=2,lit=true,waterlogged=false]", name(try fixture.use(at, 0)));
    try std.testing.expectEqual(@as(u16, 0), (try fixture.world_blocks.read(1, world, .{above}))[0]);
    player.flags.sneaking = false;

    // An empty hand puts them out, in a mode that may build.
    const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
    try std.testing.expect(try fixture.inventories.set(slot, (try fixture.inventories.get(slot)).revision, null));
    const state_of = fixture.player_states.of(player);
    state_of.gamemode = .adventure;
    try std.testing.expectEqualStrings("minecraft:candle[candles=2,lit=true,waterlogged=false]", name(try fixture.use(at, 0)));
    state_of.gamemode = .survival;
    try std.testing.expectEqualStrings("minecraft:candle[candles=2,lit=false,waterlogged=false]", name(try fixture.use(at, 0)));

    // CandleBlock.canSurvive: a bottom slab's top is too low, a fence post holds the center.
    const elsewhere: chunks.Position = .{ .x = 3, .y = 65, .z = 1 };
    const support: chunks.Position = .{ .x = elsewhere.x, .y = elsewhere.y - 1, .z = elsewhere.z };
    try std.testing.expect(try fixture.inventories.set(slot, (try fixture.inventories.get(slot)).revision, .{ .item = candle, .count = 64 }));
    try fixture.terrain.setBlock(world, support, state("minecraft:oak_slab[type=bottom,waterlogged=false]"));
    _ = try fixture.use(support, 0);
    try std.testing.expectEqual(@as(u16, 0), (try fixture.world_blocks.read(1, world, .{elsewhere}))[0]);
    try fixture.terrain.setBlock(world, support, state("minecraft:oak_fence[east=false,north=false,south=false,waterlogged=false,west=false]"));
    _ = try fixture.use(support, 0);
    try std.testing.expectEqualStrings("minecraft:candle[candles=1,lit=false,waterlogged=false]", name((try fixture.world_blocks.read(1, world, .{elsewhere}))[0]));
}

test "signs stand, hang or go on a wall by where the player looks, and not where nothing holds them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/signs", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry);
    defer fixture.deinit();
    const player = &fixture.players.records[0];
    fixture.players.records[1].handle = null;
    const world = player.world;
    const sign = try fixture.items.define("minecraft:oak_sign");
    const hanging = try fixture.items.define("minecraft:oak_hanging_sign");
    const id = struct {
        fn of(name: []const u8) u16 {
            return @intCast(game_data.registry.blockStateId(name).?);
        }
    }.of;
    const at: chunks.Position = .{ .x = 1, .y = 65, .z = 1 };
    const below: chunks.Position = .{ .x = 1, .y = 64, .z = 1 };
    const above: chunks.Position = .{ .x = 1, .y = 66, .z = 1 };
    const north: chunks.Position = .{ .x = 1, .y = 65, .z = 0 };
    const west: chunks.Position = .{ .x = 0, .y = 65, .z = 1 };
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    player.position = .{ .x = -0.5, .y = 65, .z = 1.5 };
    player.rotation = .{ .yaw = 0, .pitch = 0 };
    try fixture.players.rebuildIndexes();
    const Case = struct { blocks: []const struct { chunks.Position, u16 }, clicked: chunks.Position, face: i32, item: inventories.Item, yaw: f32, expected: []const u8 };
    const cases = [_]Case{
        // Clicking the top of a solid block: it stands, turned to face the player.
        .{ .blocks = &.{.{ below, stone }}, .clicked = below, .face = 1, .item = sign, .yaw = 0, .expected = "minecraft:oak_sign[rotation=8,waterlogged=false]" },
        // Clicking the side of a solid block while looking at it: on the wall, facing away from it.
        .{ .blocks = &.{.{ north, stone }}, .clicked = north, .face = 3, .item = sign, .yaw = 180, .expected = "minecraft:oak_wall_sign[facing=south,waterlogged=false]" },
        // A carpet is no solid block, and there is no wall: nothing is placed.
        .{ .blocks = &.{.{ below, id("minecraft:white_carpet") }}, .clicked = below, .face = 1, .item = sign, .yaw = 0, .expected = "minecraft:air" },
        // Under a full bottom it hangs by its chains straight across the player's view.
        .{ .blocks = &.{.{ above, stone }}, .clicked = above, .face = 0, .item = hanging, .yaw = 0, .expected = "minecraft:oak_hanging_sign[attached=false,rotation=8,waterlogged=false]" },
        // Under a fence post, which is no full bottom, it hangs attached, turned to the player.
        .{ .blocks = &.{.{ above, id("minecraft:oak_fence[east=false,north=false,south=false,waterlogged=false,west=false]") }}, .clicked = above, .face = 0, .item = hanging, .yaw = 0, .expected = "minecraft:oak_hanging_sign[attached=true,rotation=8,waterlogged=false]" },
        // Beside a full side, not along the clicked face: from the wall.
        .{ .blocks = &.{.{ west, stone }}, .clicked = west, .face = 5, .item = hanging, .yaw = 0, .expected = "minecraft:oak_wall_hanging_sign[facing=north,waterlogged=false]" },
    };
    for (cases) |case| {
        // What a sign stood on goes after the sign, so that none falls.
        try fixture.world_blocks.set(world, &.{.{ .position = at, .state = 0 }}, .{});
        for ([_]chunks.Position{ below, above, north, west }) |position| try fixture.world_blocks.set(world, &.{.{ .position = position, .state = 0 }}, .{});
        for (case.blocks) |block| try fixture.world_blocks.set(world, &.{.{ .position = block[0], .state = block[1] }}, .{});
        player.rotation.yaw = case.yaw;
        try fixture.placeAgainst(case.clicked, case.face, case.item);
        try std.testing.expectEqualStrings(case.expected, game_data.registry.blockStateName((try fixture.world_blocks.read(1, world, .{at}))[0]).?);
    }
}

test "a sign placed opens its front to the one who placed it, takes their text in the style each line had, and waits on them while near" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/sign-editing", .{temporary.sub_path});
    var store = try storage.Store.init(allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(allocator, std.testing.io, .{});
    defer registry.deinit();
    var fixture = try Fixture.init(allocator, &store, &registry);
    defer fixture.deinit();
    const player = &fixture.players.records[0];
    fixture.players.records[1].handle = null;
    player.protocol = protocols.implementations[0].protocol_number;
    fixture.service.credit[0].store(@as(u64, 1) << 32 | sessions.Service.active, .release);
    const world = player.world;
    const at: chunks.Position = .{ .x = 1, .y = 65, .z = 1 };
    const below: chunks.Position = .{ .x = 1, .y = 64, .z = 1 };
    try fixture.world_blocks.set(world, &.{.{ .position = below, .state = @intCast(game_data.registry.block_stone_default_state) }}, .{});
    // South of the sign, looking north: it stands facing the player.
    player.position = .{ .x = 1.5, .y = 65, .z = 3.5 };
    player.rotation = .{ .yaw = 180, .pitch = 0 };
    try fixture.players.rebuildIndexes();
    var opened: [4]Fixture.Opened = undefined;
    _ = try fixture.editorsOpened(&opened);
    try fixture.placeAgainst(below, 1, try fixture.items.define("minecraft:oak_sign"));
    try std.testing.expectEqualStrings("minecraft:oak_sign[rotation=0,waterlogged=false]", game_data.registry.blockStateName((try fixture.world_blocks.read(1, world, .{at}))[0]).?);
    try std.testing.expectEqual(@as(usize, 1), try fixture.editorsOpened(&opened));
    try std.testing.expectEqual(Fixture.Opened{ at, true }, opened[0]);

    const frames = try allocator.alloc(sign_text.Frame, sign_text.frames_max);
    const stored = try allocator.alloc(u8, sign_text.data_max);
    const read = struct {
        fn sign(blocks: *WorldBlocks, in: u32, place: chunks.Position, bytes: []u8, scratch: []sign_text.Frame) !sign_text.Sign {
            var values: [1]?[]const u8 = undefined;
            var complete: [1]bool = undefined;
            var packed_read: chunks.Chunks.DataRead = .{ .bytes = bytes, .values = &values, .complete = &complete };
            try blocks.data(in, &.{place}, &packed_read);
            return sign_text.Sign.decode(values[0].?, scratch);
        }
    }.sign;
    // Formatting codes go, and what is no code stays.
    try fixture.signUpdate(at, true, .{ "\u{a7}chello", "wor\u{a7}xld", "", "" });
    var sign = try read(fixture.world_blocks, world, at, stored, frames);
    try std.testing.expectEqualSlices(u8, "\x00\x05hello", sign.front.lines[0].payload);
    try std.testing.expectEqualSlices(u8, "\x00\x08wor\u{a7}xld", sign.front.lines[1].payload);
    try std.testing.expect(!sign.back.hasMessage());
    // The editor closed with the text, and the sign takes no more of it.
    try fixture.signUpdate(at, true, .{ "again", "", "", "" });
    sign = try read(fixture.world_blocks, world, at, stored, frames);
    try std.testing.expectEqualSlices(u8, "\x00\x05hello", sign.front.lines[0].payload);

    // From behind, a use opens the back.
    player.position = .{ .x = 1.5, .y = 65, .z = -0.5 };
    try fixture.players.rebuildIndexes();
    _ = try fixture.use(at, 0);
    try std.testing.expectEqual(@as(usize, 1), try fixture.editorsOpened(&opened));
    try std.testing.expectEqual(Fixture.Opened{ at, false }, opened[0]);
    // Too far to reach it with four blocks more, the sign stops waiting.
    player.position = .{ .x = 1.5, .y = 65, .z = -9.5 };
    try fixture.signs.tick();
    try fixture.signUpdate(at, false, .{ "late", "", "", "" });
    try std.testing.expect(!(try read(fixture.world_blocks, world, at, stored, frames)).back.hasMessage());
    // Near enough, eight blocks from its box, it waits.
    player.position = .{ .x = 1.5, .y = 65, .z = -0.5 };
    _ = try fixture.use(at, 0);
    player.position = .{ .x = 1.5, .y = 65, .z = -7 };
    try fixture.signs.tick();
    try fixture.signUpdate(at, false, .{ "", "back", "", "" });
    sign = try read(fixture.world_blocks, world, at, stored, frames);
    try std.testing.expectEqualSlices(u8, "\x00\x04back", sign.back.lines[1].payload);
    try std.testing.expectEqualSlices(u8, "\x00\x05hello", sign.front.lines[0].payload);
}
