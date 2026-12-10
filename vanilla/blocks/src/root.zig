//! Interacting with blocks: placement, mining, doors, block actions and block loot.
const std = @import("std");

pub const block_actions = @import("block_actions.zig");
pub const block_events = @import("block_events.zig");
pub const block_loot = @import("block_loot.zig");
pub const buckets = @import("buckets.zig");
pub const tool_actions = @import("tool_actions.zig");
pub const cake = @import("cake.zig");
pub const candles = @import("candles.zig");
pub const block_behaviours = @import("block_behaviours.zig");
pub const signs = @import("signs.zig");
pub const sign_text = @import("sign_text.zig");
pub const direction = @import("direction.zig");
pub const doors = @import("doors.zig");
pub const explosions = @import("explosions.zig");
pub const fire = @import("fire.zig");
pub const fire_starters = @import("fire_starters.zig");
pub const fluids = @import("fluids.zig");
pub const growth = @import("growth.zig");
pub const item_use = @import("item_use.zig");
pub const mining = @import("mining.zig");
pub const mining_behavior = @import("mining_behavior.zig");
pub const mining_registry = @import("mining_registry.zig");
pub const placement = @import("placement.zig");
pub const placement_behavior = @import("placement_behavior.zig");
pub const placement_registry = @import("placement_registry.zig");
pub const replaceable = @import("replaceable.zig");
pub const state_names = @import("vanilla_content").state_names;
pub const world_effects = @import("vanilla_world").world_effects;

test {
    std.testing.refAllDecls(@This());
}
