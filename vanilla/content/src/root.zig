//! Vanilla content every other vanilla package builds on: identifiers, tags, registries, blocks, dimensions and the world border's shape.
const std = @import("std");

pub const behavior = @import("behavior.zig");
pub const blocks = @import("blocks.zig");
pub const border = @import("border.zig");
pub const client_registries = @import("client_registries.zig");
pub const container_blocks = @import("container_blocks.zig");
pub const content_definitions = @import("content_definitions.zig");
pub const content_ids = @import("content_ids.zig");
pub const state_names = @import("state_names.zig");
pub const content_registries = @import("content_registries.zig");
pub const content_tags = @import("content_tags.zig");
pub const content_values = @import("content_values.zig");
pub const custom_data = @import("custom_data.zig");
pub const dimensions = @import("dimensions.zig");
pub const native_nbt = @import("native_nbt.zig");
pub const random = @import("random.zig");
pub const java_random = @import("java_random.zig");
pub const java_hash_set = @import("java_hash_set.zig");
pub const registry = @import("registry.zig");
pub const registry_identity = @import("registry_identity.zig");

test {
    std.testing.refAllDecls(@This());
}
