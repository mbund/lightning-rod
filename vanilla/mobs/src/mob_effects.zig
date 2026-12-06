//! LivingEntity's effects on mobs: what a mob has, kept as a rare part over the shared effect
//! store, ticked in LivingEntity.baseTick, read by its damage, attributes and movement, and shown
//! to whoever tracks it as the swirl, its ambience and its flags.

const std = @import("std");
const game_data = @import("game_data");
const survival = @import("vanilla_survival");
const effects = survival.effects;
const status_effects = survival.status_effects;
const EffectLook = @import("players").player_state.EffectLook;
const mob_state = @import("mob.zig");
const Mobs = @import("mobs.zig").Mobs;

const Mob = mob_state.Mob;
const Instance = effects.Instance;
const ids = effects.ids;
const none = effects.none;

/// LivingEntity.canBeAffected: the types the entity type tags name ignore poison and
/// regeneration.
pub fn canBeAffected(mobs: *const Mobs, mob: Mob, effect: u8) bool {
    if (mobs.ignoresPoisonAndRegen(mob.entity.species)) return effect != ids.poison and effect != ids.regeneration;
    return true;
}

pub fn has(mobs: *const Mobs, mob: Mob, effect: u8) bool {
    const part = mob.part(.effects) orelse return false;
    return mobs.effect_store.has(part.head, effect);
}

pub fn amplifier(mobs: *const Mobs, mob: Mob, effect: u8) ?u8 {
    const part = mob.part(.effects) orelse return null;
    return mobs.effect_store.amplifier(part.head, effect);
}

/// LivingEntity.getAbsorptionAmount.
pub fn absorption(mob: Mob) f32 {
    const part = mob.part(.effects) orelse return 0;
    return part.absorption;
}

/// LivingEntity.addEffect. True when anything changed.
pub fn add(mobs: *Mobs, mob: Mob, instance: Instance) !bool {
    std.debug.assert(instance.effect < effects.count);
    if (!canBeAffected(mobs, mob, instance.effect)) return false;
    const part = mob.part(.effects) orelse try mob.put(.effects, .{ .head = none, .look = 0 });
    const result = try mobs.effect_store.add(&part.head, instance);
    if (result) |change| try changed(mobs, mob, mobs.effect_store.find(part.head, instance.effect).?.*, change);
    // MobEffectInstance.onEffectStarted, whether or not it took: absorption fills to its level.
    if (instance.effect == ids.absorption) {
        const level: f32 = @floatFromInt(4 * (@as(i32, instance.amplifier) + 1));
        part.absorption = @min(@max(part.absorption, level), maxAbsorption(mobs, mob));
    }
    settle(mob);
    return result != null;
}

/// LivingEntity.removeEffect. True when the mob had it.
pub fn remove(mobs: *Mobs, mob: Mob, effect: u8) !bool {
    const part = mob.part(.effects) orelse return false;
    const removed = mobs.effect_store.remove(&part.head, effect) orelse return false;
    try changed(mobs, mob, removed, .removed);
    settle(mob);
    return true;
}

/// LivingEntity.removeAllEffects. True when the mob had any.
pub fn clear(mobs: *Mobs, mob: Mob) !bool {
    var any = false;
    while (mob.part(.effects)) |part| {
        if (part.head == none) break;
        _ = try remove(mobs, mob, mobs.effect_store.instance(part.head).effect);
        any = true;
    }
    return any;
}

/// The part goes once nothing is left in it.
fn settle(mob: Mob) void {
    const part = mob.part(.effects) orelse return;
    if (part.head == none and part.absorption == 0) mob.drop(.effects);
}

/// LivingEntity.tickEffects, in LivingEntity.baseTick.
pub fn tick(mobs: *Mobs, mob: Mob) !void {
    const part = mob.part(.effects) orelse return;
    if (part.head != none) {
        var context: Context = .{ .mobs = mobs, .mob = mob };
        const owner: effects.Owner = .init(Context, &context, Context.onApply, Context.onChanged);
        _ = try mobs.effect_store.tick(&part.head, 0, mob.idle.tick_count, owner);
    }
    settle(mob);
}

const Context = struct {
    mobs: *Mobs,
    mob: Mob,

    fn onApply(self: *Context, _: u32, effect: u8, level: u8) !bool {
        return applyTick(self.mobs, self.mob, effect, level);
    }

    fn onChanged(self: *Context, _: u32, instance: Instance, change: effects.Change) !void {
        return changed(self.mobs, self.mob, instance, change);
    }
};

/// MobEffect.applyEffectTick on a mob. Hunger and saturation are a player's alone.
fn applyTick(mobs: *Mobs, mob: Mob, effect: u8, level: u8) !bool {
    const inverted = mobs.invertedHealAndHarm(mob.entity.species);
    switch (effect) {
        ids.regeneration => if (mob.living.health < maxHealth(mobs, mob)) heal(mobs, mob, 1),
        ids.poison => if (mob.living.health > 1) {
            _ = try mobs.hurt(mob, .{ .type = .magic }, 1);
        },
        ids.wither => _ = try mobs.hurt(mob, .{ .type = .wither }, 1),
        // HealOrHarmMobEffect: the undead are hurt by healing and healed by harming.
        ids.instant_health, ids.instant_damage => if ((effect == ids.instant_damage) == inverted) {
            heal(mobs, mob, @floatFromInt(@max(status_effects.shifted(4, level), 0)));
        } else {
            _ = try mobs.hurt(mob, .{ .type = .magic }, @floatFromInt(status_effects.shifted(6, level)));
        },
        ids.absorption => return absorption(mob) > 0,
        else => {},
    }
    return true;
}

/// LivingEntity.heal: health up to its most, for the living.
pub fn heal(mobs: *const Mobs, mob: Mob, amount: f32) void {
    if (mob.living.health <= 0) return;
    mob.living.health = std.math.clamp(mob.living.health + amount, 0, maxHealth(mobs, mob));
}

/// LivingEntity.onEffectAdded, onEffectUpdated and onEffectsRemoved: what it shows changes, and
/// health and absorption stay within the attributes the effects set.
fn changed(mobs: *Mobs, mob: Mob, _: Instance, change: effects.Change) !void {
    if (change == .resent) return;
    // What an effect changes the resting path does not follow: the mob takes its full tick.
    mobs.rouseMob(mob);
    const part = mob.part(.effects).?;
    const seen = mobs.effect_store.appearance(part.head);
    part.invisible = seen.invisible;
    part.glowing = seen.glowing;
    part.ambient = seen.ambient;
    part.look = mobs.nextEffectLook();
    // LivingEntity.onAttributeUpdated, then refreshDirtyAttributes.
    const most = maxHealth(mobs, mob);
    if (mob.living.health > most) mob.living.health = most;
    part.absorption = @min(part.absorption, maxAbsorption(mobs, mob));
}

/// The swirl and ambience a mob's effects show, as its data sends them.
pub fn look(mobs: *const Mobs, mob: Mob) EffectLook {
    var result: EffectLook = .{};
    const part = mob.part(.effects) orelse return result;
    const seen = mobs.effect_store.appearance(part.head);
    result.count = seen.particle_count;
    for (seen.particles[0..seen.particle_count], result.particles[0..seen.particle_count]) |particle, *shown| shown.* = .{ .kind = status_effects.swirl_particles[particle.effect], .color = particle.color() };
    result.ambient = seen.ambient;
    result.revision = part.look;
    return result;
}

/// What a mob's effects add to an attribute, as AttributeInstance sums its modifiers by
/// operation: each effect's modifiers times its level.
pub fn modifiers(mobs: *const Mobs, mob: Mob, name: []const u8, add_value: *f64, base_scale: *f64, total_scale: *f64) void {
    const part = mob.part(.effects) orelse return;
    var node = effects.Store.first(part.head);
    while (node != none) : (node = mobs.effect_store.next(node)) {
        const instance = mobs.effect_store.instance(node);
        const effect = game_data.physics.effect(instance.effect);
        const level: f64 = @floatFromInt(@as(i32, instance.amplifier) + 1);
        for (0..effect.modifierCount()) |at| {
            const modifier = effect.modifier(@intCast(at));
            if (!std.mem.eql(u8, modifier.attribute, name)) continue;
            switch (modifier.operation) {
                .add_value => add_value.* += modifier.amount * level,
                .add_multiplied_base => base_scale.* += modifier.amount * level,
                .add_multiplied_total => total_scale.* *= 1 + modifier.amount * level,
            }
        }
    }
}

/// LivingEntity.getMaxHealth, health boost's included.
pub fn maxHealth(mobs: *const Mobs, mob: Mob) f32 {
    return @floatCast(@import("mob_combat.zig").attribute(mobs, mob, .max_health, "minecraft:max_health", 1024));
}

/// LivingEntity.getMaxAbsorption: what absorption adds to a base of none.
fn maxAbsorption(mobs: *const Mobs, mob: Mob) f32 {
    var add_value: f64 = 0;
    var base_scale: f64 = 0;
    var total_scale: f64 = 1;
    modifiers(mobs, mob, "minecraft:max_absorption", &add_value, &base_scale, &total_scale);
    return @floatCast(std.math.clamp(add_value * (1 + base_scale) * total_scale, 0, 2048));
}

/// LivingEntity.getJumpBoostPower.
pub fn jumpBoostPower(mobs: *const Mobs, mob: Mob) f32 {
    const level = amplifier(mobs, mob, ids.jump_boost) orelse return 0;
    return 0.1 * @as(f32, @floatFromInt(@as(i32, level) + 1));
}

// Saving.

/// A mob's effects row: absorption, then the effects as the store encodes them.
pub const row_header = 4;
pub const max_row_bytes = row_header + effects.max_encoded_bytes;

pub fn encodeRow(mobs: *const Mobs, part: mob_state.Effects, out: *[max_row_bytes]u8) []const u8 {
    std.mem.writeInt(u32, out[0..4], @bitCast(part.absorption), .little);
    const body = mobs.effect_store.encode(part.head, out[row_header..]);
    return out[0 .. row_header + body.len];
}

/// The part a row makes, its chain in the store.
pub fn decodeRow(mobs: *Mobs, bytes: []const u8) !mob_state.Effects {
    if (bytes.len < row_header) return error.CorruptMob;
    const amount: f32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
    if (!std.math.isFinite(amount) or amount < 0) return error.CorruptMob;
    var part: mob_state.Effects = .{ .head = none, .look = 0, .absorption = amount };
    try mobs.effect_store.decode(&part.head, bytes[row_header..]);
    const seen = mobs.effect_store.appearance(part.head);
    part.invisible = seen.invisible;
    part.glowing = seen.glowing;
    part.ambient = seen.ambient;
    if (part.head != none) part.look = mobs.nextEffectLook();
    return part;
}

// The /effect command's reach.

const effect_commands = survival.effect_commands;

/// What the /effect command reaches of mobs: one by uuid, or every one in memory for @e.
pub fn commandTargets(mobs: *Mobs) effect_commands.Others {
    return .{ .context = mobs, .one = commandOne, .every = commandEvery };
}

fn commandChange(mobs: *Mobs, mob: Mob, change: effect_commands.Change) !bool {
    return switch (change) {
        .give => |instance| add(mobs, mob, instance),
        .remove => |which| remove(mobs, mob, which),
        .clear => clear(mobs, mob),
    };
}

fn commandOne(context: *anyopaque, uuid: u128, change: effect_commands.Change) !?bool {
    const mobs: *Mobs = @ptrCast(@alignCast(context));
    for (0..mobs.active.count) |at| {
        const index: u32 = @intCast(mobs.active.at(at));
        if (mobs.rows.ref(index).field("entity").uuid != uuid) continue;
        const mob = (try mobs.get(mobs.rows.ref(index).field("entity").id)) orelse return null;
        if (mob.entity.removed or !mob.alive()) return null;
        return try commandChange(mobs, mob, change);
    }
    return null;
}

fn commandEvery(context: *anyopaque, change: effect_commands.Change) !effect_commands.Reached {
    const mobs: *Mobs = @ptrCast(@alignCast(context));
    var reached: effect_commands.Reached = .{};
    for (0..mobs.active.count) |at| {
        const index: u32 = @intCast(mobs.active.at(at));
        const entity = mobs.rows.ref(index).field("entity");
        if (entity.removed) continue;
        const mob = (try mobs.get(entity.id)) orelse continue;
        if (!mob.alive()) continue;
        reached.targets += 1;
        if (try commandChange(mobs, mob, change)) reached.changed += 1;
    }
    return reached;
}
