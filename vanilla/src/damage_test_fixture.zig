//! A player with inventories, and PlayerDamage over them, for tests of what hurts players.
const std = @import("std");
const LevelRandom = @import("vanilla_world").level_random.LevelRandom;
const storage = @import("storage");
const metrics = @import("metrics");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const game_data = @import("game_data");
const inventories = @import("inventories");
const InventoryFixture = @import("inventory_test_fixture.zig").InventoryFixture;
const Enchantments = @import("vanilla_items").enchantments.Enchantments;
const item_data = @import("vanilla_items").item_data;
const Durability = @import("vanilla_items").item_properties.Durability;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const PlayerDamage = @import("vanilla_survival").player_damage.PlayerDamage;
const DamageTypes = @import("vanilla_bodies").damage_types.DamageTypes;
const ItemUsing = @import("vanilla_items").item_using.ItemUsing;
const Difficulty = @import("vanilla_difficulty").Difficulty;
const ItemCooldowns = @import("vanilla_items").item_cooldowns.ItemCooldowns;
const PlayerTicks = @import("players").player_ticks.PlayerTicks;
const ItemActions = @import("vanilla_items").item_actions.ItemActions;
const StatusEffects = @import("vanilla_survival").status_effects.StatusEffects;
const FallDamage = @import("vanilla_survival").fall_damage.FallDamage;
const Levels = @import("vanilla_bodies").levels.Levels;
const Replication = @import("replication").replication.Replication;
const Visibility = @import("replication").visibility.Visibility;
const Tracking = @import("replication").tracking.Tracking;
const chunks = @import("chunks");
const vanilla_content = @import("vanilla_definitions").defaults;
const test_levels = @import("test_levels.zig");

/// PlayerDamage over the fixture, sending nothing: tests read what a hit leaves.
pub fn playerDamage(context: *Test, allocator: std.mem.Allocator) !*PlayerDamage {
    const fixture = context.fixture;
    const attributes = try EquipmentAttributes.init(allocator, .{}, .{ .players = fixture.players, .player_states = fixture.player_states, .items = fixture.items, .enchantments = fixture.definitions.enchantments, .client = fixture.definitions.client });
    // Turns are taken by hand here: the handlers are only kept.
    const turns = try allocator.create(PlayerTicks);
    turns.* = .{ .deps = .{ .players = fixture.players }, .joined = &.{}, .taken = &.{} };
    const cooldowns = try ItemCooldowns.init(allocator, .{}, .{ .players = fixture.players, .player_ticks = turns });
    // Levels over the fixture's world with no column loaded, so the air goes all the way down.
    const terrain = try chunks.Chunks.init(allocator, std.testing.io, .{ .edit_sections = 1, .simulation_sections = 1, .cache_sections = 64, .cache_groups = 2 }, .{
        .metrics = context.metrics,
        .storage = try context.store.openSpace(chunks.Chunks.id),
        .record_workspaces = fixture.players.deps.record_workspaces,
    });
    const dimensions = fixture.players.deps.worlds;
    const levels = try Levels.init(allocator, .{}, .{ .chunks = terrain, .world_blocks = try test_levels.worldBlocks(allocator, try @import("vanilla_definitions").defaults.blocks(allocator), terrain, dimensions), .worlds = dimensions, .block_definitions = try vanilla_content.blocks(allocator), .level_random = try LevelRandom.init(allocator, .{}) });
    return PlayerDamage.init(allocator, .{}, .{
        .players = fixture.players,
        .player_states = fixture.player_states,
        .world_border = fixture.world_border,
        .inventories = fixture.ownership,
        .menus = fixture.menu,
        .items = fixture.items,
        .enchantments = fixture.definitions.enchantments,
        .attributes = attributes,
        .durability = try Durability.init(allocator, .{ .items = fixture.items, .inventories = fixture.ownership, .enchantments = fixture.definitions.enchantments }),
        .client = fixture.definitions.client,
        .damage_types = try DamageTypes.init(allocator, .{ .client = fixture.definitions.client }),
        .replication = try Replication.init(allocator, .{}, .{ .players = fixture.players, .visibility = try Visibility.init(allocator, .{}, .{ .players = fixture.players }), .tracking = try Tracking.forTests(allocator, fixture.players) }),
        .using = try ItemUsing.init(allocator, .{ .players = fixture.players, .player_states = fixture.player_states, .inventories = fixture.ownership, .items = fixture.items, .actions = try ItemActions.init(allocator, .{}, .{ .player_states = fixture.player_states, .items = fixture.items }), .cooldowns = cooldowns, .player_ticks = turns }),
        .cooldowns = cooldowns,
        .difficulty = try Difficulty.allocate(allocator, .{}, .{ .players = fixture.players, .storage = undefined }),
        .player_ticks = turns,
        .levels = levels,
        .hits = try @import("vanilla_bodies").hits.Hits.init(allocator, .{}),
    });
}

pub const Test = struct {
    directory: std.testing.TmpDir,
    store: *storage.Store,
    metrics: *metrics.Registry,
    fixture: InventoryFixture,

    pub fn init(allocator: std.mem.Allocator) !Test {
        var directory = std.testing.tmpDir(.{});
        errdefer directory.cleanup();
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/enchantments", .{directory.sub_path});
        const store = try std.testing.allocator.create(storage.Store);
        errdefer std.testing.allocator.destroy(store);
        store.* = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        errdefer store.deinit();
        const registry = try std.testing.allocator.create(metrics.Registry);
        errdefer std.testing.allocator.destroy(registry);
        registry.* = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
        errdefer registry.deinit();
        const selected = try allocator.dupe(sessions.Protocol, &.{.{ .number = protocols.implementations[0].protocol_number }});
        const fixture = try InventoryFixture.init(allocator, store, registry, selected);
        return .{ .directory = directory, .store = store, .metrics = registry, .fixture = fixture };
    }

    pub fn deinit(self: *Test) void {
        self.fixture.service.deinit();
        self.metrics.deinit();
        std.testing.allocator.destroy(self.metrics);
        self.store.deinit();
        std.testing.allocator.destroy(self.store);
        self.directory.cleanup();
    }

    pub fn equip(self: *Test, index: u16, stack: ?inventories.Stack) !void {
        const slot: inventories.Slot = .{ .owner = 1, .index = index };
        const previous = try self.fixture.ownership.get(slot);
        try std.testing.expect(try self.fixture.ownership.set(slot, previous.revision, stack));
    }

    pub fn item(self: *Test, name: []const u8, entries: []const Enchantments.Entry) !inventories.Stack {
        var copied: [8]Enchantments.Entry = undefined;
        @memcpy(copied[0..entries.len], entries);
        var buffer: [1024]u8 = undefined;
        const encoded = try Enchantments.encode(copied[0..entries.len], &buffer);
        return .{ .item = try item_data.define(self.fixture.ownership, @intCast(game_data.registry.itemId(name).?), &.{.{ .key = item_data.key(.enchantments), .value = encoded }}), .count = 1 };
    }
};

/// What eating and effects need beside PlayerDamage: status effects, falls, levels over the
/// fixture's world with no column loaded, so the air goes all the way down, and replication.
pub const Survival = struct {
    status_effects: *StatusEffects,
    falls: *FallDamage,
    levels: *Levels,
    replication: *Replication,
};

pub fn survival(context: *Test, allocator: std.mem.Allocator, damage: *PlayerDamage) !Survival {
    const fixture = context.fixture;
    const players = fixture.players;
    const workspaces = players.deps.record_workspaces;
    const levels = damage.deps.levels;
    const replication = damage.deps.replication;
    const falls = try FallDamage.init(allocator, .{ .players = players, .player_states = fixture.player_states, .attributes = damage.deps.attributes, .damage = damage });
    const status_effects = try StatusEffects.init(allocator, .{}, .{
        .players = players,
        .player_states = fixture.player_states,
        .player_ticks = damage.deps.player_ticks,
        .entities = fixture.bodies,
        .attributes = damage.deps.attributes,
        .damage = damage,
        .falls = falls,
        .replication = replication,
        .storage = try context.store.openSpace(StatusEffects.id),
        .record_workspaces = workspaces,
    });
    return .{ .status_effects = status_effects, .falls = falls, .levels = levels, .replication = replication };
}
