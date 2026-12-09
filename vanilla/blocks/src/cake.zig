//! CakeBlock: a hungry player bites it from the main hand, seven bites to the plate, and a cake
//! with nothing solid under it goes.

const std = @import("std");
const game_data = @import("game_data");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const BlockActions = @import("block_actions.zig").BlockActions;
const Effects = @import("vanilla_world").world_effects.Effects;
const Players = @import("players").players.Players;

pub const Cake = struct {
    pub const id = "minecraft:cake";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        player_states: *PlayerStates,
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
    };

    /// CakeBlock.MAX_BITES.
    const max_bites = 6;

    deps: Dependencies,
    effects: Effects,
    /// The uneaten cake, and the bites after it in order.
    uneaten: u16,
    air: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Cake {
        const self = try allocator.create(Cake);
        const uneaten: u16 = @intCast(game_data.registry.blockStateId("minecraft:cake[bites=0]").?);
        for (0..max_bites + 1) |bites| {
            var name: [32]u8 = undefined;
            const state = game_data.registry.blockStateId(try std.fmt.bufPrint(&name, "minecraft:cake[bites={d}]", .{bites})).?;
            std.debug.assert(state == uneaten + bites);
        }
        self.* = .{ .deps = deps, .effects = try .init(allocator, deps.players), .uneaten = uneaten, .air = @intCast(game_data.registry.blockStateId("minecraft:air").?) };
        try deps.actions.register(BlockActions.Handler.init(self, uneaten, uneaten + max_bites, use));
        var states: [max_bites + 1]u16 = undefined;
        for (&states, 0..) |*state, bites| state.* = uneaten + @as(u16, @intCast(bites));
        try deps.world_blocks.on(.shape, &states, .init(Cake, self, shape));
        return self;
    }

    /// CakeBlock.useItemOn gives way to the empty hand, which ServerPlayerGameMode tries only for
    /// the main hand, and CakeBlock.eat.
    fn use(self: *Cake, request: BlockActions.Request) !BlockActions.Result {
        if (request.action != .use) return .pass;
        const hit = request.hit orelse return .pass;
        if (hit.hand != 0) return .pass;
        const state = self.deps.player_states.of(request.player);
        if (state.gamemode == .spectator) return .pass;
        if (!self.deps.player_states.canEat(request.player, false)) return .pass;
        state.food.eatModified(2, 0.1);
        const bites = request.state - self.uneaten;
        const position = request.position;
        // Level.setBlock with flags 3, or Level.removeBlock with them.
        const next = if (bites < max_bites) request.state + 1 else self.air;
        try self.deps.world_blocks.set(request.player.world, &.{.{ .position = position, .state = next }}, .{});
        return .applied;
    }

    /// CakeBlock.updateShape: off what is not solid, the cake is air, which Block.updateOrDestroy
    /// turns into Level.destroyBlock: the break effect, and nothing dropped as cake drops nothing.
    fn shape(self: *Cake, reaction: reactions.Reaction) !void {
        if (reaction.direction != .down) return;
        if (game_data.physics.mobState(reaction.other).solid) return;
        self.effects.worldEvent(reaction.world, reaction.position, 2001, reaction.state);
        // Level.destroyBlock sets with flags 3, however deep the shape went.
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = self.air }}, .{}, reaction.limit);
    }
};
