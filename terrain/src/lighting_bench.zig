const test_blocks = @import("test_blocks.zig");
const std = @import("std");
const chunks = @import("chunks");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const worlds = @import("worlds");
const game_data = @import("game_data");
const lighting = @import("lighting.zig");
const Scene = @import("lighting_load.zig").Scene;
const window = @import("lighting").section_views;
/// Columns in a lighting window.
const columns = window.window_columns * window.window_columns;

const Mode = enum { cold, unrelated, other_world, local };
const passes_max = 18;

const Source = struct {
    fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| request.result = chunks.uniform(0, request.output);
    }
};

test "lighting pipeline makes progress under sustained edits" {
    const io = std.testing.io;
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(io, &buffer);
    try output.interface.writeAll("Lighting pipeline, deterministic operation counts\nworkload       passes  complete  acquired  reads\n");
    for (std.enums.values(Mode)) |mode| {
        var directory = std.testing.tmpDir(.{});
        defer directory.cleanup();
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/lighting", .{directory.sub_path});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 64 });
        defer registry.deinit();
        var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
        defer store.deinit();
        const resources = try records.Workspaces.init(allocator, io, .{});
        const terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("terrain"), .record_workspaces = resources });
        const workspace = try lighting.Workspace.init(allocator, try terrain.client(.{ .name = "lighting", .sections = @min(192, terrain.unbudgeted()) }), try game_data.lighting.init(allocator));
        var source: Source = .{};
        terrain.setSource(chunks.Source.init(&source, Source.read));
        bounded.fail_index = bounded.alloc_index;
        const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 1 };
        const emitter: u16 = @intCast(game_data.registry.block_glowstone_default_state);
        const before_acquired = terrain.cache.metrics.acquired.value();
        const before_reads = terrain.cache.metrics.reads.value();
        var complete = false;
        var passes: usize = 0;
        while (passes < passes_max and !complete) {
            passes += 1;
            if (mode != .cold) {
                const noise: chunks.Position = .{ .x = if (mode == .local) 8 else 16000, .y = 8, .z = if (mode == .local) 8 else 16000 };
                try terrain.setBlock(if (mode == .other_world) 1 else 0, noise, if (passes % 2 == 0) 0 else emitter);
            }
            complete = try workspace.prepare(terrain, 0, 0, 0, dimension, 0);
            try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
            while (try terrain.generation.processOne(io)) {}
            try terrain.poll();
        }
        try output.interface.print("{s:<14} {d:>6} {s:>9} {d:>9} {d:>6}\n", .{ @tagName(mode), passes, if (complete) "yes" else "no", terrain.cache.metrics.acquired.value() - before_acquired, terrain.cache.metrics.reads.value() - before_reads });
        try output.interface.flush();
        try std.testing.expect(complete);
        // Block 8 of column 0, one column into the window.
        const center = 16 + 8;
        const index = (24 * workspace.engine.dimensions.z + center) * workspace.engine.dimensions.x + center;
        try std.testing.expectEqual(@as(u4, if (mode == .local and passes % 2 != 0) 15 else 0), workspace.engine.get(.block, index));
    }
}

test "lighting pipeline retains overlapping neighborhoods in every direction" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/walking", .{directory.sub_path});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = bounded.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 64 });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const resources = try records.Workspaces.init(allocator, io, .{});
    const terrain = try chunks.Chunks.init(allocator, io, .{ .simulation_sections = 0, .cache_sections = 24 + columns }, .{ .metrics = &registry, .storage = try store.openSpace("terrain"), .record_workspaces = resources });
    const workspace = try lighting.Workspace.init(allocator, try terrain.client(.{ .name = "lighting", .sections = @min(192, terrain.unbudgeted()) }), try game_data.lighting.init(allocator));
    var source: Scene = .{};
    terrain.setSource(chunks.Source.init(&source, Scene.read));
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 4, .section_count = 1, .skylight = true };
    const Position = struct { x: i32, z: i32, retained: usize };
    // In tiles. A tile along an axis keeps two of the window's six columns a row, a diagonal two
    // of each.
    const path_positions = [_]Position{
        .{ .x = 0, .z = 0, .retained = 0 },
        .{ .x = 1, .z = 0, .retained = 12 },
        .{ .x = 1, .z = 1, .retained = 12 },
        .{ .x = 0, .z = 1, .retained = 12 },
        .{ .x = 0, .z = 0, .retained = 12 },
        .{ .x = -1, .z = -1, .retained = 4 },
        .{ .x = 0, .z = 0, .retained = 4 },
        .{ .x = 5, .z = 5, .retained = 0 },
    };
    var buffer: [2048]u8 = undefined;
    var output = std.Io.File.stdout().writer(io, &buffer);
    try output.interface.writeAll("Walking neighborhoods: x z retained decoded_sections\n");
    bounded.fail_index = bounded.alloc_index;
    for (path_positions) |position| {
        const before = workspace.work;
        var complete = false;
        for (0..18) |_| {
            const batches = workspace.work.acquisition_batches;
            complete = try workspace.prepare(terrain, 0, position.x * window.tile, position.z * window.tile, dimension, 0);
            try std.testing.expectEqual(@as(u64, 1), workspace.work.acquisition_batches - batches);
            if (complete) break;
            while (try terrain.generation.processOne(io)) {}
            try terrain.poll();
        }
        try std.testing.expect(complete);
        const retained = workspace.work.retained_columns - before.retained_columns;
        const decoded = workspace.work.decoded_sections - before.decoded_sections;
        try std.testing.expectEqual(position.retained, retained);
        try std.testing.expectEqual(columns - position.retained, decoded);
        for (0..columns) |column| for (0..4096) |local| {
            const section: chunks.Section = .{ .world = 0, .x = position.x * window.tile + @as(i32, @intCast(column % window.window_columns)) - 1, .y = 4, .z = position.z * window.tile + @as(i32, @intCast(column / window.window_columns)) - 1 };
            const x = column % window.window_columns * 16 + local % 16;
            const z = column / window.window_columns * 16 + local / 16 % 16;
            const y = 16 + local / 256;
            const index = (y * window.side + z) * window.side + x;
            try std.testing.expectEqual(Scene.state(section, local), workspace.engine.blockState(index));
        };
        try output.interface.print("{d:>3} {d:>3} {d:>8} {d:>16}\n", .{ position.x, position.z, retained, decoded });
    }
    try output.interface.flush();
}
