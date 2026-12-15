//! CandleBlock: up to four candles of a colour stand together on a top that holds its center. Fire
//! starters and burning projectiles light them (fire_starters.zig, projectiles.zig), an empty hand
//! puts them out, and so does water (fluids.zig).

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const game_data = @import("game_data");
const state_names = @import("vanilla_content").state_names;
const hits = @import("vanilla_bodies").hits;
const Hits = hits.Hits;
const chunks = @import("chunks");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Effects = @import("vanilla_world").world_effects.Effects;
const BlockActions = @import("block_actions.zig").BlockActions;
const BlockLoot = @import("block_loot.zig").BlockLoot;
const Blocks = @import("vanilla_content").blocks.Blocks;
const placement = @import("placement.zig");

pub const Candles = struct {
    pub const id = "minecraft:candles";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        player_states: *PlayerStates,
        loot: *BlockLoot,
        block_definitions: *Blocks,
        hits: *Hits,
        generators: *lightning_rod.Generators,
    };

    /// The plain candle, then the sixteen dyed ones in the registry's order.
    pub const colours = 17;
    pub const colour_names = [colours][]const u8{ "", "white_", "orange_", "magenta_", "light_blue_", "yellow_", "lime_", "pink_", "gray_", "light_gray_", "cyan_", "purple_", "blue_", "brown_", "green_", "red_", "black_" };
    /// The candle blocks, by colour.
    pub const names = byColour("candle");
    /// The candle cake blocks, by colour of their candle.
    pub const cake_names = byColour("candle_cake");

    fn byColour(comptime block: []const u8) [colours][]const u8 {
        var all: [colours][]const u8 = undefined;
        for (&all, colour_names) |*name, colour| name.* = "minecraft:" ++ colour ++ block;
        return all;
    }
    /// Each colour's states: candles 1 to 4, then lit and waterlogged, each true before false.
    const per_colour = 16;
    pub const Properties = struct { colour: u5, candles: u3, lit: bool, waterlogged: bool };

    deps: Dependencies,
    effects: Effects,
    /// Level.threadSafeRandom, which seeds the sounds candles make.
    sound_seeds: std.Random.DefaultPrng,
    first: u16,
    air: u16,
    water: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Candles {
        const self = try allocator.create(Candles);
        self.* = .{
            .deps = deps,
            .effects = try .init(allocator, deps.players),
            .sound_seeds = .init(0x63616e646c65),
            .first = @intCast(game_data.registry.blockStateId("minecraft:candle[candles=1,lit=true,waterlogged=true]").?),
            .air = @intCast(game_data.registry.blockStateId("minecraft:air").?),
            .water = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?),
        };
        try deps.generators.keep(id ++ ".sound_seeds", .xoshiro(&self.sound_seeds));
        // The layout the properties are read from, checked against every name.
        for (0..colours * per_colour) |offset| {
            const state = self.first + @as(u16, @intCast(offset));
            const properties = self.propertiesOf(state);
            const name = game_data.registry.blockStateName(state).?;
            var buffer: [96]u8 = undefined;
            const expected = try std.fmt.bufPrint(&buffer, "minecraft:{s}candle[candles={d},lit={},waterlogged={}]", .{ colour_names[properties.colour], properties.candles, properties.lit, properties.waterlogged });
            if (!std.mem.eql(u8, name, expected)) return error.UnexpectedCandleStates;
        }
        for (names) |name| try deps.world_blocks.on(.shape, state_names.statesOf(name) orelse return error.UnknownBlock, .init(Candles, self, shape));
        try deps.block_definitions.registerDouse(&names, .{ .sound = "minecraft:block.candle.extinguish" });
        try deps.actions.register(&names, .init(self, apply));
        try deps.hits.registerProjectileHit(&names, .{ .context = self, .run = projectileHit });
        return self;
    }

    pub fn isCandle(self: *const Candles, state: u16) bool {
        return state >= self.first and state < self.first + colours * per_colour;
    }

    /// AbstractCandleBlock.onProjectileHit: a burning projectile lights candles that are out and
    /// dry, CandleBlock.canBeLit, with flags 11.
    fn projectileHit(context: *anyopaque, hit: hits.BlockHit) anyerror!void {
        const self: *Candles = @ptrCast(@alignCast(context));
        if (!hit.burning) return;
        var properties = self.propertiesOf(hit.state);
        if (properties.lit or properties.waterlogged) return;
        properties.lit = true;
        try self.deps.world_blocks.set(hit.world, &.{.{ .position = hit.position, .state = self.stateOf(properties) }}, .{ .immediate = true });
    }

    pub fn propertiesOf(self: *const Candles, state: u16) Properties {
        std.debug.assert(self.isCandle(state));
        const offset = state - self.first;
        const within = offset % per_colour;
        return .{ .colour = @intCast(offset / per_colour), .candles = @intCast(within / 4 + 1), .lit = within & 2 == 0, .waterlogged = within & 1 == 0 };
    }

    pub fn stateOf(self: *const Candles, properties: Properties) u16 {
        std.debug.assert(properties.colour < colours and properties.candles >= 1 and properties.candles <= 4);
        return self.first + @as(u16, properties.colour) * per_colour + (@as(u16, properties.candles) - 1) * 4 + @as(u16, @intFromBool(!properties.lit)) * 2 + @intFromBool(!properties.waterlogged);
    }

    /// CandleBlock.canSurvive: Block.canSupportCenter of the block below, from above.
    fn survives(self: *Candles, world: u32, position: chunks.Position) !bool {
        const below = (try self.deps.world_blocks.read(1, world, .{.{ .x = position.x, .y = position.y - 1, .z = position.z }}))[0];
        return game_data.physics.get(below).center_support;
    }

    fn apply(self: *Candles, request: BlockActions.Request) !BlockActions.Result {
        const world = request.player.world;
        switch (request.action) {
            .place => {
                // BlockItem.canPlace: what cannot stand there is not placed.
                if (!try self.survives(world, request.position)) return .denied;
                // CandleBlock.getStateForPlacement: placement only reaches a candle when it takes
                // one more, which keeps whether it burns and holds water.
                const previous = (try self.deps.world_blocks.read(1, world, .{request.position}))[0];
                if (!self.isCandle(previous)) return .pass;
                var properties = self.propertiesOf(previous);
                std.debug.assert(properties.candles < 4 and properties.colour == self.propertiesOf(request.state).colour);
                properties.candles += 1;
                const state = self.stateOf(properties);
                if (placement.obstructed(self.deps.players, self.deps.player_states, world, request.position, state)) return .denied;
                try self.deps.world_blocks.set(world, &.{.{ .position = request.position, .state = state }}, .{});
                return .applied;
            },
            .use => {
                // CandleBlock.useItemOn: an empty hand that may build puts a lit candle out.
                if (request.held != null or !self.propertiesOf(request.state).lit) return .pass;
                const gamemode = self.deps.player_states.of(request.player).gamemode;
                if (gamemode != .survival and gamemode != .creative) return .pass;
                try self.extinguish(world, request.position, request.state);
                return .applied;
            },
            .remove => return .pass,
        }
    }

    /// AbstractCandleBlock.extinguish: unlit with flags 11, then the sound.
    pub fn extinguish(self: *Candles, world: u32, position: chunks.Position, state: u16) !void {
        var properties = self.propertiesOf(state);
        properties.lit = false;
        try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = self.stateOf(properties) }}, .{ .immediate = true });
        self.effects.blockSound(world, position, "minecraft:block.candle.extinguish", .blocks, 1, 1, @bitCast(self.sound_seeds.next()), null);
    }

    /// CandleBlock.updateShape: without its support the candle is destroyed, Block.updateOrDestroy's
    /// Level.destroyBlock: the break effect, the candles dropped, and what water it held left.
    fn shape(self: *Candles, reaction: reactions.Reaction) !void {
        if (reaction.direction != .down) return;
        if (game_data.physics.get(reaction.other).center_support) return;
        self.effects.worldEvent(reaction.world, reaction.position, 2001, reaction.state);
        if (!reaction.flags.suppress_drops) try self.deps.loot.dropResources(&.{.{ .world = reaction.world, .position = reaction.position, .state = reaction.state, .entity = false }});
        const left = if (self.propertiesOf(reaction.state).waterlogged) self.water else self.air;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = left }}, .{}, reaction.limit);
    }
};
