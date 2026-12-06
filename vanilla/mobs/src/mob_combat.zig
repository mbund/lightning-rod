//! A mob's hits: Mob.doHurtTarget for a blow, and the shot every mob with a bow looses, as
//! ProjectileUtil.getMobArrow and Projectile.spawnProjectileUsingShoot make it. And the attributes
//! a mob's gear changes, as its items' default modifiers add to its species' own.

const std = @import("std");
const game_data = @import("game_data");
const mth = @import("vanilla_bodies").mth;
const attack_effects = @import("vanilla_items").attack_effects;
const living = @import("living.zig");
const targets = @import("targets.zig");
const mob_equipment = @import("mob_equipment.zig");
const mob_state = @import("mob.zig");
const species_data = @import("species.zig");
const Mobs = @import("mobs.zig").Mobs;
const mob_effects = @import("mob_effects.zig");

const Mob = mob_state.Mob;
const Target = mob_state.Target;
const EquipmentSlot = mob_state.EquipmentSlot;

/// AttributeInstance.getValue: the species' base and what the items it holds and wears add, each
/// in the slot it counts in, and its effects, within the attribute's bounds.
pub fn attribute(mobs: *const Mobs, mob: Mob, which: species_data.Attribute, name: []const u8, maximum: f64) f64 {
    return attributeAdding(mobs, mob, which, name, maximum, 0);
}

/// An attribute with one more modifier that adds, as powder snow's frost adds to speed.
pub fn attributeAdding(mobs: *const Mobs, mob: Mob, which: species_data.Attribute, name: []const u8, maximum: f64, added: f64) f64 {
    var add: f64 = added;
    var base_scale: f64 = 0;
    var total_scale: f64 = 1;
    for (std.enums.values(EquipmentSlot)) |slot| {
        const kind = mob.gear.kind(slot);
        if (kind == 0) continue;
        for (0..game_data.physics.itemModifierCount(kind)) |index| {
            const modifier = game_data.physics.itemModifier(kind, @intCast(index));
            if (!std.mem.eql(u8, modifier.attribute, name) or !counts(modifier.slot, slot)) continue;
            switch (modifier.operation) {
                .add_value => add += modifier.amount,
                .add_multiplied_base => base_scale += modifier.amount,
                .add_multiplied_total => total_scale *= 1 + modifier.amount,
            }
        }
    }
    mob_effects.modifiers(mobs, mob, name, &add, &base_scale, &total_scale);
    const base = mobs.traits(mob.entity.species).attribute(which);
    return std.math.clamp((base + add) * (1 + base_scale) * total_scale, 0, maximum);
}

/// Whether a modifier for a slot group counts for an item in a slot.
fn counts(group: game_data.physics_data.SlotGroup, slot: EquipmentSlot) bool {
    return switch (group) {
        .any => true,
        .mainhand => slot == .mainhand,
        .offhand => slot == .offhand,
        .hand => slot == .mainhand or slot == .offhand,
        .head => slot == .head,
        .chest => slot == .chest,
        .legs => slot == .legs,
        .feet => slot == .feet,
        .armor => slot == .head or slot == .chest or slot == .legs or slot == .feet,
        .body, .saddle => false,
    };
}

/// Mob.doHurtTarget: the attack damage, as the weapon's enchantments raise it, and a knock away
/// as the mob faces where its knockback says.
pub fn attack(mobs: *Mobs, mob: Mob, target: Target) !void {
    var damage: f32 = @floatCast(attribute(mobs, mob, .attack_damage, "minecraft:attack_damage", 2048));
    const weapon = try mob_equipment.stack(mobs, mob, .mainhand);
    const pinned = if (weapon) |held| try mobs.deps.items.acquire(held) else null;
    defer if (pinned) |value| value.release();
    const target_type = targetType(mobs, target);
    mobs.attack_scratch.reset();
    const effects = try attack_effects.Attack.start(.{
        .effects = &mobs.deps.enchantment_registry.effects,
        .item_tags = &mobs.deps.items.deps.definitions.tags,
        .registries = &mobs.deps.client.client,
        .damage_type = "minecraft:mob_attack",
        .attacker = null,
        .location = .{ .world = mob.motion.world, .position = .{ .x = mob.motion.position[0], .y = mob.motion.position[1], .z = mob.motion.position[2] } },
        .direct_type = mobs.traits(mob.entity.species).entity_type,
        .random = mobs.attackRandom(),
        .scratch = &mobs.attack_scratch,
    });
    const view = if (pinned) |value| value.view else null;
    damage = try effects.damage(view, target_type, damage);
    const hurt = switch (target) {
        .player => |player| try mobs.deps.damage.hurt(player.slot, .{
            .type = .mob_attack,
            .cause_id = (mobs.deps.entities.networkOf(mob.entity.id) orelse return error.Corrupt) + 1,
            .direct_id = (mobs.deps.entities.networkOf(mob.entity.id) orelse return error.Corrupt) + 1,
            .position = mob.motion.position,
            .attack = &effects,
            .weapon = view,
            .melee = true,
            .by_mob = true,
            .cause_type = mobs.traits(mob.entity.species).entity_type,
        }, damage),
        .mob => |id| try mobs.hurt((try mobs.byId(id)) orelse return, .{ .type = .mob_attack, .mob_attacker = mob.entity.id, .source = mob.motion.position }, damage),
    };
    if (!hurt) return;
    // Mob.getKnockback.
    const knockback = try effects.knockback(view, target_type, @floatCast(attribute(mobs, mob, .attack_knockback, "minecraft:attack_knockback", 5)));
    if (knockback > 0) {
        const yaw = mob.motion.yaw * 0.017453292;
        const x: f64 = mth.sin(yaw);
        const z: f64 = -mth.cos(yaw);
        switch (target) {
            .player => |player| try mobs.deps.damage.knockback(player.slot, @as(f64, knockback * 0.5), x, z),
            .mob => |id| if (try mobs.byId(id)) |other| mobs.knockback(other, @as(f64, knockback * 0.5), x, z),
        }
        mob.motion.velocity[0] *= 0.6;
        mob.motion.velocity[2] *= 0.6;
    }
}

fn targetType(mobs: *Mobs, target: Target) u32 {
    return switch (target) {
        .player => @intCast(game_data.registry.entityId("minecraft:player").?),
        .mob => |id| mobs.traits(((mobs.byId(id) catch unreachable).?).entity.species).entity_type,
    };
}

/// AbstractSkeleton.performRangedAttack's shot: an arrow from just below the mob's eyes toward a
/// third of the way up the target, aimed higher the farther it is, its base damage drawn by the
/// power and the difficulty, its spread wider the easier the difficulty. The arrow keeps the bow,
/// whose enchantments shape its hit, and cannot be picked up.
pub fn shootArrow(mobs: *Mobs, mob: Mob, target: Target, power: f32) !void {
    const projectiles = mobs.projectiles orelse return error.NoProjectiles;
    const bow: u16 = @intCast(game_data.registry.itemId("minecraft:bow").?);
    const weapon = try mob_equipment.stack(mobs, mob, if (mob.gear.kind(.mainhand) == bow) .mainhand else .offhand) orelse return;
    const start: [3]f64 = .{ mob.motion.position[0], living.eyeY(mobs, mob) - 0.10000000149011612, mob.motion.position[2] };
    const at = targets.positionOf(mobs, target);
    const height = targets.heightOf(mobs, target);
    const dx = at[0] - mob.motion.position[0];
    const dy = (at[1] + height * 0.3333333333333333) - start[1];
    const dz = at[2] - mob.motion.position[2];
    const horizontal = @sqrt(dx * dx + dz * dz);
    const difficulty: f64 = @floatFromInt(@backingInt(mobs.deps.difficulty.level));
    // AbstractArrow.setBaseDamageFromMob, from the arrow's own random.
    const base = @as(f64, power * 2.0) + projectiles.triangle(difficulty * 0.11, 0.57425);
    const inaccuracy: f32 = @floatFromInt(14 - @as(i32, @backingInt(mobs.deps.difficulty.level)) * 4);
    try projectiles.launch(.{
        .kind = .arrow,
        .world = mob.motion.world,
        .position = start,
        .velocity = projectiles.aim(.{ dx, dy + horizontal * 0.20000000298023224, dz }, @as(f32, 1.6), inaccuracy),
        .owner = .{ .mob = mob.entity.id },
        .base_damage = base,
        .stack = try mob_equipment.plain(mobs, "minecraft:arrow"),
        .weapon = .{ .item = weapon.item, .count = 1 },
        .pickup = .disallowed,
        .fire_ticks = try projectiles.spawnedFire(weapon, mobs.attackRandom()),
    });
}
