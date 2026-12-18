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
const LightingSnapshot = struct {
    pub const bytes = @embedFile("lighting_snapshot");
};
pub const lighting = lighting_data.Data(registry.block_state_names.len, LightingSnapshot);
pub const physics_data = @import("physics.zig");
const PhysicsSnapshot = struct {
    pub const bytes = @embedFile("physics_snapshot");
};
pub const physics = physics_data.Data(registry.block_state_names.len, registry.blocks.len, PhysicsSnapshot);
comptime {
    if (physics.item_count != registry.items.len) @compileError("the physics snapshot lists other items than the registry");
}

pub const fuel_data = @import("fuels.zig");
const FuelSnapshot = struct {
    pub const bytes = @embedFile("fuel_snapshot");
};
pub const fuels = fuel_data.Data(registry.items.len, FuelSnapshot);

/// Every entry of a registry is found by its name, a name of none is not, and the order halved is
/// the byte order of the names.
fn expectLookup(comptime Result: type, names: []const []const u8, order: []const u16, lookup: *const fn ([]const u8) ?Result) !void {
    for (names, 0..) |name, id| try std.testing.expectEqual(@as(?Result, @intCast(id)), lookup(name));
    try std.testing.expectEqual(@as(?Result, null), lookup(""));
    try std.testing.expectEqual(@as(?Result, null), lookup("minecraft:zzz"));
    try std.testing.expectEqual(@as(?Result, null), lookup("minecraft:"));
    try std.testing.expectEqual(names.len, order.len);
    for (order[1..], order[0 .. order.len - 1]) |id, previous| {
        try std.testing.expectEqual(std.math.Order.lt, std.mem.order(u8, names[previous], names[id]));
    }
}

test "every registry entry is found by its name, and a name of none is not" {
    try expectLookup(i32, registry.item_names, &registry.item_order, registry.itemId);
    try expectLookup(i32, registry.enchantment_names, &registry.enchantment_order, registry.enchantmentId);
    try expectLookup(i32, registry.data_component_names, &registry.data_component_order, registry.dataComponentId);
    try expectLookup(i32, registry.particle_names, &registry.particle_order, registry.particleId);
    try expectLookup(i32, registry.entity_names, &registry.entity_order, registry.entityId);
    try expectLookup(u8, registry.biome_names, &registry.biome_order, registry.biomeId);
}

fn testState(name: []const u8) u16 {
    return @intCast(registry.blockStateId(name) orelse @panic("no such block state"));
}

test "every state is found by its name, and a name of none is not" {
    for (registry.block_state_names, 0..) |name, state| try std.testing.expectEqual(@as(?i32, @intCast(state)), registry.blockStateId(name));
    try std.testing.expectEqual(@as(?i32, null), registry.blockStateId("minecraft:stone[lit=true]"));
    try std.testing.expectEqual(@as(?i32, null), registry.blockStateId(""));
    try std.testing.expectEqual(@as(?i32, null), registry.blockStateId("minecraft:zzz"));
    try std.testing.expectEqual(registry.block_state_names.len, registry.block_state_order.len);
    for (registry.block_state_order[1..], registry.block_state_order[0 .. registry.block_state_order.len - 1]) |state, previous| {
        try std.testing.expectEqual(std.math.Order.lt, std.mem.order(u8, registry.block_state_names[previous], registry.block_state_names[state]));
    }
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
