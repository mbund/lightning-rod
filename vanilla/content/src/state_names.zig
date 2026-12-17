//! Block states and blocks by name, for tables that find one state from another's name. States are
//! found by halving the order of their names the registry was built with, blocks in one sorted here.

const std = @import("std");
const game_data = @import("game_data");
const Names = @import("content_ids.zig").Names;

var blocks: Names = .empty;
var ready = std.atomic.Value(bool).init(false);

/// A state by its name.
pub fn id(name: []const u8) ?u16 {
    return if (game_data.registry.blockStateId(name)) |state| @intCast(state) else null;
}

/// A block by its name, without properties. The lookup is game data, like the registry it comes
/// from, so it lives for the process. It is first built while the server starts, before any thread
/// but the main one runs.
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
    blocks = try .init(std.heap.page_allocator, registry.blocks.len);
    for (registry.blocks, 0..) |info, index| {
        const name = registry.block_state_names[@intCast(info.default_state)];
        blocks.put(name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len], @intCast(index));
    }
    try blocks.seal();
}
