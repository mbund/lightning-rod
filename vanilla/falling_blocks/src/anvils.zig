//! Anvils as they fall, as vanilla 1.21.8's AnvilBlock: they hurt the living they land on, chip
//! as they do, and sound as they land or break.

const std = @import("std");
const chunks = @import("chunks");
const Players = @import("players").players.Players;
const Effects = @import("vanilla_world").world_effects.Effects;
const state_names = @import("vanilla_content").state_names;
const DamageTypes = @import("vanilla_bodies").damage_types.DamageTypes;
const falling_blocks = @import("falling_blocks.zig");
const game_data = @import("game_data");

const FallingBlocks = falling_blocks.FallingBlocks;
const registry = game_data.registry;
const assert = std.debug.assert;

/// The anvil tag, each chipping to the next.
const names = [_][]const u8{ "minecraft:anvil", "minecraft:chipped_anvil", "minecraft:damaged_anvil" };

pub const Anvils = struct {
    pub const id = "minecraft:anvils";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        falling_blocks: *FallingBlocks,
        damage_types: *DamageTypes,
        players: *Players,
    };

    deps: Dependencies,
    effects: Effects,
    /// By anvil, in the tag's order: its block.
    blocks: [names.len]u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Anvils {
        const self = try allocator.create(Anvils);
        self.* = .{ .deps = deps, .effects = try .init(allocator, deps.players), .blocks = undefined };
        for (names, &self.blocks) |name, *block| {
            block.* = state_names.block(name) orelse return error.UnknownBlock;
            // Each faces the same four ways, so a state chips to the one at its place in the next.
            assert(state_names.statesOfBlock(block.*).len == state_names.statesOfBlock(self.blocks[0]).len);
        }
        try deps.falling_blocks.registerFallable(&names, .{
            .context = self,
            .falling = falling,
            .on_land = land,
            .on_broken = broken,
            .damage = try deps.damage_types.register("minecraft:falling_anvil"),
            .chip = chip,
        });
        return self;
    }

    /// AnvilBlock.falling: it hurts what it lands on, two for each block it fell past the first,
    /// at most forty.
    fn falling(_: *anyopaque, block: *falling_blocks.Falling) void {
        block.hurt_entities = true;
        block.fall_damage_per_distance = 2.0;
        block.fall_damage_max = 40;
    }

    /// AnvilBlock.onLand: the sound of an anvil landing, for a falling block never silent.
    fn land(raw: *anyopaque, landing: falling_blocks.Landing) anyerror!void {
        const self: *Anvils = @ptrCast(@alignCast(raw));
        self.effects.worldEvent(landing.world, landing.position, 1031, 0);
    }

    /// AnvilBlock.onBrokenAfterFall: the sound of an anvil breaking.
    fn broken(raw: *anyopaque, world: u32, position: chunks.Position, _: u16, _: u32) anyerror!void {
        const self: *Anvils = @ptrCast(@alignCast(raw));
        self.effects.worldEvent(world, position, 1029, 0);
    }

    /// AnvilBlock.damage: anvil to chipped, chipped to damaged, facing kept, and a damaged anvil
    /// breaks.
    fn chip(raw: *anyopaque, state: u16) ?u16 {
        const self: *Anvils = @ptrCast(@alignCast(raw));
        const block = registry.block_state_to_block[state];
        const at = std.mem.indexOfScalar(u16, &self.blocks, block).?;
        if (at + 1 == names.len) return null;
        const index = std.mem.indexOfScalar(u16, state_names.statesOfBlock(block), state).?;
        return state_names.statesOfBlock(self.blocks[at + 1])[index];
    }
};

test "an anvil chips facing the same way, and a damaged one breaks" {
    var anvils: Anvils = undefined;
    for (names, &anvils.blocks) |name, *block| block.* = state_names.block(name).?;
    const anvil: u16 = @intCast(registry.blockStateId("minecraft:anvil[facing=east]").?);
    const chipped: u16 = @intCast(registry.blockStateId("minecraft:chipped_anvil[facing=east]").?);
    const damaged: u16 = @intCast(registry.blockStateId("minecraft:damaged_anvil[facing=east]").?);
    try std.testing.expectEqual(@as(?u16, chipped), Anvils.chip(&anvils, anvil));
    try std.testing.expectEqual(@as(?u16, damaged), Anvils.chip(&anvils, chipped));
    try std.testing.expectEqual(@as(?u16, null), Anvils.chip(&anvils, damaged));
}
