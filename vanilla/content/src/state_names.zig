//! Block states and blocks by name, for tables that find one state from another's name. The
//! registry's own lookup reads every name in turn, which a lookup per state makes quadratic in the
//! states.

const std = @import("std");
const game_data = @import("game_data");
const Names = @import("content_ids.zig").Names;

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

/// A block's states, by its name: a slice of one table of every state, so nothing is allocated.
pub fn statesOf(name: []const u8) ?[]const u16 {
    return statesOfBlock(block(name) orelse return null);
}

/// A block's states, by its index.
pub fn statesOfBlock(index: u16) []const u16 {
    const info = game_data.registry.blocks[index];
    return every_state[@intCast(info.min_state) .. @as(usize, @intCast(info.max_state)) + 1];
}

/// A block's name, without properties: what registrations take, for a block found by its index.
pub fn nameOf(index: u16) []const u8 {
    const name = game_data.registry.block_state_names[@intCast(game_data.registry.blocks[index].default_state)];
    return name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len];
}

const every_state: [game_data.registry.block_state_names.len]u16 = every: {
    @setEvalBranchQuota(4 * game_data.registry.block_state_names.len);
    var all: [game_data.registry.block_state_names.len]u16 = undefined;
    for (&all, 0..) |*state, index| state.* = index;
    break :every all;
};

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
    const chest = block("minecraft:chest").?;
    try std.testing.expectEqualStrings("minecraft:chest", nameOf(chest));
    const chest_states = statesOf("minecraft:chest").?;
    try std.testing.expectEqual(@as(usize, @intCast(game_data.registry.blocks[chest].max_state - game_data.registry.blocks[chest].min_state + 1)), chest_states.len);
    for (chest_states) |state| try std.testing.expectEqual(chest, game_data.registry.block_state_to_block[state]);
}
