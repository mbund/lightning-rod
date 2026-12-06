//! Hunger, as ServerPlayer.doTick runs it: the exhaustion moving costs, the food it spends, the
//! healing a full stomach gives and the starving an empty one deals, peaceful's refill, and the
//! health packet that tells the client all of it once the player's turn is done.

const std = @import("std");
const sessions = @import("sessions");
const minecraft = @import("minecraft_model");
const Players = @import("players").players.Players;
const player_ticks = @import("players").player_ticks;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const food_data = @import("vanilla_player").food_data;
const Difficulty = @import("vanilla_difficulty").Difficulty;
const ItemUsing = @import("vanilla_items").item_using.ItemUsing;
const Levels = @import("vanilla_bodies").levels.Levels;
const body = @import("vanilla_bodies").body;
const fluids = @import("vanilla_bodies").fluids;
const mth = @import("vanilla_bodies").mth;
const PlayerDamage = @import("player_damage.zig").PlayerDamage;

const assert = std.debug.assert;

pub const Hunger = struct {
    pub const id = "minecraft:hunger";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *PlayerStates,
        player_ticks: *player_ticks.PlayerTicks,
        difficulty: *Difficulty,
        damage: *PlayerDamage,
        levels: *Levels,
        /// Not called: hunger takes its turn after the item in use, as vanilla's aiStep and
        /// FoodData.tick come after updatingUsingItem, so eaten food counts this tick.
        using: *ItemUsing,
    };

    /// What the player's own tick keeps of where it is, for the moves that come before the next.
    const Tracked = struct {
        generation: u32 = 0,
        life: u32 = 0,
        /// Entity.tickCount of this life, which peaceful's refill counts by.
        ticks: u32 = 0,
        /// Entity.wasTouchingWater, wasEyeInWater and the swimming flag.
        in_water: bool = false,
        eye_in_water: bool = false,
        swimming: bool = false,
    };

    deps: Dependencies,
    tracked: []Tracked,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Hunger {
        const self = try allocator.create(Hunger);
        const tracked = try allocator.alloc(Tracked, deps.players.records.len);
        @memset(tracked, .{});
        self.* = .{ .deps = deps, .tracked = tracked };
        try deps.players.observeMovement(Hunger, self, onMovement);
        try deps.player_ticks.on(.connection, .init(Hunger, self, turn));
        return self;
    }

    /// The state of the player in a slot, started over for a new connection or life.
    fn trackedOf(self: *Hunger, slot: usize) *Tracked {
        const player = &self.deps.players.records[slot];
        const tracked = &self.tracked[slot];
        const generation = if (player.handle) |handle| handle.generation else 0;
        if (tracked.generation != generation or tracked.life != player.life) tracked.* = .{ .generation = generation, .life = player.life };
        return tracked;
    }

    fn turn(self: *Hunger, slots: []const usize) !void {
        for (slots) |slot| {
            const player = &self.deps.players.records[slot];
            if (player.handle == null or player.stage != .ready) continue;
            // The dead neither hunger nor heal, but hear of their health.
            if (self.deps.player_states.of(player).health > 0) try self.feed(slot);
            if (player.inWorld() and self.deps.player_states.statusChanged(player)) _ = self.deps.player_states.sendStatus(player);
        }
    }

    /// ServerPlayer.tickRegeneration, then FoodData.tick.
    fn feed(self: *Hunger, slot: usize) !void {
        const player = &self.deps.players.records[slot];
        const tracked = self.trackedOf(slot);
        tracked.ticks +%= 1;
        try self.updateWater(slot, tracked);
        const state = self.deps.player_states.of(player);
        const natural = self.deps.player_states.config.natural_regeneration;
        const difficulty = self.deps.difficulty.level;
        // ServerPlayer.tickRegeneration: peaceful heals and fills.
        if (difficulty == .peaceful and natural) {
            if (tracked.ticks % 20 == 0) {
                if (state.health < PlayerStates.max_health) self.deps.player_states.heal(player, 1.0);
                if (state.food.saturation < 20.0) state.food.saturation += 1.0;
            }
            if (tracked.ticks % 10 == 0 and state.food.needsFood()) state.food.level += 1;
        }
        const outcome = state.food.tick(state.health, PlayerStates.max_health, switch (difficulty) {
            .peaceful => .peaceful,
            .easy => .easy,
            .normal => .normal,
            .hard => .hard,
        }, natural);
        if (outcome.heal > 0) self.deps.player_states.heal(player, outcome.heal);
        if (outcome.starve) _ = try self.deps.damage.hurt(slot, .{ .type = .starve }, 1.0);
    }

    /// Entity.updateInWaterStateAndDoFluidPushing, updateFluidOnEyes and Player.updateSwimming,
    /// as far as hunger reads them.
    fn updateWater(self: *Hunger, slot: usize, tracked: *Tracked) !void {
        const player = &self.deps.players.records[slot];
        const level = self.deps.levels.level(player.world);
        const at: [3]f64 = .{ player.position.x, player.position.y, player.position.z };
        const pose = poseOf(player.*, tracked.swimming);
        var ignored: [3]f64 = @splat(0);
        tracked.in_water = (try fluids.heightAndPush(&level, body.makeBox(at, width, pose.height), &ignored, .water, 0.014)).touching;
        const eye = player.position.y + pose.eye;
        const eye_at: [3]i32 = .{ mth.floor(player.position.x), mth.floor(eye), mth.floor(player.position.z) };
        const fluid = try level.fluid(eye_at[0], eye_at[1], eye_at[2]);
        tracked.eye_in_water = fluid.fluid == .water and try fluids.top(&level, eye_at[0], eye_at[1], eye_at[2], fluid) > eye;
        // Player.updateSwimming: a sprinting player under water swims, and goes on while in it.
        const gamemode = self.deps.player_states.of(player).gamemode;
        const passenger = self.deps.players.vehicleOf(slot) != null;
        if (gamemode == .spectator) {
            tracked.swimming = false;
        } else if (tracked.swimming) {
            tracked.swimming = player.flags.sprinting and tracked.in_water and !passenger;
        } else {
            const feet = try level.fluid(mth.floor(player.position.x), mth.floor(player.position.y), mth.floor(player.position.z));
            tracked.swimming = player.flags.sprinting and tracked.eye_in_water and !passenger and feet.fluid == .water;
        }
    }

    const width: f32 = 0.6;
    const Pose = struct { height: f32, eye: f64 };

    /// The player's box height and eye height by pose: swimming, crouching or standing.
    fn poseOf(player: Players.Player, swimming: bool) Pose {
        if (swimming) return .{ .height = 0.6, .eye = 0.4 };
        if (player.flags.sneaking) return .{ .height = 1.5, .eye = 1.27 };
        return .{ .height = 1.8, .eye = 1.62 };
    }

    /// handleMovePlayer for hunger: a jump, as the server tells one, then
    /// ServerPlayer.checkMovementStatistics of what the move took.
    fn onMovement(self: *Hunger, handle: sessions.Handle, movement: minecraft.Movement, before: Players.Before) !void {
        const position = movement.position orelse return;
        const player = &self.deps.players.records[handle.index];
        const tracked = self.trackedOf(handle.index);
        const dx = position.x - before.position.x;
        const dy = position.y - before.position.y;
        const dz = position.z - before.position.z;
        // ServerPlayer.jumpFromGround: a jump costs more while sprinting.
        if (before.on_ground and !movement.on_ground and dy > 0)
            self.deps.player_states.exhaust(player, if (player.flags.sprinting) 0.2 else 0.05);
        if (dx == 0 and dy == 0 and dz == 0) return;
        const all = centimeters(dx * dx + dy * dy + dz * dz);
        const flat = centimeters(dx * dx + dz * dz);
        const flying = self.deps.player_states.of(player).flying;
        // Swimming, walking under water and wading cost the same. Climbing, gliding and flying
        // cost nothing, and on the ground only sprinting does.
        const cost: f32, const distance: i32 = if (tracked.swimming and !flying)
            .{ 0.01, all }
        else if (tracked.eye_in_water)
            .{ 0.01, all }
        else if (tracked.in_water)
            .{ 0.01, flat }
        else if (!movement.on_ground or !player.flags.sprinting)
            return
        else if (try self.climbing(player.world, position))
            return
        else
            .{ 0.1, flat };
        if (distance > 0) self.deps.player_states.exhaust(player, cost * @as(f32, @floatFromInt(distance)) * 0.01);
    }

    /// LivingEntity.onClimbable at the block the player stands in.
    fn climbing(self: *Hunger, world: u32, position: minecraft.Position) !bool {
        const level = self.deps.levels.level(world);
        return body.climbableAt(&level, .{ mth.floor(position.x), mth.floor(position.y), mth.floor(position.z) });
    }

    /// Math.round((float) sqrt(squared) * 100f): a distance in whole centimeters.
    fn centimeters(squared: f64) i32 {
        const length: f32 = @floatCast(@sqrt(squared));
        return @intFromFloat(@floor(length * 100.0 + 0.5));
    }
};

test "moves cost hunger by centimeter as vanilla rounds them" {
    try std.testing.expectEqual(@as(i32, 100), Hunger.centimeters(1));
    try std.testing.expectEqual(@as(i32, 28), Hunger.centimeters(0.28 * 0.28));
    try std.testing.expectEqual(@as(i32, 0), Hunger.centimeters(0.004 * 0.004));
}
