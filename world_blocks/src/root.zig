pub const world_blocks = @import("world_blocks.zig");
pub const WorldBlocks = world_blocks.WorldBlocks;
pub const Change = world_blocks.Change;

test {
    _ = @import("world_blocks_test.zig");
}
