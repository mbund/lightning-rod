//! A mob's equipment, as Mob and LivingEntity keep it: six slots of stacks held in the
//! inventories under the mob's uuid, their kinds in its gear for the goals that ask as they tick.
//! Setting a slot is Mob.setItemSlot with LivingEntity.onEquipItem: the equip sound, and the
//! species told, as a skeleton picks its weapon goal by what it holds. Viewers are sent the slots
//! that changed, and what drops when it dies is Mob.dropCustomDeathLoot.

const std = @import("std");
const game_data = @import("game_data");
const inventories = @import("inventories");
const vanilla_properties = @import("vanilla_items").vanilla_properties;
const item_properties = @import("vanilla_items").item_properties;
const mob_state = @import("mob.zig");
const Mobs = @import("mobs.zig").Mobs;

const Mob = mob_state.Mob;
const EquipmentSlot = mob_state.EquipmentSlot;

/// DropChances.DEFAULT_EQUIPMENT_DROP_CHANCE.
pub const default_drop_chance: f32 = 0.085;

pub fn bit(slot: EquipmentSlot) u6 {
    return @as(u6, 1) << @backingInt(slot);
}

fn inventorySlot(mob: Mob, slot: EquipmentSlot) inventories.Slot {
    return .{ .owner = mob.entity.uuid, .index = @backingInt(slot) };
}

/// LivingEntity.getItemBySlot.
pub fn stack(mobs: *Mobs, mob: Mob, slot: EquipmentSlot) !?inventories.Stack {
    if (mob.gear.kind(slot) == 0) return null;
    return (try mobs.deps.inventories.get(inventorySlot(mob, slot))).stack;
}

/// A plain stack of one item, by name.
pub fn plain(mobs: *Mobs, name: []const u8) !inventories.Stack {
    const kind: u32 = @intCast(game_data.registry.itemId(name) orelse return error.UnknownItem);
    return .{ .item = try mobs.deps.items.defineKind(kind), .count = 1 };
}

/// Mob.setItemSlot, then LivingEntity.onEquipItem and the species' part of it.
pub fn set(mobs: *Mobs, mob: Mob, slot: EquipmentSlot, next: ?inventories.Stack) !void {
    // What it holds changes what its viewers see and what its goals do: it takes its full tick.
    mobs.rouseMob(mob);
    const inventory = mobs.deps.inventories;
    const contents = try inventory.get(inventorySlot(mob, slot));
    if (!try inventory.set(inventorySlot(mob, slot), contents.revision, next)) return error.EquipmentChanged;
    const kind: u16 = if (next) |value| @intCast(try mobs.deps.items.kind(value)) else 0;
    mob.gear.kinds[@backingInt(slot)] = kind;
    // ItemStack.matches: the same item, components and count, or both empty.
    const matches = if (contents.stack) |before| if (next) |after| before.sameItem(after) and before.count == after.count else false else next == null;
    if (!matches) mob.gear.changed |= bit(slot);
    try onEquip(mobs, mob, slot, contents.stack, next, kind);
}

/// LivingEntity.onEquipItem: a different item put on where it belongs is heard, after the first
/// tick, drawing the sound's seed from the mob's random. Nothing here is silent.
fn onEquip(mobs: *Mobs, mob: Mob, slot: EquipmentSlot, before: ?inventories.Stack, after: ?inventories.Stack, kind: u16) !void {
    const both_empty = before == null and after == null;
    const same = if (before) |old| if (after) |new| old.sameItem(new) else false else after == null;
    if (!both_empty and !same and !mob.entity.first_tick and after != null) {
        const name = game_data.registry.itemName(kind) orelse return error.UnknownItem;
        if (vanilla_properties.equipSound(name)) |sound| if (vanilla_properties.equipment(name) == @backingInt(slot)) {
            const seed: i64 = @bitCast(mob.idle.random.nextLong());
            mobs.soundAt(mob, sound, 1.0, 1.0, seed);
        };
    }
    const hooks = mobs.traits(mob.entity.species).definition.hooks;
    if (hooks.equipped) |equipped| try equipped(hooks.context, mobs, mob, slot);
}

/// The slots that changed since the mob was last sent, which the sending takes.
pub fn takeChanged(mob: Mob) u6 {
    const changed = mob.gear.changed;
    mob.gear.changed = 0;
    return changed;
}

/// Mob.dropCustomDeathLoot: each slot's item drops, for a player's kill or where it surely drops,
/// on a draw of the mob's random against its chance, which the killer's Looting raises. One that
/// may not drop surely comes worn down at random.
pub fn dropOnDeath(mobs: *Mobs, mob: Mob, damage: mob_state.Damage, by_player: bool) !void {
    for (std.enums.values(EquipmentSlot)) |slot| {
        const held = try stack(mobs, mob, slot) orelse continue;
        // A chance of none: it neither drops nor draws.
        if (mob.gear.never_drops & bit(slot) != 0) continue;
        const preserved = mob.gear.guaranteed & bit(slot) != 0;
        var chance: f32 = if (preserved) 2.0 else default_drop_chance;
        // EnchantmentHelper.processEquipmentDropChance: Looting's equipment_drops, for players.
        if (damage.attacker) |player| {
            const looting = try mobs.weaponLevel(player, "minecraft:looting");
            if (looting > 0) chance += 0.01 + 0.01 * @as(f32, @floatFromInt(looting - 1));
        }
        {
            const pinned = try mobs.deps.items.acquire(held);
            defer pinned.release();
            if (try mobs.deps.enchantment_registry.effects.prevents(pinned.view, @backingInt(slot), .equipment_drop)) continue;
        }
        if (!(by_player or preserved)) continue;
        if (!(mob.idle.random.nextFloat() < chance)) continue;
        const dropped = if (preserved) held else try wornDown(mobs, mob, held);
        try mobs.spawnItem(mob, dropped);
        try set(mobs, mob, slot, null);
    }
}

/// A damageable item's damage set to its maximum less a random amount, drawn from the mob's random
/// as ItemStack.setDamageValue is given it.
fn wornDown(mobs: *Mobs, mob: Mob, held: inventories.Stack) !inventories.Stack {
    const maximum = maximum: {
        const pinned = try mobs.deps.items.acquire(held);
        defer pinned.release();
        break :maximum try item_properties.maximumDamage(mobs.deps.items.deps.definitions, pinned.view);
    };
    if (maximum == 0) return held;
    const spread = mob.idle.random.nextIntBounded(@max(maximum - 3, 1));
    return item_properties.withDamage(mobs.deps.inventories, held, maximum - mob.idle.random.nextIntBounded(1 + spread));
}

/// A stack changed where it is, as ItemStack.setDamageValue changes it: viewers see it, but it is
/// not put on anew, so nothing hears and the species is not told.
pub fn change(mobs: *Mobs, mob: Mob, slot: EquipmentSlot, next: inventories.Stack) !void {
    const inventory = mobs.deps.inventories;
    const contents = try inventory.get(inventorySlot(mob, slot));
    if (!try inventory.set(inventorySlot(mob, slot), contents.revision, next)) return error.EquipmentChanged;
    if (contents.stack) |before| if (before.sameItem(next) and before.count == next.count) return;
    mob.gear.changed |= bit(slot);
}

/// LivingEntity.entityEventForEquipmentBreak.
pub fn breakEvent(slot: EquipmentSlot) u8 {
    return switch (slot) {
        .mainhand => 47,
        .offhand => 48,
        .head => 49,
        .chest => 50,
        .feet => 52,
        .legs => 51,
    };
}
