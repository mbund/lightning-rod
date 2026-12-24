//! Terrain for players: lighting, chunk encoding and delivery, streaming, block changes and generation.
const std = @import("std");

pub const block_changes = @import("block_changes.zig");
pub const block_entity_data = @import("block_entity_data.zig");
pub const choosing = @import("choosing.zig");
pub const chunk_encoding = @import("chunk_encoding.zig");
pub const delivery_cache = @import("delivery_cache.zig");
pub const drift = @import("drift.zig");
pub const frame_check = @import("frame_check.zig");
pub const lighting = @import("lighting.zig");
pub const memory_light = @import("memory_light.zig");
pub const preparing = @import("preparing.zig");
pub const repair = @import("repair.zig");
pub const stitching = @import("stitching.zig");
pub const streaming = @import("streaming.zig");
pub const streaming_debug = @import("streaming_debug.zig");
pub const terrain = @import("terrain.zig");
pub const test_blocks = @import("test_blocks.zig");

test {
    _ = @import("memory_light.zig");
    _ = @import("memory_light_test.zig");
    std.testing.refAllDecls(@This());
}
