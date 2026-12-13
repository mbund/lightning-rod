//! Bodies: what any entity's body meets in the world, as vanilla's Entity has it: boxes and
//! collision, the block classes bodies read, vanilla's math and random, and the effects blocks
//! and fluids have on what is inside them.
const std = @import("std");

pub const mth = @import("mth.zig");
pub const lanes = @import("lanes.zig");
pub const java_random = @import("vanilla_content").java_random;
pub const mob_blocks = @import("mob_blocks.zig");
pub const shape_classes = @import("shape_classes.zig");
pub const body = @import("body.zig");
pub const damage_types = @import("damage_types.zig");
pub const hits = @import("hits.zig");
pub const block_effects = @import("block_effects.zig");
pub const fluids = @import("fluids.zig");
pub const clip = @import("clip.zig");
pub const Entity = @import("entity.zig").Entity;
pub const entity_move = @import("entity_move.zig");
pub const entity_collisions = @import("entity_collisions.zig");
pub const levels = @import("levels.zig");
pub const block_edits = @import("block_edits.zig");
pub const climate = @import("climate.zig");
pub const rain = @import("rain.zig");

test {
    std.testing.refAllDecls(@This());
}
