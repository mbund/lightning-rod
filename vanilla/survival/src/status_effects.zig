//! Players' status effects, as LivingEntity and ServerPlayer keep them: added and merged, ticked
//! in the player's turn, told to its client, shown to everyone as its swirl and flags, felt in
//! its attributes, damage and falls, saved with the player, and gone with a death.

const std = @import("std");
const game_data = @import("game_data");
const entities = @import("entities");
const records = @import("records");
const storage = @import("storage");
const packets = @import("minecraft_packets");
const sessions = @import("sessions");
const Players = @import("players").players.Players;
const Player = Players.Player;
const EffectLook = @import("players").player_state.EffectLook;
const player_ticks = @import("players").player_ticks;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const Replication = @import("replication").replication.Replication;
const wire_1_21_5 = @import("wire_1_21_5");
const effects = @import("effects.zig");
const PlayerDamage = @import("player_damage.zig").PlayerDamage;
const FallDamage = @import("fall_damage.zig").FallDamage;

const assert = std.debug.assert;
const ids = effects.ids;
const Instance = effects.Instance;
const none = effects.none;

/// The particle each effect's swirl shows, by effect.
pub const swirl_particles = blk: {
    @setEvalBranchQuota(1_000_000);
    var kinds: [effects.count]packets.Particle = undefined;
    for (&kinds, 0..) |*kind, effect| {
        const name = game_data.physics.effect(effect).particle;
        kind.* = std.meta.stringToEnum(packets.Particle, name["minecraft:".len..]) orelse @compileError("no particle for " ++ name);
    }
    break :blk kinds;
};

/// HealOrHarmMobEffect's amounts: Java's `base << amplifier`, which shifts by the amplifier's low
/// five bits and may overflow.
pub fn shifted(base: i32, amplifier: u8) i32 {
    return @bitCast(@as(u32, @bitCast(base)) << @intCast(amplifier & 31));
}

pub const StatusEffects = struct {
    pub const id = "minecraft:status_effects";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *PlayerStates,
        player_ticks: *player_ticks.PlayerTicks,
        entities: *entities.Entities,
        attributes: *EquipmentAttributes,
        damage: *PlayerDamage,
        falls: *FallDamage,
        replication: *Replication,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
    };

    /// What the plugin keeps of a player slot beside its effects.
    const Tracked = struct {
        uuid: u128 = 0,
        generation: u32 = 0,
        life: u32 = 0,
        /// Whether its client was told every effect of this life.
        synced: bool = false,
        /// Whether the player lay dead at its last turn: a new life after it starts with none.
        dead: bool = false,
        /// Entity.tickCount, which paces infinite effects.
        age: i32 = 0,
        /// Whether its row changed since it was written.
        unsaved: bool = false,
        /// The look's revision its own client was told.
        look_sent: u32 = 0,
    };

    /// A saved row: its version, the absorption, then the effects.
    const row_version = 1;
    const row_header = 1 + 4;
    pub const max_row_bytes = row_header + effects.max_encoded_bytes;
    /// Rows read or written at once.
    const batch_rows = 8;

    deps: Dependencies,
    store: effects.Store,
    heads: []u32,
    tracked: []Tracked,
    table: records.Table,
    /// Rows as they are read and written, `batch_rows` at most.
    rows: []u8,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*StatusEffects {
        return allocate(allocator, configuration, deps);
    }

    /// Rows are read only as players arrive, so a reload reserves the plugin without storage.
    pub fn allocate(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*StatusEffects {
        const self = try allocator.create(StatusEffects);
        const heads = try allocator.alloc(u32, deps.players.records.len);
        @memset(heads, none);
        const tracked = try allocator.alloc(Tracked, deps.players.records.len);
        @memset(tracked, .{});
        self.* = .{
            .deps = deps,
            .store = try .init(allocator, &deps.entities.pool),
            .heads = heads,
            .tracked = tracked,
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .rows = try allocator.alloc(u8, batch_rows * max_row_bytes),
        };
        try deps.players.observePresence(StatusEffects, self, onPresence);
        try deps.player_ticks.on(.connection, .init(StatusEffects, self, turn));
        try deps.damage.useEffects(.init(StatusEffects, self, fireResistant, resistance));
        return self;
    }

    fn owner(self: *StatusEffects) effects.Owner {
        return .init(StatusEffects, self, apply, changed);
    }

    // What other rules ask and do.

    pub fn has(self: *const StatusEffects, slot: usize, effect: u8) bool {
        return self.store.has(self.heads[slot], effect);
    }

    pub fn amplifier(self: *const StatusEffects, slot: usize, effect: u8) ?u8 {
        return self.store.amplifier(self.heads[slot], effect);
    }

    /// LivingEntity.addEffect for a player, who can be affected by anything. True when anything
    /// changed.
    pub fn add(self: *StatusEffects, slot: usize, instance: Instance) !bool {
        assert(instance.effect < effects.count);
        const result = try self.store.add(&self.heads[slot], instance);
        if (result) |change| try self.changed(@intCast(slot), self.store.find(self.heads[slot], instance.effect).?.*, change);
        // MobEffectInstance.onEffectStarted, whether or not it took: absorption fills to its level.
        if (instance.effect == ids.absorption) {
            const player = &self.deps.players.records[slot];
            const state = self.deps.player_states.of(player);
            const level: f32 = @floatFromInt(4 * (@as(i32, instance.amplifier) + 1));
            self.deps.player_states.setAbsorption(player, @min(@max(state.absorption, level), try self.maxAbsorption(slot)));
        }
        return result != null;
    }

    /// LivingEntity.removeEffect. True when the player had it.
    pub fn remove(self: *StatusEffects, slot: usize, effect: u8) !bool {
        const removed = self.store.remove(&self.heads[slot], effect) orelse return false;
        try self.changed(@intCast(slot), removed, .removed);
        return true;
    }

    /// LivingEntity.removeAllEffects. True when the player had any.
    pub fn clear(self: *StatusEffects, slot: usize) !bool {
        var any = false;
        while (self.heads[slot] != none) {
            const effect = self.store.instance(self.heads[slot]).effect;
            _ = try self.remove(slot, effect);
            any = true;
        }
        return any;
    }

    /// MobEffect.applyInstantenousEffect on a player: instant health and damage scaled, as a
    /// potion's are, and the rest as one tick of theirs. `source` is the player who caused it.
    pub fn applyInstant(self: *StatusEffects, slot: usize, effect: u8, level: u8, scale: f64, source: ?usize) !void {
        switch (effect) {
            ids.instant_health => {
                const amount: i32 = @intFromFloat(scale * @as(f64, @floatFromInt(shifted(4, level))) + 0.5);
                self.deps.player_states.heal(&self.deps.players.records[slot], @floatFromInt(amount));
            },
            ids.instant_damage => {
                const amount: i32 = @intFromFloat(scale * @as(f64, @floatFromInt(shifted(6, level))) + 0.5);
                _ = try self.deps.damage.hurt(slot, if (source) |by| .{ .type = .indirect_magic, .attacker = by } else .{ .type = .magic }, @floatFromInt(amount));
            },
            else => _ = try self.apply(@intCast(slot), effect, level),
        }
    }

    // The effects' work on a player.

    /// MobEffect.applyEffectTick on a player.
    fn apply(self: *StatusEffects, slot: u32, effect: u8, level: u8) !bool {
        const player = &self.deps.players.records[slot];
        const state = self.deps.player_states.of(player);
        switch (effect) {
            ids.regeneration => if (state.health < state.max_health) self.deps.player_states.heal(player, 1),
            ids.poison => if (state.health > 1) {
                _ = try self.deps.damage.hurt(slot, .{ .type = .magic }, 1);
            },
            ids.wither => _ = try self.deps.damage.hurt(slot, .{ .type = .wither }, 1),
            ids.hunger => self.deps.player_states.exhaust(player, 0.005 * @as(f32, @floatFromInt(@as(i32, level) + 1))),
            ids.saturation => state.food.eatModified(@as(i32, level) + 1, 1.0),
            ids.instant_health => self.deps.player_states.heal(player, @floatFromInt(@max(shifted(4, level), 0))),
            ids.instant_damage => _ = try self.deps.damage.hurt(slot, .{ .type = .magic }, @floatFromInt(shifted(6, level))),
            ids.absorption => return state.absorption > 0,
            else => {},
        }
        return true;
    }

    /// LivingEntity.onEffectAdded, onEffectUpdated and onEffectsRemoved, with ServerPlayer's
    /// packets: the attributes follow, and the client is told.
    fn changed(self: *StatusEffects, slot: u32, instance: Instance, change: effects.Change) !void {
        const tracked = &self.tracked[slot];
        tracked.unsaved = true;
        switch (change) {
            .added, .updated => self.deps.attributes.setEffect(slot, instance.effect, instance.amplifier),
            .removed => self.deps.attributes.setEffect(slot, instance.effect, null),
            .resent => {},
        }
        if (change != .resent) try self.refresh(slot);
        const player = &self.deps.players.records[slot];
        if (!tracked.synced) return;
        const handle = player.handle orelse return;
        const entity_id: i32 = @intCast(slot + 1);
        _ = switch (change) {
            .added => self.deps.players.sendPacket(writeUpdate, player.protocol, handle, .{ entity_id, instance, true }),
            .updated, .resent => self.deps.players.sendPacket(writeUpdate, player.protocol, handle, .{ entity_id, instance, false }),
            .removed => self.deps.players.sendPacket(writeRemove, player.protocol, handle, .{ entity_id, instance.effect }),
        };
    }

    /// LivingEntity.updateInvisibilityStatus, updateGlowingStatus and refreshDirtyAttributes: the
    /// flags and swirl the effects show, and health and absorption no more than their maximums.
    fn refresh(self: *StatusEffects, slot: u32) !void {
        const player = &self.deps.players.records[slot];
        const state = self.deps.player_states.of(player);
        const seen = self.store.appearance(self.heads[slot]);
        // ServerPlayer.updateInvisibilityStatus: a spectator is invisible with no swirl.
        const spectator = state.gamemode == .spectator;
        var flags = player.flags;
        flags.invisible = spectator or seen.invisible;
        flags.glowing = seen.glowing;
        if (@as(u8, @bitCast(flags)) != @as(u8, @bitCast(player.flags))) {
            player.flags = flags;
            player.revision += 1;
        }
        var look = player.effect_look;
        look.count = if (spectator) 0 else seen.particle_count;
        for (seen.particles[0..look.count], look.particles[0..look.count]) |particle, *shown| shown.* = .{ .kind = swirl_particles[particle.effect], .color = particle.color() };
        look.ambient = !spectator and seen.ambient;
        var same = look.count == player.effect_look.count and look.ambient == player.effect_look.ambient;
        if (same) for (look.slice(), player.effect_look.slice()) |now, before| {
            if (now.kind != before.kind or now.color != before.color) same = false;
        };
        if (!same) {
            look.revision +%= 1;
            if (look.revision == 0) look.revision = 1;
            player.effect_look = look;
        }
        // LivingEntity.onAttributeUpdated.
        state.max_health = @floatCast(try self.deps.attributes.value(slot, "minecraft:max_health"));
        if (state.health > state.max_health) state.health = state.max_health;
        const ceiling = try self.maxAbsorption(slot);
        if (state.absorption > ceiling) self.deps.player_states.setAbsorption(player, ceiling);
    }

    fn maxAbsorption(self: *StatusEffects, slot: usize) !f32 {
        return @floatCast(try self.deps.attributes.value(slot, "minecraft:max_absorption"));
    }

    fn fireResistant(self: *StatusEffects, slot: usize) bool {
        return self.has(slot, ids.fire_resistance);
    }

    fn resistance(self: *StatusEffects, slot: usize) ?u8 {
        return self.amplifier(slot, ids.resistance);
    }

    /// LivingEntity.tickEffects in ServerPlayer.doTick's turn, after what it says of a death or
    /// a new life: the client told everything once it is ready, slow falling and levitation
    /// keeping falls from counting, and its own client shown what others see.
    fn turn(self: *StatusEffects, slots: []const usize) !void {
        for (slots) |slot| {
            const player = &self.deps.players.records[slot];
            const handle = player.handle orelse continue;
            const tracked = &self.tracked[slot];
            if (tracked.generation != handle.generation) {
                tracked.generation = handle.generation;
                tracked.life = player.life;
                tracked.synced = false;
                tracked.look_sent = 0;
            }
            if (tracked.life != player.life) {
                // A new ServerPlayer after a death has no effects, and its client none either.
                if (tracked.dead) {
                    tracked.synced = false;
                    self.store.clear(&self.heads[slot]);
                    self.deps.attributes.clearEffects(slot);
                    tracked.unsaved = true;
                    try self.refresh(@intCast(slot));
                }
                tracked.life = player.life;
                tracked.synced = false;
                tracked.look_sent = 0;
            }
            if (player.stage != .ready) continue;
            if (!tracked.synced) {
                // PlayerList.placeNewPlayer and changeDimension tell every effect again.
                var node = effects.Store.first(self.heads[slot]);
                while (node != none) : (node = self.store.next(node)) {
                    _ = self.deps.players.sendPacket(writeUpdate, player.protocol, handle, .{ @as(i32, @intCast(slot + 1)), self.store.instance(node), false });
                }
                tracked.synced = true;
            }
            tracked.age +%= 1;
            if (self.heads[slot] != none) {
                if (try self.store.tick(&self.heads[slot], @intCast(slot), tracked.age, self.owner())) try self.refresh(@intCast(slot));
                tracked.unsaved = true;
                // LivingEntity.aiStep: slow falling and levitation keep a fall from counting.
                if (self.has(slot, ids.slow_falling) or self.has(slot, ids.levitation)) self.deps.falls.reset(slot);
            }
            if (player.effect_look.revision != tracked.look_sent and self.deps.replication.sendOwnLook(slot)) tracked.look_sent = player.effect_look.revision;
            tracked.dead = self.deps.player_states.of(player).health <= 0;
        }
    }

    // Saving.

    fn rowKey(uuid: u128) [16]u8 {
        var key: [16]u8 = undefined;
        std.mem.writeInt(u128, &key, uuid, .big);
        return key;
    }

    /// The row of a player's effects and absorption, into `out`.
    fn encodeRow(self: *StatusEffects, slot: usize, out: *[max_row_bytes]u8) []const u8 {
        out[0] = row_version;
        std.mem.writeInt(u32, out[1..5], @bitCast(self.deps.player_states.records[slot].absorption), .little);
        const body = self.store.encode(self.heads[slot], out[row_header..]);
        return out[0 .. row_header + body.len];
    }

    fn decodeRow(self: *StatusEffects, slot: usize, bytes: []const u8) !void {
        if (bytes.len < row_header or bytes[0] != row_version) return error.CorruptEffects;
        const absorption: f32 = @bitCast(std.mem.readInt(u32, bytes[1..5], .little));
        if (!std.math.isFinite(absorption) or absorption < 0) return error.CorruptEffects;
        try self.store.decode(&self.heads[slot], bytes[row_header..]);
        self.deps.attributes.clearEffects(slot);
        var node = effects.Store.first(self.heads[slot]);
        while (node != none) : (node = self.store.next(node)) {
            const instance = self.store.instance(node);
            self.deps.attributes.setEffect(slot, instance.effect, instance.amplifier);
        }
        self.deps.player_states.setAbsorption(&self.deps.players.records[slot], absorption);
    }

    fn onPresence(self: *StatusEffects, events: []const sessions.Event) !void {
        var keys: [batch_rows][16]u8 = undefined;
        var reads: [batch_rows]records.Get = undefined;
        var writes: [batch_rows]records.Write = undefined;
        var lengths: [batch_rows]?usize = undefined;
        var begin: usize = 0;
        while (begin < events.len) {
            const kind = std.meta.activeTag(events[begin]);
            var end = begin;
            while (end < events.len and end - begin < batch_rows and std.meta.activeTag(events[end]) == kind) end += 1;
            const batch = events[begin..end];
            begin = end;
            switch (kind) {
                .joined => {
                    for (batch, 0..) |event, index| {
                        keys[index] = rowKey(event.joined.uuid);
                        reads[index] = .{ .key = &keys[index], .destination = self.rows[index * max_row_bytes ..][0..max_row_bytes] };
                    }
                    try self.table.getBatch(reads[0..batch.len], lengths[0..batch.len]);
                    for (batch, 0..) |event, index| {
                        const slot = event.joined.handle.index;
                        self.store.clear(&self.heads[slot]);
                        self.tracked[slot] = .{ .uuid = event.joined.uuid, .generation = event.joined.handle.generation, .life = self.deps.players.records[slot].life };
                        self.deps.attributes.clearEffects(slot);
                        if (lengths[index]) |length| try self.decodeRow(slot, self.rows[index * max_row_bytes ..][0..length]);
                    }
                },
                .left => {
                    var count: usize = 0;
                    for (batch) |event| {
                        const slot = event.left.index;
                        const tracked = &self.tracked[slot];
                        if (tracked.uuid != 0 and tracked.unsaved) {
                            keys[count] = rowKey(tracked.uuid);
                            writes[count] = .{ .key = &keys[count], .value = self.encodeRow(slot, self.rows[count * max_row_bytes ..][0..max_row_bytes]) };
                            count += 1;
                        }
                        self.store.clear(&self.heads[slot]);
                        self.deps.attributes.clearEffects(slot);
                        tracked.* = .{};
                    }
                    try self.table.putBatch(writes[0..count]);
                },
                .ready, .input => {},
            }
        }
    }

    pub fn checkpoint(self: *StatusEffects, space: storage.Space) !void {
        errdefer space.fail();
        const table = records.Table.init(space, self.deps.record_workspaces.resources);
        var keys: [batch_rows][16]u8 = undefined;
        var writes: [batch_rows]records.Write = undefined;
        var count: usize = 0;
        for (self.deps.players.activeSlots()) |slot| {
            const tracked = &self.tracked[slot];
            if (tracked.uuid == 0 or !tracked.unsaved) continue;
            if (count == batch_rows) {
                try table.putBatch(writes[0..count]);
                count = 0;
            }
            keys[count] = rowKey(tracked.uuid);
            writes[count] = .{ .key = &keys[count], .value = self.encodeRow(slot, self.rows[count * max_row_bytes ..][0..max_row_bytes]) };
            count += 1;
            tracked.unsaved = false;
        }
        if (count != 0) try table.putBatch(writes[0..count]);
    }

    // Packets.

    /// ClientboundUpdateMobEffectPacket.
    fn writeUpdate(packet: wire_1_21_5.play.toClient.packet_update_mob_effect.Writer, mapping: packets.Registry, entity_id: i32, instance: Instance, blend: bool) ![]u8 {
        const effect = try (try packet.entityId(entity_id)).effect(try mapping.effectId(instance.effect));
        return (try (try (try effect.effectAmplifier(instance.amplifier)).effectDurationTicks(instance.duration)).flags(@bitCast(instance.packetFlags(blend)))).finish();
    }

    /// ClientboundRemoveMobEffectPacket.
    fn writeRemove(packet: wire_1_21_5.play.toClient.packet_remove_mob_effect.Writer, mapping: packets.Registry, entity_id: i32, effect: u8) ![]u8 {
        return (try (try packet.entityId(entity_id)).effect(try mapping.effectId(effect))).finish();
    }
};

test "every effect's swirl has a particle the server can send" {
    try std.testing.expectEqual(packets.Particle.entity_effect, swirl_particles[ids.speed]);
    try std.testing.expectEqual(@as(i32, 4 << 3), shifted(4, 3));
    try std.testing.expectEqual(@as(i32, 4 << 1), shifted(4, 33));
}
