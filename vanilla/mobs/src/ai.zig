//! Mob.serverAiStep: goals every other tick, navigation, then the move, look and jump controls
//! that turn a wanted position into walking input.

const std = @import("std");
const game_data = @import("game_data");
const mth = @import("vanilla_bodies").mth;
const living = @import("living.zig");
const goals = @import("goals.zig");
const targets = @import("targets.zig");
const navigation = @import("navigation.zig");
const pathfinding = @import("pathfinding.zig");
const mob_state = @import("mob.zig");
const Mobs = @import("mobs.zig").Mobs;
const mob_combat = @import("mob_combat.zig");

const Mob = mob_state.Mob;

pub fn serverAiStep(mobs: *Mobs, mob: Mob) !void {
    mob.idle.no_action_time += 1;
    mobs.sight.clear();
    // Mob.getId: the id it was given in memory.
    const parity = @rem(mob.idle.tick_count +% @as(i32, @intCast(mobs.givenId(mob))), 2);
    if (parity != 0 and mob.idle.tick_count > 1) {
        try goals.tickRunning(mobs, mob, false);
    } else {
        try targets.tick(mobs, mob);
        try goals.tick(mobs, mob);
    }
    try navigation.tick(mobs, mob);
    // Animal.customServerAiStep.
    if (mob.idle.age != 0) mob.endLove();
    try moveControl(mobs, mob);
    lookControl(mobs, mob);
    // JumpControl.tick.
    mob.living.jumping = mob.control.jump;
    mob.control.jump = false;
}

/// MoveControl.setWantedPosition.
pub fn setWanted(mob: Mob, x: f64, y: f64, z: f64, speed: f64) void {
    mob.control.wanted = .{ x, y, z };
    mob.control.move_speed = speed;
    if (mob.control.move_operation != .jumping) mob.control.move_operation = .move_to;
}

/// MoveControl.rotlerp, which keeps the angle in [0, 360].
fn rotlerp(angle: f32, target: f32, limit: f32) f32 {
    const turn = mth.clamp(mth.wrapDegrees(target - angle), -limit, limit);
    var result = angle + turn;
    if (result < 0) {
        result += 360;
    } else if (result > 360) {
        result -= 360;
    }
    return result;
}

pub fn movementSpeed(mobs: *const Mobs, mob: Mob) f64 {
    return mob_combat.attributeAdding(mobs, mob, .movement_speed, "minecraft:movement_speed", 1024, mob.living.frost_speed);
}

/// MoveControl.tick.
fn moveControl(mobs: *Mobs, mob: Mob) !void {
    switch (mob.control.move_operation) {
        .strafe => {
            // The strafe is scaled only to ask whether the place it heads for can be walked: the
            // mob walks by the strafe as asked, at a quarter of its speed.
            const speed: f32 = @as(f32, @floatCast(mob.control.move_speed)) * @as(f32, @floatCast(movementSpeed(mobs, mob)));
            var forwards = mob.control.strafe_forwards;
            var right = mob.control.strafe_right;
            var length = mth.sqrt(forwards * forwards + right * right);
            if (length < 1.0) length = 1.0;
            length = speed / length;
            forwards *= length;
            right *= length;
            const sin = mth.sin(mob.motion.yaw * 0.017453292);
            const cos = mth.cos(mob.motion.yaw * 0.017453292);
            const dx = forwards * cos - right * sin;
            const dz = right * cos + forwards * sin;
            if (!try walkable(mobs, mob, dx, dz)) {
                mob.control.strafe_forwards = 1.0;
                mob.control.strafe_right = 0.0;
            }
            mob.living.speed = speed;
            mob.living.forward = mob.control.strafe_forwards;
            mob.living.strafe = mob.control.strafe_right;
            mob.control.move_operation = .wait;
        },
        .move_to => {
            mob.control.move_operation = .wait;
            const dx = mob.control.wanted[0] - mob.motion.position[0];
            const dz = mob.control.wanted[2] - mob.motion.position[2];
            const dy = mob.control.wanted[1] - mob.motion.position[1];
            const squared = dx * dx + dy * dy + dz * dz;
            if (squared < @as(f64, @as(f32, 2.5000003e-7))) {
                mob.living.forward = 0;
                return;
            }
            const facing: f32 = @as(f32, @floatCast(mth.atan2(dz, dx) * @as(f64, @as(f32, 180.0)) / @as(f64, @as(f32, std.math.pi)))) - 90.0;
            mob.motion.yaw = rotlerp(mob.motion.yaw, facing, 90);
            const speed: f32 = @floatCast(mob.control.move_speed * movementSpeed(mobs, mob));
            mob.living.speed = speed;
            mob.living.forward = speed;
            const level = mobs.level(mob.motion.world);
            const at = mob.blockPosition();
            const state = try level.state(at[0], at[1], at[2]);
            const entry = level.blocks.get(state);
            // LivingEntity.maxUpStep is a float.
            const step: f64 = @as(f32, @floatCast(mobs.traits(mob.entity.species).attribute(.step_height)));
            // BlockState.getCollisionShape with no entity, as the move control asks.
            const boxes = @import("vanilla_bodies").body.contextFreeBoxes(state, at[0], at[2]);
            var top: f64 = 0;
            for (0..boxes.count) |index| top = @max(top, boxes.get(index)[4]);
            const climb = dy > step and dx * dx + dz * dz < @as(f64, @max(@as(f32, 1.0), living.width(mobs, mob)));
            const ledge = boxes.count > 0 and mob.motion.position[1] < top + @as(f64, @floatFromInt(at[1])) and !entry.flags.door and !entry.flags.fence;
            if (climb or ledge) {
                mob.control.jump = true;
                mob.control.move_operation = .jumping;
            }
        },
        .jumping => {
            const speed: f32 = @floatCast(mob.control.move_speed * movementSpeed(mobs, mob));
            mob.living.speed = speed;
            mob.living.forward = speed;
            if (mob.motion.on_ground or (mob.entity.touching_water or living.inLava(mob))) mob.control.move_operation = .wait;
        },
        .wait => mob.living.forward = 0,
    }
}

/// LookControl.setLookAt with the mob's own turn limits.
pub fn setLookAt(mob: Mob, x: f64, y: f64, z: f64, max_yaw: f32, max_pitch: f32) void {
    mob.idle.look_wanted = .{ x, y, z };
    mob.idle.look_max_yaw = max_yaw;
    mob.idle.look_max_pitch = max_pitch;
    mob.idle.look_cooldown = 2;
}

/// Mob.getHeadRotSpeed and Mob.getMaxHeadXRot.
pub const head_rotation_speed = 10;
pub const max_head_pitch = 40;
/// Mob.getMaxHeadYRot.
pub const max_head_yaw = 75;

/// LookControl.tick.
fn lookControl(mobs: *Mobs, mob: Mob) void {
    mob.motion.pitch = 0;
    if (mob.idle.look_cooldown > 0) {
        mob.idle.look_cooldown -= 1;
        if (lookYaw(mob)) |yaw| mob.idle.head_yaw = mth.rotateTowards(mob.idle.head_yaw, yaw, mob.idle.look_max_yaw);
        if (lookPitch(mobs, mob)) |pitch| mob.motion.pitch = setPitch(mth.rotateTowards(mob.motion.pitch, pitch, mob.idle.look_max_pitch));
    } else {
        mob.idle.head_yaw = mth.rotateTowards(mob.idle.head_yaw, mob.idle.body_yaw, 10);
    }
    if (navigation.inProgress(mob)) mob.idle.head_yaw = mth.rotateIfNecessary(mob.idle.head_yaw, mob.idle.body_yaw, max_head_yaw);
}

/// LookControl.getYRotD: the yaw toward what the mob looks at, unless it is straight above or below.
pub fn lookYaw(mob: Mob) ?f32 {
    return lookYawAt(mob.idle.look_wanted, mob.motion.position);
}

pub fn lookYawAt(wanted: [3]f64, position: [3]f64) ?f32 {
    const dx = wanted[0] - position[0];
    const dz = wanted[2] - position[2];
    if (!(@abs(dz) > @as(f64, @as(f32, 1.0e-5)) or @abs(dx) > @as(f64, @as(f32, 1.0e-5)))) return null;
    return @as(f32, @floatCast(mth.atan2(dz, dx) * @as(f64, @as(f32, 180.0)) / @as(f64, @as(f32, std.math.pi)))) - 90.0;
}

/// LookControl.getXRotD: the pitch toward what the mob looks at, unless it is right there.
pub fn lookPitch(mobs: *const Mobs, mob: Mob) ?f32 {
    const dx = mob.idle.look_wanted[0] - mob.motion.position[0];
    const dz = mob.idle.look_wanted[2] - mob.motion.position[2];
    const dy = mob.idle.look_wanted[1] - living.eyeY(mobs, mob);
    const horizontal = @sqrt(dx * dx + dz * dz);
    if (!(@abs(dy) > @as(f64, @as(f32, 1.0e-5)) or @abs(horizontal) > @as(f64, @as(f32, 1.0e-5)))) return null;
    return @floatCast(-(mth.atan2(dy, horizontal) * @as(f64, @as(f32, 180.0)) / @as(f64, @as(f32, std.math.pi))));
}

/// Entity.setXRot: clamped to [-90, 90] after taking it modulo 360.
pub fn setPitch(value: f32) f32 {
    return mth.clamp(@rem(value, 360.0), -90, 90);
}

/// MoveControl.strafe.
pub fn strafe(mob: Mob, forwards: f32, right: f32) void {
    mob.control.move_operation = .strafe;
    mob.control.strafe_forwards = forwards;
    mob.control.strafe_right = right;
    mob.control.move_speed = 0.25;
}

/// MoveControl.isWalkable: the block a strafe heads for, at the mob's height, is walkable, as
/// the walk node evaluator finds it.
fn walkable(mobs: *Mobs, mob: Mob, dx: f32, dz: f32) !bool {
    const level = mobs.level(mob.motion.world);
    const x: i32 = @intFromFloat(@floor(mob.motion.position[0] + @as(f64, dx)));
    const y: i32 = @intFromFloat(@floor(mob.motion.position[1]));
    const z: i32 = @intFromFloat(@floor(mob.motion.position[2] + @as(f64, dz)));
    return try pathfinding.staticPathType(&level, x, y, z) == .walkable;
}

/// Mob.lookAt: the mob turns straight toward a target's eyes, by at most the limits, without the
/// look control between.
pub fn lookAtDirectly(mobs: *Mobs, mob: Mob, target: [3]f64, target_eye_y: f64, max_yaw: f32, max_pitch: f32) void {
    const dx = target[0] - mob.motion.position[0];
    const dz = target[2] - mob.motion.position[2];
    const dy = target_eye_y - living.eyeY(mobs, mob);
    const horizontal = @sqrt(dx * dx + dz * dz);
    const yaw: f32 = @as(f32, @floatCast(mth.atan2(dz, dx) * @as(f64, @as(f32, 180.0)) / @as(f64, @as(f32, std.math.pi)))) - 90.0;
    const pitch: f32 = @floatCast(-(mth.atan2(dy, horizontal) * @as(f64, @as(f32, 180.0)) / @as(f64, @as(f32, std.math.pi))));
    mob.motion.pitch = turnBy(mob.motion.pitch, pitch, max_pitch);
    mob.motion.yaw = turnBy(mob.motion.yaw, yaw, max_yaw);
}

/// Mob.rotlerp, which unlike the move control's leaves the angle unwrapped.
fn turnBy(from: f32, to: f32, limit: f32) f32 {
    var difference = mth.wrapDegrees(to - from);
    if (difference > limit) difference = limit;
    if (difference < -limit) difference = -limit;
    return from + difference;
}
