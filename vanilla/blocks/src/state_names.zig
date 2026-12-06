//! Block states and blocks by name, for tables that find one state from another's name. The
//! registry's own lookup reads every name in turn, which a lookup per state makes quadratic in the
//! states.

const std = @import("std");
const game_data = @import("game_data");
const Names = @import("vanilla_content").content_ids.Names;

var states: Names = .empty;
var blocks: Names = .empty;
var ready = std.atomic.Value(bool).init(false);

/// The lookups are game data, like the registry they come from, so they live for the process. They
/// are first built while the server starts, before any thread but the main one runs.
pub fn id(name: []const u8) ?u16 {
    build();
    return if (states.get(name)) |state| @intCast(state) else null;
}

/// A block by its name, without properties.
pub fn block(name: []const u8) ?u16 {
    build();
    return if (blocks.get(name)) |index| @intCast(index) else null;
}

fn build() void {
    if (ready.load(.acquire)) return;
    fill() catch |err| std.debug.panic("state names: {t}", .{err});
    ready.store(true, .release);
}

fn fill() !void {
    const registry = game_data.registry;
    const allocator = std.heap.page_allocator;
    states = try .init(allocator, registry.block_state_names.len);
    for (registry.block_state_names, 0..) |name, state| states.put(name, @intCast(state));
    try states.seal();
    blocks = try .init(allocator, registry.blocks.len);
    for (registry.blocks, 0..) |info, index| {
        const name = registry.block_state_names[@intCast(info.default_state)];
        blocks.put(name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len], @intCast(index));
    }
    try blocks.seal();
}

test "every state and block is found by its name" {
    for (game_data.registry.block_state_names, 0..) |name, state| try std.testing.expectEqual(@as(?u16, @intCast(state)), id(name));
    try std.testing.expectEqual(@as(?u16, null), id("minecraft:not_a_block"));
    try std.testing.expectEqual(@as(?u16, @intCast(game_data.registry.block_state_to_block[game_data.registry.block_stone_default_state])), block("minecraft:stone"));
    try std.testing.expectEqual(@as(?u16, null), block("minecraft:stone[]"));
}
