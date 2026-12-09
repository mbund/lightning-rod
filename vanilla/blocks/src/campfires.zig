//! CampfireBlock and SoulCampfireBlock: placed facing where the player looks, lit unless placed
//! in water, and a signal fire over a hay bale, which they keep up with as the block below changes.
//! Water filling one puts it out (fluids.zig), as do shovels (tool_actions.zig).

const std = @import("std");
const game_data = @import("game_data");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const BlockActions = @import("block_actions.zig").BlockActions;
const placement = @import("placement.zig");

pub const Campfires = struct {
    pub const id = "minecraft:campfires";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        player_states: *PlayerStates,
    };

    /// Direction.from2DDataValue order, which Direction.fromYRot indexes by quarter turn.
    pub const Facing = enum(u2) { south, west, north, east };
    pub const Kind = enum(u1) { campfire, soul_campfire };
    pub const Properties = struct { facing: Facing, lit: bool, signal_fire: bool, waterlogged: bool };

    deps: Dependencies,
    /// Each kind's 32 states, in the registry's order: facing, then lit, signal fire and waterlogged,
    /// each true before false.
    first: [2]u16,
    hay_block: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Campfires {
        const self = try allocator.create(Campfires);
        self.* = .{ .deps = deps, .first = undefined, .hay_block = game_data.registry.block_state_to_block[@intCast(game_data.registry.blockStateId("minecraft:hay_block[axis=y]").?)] };
        for (&self.first, [_][]const u8{ "campfire", "soul_campfire" }) |*first, name| {
            var buffer: [96]u8 = undefined;
            first.* = @intCast(game_data.registry.blockStateId(try std.fmt.bufPrint(&buffer, "minecraft:{s}[facing=north,lit=true,signal_fire=true,waterlogged=true]", .{name})).?);
            // The layout `stateOf` counts on, checked against every name.
            for (0..32) |offset| {
                const state: u16 = first.* + @as(u16, @intCast(offset));
                const properties = self.propertiesOf(state);
                const expected = try std.fmt.bufPrint(&buffer, "minecraft:{s}[facing={t},lit={},signal_fire={},waterlogged={}]", .{ name, properties.facing, properties.lit, properties.signal_fire, properties.waterlogged });
                if (!std.mem.eql(u8, game_data.registry.blockStateName(state).?, expected)) return error.UnexpectedCampfireStates;
            }
            try deps.actions.register(BlockActions.Handler.init(self, first.*, first.* + 31, apply));
            var states: [32]u16 = undefined;
            for (&states, 0..) |*state, offset| state.* = first.* + @as(u16, @intCast(offset));
            try deps.world_blocks.on(.shape, &states, .init(Campfires, self, shape));
        }
        return self;
    }

    /// The registry orders facings north, south, west, east.
    const registry_facing = [4]Facing{ .north, .south, .west, .east };

    pub fn kindOf(self: *const Campfires, state: u16) ?Kind {
        for (self.first, 0..) |first, kind| if (state >= first and state < first + 32) return @fromBackingInt(@intCast(kind));
        return null;
    }

    pub fn propertiesOf(self: *const Campfires, state: u16) Properties {
        const offset = state - self.first[@backingInt(self.kindOf(state).?)];
        return .{
            .facing = registry_facing[offset / 8],
            .lit = offset & 4 == 0,
            .signal_fire = offset & 2 == 0,
            .waterlogged = offset & 1 == 0,
        };
    }

    pub fn stateOf(self: *const Campfires, kind: Kind, properties: Properties) u16 {
        const facing: u16 = @intCast(std.mem.indexOfScalar(Facing, &registry_facing, properties.facing).?);
        return self.first[@backingInt(kind)] + facing * 8 + @as(u16, @intFromBool(!properties.lit)) * 4 + @as(u16, @intFromBool(!properties.signal_fire)) * 2 + @intFromBool(!properties.waterlogged);
    }

    /// CampfireBlock.isSmokeSource.
    fn smokes(self: *const Campfires, below: u16) bool {
        return game_data.registry.block_state_to_block[below] == self.hay_block;
    }

    fn apply(self: *Campfires, request: BlockActions.Request) !BlockActions.Result {
        if (request.action != .place) return .pass;
        // CampfireBlock.getStateForPlacement: placement already let still water in, which is what
        // puts it out.
        const world = request.player.world;
        const position = request.position;
        const water = self.propertiesOf(request.state).waterlogged;
        const below = (try self.deps.world_blocks.read(1, world, .{.{ .x = position.x, .y = position.y - 1, .z = position.z }}))[0];
        const quarter: usize = @intFromFloat(@mod(@floor(request.player.rotation.yaw / 90.0 + 0.5), 4));
        const state = self.stateOf(self.kindOf(request.state).?, .{
            .facing = @fromBackingInt(@intCast(quarter)),
            .lit = !water,
            .signal_fire = self.smokes(below),
            .waterlogged = water,
        });
        if (placement.obstructed(self.deps.players, self.deps.player_states, world, position, state)) return .denied;
        try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = state }}, .{});
        return .applied;
    }

    /// CampfireBlock.updateShape: the signal fire follows the block below.
    fn shape(self: *Campfires, reaction: reactions.Reaction) !void {
        if (reaction.direction != .down) return;
        var properties = self.propertiesOf(reaction.state);
        const signal = self.smokes(reaction.other);
        if (properties.signal_fire == signal) return;
        properties.signal_fire = signal;
        // Block.updateOrDestroy sets the new state with the shape's flags, drops allowed.
        var flags = reaction.flags;
        flags.suppress_drops = false;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = self.stateOf(self.kindOf(reaction.state).?, properties) }}, flags, reaction.limit);
    }
};
