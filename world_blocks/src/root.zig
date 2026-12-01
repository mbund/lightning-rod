pub const world_blocks = @import("world_blocks.zig");
pub const WorldBlocks = world_blocks.WorldBlocks;
pub const Change = world_blocks.Change;
pub const Changes = world_blocks.Changes;
pub const Cursor = world_blocks.Cursor;

test {
    _ = @import("world_blocks_test.zig");
}
