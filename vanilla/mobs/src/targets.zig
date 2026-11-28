//! Mob.targetSelector: the target goals a species registers, a GoalSelector of their own that ticks
//! before the goals do, each holding the target flag while it runs. A goal running sets the mob's
//! target, Mob.target, and the mob's other goals act on it. TargetGoal keeps a target while the
//! mob may attack it, it is within follow range and, for a goal that must see it, it was not out
//! of sight too long. HurtByTargetGoal turns on whoever hurt the mob last, and
//! NearestAttackableTargetGoal on the nearest player it can see, now and then.

const std = @import("std");
const living = @import("living.zig");
const navigation = @import("navigation.zig");
const senses = @import("senses.zig");
const mob_state = @import("mob.zig");
const species_data = @import("species.zig");
const Mobs = @import("mobs.zig").Mobs;

const Mob = mob_state.Mob;
const Target = mob_state.Target;
const TargetGoal = species_data.TargetGoal;

fn running(mob: Mob, index: u3) bool {
    return mob.combat.targets_running & (@as(u8, 1) << index) != 0;
}

/// GoalSelector.tick over the target goals. They do nothing as they tick, so tickRunningGoals
/// is left out, and on the ticks between, where only goals updated every tick run, nothing runs.
pub fn tick(mobs: *Mobs, mob: Mob) !void {
    const traits = mobs.traits(mob.entity.species);
    const goals = traits.definition.targets;
    if (goals.len == 0) return;
    const combat = mob.combat;
    var each = combat.targets_running;
    while (each != 0) : (each &= each - 1) {
        const index: u3 = @intCast(@ctz(each));
        if (!try canContinueToUse(mobs, mob, index)) stopGoal(mob, index);
    }
    if (combat.target_owner) |owner| if (!running(mob, owner)) {
        combat.target_owner = null;
    };
    for (goals, 0..) |goal, at| {
        const index: u3 = @intCast(at);
        if (running(mob, index)) continue;
        if (combat.target_owner) |owner| if (!(traits.target_priority[index] < traits.target_priority[owner])) continue;
        if (!try canUse(mobs, mob, goal, index)) continue;
        if (combat.target_owner) |owner| stopGoal(mob, owner);
        combat.target_owner = index;
        combat.targets_running |= @as(u8, 1) << index;
        start(mobs, mob, goal, index);
    }
}

fn stopGoal(mob: Mob, index: u3) void {
    if (!running(mob, index)) return;
    mob.combat.targets_running &= ~(@as(u8, 1) << index);
    // TargetGoal.stop.
    mob.combat.target = null;
    mob.combat.target_goals[index].target_mob = null;
}

fn canUse(mobs: *Mobs, mob: Mob, goal: TargetGoal, index: u3) !bool {
    switch (goal) {
        .hurt_by => {
            const by = lastHurtBy(mobs, mob) orelse return false;
            if (mob.combat.last_hurt_by_time == mob.combat.target_goals[index].timestamp) return false;
            // HURT_BY_TARGETING: for combat, by neither sight nor range.
            return try conditionsHold(mobs, mob, by, .{ .range = null, .line_of_sight = false, .invisibility = false });
        },
        .nearest_player, .nearest_iron_golem, .nearest_turtle => {
            // NearestAttackableTargetGoal's random interval, reducedTickDelay(10).
            if (mob.idle.random.nextIntBounded(5) != 0) return false;
            mobs.chosen.target_entity = switch (goal) {
                .nearest_player => try nearestPlayer(mobs, mob),
                // Neither iron golems nor turtles live here yet.
                else => null,
            };
            return mobs.chosen.target_entity != null;
        },
    }
}

fn start(mobs: *Mobs, mob: Mob, goal: TargetGoal, index: u3) void {
    const state = &mob.combat.target_goals[index];
    switch (goal) {
        .hurt_by => {
            mob.combat.target = lastHurtBy(mobs, mob);
            state.target_mob = mob.combat.target;
            state.timestamp = mob.combat.last_hurt_by_time;
            state.unseen_memory = 300;
        },
        .nearest_player, .nearest_iron_golem, .nearest_turtle => mob.combat.target = mobs.chosen.target_entity,
    }
    // TargetGoal.start, with no reach to cache.
    state.unseen_ticks = 0;
}

/// TargetGoal.canContinueToUse: every target goal here must see its target.
fn canContinueToUse(mobs: *Mobs, mob: Mob, index: u3) !bool {
    const state = &mob.combat.target_goals[index];
    const target = mob.combat.target orelse state.target_mob orelse return false;
    if (!alive(mobs, target) or !try canAttack(mobs, target)) return false;
    const follow = navigation.followRange(mobs, mob);
    if (distanceSquared(mobs, mob, target) > follow * follow) return false;
    if (try sees(mobs, mob, target)) {
        state.unseen_ticks = 0;
    } else {
        state.unseen_ticks += 1;
        if (state.unseen_ticks > @import("goals.zig").reducedTickDelay(state.unseen_memory)) return false;
    }
    mob.combat.target = target;
    return true;
}

/// LivingEntity.getLastHurtByMob, while what it remembers is still there.
pub fn lastHurtBy(mobs: *Mobs, mob: Mob) ?Target {
    const by = mob.combat.last_hurt_by orelse return null;
    return if (present(mobs, by)) by else null;
}

/// LivingEntity.baseTick's forgetting: whoever hurt it last is forgotten once dead or after 100
/// ticks, the forgetting stamped as a hurt is.
pub fn forget(mobs: *Mobs, mob: Mob) void {
    const by = lastHurtBy(mobs, mob) orelse return;
    if (!alive(mobs, by) or mob.idle.tick_count - mob.combat.last_hurt_by_time > 100) {
        mob.combat.last_hurt_by = null;
        mob.combat.last_hurt_by_time = mob.idle.tick_count;
    }
}

/// LivingEntity.resolveMobResponsibleForDamage: a living thing that dealt the damage is
/// remembered, unless the damage makes nobody angry.
pub fn hurtBy(mobs: *Mobs, mob: Mob, damage: mob_state.Damage) void {
    if (mobs.damageFlags(damage.type).no_anger) return;
    const by: Target = if (damage.attacker) |slot| player: {
        const handle = mobs.deps.players.records[slot].handle orelse return;
        break :player .{ .player = .{ .slot = slot, .generation = handle.generation } };
    } else if (damage.mob_attacker) |id| .{ .mob = id } else return;
    mob.combat.last_hurt_by = by;
    mob.combat.last_hurt_by_time = mob.idle.tick_count;
}

/// Whether what a target names is still in the world, as an entity reference resolves.
fn present(mobs: *Mobs, target: Target) bool {
    return switch (target) {
        .player => |player| player: {
            const record = &mobs.deps.players.records[player.slot];
            const handle = record.handle orelse break :player false;
            break :player handle.generation == player.generation and record.inWorld();
        },
        .mob => |id| (mobs.byId(id) catch null) != null,
    };
}

/// Entity.isAlive.
pub fn alive(mobs: *Mobs, target: Target) bool {
    return switch (target) {
        .player => |player| present(mobs, target) and mobs.deps.player_states.of(&mobs.deps.players.records[player.slot]).health > 0,
        .mob => |id| if (mobs.byId(id) catch null) |other| other.alive() else false,
    };
}

/// LivingEntity.canAttack: no player on peaceful, and nothing that cannot be seen as an enemy, which
/// a player in creative or spectator mode cannot.
fn canAttack(mobs: *Mobs, target: Target) !bool {
    return switch (target) {
        .player => |player| player: {
            if (mobs.deps.difficulty.level == .peaceful) break :player false;
            const gamemode = mobs.deps.player_states.of(&mobs.deps.players.records[player.slot]).gamemode;
            break :player gamemode == .survival or gamemode == .adventure;
        },
        .mob => true,
    };
}

const Conditions = struct { range: ?f64, line_of_sight: bool, invisibility: bool };

/// TargetingConditions.test for combat, with this mob looking.
fn conditionsHold(mobs: *Mobs, mob: Mob, target: Target, conditions: Conditions) !bool {
    if (target == .mob and target.mob == mob.entity.id) return false;
    if (!alive(mobs, target)) return false;
    if (target == .player and mobs.deps.player_states.of(&mobs.deps.players.records[target.player.slot]).gamemode == .spectator) return false;
    if (!try canAttack(mobs, target)) return false;
    if (conditions.range) |range| {
        const visibility: f64 = if (conditions.invisibility) try visibilityPercent(mobs, mob, target) else 1.0;
        const reach = @max(range * visibility, 2.0);
        if (distanceSquared(mobs, mob, target) > reach * reach) return false;
    }
    if (conditions.line_of_sight and !try sees(mobs, mob, target)) return false;
    return true;
}

/// LivingEntity.getVisibilityPercent of a target to this mob. Nothing here turns invisible, and a
/// player wearing the mob's own head is seen half as far.
fn visibilityPercent(mobs: *Mobs, mob: Mob, target: Target) !f64 {
    var visibility: f64 = 1.0;
    switch (target) {
        .player => |player| {
            const record = &mobs.deps.players.records[player.slot];
            if (record.flags.sneaking) visibility *= 0.8;
            if (try mobs.wearsHeadOf(player.slot, mob.entity.species)) visibility *= 0.5;
        },
        .mob => {},
    }
    return visibility;
}

/// NearestAttackableTargetGoal.findTarget for players: of those the conditions pass, the nearest
/// to the mob's eyes, the first of equals in the players' order.
fn nearestPlayer(mobs: *Mobs, mob: Mob) !?Target {
    const range = navigation.followRange(mobs, mob);
    const eye: [3]f64 = .{ mob.motion.position[0], living.eyeY(mobs, mob), mob.motion.position[2] };
    var best: ?Target = null;
    var best_distance: f64 = -1;
    for (mobs.deps.players.activeSlots()) |slot| {
        const record = &mobs.deps.players.records[slot];
        const handle = record.handle orelse continue;
        if (record.world != mob.motion.world or record.stage != .ready) continue;
        const candidate: Target = .{ .player = .{ .slot = @intCast(slot), .generation = handle.generation } };
        // Out of range even unseen through the mob's own head: no need to test the rest.
        const dx = record.position.x - mob.motion.position[0];
        const dy = record.position.y - mob.motion.position[1];
        const dz = record.position.z - mob.motion.position[2];
        const reach = @max(range, 2.0);
        if (dx * dx + dy * dy + dz * dz > reach * reach) continue;
        if (!try conditionsHold(mobs, mob, candidate, .{ .range = range, .line_of_sight = true, .invisibility = true })) continue;
        const ex = record.position.x - eye[0];
        const ey = record.position.y - eye[1];
        const ez = record.position.z - eye[2];
        const distance = ex * ex + ey * ey + ez * ez;
        if (best_distance == -1 or distance < best_distance) {
            best_distance = distance;
            best = candidate;
        }
    }
    return best;
}

/// Where a target stands, its feet, and where its eyes are.
pub fn positionOf(mobs: *Mobs, target: Target) [3]f64 {
    return switch (target) {
        .player => |player| player: {
            const record = &mobs.deps.players.records[player.slot];
            break :player .{ record.position.x, record.position.y, record.position.z };
        },
        .mob => |id| (mobs.byId(id) catch unreachable).?.motion.position,
    };
}

pub fn eyeOf(mobs: *Mobs, target: Target) [3]f64 {
    return switch (target) {
        .player => |player| senses.playerEye(mobs, player.slot),
        .mob => |id| mob: {
            const other = (mobs.byId(id) catch unreachable).?;
            break :mob .{ other.motion.position[0], living.eyeY(mobs, other), other.motion.position[2] };
        },
    };
}

/// Entity.distanceToSqr between feet.
pub fn distanceSquared(mobs: *Mobs, mob: Mob, target: Target) f64 {
    const at = positionOf(mobs, target);
    const dx = mob.motion.position[0] - at[0];
    const dy = mob.motion.position[1] - at[1];
    const dz = mob.motion.position[2] - at[2];
    return dx * dx + dy * dy + dz * dz;
}

/// Sensing.hasLineOfSight: what this AI step found already, else LivingEntity.hasLineOfSight from
/// the mob's eyes to the target's, in the same world.
pub fn sees(mobs: *Mobs, mob: Mob, target: Target) !bool {
    const key = senses.sightKey(target);
    if (mobs.sight.find(key)) |seen| return seen;
    const world = switch (target) {
        .player => |player| mobs.deps.players.records[player.slot].world,
        .mob => |id| (try mobs.byId(id)).?.motion.world,
    };
    const seen = world == mob.motion.world and try senses.hasLineOfSight(mobs, mob, eyeOf(mobs, target));
    mobs.sight.note(key, seen);
    return seen;
}

/// How tall a target stands: a player as its pose makes it, a mob as its size.
pub fn heightOf(mobs: *Mobs, target: Target) f64 {
    return switch (target) {
        .player => |player| if (mobs.deps.players.records[player.slot].flags.sneaking) 1.5 else 1.8,
        .mob => |id| living.height(mobs, (mobs.byId(id) catch unreachable).?),
    };
}

/// EntitySelector.NO_CREATIVE_OR_SPECTATOR for a player: one in survival or adventure.
pub fn harmable(mobs: *Mobs, target: Target) bool {
    return switch (target) {
        .player => |player| player: {
            const gamemode = mobs.deps.player_states.of(&mobs.deps.players.records[player.slot]).gamemode;
            break :player gamemode == .survival or gamemode == .adventure;
        },
        .mob => true,
    };
}
