//! Falling blocks: the blocks whose class falls, the falling block entity, and how it is sent.
const std = @import("std");

pub const falling_blocks = @import("falling_blocks.zig");
pub const falling_block_replication = @import("falling_block_replication.zig");
pub const concrete_powder = @import("concrete_powder.zig");
pub const anvils = @import("anvils.zig");

test {
    std.testing.refAllDecls(@This());
}
