//! The goals vanilla's monsters share beside the animals': RestrictSunGoal and FleeSunGoal, which
//! keep the undead out of daylight, AvoidEntityGoal for wolves, and the weapon goal a skeleton
//! picks by what it holds, RangedBowAttackGoal or MeleeAttackGoal. And what a mob does with an item
//! it uses, as LivingEntity draws a bow.

const std = @import("std");
const game_data = @import("game_data");
const mth = @import("vanilla_bodies").mth;
const ai = @import("ai.zig");
const navigation = @import("navigation.zig");
const targets = @import("targets.zig");
const mob_state = @import("mob.zig");
const Mobs = @import("mobs.zig").Mobs;

const Mob = mob_state.Mob;
const Target = mob_state.Target;

/// BowItem.getUseDuration.
const bow_use_duration = 72000;
/// RangedBowAttackGoal as AbstractSkeleton makes it: a radius of 15 blocks, squared in float.
const attack_radius_squared: f32 = 15.0 * 15.0;

const bow_kind: u16 = kind: {
    @setEvalBranchQuota(200_000);
    break :kind @intCast(game_data.registry.itemId("minecraft:bow").?);
};

// RestrictSunGoal.

pub fn restrictSunCanUse(mobs: *Mobs, mob: Mob) bool {
    return mobs.brightOutside(mob.motion.world) and mob.gear.kind(.head) == 0;
}

pub fn restrictSunStart(mob: Mob) void {
    mob.navigation.avoid_sun = true;
}

pub fn restrictSunStop(mob: Mob) void {
    mob.navigation.avoid_sun = false;
}

// FleeSunGoal.

pub fn fleeSunCanUse(mobs: *Mobs, mob: Mob) !bool {
    if (mob.combat.target != null) return false;
    if (!mobs.brightOutside(mob.motion.world)) return false;
    if (mob.entity.fire_ticks <= 0) return false;
    if (!try mobs.canSeeSky(mob.motion.world, mob.blockPosition())) return false;
    if (mob.gear.kind(.head) != 0) return false;
    // FleeSunGoal.getHidePos: of ten tries about, the first under cover that it would walk to.
    const at = mob.blockPosition();
    for (0..10) |_| {
        const x = at[0] + mob.idle.random.nextIntBounded(20) - 10;
        const y = at[1] + mob.idle.random.nextIntBounded(6) - 3;
        const z = at[2] + mob.idle.random.nextIntBounded(20) - 10;
        if (try mobs.canSeeSky(mob.motion.world, .{ x, y, z })) continue;
        if (!(try mobs.walkTargetValue(mob, .{ x, y, z }) < 0.0)) continue;
        mobs.chosen.target = .{ @as(f64, @floatFromInt(x)) + 0.5, @floatFromInt(y), @as(f64, @floatFromInt(z)) + 0.5 };
        return true;
    }
    return false;
}

pub fn fleeSunStart(mobs: *Mobs, mob: Mob) !void {
    const to = mobs.chosen.target;
    _ = try navigation.moveToPosition(mobs, mob, to[0], to[1], to[2], 1.0);
}

// The weapon goal.

fn holdsBow(mob: Mob) bool {
    return mob.gear.kind(.mainhand) == bow_kind or mob.gear.kind(.offhand) == bow_kind;
}

pub fn weaponCanUse(mobs: *Mobs, mob: Mob) !bool {
    return switch (mob.combat.weapon) {
        .bow => mob.combat.target != null and holdsBow(mob),
        .melee => meleeCanUse(mobs, mob),
    };
}

pub fn weaponCanContinue(mobs: *Mobs, mob: Mob) !bool {
    return switch (mob.combat.weapon) {
        .bow => (mob.combat.target != null and holdsBow(mob) or !navigation.done(mob)) and holdsBow(mob),
        .melee => meleeCanContinue(mobs, mob),
    };
}

pub fn weaponStart(mobs: *Mobs, mob: Mob) !void {
    switch (mob.combat.weapon) {
        .bow => mobs.setAggressive(mob, true),
        .melee => {
            _ = try navigation.moveTo(mobs, mob, mobs.chosen.path, 1.2);
            mobs.setAggressive(mob, true);
            mob.combat.melee.ticks_until_next_path_recalculation = 0;
            mob.combat.melee.ticks_until_next_attack = 0;
        },
    }
}

pub fn weaponStop(mobs: *Mobs, mob: Mob) void {
    switch (mob.combat.weapon) {
        .bow => {
            mobs.setAggressive(mob, false);
            mob.combat.bow.see_time = 0;
            mob.combat.bow.attack_time = -1;
            stopUsing(mobs, mob);
        },
        .melee => {
            // A player who may not be harmed is let go.
            if (mob.combat.target) |target| if (target == .player and !targets.harmable(mobs, target)) {
                mob.combat.target = null;
            };
            mobs.setAggressive(mob, false);
            navigation.stop(mob);
        },
    }
}

pub fn weaponTick(mobs: *Mobs, mob: Mob) !void {
    switch (mob.combat.weapon) {
        .bow => try bowTick(mobs, mob),
        .melee => try meleeTick(mobs, mob),
    }
}

/// RangedBowAttackGoal.tick: closing in until it has seen its target a second within range, then
/// strafing about it, drawing the bow and loosing at full draw.
fn bowTick(mobs: *Mobs, mob: Mob) !void {
    const target = mob.combat.target orelse return;
    const bow = &mob.combat.bow;
    const distance = targets.distanceSquared(mobs, mob, target);
    const sees = try targets.sees(mobs, mob, target);
    const saw = bow.see_time > 0;
    if (sees != saw) bow.see_time = 0;
    if (sees) bow.see_time += 1 else bow.see_time -= 1;
    if (!(distance > @as(f64, attack_radius_squared)) and bow.see_time >= 20) {
        navigation.stop(mob);
        bow.strafing_time += 1;
    } else {
        _ = try navigation.moveToEntity(mobs, mob, targets.positionOf(mobs, target), 1.0);
        bow.strafing_time = -1;
    }
    if (bow.strafing_time >= 20) {
        if (@as(f64, mob.idle.random.nextFloat()) < 0.3) bow.strafing_clockwise = !bow.strafing_clockwise;
        if (@as(f64, mob.idle.random.nextFloat()) < 0.3) bow.strafing_backwards = !bow.strafing_backwards;
        bow.strafing_time = 0;
    }
    if (bow.strafing_time > -1) {
        if (distance > @as(f64, attack_radius_squared * 0.75)) {
            bow.strafing_backwards = false;
        } else if (distance < @as(f64, attack_radius_squared * 0.25)) {
            bow.strafing_backwards = true;
        }
        ai.strafe(mob, if (bow.strafing_backwards) -0.5 else 0.5, if (bow.strafing_clockwise) 0.5 else -0.5);
        ai.lookAtDirectly(mobs, mob, targets.positionOf(mobs, target), targets.eyeOf(mobs, target)[1], 30.0, 30.0);
    } else {
        const eye = targets.eyeOf(mobs, target);
        ai.setLookAt(mob, eye[0], eye[1], eye[2], 30.0, 30.0);
    }
    if (mob.combat.using != null) {
        if (!sees and bow.see_time < -60) {
            stopUsing(mobs, mob);
        } else if (sees) {
            const used = ticksUsing(mob);
            if (used >= 20) {
                stopUsing(mobs, mob);
                try mobs.rangedAttack(mob, target, powerForTime(used));
                bow.attack_time = bow.attack_interval_min;
            }
        }
    } else {
        bow.attack_time -= 1;
        if (bow.attack_time <= 0 and bow.see_time >= -60) try startUsing(mobs, mob, if (mob.gear.kind(.mainhand) == bow_kind) .main else .off);
    }
}

/// BowItem.getPowerForTime.
fn powerForTime(ticks: i32) f32 {
    var power = @as(f32, @floatFromInt(ticks)) / 20.0;
    power = (power * power + power * 2.0) / 3.0;
    return @min(power, 1.0);
}

/// MeleeAttackGoal.canUse, once a second: a living target it can find a path to or reach.
fn meleeCanUse(mobs: *Mobs, mob: Mob) !bool {
    const now = mobs.gameTime();
    if (now - mob.combat.melee.last_can_use_check < 20) return false;
    mob.combat.melee.last_can_use_check = now;
    const target = mob.combat.target orelse return false;
    if (!targets.alive(mobs, target)) return false;
    const at = targets.positionOf(mobs, target);
    mobs.chosen.path = try navigation.createPath(mobs, mob, .{ mth.floor(at[0]), mth.floor(at[1]), mth.floor(at[2]) }, 0);
    if (mobs.chosen.path != .none) return true;
    return mobs.withinMeleeRange(mob, target);
}

/// MeleeAttackGoal.canContinueToUse, as a skeleton's does not follow what it does not see.
fn meleeCanContinue(mobs: *Mobs, mob: Mob) !bool {
    const target = mob.combat.target orelse return false;
    if (!targets.alive(mobs, target)) return false;
    return !navigation.done(mob);
}

fn meleeTick(mobs: *Mobs, mob: Mob) !void {
    const target = mob.combat.target orelse return;
    const melee = &mob.combat.melee;
    const eye = targets.eyeOf(mobs, target);
    ai.setLookAt(mob, eye[0], eye[1], eye[2], 30.0, 30.0);
    melee.ticks_until_next_path_recalculation = @max(melee.ticks_until_next_path_recalculation - 1, 0);
    const at = targets.positionOf(mobs, target);
    const pathed = melee.pathed_target;
    if (try targets.sees(mobs, mob, target) and melee.ticks_until_next_path_recalculation <= 0) {
        const dx = at[0] - pathed[0];
        const dy = at[1] - pathed[1];
        const dz = at[2] - pathed[2];
        const unset = pathed[0] == 0 and pathed[1] == 0 and pathed[2] == 0;
        if (unset or dx * dx + dy * dy + dz * dz >= 1.0 or mob.idle.random.nextFloat() < 0.05) {
            melee.pathed_target = at;
            var wait = 4 + mob.idle.random.nextIntBounded(7);
            const distance = targets.distanceSquared(mobs, mob, target);
            if (distance > 1024.0) {
                wait += 10;
            } else if (distance > 256.0) {
                wait += 5;
            }
            if (!try navigation.moveToEntity(mobs, mob, at, 1.2)) wait += 15;
            // Updated every tick, so the delay is as it is.
            melee.ticks_until_next_path_recalculation = wait;
        }
    }
    melee.ticks_until_next_attack = @max(melee.ticks_until_next_attack - 1, 0);
    // checkAndPerformAttack.
    if (melee.ticks_until_next_attack <= 0 and mobs.withinMeleeRange(mob, target) and try targets.sees(mobs, mob, target)) {
        melee.ticks_until_next_attack = 20;
        mobs.swing(mob);
        try mobs.attack(mob, target);
    }
}

// Using an item.

/// LivingEntity.startUsingItem: what the hand holds, if anything, and not while using another.
pub fn startUsing(mobs: *Mobs, mob: Mob, hand: mob_state.Hand) !void {
    const kind = mob.gear.kind(if (hand == .main) .mainhand else .offhand);
    if (kind == 0 or mob.combat.using != null) return;
    mob.combat.using = .{ .hand = hand, .kind = kind, .remaining = bow_use_duration };
    mob.combat.living_flags = (mob.combat.living_flags | 1) & ~@as(u8, 2) | (if (hand == .off) @as(u8, 2) else 0);
    mobs.kinChanged(mob);
}

/// LivingEntity.stopUsingItem: the hand it used stays marked.
pub fn stopUsing(mobs: *Mobs, mob: Mob) void {
    if (mob.combat.living_flags & 1 != 0) {
        mob.combat.living_flags &= ~@as(u8, 1);
        mobs.kinChanged(mob);
    }
    mob.combat.using = null;
}

/// LivingEntity.getTicksUsingItem.
pub fn ticksUsing(mob: Mob) i32 {
    const using = mob.combat.using orelse return 0;
    return bow_use_duration - using.remaining;
}

/// LivingEntity.updatingUsingItem: while the hand still holds the same item it counts down, and a bow
/// is let go, never finished.
pub fn updateUsing(mobs: *Mobs, mob: Mob) void {
    if (mob.combat.using) |*using| {
        if (mob.gear.kind(if (using.hand == .main) .mainhand else .offhand) != using.kind) return stopUsing(mobs, mob);
        using.remaining -= 1;
    }
}
