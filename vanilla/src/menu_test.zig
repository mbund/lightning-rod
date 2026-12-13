const fuel = @import("vanilla_crafting").fuel;
const custom_data = @import("vanilla_content").custom_data;
const vanilla_content = @import("vanilla_definitions").defaults;
const recipe_placement = @import("vanilla_crafting").recipe_placement;
const FuelConversionDefinition = @import("vanilla_crafting").recipes.FuelConversionDefinition;
const std = @import("std");
const Domains = @import("domains").domains.Domains;
const EntityColumns = @import("domains").entity_columns.EntityColumns;
const storage = @import("storage");
const test_levels = @import("test_levels.zig");
const fault = @import("fault_disk");
const metrics = @import("metrics");
const packets = @import("minecraft_packets");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const game_data = @import("game_data");
const provider = @import("vanilla_definitions").definition_provider;
const Crafting = @import("vanilla_crafting").crafting_registry.Crafting;
const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;
const Recipes = @import("vanilla_crafting").recipe_registry.Recipes;
const RecipeBookRegistry = @import("vanilla_crafting").recipe_book_registry.RecipeBookRegistry;
const inventories = @import("inventories");
const menu_click = @import("vanilla_inventory").menu_click;
const InventoryFixture = @import("inventory_test_fixture.zig").InventoryFixture;
const item_data = @import("vanilla_items").item_data;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Experience = @import("vanilla_survival").experience.Experience;
const EntitySyncs = @import("replication").entity_sync.EntitySyncs;
const orb_hazards = @import("vanilla_survival").orb_hazards;
const ExperienceState = @import("vanilla_player").experience_state.State;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Random = @import("vanilla_content").random.Random;
const Enchantments = @import("vanilla_items").enchantments.Enchantments;
const InventoryCapacity = @import("vanilla_inventory").inventory_capacity.InventoryCapacity;
const records = @import("records");
const chunks = @import("chunks");
const entities = @import("entities");
const Ticks = @import("ticks").ticks.Ticks;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const BlockLoot = @import("vanilla_blocks").block_loot.BlockLoot;
const Candles = @import("vanilla_blocks").candles.Candles;
const Signs = @import("vanilla_blocks").signs.Signs;
const SignEntities = @import("vanilla_blocks").signs.SignEntities;
const sign_text = @import("vanilla_blocks").sign_text;
const commands = @import("commands");
const Cake = @import("vanilla_blocks").cake.Cake;
const Campfires = @import("vanilla_campfires").campfires.Campfires;
const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
const Durability = @import("vanilla_items").item_properties.Durability;
const Containers = @import("vanilla_containers").containers.Containers;
const Chests = @import("vanilla_chests").chests.Chests;
const FurnaceBlocks = @import("vanilla_furnaces").furnace_blocks.FurnaceBlocks;
const CraftingTables = @import("vanilla_crafting_tables").crafting_tables.CraftingTables;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Levels = @import("vanilla_bodies").levels.Levels;
const Hits = @import("vanilla_bodies").hits.Hits;
const ContainerKey = @import("vanilla_containers").containers.Key;
const furnace = @import("vanilla_furnaces").furnace_blocks;
const conservation = @import("menu_conservation_test.zig");

test {
    _ = conservation;
}

fn kind(name: []const u8) u32 {
    return @intCast(game_data.registry.itemId(name).?);
}

test "experience pickup consumes one merged count every two ticks and ignores spectators" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/experience-pickup", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
    const experience = containers.experience;
    bounded.fail_index = bounded.alloc_index;
    fixture.players.records[0].position = .{ .x = 0.5, .y = 8, .z = 0.5 };
    fixture.player_states.records[0].gamemode = .spectator;
    try fixture.players.rebuildIndexes();
    try experience.award(fixture.players.records[0].world, .{ 0.5, 8, 0.5 }, 7);
    const index = (try liveOrbs(experience))[0];
    try setOrb(experience, index, "count", 3);
    try experience.deps.entities.tickAll();
    try std.testing.expectEqual(@as(i32, 0), fixture.player_states.records[0].experience.total);
    try std.testing.expectEqual(@as(i32, 3), (try orbOf(experience, index)).count);
    fixture.player_states.records[0].gamemode = .survival;
    for ([_]i32{ 7, 7, 14, 14, 21 }) |total| {
        try experience.deps.entities.tickAll();
        try std.testing.expectEqual(total, fixture.player_states.records[0].experience.total);
    }
    try std.testing.expect(!(try orbOf(experience, index)).alive);
    try experience.deps.entities.tickAll();
    try std.testing.expectEqual(@as(usize, 0), (try liveOrbs(experience)).len);
    const player = &fixture.players.records[0];
    const state = &fixture.player_states.records[0];
    state.health = 0;
    state.experience = .{ .level = 30, .total = 1500 };
    try experience.deps.entities.tickAll();
    try std.testing.expectEqual(@as(i32, 0), state.experience.total);
    try experience.deps.entities.tickAll();
    var reward: i32 = 0;
    for ((try liveOrbs(experience))) |at| reward += (try orbOf(experience, at)).count * (try orbOf(experience, at)).value;
    try std.testing.expectEqual(@as(i32, 100), reward);
    player.life += 1;
    state.experience = .{ .level = 1, .total = 7 };
    experience.deps.player_states.config.keep_inventory = true;
    try experience.deps.entities.tickAll();
    try std.testing.expectEqual(@as(i32, 7), state.experience.total);
    experience.deps.player_states.config.keep_inventory = false;
    player.handle.?.generation += 1;
    player.life = 1;
    state.experience = .{ .level = 30, .total = 1500 };
    try experience.deps.entities.tickAll();
    try std.testing.expectEqual(@as(i32, 0), state.experience.total);
    reward = 0;
    for ((try liveOrbs(experience))) |at| reward += (try orbOf(experience, at)).count * (try orbOf(experience, at)).value;
    try std.testing.expectEqual(@as(i32, 200), reward);
}

test "mending repairs only equipped damaged items and preserves vanilla odd damage rounding" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/mending", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
    var enchantment: [128]u8 = undefined;
    var enchantments = [_]Enchantments.Entry{ .{ .name = "minecraft:mending", .level = 1 }, .{ .name = "removed:enchantment", .level = 1 } };
    const enchanted = try Enchantments.encode(&enchantments, &enchantment);
    const item = try item_data.define(fixture.ownership, kind("minecraft:diamond_pickaxe"), &.{
        .{ .key = item_data.key(.enchantments), .value = enchanted },
        .{ .key = item_data.key(.damage), .value = &.{5} },
    });
    const hand: inventories.Slot = .{ .owner = 1, .index = 36 };
    const backpack: inventories.Slot = .{ .owner = 1, .index = 9 };
    try std.testing.expect(try fixture.ownership.set(hand, 0, .{ .item = item, .count = 1 }));
    try std.testing.expect(try fixture.ownership.set(backpack, 0, .{ .item = item, .count = 1 }));
    try std.testing.expectEqual(@as(i32, 1), try containers.experience.repair(0, 3));
    const repaired = (try fixture.ownership.get(hand)).stack.?;
    const lease = try fixture.ownership.acquireItem(repaired.item.definition);
    try std.testing.expect((try item_data.View.parse(lease.read())).get(item_data.key(.damage)) == null);
    try std.testing.expectEqual(inventories.Damage.none, repaired.item.damage);
    lease.release();
    try std.testing.expectEqual(try item_data.define(fixture.ownership, kind("minecraft:diamond_pickaxe"), &.{.{ .key = item_data.key(.enchantments), .value = enchanted }}), repaired.item);
    try std.testing.expectEqual(item, (try fixture.ownership.get(backpack)).stack.?.item);
    try std.testing.expectEqual(@as(i32, 7), try containers.experience.repair(0, 7));

    const equipment = [_]u16{ 36, 45, 8, 7, 6, 5 };
    for (0..32) |seed| {
        containers.experience.random.source = .init(seed);
        for (equipment) |index| {
            const slot: inventories.Slot = .{ .owner = 1, .index = index };
            const previous = try fixture.ownership.get(slot);
            try std.testing.expect(try fixture.ownership.set(slot, previous.revision, .{ .item = item, .count = 1 }));
        }
        try std.testing.expectEqual(@as(i32, 2), try containers.experience.repair(0, 14));
        for (equipment) |index| {
            const stack = (try fixture.ownership.get(.{ .owner = 1, .index = index })).stack.?;
            try std.testing.expectEqual(repaired.item, stack.item);
        }
        try std.testing.expectEqual(item, (try fixture.ownership.get(backpack)).stack.?.item);
    }
}

test "competing experience collectors conserve every point under sustained bounded load" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/experience-competing", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const experience = (try blockContainers(bounded.allocator(), &store, &registry, fixture)).experience;
    fixture.players.records[1] = fixture.players.records[0];
    fixture.players.records[1].handle = .{ .index = 1, .generation = 1 };
    fixture.players.records[1].uuid = 2;
    fixture.player_states.records[1] = .{ .uuid = 2 };
    for (fixture.players.records, fixture.player_states.records) |*player, *state| {
        state.gamemode = .survival;
        player.position = .{ .x = 0.5, .y = 8, .z = 0.5 };
    }
    try fixture.players.rebuildIndexes();
    bounded.fail_index = bounded.alloc_index;
    var generated: i32 = 0;
    for (0..64) |_| {
        try experience.award(fixture.players.records[0].world, .{ 0.5, 8, 0.5 }, 73);
        const index = (try liveOrbs(experience))[0];
        try setOrb(experience, index, "count", 16);
        generated += 73 * 16;
        for (0..16) |_| {
            if ((try orbOf(experience, index)).alive) {
                try setBody(experience, index, "position", .{ 0.5, 8, 0.5 });
                try setBody(experience, index, "velocity", .{ 0, 0, 0 });
            }
            try experience.deps.entities.tickAll();
            var remaining: i32 = 0;
            for ((try liveOrbs(experience))) |at| if ((try orbOf(experience, at)).alive) {
                remaining += (try orbOf(experience, at)).value * (try orbOf(experience, at)).count;
            };
            try std.testing.expectEqual(generated, remaining + fixture.player_states.records[0].experience.total + fixture.player_states.records[1].experience.total);
        }
        try std.testing.expectEqual(@as(usize, 0), (try liveOrbs(experience)).len);
    }
    for (fixture.player_states.records) |state| try std.testing.expectEqual(@divExact(generated, 2), state.experience.total);
}

test "spawn time orb merging uses the vanilla signed entity group and resets age" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/experience-spawn-merge", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const experience = (try blockContainers(arena.allocator(), &store, &registry, fixture)).experience;
    const world = fixture.players.records[0].world;
    try experience.award(world, .{ 0.5, 8, 0.5 }, 3);
    const index = (try liveOrbs(experience))[0];
    const entity = index;
    try std.testing.expect(entity % 40 != 0 and entity % 40 != 20);
    var matched = false;
    for (0..4096) |seed| {
        var random: Random = .{ .source = .init(seed) };
        if (random.random().uintLessThan(u32, 40) != @mod(@as(i64, experience.networkId(entity)), 40)) continue;
        experience.random.source = .init(seed);
        matched = true;
        break;
    }
    try std.testing.expect(matched);
    try setOrb(experience, index, "age", 1234);
    try experience.award(world, .{ 0.5, 8, 0.5 }, 3);
    try std.testing.expectEqual(@as(usize, 1), (try liveOrbs(experience)).len);
    try std.testing.expectEqual(@as(i32, 2), (try orbOf(experience, index)).count);
    try std.testing.expectEqual(@as(u16, 0), (try orbOf(experience, index)).age);
}

test "experience pickup mending and remaining orbs commit atomically across interrupted checkpoints" {
    for ([_]fault.Disk.Mode{ .discard, .torn, .torn_inverse }) |mode| try verifyAtomicExperience(mode);
}

fn verifyAtomicExperience(mode: fault.Disk.Mode) !void {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/experience-atomic", .{directory.sub_path});
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    var entity: u64 = undefined;
    var repaired_item: inventories.Item = undefined;
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard };
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
    var disk = fault.Disk.init(std.testing.allocator, std.testing.io, &.{ store.database, store.wal }, std.math.maxInt(usize), false) catch |err| {
        store.deinit();
        return err;
    };
    var opened = true;
    defer {
        if (opened) store.deinit();
        disk.deinit();
    }
    store.bindIo(disk.interface());
    for (0..4) |phase| {
        if (phase > 0) {
            store = try storage.Store.init(std.testing.allocator, disk.interface(), options);
            opened = true;
        }
        defer {
            store.deinit();
            opened = false;
            disk.detach();
            if (phase > 0) disk.crash(mode);
        }
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
        defer fixture.service.deinit();
        const experience = (try blockContainers(arena.allocator(), &store, &registry, fixture)).experience;
        const player = &fixture.players.records[0];
        player.position = .{ .x = 0.5, .y = 8, .z = 0.5 };
        const state = &fixture.player_states.records[0];
        state.gamemode = .survival;
        try fixture.players.rebuildIndexes();
        const hand: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
        if (phase == 0) {
            var bytes: [128]u8 = undefined;
            var entries = [_]Enchantments.Entry{.{ .name = "minecraft:mending", .level = 1 }};
            const enchanted = try Enchantments.encode(&entries, &bytes);
            repaired_item = try item_data.define(fixture.ownership, kind("minecraft:diamond_pickaxe"), &.{.{ .key = item_data.key(.enchantments), .value = enchanted }});
            const damaged = try item_data.define(fixture.ownership, kind("minecraft:diamond_pickaxe"), &.{
                .{ .key = item_data.key(.enchantments), .value = enchanted },
                .{ .key = item_data.key(.damage), .value = &.{5} },
            });
            try std.testing.expect(try fixture.ownership.set(hand, 0, .{ .item = damaged, .count = 1 }));
            try experience.award(player.world, .{ 0.5, 8, 0.5 }, 7);
            const index = (try liveOrbs(experience))[0];
            entity = index;
            try setOrb(experience, index, "count", 3);
        } else {
            const table = records.Table.init(fixture.player_states.deps.storage, fixture.player_states.deps.record_workspaces.resources);
            const key = PlayerStates.experienceKey(player.uuid);
            var bytes: [ExperienceState.encoded_size]u8 = undefined;
            const length = (try table.get(&key, &bytes)).?;
            state.experience = try ExperienceState.decode(bytes[0..length]);
            const expected: i32 = if (phase == 3) 12 else 5;
            try std.testing.expectEqual(expected, state.experience.total);
            try std.testing.expectEqual(expected, state.experience.score);
            try std.testing.expectEqual(repaired_item, (try fixture.ownership.get(hand)).stack.?.item);
            const index = entity;
            try std.testing.expectEqual(@as(i32, if (phase == 3) 1 else 2), (try orbOf(experience, index)).count);
            try setBody(experience, index, "position", .{ 0.5, 8, 0.5 });
            try setBody(experience, index, "velocity", .{ 0, 0, 0 });
            if (phase == 3) continue;
        }
        try experience.deps.entities.tickAll();
        try std.testing.expectEqual(@as(i32, if (phase == 0) 5 else 12), state.experience.total);
        try fixture.players.checkpoint(fixture.players.deps.storage);
        try fixture.player_states.checkpoint(fixture.player_states.deps.storage);
        try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
        // Orb bodies are entities, saved with every other body.
        try fixture.bodies.checkpoint(fixture.bodies.deps.storage);
        try experience.checkpoint(experience.deps.storage);
        if (phase != 1) try store.waitDurable(try store.commit(if (phase == 0) 1 else 2));
    }
}

test "experience metadata bodies and random state survive reopen and discard interrupted saves" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/experience-save", .{directory.sub_path});
    var expected_random: [32]u8 = undefined;
    var entity: u64 = undefined;
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    for (0..3) |pass| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
        defer registry.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
        defer fixture.service.deinit();
        const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
        const experience = containers.experience;
        if (pass == 0) {
            try experience.award(fixture.players.records[0].world, .{ 8.5, 8, 0.5 }, 73);
            const index = (try liveOrbs(experience))[0];
            entity = index;
            try setOrb(experience, index, "count", 5);
            try setOrb(experience, index, "age", 1234);
            try setOrb(experience, index, "fire", 80);
            try std.testing.expect(try experience.damage(entity, 1.5));
            expected_random = experience.random.encode();
            try fixture.bodies.checkpoint(fixture.bodies.deps.storage);
            try experience.checkpoint(experience.deps.storage);
            try store.waitDurable(try store.commit(1));
        } else {
            const index = entity;
            const orb = (try orbOf(experience, index));
            try std.testing.expectEqual(@as(i32, 73), orb.value);
            try std.testing.expectEqual(@as(i32, 5), orb.count);
            try std.testing.expectEqual(@as(u16, 1234), orb.age);
            try std.testing.expectEqual(@as(i16, 3), orb.health);
            try std.testing.expectEqual(@as(i16, 80), orb.fire);
            try std.testing.expectEqualSlices(u8, &expected_random, &experience.random.encode());
            try std.testing.expectEqual(@as(f64, 8.5), (try fixture.bodies.getById(entity)).?.position[0]);
            try std.testing.expect(try experience.damage(entity, 100));
            try experience.checkpoint(experience.deps.storage);
        }
    }
}

test "orb merges preserve denomination counts and minimum age and expiry removes the body" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/experience-merge", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
    const experience = containers.experience;
    fixture.players.records[0].position = .{ .x = 0, .y = 8, .z = 0 };
    fixture.player_states.records[0].gamemode = .spectator;
    try fixture.players.rebuildIndexes();
    const world = fixture.players.records[0].world;
    try experience.award(world, .{ 8, 8, 0 }, 3);
    // Ids forty apart share a merge bucket: the 39 slots between are taken.
    for (0..39) |at| _ = try fixture.bodies.enter(1_000_000 + at, 0);
    try experience.award(world, .{ 10, 8, 0 }, 3);
    try std.testing.expectEqual(@as(usize, 2), (try liveOrbs(experience)).len);
    const first = (try liveOrbs(experience))[0];
    const second = (try liveOrbs(experience))[1];
    try setOrb(experience, first, "age", 200);
    try setOrb(experience, first, "count", 2);
    try setOrb(experience, second, "age", 100);
    try setOrb(experience, second, "count", 5);
    try setBody(experience, second, "position", (try bodyOf(experience, first)).position);
    try experience.deps.entities.tickAll();
    try std.testing.expectEqual(@as(usize, 1), (try liveOrbs(experience)).len);
    try std.testing.expectEqual(@as(i32, 3), (try orbOf(experience, first)).value);
    try std.testing.expectEqual(@as(i32, 7), (try orbOf(experience, first)).count);
    try std.testing.expectEqual(@as(u16, 101), (try orbOf(experience, first)).age);
    const entity = first;
    try setOrb(experience, first, "age", 5999);
    try experience.deps.entities.tickAll();
    try std.testing.expect(!(try orbOf(experience, first)).alive);
    try std.testing.expect((try fixture.bodies.getById(entity)) == null);
}

test "orb placement fluid currents block effects and fire follow vanilla physics" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/experience-physics", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
    const experience = containers.experience;
    const world = fixture.players.records[0].world;
    fixture.player_states.records[0].gamemode = .spectator;
    // Near the orbs, it hears what they do.
    fixture.players.records[0].protocol = selected[0].number;
    fixture.players.records[0].position = .{ .x = 8, .y = 8, .z = 8 };
    try fixture.players.rebuildIndexes();
    try containers.chunks.setBlock(world, .{ .x = 0, .y = 8, .z = 0 }, @intCast(game_data.registry.blockStateId("minecraft:stone").?));
    try experience.award(world, .{ 1.1, 8, 0.5 }, 1);
    const first = (try liveOrbs(experience))[0];
    try std.testing.expectEqual(@as(f64, 1.25), (try bodyOf(experience, first)).position[0]);
    try std.testing.expectEqual(@as(f64, 8), (try bodyOf(experience, first)).position[1]);
    const water: u16 = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?);
    try containers.chunks.setBlock(world, .{ .x = 4, .y = 8, .z = 4 }, water);
    try experience.award(world, .{ 4.5, 8, 4.5 }, 3);
    const second = (try liveOrbs(experience))[1];
    try setBody(experience, second, "velocity", .{ 0.1, 0, 0.1 });
    try experience.deps.entities.tickAll();
    const body = (try bodyOf(experience, second));
    try std.testing.expectApproxEqAbs(@as(f64, 0.1) * @as(f64, @as(f32, 0.99)) * @as(f64, @as(f32, 0.98)), body.velocity[0], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, @as(f32, 0.0005)) * @as(f64, @as(f32, 0.98)), body.velocity[1], 1e-12);
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    for ([_]chunks.Position{ .{ .x = 3, .y = 8, .z = 4 }, .{ .x = 4, .y = 8, .z = 3 }, .{ .x = 4, .y = 8, .z = 5 } }) |position| try containers.chunks.setBlock(world, position, stone);
    try containers.chunks.setBlock(world, .{ .x = 5, .y = 8, .z = 4 }, @intCast(game_data.registry.blockStateId("minecraft:water[level=4]").?));
    try setBody(experience, second, "position", .{ 4.5, 8, 4.5 });
    try setBody(experience, second, "velocity", .{ 0, 0, 0 });
    try experience.deps.entities.tickAll();
    try std.testing.expectApproxEqAbs(@as(f64, 0.014) * @as(f64, @as(f32, 0.99)) * @as(f64, @as(f32, 0.98)), (try bodyOf(experience, second)).velocity[0], 1e-12);
    try std.testing.expectEqual(@as(f64, 0), (try bodyOf(experience, second)).velocity[2]);
    const lava: u16 = @intCast(game_data.registry.blockStateId("minecraft:lava[level=0]").?);
    try containers.chunks.setBlock(world, .{ .x = 10, .y = 8, .z = 4 }, lava);
    try experience.award(world, .{ 10.5, 8, 4.5 }, 7);
    const burning = (try liveOrbs(experience))[2];
    try setBody(experience, burning, "velocity", .{ 0, 0, 0 });
    try experience.deps.entities.tickAll();
    try std.testing.expectEqual(@as(i16, 1), (try orbOf(experience, burning)).health);
    try std.testing.expectEqual(@as(i16, 300), (try orbOf(experience, burning)).fire);
    try experience.deps.entities.tickAll();
    try std.testing.expect(!(try orbOf(experience, burning)).alive);
    try containers.chunks.setBlock(world, .{ .x = 12, .y = 8, .z = 4 }, @intCast(game_data.registry.blockStateId("minecraft:bubble_column[drag=false]").?));
    try containers.chunks.setBlock(world, .{ .x = 14, .y = 8, .z = 4 }, @intCast(game_data.registry.blockStateId("minecraft:cobweb").?));
    const window = experience.deps.physics.level(world);
    var moving = (try bodyOf(experience, second));
    moving.position = .{ 12.5, 8, 4.5 };
    moving.velocity = .{ 0, 0, 0 };
    var subject: orb_hazards.Subject = .{ .world = world, .old_position = moving.position, .health = 5, .fire_ticks = 0, .ticks_frozen = 0 };
    var hook: orb_hazards.Hook = .{ .hazards = &experience.hazards, .level = &window, .subject = &subject };
    const lifted = try experience.deps.physics.advanceOrb(&window, 1, 1, moving, .{}, .{ 0, 0, 0 }, hook.physics());
    try std.testing.expectApproxEqAbs(@as(f64, 0.1) * @as(f64, @as(f32, 0.98)), lifted.body.velocity[1], 1e-12);
    moving.position = .{ 14.5, 8.5, 4.5 };
    moving.velocity = .{ 0.1, -0.03, 0.1 };
    subject.old_position = moving.position;
    const stuck = try experience.deps.physics.advanceOrb(&window, 1, 1, moving, .{}, .{ 0.25, 0.05, 0.25 }, hook.physics());
    // WebBlock holds by 0.05F.
    try std.testing.expectEqual(@as([3]f64, .{ 0.25, @as(f32, 0.05), 0.25 }), subject.stuck);
    try std.testing.expectApproxEqAbs(@as(f64, 14.525), stuck.body.position[0], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 8.4985), stuck.body.position[1], 1e-12);
    try std.testing.expectEqual(@as([3]f64, .{ 0, 0, 0 }), stuck.body.velocity);
    try containers.chunks.setBlock(world, .{ .x = 20, .y = 8, .z = 4 }, @intCast(game_data.registry.blockStateId("minecraft:honey_block").?));
    moving.position = .{ 21.2, 8.5, 4.5 };
    moving.velocity = .{ 0, -0.3, 0.1 };
    subject.old_position = moving.position;
    const sliding = try experience.deps.physics.advanceOrb(&window, 1, 1, moving, .{}, .{ 0, 0, 0 }, hook.physics());
    const drag = @as(f64, @as(f32, 0.98));
    try std.testing.expectApproxEqAbs((-0.05 - 0.08) * drag * drag, sliding.body.velocity[1], 1e-12);
}

test "furnace recipe rewards survive reordered content and claim exactly once" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/furnace-experience", .{directory.sub_path});
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    var saved_recipe: u32 = undefined;
    for (0..2) |pass| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
        defer registry.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
        defer fixture.service.deinit();
        const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
        if (pass == 1) {
            _ = try provider.register(fixture.definitions, arena.allocator(), .{ .recipes = &.{.{ .name = "aaa:inserted", .type = "minecraft:smelting", .definition = .{ .cooking = .{ .input = .{ .item = "minecraft:dirt" }, .result = .{ .item = "minecraft:diamond" }, .experience = 100 } } }} }, null);
            try std.testing.expectEqual(fixture.kinds.furnaces.table.cooking_names.len, containers.furnaces.reward_ids.len);
            try std.testing.expectEqual(saved_recipe + 1, fixture.kinds.furnaces.table.recipes[kind("minecraft:raw_iron")].?.index);
        }
        const key: ContainerKey = .{ .world = fixture.players.records[0].world, .position = .{ .x = 2, .y = 1, .z = 0 } };
        const state = containers.furnaces.states.of(.north, false);
        if (pass == 0) {
            try containers.chunks.setBlock(key.world, key.position, state);
            const recipe = fixture.kinds.furnaces.table.recipes[kind("minecraft:raw_iron")].?;
            saved_recipe = recipe.index;
            for (0..7) |_| try containers.furnaces.recordRecipe(key, recipe.index);
            try std.testing.expect(try fixture.ownership.set(Containers.slot(key.world, key.position, 2), 0, .{ .item = try fixture.items.define("minecraft:iron_ingot"), .count = 2 }));
            try containers.checkpoint();
            try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
            try containers.chunks.checkpoint(try store.openSpace("chunks"));
            try store.waitDurable(try store.commit(1));
        } else {
            const player = &fixture.players.records[0];
            player.protocol = selected[0].number;
            player.position = .{ .x = 2, .y = 1, .z = 3 };
            try std.testing.expectEqual(BlockActions.Result.applied, try containers.actions.apply(.{ .action = .use, .player = player, .position = key.position, .state = state }));
            const view = &containers.base.views[0];
            view.opened = true;
            try containers.base.click(player.handle.?, .{ .window_id = view.window, .state_id = 0, .slot = 2, .button = 1, .mode = 0 });
            try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(Containers.slot(key.world, key.position, 2))).stack.?.count);
            var total: i32 = 0;
            for ((try liveOrbs(containers.experience))) |index| {
                const orb = (try orbOf(containers.experience, index));
                total += orb.count * orb.value;
            }
            try std.testing.expect(total == 4 or total == 5);
            try containers.base.click(player.handle.?, .{ .window_id = view.window, .state_id = 0, .slot = 2, .button = 0, .mode = 0 });
            var after: i32 = 0;
            for ((try liveOrbs(containers.experience))) |index| {
                const orb = (try orbOf(containers.experience, index));
                after += orb.count * orb.value;
            }
            try std.testing.expectEqual(total, after);
        }
    }
}

test "baseline recipes include fuels remainders shaped mirrored and shapeless matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const content = try vanilla_content.prepare(arena.allocator());
    const kinds = try RecipeKinds.init(arena.allocator(), content);
    const recipes = &kinds.crafting.table;
    const furnace_recipes = &kinds.furnaces.table;
    try std.testing.expectEqual(@as(u32, 1600), furnace_recipes.fuels[kind("minecraft:coal")].ticks);
    try std.testing.expectEqual(@as(u32, 20000), furnace_recipes.fuels[kind("minecraft:lava_bucket")].ticks);
    try std.testing.expectEqual(kind("minecraft:bucket"), recipes.remainders[kind("minecraft:lava_bucket")].?);
    const iron = furnace_recipes.recipes[kind("minecraft:raw_iron")].?;
    try std.testing.expectEqual(kind("minecraft:iron_ingot"), iron.output);
    try std.testing.expectEqual(@as(u32, 200), iron.ticks);
    var grid: [9]?u32 = @splat(null);
    grid[3] = kind("minecraft:oak_log");
    const planks = recipes.matches(grid[0..4], 2).?;
    try std.testing.expectEqual(kind("minecraft:oak_planks"), planks.output);
    try std.testing.expectEqual(@as(u16, 4), planks.amount);
    grid = @splat(kind("minecraft:cobblestone"));
    grid[4] = null;
    try std.testing.expectEqual(kind("minecraft:furnace"), recipes.matches(&grid, 3).?.output);
    try std.testing.expect(recipes.matches(grid[0..4], 2) == null);
    grid = .{ kind("minecraft:oak_planks"), kind("minecraft:oak_planks"), null, kind("minecraft:oak_planks"), kind("minecraft:stick"), null, null, kind("minecraft:stick"), null };
    try std.testing.expectEqual(kind("minecraft:wooden_axe"), recipes.matches(&grid, 3).?.output);
    for (0..3) |row| std.mem.swap(?u32, &grid[row * 3], &grid[row * 3 + 2]);
    try std.testing.expectEqual(kind("minecraft:wooden_axe"), recipes.matches(&grid, 3).?.output);
    grid[7] = null;
    try std.testing.expect(recipes.matches(&grid, 3) == null);
}

test "crafting consumes inputs once and cursor ownership survives durable restart" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/crafting", .{directory.sub_path});
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    for ([_]bool{ false, true }) |reopen| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
        defer fixture.service.deinit();
        fixture.player_states.records[0].gamemode = .survival;
        bounded.fail_index = bounded.alloc_index;
        if (!reopen) {
            const log: inventories.Stack = .{ .item = try fixture.items.define("minecraft:oak_log"), .count = 2 };
            const initial = try fixture.ownership.get(.{ .owner = 1, .index = 1 });
            try std.testing.expect(try fixture.ownership.set(.{ .owner = 1, .index = 1 }, initial.revision, log));
            fixture.menu.states[0] = .{ .generation = 1, .life = fixture.players.records[0].life, .close = false, .gamemode = .survival };
            var slots: [47]inventories.Slot = undefined;
            var contents: [47]inventories.Contents = undefined;
            try fixture.menu.load(0, &slots, &contents);
            var next: [47]?inventories.Stack = undefined;
            for (contents, &next) |value, *stack| stack.* = value.stack;
            var drag: menu_click.Drag = .{};
            const menu: menu_click.Menu = .{ .inventory = fixture.menu, .player = fixture.players.records[0].uuid, .location = fixture.location(.player), .rules = fixture.rules(.player), .container_slots = 0, .stacks = &next, .drag = &drag, .creative = false };
            const result = try menu.apply(.{ .window_id = 0, .state_id = 0, .slot = 0, .button = 0, .mode = 0 });
            try std.testing.expectEqual(@as(u16, 1), next[1].?.count);
            try std.testing.expectEqual(@as(u16, 4), next[46].?.count);
            try std.testing.expectEqual(@as(u16, 4), next[0].?.count);
            try std.testing.expect(try fixture.menu.apply(0, &slots, &contents, &next, result.drops[0..result.count]));
            try std.testing.expect((try fixture.ownership.get(.{ .owner = 1, .index = 0 })).stack == null);
            try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
            try store.waitDurable(try store.commit(1));
        } else {
            var slots: [47]inventories.Slot = undefined;
            var contents: [47]inventories.Contents = undefined;
            try fixture.menu.load(0, &slots, &contents);
            try std.testing.expect(contents[46].stack == null);
            var logs: u32 = 0;
            var planks: u32 = 0;
            for (contents[9..46]) |value| if (value.stack) |stack| {
                switch (try fixture.items.kind(stack)) {
                    else => |item| {
                        if (item == kind("minecraft:oak_log")) logs += stack.count;
                        if (item == kind("minecraft:oak_planks")) planks += stack.count;
                    },
                }
            };
            try std.testing.expectEqual(@as(u32, 1), logs);
            try std.testing.expectEqual(@as(u32, 4), planks);
        }
    }
}

test "default item identity matches the serialized definition" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/identity", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    try std.testing.expectEqual(item_data.defaultId(kind("minecraft:iron_ingot")), try fixture.items.defineKind(kind("minecraft:iron_ingot")));
}

/// Containers with the kinds a world places: chests, furnaces and crafting tables, and what they
/// stand on.
const BlockScene = struct {
    base: *Containers,
    chests: *Chests,
    furnaces: *FurnaceBlocks,
    crafting_tables: *CraftingTables,
    chunks: *chunks.Chunks,
    experience: *Experience,
    actions: *BlockActions,
    world_blocks: *WorldBlocks,
    levels: *Levels,
    resources: *records.Workspaces,

    /// What the furnaces keep: those lit and what they cooked.
    fn checkpoint(self: *const BlockScene) !void {
        try self.furnaces.checkpoint(self.furnaces.deps.storage);
    }
};

fn blockContainers(allocator: std.mem.Allocator, store: *storage.Store, registry: *metrics.Registry, fixture: InventoryFixture) !*BlockScene {
    const resources = try records.Workspaces.init(allocator, std.testing.io, .{});
    const terrain = try chunks.Chunks.init(allocator, std.testing.io, .{ .edit_sections = 1, .simulation_sections = 64, .cache_sections = 128, .cache_groups = 4 }, .{ .storage = try store.openSpace("chunks"), .metrics = registry, .record_workspaces = resources });
    const domains = try Domains.init(allocator, .{}, .{ .players = fixture.players });
    const entity_columns = try EntityColumns.init(allocator, .{}, .{ .domains = domains, .entities = fixture.bodies });
    // Orbs make sounds, which go to the players near them.
    const sender = try packets.Packets.init(allocator, .{ .sessions = fixture.service });
    fixture.players.deps.packets = sender;
    const physics = try test_levels.actingItemPhysics(allocator, fixture.definitions.blocks, terrain, fixture.players.deps.worlds, fixture.definitions.client, fixture.players);
    const experience = try Experience.init(allocator, .{}, .{
        .enchantments = fixture.definitions.enchantments,
        .dimensions = fixture.definitions.dimensions,
        .players = fixture.players,
        .player_states = fixture.player_states,
        .world_border = fixture.world_border,
        .entities = fixture.bodies,
        .physics = physics,
        .block_edits = try test_levels.blockEdits(allocator, physics, fixture.players),
        .rain = try test_levels.dryRain(allocator),
        .inventories = fixture.ownership,
        .inventory = fixture.menu,
        .storage = try store.openSpace("experience"),
        .record_workspaces = resources,
        .packets = sender,
        // Never started: nothing replicates orbs here.
        .syncs = try EntitySyncs.init(allocator, .{}, .{ .players = fixture.players, .sessions = fixture.service, .packets = sender, .entities = fixture.bodies }),
    });
    // Orbs hear of the columns that load, and of those that tick, from the first tick on.
    domains.tick();
    try entity_columns.tick();
    const world_blocks = physics.deps.levels.deps.world_blocks;
    const actions = try BlockActions.init(allocator, .{});
    const base = try Containers.init(allocator, .{}, .{
        .players = fixture.players,
        .domains = domains,
        .player_states = fixture.player_states,
        .inventory = fixture.menu,
        .inventories = fixture.ownership,
        .world_blocks = world_blocks,
        .dropped = fixture.dropped,
        .levels = physics.deps.levels,
        .sessions = fixture.service,
        .packets = sender,
    });
    const scene = try allocator.create(BlockScene);
    scene.* = .{
        .base = base,
        .chests = try Chests.init(allocator, .{
            .containers = base,
            .definitions = fixture.definitions.blocks,
            .actions = actions,
            .world_blocks = world_blocks,
            .ticks = try Ticks.init(allocator, .{ .memory = 2 * 1024 * 1024 }, .{ .domains = domains, .record_workspaces = resources, .storage = try store.openSpace("ticks") }),
            .players = fixture.players,
            .player_states = fixture.player_states,
        }),
        .furnaces = try FurnaceBlocks.init(allocator, std.testing.io, .{}, .{
            .containers = base,
            .furnaces = fixture.kinds.furnaces,
            .actions = actions,
            .world_blocks = world_blocks,
            .players = fixture.players,
            .player_states = fixture.player_states,
            .inventory = fixture.menu,
            .inventories = fixture.ownership,
            .experience = experience,
            .metrics = registry,
            .storage = try store.openSpace(FurnaceBlocks.id),
            .record_workspaces = resources,
        }),
        .crafting_tables = try CraftingTables.init(allocator, .{ .containers = base, .actions = actions, .world_blocks = world_blocks }),
        .chunks = terrain,
        .experience = experience,
        .actions = actions,
        .world_blocks = world_blocks,
        .levels = physics.deps.levels,
        .resources = resources,
    };
    return scene;
}

test "lit furnaces past what a fixed list held all burn, and keep the order they were lit in" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/furnaces", .{directory.sub_path});
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(allocator, &store, &registry, fixture);
    const north: [2]u16 = .{ containers.furnaces.states.of(.north, false), containers.furnaces.states.of(.north, true) };
    const iron = try fixture.items.define("minecraft:raw_iron");
    const coal = try fixture.items.define("minecraft:coal");
    // More than the 256 a fixed list once held, all in the column the player ticks.
    var keys: [300]ContainerKey = undefined;
    for (&keys, 0..) |*key, index| {
        key.* = .{ .world = fixture.players.records[0].world, .position = .{ .x = @intCast(1 + index % 15), .y = @intCast(1 + index / 225), .z = @intCast(index / 15 % 15) } };
        try containers.chunks.setBlock(key.world, key.position, north[0]);
        try std.testing.expect(try fixture.ownership.editMany(&.{
            .{ .slot = .{ .owner = key.owner(), .index = 0 }, .revision = 0, .stack = .{ .item = iron, .count = 2 } },
            .{ .slot = .{ .owner = key.owner(), .index = 1 }, .revision = 0, .stack = .{ .item = coal, .count = 1 } },
        }));
        try std.testing.expect(try containers.furnaces.activate(key.*));
    }
    try containers.base.tickBlockEntities();
    for (keys) |key| try std.testing.expectEqual(@as(u32, 1), containers.furnaces.furnaceState(key.world, key.position).cook);
    // Three go out: the rest keep their order, and one lit again comes last.
    for ([_]usize{ 299, 10, 150 }) |gone| try containers.base.stop(keys[gone]);
    containers.base.compact();
    try std.testing.expectEqual(@as(usize, 297), containers.base.active.len);
    try std.testing.expect(try containers.furnaces.activate(keys[10]));
    var at: usize = 0;
    for (keys, 0..) |key, index| {
        if (index == 10 or index == 150 or index == 299) continue;
        try std.testing.expectEqual(key, containers.base.active.at(at).key);
        at += 1;
    }
    try std.testing.expectEqual(keys[10], containers.base.active.at(at).key);
    try std.testing.expectEqual(@as(usize, 298), containers.base.active_count);
}

test "furnaces preserve exact cooking fuel and light transitions across durable restart" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/furnace", .{directory.sub_path});
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    var expected_burn: u32 = 0;
    var key: ContainerKey = undefined;
    for (0..3) |phase| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
        defer fixture.service.deinit();
        const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
        bounded.fail_index = bounded.alloc_index;
        key = .{ .world = fixture.players.records[0].world, .position = .{ .x = 2, .y = 1, .z = 0 } };
        const north: [2]u16 = .{ containers.furnaces.states.of(.north, false), containers.furnaces.states.of(.north, true) };
        if (phase == 0) {
            const iron = try fixture.items.define("minecraft:raw_iron");
            const coal = try fixture.items.define("minecraft:coal");
            for (0..8) |index| {
                const next: ContainerKey = .{ .world = key.world, .position = .{ .x = @intCast(index + 2), .y = 1, .z = 0 } };
                try containers.chunks.setBlock(next.world, next.position, north[0]);
                try std.testing.expect(try fixture.ownership.editMany(&.{
                    .{ .slot = .{ .owner = next.owner(), .index = 0 }, .revision = 0, .stack = .{ .item = iron, .count = 2 } },
                    .{ .slot = .{ .owner = next.owner(), .index = 1 }, .revision = 0, .stack = .{ .item = coal, .count = 1 } },
                }));
                try std.testing.expect(try containers.furnaces.activate(next));
            }
            for (0..73) |_| try containers.base.tickBlockEntities();
            const value = containers.furnaces.furnaceState(key.world, key.position);
            try std.testing.expectEqual(@as(u32, 73), value.cook);
            try std.testing.expectEqual(@as(u32, 200), value.duration);
            expected_burn = value.burn_left;
            try std.testing.expectEqual(north[1], (try containers.world_blocks.read(1, key.world, .{key.position}))[0]);
            var encoded = key.encode();
            var bytes: [furnace.encoded_bytes]u8 = undefined;
            var lengths: [1]?usize = undefined;
            try containers.furnaces.table.getBatch(&.{.{ .key = &encoded, .destination = &bytes }}, &lengths);
            try std.testing.expect(lengths[0] == null);
            try containers.checkpoint();
            try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
            try containers.chunks.checkpoint(try store.openSpace("chunks"));
            try store.waitDurable(try store.commit(1));
        } else if (phase == 1) {
            try std.testing.expectEqual(@as(usize, 8), containers.base.active_count);
            const restored = containers.furnaces.furnaceState(key.world, key.position);
            try std.testing.expectEqual(@as(u32, 73), restored.cook);
            try std.testing.expectEqual(expected_burn, restored.burn_left);
            for (0..127) |_| try containers.base.tickBlockEntities();
            const output = (try fixture.ownership.get(.{ .owner = key.owner(), .index = 2 })).stack.?;
            try std.testing.expectEqual(kind("minecraft:iron_ingot"), try fixture.items.kind(output));
            try std.testing.expectEqual(@as(u16, 1), output.count);
            try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(.{ .owner = key.owner(), .index = 0 })).stack.?.count);
            for (0..200) |_| try containers.base.tickBlockEntities();
            try std.testing.expectEqual(@as(u16, 2), (try fixture.ownership.get(.{ .owner = key.owner(), .index = 2 })).stack.?.count);
            try std.testing.expect((try fixture.ownership.get(.{ .owner = key.owner(), .index = 0 })).stack == null);
            for (0..1201) |_| try containers.base.tickBlockEntities();
            try std.testing.expectEqual(@as(usize, 0), containers.base.active_count);
            try std.testing.expectEqual(north[0], (try containers.world_blocks.read(1, key.world, .{key.position}))[0]);
            try containers.checkpoint();
            try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
            try containers.chunks.checkpoint(try store.openSpace("chunks"));
            try store.waitDurable(try store.commit(2));
        } else {
            try std.testing.expectEqual(@as(usize, 0), containers.base.active_count);
            try std.testing.expectEqual(@as(u16, 2), (try fixture.ownership.get(.{ .owner = key.owner(), .index = 2 })).stack.?.count);
        }
    }
}

test "container clicks enforce output fuel stack and recipe remainder rules" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/clicks", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .capacity = 512 });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const blocks = try blockContainers(bounded.allocator(), &store, &registry, fixture);
    bounded.fail_index = bounded.alloc_index;
    const bread: inventories.Stack = .{ .item = try fixture.items.define("minecraft:bread"), .count = 17 };
    const ingot: inventories.Stack = .{ .item = try fixture.items.define("minecraft:iron_ingot"), .count = 1 };
    {
        var next: [41]?inventories.Stack = @splat(null);
        var drag: menu_click.Drag = .{};
        const menu: menu_click.Menu = .{ .inventory = fixture.menu, .player = fixture.players.records[0].uuid, .location = fixture.location(.furnace), .rules = fixture.rules(.furnace), .container_slots = 3, .stacks = &next, .drag = &drag, .creative = false };
        next[39] = bread;
        _ = try menu.apply(.{ .window_id = 1, .state_id = 0, .slot = 1, .button = 0, .mode = 0 });
        try std.testing.expect(next[1] == null);
        try std.testing.expectEqual(bread, next[39].?);
        _ = try menu.apply(.{ .window_id = 1, .state_id = 0, .slot = 0, .button = 0, .mode = 0 });
        try std.testing.expectEqual(bread, next[0].?);
        next[39] = ingot;
        _ = try menu.apply(.{ .window_id = 1, .state_id = 0, .slot = 2, .button = 0, .mode = 0 });
        try std.testing.expect(next[2] == null);
        next[2] = ingot;
        _ = try menu.apply(.{ .window_id = 1, .state_id = 0, .slot = 2, .button = 0, .mode = 0 });
        try std.testing.expectEqual(@as(u16, 2), next[39].?.count);
        try std.testing.expect(next[2] == null);
    }
    {
        var next: [48]?inventories.Stack = @splat(null);
        var drag: menu_click.Drag = .{};
        const menu: menu_click.Menu = .{ .inventory = fixture.menu, .player = fixture.players.records[0].uuid, .location = fixture.location(.crafting), .rules = fixture.rules(.crafting), .container_slots = 10, .stacks = &next, .drag = &drag, .creative = false };
        const milk: inventories.Stack = .{ .item = try fixture.items.define("minecraft:milk_bucket"), .count = 1 };
        const sugar: inventories.Stack = .{ .item = try fixture.items.define("minecraft:sugar"), .count = 1 };
        const wheat: inventories.Stack = .{ .item = try fixture.items.define("minecraft:wheat"), .count = 1 };
        next[1] = milk;
        next[2] = milk;
        next[3] = milk;
        next[4] = sugar;
        next[5] = .{ .item = try fixture.items.define("minecraft:egg"), .count = 1 };
        next[6] = sugar;
        next[7] = wheat;
        next[8] = wheat;
        next[9] = wheat;
        _ = try menu.apply(.{ .window_id = 1, .state_id = 0, .slot = 0, .button = 0, .mode = 0 });
        try std.testing.expectEqual(kind("minecraft:cake"), try fixture.items.kind(next[46].?));
        for (next[1..4]) |stack| try std.testing.expectEqual(kind("minecraft:bucket"), try fixture.items.kind(stack.?));
        for (next[4..10]) |stack| try std.testing.expect(stack == null);
        try std.testing.expect(next[0] == null);
    }
    {
        var next: [47]?inventories.Stack = @splat(null);
        var drag: menu_click.Drag = .{};
        const menu: menu_click.Menu = .{ .inventory = fixture.menu, .player = fixture.players.records[0].uuid, .location = fixture.location(.player), .rules = fixture.rules(.player), .container_slots = 0, .stacks = &next, .drag = &drag, .creative = false };
        const planks = try fixture.items.define("minecraft:oak_planks");
        next[1] = .{ .item = try fixture.items.define("minecraft:oak_log"), .count = 1 };
        for (next[9..45]) |*stack| stack.* = .{ .item = planks, .count = 64 };
        _ = try menu.apply(.{ .window_id = 0, .state_id = 0, .slot = 0, .button = 0, .mode = 1 });
        try std.testing.expectEqual(@as(u16, 1), next[1].?.count);
        next[44].?.count = 63;
        const result = try menu.apply(.{ .window_id = 0, .state_id = 0, .slot = 0, .button = 0, .mode = 1 });
        try std.testing.expect(next[1] == null);
        try std.testing.expectEqual(@as(u16, 64), next[44].?.count);
        try std.testing.expectEqual(@as(usize, 1), result.count);
        try std.testing.expectEqual(@as(u16, 3), result.drops[0].count);
        @memset(&next, null);
        next[1] = .{ .item = try fixture.items.define("minecraft:oak_log"), .count = 64 };
        const definitions_before = fixture.ownership.items.metrics.acquired.value();
        const shifted = try menu.apply(.{ .window_id = 0, .state_id = 0, .slot = 0, .button = 0, .mode = 1 });
        const definitions = fixture.ownership.items.metrics.acquired.value() - definitions_before;
        // Plain items read no definition, and the rest are read once a batch.
        try std.testing.expect(definitions < 64);
        try std.testing.expectEqual(@as(usize, 0), shifted.count);
        try std.testing.expect(next[1] == null);
        var total: u32 = 0;
        for (next[9..45]) |stack| if (stack) |value| {
            total += value.count;
        };
        try std.testing.expectEqual(@as(u32, 256), total);
    }
    {
        const first: ContainerKey = .{ .world = fixture.players.records[0].world, .position = .{ .x = 2, .y = 1, .z = 0 } };
        const second: ContainerKey = .{ .world = first.world, .position = .{ .x = 3, .y = 1, .z = 0 } };
        for ([_]ContainerKey{ first, second }) |key| {
            try std.testing.expectEqual(BlockActions.Result.applied, try blocks.actions.apply(.{ .action = .place, .player = &fixture.players.records[0], .position = key.position, .state = blocks.chests.states.of(.north) }));
        }
        const state = (try blocks.world_blocks.read(1, first.world, .{first.position}))[0];
        try std.testing.expectEqual(second.position, blocks.chests.states.partner(state, first.position).?);
        try std.testing.expect(try fixture.ownership.set(Containers.slot(first.world, first.position, 0), 0, bread));
        var replay = blocks.levels.random.*;
        try mine(blocks, &fixture.players.records[0], first.position, state);
        try std.testing.expect((try fixture.ownership.get(Containers.slot(first.world, first.position, 0))).stack == null);
        try std.testing.expectEqual(@as(u64, 0), (try fixture.ownership.get(Containers.slot(first.world, first.position, 1))).revision);
        try std.testing.expectEqual(@as(u16, 0), (try blocks.world_blocks.read(1, first.world, .{first.position}))[0]);
        try std.testing.expectEqual(blocks.chests.states.of(.north), (try blocks.world_blocks.read(1, second.world, .{second.position}))[0]);
        var drops = fixture.dropped.rows();
        const drop = (try drops.next()).?;
        try std.testing.expect((try drops.next()) == null);
        const body = (try fixture.bodies.getById(drop.id)).?;
        const value = try fixture.ownership.get(ItemEntities.slot(body));
        try std.testing.expectEqual(bread, value.stack.?);
        // Containers.dropItemStack from the level's random: where in the block, a piece of 10 to
        // 30, the new item's own push, then its throw, and every empty slot draws where too.
        const where: [3]f64 = .{ 2 + replay.nextDouble() * 0.75 + 0.125, 1 + replay.nextDouble() * 0.75, 0 + replay.nextDouble() * 0.75 + 0.125 };
        try std.testing.expect(bread.count <= replay.nextIntBounded(21) + 10);
        for (0..2) |_| _ = replay.nextDouble();
        const thrown: [3]f64 = .{ replay.triangle(0, 0.11485000171139836), replay.triangle(0.2, 0.11485000171139836), replay.triangle(0, 0.11485000171139836) };
        for (1..Containers.chest_slots) |_| for (0..3) |_| {
            _ = replay.nextDouble();
        };
        try std.testing.expectEqual(replay, blocks.levels.random.*);
        try std.testing.expectEqual(where, body.position);
        try std.testing.expectEqual(thrown, body.velocity);
        const last: ContainerKey = .{ .world = first.world, .position = .{ .x = 5, .y = 1, .z = 0 } };
        const placed = try blocks.actions.apply(.{ .action = .place, .player = &fixture.players.records[0], .position = last.position, .state = blocks.chests.states.of(.north) });
        try std.testing.expectEqual(BlockActions.Result.applied, placed);
        try std.testing.expect(try fixture.ownership.set(Containers.slot(last.world, last.position, 0), 0, bread));
        // However many drops follow, nothing is refused: the chest's bread drops with them.
        const before = fixture.dropped.count();
        try mine(blocks, &fixture.players.records[0], last.position, blocks.chests.states.of(.north));
        try std.testing.expect((try fixture.ownership.get(Containers.slot(last.world, last.position, 0))).stack == null);
        try std.testing.expectEqual(before + 1, fixture.dropped.count());
    }
}

test "shared chest clicks revalidate drag slots and preserve independent cursors" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/viewers", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
    bounded.fail_index = bounded.alloc_index;
    const key: ContainerKey = .{ .world = fixture.players.records[0].world, .position = .{ .x = 2, .y = 1, .z = 0 } };
    const chest = containers.chests.states.of(.north);
    try containers.chunks.setBlock(key.world, key.position, chest);
    const bread: inventories.Stack = .{ .item = try fixture.items.define("minecraft:bread"), .count = 17 };
    const coal: inventories.Stack = .{ .item = try fixture.items.define("minecraft:coal"), .count = 6 };
    try std.testing.expect(try fixture.ownership.set(Containers.slot(key.world, key.position, 0), 0, bread));
    fixture.players.records[1] = fixture.players.records[0];
    fixture.players.records[1].uuid = 2;
    fixture.player_states.records[1] = .{ .uuid = 2 };
    fixture.players.records[1].handle = .{ .index = 1, .generation = 1 };
    for (fixture.players.records, fixture.player_states.records) |*player, *state| {
        state.gamemode = .survival;
        player.position = .{ .x = 2, .y = 1, .z = 3 };
        player.protocol = selected[0].number;
        try std.testing.expectEqual(BlockActions.Result.applied, try containers.actions.apply(.{ .action = .use, .player = player, .position = key.position, .state = chest }));
        containers.base.views[player.handle.?.index].opened = true;
    }
    const alice = fixture.players.records[0].handle.?;
    const bob = fixture.players.records[1].handle.?;
    const alice_window = containers.base.views[0].window;
    const bob_window = containers.base.views[1].window;
    var watched: usize = 0;
    for (containers.base.watches) |entry| watched += @intFromBool(entry.users != 0);
    try std.testing.expectEqual(@as(usize, 3), watched);
    const shared = containers.base.watchOf(key.owner()).?;
    try std.testing.expectEqual(@as(usize, 2), containers.base.watches[shared].users);
    const coal_slot: inventories.Slot = .{ .owner = 1, .index = std.math.maxInt(u16) };
    const bread_slot: inventories.Slot = .{ .owner = 2, .index = std.math.maxInt(u16) };
    const stored = try fixture.ownership.get(coal_slot);
    try std.testing.expect(try fixture.ownership.set(coal_slot, stored.revision, coal));
    try containers.base.click(alice, .{ .window_id = alice_window, .state_id = 0, .slot = -999, .button = 0, .mode = 5 });
    try containers.base.click(alice, .{ .window_id = alice_window, .state_id = 0, .slot = 1, .button = 1, .mode = 5 });
    try containers.base.click(bob, .{ .window_id = bob_window, .state_id = 0, .slot = 0, .button = 0, .mode = 0 });
    try containers.base.click(bob, .{ .window_id = bob_window, .state_id = 0, .slot = 1, .button = 0, .mode = 0 });
    try containers.base.click(alice, .{ .window_id = alice_window, .state_id = 0, .slot = -999, .button = 2, .mode = 5 });
    try std.testing.expectEqual(bread, (try fixture.ownership.get(Containers.slot(key.world, key.position, 1))).stack.?);
    try std.testing.expectEqual(coal, (try fixture.ownership.get(coal_slot)).stack.?);
    try containers.base.click(bob, .{ .window_id = bob_window, .state_id = 0, .slot = 1, .button = 0, .mode = 0 });
    try containers.base.click(alice, .{ .window_id = alice_window, .state_id = 0, .slot = 1, .button = 0, .mode = 1 });
    try std.testing.expectEqual(bread, (try fixture.ownership.get(bread_slot)).stack.?);
    try std.testing.expectEqual(coal, (try fixture.ownership.get(coal_slot)).stack.?);
    try containers.base.closeWindow(.{ .index = 0, .generation = 2 }, alice_window);
    try std.testing.expect(containers.base.opened.contains(0));
    try containers.base.closeWindow(alice, alice_window);
    try std.testing.expect(!containers.base.opened.contains(0));
    try std.testing.expect(containers.base.opened.contains(1));
    try std.testing.expectEqual(@as(usize, 1), containers.base.watches[shared].users);
    try std.testing.expectEqual(coal, (try fixture.ownership.get(coal_slot)).stack.?);
    try fixture.menu.closeMenu(0);
    try std.testing.expect((try fixture.ownership.get(coal_slot)).stack == null);
    try std.testing.expectEqual(coal, (try fixture.ownership.get(.{ .owner = 1, .index = 36 })).stack.?);
    try std.testing.expectEqual(bread, (try fixture.ownership.get(bread_slot)).stack.?);
    try containers.base.closeWindow(bob, bob_window);
    try fixture.menu.closeMenu(1);
    try std.testing.expect((try fixture.ownership.get(bread_slot)).stack == null);
    try std.testing.expectEqual(bread, (try fixture.ownership.get(.{ .owner = 2, .index = 36 })).stack.?);
    for (containers.base.watches) |entry| try std.testing.expectEqual(@as(usize, 0), entry.users);

    try std.testing.expectEqual(BlockActions.Result.applied, try containers.actions.apply(.{ .action = .use, .player = &fixture.players.records[1], .position = key.position, .state = chest }));
    fixture.players.records[1].handle = null;
    try containers.base.tick();
    try std.testing.expect(!containers.base.opened.contains(1));
    try std.testing.expect(!fixture.menu.states[1].external);
    for (containers.base.watches) |entry| try std.testing.expectEqual(@as(usize, 0), entry.users);

    try std.testing.expectEqual(BlockActions.Result.applied, try containers.actions.apply(.{ .action = .use, .player = &fixture.players.records[0], .position = key.position, .state = chest }));
    var edits: [37]inventories.Edit = undefined;
    for (&edits, 9..) |*edit, index| {
        const destination: inventories.Slot = .{ .owner = 1, .index = @intCast(index) };
        const previous = try fixture.ownership.get(destination);
        edit.* = .{ .slot = destination, .revision = previous.revision, .stack = .{ .item = bread.item, .count = 64 } };
    }
    try std.testing.expect(try fixture.ownership.editMany(&edits));
    const carried = try fixture.ownership.get(coal_slot);
    try std.testing.expect(try fixture.ownership.set(coal_slot, carried.revision, coal));
    const destination = Containers.slot(key.world, key.position, 0);
    const previous = try fixture.ownership.get(destination);
    try std.testing.expect(try fixture.ownership.set(destination, previous.revision, bread));
    const before = fixture.dropped.count();
    try mine(containers, &fixture.players.records[0], key.position, chest);
    try std.testing.expect(!containers.base.opened.contains(0));
    try std.testing.expectEqual(before + 1, fixture.dropped.count());
    // With no room left in the inventory, closing drops what the cursor holds: nothing waits.
    const dropped_before = fixture.dropped.count();
    try fixture.menu.closeMenu(0);
    try std.testing.expect(!fixture.menu.states[0].close);
    try std.testing.expect((try fixture.ownership.get(coal_slot)).stack == null);
    try std.testing.expectEqual(dropped_before + 1, fixture.dropped.count());
}

/// A container mined as Mining breaks a block: its action passes, then the block goes, and what
/// it held drops as it does.
fn mine(containers: *const BlockScene, player: *const @import("players").players.Players.Player, position: chunks.Position, state: u16) !void {
    try std.testing.expectEqual(BlockActions.Result.pass, try containers.actions.apply(.{ .action = .remove, .player = player, .position = position, .state = state }));
    try containers.world_blocks.set(player.world, &.{.{ .position = position, .state = 0 }}, .{});
}

fn checkpointMenus(fixture: InventoryFixture, containers: *const BlockScene, store: *storage.Store) ![5]u64 {
    var ends: [5]u64 = undefined;
    try containers.chunks.checkpoint(try store.openSpace("chunks"));
    ends[0] = store.end;
    try containers.checkpoint();
    ends[1] = store.end;
    try fixture.bodies.checkpoint(fixture.bodies.deps.storage);
    ends[2] = store.end;
    try fixture.dropped.checkpoint(fixture.dropped.deps.storage);
    ends[3] = store.end;
    try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
    ends[4] = store.end;
    return ends;
}

const conserved_names = [_][]const u8{ "minecraft:bread", "minecraft:coal", "minecraft:oak_log", "minecraft:raw_iron", "minecraft:iron_ingot" };

fn addOwned(totals: *[conserved_names.len]u64, contents: []const inventories.Contents) !void {
    for (contents) |entry| if (entry.stack) |stack| {
        try std.testing.expect(stack.count > 0 and stack.count <= 64);
        const index = for (conserved_names, 0..) |name, index| {
            const id = item_data.defaultId(kind(name));
            if (id == stack.item) break index;
        } else return error.UnexpectedOwnedItem;
        totals[index] += stack.count;
    };
}

fn countOwned(fixture: InventoryFixture, keys: []const ContainerKey) ![conserved_names.len]u64 {
    var totals: [conserved_names.len]u64 = @splat(0);
    var slots: [56]inventories.Slot = undefined;
    var contents: [56]inventories.Contents = undefined;
    for (fixture.players.records) |player| {
        for (&slots, 0..) |*slot, index| slot.* = .{ .owner = player.uuid, .index = if (index < 46) @intCast(index) else if (index == 46) std.math.maxInt(u16) else @intCast(PlayerInventory.table_grid_first + index - 47) };
        try fixture.ownership.getMany(&slots, &contents);
        try std.testing.expect(contents[0].stack == null);
        try addOwned(&totals, &contents);
    }
    for (keys) |key| {
        for (slots[0..27], 0..) |*slot, index| slot.* = Containers.slot(key.world, key.position, @intCast(index));
        try fixture.ownership.getMany(slots[0..27], contents[0..27]);
        try addOwned(&totals, contents[0..27]);
    }
    var rows = fixture.dropped.rows();
    {
        while ((try rows.next())) |row| {
            if (!row.metadata.alive) continue;
            const body = (try fixture.bodies.getById(row.id)) orelse return error.MissingDroppedBody;
            const owned = try fixture.ownership.get(ItemEntities.slot(body));
            try std.testing.expect(owned.stack != null);
            try addOwned(&totals, &.{owned});
        }
    }
    return totals;
}

test "interrupted container saves recover a complete ownership snapshot" {
    const io = std.testing.io;
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    for ([_]@FieldType(storage.Store.Options, "io_mode"){ .standard, .uring }) |backend| {
        var directory = std.testing.tmpDir(.{});
        defer directory.cleanup();
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/ownership", .{directory.sub_path});
        var wal_buffer: [272]u8 = undefined;
        const wal_path = try std.fmt.bufPrint(&wal_buffer, "{s}.wal", .{path});
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
        defer registry.deinit();
        var image: []u8 = undefined;
        var cuts: [9]u64 = undefined;
        var furnace_key: ContainerKey = undefined;
        var chest_key: ContainerKey = undefined;
        var saved_burn: u32 = undefined;
        {
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = backend });
            defer store.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
            const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
            defer fixture.service.deinit();
            const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
            bounded.fail_index = bounded.alloc_index;
            fixture.players.records[1] = fixture.players.records[0];
            fixture.players.records[1].uuid = 2;
            fixture.player_states.records[1] = .{ .uuid = 2 };
            fixture.players.records[1].handle = .{ .index = 1, .generation = 1 };
            chest_key = .{ .world = fixture.players.records[0].world, .position = .{ .x = 2, .y = 1, .z = 0 } };
            furnace_key = .{ .world = chest_key.world, .position = .{ .x = 4, .y = 1, .z = 0 } };
            const chest = containers.chests.states.of(.north);
            try containers.chunks.setBlock(chest_key.world, chest_key.position, chest);
            try containers.chunks.setBlock(furnace_key.world, furnace_key.position, containers.furnaces.states.of(.north, false));
            for (fixture.players.records, fixture.player_states.records) |*player, *state| {
                state.gamemode = .survival;
                player.position = .{ .x = 2, .y = 1, .z = 3 };
                player.protocol = selected[0].number;
                try std.testing.expectEqual(BlockActions.Result.applied, try containers.actions.apply(.{ .action = .use, .player = player, .position = chest_key.position, .state = chest }));
                containers.base.views[player.handle.?.index].opened = true;
            }
            const bread: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[0]), .count = 17 };
            const coal: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[1]), .count = 6 };
            const log: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[2]), .count = 1 };
            const iron: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[3]), .count = 2 };
            const initial_slots = [_]inventories.Slot{
                Containers.slot(chest_key.world, chest_key.position, 0),
                Containers.slot(furnace_key.world, furnace_key.position, 0),
                Containers.slot(furnace_key.world, furnace_key.position, 1),
                .{ .owner = 1, .index = 65535 },
                .{ .owner = 1, .index = 1 },
                .{ .owner = 1, .index = PlayerInventory.table_grid_first },
            };
            const stacks = [_]inventories.Stack{ bread, iron, .{ .item = coal.item, .count = 1 }, coal, log, .{ .item = log.item, .count = 2 } };
            var edits: [initial_slots.len]inventories.Edit = undefined;
            for (initial_slots, stacks, &edits) |slot, stack, *edit| edit.* = .{ .slot = slot, .revision = (try fixture.ownership.get(slot)).revision, .stack = stack };
            try std.testing.expect(try fixture.ownership.editMany(&edits));
            try std.testing.expect(try containers.furnaces.activate(furnace_key));
            for (0..73) |_| try containers.base.tickBlockEntities();
            saved_burn = containers.furnaces.furnaceState(furnace_key.world, furnace_key.position).burn_left;
            _ = try checkpointMenus(fixture, containers, &store);
            try store.waitDurable(try store.commit(1));
            cuts[0] = store.end;
            const bob = fixture.players.records[1].handle.?;
            const window = containers.base.views[1].window;
            try containers.base.click(bob, .{ .window_id = window, .state_id = 0, .slot = 0, .button = 0, .mode = 0 });
            try containers.base.click(bob, .{ .window_id = window, .state_id = 0, .slot = -999, .button = 0, .mode = 0 });
            try containers.base.closeWindow(bob, window);
            try containers.base.closeWindow(fixture.players.records[0].handle.?, containers.base.views[0].window);
            try fixture.menu.closeMenu(0);
            try fixture.menu.closeMenu(1);
            try mine(containers, &fixture.players.records[0], chest_key.position, chest);
            for (0..127) |_| try containers.base.tickBlockEntities();
            const ends = try checkpointMenus(fixture, containers, &store);
            @memcpy(cuts[1..6], &ends);
            _ = try store.commit(2);
            cuts[6] = store.end - @sizeOf(storage.Page) / 2;
            cuts[7] = store.end - 1;
            cuts[8] = store.end;
            image = try std.testing.allocator.alloc(u8, @intCast(store.end));
            try std.testing.expectEqual(image.len, try store.wal.readPositionalAll(io, image, 0));
        }
        defer std.testing.allocator.free(image);
        for (cuts, 0..) |cut, index| {
            errdefer std.debug.print("container recovery backend={t} cut={d} bytes={d}\n", .{ backend, index, cut });
            {
                const file = try std.Io.Dir.cwd().createFile(io, wal_path, .{});
                defer file.close(io);
                try file.writePositionalAll(io, image[0..@intCast(cut)], 0);
            }
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = backend });
            defer store.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
            const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
            defer fixture.service.deinit();
            const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
            fixture.players.records[1] = fixture.players.records[0];
            fixture.players.records[1].uuid = 2;
            fixture.player_states.records[1] = .{ .uuid = 2 };
            fixture.players.records[1].handle = .{ .index = 1, .generation = 1 };
            fixture.player_states.records[0].gamemode = .survival;
            fixture.player_states.records[1].gamemode = .survival;
            bounded.fail_index = bounded.alloc_index;
            const complete = cut == image.len;
            try std.testing.expectEqual(@as(u64, if (complete) 2 else 1), store.lastTick());
            const totals = try countOwned(fixture, &.{ chest_key, furnace_key });
            try std.testing.expectEqualSlices(u64, &.{ 17, 6, 3, if (complete) 1 else 2, if (complete) 1 else 0 }, &totals);
            try std.testing.expectEqual(complete, ((try containers.world_blocks.read(1, chest_key.world, .{chest_key.position}))[0]) == 0);
            try std.testing.expectEqual(@as(usize, if (complete) 1 else 0), fixture.dropped.count());
            const counters = containers.furnaces.furnaceState(furnace_key.world, furnace_key.position);
            try std.testing.expectEqual(@as(u32, if (complete) 0 else 73), counters.cook);
            try std.testing.expectEqual(saved_burn - @as(u32, if (complete) 127 else 0), counters.burn_left);
            for (0..2) |player| {
                var slots: [47]inventories.Slot = undefined;
                var contents: [47]inventories.Contents = undefined;
                try fixture.menu.load(player, &slots, &contents);
                try std.testing.expect(contents[46].stack == null);
                for (contents[1..5]) |entry| try std.testing.expect(entry.stack == null);
            }
            const recovered = try countOwned(fixture, &.{ chest_key, furnace_key });
            try std.testing.expectEqualSlices(u64, &totals, &recovered);
        }
    }
}

test "inventory cache defaults follow player capacity and preserve explicit overrides" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/capacity", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const capacity = try InventoryCapacity.init(arena.allocator(), .{ .item_slots = 64 }, .{ .players = fixture.players });
    var deps = fixture.ownership.deps;
    deps.capacity = capacity.provide(inventories.SlotCapacity);
    const automatic = try inventories.Inventories.init(arena.allocator(), std.testing.io, .{ .format = @import("vanilla_items").item_data.format, .cache_items = 1, .max_item_bytes = 1024 }, deps);
    // Every player's menu slots, and room for item stacks.
    try std.testing.expectEqual(92 * fixture.players.config.maximum + 64, automatic.cache.entries.len);
    const explicit = try inventories.Inventories.init(arena.allocator(), std.testing.io, .{ .format = @import("vanilla_items").item_data.format, .cache_slots = 256, .cache_items = 1, .max_item_bytes = 1024 }, deps);
    try std.testing.expectEqual(@as(usize, 256), explicit.cache.entries.len);
    deps.capacity = null;
    const standalone = try inventories.Inventories.init(arena.allocator(), std.testing.io, .{ .format = @import("vanilla_items").item_data.format, .cache_items = 1, .max_item_bytes = 1024 }, deps);
    try std.testing.expectEqual(@as(usize, 256), standalone.cache.entries.len);
}

const crafting = @import("vanilla_crafting").crafting;

const ChargedRecipe = struct {
    pub const id = "test:charged";
    pub const minimum_inputs = 1;
    pub const maximum_inputs = 1;
    pub const Parameters = struct { increment: i32 };
    pub const Completion = struct { cost: u32, player: u128 };
    const Implementation = crafting.Implementation(ChargedRecipe);
    allowed_player: u128 = 1,
    expected_location: ?crafting.Location = null,
    credits: u32 = 2,
    commits: usize = 0,

    pub fn prepare(self: *ChargedRecipe, parameters: *const Parameters, context: *const crafting.Context) !?Implementation.Prepared {
        if (self.expected_location) |expected| std.debug.assert(std.meta.eql(expected, context.location));
        if (context.player != self.allowed_player) return null;
        var reserved: u32 = 0;
        var pending = Implementation.pending(self, context);
        while (pending.next()) |completion| reserved += completion.cost;
        if (reserved >= self.credits) return null;
        for (context.input, 0..) |entry, index| {
            const input = entry orelse continue;
            const data = try input.customData() orelse return null;
            const charge = try data.getInt("charge") orelse return null;
            var editor = try data.edit(context.scratch.allocator());
            try editor.setInt("charge", try std.math.add(i32, charge, parameters.increment));
            var result = try context.result(kind("minecraft:diamond"), 1);
            try result.copyComponents(input.view);
            try result.set(.custom_data, try editor.finish());
            var plan: crafting.Plan = .{ .result = result.finish() };
            plan.consume[index] = 1;
            return .{ .plan = plan, .completion = .{ .cost = 1, .player = context.player } };
        }
        return null;
    }

    pub fn validate(self: *ChargedRecipe, completions: []const Completion) bool {
        var total: u32 = 0;
        for (completions) |completion| {
            if (completion.player != self.allowed_player) return false;
            total += completion.cost;
        }
        return total <= self.credits;
    }

    pub fn complete(self: *ChargedRecipe, completions: []const Completion) void {
        std.debug.assert(self.validate(completions));
        for (completions) |completion| self.credits -= completion.cost;
        self.commits += 1;
    }
};

test "algorithmic crafting derives NBT and commits effects only with the inventory batch" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/algorithmic", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = bounded.allocator();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
    defer fixture.service.deinit();
    var owner: ChargedRecipe = .{};
    const implementation = try ChargedRecipe.Implementation.define(allocator, &owner, .{ .increment = 5 });
    const charged = try Recipes.init(allocator, .{ .definitions = .{ .recipes = &.{.{ .name = "test:charged", .type = "test:charged", .definition = .{ .algorithmic = implementation } }} } });
    const book = try RecipeBookRegistry.init(allocator, .{}, .{ .items = fixture.definitions.items });
    const content = try Crafting.init(allocator, .{}, .{ .items = fixture.definitions.items, .recipes = charged, .book = book });
    fixture.player_states.records[0].gamemode = .survival;
    fixture.menu.states[0] = .{ .generation = 1, .life = fixture.players.records[0].life, .close = false, .gamemode = .survival };
    fixture.menu.recipes = &content.table;
    fixture.menu.deps.crafting = content;
    var data: custom_data.Editor = .{ .allocator = allocator };
    try data.setInt("charge", 7);
    try data.setString("owner", "test:player");
    const item = try item_data.define(fixture.ownership, kind("minecraft:paper"), &.{.{ .key = item_data.key(.custom_data), .value = try data.finish() }});
    const input_slot: inventories.Slot = .{ .owner = 1, .index = 1 };
    try std.testing.expect(try fixture.ownership.set(input_slot, 0, .{ .item = item, .count = 3 }));
    bounded.fail_index = bounded.alloc_index;
    const allowed_player: u128 = 0x123456789abcdef0_fedcba9876543210;
    owner.allowed_player = allowed_player;
    for ([_]InventoryFixture.MenuKind{ .player, .crafting }) |menu_kind| {
        var next: [48]?inventories.Stack = @splat(null);
        next[1] = .{ .item = item, .count = 3 };
        var drag: menu_click.Drag = .{};
        var menu: menu_click.Menu = .{
            .inventory = fixture.menu,
            .player = allowed_player + 1,
            .location = fixture.location(menu_kind),
            .rules = fixture.rules(menu_kind),
            .container_slots = if (menu_kind == .player) 0 else 10,
            .stacks = next[0..if (menu_kind == .player) 47 else 48],
            .drag = &drag,
            .creative = false,
        };
        owner.expected_location = menu.location;
        try menu.refresh();
        try std.testing.expect(next[0] == null);
        menu.player = allowed_player;
        try menu.refresh();
        try std.testing.expect(next[0] != null);
        owner.allowed_player = allowed_player + 1;
        const rejected = try menu.apply(.{ .window_id = 0, .state_id = 0, .slot = 0, .button = 0, .mode = 1 });
        try std.testing.expect(next[0] == null);
        try std.testing.expectEqual(@as(u16, 3), next[1].?.count);
        try std.testing.expect(menu.stacks[menu.cursor()] == null);
        try std.testing.expectEqual(@as(usize, 0), rejected.count);
        for (next[2..]) |stack| try std.testing.expect(stack == null);
        try std.testing.expectEqual(@as(usize, 0), owner.commits);
        try std.testing.expectEqual(@as(u32, 2), owner.credits);
        owner.allowed_player = allowed_player;
    }
    owner.allowed_player = fixture.players.records[0].uuid;
    owner.expected_location = fixture.location(.player);
    var slots: [47]inventories.Slot = undefined;
    var contents: [47]inventories.Contents = undefined;
    try fixture.menu.load(0, &slots, &contents);
    var next: [47]?inventories.Stack = undefined;
    for (&next, contents) |*stack, value| stack.* = value.stack;
    var drag: menu_click.Drag = .{};
    const menu: menu_click.Menu = .{ .inventory = fixture.menu, .player = fixture.players.records[0].uuid, .location = fixture.location(.player), .rules = fixture.rules(.player), .container_slots = 0, .stacks = &next, .drag = &drag, .creative = false };
    const result = try menu.apply(.{ .window_id = 0, .state_id = 0, .slot = 0, .button = 0, .mode = 1 });
    try std.testing.expectEqual(@as(u16, 1), next[1].?.count);
    const output = next[44].?;
    try std.testing.expectEqual(@as(u16, 2), output.count);
    const lease = try fixture.ownership.acquireItem(output.item.definition);
    const view = try item_data.View.parse(lease.read());
    const derived = (try (crafting.Input{ .stack = output, .view = view }).customData()).?;
    try std.testing.expectEqual(@as(i32, 12), (try derived.getInt("charge")).?);
    try std.testing.expectEqualStrings("test:player", (try derived.getString("owner", allocator)).?);
    lease.release();
    try std.testing.expectEqual(@as(u32, 2), owner.credits);
    const batch = result.craft_batch.?;
    owner.allowed_player = 2;
    try std.testing.expect(!fixture.menu.validateCraft(batch));
    try std.testing.expectEqual(@as(u16, 3), (try fixture.ownership.get(input_slot)).stack.?.count);
    owner.allowed_player = fixture.players.records[0].uuid;
    owner.credits = 1;
    try std.testing.expect(!fixture.menu.validateCraft(batch));
    try std.testing.expectEqual(@as(u16, 3), (try fixture.ownership.get(input_slot)).stack.?.count);
    try std.testing.expectEqual(@as(usize, 0), owner.commits);
    owner.credits = 2;
    try std.testing.expect(fixture.menu.validateCraft(batch));
    try std.testing.expect(try fixture.menu.apply(0, &slots, &contents, &next, result.drops[0..result.count]));
    fixture.menu.completeCraft(batch);
    try std.testing.expectEqual(@as(u32, 0), owner.credits);
    try std.testing.expectEqual(@as(usize, 1), owner.commits);
    try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(input_slot)).stack.?.count);
    const original = try fixture.ownership.acquireItem(item.definition);
    defer original.release();
    const original_data = (try (crafting.Input{ .stack = .{ .item = item, .count = 1 }, .view = try item_data.View.parse(original.read()) }).customData()).?;
    try std.testing.expectEqual(@as(i32, 7), (try original_data.getInt("charge")).?);
}

test "recipe book placement validates real crafting table and furnace views before atomic edits" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    for (0..2) |station| {
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/book-{d}", .{ directory.sub_path, station });
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
        defer registry.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
        const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
        defer fixture.service.deinit();
        const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
        const player = &fixture.players.records[0];
        player.position = .{ .x = 0.5, .y = 2, .z = 0.5 };
        fixture.player_states.records[0].gamemode = .survival;
        const key: ContainerKey = .{ .world = player.world, .position = .{ .x = 2, .y = 1, .z = 0 } };
        const source: inventories.Slot = .{ .owner = player.uuid, .index = 9 };
        const item = try fixture.items.define(if (station == 0) "minecraft:oak_planks" else "minecraft:iron_ore");
        try std.testing.expect(try fixture.ownership.set(source, 0, .{ .item = item, .count = 12 }));
        if (station == 1) {
            const coal = try fixture.items.define("minecraft:coal");
            try std.testing.expect(try fixture.ownership.set(Containers.slot(key.world, key.position, 1), 0, .{ .item = coal, .count = 8 }));
        }
        const name = if (station == 0) "minecraft:crafting_table" else "minecraft:iron_ingot_from_smelting_iron_ore";
        const recipe = for (fixture.definitions.book.table.book) |*entry| {
            if (std.mem.eql(u8, name, entry.name)) break entry;
        } else unreachable;
        containers.base.views[0] = .{
            .opened = true,
            .generation = 1,
            .life = player.life,
            .key = key,
            .owners = .{ key.owner(), 0 },
            .kind = if (station == 0) containers.crafting_tables.kind else containers.furnaces.kind,
            .container_slots = if (station == 0) 10 else 3,
            .window = 4,
        };
        bounded.fail_index = bounded.alloc_index;
        try std.testing.expectEqual(recipe_placement.Result.blocked, try containers.base.placeRecipe(player.handle.?, 3, &fixture.definitions.book.table, recipe, true));
        try std.testing.expectEqual(@as(u16, 12), (try fixture.ownership.get(source)).stack.?.count);
        player.position.x = 100;
        try std.testing.expectEqual(recipe_placement.Result.blocked, try containers.base.placeRecipe(player.handle.?, 4, &fixture.definitions.book.table, recipe, true));
        try std.testing.expectEqual(@as(u16, 12), (try fixture.ownership.get(source)).stack.?.count);
        player.position.x = 0.5;
        try std.testing.expectEqual(recipe_placement.Result.placed, try containers.base.placeRecipe(player.handle.?, 4, &fixture.definitions.book.table, recipe, true));
        try std.testing.expect((try fixture.ownership.get(source)).stack == null);
        if (station == 0) {
            for ([_]u16{ 0, 1, 3, 4 }) |index| {
                const stack = (try fixture.ownership.get(.{ .owner = player.uuid, .index = PlayerInventory.table_grid_first + index })).stack.?;
                try std.testing.expectEqual(item, stack.item);
                try std.testing.expectEqual(@as(u16, 3), stack.count);
            }
        } else {
            const stack = (try fixture.ownership.get(Containers.slot(key.world, key.position, 0))).stack.?;
            try std.testing.expectEqual(item, stack.item);
            try std.testing.expectEqual(@as(u16, 12), stack.count);
            try std.testing.expectEqual(@as(u16, 8), (try fixture.ownership.get(Containers.slot(key.world, key.position, 1))).stack.?.count);
            try std.testing.expectEqual(@as(usize, 1), containers.base.active_count);
        }
    }
}

test "component smelting preserves identity stack limits and blocked inventories across durable restart" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/component-furnace", .{directory.sub_path});
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    for (0..3) |phase| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
        defer fixture.service.deinit();
        var data: custom_data.Editor = .{ .allocator = allocator };
        try data.setInt("charge", 7);
        const components = [_]item_data.Component{
            .{ .key = item_data.key(.custom_data), .value = try data.finish() },
            .{ .key = item_data.key(.max_stack_size), .value = &.{3} },
        };
        _ = try provider.register(fixture.definitions, allocator, .{ .recipes = &.{.{
            .name = "minecraft:iron_ingot_from_smelting_raw_iron",
            .type = "minecraft:smelting",
            .definition = .{ .cooking = .{
                .input = .{ .item = "minecraft:raw_iron" },
                .result = .{ .item = "minecraft:iron_ingot", .count = 2, .components = &components },
                .ticks = 3,
            } },
        }} }, null);
        const installed = fixture.kinds.furnaces.table.recipes.ptr;
        try std.testing.expectError(error.InvalidRecipeResult, provider.register(fixture.definitions, allocator, .{ .recipes = &.{.{
            .name = "test:oversized_smelting",
            .type = "minecraft:smelting",
            .definition = .{ .cooking = .{
                .input = .{ .item = "minecraft:raw_iron" },
                .result = .{ .item = "minecraft:iron_ingot", .count = 4, .components = &components },
            } },
        }} }, null));
        try std.testing.expectEqual(installed, fixture.kinds.furnaces.table.recipes.ptr);
        const containers = try blockContainers(allocator, &store, &registry, fixture);
        const recipe = fixture.kinds.furnaces.table.recipes[kind("minecraft:raw_iron")].?;
        try std.testing.expectEqual(@as(u16, 3), recipe.stack_limit);
        // A custom result has its id from the store, as it is defined.
        try std.testing.expect(recipe.item_id == null);
        const custom = try item_data.define(fixture.ownership, kind("minecraft:iron_ingot"), &components);
        const plain = item_data.defaultId(kind("minecraft:iron_ingot"));
        try std.testing.expect(custom != plain);
        var keys: [5]ContainerKey = undefined;
        for (&keys, 0..) |*key, index| key.* = .{ .world = fixture.players.records[0].world, .position = .{ .x = @intCast(index + 2), .y = 1, .z = 0 } };
        if (phase == 0) {
            const raw = try fixture.items.define("minecraft:raw_iron");
            const coal = try fixture.items.define("minecraft:coal");
            try std.testing.expectEqual(custom, try item_data.define(fixture.ownership, kind("minecraft:iron_ingot"), &components));
            try std.testing.expectEqual(plain, try fixture.items.define("minecraft:iron_ingot"));
            var different_data: custom_data.Editor = .{ .allocator = allocator };
            try different_data.setInt("charge", 8);
            var different_components = components;
            different_components[0].value = try different_data.finish();
            const different = try item_data.define(fixture.ownership, kind("minecraft:iron_ingot"), &different_components);
            const outputs: [5]?inventories.Stack = .{
                null,
                .{ .item = custom, .count = 1 },
                .{ .item = plain, .count = 1 },
                .{ .item = different, .count = 1 },
                .{ .item = custom, .count = 3 },
            };
            const inputs = [_]u16{ 3, 2, 1, 1, 1 };
            var edits: [15]inventories.Edit = undefined;
            for (keys, outputs, inputs, 0..) |key, output, input, index| {
                try containers.chunks.setBlock(key.world, key.position, containers.furnaces.states.of(.north, false));
                edits[index * 3] = .{ .slot = Containers.slot(key.world, key.position, 0), .revision = 0, .stack = .{ .item = raw, .count = input } };
                edits[index * 3 + 1] = .{ .slot = Containers.slot(key.world, key.position, 1), .revision = 0, .stack = .{ .item = coal, .count = 1 } };
                edits[index * 3 + 2] = .{ .slot = Containers.slot(key.world, key.position, 2), .revision = 0, .stack = output };
            }
            try std.testing.expect(try fixture.ownership.editMany(&edits));
            for (keys) |key| try std.testing.expect(try containers.furnaces.activate(key));
        }
        bounded.fail_index = bounded.alloc_index;
        if (phase == 0) {
            try containers.base.tickBlockEntities();
            for (keys[0..2]) |key| try std.testing.expectEqual(@as(u32, 1), containers.furnaces.furnaceState(key.world, key.position).cook);
        } else {
            if (phase == 1) {
                for (keys[0..2]) |key| try std.testing.expectEqual(@as(u32, 1), containers.furnaces.furnaceState(key.world, key.position).cook);
                for (0..10) |_| try containers.base.tickBlockEntities();
            }
            for (keys[0..2], 0..) |key, index| {
                const output = (try fixture.ownership.get(Containers.slot(key.world, key.position, 2))).stack.?;
                try std.testing.expectEqual(custom, output.item);
                try std.testing.expectEqual(@as(u16, @intCast(2 + index)), output.count);
                try std.testing.expectEqual(@as(u16, @intCast(2 - index)), (try fixture.ownership.get(Containers.slot(key.world, key.position, 0))).stack.?.count);
                const prepared = try fixture.items.acquire(output);
                defer prepared.release();
                const saved = try custom_data.Compound.init(prepared.view.value(.custom_data).?);
                try std.testing.expectEqual(@as(?i32, 7), try saved.getInt("charge"));
            }
        }
        for (keys[2..], 0..) |key, index| {
            try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(Containers.slot(key.world, key.position, 0))).stack.?.count);
            try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(Containers.slot(key.world, key.position, 1))).stack.?.count);
            const output = (try fixture.ownership.get(Containers.slot(key.world, key.position, 2))).stack.?;
            try std.testing.expectEqual(@as(u16, if (index == 2) 3 else 1), output.count);
            if (index == 0) try std.testing.expectEqual(plain, output.item);
            if (index == 1) {
                const prepared = try fixture.items.acquire(output);
                defer prepared.release();
                const saved = try custom_data.Compound.init(prepared.view.value(.custom_data).?);
                try std.testing.expectEqual(@as(?i32, 8), try saved.getInt("charge"));
            }
            try std.testing.expectEqual(@as(u32, 0), containers.furnaces.furnaceState(key.world, key.position).burn_left);
        }
        if (phase < 2) {
            try containers.checkpoint();
            try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
            try containers.chunks.checkpoint(try store.openSpace("chunks"));
            try store.waitDurable(try store.commit(phase + 1));
        }
    }
}

test "furnace mechanics use configured fuels remainders and completion rules" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const cooking_ticks = 2;
    for ([_]bool{ false, true }) |disable_conversion| {
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/configured-furnace-{d}", .{ directory.sub_path, @intFromBool(disable_conversion) });
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
        defer registry.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
        defer fixture.service.deinit();
        const conversions = [_]FuelConversionDefinition{
            .{ .input = "minecraft:dirt", .fuel = "minecraft:glass_bottle", .result = "minecraft:emerald" },
            .{ .input = "minecraft:wet_sponge", .fuel = "minecraft:bucket", .result = null },
        };
        try fixture.kinds.furnaces.addDefinitions(.{ .fuels = &.{.{ .input = .{ .item = "minecraft:charcoal" }, .ticks = cooking_ticks }}, .fuel_conversions = conversions[0..if (disable_conversion) 2 else 1] });
        _ = try provider.register(fixture.definitions, allocator, .{
            .remainders = &.{.{ .input = .{ .item = "minecraft:charcoal" }, .item = "minecraft:glass_bottle" }},
            .recipes = &.{
                .{ .name = "aaa:dirt", .type = "minecraft:smelting", .definition = .{ .cooking = .{ .input = .{ .item = "minecraft:dirt" }, .result = .{ .item = "minecraft:diamond" }, .ticks = cooking_ticks } } },
                .{ .name = "aaa:sponge", .type = "minecraft:smelting", .definition = .{ .cooking = .{ .input = .{ .item = "minecraft:wet_sponge" }, .result = .{ .item = "minecraft:sponge" }, .ticks = cooking_ticks } } },
            },
        }, null);
        const containers = try blockContainers(allocator, &store, &registry, fixture);
        const keys = [_]ContainerKey{
            .{ .world = fixture.players.records[0].world, .position = .{ .x = 2, .y = 1, .z = 0 } },
            .{ .world = fixture.players.records[0].world, .position = .{ .x = 3, .y = 1, .z = 0 } },
        };
        const inputs = [_][]const u8{ "minecraft:dirt", "minecraft:wet_sponge" };
        const fuels = [_][]const u8{ "minecraft:charcoal", "minecraft:lava_bucket" };
        var edits: [4]inventories.Edit = undefined;
        for (keys, inputs, fuels, 0..) |key, input, fuel_name, index| {
            try containers.chunks.setBlock(key.world, key.position, containers.furnaces.states.of(.north, false));
            edits[index * 2] = .{ .slot = Containers.slot(key.world, key.position, 0), .revision = 0, .stack = .{ .item = try fixture.items.define(input), .count = if (index == 0) 2 else 1 } };
            edits[index * 2 + 1] = .{ .slot = Containers.slot(key.world, key.position, 1), .revision = 0, .stack = .{ .item = try fixture.items.define(fuel_name), .count = 1 } };
        }
        try std.testing.expect(try fixture.ownership.editMany(&edits));
        for (keys) |key| try std.testing.expect(try containers.furnaces.activate(key));
        bounded.fail_index = bounded.alloc_index;
        for (0..cooking_ticks * 2) |_| try containers.base.tickBlockEntities();
        const custom_fuel = (try fixture.ownership.get(Containers.slot(keys[0].world, keys[0].position, 1))).stack.?;
        try std.testing.expectEqual(kind("minecraft:emerald"), try fixture.items.kind(custom_fuel));
        try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(Containers.slot(keys[0].world, keys[0].position, 0))).stack.?.count);
        const custom_output = (try fixture.ownership.get(Containers.slot(keys[0].world, keys[0].position, 2))).stack.?;
        try std.testing.expectEqual(kind("minecraft:diamond"), try fixture.items.kind(custom_output));
        try std.testing.expectEqual(@as(u16, 1), custom_output.count);
        try std.testing.expectEqual(@as(u32, 0), containers.furnaces.furnaceState(keys[0].world, keys[0].position).burn_left);
        const sponge_fuel = (try fixture.ownership.get(Containers.slot(keys[1].world, keys[1].position, 1))).stack.?;
        try std.testing.expectEqual(if (disable_conversion) kind("minecraft:bucket") else kind("minecraft:water_bucket"), try fixture.items.kind(sponge_fuel));
        const sponge_output = (try fixture.ownership.get(Containers.slot(keys[1].world, keys[1].position, 2))).stack.?;
        try std.testing.expectEqual(kind("minecraft:sponge"), try fixture.items.kind(sponge_output));
    }
}

const ContextualFuel = struct {
    pub const Parameters = struct { label: []const u8, player: u128, x: i32 };

    pub fn prepare(_: *ContextualFuel, parameters: *const Parameters, context: *const fuel.Context) !?fuel.Plan {
        if (!std.mem.eql(u8, parameters.label, "owned")) return error.BorrowedFuelParameters;
        if (context.location.position.x != parameters.x) return null;
        const data = try context.fuel.customData() orelse return null;
        if ((try data.getInt("charge") orelse return null) != 7) return null;
        const properties: fuel.Properties = .{ .ticks = 2, .slot_limit = 4 };
        if (context.phase != .burn and context.player != parameters.player) return null;
        if (context.phase == .admission) return .{ .properties = properties };
        var editor = try data.edit(context.scratch.allocator());
        var text: [32]u8 = undefined;
        const identity = try std.fmt.bufPrint(&text, "{x:0>32}", .{parameters.player});
        if (context.phase == .insertion) {
            try editor.setString("actor", identity);
        } else {
            if (context.player != null) return error.InventedFuelActor;
            const source = context.input orelse return error.MissingFuelInput;
            if (source.view.kind != kind("minecraft:dirt")) return error.WrongFuelInput;
            const saved = try data.getString("actor", context.scratch.allocator()) orelse return null;
            if (!std.mem.eql(u8, saved, identity)) return null;
            try editor.setInt("charge", 12);
        }
        var replacement = try context.result(if (context.phase == .insertion) context.fuel.view.kind else kind("minecraft:diamond"), context.fuel.stack.count);
        try replacement.copyComponents(context.fuel.view);
        try replacement.set(.custom_data, try editor.finish());
        return .{ .properties = properties, .replacement = .{ .stack = replacement.finish() } };
    }
};

test "fuel callbacks receive actor position and NBT and preserve plugin provenance across restart" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/callback-fuel", .{directory.sub_path});
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    for (0..2) |pass| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
        defer fixture.service.deinit();
        var policy: ContextualFuel = .{};
        var label = "owned".*;
        try fixture.kinds.furnaces.addDefinitions(.{
            .fuels = &.{.{ .input = .{ .item = "minecraft:paper" }, .callback = try fuel.Handler(ContextualFuel, ContextualFuel.Parameters, ContextualFuel.prepare).define(allocator, &policy, .{ .label = &label, .player = 1, .x = 2 }) }},
        });
        try fixture.definitions.recipes.addRecipes(&.{.{ .name = "test:fuel_input", .type = "minecraft:smelting", .definition = .{ .cooking = .{ .input = .{ .item = "minecraft:dirt" }, .result = .{ .item = "minecraft:iron_ingot" }, .ticks = 2 } } }});
        @memset(&label, 'x');
        const containers = try blockContainers(allocator, &store, &registry, fixture);
        const player = &fixture.players.records[0];
        player.protocol = selected[0].number;
        player.position = .{ .x = 2, .y = 1, .z = 3 };
        fixture.player_states.records[0].gamemode = .survival;
        const key: ContainerKey = .{ .world = player.world, .position = .{ .x = 2, .y = 1, .z = 0 } };
        bounded.fail_index = bounded.alloc_index;
        if (pass == 0) {
            const nbt = &[_]u8{ 10, 3, 0, 6, 'c', 'h', 'a', 'r', 'g', 'e', 0, 0, 0, 7, 0 };
            const item = try item_data.define(fixture.ownership, kind("minecraft:paper"), &.{.{ .key = item_data.key(.custom_data), .value = nbt }});
            var wrong = nbt.*;
            wrong[wrong.len - 2] = 6;
            const wrong_item = try item_data.define(fixture.ownership, kind("minecraft:paper"), &.{.{ .key = item_data.key(.custom_data), .value = &wrong }});
            for (0..4) |attempt| {
                var stacks: [41]?inventories.Stack = @splat(null);
                stacks[3] = .{ .item = if (attempt == 2) wrong_item else item, .count = 1 };
                var drag: menu_click.Drag = .{};
                const menu: menu_click.Menu = .{
                    .inventory = fixture.menu,
                    .player = if (attempt == 1) 2 else 1,
                    .location = .{ .block = .{ .world = key.world, .position = .{ .x = if (attempt == 3) 3 else 2, .y = 1, .z = 0 } } },
                    .rules = fixture.rules(.furnace),
                    .container_slots = 3,
                    .stacks = &stacks,
                    .drag = &drag,
                    .creative = false,
                };
                _ = try menu.apply(.{ .window_id = 1, .state_id = 0, .slot = 3, .button = 0, .mode = 1 });
                try std.testing.expectEqual(attempt == 0, stacks[1] != null);
                var remaining: u16 = 0;
                for (stacks[3..39]) |stack| if (stack) |value| {
                    try std.testing.expectEqual(if (attempt == 2) wrong_item else item, value.item);
                    remaining += value.count;
                };
                try std.testing.expectEqual(@as(u16, @intFromBool(attempt != 0)), remaining);
            }
            try containers.chunks.setBlock(key.world, key.position, containers.furnaces.states.of(.north, false));
            try std.testing.expect(try fixture.ownership.set(.{ .owner = player.uuid, .index = 9 }, 0, .{ .item = item, .count = 1 }));
            try std.testing.expect(try fixture.ownership.set(Containers.slot(key.world, key.position, 0), 0, .{ .item = try fixture.items.define("minecraft:dirt"), .count = 2 }));
            try std.testing.expectEqual(BlockActions.Result.applied, try containers.actions.apply(.{ .action = .use, .player = player, .position = key.position, .state = containers.furnaces.states.of(.north, false) }));
            containers.base.views[0].opened = true;
            try containers.base.click(player.handle.?, .{ .window_id = containers.base.views[0].window, .state_id = 0, .slot = 3, .button = 0, .mode = 1 });
            try std.testing.expect((try fixture.ownership.get(.{ .owner = player.uuid, .index = 9 })).stack == null);
            try std.testing.expectEqual(@as(usize, 1), containers.base.active_count);
            const stamped = (try fixture.ownership.get(Containers.slot(key.world, key.position, 1))).stack.?;
            try std.testing.expect(stamped.item != item);
            try containers.checkpoint();
            try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
            try containers.chunks.checkpoint(try store.openSpace("chunks"));
            try store.waitDurable(try store.commit(1));
        } else {
            player.uuid = 2;
            for (0..2) |_| try containers.base.tickBlockEntities();
            try std.testing.expectEqual(@as(u32, 2), containers.furnaces.furnaceState(key.world, key.position).burn_total);
            const output = (try fixture.ownership.get(Containers.slot(key.world, key.position, 2))).stack.?;
            try std.testing.expectEqual(kind("minecraft:iron_ingot"), try fixture.items.kind(output));
            const transformed = (try fixture.ownership.get(Containers.slot(key.world, key.position, 1))).stack.?;
            const pinned = try fixture.items.acquire(transformed);
            defer pinned.release();
            try std.testing.expectEqual(kind("minecraft:diamond"), pinned.view.kind);
            const data = try custom_data.Compound.init(pinned.view.value(.custom_data).?);
            try std.testing.expectEqual(@as(?i32, 12), try data.getInt("charge"));
            var bytes: [64]u8 = undefined;
            var scratch = std.heap.FixedBufferAllocator.init(&bytes);
            try std.testing.expectEqualStrings("00000000000000000000000000000001", (try data.getString("actor", scratch.allocator())).?);
        }
    }
}

test "items drift with water currents and float in water and lava, as vanilla's do" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/item-currents", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
    const terrain = containers.chunks;
    const physics = containers.experience.deps.physics;
    const world = fixture.players.records[0].world;
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    // A source walled on three sides and flowing east into water four levels down.
    try terrain.setBlock(world, .{ .x = 4, .y = 8, .z = 4 }, @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?));
    for ([_]chunks.Position{ .{ .x = 3, .y = 8, .z = 4 }, .{ .x = 4, .y = 8, .z = 3 }, .{ .x = 4, .y = 8, .z = 5 } }) |position| try terrain.setBlock(world, position, stone);
    try terrain.setBlock(world, .{ .x = 5, .y = 8, .z = 4 }, @intCast(game_data.registry.blockStateId("minecraft:water[level=4]").?));
    try terrain.setBlock(world, .{ .x = 10, .y = 8, .z = 4 }, @intCast(game_data.registry.blockStateId("minecraft:lava[level=0]").?));
    const window = physics.level(world);
    const resting: entities.State = .{ .uuid = 1, .kind = 1, .world = world, .position = .{ 4.5, 8, 4.5 }, .velocity = .{ 0, 0, 0 } };
    // 26.2's drag, ItemEntity.tick's getAirDrag, across and down alike.
    const drag: f64 = @as(f32, 0.98);
    const lift: f64 = @as(f32, 5.0e-4);

    // Pushed east at the current's strength, then afloat: slowed across and lifted.
    const drifting = try physics.step(&window, 1, 1, resting, false, false);
    try std.testing.expectEqual(0.014 * @as(f64, @as(f32, 0.99)) * drag, drifting.body.velocity[0]);
    try std.testing.expectEqual(lift * drag, drifting.body.velocity[1]);
    try std.testing.expectEqual(@as(f64, 0), drifting.body.velocity[2]);
    try std.testing.expect(drifting.body.position[0] > resting.position[0]);

    // Still lava pushes nothing but floats an item as water does.
    var in_lava = resting;
    in_lava.position = .{ 10.5, 8, 4.5 };
    const floating = try physics.step(&window, 1, 1, in_lava, false, false);
    try std.testing.expectEqual(@as([3]f64, .{ 0, lift * drag, 0 }), floating.body.velocity);

    // Out of any fluid it falls.
    var dry = resting;
    dry.position = .{ 20.5, 8, 4.5 };
    const falling = try physics.step(&window, 1, 1, dry, false, false);
    try std.testing.expectEqual(@as([3]f64, .{ 0, -0.04 * drag, 0 }), falling.body.velocity);
}

var live_orbs: [256]u64 = undefined;

fn liveOrbs(experience: *Experience) ![]u64 {
    return experience.live(&live_orbs);
}

/// An orb as it stands; one gone is forgotten at the end of the tick it went, and reads as gone.
fn orbOf(experience: *Experience, entity: u64) !Experience.Orb {
    const found = (try experience.get(entity)) orelse return .{ .alive = false };
    return found.orb;
}

fn bodyOf(experience: *Experience, entity: u64) !@import("entities").State {
    return ((try experience.get(entity)) orelse return error.UnknownExperienceOrb).body orelse error.OrbGone;
}

fn setOrb(experience: *Experience, entity: u64, comptime field: []const u8, value: anytype) !void {
    var orb = try orbOf(experience, entity);
    @field(orb, field) = value;
    try experience.put(entity, orb, null);
}

fn setBody(experience: *Experience, entity: u64, comptime field: []const u8, value: anytype) !void {
    var body = try bodyOf(experience, entity);
    @field(body, field) = value;
    try experience.put(entity, try orbOf(experience, entity), body);
}

test "a candle that loses its support drops what stood in it and leaves the water it held" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/candles", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
    const world_blocks = containers.world_blocks;
    const loot = try BlockLoot.init(arena.allocator(), .{}, .{
        .loot = fixture.definitions.loot,
        .mining = fixture.definitions.mining,
        .levels = containers.levels,
        .world_blocks = world_blocks,
        .inventories = fixture.ownership,
        .items = fixture.items,
        .dropped = fixture.dropped,
        .experience = containers.experience,
    });
    _ = try Candles.init(arena.allocator(), .{ .actions = containers.actions, .world_blocks = world_blocks, .players = fixture.players, .player_states = fixture.player_states, .loot = loot, .block_definitions = fixture.definitions.blocks, .hits = try Hits.init(arena.allocator(), .{}) });
    // The break is seen.
    for (fixture.players.records) |*record| record.protocol = selected[0].number;
    const world = fixture.players.records[0].world;
    const at: chunks.Position = .{ .x = 0, .y = 9, .z = 0 };
    const below: chunks.Position = .{ .x = 0, .y = 8, .z = 0 };
    try containers.chunks.setBlock(world, below, game_data.registry.block_stone_default_state);
    try containers.chunks.setBlock(world, at, @intCast(game_data.registry.blockStateId("minecraft:blue_candle[candles=3,lit=false,waterlogged=true]").?));
    try world_blocks.set(world, &.{.{ .position = below, .state = 0 }}, .{});
    try std.testing.expectEqual(@as(u16, @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?)), (try world_blocks.read(1, world, .{at}))[0]);
    const dropped = fixture.dropped;
    try std.testing.expectEqual(@as(usize, 1), dropped.count());
    var rows = dropped.rows();
    const row = (try rows.next()).?;
    const body = (try dropped.deps.entities.getById(row.id)).?;
    const stack = (try fixture.ownership.get(ItemEntities.slot(body))).stack.?;
    try std.testing.expectEqual(@as(u16, 3), stack.count);
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:blue_candle").?)), try fixture.items.kind(stack));
}

test "signs that lose their hold drop themselves and leave their water, and wall hanging signs never do" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/signs", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
    const world_blocks = containers.world_blocks;
    const loot = try BlockLoot.init(arena.allocator(), .{}, .{
        .loot = fixture.definitions.loot,
        .mining = fixture.definitions.mining,
        .levels = containers.levels,
        .world_blocks = world_blocks,
        .inventories = fixture.ownership,
        .items = fixture.items,
        .dropped = fixture.dropped,
        .experience = containers.experience,
    });
    // Without input, block changes, held items, attributes or commands: no sign here is used.
    _ = try SignEntities.init(arena.allocator(), .{ .blocks = fixture.definitions.blocks });
    _ = try Signs.init(arena.allocator(), .{ .actions = containers.actions, .world_blocks = world_blocks, .players = fixture.players, .player_states = fixture.player_states, .loot = loot, .input = fixture.input, .blocks = undefined, .held_items = undefined, .items = fixture.items, .attributes = undefined, .commands = undefined });
    for (fixture.players.records) |*record| record.protocol = selected[0].number;
    const world = fixture.players.records[0].world;
    const terrain = containers.chunks;
    const id = struct {
        fn of(name: []const u8) u16 {
            return @intCast(game_data.registry.blockStateId(name).?);
        }
    }.of;
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    const Case = struct { sign: []const u8, holder: chunks.Position, left: []const u8, drops: usize };
    const at: chunks.Position = .{ .x = 0, .y = 9, .z = 0 };
    const cases = [_]Case{
        .{ .sign = "minecraft:oak_sign[rotation=3,waterlogged=true]", .holder = .{ .x = 0, .y = 8, .z = 0 }, .left = "minecraft:water[level=0]", .drops = 1 },
        // A wall sign facing south holds to the block north of it.
        .{ .sign = "minecraft:birch_wall_sign[facing=south,waterlogged=false]", .holder = .{ .x = 0, .y = 9, .z = -1 }, .left = "minecraft:air", .drops = 2 },
        .{ .sign = "minecraft:crimson_hanging_sign[attached=true,rotation=0,waterlogged=false]", .holder = .{ .x = 0, .y = 10, .z = 0 }, .left = "minecraft:air", .drops = 3 },
        .{ .sign = "minecraft:oak_wall_hanging_sign[facing=north,waterlogged=false]", .holder = .{ .x = -1, .y = 9, .z = 0 }, .left = "minecraft:oak_wall_hanging_sign[facing=north,waterlogged=false]", .drops = 3 },
    };
    for (cases) |case| {
        try terrain.setBlock(world, case.holder, stone);
        try terrain.setBlock(world, at, id(case.sign));
        try world_blocks.set(world, &.{.{ .position = case.holder, .state = 0 }}, .{});
        try std.testing.expectEqualStrings(case.left, game_data.registry.blockStateName((try world_blocks.read(1, world, .{at}))[0]).?);
        try std.testing.expectEqual(case.drops, fixture.dropped.count());
    }
    var rows = fixture.dropped.rows();
    var names: [3][]const u8 = undefined;
    for (&names) |*name| {
        const row = (try rows.next()).?;
        const body = (try fixture.dropped.deps.entities.getById(row.id)).?;
        const stack = (try fixture.ownership.get(ItemEntities.slot(body))).stack.?;
        name.* = game_data.registry.item_names[try fixture.items.kind(stack)];
    }
    // Wall signs drop the sign that placed them.
    std.mem.sort([]const u8, &names, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    try std.testing.expectEqualStrings("minecraft:birch_sign", names[0]);
    try std.testing.expectEqualStrings("minecraft:crimson_hanging_sign", names[1]);
    try std.testing.expectEqualStrings("minecraft:oak_sign", names[2]);
}

test "a candle on an uneaten cake makes a candle cake, put out by hand on its candle, dropping it when bitten or off its floor" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/candle-cakes", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(allocator, &store, &registry, fixture);
    const world_blocks = containers.world_blocks;
    const actions = containers.actions;
    const loot = try BlockLoot.init(allocator, .{}, .{
        .loot = fixture.definitions.loot,
        .mining = fixture.definitions.mining,
        .levels = containers.levels,
        .world_blocks = world_blocks,
        .inventories = fixture.ownership,
        .items = fixture.items,
        .dropped = fixture.dropped,
        .experience = containers.experience,
    });
    _ = try Cake.init(allocator, .{
        .player_states = fixture.player_states,
        .hits = try Hits.init(allocator, .{}),
        .actions = actions,
        .world_blocks = world_blocks,
        .players = fixture.players,
        .items = fixture.items,
        .loot = loot,
        .held_items = try HeldItems.init(allocator, .{}, .{
            .player_states = fixture.player_states,
            .inventories = fixture.ownership,
            .durability = try Durability.init(allocator, .{ .items = fixture.items, .inventories = fixture.ownership, .enchantments = fixture.definitions.enchantments }),
            .menus = fixture.menu,
            .levels = containers.levels,
        }),
    });
    // Candles and cakes are heard and seen.
    for (fixture.players.records) |*record| record.protocol = selected[0].number;
    const player = &fixture.players.records[0];
    const world = player.world;
    const state = fixture.player_states.of(player);
    state.gamemode = .survival;
    state.food.level = 10;
    const at: chunks.Position = .{ .x = 0, .y = 9, .z = 0 };
    const below: chunks.Position = .{ .x = 0, .y = 8, .z = 0 };
    try containers.chunks.setBlock(world, below, game_data.registry.block_stone_default_state);
    const id = struct {
        fn of(name: []const u8) u16 {
            return @intCast(game_data.registry.blockStateId(name).?);
        }
    }.of;
    const use: BlockUse = .{ .actions = actions, .world_blocks = world_blocks, .player = player };
    const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
    try std.testing.expect(try fixture.ownership.set(slot, (try fixture.ownership.get(slot)).revision, .{ .item = try fixture.items.define("minecraft:red_candle"), .count = 2 }));

    // A bitten cake takes no candle: the main hand gives way to a bite.
    try containers.chunks.setBlock(world, at, id("minecraft:cake[bites=1]"));
    try std.testing.expectEqual(id("minecraft:cake[bites=2]"), try use.on(at, 0, 0.5, (try fixture.ownership.get(slot)).stack));
    try std.testing.expectEqual(@as(u16, 2), ((try fixture.ownership.get(slot)).stack).?.count);
    // An uneaten one does, and the candle in hand is used up.
    try containers.chunks.setBlock(world, at, id("minecraft:cake[bites=0]"));
    try std.testing.expectEqual(id("minecraft:red_candle_cake[lit=false]"), try use.on(at, 0, 0.5, (try fixture.ownership.get(slot)).stack));
    try std.testing.expectEqual(@as(u16, 1), ((try fixture.ownership.get(slot)).stack).?.count);

    // A fire starter is left to its own use.
    try world_blocks.set(world, &.{.{ .position = at, .state = id("minecraft:red_candle_cake[lit=true]") }}, .{});
    const flint: inventories.Stack = .{ .item = try fixture.items.define("minecraft:flint_and_steel"), .count = 1 };
    try std.testing.expectEqual(id("minecraft:red_candle_cake[lit=true]"), try use.on(at, 0, 0.7, flint));
    // An empty hand on the candle puts it out. Below the candle, it bites, and the candle drops.
    try std.testing.expectEqual(id("minecraft:red_candle_cake[lit=false]"), try use.on(at, 1, 0.7, null));
    try std.testing.expectEqual(@as(usize, 0), fixture.dropped.count());
    try std.testing.expectEqual(id("minecraft:cake[bites=1]"), try use.on(at, 0, 0.3, null));
    try std.testing.expectEqual(@as(i32, 14), state.food.level);
    try std.testing.expectEqual(@as(usize, 1), fixture.dropped.count());

    // Off its floor, a candle cake goes and drops its candle, a cake only goes.
    try world_blocks.set(world, &.{.{ .position = at, .state = id("minecraft:candle_cake[lit=false]") }}, .{});
    try world_blocks.set(world, &.{.{ .position = below, .state = 0 }}, .{});
    try std.testing.expectEqual(@as(u16, 0), (try world_blocks.read(1, world, .{at}))[0]);
    try std.testing.expectEqual(@as(usize, 2), fixture.dropped.count());
    try world_blocks.set(world, &.{ .{ .position = below, .state = game_data.registry.block_stone_default_state }, .{ .position = at, .state = id("minecraft:cake[bites=0]") } }, .{});
    try world_blocks.set(world, &.{.{ .position = below, .state = 0 }}, .{});
    try std.testing.expectEqual(@as(u16, 0), (try world_blocks.read(1, world, .{at}))[0]);
    try std.testing.expectEqual(@as(usize, 2), fixture.dropped.count());
}

/// A player using a block from a hand, holding a stack, as BlockActions sees it.
const BlockUse = struct {
    actions: *BlockActions,
    world_blocks: *@import("world_blocks").WorldBlocks,
    player: *@import("players").players.Players.Player,

    /// The player uses the block at `at` with a hand, at a height in it, holding `held`, and the
    /// block there after.
    fn on(self: BlockUse, position: chunks.Position, hand: i32, height: f32, held: ?inventories.Stack) !u16 {
        _ = try self.apply(position, hand, height, held);
        return (try self.world_blocks.read(1, self.player.world, .{position}))[0];
    }

    /// What the block made of the use.
    fn apply(self: BlockUse, position: chunks.Position, hand: i32, height: f32, held: ?inventories.Stack) !BlockActions.Result {
        const before = (try self.world_blocks.read(1, self.player.world, .{position}))[0];
        return self.actions.apply(.{ .action = .use, .player = self.player, .position = position, .state = before, .held = held, .hit = .{
            .hand = hand,
            .position = .{ .x = position.x, .y = position.y, .z = position.z },
            .face = 1,
            .cursor = .{ 0.5, height, 0.5 },
            .inside = false,
            .border = false,
            .sequence = 0,
        } });
    }
};

test "campfires take food into four slots, cook it while lit, cool while out, and drop it cooked or when they go" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/campfire-cooking", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(allocator, &store, &registry, fixture);
    const world_blocks = containers.world_blocks;
    const campfires = try Campfires.init(allocator, .{
        .actions = containers.actions,
        .hits = try Hits.init(allocator, .{}),
        .world_blocks = world_blocks,
        .levels = containers.levels,
        .damage_types = try test_levels.damageTypes(allocator, fixture.definitions.client),
        .players = fixture.players,
        .player_states = fixture.player_states,
        .containers = containers.base,
        .campfire_recipes = fixture.kinds.campfires,
        .blocks = fixture.definitions.blocks,
        .inventory = fixture.menu,
        .inventories = fixture.ownership,
        .storage = try store.openSpace(Campfires.id),
        .record_workspaces = containers.resources,
        .held_items = try HeldItems.init(allocator, .{}, .{
            .player_states = fixture.player_states,
            .inventories = fixture.ownership,
            .durability = try Durability.init(allocator, .{ .items = fixture.items, .inventories = fixture.ownership, .enchantments = fixture.definitions.enchantments }),
            .menus = fixture.menu,
            .levels = containers.levels,
        }),
    });
    for (fixture.players.records) |*record| record.protocol = selected[0].number;
    const player = &fixture.players.records[0];
    const world = player.world;
    fixture.player_states.of(player).gamemode = .survival;
    const id = struct {
        fn of(name: []const u8) u16 {
            return @intCast(game_data.registry.blockStateId(name).?);
        }
    }.of;
    const lit = id("minecraft:campfire[facing=north,lit=true,signal_fire=false,waterlogged=false]");
    const out = id("minecraft:campfire[facing=north,lit=false,signal_fire=false,waterlogged=false]");
    const at: chunks.Position = .{ .x = 1, .y = 9, .z = 1 };
    const key: ContainerKey = .{ .world = world, .position = at };
    try containers.chunks.setBlock(world, .{ .x = at.x, .y = at.y - 1, .z = at.z }, game_data.registry.block_stone_default_state);
    try containers.chunks.setBlock(world, at, lit);
    const use: BlockUse = .{ .actions = containers.actions, .world_blocks = world_blocks, .player = player };
    const hand: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
    const beef = try fixture.items.define("minecraft:beef");
    const cooked_beef: u32 = @intCast(game_data.registry.itemId("minecraft:cooked_beef").?);
    const held = struct {
        fn stack(ownership: *inventories.Inventories, slot: inventories.Slot) !?inventories.Stack {
            return (try ownership.get(slot)).stack;
        }
    }.stack;
    try std.testing.expect(try fixture.ownership.set(hand, (try fixture.ownership.get(hand)).revision, .{ .item = beef, .count = 6 }));

    // What no campfire recipe takes gives way, food goes in one at a time.
    try std.testing.expectEqual(BlockActions.Result.pass, try use.apply(at, 0, 0.5, .{ .item = try fixture.items.define("minecraft:stone"), .count = 1 }));
    for (0..2) |_| try std.testing.expectEqual(BlockActions.Result.applied, try use.apply(at, 0, 0.5, try held(fixture.ownership, hand)));
    try std.testing.expectEqual(@as(u16, 4), (try held(fixture.ownership, hand)).?.count);
    for (0..2) |slot| try std.testing.expectEqual(@as(?inventories.Stack, .{ .item = beef, .count = 1 }), try held(fixture.ownership, .{ .owner = key.owner(), .index = @intCast(slot) }));
    try std.testing.expect((campfires.campfireState(key) != null));
    // Clients are told what lies on it: CampfireBlockEntity.getUpdateTag.
    const tag = struct {
        fn of(source: *chunks.Chunks, place: ContainerKey, output: []u8) !?[]const u8 {
            var values: [1]?[]const u8 = undefined;
            var complete: [1]bool = undefined;
            var read: records.PackedRead = .{ .bytes = output, .values = &values, .complete = &complete };
            try source.blockEntities(place.world, &.{place.position}, &read);
            return values[0];
        }
    }.of;
    var tag_bytes: [512]u8 = undefined;
    const beef_tag = .{ 8, 0, 2 } ++ "id" ++ .{ 0, 14 } ++ "minecraft:beef" ++ .{ 3, 0, 5 } ++ "count" ++ .{ 0, 0, 0, 1, 0 };
    const two_beef = .{ 10, 9, 0, 5 } ++ "Items" ++ .{ 10, 0, 0, 0, 2 } ++ .{ 1, 0, 4 } ++ "Slot" ++ .{0} ++ beef_tag ++ .{ 1, 0, 4 } ++ "Slot" ++ .{1} ++ beef_tag ++ .{0};
    try std.testing.expectEqualSlices(u8, two_beef, (try tag(containers.chunks, key, &tag_bytes)).?);

    // Cooking takes the recipe's 600 ticks. Out, a slot cools two a tick, and lit again goes on.
    for (0..100) |_| try containers.base.tickBlockEntities();
    try world_blocks.set(world, &.{.{ .position = at, .state = out }}, .{});
    for (0..10) |_| try containers.base.tickBlockEntities();
    try std.testing.expectEqual(@as(u32, 80), campfires.campfireState(key).?.progress[0]);
    try world_blocks.set(world, &.{.{ .position = at, .state = lit }}, .{});
    for (0..519) |_| try containers.base.tickBlockEntities();
    try std.testing.expectEqual(@as(usize, 0), fixture.dropped.count());
    try containers.base.tickBlockEntities();
    try std.testing.expectEqual(@as(usize, 2), fixture.dropped.count());
    var rows = fixture.dropped.rows();
    while (try rows.next()) |row| {
        const body = (try fixture.dropped.deps.entities.getById(row.id)).?;
        const stack = (try fixture.ownership.get(ItemEntities.slot(body))).stack.?;
        try std.testing.expectEqual(cooked_beef, try fixture.items.kind(stack));
    }
    for (0..4) |slot| try std.testing.expect(try held(fixture.ownership, .{ .owner = key.owner(), .index = @intCast(slot) }) == null);
    try std.testing.expect(!(campfires.campfireState(key) != null));
    // Cooked and dropped, the list is kept empty.
    try std.testing.expectEqualSlices(u8, .{ 10, 9, 0, 5 } ++ "Items" ++ .{ 10, 0, 0, 0, 0, 0 }, (try tag(containers.chunks, key, &tag_bytes)).?);

    // Full, it takes the use and nothing more.
    try std.testing.expect(try fixture.ownership.set(hand, (try fixture.ownership.get(hand)).revision, .{ .item = beef, .count = 5 }));
    for (0..4) |_| try std.testing.expectEqual(BlockActions.Result.applied, try use.apply(at, 0, 0.5, try held(fixture.ownership, hand)));
    try std.testing.expectEqual(BlockActions.Result.applied, try use.apply(at, 0, 0.5, try held(fixture.ownership, hand)));
    try std.testing.expectEqual(@as(u16, 1), (try held(fixture.ownership, hand)).?.count);
    // Broken, it drops what it holds, and ticks no more.
    try world_blocks.set(world, &.{.{ .position = at, .state = 0 }}, .{});
    try std.testing.expectEqual(@as(usize, 6), fixture.dropped.count());
    try std.testing.expect(!(campfires.campfireState(key) != null));
    // Its data goes with it.
    try std.testing.expect(try tag(containers.chunks, key, &tag_bytes) == null);
}

test "dye and ink change the side a player faces when it says something, honeycomb waxes any, and a sign runs its commands when used" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/sign-applicators", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const fixture = try InventoryFixture.init(allocator, &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(allocator, &store, &registry, fixture);
    const world_blocks = containers.world_blocks;
    const Clicks = struct {
        count: usize = 0,
        const None = struct {};
        fn ping(self: *@This(), _: commands.Context, _: None) !void {
            self.count += 1;
        }
    };
    var clicks: Clicks = .{};
    const tree = try commands.Commands.init(allocator, .{ .maximum_nodes = 8 });
    _ = try tree.register(&clicks, commands.leaf(Clicks, Clicks.None, .{ .name = "ping", .description = "Counts the clicks", .handler = Clicks.ping, .arguments = .{} }));
    // Without block changes: no editor opens here, which placement_test checks.
    _ = try SignEntities.init(allocator, .{ .blocks = fixture.definitions.blocks });
    _ = try Signs.init(allocator, .{
        .actions = containers.actions,
        .world_blocks = world_blocks,
        .players = fixture.players,
        .player_states = fixture.player_states,
        .loot = undefined,
        .input = fixture.input,
        .blocks = undefined,
        .held_items = try HeldItems.init(allocator, .{}, .{
            .player_states = fixture.player_states,
            .inventories = fixture.ownership,
            .durability = try Durability.init(allocator, .{ .items = fixture.items, .inventories = fixture.ownership, .enchantments = fixture.definitions.enchantments }),
            .menus = fixture.menu,
            .levels = containers.levels,
        }),
        .items = fixture.items,
        .attributes = undefined,
        .commands = tree,
    });
    for (fixture.players.records) |*record| record.protocol = selected[0].number;
    fixture.service.credit[0].store(@as(u64, 1) << 32 | sessions.Service.active, .release);
    const player = &fixture.players.records[0];
    const world = player.world;
    fixture.player_states.of(player).gamemode = .survival;
    // South of a sign that faces south: its front.
    const at: chunks.Position = .{ .x = 1, .y = 9, .z = 1 };
    player.position = .{ .x = 1.5, .y = 9, .z = 3.5 };
    try fixture.players.rebuildIndexes();
    try containers.chunks.setBlock(world, .{ .x = at.x, .y = at.y - 1, .z = at.z }, game_data.registry.block_stone_default_state);
    try containers.chunks.setBlock(world, at, @intCast(game_data.registry.blockStateId("minecraft:oak_sign[rotation=0,waterlogged=false]").?));
    const frames = try allocator.alloc(sign_text.Frame, sign_text.frames_max);
    // "hi", then {text:"go",click_event:{action:"run_command",command:"/ping"}}.
    var written: sign_text.Sign = .{};
    written.front.lines[0] = try sign_text.Line.analyze(.string, "\x00\x02hi", frames);
    written.front.lines[1] = try sign_text.Line.analyze(.compound, .{ 8, 0, 4 } ++ "text" ++ .{ 0, 2 } ++ "go" ++ .{ 10, 0, 11 } ++ "click_event" ++ .{ 8, 0, 6 } ++ "action" ++ .{ 0, 11 } ++ "run_command" ++ .{ 8, 0, 7 } ++ "command" ++ .{ 0, 5 } ++ "/ping" ++ .{ 0, 0 }, frames);
    const encoded = try allocator.create([sign_text.data_max]u8);
    try world_blocks.setData(world, &.{.{ .position = at, .bytes = try written.encode(encoded) }});
    const stored = try allocator.alloc(u8, sign_text.data_max);
    const read = struct {
        fn sign(source: *chunks.Chunks, in: u32, place: chunks.Position, bytes: []u8, scratch: []sign_text.Frame) !sign_text.Sign {
            var values: [1]?[]const u8 = undefined;
            var complete: [1]bool = undefined;
            var output: records.PackedRead = .{ .bytes = bytes, .values = &values, .complete = &complete };
            try source.blockEntities(in, &.{place}, &output);
            return sign_text.Sign.decode(values[0].?, scratch);
        }
    }.sign;
    const use: BlockUse = .{ .actions = containers.actions, .world_blocks = world_blocks, .player = player };
    const hand: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
    const offhand: inventories.Slot = .{ .owner = player.uuid, .index = 45 };
    const hold = struct {
        fn stack(ownership: *inventories.Inventories, slot: inventories.Slot, value: ?inventories.Stack) !?inventories.Stack {
            try std.testing.expect(try ownership.set(slot, (try ownership.get(slot)).revision, value));
            return value;
        }
    }.stack;
    const red = try fixture.items.define("minecraft:red_dye");

    // A dye colours the front, which runs its command.
    try std.testing.expectEqual(BlockActions.Result.applied, try use.apply(at, 0, 0.5, try hold(fixture.ownership, hand, .{ .item = red, .count = 2 })));
    try std.testing.expectEqual(sign_text.Color.red, (try read(containers.chunks, world, at, stored, frames)).front.color);
    try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(hand)).stack.?.count);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
    // The same colour changes nothing, and the hand gives way to the use without it.
    try std.testing.expectEqual(BlockActions.Result.applied, try use.apply(at, 0, 0.5, (try fixture.ownership.get(hand)).stack));
    try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(hand)).stack.?.count);
    try std.testing.expectEqual(@as(usize, 2), clicks.count);
    // Glow ink lights the text, and ink puts it out.
    _ = try use.apply(at, 0, 0.5, try hold(fixture.ownership, hand, .{ .item = try fixture.items.define("minecraft:glow_ink_sac"), .count = 1 }));
    try std.testing.expect((try read(containers.chunks, world, at, stored, frames)).front.glowing);
    try std.testing.expect((try fixture.ownership.get(hand)).stack == null);
    _ = try use.apply(at, 0, 0.5, try hold(fixture.ownership, hand, .{ .item = try fixture.items.define("minecraft:ink_sac"), .count = 1 }));
    try std.testing.expect(!(try read(containers.chunks, world, at, stored, frames)).front.glowing);

    // From behind, the blank back takes no dye, and the off hand does not give way.
    player.position = .{ .x = 1.5, .y = 9, .z = -0.5 };
    try fixture.players.rebuildIndexes();
    try std.testing.expectEqual(BlockActions.Result.pass, try use.apply(at, 1, 0.5, try hold(fixture.ownership, offhand, .{ .item = red, .count = 1 })));
    try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(offhand)).stack.?.count);
    // Honeycomb waxes it, blank side and all.
    try std.testing.expectEqual(BlockActions.Result.applied, try use.apply(at, 1, 0.5, try hold(fixture.ownership, offhand, .{ .item = try fixture.items.define("minecraft:honeycomb"), .count = 1 })));
    var sign = try read(containers.chunks, world, at, stored, frames);
    try std.testing.expect(sign.waxed and sign.front.color == .red);
    try std.testing.expectEqual(@as(usize, 4), clicks.count);

    // Waxed, the front runs its command and takes no dye, and the sign sounds its refusal.
    player.position = .{ .x = 1.5, .y = 9, .z = 3.5 };
    try fixture.players.rebuildIndexes();
    const blue = try fixture.items.define("minecraft:blue_dye");
    try std.testing.expectEqual(BlockActions.Result.applied, try use.apply(at, 0, 0.5, try hold(fixture.ownership, hand, .{ .item = blue, .count = 1 })));
    sign = try read(containers.chunks, world, at, stored, frames);
    try std.testing.expectEqual(sign_text.Color.red, sign.front.color);
    try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(hand)).stack.?.count);
    try std.testing.expectEqual(@as(usize, 5), clicks.count);

    // What was heard: three applications, the wax and one refusal.
    const Protocol = protocols.implementations[0].Protocol;
    var sounds: usize = 0;
    var waxings: usize = 0;
    while (fixture.service.take()) |packet| {
        const header = try Protocol.play.toClient.readHeader(packet.bytes);
        if (header.id == Protocol.play.toClient.packetId(.sound)) sounds += 1;
        if (header.id == Protocol.play.toClient.packetId(.level_event)) {
            const event, _ = try Protocol.play.toClient.packet_level_event.read(header.body).type();
            if (event == 3003) waxings += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), sounds);
    try std.testing.expectEqual(@as(usize, 1), waxings);
}
