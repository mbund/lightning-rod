//! Campfires: placed, lit and put out, and the food they cook by their own recipe type.
const std = @import("std");

pub const campfire_recipes = @import("campfire_recipes.zig");
pub const campfires = @import("campfires.zig");

test {
    std.testing.refAllDecls(@This());
}
