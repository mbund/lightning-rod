//! Idle mobs' ticks. An idle mob rests (Mob.resting), runs at most the look around goal, follows
//! no path and is grown, calm and whole (see `idle`). Its whole vanilla tick is then counters,
//! random draws, its ambient sound, and its head and body turning toward a point, which `advance`
//! computes over its `Idle` group alone. Idle mobs side by side in the mobs' table, as the tick
//! order has them, advance a lane each, however few: a short run is only a mask. A draw that
//! would start a goal, or a player holding food nearby, sends the mob back to its full tick from
//! the start, as if it had never been idle.

const std = @import("std");
const mob_state = @import("mob.zig");
const species_data = @import("species.zig");
const JavaRandom = @import("vanilla_bodies").java_random.JavaRandom;
const ai = @import("ai.zig");
const mth = @import("vanilla_bodies").mth;
const lanes = @import("vanilla_bodies").lanes;
const Mobs = @import("mobs.zig").Mobs;

const Mob = mob_state.Mob;
const Idle = mob_state.Idle;
const Motion = mob_state.Motion;
const assert = std.debug.assert;
const species_count = mob_state.max_species;

pub const lane_count = lanes.count;
const U64 = lanes.U64;
const I32 = lanes.I32;
const F32 = lanes.F32;
const F64 = lanes.F64;
const Mask = lanes.Mask;

/// Whether a resting mob's tick is only counters, draws and turning: no goal but the look
/// around runs, nothing hurts, and the look control's pitch stays level.
pub fn idle(mobs: *const Mobs, mob: Mob) bool {
    const hot = mob.idle;
    const traits = mobs.traits(mob.entity.species);
    if (!mobs.config.herd or !traits.definition.idles) return false;
    // RandomLookAroundGoal, last of the animal goals, which every species that idles registers.
    const look_around = traits.shared[@backingInt(species_data.Shared.look_around)].?;
    const gazing = hot.running == (@as(u16, 1) << look_around) and hot.move_owner == look_around and hot.look_owner == look_around;
    const still = hot.running == 0 and hot.move_owner == null and hot.look_owner == null;
    if (!(gazing or still)) return false;
    // Looking around is the only goal running, if any: nothing else keeps a focus.
    assert(mob.part(.focus) == null);
    // While the look control counts down, the pitch it turns toward must keep the head level.
    if (hot.look_cooldown > 0) if (ai.lookPitch(mobs, mob)) |pitch| if (mth.rotateTowards(0, pitch, hot.look_max_pitch) != 0) return false;
    return mob.motion.resting and mob.alive() and !mob.control.no_ai and !mob.entity.first_tick and
        mob.goals.jump_owner == null and mob.goals.disabled == 0 and
        !mob.navigation.path.active and !mob.navigation.has_delayed_recomputation and
        mob.motion.pitch == 0 and mob.motion.old_pitch == 0 and mob.motion.yaw == mob.motion.old_yaw and
        hot.age >= 0 and mob.inLove() == 0 and mob.living.hurt_time == 0 and mob.living.invulnerable_time == 0 and
        mob.living.last_hurt_by_player_time == 0 and mob.part(.hurt) == null and mob.combat.last_hurt_by == null and mob.combat.targets_running == 0 and
        mob.living.air_supply == 300 and mob.living.no_jump_delay == 0 and !mob.living.jumping and !mob.control.jump and mob.control.move_operation == .wait and
        mob.living.strafe == 0 and mob.living.forward == 0 and mob.living.vertical_input == 0 and mob.living.frost_speed == 0;
}

/// LookControl.getYRotD for the point an idle mob's look control turns toward, which stays put
/// while the mob does: NaN when there is none. Kept beside the mob while it idles.
pub fn gazeYaw(mob: Mob) f32 {
    return ai.lookYaw(mob) orelse std.math.nan(f32);
}

/// The players an idle tick looks for, as the tick begins.
pub const Audience = struct {
    /// Players Mobs.nearestPlayerDistanceSquared counts: ready and not spectating.
    present: []const Player,
    /// Of those, by species, the ones holding its food, which may tempt it.
    holding_food: [species_count][]const Player,

    pub const Player = struct { world: u32, position: [3]f64 };

    pub fn nearestSquared(self: Audience, world: u32, position: [3]f64) ?f64 {
        var best: ?f64 = null;
        for (self.present) |player| {
            if (player.world != world) continue;
            const dx = player.position[0] - position[0];
            const dy = player.position[1] - position[1];
            const dz = player.position[2] - position[2];
            const distance = dx * dx + dy * dy + dz * dz;
            if (best == null or distance < best.?) best = distance;
        }
        return best;
    }

    /// Whether a present player is within a range of a position.
    fn within(self: Audience, world: u32, position: [3]f64, range: f64) bool {
        for (self.present) |player| {
            if (player.world != world) continue;
            const dx = position[0] - player.position[0];
            const dy = position[1] - player.position[1];
            const dz = position[2] - player.position[2];
            if (dx * dx + dy * dy + dz * dz <= range * range) return true;
        }
        return false;
    }

    /// Whether a holder is close enough that TemptGoal must look properly: within its 10
    /// blocks, before sneaking narrows that.
    pub fn temptsNear(self: Audience, species: mob_state.Species, world: u32, position: [3]f64, range: f64) bool {
        for (self.holding_food[@backingInt(species)]) |player| {
            if (player.world != world) continue;
            const dx = position[0] - player.position[0];
            const dy = position[1] - player.position[1];
            const dz = position[2] - player.position[2];
            if (dx * dx + dy * dy + dz * dz <= range * range) return true;
        }
        return false;
    }
};

/// What an idle tick needs of the species.
pub const Species = struct {
    which: mob_state.Species,
    tempt_range: f64,
    eye_height: f32,
    ambient_interval: i32,
    /// The priority of its RandomLookAroundGoal, and the bound of its own goal's idle roll, drawn
    /// after tempting and before strolling.
    look_around: u4,
    own_roll: ?i32 = null,

    fn lookAroundBit(self: Species) u16 {
        return @as(u16, 1) << self.look_around;
    }
};

/// Idle mobs side by side in the mobs' table, a lane each, the first `count` lanes of them: their
/// `Idle` groups, and what an idle tick reads besides, none of which it changes.
pub const Run = struct {
    count: usize,
    idle: []const Idle,
    motion: []const Motion,
    persistent: [lane_count]bool,
    /// Mob.getId, whose low bit picks the goal selector's tick parity.
    given: [lane_count]i32,
    /// Each mob's kept `gazeYaw`.
    gaze_yaw: [lane_count]f32,
    species: [lane_count]mob_state.Species,
};

/// What `advance` found for a run, a lane each, kept until each lane is committed.
pub const Block = struct {
    /// Lanes where something starts that only the full tick does: they are left as they were.
    started: [lane_count]bool,
    seed: [lane_count]u64,
    tick_count: [lane_count]i32,
    ambient_sound_time: [lane_count]i32,
    no_action_time: [lane_count]i32,
    tempt_calm_down: [lane_count]i32,
    gazing: [lane_count]bool,
    look_around_time: [lane_count]i32,
    look_cooldown: [lane_count]i32,
    head_yaw: [lane_count]f32,
    body_yaw: [lane_count]f32,
    last_stable_head_yaw: [lane_count]f32,
    head_stable_time: [lane_count]i32,
    /// Where the ambient sound plays, and Mob.getVoicePitch for a grown mob.
    sounding: [lane_count]bool,
    pitch: [lane_count]f32,
    /// Where the look around began: the way it looks, the point the look control turns toward
    /// and the yaw toward it.
    began_gazing: [lane_count]bool,
    look_vector: [lane_count][2]f64,
    look_wanted: [lane_count][3]f64,
    gaze_yaw: [lane_count]f32,
    look_around: [lane_count]u4,
};

/// A lane's value of each row, the lanes past the run zero.
fn gather(comptime T: type, run: Run, comptime value: fn (Run, usize) T) [lane_count]T {
    var values: [lane_count]T = std.mem.zeroes([lane_count]T);
    for (0..run.count) |lane| values[lane] = value(run, lane);
    return values;
}

/// The idle tick of every lane of a run: Mob.checkDespawn, then Mob.tick as mob_tick.zig runs it
/// for an idle mob, each lane drawing from its own random. Nothing is committed: a lane that
/// stays idle is, by `commitLane`, in order.
pub fn advance(run: Run, audience: Audience, species: *const [species_count]Species) Block {
    const active = lanes.first(run.count);
    const zero: I32 = @splat(0);
    const Read = struct {
        fn seed(r: Run, lane: usize) u64 {
            return r.idle[lane].random.state();
        }
        fn tickCount(r: Run, lane: usize) i32 {
            return r.idle[lane].tick_count;
        }
        fn ambient(r: Run, lane: usize) i32 {
            return r.idle[lane].ambient_sound_time;
        }
        fn noAction(r: Run, lane: usize) i32 {
            return r.idle[lane].no_action_time;
        }
        fn calmDown(r: Run, lane: usize) i32 {
            return r.idle[lane].tempt_calm_down;
        }
        fn running(r: Run, lane: usize) u16 {
            return r.idle[lane].running;
        }
        fn lookTime(r: Run, lane: usize) i32 {
            return r.idle[lane].look_around.time;
        }
        fn cooldown(r: Run, lane: usize) i32 {
            return r.idle[lane].look_cooldown;
        }
        fn head(r: Run, lane: usize) f32 {
            return r.idle[lane].head_yaw;
        }
        fn body(r: Run, lane: usize) f32 {
            return r.idle[lane].body_yaw;
        }
        fn maxYaw(r: Run, lane: usize) f32 {
            return r.idle[lane].look_max_yaw;
        }
        fn lastStable(r: Run, lane: usize) f32 {
            return r.idle[lane].last_stable_head_yaw;
        }
        fn stableTime(r: Run, lane: usize) i32 {
            return r.idle[lane].head_stable_time;
        }
        fn x(r: Run, lane: usize) f64 {
            return r.motion[lane].position[0];
        }
        fn y(r: Run, lane: usize) f64 {
            return r.motion[lane].position[1];
        }
        fn z(r: Run, lane: usize) f64 {
            return r.motion[lane].position[2];
        }
        fn world(r: Run, lane: usize) u32 {
            return r.motion[lane].world;
        }
    };
    var kinds: [lane_count]Species = undefined;
    var ambient_intervals: [lane_count]i32 = @splat(0);
    var own_bounds: [lane_count]i32 = @splat(0);
    var eye_heights: [lane_count]f32 = @splat(0);
    var looking_bits: [lane_count]u16 = @splat(0);
    var look_around: [lane_count]u4 = @splat(0);
    for (0..run.count) |lane| {
        kinds[lane] = species[@backingInt(run.species[lane])];
        ambient_intervals[lane] = kinds[lane].ambient_interval;
        own_bounds[lane] = kinds[lane].own_roll orelse 0;
        eye_heights[lane] = kinds[lane].eye_height;
        looking_bits[lane] = kinds[lane].lookAroundBit();
        look_around[lane] = kinds[lane].look_around;
    }
    const xs = gather(f64, run, Read.x);
    const ys = gather(f64, run, Read.y);
    const zs = gather(f64, run, Read.z);
    const worlds_at = gather(u32, run, Read.world);
    var random: lanes.Random = .{ .seed = gather(u64, run, Read.seed) };
    var tick_count: I32 = gather(i32, run, Read.tickCount);
    var ambient: I32 = gather(i32, run, Read.ambient);
    var no_action: I32 = gather(i32, run, Read.noAction);
    var calm_down: I32 = gather(i32, run, Read.calmDown);
    var gazing: Mask = active & (@as(@Vector(lane_count, u16), gather(u16, run, Read.running)) == @as(@Vector(lane_count, u16), looking_bits));
    var look_around_time: I32 = gather(i32, run, Read.lookTime);
    var cooldown: I32 = gather(i32, run, Read.cooldown);
    const head: F32 = gather(f32, run, Read.head);
    const body: F32 = gather(f32, run, Read.body);
    var max_yaws = gather(f32, run, Read.maxYaw);
    var last_stable: F32 = gather(f32, run, Read.lastStable);
    var stable_time: I32 = gather(i32, run, Read.stableTime);
    const x: F64 = xs;
    const y: F64 = ys;
    const z: F64 = zs;
    const worlds: @Vector(lane_count, u32) = worlds_at;
    const ambient_interval: I32 = ambient_intervals;
    const own_bound: I32 = own_bounds;
    var gazes: [lane_count]f32 = run.gaze_yaw;
    const persistent: Mask = run.persistent;
    // Mob.checkDespawn, with the nearest player in each lane's world: an animal never despawns,
    // but the draw happens after 600 idle ticks.
    var nearest: F64 = @splat(std.math.inf(f64));
    var seen = lanes.none;
    for (audience.present) |player| {
        const here = worlds == @as(@Vector(lane_count, u32), @splat(player.world));
        const dx = @as(F64, @splat(player.position[0])) - x;
        const dy = @as(F64, @splat(player.position[1])) - y;
        const dz = @as(F64, @splat(player.position[2])) - z;
        const distance = dx * dx + dy * dy + dz * dz;
        nearest = @select(f64, here & (distance < nearest), distance, nearest);
        seen = seen | here;
    }
    const near: F64 = @splat(32 * 32);
    const counting = active & seen & !persistent;
    const despawn_draw = counting & (no_action > @as(I32, @splat(600)));
    const despawn_roll = random.nextIntBounded(despawn_draw, @splat(800));
    const despawning = despawn_draw & (despawn_roll == zero) & (nearest > near);
    no_action = @select(i32, active & (persistent | (counting & !despawning & (nearest < near))), zero, no_action);
    tick_count +%= @splat(1);
    // Mob.baseTick: the ambient sound, its pitch Mob.getVoicePitch for a grown mob.
    const roll = random.nextIntBounded(active, @splat(1000));
    const sounding = active & (roll < ambient);
    ambient +%= @splat(1);
    ambient = @select(i32, sounding, -ambient_interval, ambient);
    const low = random.nextFloat(sounding);
    const high = random.nextFloat(sounding);
    const pitch = (low - high) * @as(F32, @splat(0.2)) + @as(F32, @splat(1.0));
    // Mob.serverAiStep, and GoalSelector.tick on the ticks it runs in full.
    no_action +%= @splat(1);
    const given: I32 = run.given;
    const parity_odd = ((tick_count +% given) & @as(I32, @splat(1))) != zero;
    const full = active & !(parity_odd & (tick_count > @as(I32, @splat(1))));
    // The look around stops when its time runs out, then each goal not running may start.
    gazing = gazing & !(full & (look_around_time < zero));
    const calming = full & (calm_down > zero);
    calm_down = @select(i32, calming, calm_down -% @as(I32, @splat(1)), calm_down);
    var starts: [lane_count]bool = @splat(false);
    const tempting = full & !calming;
    if (lanes.any(tempting)) {
        const tempting_at: [lane_count]bool = tempting;
        for (0..run.count) |lane| {
            if (!tempting_at[lane] or audience.holding_food[@backingInt(run.species[lane])].len == 0) continue;
            if (audience.temptsNear(kinds[lane].which, worlds_at[lane], .{ xs[lane], ys[lane], zs[lane] }, kinds[lane].tempt_range)) starts[lane] = true;
        }
    }
    // The species' own goal, as EatBlockGoal.canUse: its roll first, which starts it on a zero.
    var started: Mask = starts;
    const owning = full & (own_bound > zero);
    const own = random.nextIntBounded(owning, @select(i32, owning, own_bound, @as(I32, @splat(1))));
    started = started | (owning & (own == zero));
    const strolling = full & (no_action < @as(I32, @splat(100)));
    const stroll = random.nextIntBounded(strolling, @splat(60));
    started = started | (strolling & (stroll == zero));
    // LookAtPlayerGoal: on its roll it looks for a player within 6 blocks of the mob, and starts
    // only for one it sees.
    const look_at = random.nextFloat(full);
    const looking = full & !(look_at >= @as(F32, @splat(0.02)));
    if (lanes.any(looking)) {
        const looking_at: [lane_count]bool = looking;
        starts = started;
        for (0..run.count) |lane| {
            if (looking_at[lane] and audience.within(worlds_at[lane], .{ xs[lane], ys[lane], zs[lane] }, 6.0)) starts[lane] = true;
        }
        started = starts;
    }
    // RandomLookAroundGoal.
    const trying = full & !gazing;
    const look_roll = random.nextFloat(trying);
    const began_gazing = trying & (look_roll < @as(F32, @splat(0.02)));
    var look_vector: [lane_count][2]f64 = undefined;
    var look_wanted: [lane_count][3]f64 = undefined;
    if (lanes.any(began_gazing)) {
        const angles: [lane_count]f64 = @as(F64, @splat(std.math.pi * 2.0)) * random.nextDouble(began_gazing);
        const time = random.nextIntBounded(began_gazing, @splat(20));
        look_around_time = @select(i32, began_gazing, @as(I32, @splat(20)) +% time, look_around_time);
        const beginning: [lane_count]bool = began_gazing;
        for (0..run.count) |lane| {
            if (!beginning[lane]) continue;
            look_vector[lane] = .{ @cos(angles[lane]), @sin(angles[lane]) };
            // LookControl.setLookAt, from where the mob is.
            const position: [3]f64 = .{ xs[lane], ys[lane], zs[lane] };
            look_wanted[lane] = .{ position[0] + look_vector[lane][0], position[1] + eye_heights[lane], position[2] + look_vector[lane][1] };
            gazes[lane] = ai.lookYawAt(look_wanted[lane], position) orelse std.math.nan(f32);
            max_yaws[lane] = ai.head_rotation_speed;
        }
    }
    const gaze: F32 = gazes;
    const look_max_yaw: F32 = max_yaws;
    gazing = gazing | began_gazing;
    // RandomLookAroundGoal.tick, which runs every tick, and LookControl.setLookAt.
    look_around_time = @select(i32, gazing, look_around_time -% @as(I32, @splat(1)), look_around_time);
    cooldown = @select(i32, gazing, @as(I32, @splat(2)), cooldown);
    // LookControl.tick. The pitch stays level, as `idle` and a look around both ensure.
    const counting_down = cooldown > zero;
    cooldown = @select(i32, counting_down, cooldown -% @as(I32, @splat(1)), cooldown);
    const toward_gaze = counting_down & (gaze == gaze);
    const target = @select(f32, toward_gaze, gaze, body);
    const limit = @select(f32, toward_gaze, look_max_yaw, @as(F32, @splat(10)));
    const new_head = @select(f32, toward_gaze | !counting_down, lanes.rotateTowards(head, target, limit), head);
    // BodyRotationControl, for a mob that stood still, as mob_tick.turnStill.
    const moved_head = @abs(new_head - last_stable) > @as(F32, @splat(15));
    stable_time = @select(i32, moved_head, zero, stable_time +% @as(I32, @splat(1)));
    last_stable = @select(f32, moved_head, new_head, last_stable);
    const fraction = lanes.clamp(@as(F32, @floatFromInt(stable_time -% @as(I32, @splat(10)))) / @as(F32, @splat(10.0)), @splat(0), @splat(1));
    const body_limit = @select(f32, moved_head, @as(F32, @splat(75)), @as(F32, @splat(75)) * (@as(F32, @splat(1)) - fraction));
    const follows = moved_head | (stable_time > @as(I32, @splat(10)));
    const new_body = @select(f32, follows, lanes.rotateIfNecessary(body, new_head, body_limit), body);
    return .{
        .started = started,
        .seed = random.seed,
        .tick_count = tick_count,
        .ambient_sound_time = ambient,
        .no_action_time = no_action,
        .tempt_calm_down = calm_down,
        .gazing = gazing,
        .look_around_time = look_around_time,
        .look_cooldown = cooldown,
        .head_yaw = new_head,
        .body_yaw = new_body,
        .last_stable_head_yaw = last_stable,
        .head_stable_time = stable_time,
        .sounding = sounding,
        .pitch = pitch,
        .began_gazing = began_gazing,
        .look_vector = look_vector,
        .look_wanted = look_wanted,
        .gaze_yaw = gaze,
        .look_around = look_around,
    };
}

/// Commits one lane of a run that stayed idle, with its kept `gazeYaw`.
pub fn commitLane(hot: *Idle, gaze_yaw: *f32, block: *const Block, lane: usize) void {
    assert(!block.started[lane]);
    hot.random = JavaRandom.restore(block.seed[lane]);
    hot.tick_count = block.tick_count[lane];
    hot.ambient_sound_time = block.ambient_sound_time[lane];
    hot.no_action_time = block.no_action_time[lane];
    hot.tempt_calm_down = block.tempt_calm_down[lane];
    hot.navigation_tick +%= 1;
    setGazing(hot, block.gazing[lane], block.look_around[lane]);
    hot.look_around.time = block.look_around_time[lane];
    if (block.began_gazing[lane]) {
        hot.look_around.relative = block.look_vector[lane];
        hot.look_wanted = block.look_wanted[lane];
        hot.look_max_yaw = ai.head_rotation_speed;
        hot.look_max_pitch = ai.max_head_pitch;
    }
    hot.look_cooldown = block.look_cooldown[lane];
    gaze_yaw.* = block.gaze_yaw[lane];
    // Entity.baseTick keeps last tick's angles before anything turns.
    hot.old_head_yaw = hot.head_yaw;
    hot.old_body_yaw = hot.body_yaw;
    hot.head_yaw = block.head_yaw[lane];
    hot.body_yaw = block.body_yaw[lane];
    hot.last_stable_head_yaw = block.last_stable_head_yaw[lane];
    hot.head_stable_time = block.head_stable_time[lane];
    // AgeableMob.aiStep: a grown mob's breeding cooldown runs down, and it stays grown.
    if (hot.age > 0) hot.age -= 1;
}

/// The look around runs or not, holding the move and look flags while it does.
fn setGazing(hot: *Idle, gazing: bool, look_around: u4) void {
    hot.running = if (gazing) @as(u16, 1) << look_around else 0;
    hot.move_owner = if (gazing) look_around else null;
    hot.look_owner = if (gazing) look_around else null;
}
