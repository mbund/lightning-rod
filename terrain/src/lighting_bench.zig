const test_blocks = @import("test_blocks.zig");
const std = @import("std");
const chunks = @import("chunks");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const worlds = @import("worlds");
const game_data = @import("game_data");
const lighting = @import("lighting.zig");

const Mode = enum { cold, unrelated, other_world, local };
const passes_max = 18;

const Source = struct {
    fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| request.result = chunks.uniform(0, request.output);
    }
};

const DeterministicIo = storage.system.DeterministicIo;

test "lighting pipeline makes progress under sustained edits" {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(std.testing.io, &buffer);
    try output.interface.writeAll("Lighting pipeline, deterministic operation counts\nworkload       passes  complete  acquired  reads\n");
    for (std.enums.values(Mode)) |mode| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        const path = "lighting";
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 64 });
        defer registry.deinit();
        var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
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
