//! Concrete powder, as vanilla 1.21.8's ConcretePowderBlock: a falling block that becomes its
//! concrete where water touches it, as it is placed, as a neighbour changes, and as it lands, and
//! that lands where its fall crosses water.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const state_names = @import("vanilla_content").state_names;
const vanilla_blocks = @import("vanilla_blocks");
const Levels = @import("vanilla_bodies").levels.Levels;
const falling_blocks = @import("falling_blocks.zig");

const BlockActions = vanilla_blocks.block_actions.BlockActions;
const Direction = vanilla_blocks.direction.Direction;
const placement = vanilla_blocks.placement;
const FallingBlocks = falling_blocks.FallingBlocks;
const registry = game_data.registry;
const assert = std.debug.assert;

const suffix = "_powder";

pub const ConcretePowder = struct {
    pub const id = "minecraft:concrete_powder";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        falling_blocks: *FallingBlocks,
        world_blocks: *WorldBlocks,
        levels: *Levels,
        actions: *BlockActions,
        players: *Players,
        player_states: *PlayerStates,
    };

    deps: Dependencies,
    /// By block: the concrete a powder becomes, which has a single state, as the powder has.
    concrete: []?u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*ConcretePowder {
        const self = try allocator.create(ConcretePowder);
        self.* = .{ .deps = deps, .concrete = try allocator.alloc(?u16, registry.blocks.len) };
        @memset(self.concrete, null);
        // Each powder is named for its concrete.
        var names: std.ArrayList([]const u8) = .empty;
        for (0..registry.blocks.len) |index| {
            const name = state_names.nameOf(@intCast(index));
            if (!std.mem.endsWith(u8, name, "_concrete" ++ suffix)) continue;
            const concrete = state_names.statesOf(name[0 .. name.len - suffix.len]) orelse return error.UnknownBlock;
            assert(concrete.len == 1 and state_names.statesOfBlock(@intCast(index)).len == 1);
            self.concrete[index] = concrete[0];
            try names.append(allocator, name);
        }
        if (names.items.len == 0) return error.UnknownBlock;
        try deps.falling_blocks.registerFallable(names.items, .{ .context = self, .on_land = land, .shape = shape, .hardens_in_water = true });
        try deps.actions.register(names.items, .init(self, apply));
        return self;
    }

    fn concreteOf(self: *const ConcretePowder, state: u16) u16 {
        return self.concrete[registry.block_state_to_block[state]].?;
    }

    /// ConcretePowderBlock.onLand: what it replaced held water, or water touches it.
    fn land(raw: *anyopaque, landing: falling_blocks.Landing) anyerror!void {
        const self: *ConcretePowder = @ptrCast(@alignCast(raw));
        if (!try self.shouldSolidify(landing.world, landing.position, landing.replaced)) return;
        try self.deps.world_blocks.set(landing.world, &.{.{ .position = landing.position, .state = self.concreteOf(landing.state) }}, .{});
    }

    /// ConcretePowderBlock.updateShape: concrete where water touches it, else it looks below.
    fn shape(raw: *anyopaque, reaction: reactions.Reaction) anyerror!bool {
        const self: *ConcretePowder = @ptrCast(@alignCast(raw));
        if (!try self.touchesLiquid(reaction.world, reaction.position)) return false;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = self.concreteOf(reaction.state) }}, .{}, reaction.limit);
        return true;
    }

    /// ConcretePowderBlock.getStateForPlacement: concrete where what it replaces holds water or
    /// water touches it.
    fn apply(self: *ConcretePowder, request: BlockActions.Request) !BlockActions.Result {
        if (request.action != .place) return .pass;
        const world = request.player.world;
        if (!try self.shouldSolidify(world, request.position, try self.read(world, request.position))) return .pass;
        const concrete = self.concreteOf(request.state);
        if (placement.obstructed(self.deps.players, self.deps.player_states, world, request.position, concrete)) return .denied;
        try self.deps.world_blocks.set(world, &.{.{ .position = request.position, .state = concrete }}, .{});
        return .applied;
    }

    fn shouldSolidify(self: *ConcretePowder, world: u32, position: chunks.Position, state: u16) !bool {
        return canSolidify(state) or try self.touchesLiquid(world, position);
    }

    /// ConcretePowderBlock.touchesLiquid: water beside or above whose face toward it is not full.
    /// Vanilla reads its cell for the face below, not the cell below, so below counts only where
    /// its own cell holds water.
    fn touchesLiquid(self: *ConcretePowder, world: u32, position: chunks.Position) !bool {
        for (std.enums.values(Direction)) |direction| {
            if (direction == .down and !canSolidify(try self.read(world, position))) continue;
            const step = direction.step();
            const at: chunks.Position = .{ .x = position.x + step[0], .y = position.y + step[1], .z = position.z + step[2] };
            const neighbour = try self.read(world, at);
            if (canSolidify(neighbour) and game_data.physics.get(neighbour).sturdy & direction.opposite().sturdyBit() == 0) return true;
        }
        return false;
    }

    /// ConcretePowderBlock.canSolidify: its fluid is water, still or flowing.
    fn canSolidify(state: u16) bool {
        return game_data.physics.get(state).fluid == .water;
    }

    /// A block, air outside the world, where vanilla reads void air.
    fn read(self: *ConcretePowder, world: u32, position: chunks.Position) !u16 {
        const level = self.deps.levels.level(world);
        if (position.y < level.minimum_y or position.y >= level.minimum_y + level.height) return @intCast(registry.block_air_default_state);
        return (try self.deps.world_blocks.read(1, world, .{position}))[0];
    }
};
