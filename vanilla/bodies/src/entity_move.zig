//! Entity.move with MoverType.SELF, as every entity that moves itself goes through it: the move
//! collides, keeps the movement block effects go over, ends a fall where it passes water or a
//! block that ends one, finds the ground and the block it stands on, and once the kind's own
//! checkFallDamage has run, stops along the axes it was blocked on, bounces off what it landed on,
//! and is slowed by the block it is on. Mobs, boats and primed TNT share it.

const std = @import("std");
const game_data = @import("game_data");
const body = @import("body.zig");
const clip = @import("clip.zig");
const mth = @import("mth.zig");
const block_effects = @import("block_effects.zig");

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
        kept = .{ .from = from, .to = to, .axis_independent = true };
        mover.position.* = to;
    }
    mover.on_ground.* = requested[1] != moved[1] and requested[1] < 0;
    try checkSupportingBlock(level, mover, moved);
    const on = try body.onPos(level, mover.supporting.*, mover.position.*, 0.2);
    return .{ .requested = requested, .moved = moved, .kept = kept, .on = on, .on_state = try level.state(on[0], on[1], on[2]) };
}

/// Entity.move after checkFallDamage, for what it did not remove: stopped along the axes it was
/// blocked on, bounced off what it landed on, and slowed by the block it is on. For what is not
/// living, with nothing between, as mobs have their steps.
pub fn finish(level: *const body.Level, mover: Mover, moved: Moved) !void {
    stopBlocked(mover, moved);
    if (moved.vertical()) afterFallOn(level, mover.velocity, moved.on_state, false);
    const factor = try blockSpeedFactor(level, mover.position.*, mover.supporting.*);
    mover.velocity[0] *= factor;
    mover.velocity[2] *= factor;
}

/// Entity.move: the motion along an axis the move was blocked on stops.
pub fn stopBlocked(mover: Mover, moved: Moved) void {
    if (moved.blockedX()) mover.velocity[0] = 0;
    if (moved.blockedZ()) mover.velocity[2] = 0;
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

/// Block.updateEntityMovementAfterFallOn, after a move that stopped vertically: slime and beds
/// bounce what falls on them, what is not living less, and the rest stops it falling.
pub fn afterFallOn(level: *const body.Level, velocity: *[3]f64, block: u16, living: bool) void {
    const entry = level.blocks.get(block);
    const bounce: f64 = if (living) 1.0 else 0.8;
    if (entry.kind == .slime_block) {
        if (velocity[1] < 0) velocity[1] = -velocity[1] * bounce;
        return;
    }
    if (entry.flags.bed) {
        if (velocity[1] < 0) velocity[1] = -velocity[1] * @as(f64, @as(f32, 0.66)) * bounce;
        return;
    }
    // Vec3.multiply(1, 0, 1), which keeps the sign of what it zeroes.
    velocity[1] *= 0;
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
