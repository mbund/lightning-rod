const std = @import("std");
pub const schema = @import("schema");
pub const registry = @import("registry");
pub const encoding = @import("support");
pub const canonical_version = @import("canonical_version").value;
pub const canonical_identity: [32]u8 = @embedFile("canonical_identity")[0..32].*;

pub const entities: type = registry.entity_ids;
pub const items: type = registry.item_ids;
pub const registry_snapshot = @embedFile("registry_snapshot");
pub const snapshot = @import("snapshot.zig");
pub const vanilla_pack = @embedFile("vanilla_pack");

pub const lighting_data = @import("lighting.zig");
pub const lighting = lighting_data.Data(registry.block_state_names.len, @embedFile("lighting_snapshot"));
pub const physics_data = @import("physics.zig");
pub const physics = physics_data.Data(registry.block_state_names.len, registry.blocks.len, @embedFile("physics_snapshot"));
comptime {
    if (physics.item_count != registry.items.len) @compileError("the physics snapshot lists other items than the registry");
}

pub const fuel_data = @import("fuels.zig");
pub const fuels = fuel_data.Data(registry.items.len, @embedFile("fuel_snapshot"));

fn testState(name: []const u8) u16 {
    for (registry.block_state_names, 0..) |state, index| if (std.mem.eql(u8, state, name)) return @intCast(index);
    @panic("no such block state");
}

test "fire odds and lava ignition come from the game per state" {
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 5, .burn = 20 }, physics.flammability(testState("minecraft:oak_planks")));
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 15, .burn = 100 }, physics.flammability(testState("minecraft:tnt[unstable=false]")));
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 60, .burn = 20 }, physics.flammability(testState("minecraft:hay_block[axis=y]")));
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 5, .burn = 20 }, physics.flammability(testState("minecraft:oak_stairs[facing=north,half=bottom,shape=straight,waterlogged=false]")));
    // Fire reads a waterlogged state as not burning at all.
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 0, .burn = 0 }, physics.flammability(testState("minecraft:oak_stairs[facing=north,half=bottom,shape=straight,waterlogged=true]")));
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 0, .burn = 0 }, physics.flammability(testState("minecraft:stone")));
    try std.testing.expect(physics.get(testState("minecraft:oak_planks")).ignited_by_lava);
    try std.testing.expect(!physics.get(testState("minecraft:stone")).ignited_by_lava);
    // Lava ignition is a block property apart from the odds: coal blocks burn and lava never lights
    // them, while lava lights doors that fire does not spread to.
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 5, .burn = 5 }, physics.flammability(testState("minecraft:coal_block")));
    try std.testing.expect(!physics.get(testState("minecraft:coal_block")).ignited_by_lava);
    const door = testState("minecraft:acacia_door[facing=north,half=lower,hinge=left,open=false,powered=false]");
    try std.testing.expectEqual(physics_data.Flammability{ .ignite = 0, .burn = 0 }, physics.flammability(door));
    try std.testing.expect(physics.get(door).ignited_by_lava);
}

test "a top holds what stands on its center where vanilla's center support says so" {
    try std.testing.expect(physics.get(testState("minecraft:stone")).center_support);
    // A fence post is thin but holds the center, a top slab does, and a bottom slab's top is too low.
    try std.testing.expect(physics.get(testState("minecraft:oak_fence[east=false,north=false,south=false,waterlogged=false,west=false]")).center_support);
    try std.testing.expect(physics.get(testState("minecraft:oak_slab[type=top,waterlogged=false]")).center_support);
    try std.testing.expect(!physics.get(testState("minecraft:oak_slab[type=bottom,waterlogged=false]")).center_support);
    try std.testing.expect(!physics.get(testState("minecraft:air")).center_support);
    try std.testing.expect(!physics.get(testState("minecraft:oak_sapling[stage=0]")).center_support);
    // From below: a top slab's bottom is too high, a bottom slab's holds, and so does a fence post.
    try std.testing.expect(physics.get(testState("minecraft:stone")).center_support_below);
    try std.testing.expect(physics.get(testState("minecraft:oak_slab[type=bottom,waterlogged=false]")).center_support_below);
    try std.testing.expect(!physics.get(testState("minecraft:oak_slab[type=top,waterlogged=false]")).center_support_below);
    try std.testing.expect(physics.get(testState("minecraft:oak_fence[east=false,north=false,south=false,waterlogged=false,west=false]")).center_support_below);
    try std.testing.expect(!physics.get(testState("minecraft:air")).center_support_below);
    try std.testing.expectEqual(@as(u8, 0), physics.get(testState("minecraft:stone")).sturdy & 0xc0);
}

test "block entity types and the states that carry them come from the game" {
    const named = struct {
        fn of(state: u16) ?[]const u8 {
            return physics.block_entity_types[physics.blockEntityType(state) orelse return null];
        }
    }.of;
    try std.testing.expectEqualStrings("minecraft:chest", named(testState("minecraft:chest[facing=north,type=single,waterlogged=false]")).?);
    try std.testing.expectEqualStrings("minecraft:furnace", named(testState("minecraft:furnace[facing=east,lit=true]")).?);
    try std.testing.expectEqualStrings("minecraft:campfire", named(testState("minecraft:soul_campfire[facing=north,lit=true,signal_fire=false,waterlogged=false]")).?);
    try std.testing.expectEqualStrings("minecraft:hanging_sign", named(testState("minecraft:oak_wall_hanging_sign[facing=north,waterlogged=false]")).?);
    try std.testing.expectEqualStrings("minecraft:bed", named(testState("minecraft:red_bed[facing=north,occupied=false,part=head]")).?);
    try std.testing.expect(named(testState("minecraft:stone")) == null);
    try std.testing.expect(named(testState("minecraft:crafting_table")) == null);
    // Exactly the states that have a block entity carry a type.
    for (0..registry.block_state_names.len) |state| try std.testing.expectEqual(physics.rendering(@intCast(state)).block_entity, physics.blockEntityType(@intCast(state)) != null);
}

test "the meetings with entities each block handles come from its class" {
    const of = struct {
        fn meetings(name: []const u8) physics_data.Meetings {
            return physics.meetings(@intCast(registry.block_state_to_block[testState(name)]));
        }
    }.meetings;
    try std.testing.expectEqual(physics_data.Meetings{ .inside = false, .step = false, .fall = false }, of("minecraft:stone"));
    try std.testing.expectEqual(physics_data.Meetings{ .inside = true, .step = false, .fall = false }, of("minecraft:cactus[age=0]"));
    try std.testing.expectEqual(physics_data.Meetings{ .inside = false, .step = true, .fall = true }, of("minecraft:slime_block"));
    try std.testing.expectEqual(physics_data.Meetings{ .inside = false, .step = true, .fall = false }, of("minecraft:magma_block"));
    try std.testing.expect(of("minecraft:campfire[facing=north,lit=true,signal_fire=false,waterlogged=false]").inside);
    try std.testing.expect(of("minecraft:red_bed[facing=north,occupied=false,part=head]").fall);
}

test "which blocks fall, and how long after a change they look, come from their class" {
    const of = struct {
        fn delay(name: []const u8) ?u8 {
            return physics.fallDelay(@intCast(registry.block_state_to_block[testState(name)]));
        }
    }.delay;
    try std.testing.expectEqual(@as(?u8, null), of("minecraft:stone"));
    try std.testing.expectEqual(@as(?u8, 2), of("minecraft:sand"));
    try std.testing.expectEqual(@as(?u8, 2), of("minecraft:gravel"));
    try std.testing.expectEqual(@as(?u8, 2), of("minecraft:white_concrete_powder"));
    try std.testing.expectEqual(@as(?u8, 2), of("minecraft:anvil[facing=north]"));
    try std.testing.expectEqual(@as(?u8, 5), of("minecraft:dragon_egg"));
    // Fallable, but no FallingBlock: these fall by their own rules.
    try std.testing.expectEqual(@as(?u8, null), of("minecraft:suspicious_sand[dusted=0]"));
}
