//! Mobs the server has, as vanilla 1.21.8 saved them: cows, sheep and skeletons, their records
//! as the mobs' store keeps them and what they hold in the inventories. What a record cannot keep
//! is reported, and the mob comes without it.

const std = @import("std");
const nbt = @import("nbt");
const vanilla = @import("vanilla");
const entities = @import("entities");
const game_data = @import("game_data");
const fields = @import("nbt.zig");
const items = @import("items.zig");
const world_import = @import("import.zig");

const Mobs = vanilla.Mobs;

/// The kinds the server has a species for.
pub fn supported(name: []const u8) bool {
    for ([_][]const u8{ "minecraft:cow", "minecraft:sheep", "minecraft:skeleton" }) |kind| {
        if (std.mem.eql(u8, name, kind)) return true;
    }
    return false;
}

/// EquipmentSlot's names, in its ordinal order, as the gear keeps them.
const slots = [_][]const u8{ "mainhand", "offhand", "feet", "legs", "chest", "head" };

/// Mob.DEFAULT_EQUIPMENT_DROP_CHANCE, and what picked up items are given so they surely drop.
const default_drop_chance: f32 = 0.085;

/// Fields a record does not keep, reported where a mob has them.
const unkept = [_][]const u8{ "CustomName", "leash", "DeathLootTable", "home_pos", "active_effects", "Tags", "Invulnerable", "Silent", "NoGravity", "Glowing", "TicksFrozen", "HasVisualFire" };

/// A mob read from its NBT, its held stacks put in the inventories under its uuid.
pub fn read(owner: *world_import.Import, scratch: std.mem.Allocator, doc: nbt.Document, entity: nbt.Node, name: []const u8, world: u32, kind: u32, body: entities.Body) !Mobs.Imported {
    for (unkept) |field| if (entity.childNamed(doc.nodes, field)) |value| {
        if (!defaultValue(value)) try owner.unsupported("mob field", field);
    };
    if (try fields.optionalFloat(doc, entity, "AbsorptionAmount", 0) != 0) try owner.unsupported("mob field", "AbsorptionAmount");
    const health = try fields.optionalFloat(doc, entity, "Health", 0);
    if (health < 0) return error.InvalidMob;
    var imported: Mobs.Imported = .{
        .entity = 0,
        .entity_type = kind,
        .uuid = body.uuid,
        .world = world,
        .position = body.position,
        .velocity = body.velocity,
        .yaw = body.yaw,
        .pitch = body.pitch,
        .fall_distance = try fields.optionalFloat(doc, entity, "fall_distance", 0),
        .fire_ticks = try short(doc, entity, "Fire", -1),
        .air_supply = try short(doc, entity, "Air", 300),
        .on_ground = try fields.optionalInt(doc, entity, "OnGround", 0) != 0,
        .health = @floatCast(health),
        .hurt_time = try short(doc, entity, "HurtTime", 0),
        .death_time = try short(doc, entity, "DeathTime", 0),
        .age = try int(doc, entity, "Age"),
        .forced_age = try int(doc, entity, "ForcedAge"),
        .in_love = try int(doc, entity, "InLove"),
        .love_cause = if (entity.childNamed(doc.nodes, "LoveCause")) |cause| try fields.uuid(cause) else null,
        .persistence_required = try fields.optionalInt(doc, entity, "PersistenceRequired", 0) != 0,
        .left_handed = try fields.optionalInt(doc, entity, "LeftHanded", 0) != 0,
        .no_ai = try fields.optionalInt(doc, entity, "NoAI", 0) != 0,
        .follow_range_bonus = try followRangeBonus(owner, doc, entity),
        .kin = try kin(doc, entity, name),
        .held = 0,
        .guaranteed = 0,
        .never_drops = 0,
        .can_pick_up_loot = try fields.optionalInt(doc, entity, "CanPickUpLoot", 0) != 0,
    };
    if (entity.childNamed(doc.nodes, "equipment")) |equipment| {
        try owner.inventories.place(body.uuid, entities.space.columnOf(body.world, body.position));
        try owner.inventories.leave(body.uuid);
        var stacks = equipment.childIterator(doc.nodes);
        while (stacks.next()) |stack_node| {
            const slot = slotOf(stack_node.name) orelse {
                try owner.unsupported("mob equipment", stack_node.name);
                continue;
            };
            const stack = try items.stack(owner, scratch, doc, stack_node) orelse continue;
            if (!try owner.inventories.editMany(&.{.{ .slot = .{ .owner = body.uuid, .index = slot }, .revision = 0, .stack = stack }})) return error.DuplicateEntity;
            imported.held |= @as(u6, 1) << @intCast(slot);
        }
    }
    if (entity.childNamed(doc.nodes, "drop_chances")) |chances| {
        var values = chances.childIterator(doc.nodes);
        while (values.next()) |value| {
            const slot = slotOf(value.name) orelse continue;
            const chance = try fields.number(value);
            const bit = @as(u6, 1) << @intCast(slot);
            if (chance > 1) imported.guaranteed |= bit else if (chance <= 0) imported.never_drops |= bit else if (@as(f32, @floatCast(chance)) != default_drop_chance) try owner.unsupported("mob drop chance", value.name);
        }
    }
    return imported;
}

fn slotOf(name: []const u8) ?u16 {
    for (slots, 0..) |slot, index| if (std.mem.eql(u8, name, slot)) return @intCast(index);
    return null;
}

/// Whether a field says nothing a mob without it would not: false, zero or empty.
fn defaultValue(node: nbt.Node) bool {
    return switch (node.tag) {
        .byte, .short, .int, .long => (fields.integer(node) catch return false) == 0,
        .list, .compound => node.child_count == 0,
        else => false,
    };
}

fn short(doc: nbt.Document, entity: nbt.Node, name: []const u8, default: i16) !i16 {
    const value = try fields.optionalInt(doc, entity, name, default);
    return std.math.cast(i16, value) orelse error.InvalidMob;
}

fn int(doc: nbt.Document, entity: nbt.Node, name: []const u8) !i32 {
    const value = try fields.optionalInt(doc, entity, name, 0);
    return std.math.cast(i32, value) orelse error.InvalidMob;
}

/// Mob.finalizeSpawn's random_spawn_bonus on the follow range, the one attribute modifier a mob
/// keeps. Others are reported.
fn followRangeBonus(owner: *world_import.Import, doc: nbt.Document, entity: nbt.Node) !f64 {
    const attributes = entity.childNamed(doc.nodes, "attributes") orelse return 0;
    var bonus: f64 = 0;
    var iterator = attributes.childIterator(doc.nodes);
    while (iterator.next()) |attribute| {
        const id = try (try fields.field(doc, attribute, "id")).string();
        const modifiers = attribute.childNamed(doc.nodes, "modifiers") orelse continue;
        var each = modifiers.childIterator(doc.nodes);
        while (each.next()) |modifier| {
            const modifier_id = try (try fields.field(doc, modifier, "id")).string();
            if (std.mem.eql(u8, id, "minecraft:follow_range") and std.mem.eql(u8, modifier_id, "minecraft:random_spawn_bonus")) {
                bonus = try fields.number(try fields.field(doc, modifier, "amount"));
            } else try owner.unsupported("mob attribute modifier", modifier_id);
        }
    }
    return bonus;
}

/// What a species keeps of a mob: a cow's variant by the registry's number, a sheep's wool colour
/// and whether it is sheared.
fn kin(doc: nbt.Document, entity: nbt.Node, name: []const u8) !vanilla.mob_state.Kin {
    var result: vanilla.mob_state.Kin = .{};
    if (std.mem.eql(u8, name, "minecraft:cow")) {
        const variant = if (entity.childNamed(doc.nodes, "variant")) |node| try node.string() else "minecraft:temperate";
        result.bytes[0] = cowVariant(variant) orelse return error.UnknownCowVariant;
    } else if (std.mem.eql(u8, name, "minecraft:sheep")) {
        const color = try fields.optionalInt(doc, entity, "Color", 0);
        if (color < 0 or color > 15) return error.InvalidSheepColor;
        result.bytes[0] = @intCast(color);
        if (try fields.optionalInt(doc, entity, "Sheared", 0) != 0) result.bytes[0] |= vanilla.SheepWool.sheared_bit;
    }
    return result;
}

fn cowVariant(name: []const u8) ?u8 {
    for (game_data.registry.named_registries) |named| {
        if (!std.mem.eql(u8, named.name, "minecraft:cow_variant")) continue;
        for (named.entries, 0..) |entry, index| if (std.mem.eql(u8, entry, name)) return @intCast(index);
    }
    return null;
}
