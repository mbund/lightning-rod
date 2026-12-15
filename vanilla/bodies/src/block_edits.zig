//! What bodies do to the blocks they meet, as every kind of body does it: a block destroyed
//! without drops, and a cauldron lowered under something burning. The shared block effects ask
//! these of every kind's host.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const game_data = @import("game_data");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Players = @import("players").players.Players;
const world_effects = @import("vanilla_world").world_effects;
const Levels = @import("levels.zig").Levels;
const chunks = @import("chunks");

pub const BlockEdits = struct {
    pub const id = "minecraft:body_block_edits";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        world_blocks: *WorldBlocks,
        players: *Players,
        levels: *Levels,
        generators: *lightning_rod.Generators,
    };

    deps: Dependencies,
    effects: world_effects.Effects,
    cauldron: u16,
    water_cauldron: [2]u16,
    water: u16,
    /// By egg count from two and hatch stage: turtle eggs, one fewer of which a crack leaves.
    turtle_eggs: [3][3]u16,
    sound_seeds: std.Random.DefaultPrng,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*BlockEdits {
        const self = try allocator.create(BlockEdits);
        self.* = .{
            .deps = deps,
            .effects = try .init(allocator, deps.players),
            .cauldron = @intCast(game_data.registry.blockStateId("minecraft:cauldron").?),
            .water_cauldron = .{
                @intCast(game_data.registry.blockStateId("minecraft:water_cauldron[level=1]").?),
                @intCast(game_data.registry.blockStateId("minecraft:water_cauldron[level=2]").?),
            },
            .water = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?),
            .turtle_eggs = undefined,
            .sound_seeds = .init(0x65676773),
        };
        try deps.generators.keep(id ++ ".sound_seeds", .xoshiro(&self.sound_seeds));
        for (&self.turtle_eggs, 2..) |*by_hatch, eggs| for (by_hatch, 0..) |*state, hatch| {
            var name: [64]u8 = undefined;
            const found = try std.fmt.bufPrint(&name, "minecraft:turtle_egg[eggs={d},hatch={d}]", .{ eggs, hatch });
            state.* = @intCast(game_data.registry.blockStateId(found) orelse return error.UnknownBlockState);
        };
        return self;
    }

    /// Level.destroyBlock without drops: the block's break effect, then what its fluid leaves,
    /// FluidState.createLegacyBlock: water where it was waterlogged, else air.
    pub fn destroyBlock(self: *BlockEdits, world: u32, position: [3]i32) !void {
        const level = self.deps.levels.level(world);
        const state = try level.state(position[0], position[1], position[2]);
        const physics = game_data.physics.get(state);
        if (physics.air) return;
        self.effects.worldEvent(world, .{ .x = position[0], .y = position[1], .z = position[2] }, 2001, state);
        const left = if (physics.fluid == .water and physics.amount == 8 and !physics.falling) self.water else level.air;
        try self.deps.world_blocks.set(world, &.{.{ .position = .{ .x = position[0], .y = position[1], .z = position[2] }, .state = left }}, .{});
    }

    /// TurtleEggBlock.decreaseEggs: the crack sound, then one egg fewer, or none left.
    pub fn crackTurtleEgg(self: *BlockEdits, world: u32, position: [3]i32, state: u16) !void {
        const at: chunks.Position = .{ .x = position[0], .y = position[1], .z = position[2] };
        const pitch = 0.9 + self.deps.levels.random.nextFloat() * 0.2;
        self.effects.sound(world, .{ .x = @as(f64, @floatFromInt(at.x)) + 0.5, .y = @as(f64, @floatFromInt(at.y)) + 0.5, .z = @as(f64, @floatFromInt(at.z)) + 0.5 }, "minecraft:entity.turtle.egg_break", .blocks, 0.7, pitch, @bitCast(self.sound_seeds.next()), null);
        const eggs = eggsOf(state) orelse return;
        if (eggs <= 1) return self.destroyBlock(world, position);
        try self.deps.world_blocks.set(world, &.{.{ .position = at, .state = self.turtle_eggs[eggs - 2][hatchOf(state)] }}, .{ .neighbours = false });
        self.effects.worldEvent(world, at, 2001, state);
    }

    /// A turtle egg state's egg count, or null for any other block.
    fn eggsOf(state: u16) ?u8 {
        const name = game_data.registry.blockStateName(state).?;
        const prefix = "minecraft:turtle_egg[eggs=";
        if (!std.mem.startsWith(u8, name, prefix)) return null;
        return name[prefix.len] - '0';
    }

    fn hatchOf(state: u16) usize {
        const name = game_data.registry.blockStateName(state).?;
        const at = std.mem.indexOf(u8, name, "hatch=").?;
        return name[at + "hatch=".len] - '0';
    }

    /// LayeredCauldronBlock.handleEntityOnFireInside: something burning takes a level of water,
    /// and powder snow turns to water a level lower.
    pub fn lowerCauldron(self: *BlockEdits, world: u32, position: [3]i32) !void {
        const level = self.deps.levels.level(world);
        const entry = level.blocks.get(try level.state(position[0], position[1], position[2]));
        if (entry.flags.level == 0) return;
        const remaining = entry.flags.level - 1;
        const lowered = if (remaining == 0) self.cauldron else self.water_cauldron[remaining - 1];
        try self.deps.world_blocks.set(world, &.{.{ .position = .{ .x = position[0], .y = position[1], .z = position[2] }, .state = lowered }}, .{});
    }
};
