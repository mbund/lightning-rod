//! LivingEntity.hurtServer for mobs, with Animal.actuallyHurt: invulnerability frames,
//! knockback away from where the damage came from, hurt and death sounds, damage events for
//! viewers, and death with its loot and experience.

const std = @import("std");
const game_data = @import("game_data");
const mth = @import("vanilla_bodies").mth;
const living = @import("living.zig");
const targets = @import("targets.zig");
const mob_equipment = @import("mob_equipment.zig");
const mob_combat = @import("mob_combat.zig");
const armor = @import("vanilla_survival").armor;
const Flags = @import("vanilla_survival").damage_types.Flags;
const mob_state = @import("mob.zig");
const mob_effects = @import("mob_effects.zig");
const effect_ids = @import("vanilla_survival").effects.ids;
const Mobs = @import("mobs.zig").Mobs;

const Mob = mob_state.Mob;

pub fn hurt(mobs: *Mobs, mob: Mob, damage: mob_state.Damage, amount: f32) !bool {
    const flags = mobs.damageFlags(damage.type);
    // LivingEntity.isInvulnerableTo: removed, or fire to the fire immune.
    if (mob.entity.removed) return false;
    if (flags.fire and mobs.traits(mob.entity.species).fire_immune) return false;
    if (!mob.alive()) return false;
    if (flags.fire and mob_effects.has(mobs, mob, effect_ids.fire_resistance)) return false;
    // What a hurt changes the idle and resting paths do not follow: the mob takes its full tick.
    mobs.rouseMob(mob);
    mob.idle.no_action_time = 0;
    var value = @max(amount, 0);
    if (std.math.isNan(value) or std.math.isInf(value)) value = std.math.floatMax(f32);
    var full = true;
    if (@as(f32, @floatFromInt(mob.living.invulnerable_time)) > 10.0 and !flags.bypasses_cooldown) {
        if (value <= mob.living.last_hurt) return false;
        try actuallyHurt(mobs, mob, damage, flags, value - mob.living.last_hurt);
        mob.living.last_hurt = value;
        full = false;
    } else {
        mob.living.last_hurt = value;
        mob.living.invulnerable_time = 20;
        try actuallyHurt(mobs, mob, damage, flags, value);
        mob.living.hurt_duration = 10;
        mob.living.hurt_time = 10;
    }
    targets.hurtBy(mobs, mob, damage);
    // LivingEntity.setLastHurtByPlayer, which loot and experience need for 100 ticks.
    if (damage.attacker != null) mob.living.last_hurt_by_player_time = 100;
    if (full) {
        mobs.damageEvent(mob, damage.kept());
        if (!flags.no_impact) mob.entity.hurt_marked = true;
        if (!flags.no_knockback) {
            var dx: f64 = 0;
            var dz: f64 = 0;
            if (damage.source) |source| {
                dx = source[0] - mob.motion.position[0];
                dz = source[2] - mob.motion.position[2];
            }
            mobs.knockback(mob, 0.4, dx, dz);
        }
    }
    if (!mob.alive()) {
        if (full) mobs.makeSound(mob, deathSound(mobs, mob));
        try die(mobs, mob, damage);
    } else if (full) {
        // Mob.playHurtSound resets the ambient sound's wait first.
        mob.idle.ambient_sound_time = -mobs.traits(mob.entity.species).ambient_interval;
        mobs.makeSound(mob, hurtSound(mobs, mob));
    }
    _ = try mob.put(.hurt, .{ .damage = damage.kept(), .stamp = mobs.gameTime() });
    return true;
}

/// Animal.actuallyHurt ends love, then LivingEntity.actuallyHurt takes health after the armor
/// and protection it wears, resistance, and what absorption takes first.
fn actuallyHurt(mobs: *Mobs, mob: Mob, damage: mob_state.Damage, flags: Flags, amount: f32) !void {
    var value = amount;
    const traits = mobs.traits(mob.entity.species);
    // Armor and its enchantments come from what it wears, or its kind's own: a mob without either
    // takes the hit whole.
    const armored = mob.gear.held() != 0 or traits.attribute(.armor) != 0 or traits.attribute(.armor_toughness) != 0;
    if (armored) {
        // LivingEntity.getDamageAfterArmorAbsorb. A mob's armor does not wear, as Player's does.
        if (!flags.bypasses_armor) {
            const worn = armor.armorValue(mob_combat.attribute(mobs, mob, .armor, "minecraft:armor", 30));
            const toughness: f32 = @floatCast(mob_combat.attribute(mobs, mob, .armor_toughness, "minecraft:armor_toughness", 20));
            var share = armor.effectiveness(value, worn, toughness);
            if (damage.attack) |attack| if (damage.weapon) |weapon| {
                share = std.math.clamp(try attack.armorEffectiveness(weapon, traits.entity_type, share), 0, 1);
            };
            value = armor.afterAbsorb(value, share);
        }
    }
    // LivingEntity.getDamageAfterMagicAbsorb: resistance, then the protection of what it wears.
    if (!flags.bypasses_effects) {
        if (mob_effects.amplifier(mobs, mob, effect_ids.resistance)) |level| if (!flags.bypasses_resistance) {
            const share: f32 = @floatFromInt(25 - (@as(i32, level) + 1) * 5);
            value = @max(value * share / 25.0, 0);
        };
        if (value <= 0) {
            value = 0;
        } else if (!flags.bypasses_enchantments and armored) {
            const protection = try mobs.damageProtection(mob, damage.type);
            if (protection > 0) value = armor.afterProtection(value, protection);
        }
    }
    mob.endLove();
    // Absorption takes what it can first.
    if (mob.part(.effects)) |part| {
        const left = @max(value - part.absorption, 0);
        part.absorption -= value - left;
        value = left;
    }
    if (value != 0) mob.living.health -= value;
}

/// LivingEntity.die.
fn die(mobs: *Mobs, mob: Mob, damage: mob_state.Damage) !void {
    if (mob.entity.removed or mob.living.dead) return;
    mob.living.dead = true;
    // LivingEntity.dropAllDeathLoot: loot and experience come when a player hurt the mob in the
    // last five seconds, and never from babies.
    const by_player = mob.living.last_hurt_by_player_time > 0;
    if (!mob.baby()) {
        try mobs.dropLoot(mob, damage, by_player);
        try mob_equipment.dropOnDeath(mobs, mob, damage, by_player);
    }
    if (by_player and !mob.baby()) try mobs.awardExperience(mob, experienceReward(mobs, mob));
    mobs.entityEvent(mob, 3);
}

fn hurtSound(mobs: *const Mobs, mob: Mob) []const u8 {
    return mobs.traits(mob.entity.species).definition.sounds.hurt;
}

fn deathSound(mobs: *const Mobs, mob: Mob) []const u8 {
    return mobs.traits(mob.entity.species).definition.sounds.death;
}

/// Mob.getBaseExperienceReward: an animal's one to three, or a monster's reward and one to three
/// more for each thing it still wears or holds that would not surely drop.
fn experienceReward(mobs: *Mobs, mob: Mob) i32 {
    const reward = mobs.traits(mob.entity.species).definition.experience orelse return 1 + mob.idle.random.nextIntBounded(3);
    var amount = reward;
    for (mob.gear.kinds, 0..) |kind, at| {
        if (kind == 0 or mob.gear.guaranteed & (@as(u6, 1) << @intCast(at)) != 0) continue;
        amount += 1 + mob.idle.random.nextIntBounded(3);
    }
    return amount;
}
