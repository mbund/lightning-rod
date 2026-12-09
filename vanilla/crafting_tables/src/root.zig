//! Crafting tables: a 3 by 3 grid of the player's own.
const std = @import("std");

pub const crafting_tables = @import("crafting_tables.zig");

test {
    std.testing.refAllDecls(@This());
}
