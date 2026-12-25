//! What is prepared for players, held to the blocks as they are once nothing is on its way to
//! anyone: the shapes floods go by, the views they gave and the answers the tick chooses by, and
//! each stored frame against one made again from the blocks and light in memory.

const std = @import("std");
const chunks = @import("chunks");
const sessions = @import("sessions");
const WorldBlocks = @import("vanilla").WorldBlocks;
const terrain = @import("terrain");
const Streaming = terrain.streaming.Streaming;
const Drift = terrain.drift.Drift;
const Light = chunks.Light;

/// Whether all of it holds. What does not is said.
pub fn holds(gpa: std.mem.Allocator, streaming: *Streaming, blocks: *const WorldBlocks, handles: []const sessions.Handle, seed: u64, writer: *std.Io.Writer) !bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    return try shapesHold(allocator, streaming, blocks, handles, seed, writer) and try framesHold(allocator, streaming, blocks, seed, writer);
}

fn shapesHold(allocator: std.mem.Allocator, streaming: *Streaming, blocks: *const WorldBlocks, handles: []const sessions.Handle, seed: u64, writer: *std.Io.Writer) !bool {
    const preparing = &streaming.preparing;
    if (!preparing.config.occlusion) return true;
    const geometry = &preparing.floods.geometry;
    var drift: Drift = try .init(allocator, geometry);
    // Nothing is being read, so the floods' own reader is free.
    const now: terrain.drift.Blocks = .{ .memory = blocks, .store = preparing.floods.deps.client };
    if (try drift.check(geometry, now, .of(preparing))) |wrong| {
        try writer.print("fuzz seed={d} what floods go by is not the blocks: {any}\n", .{ seed, wrong });
        return false;
    }
    const views = drift.flooded;
    for (handles) |handle| {
        // Who is not placed yet, or is shown everything, is sent nothing by an answer: what lies in
        // the slot is of whoever was placed there last, or of before.
        const place = streaming.choosing.places[handle.index] orelse continue;
        if (!place.hides) continue;
        const dimension = streaming.deps.worlds.get(place.world).?.dimension;
        if (try drift.answer(&streaming.choosing.answers[handle.index], dimension.minimumSection(), dimension.sectionCount(), now)) |wrong| {
            try writer.print("fuzz seed={d} what player {d} is taken to see is not what the blocks show: {any}\n", .{ seed, handle.index, wrong });
            return false;
        }
    }
    try writer.print("fuzz seed={d} shapes hold: {d} sections compared, {d} not generated, {d} marks loose, {d} views and {d} players' answers flooded again\n", .{ seed, drift.compared, drift.unread, drift.loose, views, drift.flooded - views });
    return true;
}

fn framesHold(allocator: std.mem.Allocator, streaming: *Streaming, blocks: *const WorldBlocks, seed: u64, writer: *std.Io.Writer) !bool {
    const lighting = streaming.deps.lighting;
    var repair: terrain.repair.Repair = try .init(allocator, lighting.sectionBaking());
    defer repair.deinit();
    const readers = try allocator.create([2]Light.Workspace);
    readers.* = .{ try .init(allocator), try .init(allocator) };
    var compared: usize = 0;
    var rows = blocks.deps.domains.simulation.iterator(.readable);
    while (rows.next()) |change| {
        const column = change.column;
        const dimension = streaming.deps.worlds.get(column.world).?.dimension;
        const count = dimension.sectionCount();
        var held: terrain.repair.Blocks = .{};
        if (!cellsOf(blocks, column.world, column.x, column.z, dimension.minimumSection(), count, &held)) continue;
        var light: terrain.memory_light.Sections = undefined;
        if (!lighting.storedLight(column.world, column.x, column.z, &light)) continue;
        try lighting.readFrames(&.{.{ .world = column.world, .x = column.x, .z = column.z, .dimension = dimension }});
        const view = switch (lighting.frameRead(0)) {
            .ready => |view| view,
            else => continue,
        };
        // Its light is of blocks since changed, which memory's is not.
        if (view.header.trailing) continue;
        const changed: terrain.repair.Changed = .{
            .blocks = @truncate((@as(u64, 1) << @intCast(count)) - 1),
            .light = @splat(@truncate((@as(u64, 1) << @intCast(count + 2)) - 1)),
        };
        const made = try repair.make(view.bytes, changed, &held, &light);
        if (try terrain.frame_check.difference(made, view.bytes, readers)) |part| {
            try writer.print("fuzz seed={d} the frame of column {d},{d} of world {d} made again from memory is not the one stored: {any}\n", .{ seed, column.x, column.z, column.world, part });
            return false;
        }
        compared += 1;
    }
    try writer.print("fuzz seed={d} frames hold: {d} made again from memory as they are stored\n", .{ seed, compared });
    return true;
}

/// The blocks of a column and the four beside it, false where one is not in memory.
fn cellsOf(blocks: *const WorldBlocks, world: u32, x: i32, z: i32, minimum: i32, count: usize, held: *terrain.repair.Blocks) bool {
    for ([_][2]i32{ .{ 0, 0 }, .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } }, 0..) |offset, at| for (0..count) |index| {
        const place = blocks.place(world, x + offset[0], minimum + @as(i32, @intCast(index)), z + offset[1]) orelse return false;
        const cells = blocks.view(place).blocks;
        if (at == 0) held.column[index] = cells else held.beside[at - 1][index] = cells;
    };
    return true;
}
