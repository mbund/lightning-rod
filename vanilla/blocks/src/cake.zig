//! CakeBlock: a hungry player bites it from the main hand, seven bites to the plate, and a cake
//! with nothing solid under it goes. A candle on an uneaten cake makes a candle cake
//! (CandleCakeBlock), which an empty hand on its candle puts out, and whose first bite drops the
//! candle and leaves the cake.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const game_data = @import("game_data");
const state_names = @import("vanilla_content").state_names;
const hits = @import("vanilla_bodies").hits;
const Hits = hits.Hits;
const chunks = @import("chunks");
const inventories = @import("inventories");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
const Items = @import("vanilla_items").items.Items;
const BlockActions = @import("block_actions.zig").BlockActions;
const BlockLoot = @import("block_loot.zig").BlockLoot;
const Effects = @import("vanilla_world").world_effects.Effects;
const Players = @import("players").players.Players;
const Candles = @import("candles.zig").Candles;

pub const Cake = struct {
    pub const id = "minecraft:cake";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        player_states: *PlayerStates,
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        held_items: *HeldItems,
        items: *Items,
        loot: *BlockLoot,
        hits: *Hits,
        generators: *lightning_rod.Generators,
    };

    /// CakeBlock.MAX_BITES.
    const max_bites = 6;

    deps: Dependencies,
    effects: Effects,
    /// Level.threadSafeRandom, which seeds the sounds cakes make.
    sound_seeds: std.Random.DefaultPrng,
    /// The uneaten cake, and the bites after it in order.
    uneaten: u16,
    /// Each colour's candle cake, lit then not, in the order of `Candles.colour_names`.
    candle_cakes: u16,
    /// The candle items by colour, which the minecraft:candles item tag holds.
    candle_items: [Candles.colours]u32,
    flint_and_steel: u32,
    fire_charge: u32,
    air: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Cake {
        const self = try allocator.create(Cake);
        const uneaten: u16 = @intCast(game_data.registry.blockStateId("minecraft:cake[bites=0]").?);
        for (0..max_bites + 1) |bites| {
            var name: [32]u8 = undefined;
            const state = game_data.registry.blockStateId(try std.fmt.bufPrint(&name, "minecraft:cake[bites={d}]", .{bites})).?;
            std.debug.assert(state == uneaten + bites);
        }
        self.* = .{
            .deps = deps,
            .effects = try .init(allocator, deps.players),
            .sound_seeds = .init(0x63616b65),
            .uneaten = uneaten,
            .candle_cakes = @intCast(game_data.registry.blockStateId("minecraft:candle_cake[lit=true]").?),
            .candle_items = undefined,
            .flint_and_steel = @intCast(game_data.registry.itemId("minecraft:flint_and_steel").?),
            .fire_charge = @intCast(game_data.registry.itemId("minecraft:fire_charge").?),
            .air = @intCast(game_data.registry.blockStateId("minecraft:air").?),
        };
        try deps.generators.keep(id ++ ".sound_seeds", .xoshiro(&self.sound_seeds));
        // The layout `candleCake` counts on, checked against every name.
        for (&self.candle_items, Candles.colour_names, 0..) |*item, colour, index| {
            var name: [64]u8 = undefined;
            item.* = @intCast(game_data.registry.itemId(try std.fmt.bufPrint(&name, "minecraft:{s}candle", .{colour})) orelse return error.UnexpectedCandleItems);
            for ([_]bool{ true, false }) |lit| {
                const state = self.candleCake(@intCast(index), lit);
                const expected = try std.fmt.bufPrint(&name, "minecraft:{s}candle_cake[lit={}]", .{ colour, lit });
                if (!std.mem.eql(u8, game_data.registry.blockStateName(state).?, expected)) return error.UnexpectedCandleCakeStates;
            }
        }
        try deps.actions.register(&.{"minecraft:cake"}, .init(self, use));
        try deps.actions.register(&Candles.cake_names, .init(self, useCandleCake));
        try deps.hits.registerProjectileHit(&Candles.cake_names, .{ .context = self, .run = projectileHit });
        for ([_][]const u8{"minecraft:cake"} ++ Candles.cake_names) |name| try deps.world_blocks.on(.shape, state_names.statesOf(name) orelse return error.UnknownBlock, .init(Cake, self, shape));
        return self;
    }

    /// AbstractCandleBlock.onProjectileHit for candle cakes: a burning projectile lights one that is
    /// out, with flags 11.
    fn projectileHit(context: *anyopaque, hit: hits.BlockHit) anyerror!void {
        const self: *Cake = @ptrCast(@alignCast(context));
        if (!hit.burning) return;
        const offset = hit.state - self.candle_cakes;
        if (offset % 2 == 0) return;
        try self.deps.world_blocks.set(hit.world, &.{.{ .position = hit.position, .state = self.candleCake(@intCast(offset / 2), true) }}, .{ .immediate = true });
    }

    fn candleCake(self: *const Cake, colour: u5, lit: bool) u16 {
        return self.candle_cakes + @as(u16, colour) * 2 + @intFromBool(!lit);
    }

    /// The colour of a held candle, null for anything else.
    fn candleColour(self: *Cake, held: ?inventories.Stack) !?u5 {
        const stack = held orelse return null;
        const kind = try self.deps.items.kind(stack);
        for (self.candle_items, 0..) |item, colour| if (item == kind) return @intCast(colour);
        return null;
    }

    /// CakeBlock.useItemOn: a candle on an uneaten cake, from either hand. Anything else gives way
    /// to the empty hand, which ServerPlayerGameMode tries only for the main hand: CakeBlock.eat.
    fn use(self: *Cake, request: BlockActions.Request) !BlockActions.Result {
        if (request.action != .use) return .pass;
        const hit = request.hit orelse return .pass;
        if (self.deps.player_states.of(request.player).gamemode == .spectator) return .pass;
        const bites = request.state - self.uneaten;
        if (bites == 0) if (try self.candleColour(request.held)) |colour| {
            try self.deps.held_items.consume(request.player, if (hit.hand == 0) .main else .off);
            self.effects.blockSound(request.player.world, request.position, "minecraft:block.cake.add_candle", .blocks, 1, 1, @bitCast(self.sound_seeds.next()), null);
            // Level.setBlockAndUpdate: flags 3.
            try self.deps.world_blocks.set(request.player.world, &.{.{ .position = request.position, .state = self.candleCake(colour, false) }}, .{});
            return .applied;
        };
        if (hit.hand != 0) return .pass;
        return self.eat(request.player, request.position, bites);
    }

    /// CakeBlock.eat: whether a bite was taken.
    fn eat(self: *Cake, player: *const Players.Player, position: chunks.Position, bites: u16) !BlockActions.Result {
        if (!self.deps.player_states.canEat(player, false)) return .pass;
        self.deps.player_states.of(player).food.eatModified(2, 0.1);
        // Level.setBlock with flags 3, or Level.removeBlock with them.
        const next = if (bites < max_bites) self.uneaten + bites + 1 else self.air;
        try self.deps.world_blocks.set(player.world, &.{.{ .position = position, .state = next }}, .{});
        return .applied;
    }

    /// CandleCakeBlock.useItemOn: fire starters light it in their own use. An empty hand on the
    /// candle, the top half of the block, puts it out, and anything else gives way to the empty
    /// hand, as on a cake: a bite of an uneaten cake, after which the candle drops.
    fn useCandleCake(self: *Cake, request: BlockActions.Request) !BlockActions.Result {
        if (request.action != .use) return .pass;
        const hit = request.hit orelse return .pass;
        if (self.deps.player_states.of(request.player).gamemode == .spectator) return .pass;
        const world = request.player.world;
        const offset = request.state - self.candle_cakes;
        if (request.held) |stack| {
            const kind = try self.deps.items.kind(stack);
            if (kind == self.flint_and_steel or kind == self.fire_charge) return .pass;
        } else if (hit.cursor[1] > 0.5 and offset % 2 == 0) {
            // AbstractCandleBlock.extinguish: unlit with flags 11, then the sound.
            try self.deps.world_blocks.set(world, &.{.{ .position = request.position, .state = request.state + 1 }}, .{ .immediate = true });
            self.effects.blockSound(world, request.position, "minecraft:block.candle.extinguish", .blocks, 1, 1, @bitCast(self.sound_seeds.next()), null);
            return .applied;
        }
        if (hit.hand != 0) return .pass;
        const eaten = try self.eat(request.player, request.position, 0);
        // Block.dropResources, with no entity and no tool.
        if (eaten == .applied) try self.deps.loot.dropResources(&.{.{ .world = world, .position = request.position, .state = request.state, .entity = false }});
        return eaten;
    }

    /// CakeBlock.updateShape and CandleCakeBlock.updateShape: off what is not solid, the cake is
    /// air, which Block.updateOrDestroy turns into Level.destroyBlock: the break effect, then what
    /// it drops, a cake nothing and a candle cake its candle.
    fn shape(self: *Cake, reaction: reactions.Reaction) !void {
        if (reaction.direction != .down) return;
        if (game_data.physics.mobState(reaction.other).solid) return;
        self.effects.worldEvent(reaction.world, reaction.position, 2001, reaction.state);
        if (!reaction.flags.suppress_drops) try self.deps.loot.dropResources(&.{.{ .world = reaction.world, .position = reaction.position, .state = reaction.state, .entity = false }});
        // Level.destroyBlock sets with flags 3, however deep the shape went.
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = self.air }}, .{}, reaction.limit);
    }
};
