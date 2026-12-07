//! Entity.move with MoverType.SELF, as every entity that moves itself goes through it: the move
//! collides, keeps the movement block effects go over, ends a fall where it passes water or a
//! block that ends one, finds the ground and the block it stands on, and once the kind's own
//! checkFallDamage has run, turns its motion back where it was blocked, bounces off what it
//! landed on, and is slowed by the block it is on. Mobs, boats and primed TNT share it.

const std = @import("std");
const game_data = @import("game_data");
const body = @import("body.zig");
const clip = @import("clip.zig");
const mth = @import("mth.zig");
const block_effects = @import("block_effects.zig");
const mob_blocks = @import("mob_blocks.zig");

/// What moves, where its kind keeps it.
pub const Mover = struct {
    position: *[3]f64,
    velocity: *[3]f64,
    /// Entity.stuckSpeedMultiplier, which a move takes and clears.
    stuck: *[3]f64,
    on_ground: *bool,
    /// Entity.onGroundNoBlocks.
    on_ground_no_blocks: *bool,
    /// Entity.mainSupportingBlockPos.
    supporting: *?[3]i32,
    fall_distance: *f64,
    /// Its size, which its box is made by, as body.makeBox makes it.
    width: f32,
    height: f32,
    /// What it collides as.
    context: body.Context,
    /// Entity.maxUpStep.
    step_height: f32 = 0,
};

/// What the first part of a move found, which its kind's checkFallDamage and the rest go by.
pub const Moved = struct {
    requested: [3]f64,
    moved: [3]f64,
    /// The movement block effects go over, if it moved.
    kept: ?block_effects.Movement,
    /// Entity.getOnPosLegacy, and the block there.
    on: [3]i32,
    on_state: u16,

    pub fn blockedX(self: Moved) bool {
        return !mth.equal(self.requested[0], self.moved[0]);
    }

    pub fn blockedZ(self: Moved) bool {
        return !mth.equal(self.requested[2], self.moved[2]);
    }

    /// Entity.verticalCollision. Entities on the server are their own authority, so the vertical
    /// flags always update.
    pub fn vertical(self: Moved) bool {
        return self.requested[1] != self.moved[1];
    }
};

/// Entity.move up to checkFallDamage, which each kind has its own of.
pub fn begin(level: *const body.Level, mover: Mover, requested_in: [3]f64) !Moved {
    var requested = requested_in;
    if (lengthSquared(mover.stuck.*) > 1.0e-7) {
        const stuck = mover.stuck.*;
        requested = .{ requested[0] * stuck[0], requested[1] * stuck[1], requested[2] * stuck[2] };
        mover.stuck.* = .{ 0, 0, 0 };
        mover.velocity.* = .{ 0, 0, 0 };
    }
    const moved = try body.collide(level, body.makeBox(mover.position.*, mover.width, mover.height), requested, mover.context, mover.on_ground.*, mover.step_height);
    const moved_squared = lengthSquared(moved);
    var kept: ?block_effects.Movement = null;
    if (moved_squared > 1.0e-7 or lengthSquared(requested) - moved_squared < 1.0e-7) {
        const from = mover.position.*;
        const to: [3]f64 = .{ from[0] + moved[0], from[1] + moved[1], from[2] + moved[2] };
        // A fall through water or a block that ends one ends it.
        if (mover.fall_distance.* != 0 and moved_squared >= 1.0) {
            if (try clip.clip(level, from, to, .fall_damage_resetting, .water, mover.context) != null) mover.fall_distance.* = 0;
        }
        kept = .{ .from = from, .to = to, .original = requested_in };
        mover.position.* = to;
    }
    mover.on_ground.* = requested[1] != moved[1] and requested[1] < 0;
    try checkSupportingBlock(level, mover, moved);
    const on = try body.onPos(level, mover.supporting.*, mover.position.*, 0.2);
    return .{ .requested = requested, .moved = moved, .kept = kept, .on = on, .on_state = try level.state(on[0], on[1], on[2]) };
}

/// Entity.move after checkFallDamage, for what it did not remove: its motion turned back where
/// the move was blocked, and slowed by the block it is on. For what is not living, with nothing
/// between, as mobs have their steps.
pub fn finish(level: *const body.Level, mover: Mover, moved: Moved, bounce: Bounce) !void {
    restitute(level, mover.velocity, moved, bounce);
    const factor = try blockSpeedFactor(level, mover.position.*, mover.supporting.*);
    mover.velocity[0] *= factor;
    mover.velocity[2] *= factor;
}

/// What Entity.restituteMovementAfterCollisions asks of the body.
pub const Bounce = struct {
    /// Entity.getEntityBounciness: a living body's bounciness attribute, else none.
    entity: f64 = 0,
    /// Entity.getBlockBounciness: a block bounces a living body fully, anything else 0.8 as much.
    living: bool = false,
    /// Entity.isSuppressingBounce: sneaking.
    suppressing: bool = false,
    /// Entity.getEffectiveGravity, before the bounce.
    gravity: f64,
    /// Entity.getAirDrag.
    air_drag: f32,
};

/// Entity.restituteMovementAfterCollisions, from 26.2, after a move blocked along some axis, as
/// Entity.move calls it where canSimulateMovement: the motion along a blocked axis turns back
/// by the body's bounciness, so stops but for a bouncy living body, keeping the sign of zero
/// that negation gives. A fall onto a block bounces by the most of the block's and the body's,
/// short of what gravity and drag took on the way, unless it fell slower than gravity pulls.
pub fn restitute(level: *const body.Level, velocity: *[3]f64, moved: Moved, bounce: Bounce) void {
    const old = velocity.*;
    var bounciness: f64 = if (bounce.suppressing) 0 else bounce.entity;
    if (moved.blockedX()) velocity[0] = -old[0] * bounciness;
    if (moved.blockedZ()) velocity[2] = -old[2] * bounciness;
    if (!moved.vertical()) return;
    if (moved.requested[1] < 0) {
        const entry = level.blocks.get(moved.on_state);
        // BlockTags.SUPPRESSES_BOUNCE holds honey alone.
        bounciness = if (-old[1] < bounce.gravity or bounce.suppressing or entry.kind == .honey_block) 0 else @max(bounciness, blockBounciness(entry, bounce.living));
    }
    var kept: f64 = 0;
    var drag: f64 = 1;
    if (bounciness > 0) {
        // What of its motion the move used, which gravity and drag were spent on.
        const used = moved.moved[1] / old[1];
        kept = used * bounce.gravity;
        // Mth.lerp(used, 1, getAirDrag()).
        drag = 1 + used * (@as(f64, bounce.air_drag) - 1);
    }
    velocity[1] = (kept - old[1]) * drag * bounciness;
}

/// Entity.getBlockBounciness: BlockBehaviour.Properties.bounceRestitution, which is 1 for slime
/// and 0.75 for beds, none for the rest, and for what is not living 0.8 of it, in floats.
fn blockBounciness(entry: mob_blocks.State, living: bool) f64 {
    var restitution: f32 = if (entry.kind == .slime_block) 1 else if (entry.flags.bed) 0.75 else 0;
    if (!living) restitution *= 0.8;
    return restitution;
}

/// Entity.checkSupportingBlock, after a move that may have landed, from the colliders the move
/// gathered where they hold what it would meet.
pub fn checkSupportingBlock(level: *const body.Level, mover: Mover, moved: [3]f64) !void {
    if (!mover.on_ground.*) {
        mover.on_ground_no_blocks.* = false;
        mover.supporting.* = null;
        return;
    }
    const at = mover.position.*;
    const box = body.makeBox(at, mover.width, mover.height);
    const context: body.Context = .{ .bottom = at[1], .fall_distance = mover.fall_distance.* };
    const found = try body.supportingAfterMove(level, box, context, at, moved, mover.on_ground_no_blocks.*);
    mover.supporting.* = found;
    mover.on_ground_no_blocks.* = found == null;
}

/// Entity.getBlockSpeedFactor: the block it is in, or the one under it, but in water.
pub fn blockSpeedFactor(level: *const body.Level, position: [3]f64, supporting: ?[3]i32) !f32 {
    const at: [3]i32 = .{ mth.floor(position[0]), mth.floor(position[1]), mth.floor(position[2]) };
    const state = try level.state(at[0], at[1], at[2]);
    const factor = game_data.physics.get(state).speed;
    const kind = level.blocks.get(state).kind;
    if (kind == .water or kind == .bubble_column) return factor;
    if (factor != 1.0) return factor;
    const under = try body.onPos(level, supporting, position, 0.500001);
    return game_data.physics.get(try level.state(under[0], under[1], under[2])).speed;
}

fn lengthSquared(value: [3]f64) f64 {
    return value[0] * value[0] + value[1] * value[1] + value[2] * value[2];
}
