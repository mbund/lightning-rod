//! Eating and drinking, as the consumable component has items used: raised for their time while
//! the chewing is heard, then the food's nutrition and saturation taken, the stack spent, and what
//! is left of it, a bowl or a bottle, given back. Consume effects wait for status effects.

const std = @import("std");
const game_data = @import("game_data");
const inventories = @import("inventories");
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Items = @import("vanilla_items").items.Items;
const item_actions = @import("vanilla_items").item_actions;
const item_using = @import("vanilla_items").item_using;
const ItemUsing = item_using.ItemUsing;
const ItemCooldowns = @import("vanilla_items").item_cooldowns.ItemCooldowns;
const world_effects = @import("vanilla_world").world_effects;
const entity_effects = @import("vanilla_world").entity_effects;

const Consumable = game_data.physics_data.Consumable;
const assert = std.debug.assert;

pub const Eating = struct {
    pub const id = "minecraft:eating";
    pub const Configuration = struct { seed: u64 = 0x656174696e67 };
    pub const Dependencies = struct {
        players: *Players,
        player_states: *PlayerStates,
        inventories: *inventories.Inventories,
        items: *Items,
        menus: *PlayerInventory,
        actions: *item_actions.ItemActions,
        using: *ItemUsing,
        cooldowns: *ItemCooldowns,
    };

    deps: Dependencies,
    random: std.Random.DefaultPrng,
    effects: world_effects.Effects,
    entity: entity_effects.EntityEffects,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Eating {
        const self = try allocator.create(Eating);
        self.* = .{
            .deps = deps,
            .random = .init(configuration.seed),
            .effects = try .init(allocator, deps.players),
            .entity = try .init(allocator, deps.players),
        };
        try deps.actions.on(item_actions.Binding.bind(Eating, self, onUse));
        try deps.using.onConsume(.init(Eating, self, onUseTick, onFinish));
        return self;
    }

    /// Item.use of a consumable: Consumable.startConsuming. Food is eaten only by the hungry,
    /// unless it can always be, or the player is in creative.
    fn onUse(self: *Eating, context: *const item_actions.Context) !item_actions.Result {
        const consumable = game_data.physics.itemConsumable(context.item.kind) orelse return .pass;
        const player = context.player;
        const slot = player.handle.?.index;
        if (self.deps.cooldowns.active(slot, context.item.kind)) return .pass;
        if (consumable.food) |food| if (!self.deps.player_states.canEat(player, food.can_always_eat)) return .denied;
        const hand: item_using.Hand = if (context.hand == .off) .off else .main;
        const ticks = consumable.ticks();
        if (ticks > 0) {
            self.deps.using.start(slot, hand, context.stack, context.item.kind, ticks);
            return .applied;
        }
        try self.consume(slot, hand, context.item.kind, consumable);
        return .applied;
    }

    /// ItemStack.onUseTick of a consumable: the chewing is heard every 4 ticks once past the first
    /// fifth or so, by everyone near but the eater, whose client plays its own.
    fn onUseTick(self: *Eating, slot: usize, use: item_using.Use, remaining: i32) !void {
        const consumable = game_data.physics.itemConsumable(use.kind) orelse return;
        const ticks = consumable.ticks();
        const start: i32 = @intFromFloat(@as(f32, @floatFromInt(ticks)) * 0.21875);
        if (ticks - remaining > start and @mod(remaining, 4) == 0) self.chew(slot, consumable);
    }

    /// ServerPlayer.completeUsingItem: the eater alone hears the use is done, and the item is
    /// consumed.
    fn onFinish(self: *Eating, slot: usize, use: item_using.Use) !void {
        const consumable = game_data.physics.itemConsumable(use.kind) orelse return;
        self.entity.toPlayer(slot, .{ .status = .{ .id = entity_effects.playerId(slot), .status = 9 } });
        try self.consume(slot, use.hand, use.kind, consumable);
    }

    /// Consumable.emitParticlesAndSounds: the sound of the item, for everyone near but the eater.
    /// Particles are the clients' own.
    fn chew(self: *Eating, slot: usize, consumable: Consumable) void {
        const random = self.random.random();
        const loud: f32 = if (random.boolean()) 0.5 else 1.0;
        const eating_pitch = triangle(random, 1.0, 0.2);
        const drinking_pitch = random.float(f32) * (1.0 - 0.9) + 0.9;
        const drink = consumable.animation == .drink;
        const player = &self.deps.players.records[slot];
        self.effects.sound(player.world, player.position, consumable.sound, .players, if (drink) 0.5 else loud, if (drink) drinking_pitch else eating_pitch, random.int(i64), slot);
    }

    /// Consumable.onConsume: the last chew, the food with its sound and a burp, the stack spent
    /// outside creative, and what is left of it given back.
    fn consume(self: *Eating, slot: usize, hand: item_using.Hand, kind: u32, consumable: Consumable) !void {
        const player = &self.deps.players.records[slot];
        self.chew(slot, consumable);
        const random = self.random.random();
        if (consumable.food) |food| {
            // FoodProperties.onConsume.
            self.effects.sound(player.world, player.position, consumable.sound, .neutral, 1.0, triangle(random, 1.0, 0.4), random.int(i64), null);
            self.deps.player_states.of(player).food.eat(food.nutrition, food.saturation);
            self.effects.sound(player.world, player.position, "minecraft:entity.player.burp", .players, 0.5, random.float(f32) * (1.0 - 0.9) + 0.9, random.int(i64), null);
        }
        // Player.hasInfiniteMaterials: creative spends nothing and is given nothing back.
        if (self.deps.player_states.of(player).gamemode != .creative) try self.spend(slot, hand, consumable);
        // ItemStack.applyAfterUseComponentSideEffects then rests the item, by its kind, in any mode.
        if (consumable.cooldown) |cooldown| {
            const ticks: i32 = @intFromFloat(cooldown.seconds * 20.0);
            if (ticks > 0) self.deps.cooldowns.set(slot, kind, ticks);
        }
    }

    /// ItemStack.consume of one, then UseRemainder.convertIntoRemainder.
    fn spend(self: *Eating, slot: usize, hand: item_using.Hand, consumable: Consumable) !void {
        const player = &self.deps.players.records[slot];
        const index: u16 = if (hand == .off) 45 else 36 + @as(u16, self.deps.player_states.of(player).selected_slot);
        const at: inventories.Slot = .{ .owner = player.uuid, .index = index };
        const held = try self.deps.inventories.get(at);
        const stack = held.stack orelse return;
        const left: ?inventories.Stack = if (stack.count > 1) .{ .item = stack.item, .count = stack.count - 1 } else null;
        // UseRemainder.convertIntoRemainder: an emptied hand holds the remainder, a hand with more
        // left gives it to the inventory, or drops it where there is no room.
        const remainder: ?inventories.Stack = if (consumable.remainder) |item| .{ .item = try self.deps.items.define(game_data.registry.itemName(@intCast(item)) orelse return error.UnknownItem), .count = 1 } else null;
        const committed = try self.deps.inventories.set(at, held.revision, if (left == null) remainder else left);
        assert(committed);
        if (left != null) if (remainder) |extra| {
            if (!try self.deps.menus.giveStack(slot, extra)) _ = try self.deps.menus.dropMany(player.*, &.{extra});
        };
        self.deps.menus.changed(slot);
    }

    /// RandomSource.triangle: around `mode`, at most `deviation` either way.
    fn triangle(random: std.Random, mode: f32, deviation: f32) f32 {
        return mode + deviation * (random.float(f32) - random.float(f32));
    }
};

fn consumableOf(name: []const u8) !Consumable {
    const item = game_data.registry.itemId(name) orelse return error.UnknownItem;
    return game_data.physics.itemConsumable(@intCast(item)) orelse error.NotConsumable;
}

test "consumables read as vanilla 1.21.8 defines them" {
    const bread = try consumableOf("minecraft:bread");
    try std.testing.expectEqual(@as(i32, 32), bread.ticks());
    try std.testing.expectEqual(Consumable.Animation.eat, bread.animation);
    try std.testing.expectEqualStrings("minecraft:entity.generic.eat", bread.sound);
    try std.testing.expectEqual(@as(u8, 5), bread.food.?.nutrition);
    try std.testing.expectEqual(@as(f32, 6.0), bread.food.?.saturation);
    try std.testing.expect(!bread.food.?.can_always_eat);
    try std.testing.expectEqual(@as(?u32, null), bread.remainder);

    const stew = try consumableOf("minecraft:mushroom_stew");
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:bowl").?)), stew.remainder.?);

    const honey = try consumableOf("minecraft:honey_bottle");
    try std.testing.expectEqual(@as(i32, 40), honey.ticks());
    try std.testing.expectEqual(Consumable.Animation.drink, honey.animation);
    try std.testing.expect(honey.food.?.can_always_eat);
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:glass_bottle").?)), honey.remainder.?);

    const chorus = try consumableOf("minecraft:chorus_fruit");
    try std.testing.expect(chorus.food.?.can_always_eat);
    try std.testing.expectEqual(@as(f32, 1.0), chorus.cooldown.?.seconds);

    const kelp = try consumableOf("minecraft:dried_kelp");
    try std.testing.expectEqual(@as(i32, 16), kelp.ticks());

    const potion = try consumableOf("minecraft:potion");
    try std.testing.expectEqual(@as(?Consumable.Food, null), potion.food);

    try std.testing.expectEqual(@as(?Consumable, null), game_data.physics.itemConsumable(@intCast(game_data.registry.itemId("minecraft:stone").?)));
}
