//! Terrain for players: lighting, chunk encoding and delivery, streaming, block synchronization and generation.
const std = @import("std");

pub const block_changes = @import("block_changes.zig");
pub const block_entity_data = @import("block_entity_data.zig");
pub const block_sync = @import("block_sync.zig");
pub const chunk_encoding = @import("chunk_encoding.zig");
pub const delivery_cache = @import("delivery_cache.zig");
pub const generation = @import("generation.zig");
pub const lighting = @import("lighting.zig");
pub const memory_light = @import("memory_light.zig");
pub const streaming = @import("streaming.zig");
pub const streaming_debug = @import("streaming_debug.zig");
pub const terrain = @import("terrain.zig");
pub const test_blocks = @import("test_blocks.zig");

test {
    _ = @import("memory_light.zig");
    _ = @import("memory_light_test.zig");
    std.testing.refAllDecls(@This());
}
