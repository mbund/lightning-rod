//! The skeleton, AbstractSkeleton and Skeleton, as a species of the Mobs plugin: the undead's sun
//! goals, a bow or its fists by what it holds, the targets of a monster, armor and a bow at spawn
//! by the local difficulty, and its shot. Strays are left out, so it does not freeze into one.

const std = @import("std");
const game_data = @import("game_data");
const mob_state = @import("vanilla_mobs").mob;
const species_data = @import("vanilla_mobs").species;
const mob_equipment = @import("vanilla_mobs").mob_equipment;
const mob_combat = @import("vanilla_mobs").mob_combat;
const Mobs = @import("vanilla_mobs").mobs.Mobs;
const LocalDifficulty = @import("vanilla_difficulty").LocalDifficulty;

const Mob = mob_state.Mob;
const EquipmentSlot = mob_state.EquipmentSlot;

pub const Skeleton = struct {
    pub const id = "minecraft:skeleton";
    pub const Configuration = struct {};
    pub const Dependencies = struct { mobs: *Mobs, local_difficulty: *LocalDifficulty };

    deps: Dependencies,
    io: std.Io,
    species: mob_state.Species,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, _: Configuration, deps: Dependencies) !*Skeleton {
        const self = try allocator.create(Skeleton);
        self.* = .{ .deps = deps, .io = io, .species = undefined };
        var definition = skeleton;
        definition.hooks.context = self;
        self.species = try deps.mobs.register(definition);
        return self;
    }

    /// AbstractSkeleton.finalizeSpawn after Mob's: armor by chance and the bow, their enchantments
    /// by chance, the weapon goal for it, whether it picks things up, and on the last day of
    /// October perhaps a pumpkin, all drawn from the level's random by the local difficulty.
    fn finalized(context: *anyopaque, mobs: *Mobs, mob: Mob) anyerror!void {
        const self: *Skeleton = @ptrCast(@alignCast(context));
        const at = mob.blockPosition();
        const local = try self.deps.local_difficulty.at(mob.motion.world, at[0], at[2]);
        const special = local.special();
        const random = mobs.levelRandom();
        // Mob.populateDefaultEquipmentSlots: armor of a tier, head first, perhaps stopping.
        if (random.nextFloat() < 0.15 * special) {
            var tier = random.nextIntBounded(2);
            const stop: f32 = if (mobs.deps.difficulty.level == .hard) 0.1 else 0.25;
            for (0..3) |_| {
                if (random.nextFloat() < 0.095) tier += 1;
            }
            var first = true;
            for ([_]EquipmentSlot{ .head, .chest, .legs, .feet }) |slot| {
                const empty = mob.gear.kind(slot) == 0;
                if (!first and random.nextFloat() < stop) break;
                first = false;
                if (empty) if (armorFor(slot, tier)) |name| try mob_equipment.set(mobs, mob, slot, try mob_equipment.plain(mobs, name));
            }
        }
        try mob_equipment.set(mobs, mob, .mainhand, try mob_equipment.plain(mobs, "minecraft:bow"));
        // Mob.populateDefaultEquipmentEnchantments: the weapon, then the armor from the feet up.
        // What the mob_spawn_equipment provider would choose is not made here: the roll is drawn.
        if (mob.gear.kind(.mainhand) != 0) _ = random.nextFloat() < 0.25 * special;
        for ([_]EquipmentSlot{ .feet, .legs, .chest, .head }) |slot| {
            if (mob.gear.kind(slot) != 0) _ = random.nextFloat() < 0.5 * special;
        }
        mobs.reassessWeapon(mob);
        mob.gear.can_pick_up_loot = random.nextFloat() < 0.55 * special;
        if (mob.gear.kind(.head) == 0 and self.halloween() and random.nextFloat() < 0.25) {
            const head = if (random.nextFloat() < 0.1) "minecraft:jack_o_lantern" else "minecraft:carved_pumpkin";
            try mob_equipment.set(mobs, mob, .head, try mob_equipment.plain(mobs, head));
            mob.gear.never_drops |= mob_equipment.bit(.head);
        }
    }

    /// LocalDate.now() on the thirty-first of October, by the server's clock, in UTC.
    fn halloween(self: *Skeleton) bool {
        const seconds: u64 = @intCast(@max(0, @divFloor(std.Io.Clock.real.now(self.io).toMilliseconds(), 1000)));
        const day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay().calculateYearDay();
        const month_day = day.calculateMonthDay();
        return month_day.month == .oct and month_day.day_index == 30;
    }

    /// AbstractSkeleton.onEquipItem: the weapon goal follows what it holds.
    fn equipped(_: *anyopaque, mobs: *Mobs, mob: Mob, _: EquipmentSlot) anyerror!void {
        mobs.reassessWeapon(mob);
    }

    /// AbstractSkeleton.performRangedAttack: the shot, then its sound, its pitch from the mob's
    /// random.
    fn rangedAttack(_: *anyopaque, mobs: *Mobs, mob: Mob, target: mob_state.Target, power: f32) anyerror!void {
        try mob_combat.shootArrow(mobs, mob, target, power);
        mobs.playNamed(mob, "minecraft:entity.skeleton.shoot", 1.0, 1.0 / (mob.idle.random.nextFloat() * 0.4 + 0.8));
    }
};

/// Mob.getEquipmentForSlot.
fn armorFor(slot: EquipmentSlot, tier: i32) ?[]const u8 {
    const materials = [_][]const u8{ "leather", "golden", "chainmail", "iron", "diamond" };
    if (tier < 0 or tier >= materials.len) return null;
    const material = materials[@intCast(tier)];
    const piece = switch (slot) {
        .head => "helmet",
        .chest => "chestplate",
        .legs => "leggings",
        .feet => "boots",
        .mainhand, .offhand => return null,
    };
    inline for (materials) |each| inline for (.{ "helmet", "chestplate", "leggings", "boots" }) |kind| {
        if (std.mem.eql(u8, material, each) and std.mem.eql(u8, piece, kind)) return "minecraft:" ++ each ++ "_" ++ kind;
    };
    unreachable;
}

const skeleton: species_data.Definition = .{
    .entity = "minecraft:skeleton",
    // AbstractSkeleton.registerGoals, then the weapon goal its constructor adds last.
    .goals = &.{ .{ .shared = .restrict_sun }, .{ .shared = .flee_sun }, .{ .shared = .avoid_wolf }, .{ .shared = .stroll }, .{ .shared = .look_at_player }, .{ .shared = .look_around }, .{ .shared = .weapon } },
    .priorities = &.{ 2, 3, 3, 5, 6, 6, 4 },
    .targets = &.{ .hurt_by, .nearest_player, .nearest_iron_golem, .nearest_turtle },
    .target_priorities = &.{ 1, 2, 3, 3 },
    // Nothing panics, tempts or follows a parent among skeletons.
    .panic_speed = 1.0,
    .tempt_speed = 1.0,
    .follow_parent_speed = 1.0,
    .food_tag = "",
    .loot_table = "minecraft:entities/skeleton",
    .sounds = .{
        .ambient = "minecraft:entity.skeleton.ambient",
        .hurt = "minecraft:entity.skeleton.hurt",
        .death = "minecraft:entity.skeleton.death",
        .step = "minecraft:entity.skeleton.step",
    },
    .sound_category = .hostile,
    .monster = true,
    .burns_in_sun = true,
    .look_range = 8.0,
    .ambient_interval = 80,
    .experience = 5,
    .head_item = "minecraft:skeleton_skull",
    .hooks = .{ .finalized = Skeleton.finalized, .equipped = Skeleton.equipped, .ranged_attack = Skeleton.rangedAttack },
};

comptime {
    // A plugin compiles only where referenced, so its tests reference it.
    _ = &Skeleton.init;
}

test "armor by tier, as Mob.getEquipmentForSlot gives it" {
    try std.testing.expectEqualStrings("minecraft:leather_helmet", armorFor(.head, 0).?);
    try std.testing.expectEqualStrings("minecraft:diamond_boots", armorFor(.feet, 4).?);
    try std.testing.expectEqual(@as(?[]const u8, null), armorFor(.mainhand, 1));
    try std.testing.expectEqual(@as(?[]const u8, null), armorFor(.chest, 5));
}
