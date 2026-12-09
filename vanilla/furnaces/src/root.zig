//! Furnaces: the smelting recipe type and its fuels, and the furnace block that cooks by them.
const std = @import("std");

pub const furnace_blocks = @import("furnace_blocks.zig");
pub const furnace_states = @import("furnace_states.zig");
pub const furnaces = @import("furnaces.zig");

test {
    std.testing.refAllDecls(@This());
}
