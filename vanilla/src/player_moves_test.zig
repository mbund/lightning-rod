const std = @import("std");
const chunks = @import("chunks");
const metrics = @import("metrics");
const records = @import("records");
const storage = @import("storage");
const worlds = @import("worlds");
const game_data = @import("game_data");
const vanilla_content = @import("vanilla_definitions").defaults;
const test_levels = @import("test_levels.zig");
const body = @import("vanilla_bodies").body;
const PlayerMoves = @import("player_moves.zig").PlayerMoves;

fn state(name: []const u8) u16 {
    return @intCast(game_data.registry.blockStateId(name).?);
}

test "a move into a block shape the box was not in is caught, as isPlayerCollidingWithAnythingNew" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/player-moves", .{temporary.sub_path});
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 256 });
    defer registry.deinit();
    const workspaces = try records.Workspaces.init(allocator, io, .{});
    const definitions = try vanilla_content.prepare(allocator);
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(0, request.output);
        }
    };
    var source: Source = .{};
    const terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 16, .cache_sections = 64, .cache_groups = 2 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = workspaces });
    terrain.setSource(chunks.Source.init(&source, Source.read));
    // A floor at y 63, a wall at x 6, a slab at x 2.
    for (0..16) |x| try terrain.setBlock(world, .{ .x = @intCast(x), .y = 63, .z = 8 }, state("minecraft:stone"));
    for (64..67) |y| try terrain.setBlock(world, .{ .x = 6, .y = @intCast(y), .z = 8 }, state("minecraft:stone"));
    try terrain.setBlock(world, .{ .x = 2, .y = 64, .z = 8 }, state("minecraft:stone_slab[type=bottom,waterlogged=false]"));
    const physics = try test_levels.itemPhysics(allocator, definitions.blocks, terrain, dimensions);
    const level = physics.deps.levels.level(world);
    const box = struct {
        fn at(x: f64, y: f64) body.Box {
            return body.makeBox(.{ x, y, 8.5 }, 0.6, 0.6);
        }
    }.at;
    // Walking along the floor, and stepping up onto the slab.
    try std.testing.expect(!try body.collidesWithAnythingNew(&level, box(4.5, 64), box(4.8, 64), .{}));
    try std.testing.expect(!try body.collidesWithAnythingNew(&level, box(1.5, 64), box(2.5, 64.5), .{}));
    // Into the wall, and down through the floor.
    try std.testing.expect(try body.collidesWithAnythingNew(&level, box(5.5, 64), box(6.5, 64), .{}));
    try std.testing.expect(try body.collidesWithAnythingNew(&level, box(4.5, 64), box(4.5, 62.8), .{}));
    // Already in the wall, moving within it or out of it is not new.
    try std.testing.expect(!try body.collidesWithAnythingNew(&level, box(6.5, 64), box(6.6, 64), .{}));
    try std.testing.expect(!try body.collidesWithAnythingNew(&level, box(6.5, 64), box(5.4, 64), .{}));
    // The server moves the player too: a step through the wall in one move is not one it could make,
    // nor a slide along the floor past it, though both ends are clear. Walking and stepping up are.
    const at = struct {
        fn position(x: f64, y: f64) @import("minecraft_model").Position {
            return .{ .x = x, .y = y, .z = 8.5 };
        }
    }.position;
    try std.testing.expectEqual(PlayerMoves.Refusal.wrongly, try PlayerMoves.refuses(&level, at(5.5, 64), at(7.5, 64), true, false));
    try std.testing.expectEqual(PlayerMoves.Refusal.no, try PlayerMoves.refuses(&level, at(4.5, 64), at(4.8, 64), true, false));
    try std.testing.expectEqual(PlayerMoves.Refusal.no, try PlayerMoves.refuses(&level, at(1.5, 64), at(1.75, 64.5), true, false));
    try std.testing.expectEqual(PlayerMoves.Refusal.into_blocks, try PlayerMoves.refuses(&level, at(5.5, 64), at(6.5, 64), true, false));
    // Creative players are not held to where the server would have moved them.
    try std.testing.expectEqual(PlayerMoves.Refusal.no, try PlayerMoves.refuses(&level, at(5.5, 64), at(7.5, 64), true, true));
}
