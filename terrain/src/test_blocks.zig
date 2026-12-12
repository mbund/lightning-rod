//! Block properties for engine tests and benchmarks, built from the game data snapshot
//! instead of vanilla content: vanilla light, and the game's block entity of each state, as
//! vanilla's `Blocks` publishes them. A benchmark reading an imported world then holds the
//! server's light rules, so frames it bakes there are the server's own.
const std = @import("std");
const game_data = @import("game_data");
const BlockProperties = @import("block_properties").BlockProperties;

pub fn vanilla(allocator: std.mem.Allocator) !*BlockProperties {
    const light = try game_data.lighting.init(allocator);
    const entities = try allocator.alloc(?u8, light.states.len);
    for (entities, 0..) |*entity, state| entity.* = game_data.physics.blockEntityType(@intCast(state));
    const types = try allocator.alloc(BlockProperties.EntityType, game_data.physics.block_entity_types.len);
    for (types, game_data.physics.block_entity_types) |*entity_type, name| entity_type.* = .{ .name = name };
    const blocks = try allocator.create(BlockProperties);
    blocks.* = .init(light, entities, types);
    return blocks;
}
