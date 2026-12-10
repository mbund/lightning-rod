//! Hunger, eating and death against vanilla 1.21.8's numbers.
const std = @import("std");
const game_data = @import("game_data");
const inventories = @import("inventories");
const protocols = @import("minecraft_packets").protocols;
const damage_fixture = @import("damage_test_fixture.zig");
const Test = damage_fixture.Test;
const PlayerDamage = @import("vanilla_survival").player_damage.PlayerDamage;
const Eating = @import("vanilla_survival").eating.Eating;
const PlayerDeath = @import("vanilla_survival").player_death.PlayerDeath;
const PlayerTicks = @import("players").player_ticks.PlayerTicks;
const Visibility = @import("replication").visibility.Visibility;
const effects = @import("vanilla_survival").effects;
const item_data = @import("vanilla_items").item_data;
const encoding = @import("protocol_support");
const chunks = @import("chunks");
const PlayerBlocks = @import("vanilla_survival").player_blocks.PlayerBlocks;
const BlockEdits = @import("vanilla_bodies").block_edits.BlockEdits;
const test_levels = @import("test_levels.zig");

/// Takes the connection turn of player 0, every handler kept in order.
fn connectionTurn(turns: *PlayerTicks) !void {
    const phase = @backingInt(@import("players").player_ticks.Phase.connection);
    for (turns.handlers[phase][0..turns.counts[phase]]) |handler| try handler.run(handler.context, &.{0});
}

fn stackIn(context: *Test, index: u16) !?inventories.Stack {
    return (try context.fixture.ownership.get(.{ .owner = 1, .index = index })).stack;
}

fn plain(context: *Test, name: []const u8, count: u16) !inventories.Stack {
    return .{ .item = try context.fixture.items.define(name), .count = count };
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "damage costs the hunger of its type, and the death message tells what killed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try Test.init(arena.allocator());
    defer context.deinit();
    const damage = try damage_fixture.playerDamage(&context, arena.allocator());
    const player = &context.fixture.players.records[0];
    @memcpy(player.name[0..5], "Alice");
    player.name_len = 5;
    const state = &context.fixture.player_states.records[0];
    state.gamemode = .survival;
    // A mob's hit costs 0.1, a fall nothing.
    const zombie: u32 = @intCast(game_data.registry.entityId("minecraft:zombie").?);
    try std.testing.expect(try damage.hurt(0, .{ .type = .mob_attack, .cause_type = zombie }, 4));
    try std.testing.expectEqual(@as(f32, 0.1), state.food.exhaustion);
    var buffer: [1024]u8 = undefined;
    const slain = try damage.deathMessage(0, &buffer);
    try std.testing.expect(contains(slain, "death.attack.mob"));
    try std.testing.expect(contains(slain, "entity.minecraft.zombie"));
    try std.testing.expect(contains(slain, "Alice"));
    damage.living[0].invulnerable_time = 0;
    try std.testing.expect(try damage.hurt(0, .{ .type = .fall, .fall_distance = 3 }, 2));
    try std.testing.expectEqual(@as(f32, 0.1), state.food.exhaustion);
    // A short fall still names the zombie that hit last, a long one is a fall.
    const short = try damage.deathMessage(0, &buffer);
    try std.testing.expect(contains(short, "death.attack.fall.player"));
    try std.testing.expect(contains(short, "entity.minecraft.zombie"));
    damage.living[0].invulnerable_time = 0;
    try std.testing.expect(try damage.hurt(0, .{ .type = .fall, .fall_distance = 12 }, 2));
    try std.testing.expect(contains(try damage.deathMessage(0, &buffer), "death.fell.accident.generic"));
    // Creative players spend nothing.
    state.gamemode = .creative;
    damage.living[0].invulnerable_time = 0;
    state.food.exhaustion = 0;
    damage.deps.player_states.exhaust(player, 0.1);
    try std.testing.expectEqual(@as(f32, 0), state.food.exhaustion);
}

test "eating takes the food's time, then feeds, spends the stack and gives back what is left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try Test.init(arena.allocator());
    defer context.deinit();
    const damage = try damage_fixture.playerDamage(&context, arena.allocator());
    const fixture = context.fixture;
    fixture.players.records[0].protocol = protocols.implementations[0].protocol_number;
    const extra = try damage_fixture.survival(&context, arena.allocator(), damage);
    const eating = try Eating.init(arena.allocator(), .{}, .{
        .players = fixture.players,
        .player_states = fixture.player_states,
        .inventories = fixture.ownership,
        .items = fixture.items,
        .menus = fixture.menu,
        .actions = damage.deps.using.deps.actions,
        .using = damage.deps.using,
        .cooldowns = damage.deps.cooldowns,
        .status_effects = extra.status_effects,
        .levels = extra.levels,
        .falls = extra.falls,
        .replication = extra.replication,
    });
    const actions = eating.deps.actions;
    const player = &fixture.players.records[0];
    const state = &fixture.player_states.records[0];
    state.gamemode = .survival;
    state.food = .{ .level = 10, .saturation = 0 };

    // Two honey bottles: 40 ticks of drinking, then 6 food and 1.2 saturation, one bottle spent
    // and a glass bottle given to the inventory.
    try context.equip(36, try plain(&context, "minecraft:honey_bottle", 2));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..39) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expectEqual(@as(i32, 10), state.food.level);
    try std.testing.expect(eating.deps.using.of(0) != null);
    try connectionTurn(damage.deps.player_ticks);
    try std.testing.expect(eating.deps.using.of(0) == null);
    try std.testing.expectEqual(@as(i32, 16), state.food.level);
    try std.testing.expectEqual(@as(f32, 1.2), state.food.saturation);
    try std.testing.expectEqual(@as(u16, 1), (try stackIn(&context, 36)).?.count);
    const bottle = (try stackIn(&context, 37)).?;
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:glass_bottle").?)), try fixture.items.kind(bottle));

    // A stew's bowl takes the emptied hand. Food stops at 20 and saturation at the food.
    try context.equip(36, try plain(&context, "minecraft:mushroom_stew", 1));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..32) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expectEqual(@as(i32, 20), state.food.level);
    try std.testing.expectApproxEqAbs(@as(f32, 8.4), state.food.saturation, 1e-5);
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:bowl").?)), try fixture.items.kind((try stackIn(&context, 36)).?));

    // A full player eats only what can always be eaten.
    try context.equip(36, try plain(&context, "minecraft:bread", 1));
    try std.testing.expectEqual(.denied, try actions.apply(player, 0, null));
    try std.testing.expect(eating.deps.using.of(0) == null);
    try context.equip(36, try plain(&context, "minecraft:golden_apple", 1));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));

    // Creative spends nothing.
    eating.deps.using.stop(0);
    state.gamemode = .creative;
    try context.equip(36, try plain(&context, "minecraft:bread", 3));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..32) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expectEqual(@as(u16, 3), (try stackIn(&context, 36)).?.count);

    // Chorus fruit rests for a second after it is eaten, in any mode.
    try context.equip(36, try plain(&context, "minecraft:chorus_fruit", 2));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..32) |_| try connectionTurn(damage.deps.player_ticks);
    const chorus: u32 = @intCast(game_data.registry.itemId("minecraft:chorus_fruit").?);
    try std.testing.expect(eating.deps.cooldowns.active(0, chorus));
}

test "what is eaten and drunk gives and takes effects, and poison never kills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try Test.init(arena.allocator());
    defer context.deinit();
    const damage = try damage_fixture.playerDamage(&context, arena.allocator());
    const fixture = context.fixture;
    fixture.players.records[0].protocol = protocols.implementations[0].protocol_number;
    const extra = try damage_fixture.survival(&context, arena.allocator(), damage);
    const eating = try Eating.init(arena.allocator(), .{}, .{
        .players = fixture.players,
        .player_states = fixture.player_states,
        .inventories = fixture.ownership,
        .items = fixture.items,
        .menus = fixture.menu,
        .actions = damage.deps.using.deps.actions,
        .using = damage.deps.using,
        .cooldowns = damage.deps.cooldowns,
        .status_effects = extra.status_effects,
        .levels = extra.levels,
        .falls = extra.falls,
        .replication = extra.replication,
    });
    const actions = eating.deps.actions;
    const status = extra.status_effects;
    const player = &fixture.players.records[0];
    const state = &fixture.player_states.records[0];
    state.gamemode = .survival;
    state.food = .{ .level = 20, .saturation = 5 };

    // A golden apple: regeneration II for 5 seconds and absorption I, which gives 4 at once.
    try context.equip(36, try plain(&context, "minecraft:golden_apple", 1));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..32) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expectEqual(@as(?u8, 1), status.amplifier(0, effects.ids.regeneration));
    try std.testing.expectEqual(@as(?u8, 0), status.amplifier(0, effects.ids.absorption));
    try std.testing.expectEqual(@as(f32, 4), state.absorption);
    // Absorption takes a hit before health does.
    state.health = 20;
    try std.testing.expect(try damage.hurt(0, .{ .type = .generic }, 3));
    try std.testing.expectEqual(@as(f32, 1), state.absorption);
    try std.testing.expectEqual(@as(f32, 20), state.health);

    // Milk clears every effect, absorption's with it.
    try context.equip(36, try plain(&context, "minecraft:milk_bucket", 1));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..32) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expect(!status.has(0, effects.ids.regeneration));
    try std.testing.expect(!status.has(0, effects.ids.absorption));
    try std.testing.expectEqual(@as(f32, 0), state.absorption);

    // Poison hurts down to half a heart and no further.
    state.health = 3;
    damage.living[0].invulnerable_time = 0;
    try std.testing.expect(try status.add(0, .{ .effect = effects.ids.poison, .duration = 400 }));
    for (0..200) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expectEqual(@as(f32, 1), state.health);
    try std.testing.expect(status.has(0, effects.ids.poison));

    // Honey takes poison away.
    try context.equip(36, try plain(&context, "minecraft:honey_bottle", 1));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..40) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expect(!status.has(0, effects.ids.poison));

    // A potion of healing heals 4 at once, adding nothing.
    const healing = (try game_data.snapshot.id(game_data.registry_snapshot, "minecraft:potion", "minecraft:healing")).?;
    var contents: [8]u8 = undefined;
    contents[0] = 1;
    var written = try encoding.write_varint(contents[1..], @intCast(healing));
    // No custom effects.
    written = try encoding.write_varint(written, 0);
    const potion: inventories.Stack = .{ .item = try item_data.define(fixture.ownership, @intCast(game_data.registry.itemId("minecraft:potion").?), &.{.{ .key = item_data.key(.potion_contents), .value = contents[0 .. contents.len - written.len] }}), .count = 1 };
    state.health = 10;
    try context.equip(36, potion);
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..32) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expectEqual(@as(f32, 14), state.health);
    try std.testing.expect(!status.has(0, effects.ids.instant_health));
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:glass_bottle").?)), try fixture.items.kind((try stackIn(&context, 36)).?));

    // Chorus fruit over the void finds nowhere to land and leaves the player where they were.
    const before = player.position;
    try context.equip(36, try plain(&context, "minecraft:chorus_fruit", 1));
    try std.testing.expectEqual(.applied, try actions.apply(player, 0, null));
    for (0..32) |_| try connectionTurn(damage.deps.player_ticks);
    try std.testing.expectEqual(before, player.position);
}

test "death throws the inventory around the body and destroys what is cursed to vanish" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try Test.init(arena.allocator());
    defer context.deinit();
    const damage = try damage_fixture.playerDamage(&context, arena.allocator());
    const fixture = context.fixture;
    fixture.players.records[0].protocol = protocols.implementations[0].protocol_number;
    fixture.player_states.config.show_death_messages = false;
    _ = try PlayerDeath.init(arena.allocator(), .{}, .{
        .players = fixture.players,
        .player_states = fixture.player_states,
        .player_ticks = damage.deps.player_ticks,
        .damage = damage,
        .inventories = fixture.ownership,
        .menus = fixture.menu,
        .items = fixture.items,
        .enchantments = fixture.definitions.enchantments,
        .dropped = fixture.dropped,
        .replication = undefined,
        .visibility = try Visibility.init(arena.allocator(), .{}, .{ .players = fixture.players }),
        .chat = undefined,
    });
    const player = &fixture.players.records[0];
    const state = &fixture.player_states.records[0];
    state.gamemode = .survival;
    try context.equip(36, try plain(&context, "minecraft:stone", 5));
    try context.equip(20, try plain(&context, "minecraft:bread", 3));
    try context.equip(45, try plain(&context, "minecraft:shield", 1));
    try context.equip(5, try context.item("minecraft:diamond_helmet", &.{.{ .name = "minecraft:vanishing_curse", .level = 1 }}));
    const before = fixture.dropped.count();
    try std.testing.expect(try damage.hurt(0, .{ .type = .fall, .fall_distance = 30 }, 40));
    try std.testing.expectEqual(@as(f32, 0), state.health);
    try std.testing.expectEqual(before + 3, fixture.dropped.count());
    for ([_]u16{ 5, 20, 36, 45 }) |index| try std.testing.expectEqual(@as(?inventories.Stack, null), try stackIn(&context, index));
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(player.position.y))), player.last_death.?.position[1]);

    // With the rule, everything is kept.
    state.health = 20;
    damage.living[0].invulnerable_time = 0;
    fixture.player_states.config.keep_inventory = true;
    try context.equip(36, try plain(&context, "minecraft:stone", 5));
    try std.testing.expect(try damage.hurt(0, .{ .type = .fall, .fall_distance = 30 }, 40));
    try std.testing.expectEqual(before + 3, fixture.dropped.count());
    try std.testing.expectEqual(@as(u16, 5), (try stackIn(&context, 36)).?.count);
}

test "fire lights a player after its second of grace, water puts it out, and clients see it a tick later" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var context = try Test.init(allocator);
    defer context.deinit();
    const damage = try damage_fixture.playerDamage(&context, allocator);
    const survival = try damage_fixture.survival(&context, allocator, damage);
    const players = context.fixture.players;
    const levels = survival.levels;
    const turns = damage.deps.player_ticks;
    try test_levels.bodyBlocks(allocator, levels, context.fixture.definitions.client, players);
    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(0, request.output);
        }
    };
    var source: Source = .{};
    levels.deps.chunks.setSource(chunks.Source.init(&source, Source.read));
    _ = try PlayerBlocks.init(allocator, .{}, .{
        .players = players,
        .player_states = context.fixture.player_states,
        .player_ticks = turns,
        .damage = damage,
        .fall = survival.falls,
        .attributes = damage.deps.attributes,
        .levels = levels,
        .rain = try test_levels.dryRain(allocator),
        .block_edits = try BlockEdits.init(allocator, .{ .world_blocks = levels.deps.world_blocks, .players = players, .levels = levels }),
    });
    const player = &players.records[0];
    player.position = .{ .x = 0.5, .y = 64, .z = 0.5 };
    player.protocol = protocols.implementations[0].protocol_number;
    context.fixture.player_states.records[0].gamemode = .survival;
    const fire = damage.fireTicks(0);
    // Fire four blocks east, water eight, then the column comes into memory.
    try levels.deps.chunks.setBlock(player.world, .{ .x = 4, .y = 64, .z = 0 }, blockState("minecraft:fire[age=0,east=false,north=false,south=false,up=false,west=false]"));
    try levels.deps.chunks.setBlock(player.world, .{ .x = 8, .y = 64, .z = 0 }, blockState("minecraft:water[level=0]"));
    try test_levels.bringIn(levels.deps.world_blocks, player.world, 0);
    // A tick out of fire leaves a player a second from catching.
    try connectionTurn(turns);
    try std.testing.expectEqual(@as(i32, -20), fire.*);
    player.position.x = 4.5;
    for (0..19) |_| try connectionTurn(turns);
    try std.testing.expectEqual(@as(i32, -1), fire.*);
    try std.testing.expect(!player.flags.burning);
    // At none it catches, a tick or two on as a ServerPlayer, for eight seconds.
    try connectionTurn(turns);
    try std.testing.expectEqual(@as(i32, 160), fire.*);
    try std.testing.expect(!player.flags.burning);
    try connectionTurn(turns);
    try std.testing.expect(player.flags.burning);
    try std.testing.expect(fire.* == 160 or fire.* == 161);
    // Water puts it out at once, and it rests a second from catching again.
    player.position.x = 8.5;
    try connectionTurn(turns);
    try std.testing.expectEqual(@as(i32, -20), fire.*);
    try std.testing.expect(player.flags.burning);
    try connectionTurn(turns);
    try std.testing.expect(!player.flags.burning);
}

fn blockState(name: []const u8) u16 {
    return @intCast(game_data.registry.blockStateId(name).?);
}
