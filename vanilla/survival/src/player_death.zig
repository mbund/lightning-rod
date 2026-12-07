//! A player's death, as ServerPlayer.die goes on after the death sound: the death screen and the
//! message everyone reads, the inventory thrown around the body, where it happened, and the body
//! gone a second later until the player respawns.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const inventories = @import("inventories");
const entities = @import("entities");
const sessions = @import("sessions");
const Players = @import("players").players.Players;
const player_ticks = @import("players").player_ticks;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Items = @import("vanilla_items").items.Items;
const EnchantmentRegistry = @import("vanilla_items").enchantment_registry.EnchantmentRegistry;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const Replication = @import("replication").replication.Replication;
const Visibility = @import("replication").visibility.Visibility;
const Chat = @import("chat").chat.Chat;
const component = @import("chat").component;
const entity_effects = @import("vanilla_world").entity_effects;
const wire_1_21_5 = @import("wire_1_21_5");
const mth = @import("vanilla_bodies").mth;
const PlayerDamage = @import("player_damage.zig").PlayerDamage;

const assert = std.debug.assert;

/// Inventory.dropAll's order, as menu slots: the hotbar and the rest of the 36, then the offhand,
/// then the armor from the feet up.
const drop_order = blk: {
    var order: [41]u16 = undefined;
    for (0..9) |index| order[index] = 36 + index;
    for (9..36) |index| order[index] = index;
    order[36] = 45;
    for (0..4) |index| order[37 + index] = 8 - index;
    break :blk order;
};

pub const PlayerDeath = struct {
    pub const id = "minecraft:player_death";
    pub const Configuration = struct { seed: u64 = 0x6465617468 };
    pub const Dependencies = struct {
        players: *Players,
        player_states: *PlayerStates,
        player_ticks: *player_ticks.PlayerTicks,
        damage: *PlayerDamage,
        inventories: *inventories.Inventories,
        menus: *PlayerInventory,
        items: *Items,
        enchantments: *EnchantmentRegistry,
        dropped: *ItemEntities,
        replication: *Replication,
        visibility: *Visibility,
        chat: *Chat,
    };

    /// LivingEntity.deathTime of a player's life, and whether its body is hidden for it.
    const Tracked = struct {
        generation: u32 = 0,
        life: u32 = 0,
        ticks: u8 = 0,
        hidden: bool = false,
    };

    deps: Dependencies,
    random: std.Random.DefaultPrng,
    entity: entity_effects.EntityEffects,
    tracked: []Tracked,
    /// Who hears of a death: everyone, as the announcements channel lets them.
    audiences: lightning_rod.system.bit_sets.Matrix,
    /// The death message, as the death screen and chat take it.
    message: [1024]u8 = undefined,
    bodies: Visibility.Layer,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*PlayerDeath {
        const self = try allocator.create(PlayerDeath);
        const tracked = try allocator.alloc(Tracked, deps.players.records.len);
        @memset(tracked, .{});
        self.* = .{
            .deps = deps,
            .random = .init(configuration.seed),
            .entity = try .init(allocator, deps.players),
            .tracked = tracked,
            .audiences = try .init(allocator, 2, deps.players.records.len),
            .bodies = try deps.visibility.createLayer(),
        };
        self.audiences.row(0).fill();
        try deps.damage.onDeath(.init(PlayerDeath, self, onDeath));
        try deps.player_ticks.on(.connection, .init(PlayerDeath, self, turn));
        return self;
    }

    /// ServerPlayer.die after LivingEntity.die's sound.
    fn onDeath(self: *PlayerDeath, slot: usize) !void {
        const player = &self.deps.players.records[slot];
        const handle = player.handle.?;
        // The death screen, with the message when the rule shows it, and the message to everyone.
        const buffer = &self.message;
        const show = self.deps.player_states.config.show_death_messages;
        const message = if (show) try self.deps.damage.deathMessage(slot, buffer) else try component.plain(buffer, "");
        _ = self.deps.players.sendPacket(writeCombatKill, player.protocol, handle, .{ entity_effects.playerId(slot), message });
        if (show and !self.deps.chat.broadcastComponentTo(.{ .players = self.deps.visibility.announcements.filter(handle, self.audiences.row(0).view(), self.audiences.row(1)) }, message))
            std.log.warn("event=death_message_dropped player={d}", .{slot});
        // Player.dropEquipment: a spectator keeps everything, as does everyone by the rule.
        const state = self.deps.player_states.of(player);
        if (!self.deps.player_states.config.keep_inventory and state.gamemode != .spectator) try self.dropAll(slot);
        player.last_death = .{ .world = player.world, .position = .{ mth.floor(player.position.x), mth.floor(player.position.y), mth.floor(player.position.z) } };
    }

    /// Player.destroyVanishingCursedItems, then Inventory.dropAll: each stack thrown a random way
    /// from just under the eyes, picked up by no one for 2 seconds.
    fn dropAll(self: *PlayerDeath, slot: usize) !void {
        const player = &self.deps.players.records[slot];
        var slots: [drop_order.len]inventories.Slot = undefined;
        for (&slots, drop_order) |*at, index| at.* = .{ .owner = player.uuid, .index = index };
        var contents: [drop_order.len]inventories.Contents = undefined;
        try self.deps.inventories.getMany(&slots, &contents);
        var edits: [drop_order.len]inventories.Edit = undefined;
        var edited: usize = 0;
        var requests: [drop_order.len]ItemEntities.Spawn = undefined;
        var requested: usize = 0;
        const random = self.random.random();
        for (slots, contents) |at, value| {
            const stack = value.stack orelse continue;
            edits[edited] = .{ .slot = at, .revision = value.revision, .stack = null };
            edited += 1;
            if (try self.vanishes(stack)) continue;
            const speed = random.float(f32) * 0.5;
            const angle = random.float(f32) * std.math.pi * 2;
            requests[requested] = .{
                .world = player.world,
                .position = .{ player.position.x, player.position.y + 1.62 - 0.3, player.position.z },
                .velocity = .{ -mth.sin(angle) * speed, 0.2, mth.cos(angle) * speed },
                .stack = stack,
                .metadata = .{ .pickup_delay = 40 },
            };
            requested += 1;
        }
        if (edited == 0) return;
        const committed = try self.deps.inventories.editMany(edits[0..edited]);
        assert(committed);
        var ids: [drop_order.len]entities.Id = undefined;
        if (requested > 0) try self.deps.dropped.createMany(requests[0..requested], ids[0..requested]);
        self.deps.menus.changed(slot);
    }

    /// EnchantmentHelper.has of prevent_equipment_drop: Curse of Vanishing.
    fn vanishes(self: *PlayerDeath, stack: inventories.Stack) !bool {
        const pinned = try self.deps.items.acquire(stack);
        defer pinned.release();
        return self.deps.enchantments.effects.prevents(pinned.view, null, .equipment_drop);
    }

    /// LivingEntity.tickDeath: a second after death the body puffs away, as the player is removed
    /// from the world, and it is seen again once the player respawns.
    fn turn(self: *PlayerDeath, slots: []const usize) !void {
        for (slots) |slot| {
            const player = &self.deps.players.records[slot];
            const handle = player.handle orelse continue;
            const tracked = &self.tracked[slot];
            if (tracked.generation != handle.generation) {
                // Exclusions of a connection end with it.
                tracked.* = .{ .generation = handle.generation, .life = player.life };
            } else if (tracked.life != player.life) {
                if (tracked.hidden) try self.bodies.updateMany(&.{.{ .subjects = &.{handle}, .channels = &.{self.deps.visibility.player_entity}, .excluded = false }});
                tracked.* = .{ .generation = handle.generation, .life = player.life };
            }
            if (player.stage != .ready or self.deps.player_states.of(player).health > 0 or tracked.hidden) continue;
            tracked.ticks += 1;
            if (tracked.ticks < 20) continue;
            self.entity.send(self.deps.replication.viewers(slot), slot, .{ .status = .{ .id = entity_effects.playerId(slot), .status = 60 } });
            try self.bodies.updateMany(&.{.{ .subjects = &.{handle}, .channels = &.{self.deps.visibility.player_entity}, .excluded = true }});
            tracked.hidden = true;
        }
    }

    fn writeCombatKill(packet: wire_1_21_5.play.toClient.packet_death_combat_event.Writer, player: i32, message: []const u8) ![]u8 {
        return (try (try packet.playerId(player)).message(message)).finish();
    }
};

test "inventory drops in vanilla's order" {
    try std.testing.expectEqual(@as(u16, 36), drop_order[0]);
    try std.testing.expectEqual(@as(u16, 44), drop_order[8]);
    try std.testing.expectEqual(@as(u16, 9), drop_order[9]);
    try std.testing.expectEqual(@as(u16, 35), drop_order[35]);
    try std.testing.expectEqual(@as(u16, 45), drop_order[36]);
    try std.testing.expectEqual(@as(u16, 8), drop_order[37]);
    try std.testing.expectEqual(@as(u16, 5), drop_order[40]);
}
