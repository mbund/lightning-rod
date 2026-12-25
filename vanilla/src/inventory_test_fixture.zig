const definition_provider = @import("vanilla_definitions").definition_provider;
const vanilla_content = @import("vanilla_definitions").defaults;
const crafting = @import("vanilla_crafting").crafting;
const menu_click = @import("vanilla_inventory").menu_click;
const std = @import("std");
const test_levels = @import("test_levels.zig");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const worlds = @import("worlds");
const entities = @import("entities");
const inventories = @import("inventories");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const InventoryMenus = @import("vanilla_containers").inventory_menus.InventoryMenus;
const CreativeInventory = @import("vanilla_inventory").creative_inventory.CreativeInventory;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const Input = @import("players").input.Input;
const Items = @import("vanilla_items").items.Items;
const EquipmentSlots = @import("vanilla_items").item_properties.EquipmentSlots;
const PlayerTicks = @import("players").player_ticks.PlayerTicks;
const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;
const FurnaceMenu = @import("vanilla_furnaces").furnace_blocks.Menu;

pub const InventoryFixture = struct {
    definitions: definition_provider.Dependencies,
    kinds: RecipeKinds,
    service: *sessions.Service,
    input: *Input,
    players: *Players,
    player_states: *PlayerStates,
    world_border: *WorldBorder,
    ownership: *inventories.Inventories,
    items: *Items,
    menu: *PlayerInventory,
    menus: *InventoryMenus,
    creative: *CreativeInventory,
    bodies: *entities.Entities,
    dropped: *ItemEntities,
    workspaces: *records.Workspaces,
    furnace_menu: *const FurnaceMenu,

    /// The menus the tests click in.
    pub const MenuKind = enum { player, chest, furnace, crafting };

    pub fn rules(self: InventoryFixture, kind: MenuKind) menu_click.Rules {
        return switch (kind) {
            .player => menu_click.player_rules,
            .chest => menu_click.container_rules,
            .furnace => self.furnace_menu.rules(),
            .crafting => menu_click.crafting_rules,
        };
    }

    pub fn location(self: InventoryFixture, kind: MenuKind) crafting.Location {
        const player = self.players.records[0];
        return if (kind == .player)
            .{ .player = .{ .world = player.world, .position = player.position } }
        else
            .{ .block = .{ .world = player.world, .position = .{ .x = -33, .y = 64, .z = 18 } } };
    }

    pub fn init(allocator: std.mem.Allocator, store: *storage.Store, registry: *metrics.Registry, selected: []const sessions.Protocol) !InventoryFixture {
        const io = store.io;
        const workspaces = try records.Workspaces.init(allocator, io, .{});
        const service = try sessions.Service.init(allocator, io, undefined, .{ .connections = 2, .page_bytes = 65536, .protocols = selected });
        const encoding = try packets.Packets.init(allocator, .{ .sessions = service });
        errdefer service.deinit();
        const input = try Input.init(allocator, .{ .sessions = service });
        const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds"), .record_workspaces = workspaces });
        const world = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
        // The tick after the last committed is under way, as in a simulation: entities load
        // with the ticks since their anchor and are anchored at it when written.
        const inputs = try test_levels.inputs(allocator);
        inputs.begin(store.lastTick() + 1, 0);
        // Players are entities: the space comes first.
        const bodies = try entities.Entities.init(allocator, io, .{}, .{ .metrics = registry, .storage = try store.openSpace("entities"), .record_workspaces = workspaces, .inputs = inputs });
        const players = try Players.init(allocator, .{ .maximum = 2, .world = world }, .{
            .record_workspaces = workspaces,
            .sessions = service,
            .packets = encoding,
            .input = input,
            .storage = try store.openSpace("players"),
            .worlds = dimensions,
            .entities = bodies,
            .digests = try test_levels.digests(allocator),
        });
        players.records[0] = .{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .world = world, .stage = .ready, .loaded = true };
        try players.rebuildIndexes();
        const gameplay_definitions = try vanilla_content.prepare(allocator);
        const gameplay_definitions_kinds = try RecipeKinds.init(allocator, gameplay_definitions);
        const world_border = try WorldBorder.init(allocator, .{}, .{ .storage = try store.openSpace(WorldBorder.id), .record_workspaces = workspaces, .worlds = dimensions, .dimensions = gameplay_definitions.dimensions, .players = players, .digests = try test_levels.digests(allocator) });
        const player_states = try PlayerStates.init(allocator, .{}, .{
            .record_workspaces = workspaces,
            .players = players,
            .input = input,
            .packets = encoding,
            .storage = try store.openSpace(PlayerStates.id),
            .worlds = dimensions,
            .vanilla_worlds = undefined,
            .world_border = world_border,
            .digests = try test_levels.digests(allocator),
        });
        player_states.records[0] = .{ .uuid = 1, .gamemode = .creative };
        const ownership = try inventories.Inventories.init(allocator, io, .{ .format = @import("vanilla_items").item_data.format, .max_item_bytes = 1024 }, .{
            .storage = try store.openSpace("inventory"),
            .record_workspaces = workspaces,
            .digests = try test_levels.digests(allocator),
        });
        const items = try Items.init(allocator, .{}, .{ .definitions = gameplay_definitions.items, .inventories = ownership, .registry_identity = undefined });
        const dropped = try ItemEntities.init(allocator, io, .{}, .{
            .metrics = registry,
            .storage = try store.openSpace("drops"),
            .record_workspaces = workspaces,
            .entities = bodies,
            .inventories = ownership,
            .items = items,
            .worlds = dimensions,
            .digests = try test_levels.digests(allocator),
        });
        const menu = try PlayerInventory.init(allocator, .{}, .{
            .crafting = gameplay_definitions_kinds.crafting,
            .players = players,
            .player_states = player_states,
            .inventories = ownership,
            .items = items,
            .equipment = try EquipmentSlots.init(allocator, .{ .items = items, .enchantments = gameplay_definitions.enchantments }),
            .dropped = dropped,
        });
        // Turns are taken by hand here: the handlers are only kept.
        const turns = try allocator.create(PlayerTicks);
        turns.* = .{ .deps = .{ .players = players }, .joined = &.{}, .taken = &.{} };
        const creative = try CreativeInventory.init(allocator, .{
            .inventory = menu,
            .input = input,
            .players = players,
            .player_states = player_states,
            .sessions = service,
            .packets = encoding,
            .inventories = ownership,
            .items = items,
            .player_ticks = turns,
        });
        const menus = try InventoryMenus.init(allocator, .{ .containers = undefined, .inventory = menu, .input = input, .players = players, .player_states = player_states, .inventories = ownership, .items = items, .packets = encoding, .sessions = service, .player_ticks = turns });
        // What the player holds comes back with it, and what is near with its columns.
        try workspaces.players.now(1);
        try ownership.arrived(1);
        workspaces.players.release();
        for (0..5) |x| for (0..5) |z| {
            const column: entities.Column = .{ .world = world, .x = @as(i32, @intCast(x)) - 2, .z = @as(i32, @intCast(z)) - 2 };
            try workspaces.columns.now(records.Arrivals.column(column.world, column.x, column.z));
            try ownership.columnsCame(&.{column});
            try bodies.columnsChanged(&.{column}, &.{});
            workspaces.columns.release();
        };
        const furnace_menu = try allocator.create(FurnaceMenu);
        furnace_menu.* = .{ .furnaces = gameplay_definitions_kinds.furnaces };
        return .{ .workspaces = workspaces, .definitions = gameplay_definitions, .kinds = gameplay_definitions_kinds, .furnace_menu = furnace_menu, .service = service, .input = input, .players = players, .player_states = player_states, .world_border = world_border, .ownership = ownership, .items = items, .menu = menu, .menus = menus, .creative = creative, .bodies = bodies, .dropped = dropped };
    }
};
