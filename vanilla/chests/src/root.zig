//! Chests: single and double, their lids, and what they hold.
const std = @import("std");

pub const chests = @import("chests.zig");

test {
    std.testing.refAllDecls(@This());
}
