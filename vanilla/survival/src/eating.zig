//! Eating and drinking, as the consumable component has items used: raised for their time while
//! the chewing is heard, then the food's nutrition and saturation taken, the stack spent, and what
//! is left of it, a bowl or a bottle, given back, with the status effects it gives or takes.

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
const Levels = @import("vanilla_bodies").levels.Levels;
const body = @import("vanilla_bodies").body;
const mth = @import("vanilla_bodies").mth;
const encoding = @import("protocol_support");
const effects = @import("effects.zig");
const StatusEffects = @import("status_effects.zig").StatusEffects;
const FallDamage = @import("fall_damage.zig").FallDamage;
const Replication = @import("replication").replication.Replication;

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
        status_effects: *StatusEffects,
        levels: *Levels,
        falls: *FallDamage,
        replication: *Replication,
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

    /// Consumable.onConsume: the last chew, the stack's consume listeners (the food with its sound
    /// and a burp, a potion, a stew's effects, an ominous bottle), the consume effects, the stack
    /// spent outside creative, and what is left of it given back.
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
        try self.listen(slot, hand, kind);
        var consume_effects = consumable.effects.iterator();
        while (consume_effects.next()) |effect| try self.applyConsumeEffect(slot, effect);
        // Player.hasInfiniteMaterials: creative spends nothing and is given nothing back.
        if (self.deps.player_states.of(player).gamemode != .creative) try self.spend(slot, hand, consumable);
        // ItemStack.applyAfterUseComponentSideEffects then rests the item, by its kind, in any mode.
        if (consumable.cooldown) |cooldown| {
            const ticks: i32 = @intFromFloat(cooldown.seconds * 20.0);
            if (ticks > 0) self.deps.cooldowns.set(slot, kind, ticks);
        }
    }

    /// The hand's slot in the player's menu.
    fn handSlot(self: *Eating, slot: usize, hand: item_using.Hand) u16 {
        return if (hand == .off) 45 else 36 + @as(u16, self.deps.player_states.of(&self.deps.players.records[slot]).selected_slot);
    }

    /// The consume listeners besides food, by the stack's own components or its kind's: PotionContents,
    /// SuspiciousStewEffects and OminousBottleAmplifier.
    fn listen(self: *Eating, slot: usize, hand: item_using.Hand, kind: u32) !void {
        const defaults = game_data.physics.itemConsumeListeners(kind);
        if (!defaults.potion_contents and defaults.stew == null and defaults.ominous == null) return;
        const player = &self.deps.players.records[slot];
        const held = try self.deps.inventories.get(.{ .owner = player.uuid, .index = self.handSlot(slot, hand) });
        const stack = held.stack orelse return;
        const pinned = try self.deps.items.acquire(stack);
        defer pinned.release();
        // PotionContents.onConsume: each effect of the potion, then the custom ones, instant ones
        // at once.
        if (defaults.potion_contents) {
            if (pinned.view.value(.potion_contents)) |bytes| {
                try self.applyPotion(slot, bytes);
            } else if (defaults.potion) |potion| try self.applyInstances(slot, game_data.physics.potionEffects(potion));
        }
        // SuspiciousStewEffects.onConsume: each effect at amplifier 0.
        if (defaults.stew) |default_stew| {
            if (pinned.view.value(.suspicious_stew_effects)) |bytes| {
                const count, var rest = try encoding.read_varint(bytes);
                for (0..@intCast(@max(count, 0))) |_| {
                    const effect, const after_effect = try encoding.read_varint(rest);
                    const duration, rest = try encoding.read_varint(after_effect);
                    if (effect < 0 or effect >= effects.count) return error.Corrupt;
                    _ = try self.deps.status_effects.add(slot, .{ .effect = @intCast(effect), .duration = duration });
                }
            } else for (0..default_stew.count()) |at| {
                const entry = default_stew.get(at);
                _ = try self.deps.status_effects.add(slot, .{ .effect = entry.effect, .duration = entry.duration });
            }
        }
        // OminousBottleAmplifier.onConsume: bad omen for 100 minutes, without particles.
        if (defaults.ominous) |level| _ = try self.deps.status_effects.add(slot, .{ .effect = bad_omen, .amplifier = level, .duration = 120000, .visible = false });
    }

    const bad_omen = blk: {
        @setEvalBranchQuota(100_000);
        break :blk game_data.physics.effectId("minecraft:bad_omen").?;
    };

    /// PotionContents.applyToLivingEntity of a potion as an item keeps it: its potion's effects,
    /// then its custom ones, each at full duration.
    fn applyPotion(self: *Eating, slot: usize, bytes: []const u8) !void {
        if (bytes.len < 1) return error.Corrupt;
        const flags = bytes[0];
        var rest = bytes[1..];
        if (flags & 1 != 0) {
            const potion, rest = try encoding.read_varint(rest);
            if (potion < 0 or potion >= game_data.physics.potion_count) return error.Corrupt;
            try self.applyInstances(slot, game_data.physics.potionEffects(@intCast(potion)));
        }
        if (flags & 2 != 0) rest = rest[4..];
        const count, rest = try encoding.read_varint(rest);
        for (0..@intCast(@max(count, 0))) |_| {
            const effect, rest = try encoding.read_varint(rest);
            if (effect < 0 or effect >= effects.count) return error.Corrupt;
            // The top of each chain: what it hides is not added.
            var instance: ?effects.Instance = null;
            while (true) {
                const level, const after_level = try encoding.read_varint(rest);
                const duration, const after_duration = try encoding.read_varint(after_level);
                if (after_duration.len < 1 or level < 0 or level > 255) return error.Corrupt;
                const detail = after_duration[0];
                rest = after_duration[1..];
                if (instance == null) instance = .{ .effect = @intCast(effect), .amplifier = @intCast(level), .duration = duration, .ambient = detail & 1 != 0, .visible = detail & 2 != 0, .show_icon = detail & 4 != 0 };
                if (detail & 8 == 0) break;
            }
            try self.applyOne(slot, instance.?);
        }
    }

    fn applyInstances(self: *Eating, slot: usize, listed: game_data.physics_data.EffectInstances) !void {
        for (0..listed.count()) |at| try self.applyOne(slot, effects.toInstance(listed.get(at)));
    }

    /// One effect of a drunk potion: an instant one applied at once by the drinker, others added.
    fn applyOne(self: *Eating, slot: usize, instance: effects.Instance) !void {
        if (game_data.physics.effect(instance.effect).instantaneous) {
            try self.deps.status_effects.applyInstant(slot, instance.effect, instance.amplifier, 1.0, slot);
        } else _ = try self.deps.status_effects.add(slot, instance);
    }

    /// ConsumeEffect.apply of a consumable's on_consume_effects.
    fn applyConsumeEffect(self: *Eating, slot: usize, effect: game_data.physics_data.ConsumeEffect) !void {
        const player = &self.deps.players.records[slot];
        switch (effect) {
            .apply => |given| if (self.random.random().float(f32) < given.probability) try self.applyInstances(slot, given.effects),
            .remove => |removed| for (removed) |which| {
                _ = try self.deps.status_effects.remove(slot, which);
            },
            .clear_all => _ = try self.deps.status_effects.clear(slot),
            .sound => |name| {
                const at: @TypeOf(player.position) = .{ .x = @as(f64, @floatFromInt(mth.floor(player.position.x))) + 0.5, .y = @as(f64, @floatFromInt(mth.floor(player.position.y))) + 0.5, .z = @as(f64, @floatFromInt(mth.floor(player.position.z))) + 0.5 };
                self.effects.sound(player.world, at, name, .players, 1.0, 1.0, self.random.random().int(i64), null);
            },
            .teleport => |diameter| _ = try self.teleportRandomly(slot, diameter),
        }
    }

    /// TeleportRandomlyConsumeEffect.apply: sixteen tries at a random spot within reach, each
    /// LivingEntity.randomTeleport down to the first block below that stops movement, where the
    /// player fits with no liquid.
    fn teleportRandomly(self: *Eating, slot: usize, diameter: f32) !bool {
        const player = &self.deps.players.records[slot];
        const level = self.deps.levels.level(player.world);
        const random = self.random.random();
        const reach: f64 = diameter;
        for (0..16) |_| {
            const x = player.position.x + (random.float(f64) - 0.5) * reach;
            // Level.getLogicalHeight is taken as the full height.
            const top: f64 = @floatFromInt(level.minimum_y + level.height - 1);
            const y = std.math.clamp(player.position.y + (random.float(f64) - 0.5) * reach, @as(f64, @floatFromInt(level.minimum_y)), top);
            const z = player.position.z + (random.float(f64) - 0.5) * reach;
            const landing = try randomTeleport(&level, x, y, z) orelse continue;
            try self.deps.players.teleport(player, player.world, .{ .x = x, .y = landing, .z = z }, player.rotation);
            self.entity.send(self.deps.replication.viewers(slot), slot, .{ .status = .{ .id = entity_effects.playerId(slot), .status = 46 } });
            self.effects.sound(player.world, .{ .x = x, .y = landing, .z = z }, "minecraft:item.chorus_fruit.teleport", .players, 1.0, 1.0, random.int(i64), null);
            self.deps.falls.reset(slot);
            return true;
        }
        return false;
    }

    /// LivingEntity.randomTeleport's search: the height the player would stand at, or null where
    /// it does not fit.
    fn randomTeleport(level: *const body.Level, x: f64, y: f64, z: f64) !?f64 {
        var landing = y;
        var at: [3]i32 = .{ mth.floor(x), mth.floor(y), mth.floor(z) };
        var found = false;
        while (!found and at[1] > level.minimum_y) {
            const below = try level.state(at[0], at[1] - 1, at[2]);
            if (game_data.physics.get(below).blocks_motion) {
                found = true;
            } else {
                landing -= 1;
                at[1] -= 1;
            }
        }
        if (!found) return null;
        const half: f64 = 0.3;
        const box: body.Box = .{ .min = .{ x - half, landing, z - half }, .max = .{ x + half, landing + 1.8, z + half } };
        if (!try body.noCollision(level, box, .{})) return null;
        if (try body.containsAnyLiquid(level, box)) return null;
        return landing;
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
