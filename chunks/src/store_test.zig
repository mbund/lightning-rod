const std = @import("std");
const light = @import("light.zig");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const DeterministicIo = storage.system.DeterministicIo;
const SimulatedDisk = storage.system.SimulatedDisk;
const chunks = @import("chunks.zig");
const encoding = @import("encoding.zig");
const ChunkStore = @import("store.zig").Store;
const Kept = @import("kept.zig").Kept;

fn lightSnapshot(store: *ChunkStore, column: light.Column, destination: ?[]u8, revisions: *[9]u64) !?usize {
    const input = [_]light.Request{.{ .column = column, .minimum = 0, .count = 1 }};
    var dependencies: [1]light.Dependencies = .{.{ .revisions = undefined, .clean = true }};
    try store.lightDependencies(&input, &dependencies);
    revisions.* = dependencies[0].revisions;
    const bytes = destination orelse return null;
    var frames: [1]?[]const u8 = undefined;
    var complete: [1]bool = undefined;
    var clean: [1]bool = .{true};
    var batch: light.FrameBatch = .{ .bytes = bytes, .frames = &frames, .complete = &complete, .clean = &clean };
    try store.lightFrames(&input, &batch);
    try std.testing.expect(complete[0]);
    return if (frames[0]) |frame| copied: {
        std.mem.copyForwards(u8, bytes[0..frame.len], frame);
        break :copied frame.len;
    } else null;
}

fn savedLight(workspace: *light.Workspace, label: []const u8, revisions: [9]u64) ![]const u8 {
    var rules: [32]u8 = @splat(0);
    @memcpy(rules[0..label.len], label);
    workspace.begin(.{ .rules = rules, .minimum = 0, .count = 1, .skylight = false, .coverage = 1, .revisions = revisions, .biomes = @splat(0), .uniform = 1 });
    for (0..6) |_| {
        @memset(workspace.section(), 0);
        try workspace.commitSection();
    }
    return workspace.finish();
}

fn expectLightPrefix(store: *ChunkStore, column: light.Column, expected: ?[]const u8) !void {
    var bytes: [light.Prefix.record_bytes_max]u8 = undefined;
    var result: [1]light.PrefixSnapshot = .{.{ .length = null, .clean = true }};
    try store.lightPrefixes(&.{.{ .column = column, .minimum = 0, .count = 1, .destination = &bytes }}, &result);
    if (expected) |frame| {
        const length = try light.Prefix.recordLength(frame);
        try std.testing.expectEqual(@as(?usize, length), result[0].length);
        try std.testing.expectEqualSlices(u8, frame[0..length], bytes[0..length]);
    } else try std.testing.expect(result[0].length == null);
}

fn expectLightFrame(store: *ChunkStore, column: light.Column, expected: ?[]const u8) !void {
    var bytes: [1024]u8 = undefined;
    var frames: [1]?[]const u8 = undefined;
    var complete: [1]bool = undefined;
    var clean: [1]bool = .{true};
    var batch: light.FrameBatch = .{ .bytes = &bytes, .frames = &frames, .complete = &complete, .clean = &clean };
    try store.lightFrames(&.{.{ .column = column, .minimum = 0, .count = 1 }}, &batch);
    try std.testing.expect(complete[0]);
    if (expected) |frame| try std.testing.expectEqualSlices(u8, frame, frames[0].?) else try std.testing.expect(frames[0] == null);
}

test "a damaged cache is emptied in place and serves again until damage keeps recurring" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "damaged";
    const properties = [_]u8{ 0, 1, 2, 1 };
    const key = chunks.encodeKey(.{ .world = 0, .x = 0, .y = 0, .z = 0 });
    const value = [_]u8{ 0, 1, 0 };
    // Far from the written chunk, so its dependency revisions stay zero.
    const column: light.Column = .{ .world = 0, .x = 100, .z = 0 };
    for (0..3) |phase| {
        if (phase != 0) {
            // Every page past the cache root is torn, as an interrupted write in an earlier
            // process leaves them. Opening the file validates only the roots.
            const file = try std.Io.Dir.cwd().openFile(io, "damaged.cache", .{ .mode = .read_write });
            defer file.close(io);
            const pages = (try file.stat(io)).size / 4096;
            try std.testing.expect(pages > 2);
            for (2..pages) |id| {
                var byte: [1]u8 = undefined;
                try std.testing.expectEqual(@as(usize, 1), try file.readPositionalAll(io, &byte, id * 4096 + 100));
                byte[0] = ~byte[0];
                try file.writePositionalAll(io, &byte, id * 4096 + 100);
            }
        }
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
        const allocator = bounded.allocator();
        var database = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
        defer database.deinit();
        var registry = try metrics.Registry.init(allocator, io, .{});
        var store = try ChunkStore.init(allocator, io, try database.openSpace(chunks.Chunks.id), 1, &registry, try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
        const cache = store.derived;
        var workspace = try light.Workspace.init(allocator);
        const encoded = try savedLight(&workspace, "damage", @splat(0));
        var result: encoding.Classification = undefined;
        const reads = [_]ChunkStore.ClassificationRead{.{ .key = &key, .result = &result }};
        if (phase == 0) {
            try store.putBatch(&.{.{ .key = &key, .value = &value }});
            try database.waitDurable(try database.commit(1));
        }
        if (phase == 2) {
            // Damage first met by a read while serving.
            try expectLightFrame(&store, column, null);
            try std.testing.expectEqual(.damaged, cache.state.load(.acquire));
        }
        // Damage met while opening an index must not stop the store from starting.
        const index = try store.registerClassification(allocator, &properties, 1, null);
        try std.testing.expectEqual(@as(storage.DiskCache.State, if (phase == 1) .damaged else .ready), cache.state.load(.acquire));
        try std.testing.expectEqual(@as(u32, @intFromBool(phase == 2)), cache.generation.load(.acquire));
        // The server seals allocation before it serves, so recovery must reuse what it holds.
        bounded.fail_index = bounded.alloc_index;
        bounded.resize_fail_index = bounded.resize_index;
        if (phase != 0) try expectLightFrame(&store, column, null);
        try store.classify(&reads, index.properties, 1);
        try std.testing.expectEqualDeep(try encoding.classify(&value, &properties, 1), result.known);
        try std.testing.expectEqual(.ready, cache.state.load(.acquire));
        try std.testing.expectEqual(@as(u32, @intFromBool(phase != 0)), cache.generation.load(.acquire));
        try std.testing.expect(try store.putLight(column, @splat(0), encoded));
        try expectLightFrame(&store, column, encoded);
        // The cache answers from its own records again.
        const loaded = store.loads.value();
        try store.classify(&reads, index.properties, 1);
        try std.testing.expectEqualDeep(try encoding.classify(&value, &properties, 1), result.known);
        try std.testing.expectEqual(loaded, store.loads.value());
        if (phase != 2) continue;

        for (1..storage.DiskCache.resets_max) |round| {
            cache.store.failed = true;
            // A write that failed also latches the file. The reset gives a new file and
            // must not keep that latch, or every write after it fails too.
            if (round == 1) cache.store.filesystem.failed = true;
            try expectLightFrame(&store, column, null);
            try std.testing.expectEqual(.damaged, cache.state.load(.acquire));
            try std.testing.expect(try store.putLight(column, @splat(0), encoded));
            try std.testing.expectEqual(@as(u32, @intCast(round + 1)), cache.generation.load(.acquire));
            try expectLightFrame(&store, column, encoded);
            try store.classify(&reads, index.properties, 1);
            try std.testing.expectEqualDeep(try encoding.classify(&value, &properties, 1), result.known);
        }
        try std.testing.expectEqual(@as(u64, storage.DiskCache.resets_max), store.derived_resets.value());
        try std.testing.expectEqual(@as(u64, 0), store.derived_disables.value());

        cache.store.failed = true;
        try expectLightFrame(&store, column, null);
        try std.testing.expect(!try store.putLight(column, @splat(0), encoded));
        try std.testing.expectEqual(.discarded, cache.state.load(.acquire));
        try std.testing.expectEqual(@as(u64, 1), store.derived_disables.value());
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, "damaged.cache", .{}));
        try expectLightFrame(&store, column, null);
        try store.classify(&reads, index.properties, 1);
        try std.testing.expectEqualDeep(try encoding.classify(&value, &properties, 1), result.known);
        try std.testing.expect(!try store.putLight(column, @splat(0), encoded));
        try std.testing.expectEqual(@as(u64, 1), store.derived_disables.value());
        try std.testing.expect(!bounded.has_induced_failure);
    }
}

test "stores sharing a cache file follow a reset made by one of them" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "shared";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var database = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
    defer database.deinit();
    var registries = [_]metrics.Registry{ try .init(allocator, io, .{}), try .init(allocator, io, .{}) };
    var first = try ChunkStore.init(allocator, io, try database.openSpace("first"), 1, &registries[0], try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
    var second = try ChunkStore.init(allocator, io, try database.openSpace("second"), 1, &registries[1], try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
    try std.testing.expectEqual(first.derived, second.derived);
    const cache = first.derived;
    var workspace = try light.Workspace.init(allocator);
    const encoded = try savedLight(&workspace, "shared", @splat(0));
    const column: light.Column = .{ .world = 0, .x = 3, .z = 0 };
    try std.testing.expect(try first.putLight(column, @splat(0), encoded));
    try std.testing.expect(try second.putLight(column, @splat(0), encoded));
    try expectLightFrame(&second, column, encoded);

    cache.store.failed = true;
    try expectLightFrame(&first, column, null);
    // Damage belongs to the file, so the other store stops reading it too.
    try expectLightFrame(&second, column, null);
    try std.testing.expect(try first.putLight(column, @splat(0), encoded));
    try std.testing.expectEqual(@as(u32, 1), cache.generation.load(.acquire));
    try expectLightFrame(&first, column, encoded);
    // The second store's roots went with the old pages. Its next write roots it again
    // without emptying what the first store has written since.
    try expectLightFrame(&second, column, null);
    try std.testing.expect(try second.putLight(column, @splat(0), encoded));
    try expectLightFrame(&second, column, encoded);
    try expectLightFrame(&first, column, encoded);
    try std.testing.expectEqual(@as(u32, 1), cache.generation.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), first.derived_resets.value());
    try std.testing.expectEqual(@as(u64, 0), second.derived_resets.value());
}

test "a frame replaced without reading is answered while its revisions are current" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var database = try storage.Store.init(allocator, io, .{ .path = "replaced-light", .io_mode = .standard });
    defer database.deinit();
    var registry = try metrics.Registry.init(allocator, io, .{});
    var store = try ChunkStore.init(allocator, io, try database.openSpace(chunks.Chunks.id), 2, &registry, try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
    var workspace = try light.Workspace.init(allocator);
    const column: light.Column = .{ .world = 0, .x = 0, .z = 0 };
    const center = chunks.encodeKey(.{ .world = 0, .x = 0, .y = 0, .z = 0 });
    const neighbor = chunks.encodeKey(.{ .world = 0, .x = 1, .y = 0, .z = 0 });
    try store.putBatch(&.{.{ .key = &center, .value = &.{ 0, 1, 0 } }});
    var revisions: [9]u64 = undefined;
    _ = try lightSnapshot(&store, column, null, &revisions);
    try std.testing.expect(try store.putLight(column, revisions, try savedLight(&workspace, "first", revisions)));
    // The same blocks, other light: it takes the place of the kept frame.
    try std.testing.expect(try store.replaceLight(column, revisions, try savedLight(&workspace, "second", revisions)));
    try expectLightFrame(&store, column, try savedLight(&workspace, "second", revisions));
    try expectLightPrefix(&store, column, try savedLight(&workspace, "second", revisions));
    // An edit beside since its revisions were read: kept, but not answered as current.
    try store.putBatch(&.{.{ .key = &neighbor, .value = &.{ 0, 2, 0 } }});
    try std.testing.expect(try store.replaceLight(column, revisions, try savedLight(&workspace, "third", revisions)));
    try expectLightFrame(&store, column, null);
}

test "lighting dependencies recover with terrain and distinguish neighboring from distant writes" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "light-recovery";
    const column: light.Column = .{ .world = 0, .x = 0, .z = 0 };
    var expected: [9]u64 = undefined;
    for (0..4) |phase| {
        var database = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
        defer database.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 32 });
        defer registry.deinit();
        var store = try ChunkStore.init(arena.allocator(), io, try database.openSpace(chunks.Chunks.id), 2, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
        var revisions: [9]u64 = undefined;
        var frame: [1024]u8 = undefined;
        var light_workspace = try light.Workspace.init(arena.allocator());
        const center = chunks.encodeKey(.{ .world = 0, .x = 0, .y = 0, .z = 0 });
        const neighbor = chunks.encodeKey(.{ .world = 0, .x = 1, .y = 0, .z = 0 });
        const distant = chunks.encodeKey(.{ .world = 0, .x = 8, .y = 0, .z = 8 });
        if (phase == 0) {
            try store.putBatch(&.{.{ .key = &center, .value = &.{ 0, 1, 0 } }});
            _ = try lightSnapshot(&store, column, null, &expected);
            try std.testing.expect(expected[4] != 0 and expected[5] == 0);
            try std.testing.expect(try store.putLight(column, expected, try savedLight(&light_workspace, "saved-light", expected)));
            const missing: light.Column = .{ .world = 0, .x = 4, .z = 7 };
            var frames: [2]?[]const u8 = undefined;
            var complete: [2]bool = undefined;
            var clean: [2]bool = @splat(true);
            var batch: light.FrameBatch = .{ .bytes = &frame, .frames = &frames, .complete = &complete, .clean = &clean };
            try store.lightFrames(&.{
                .{ .column = column, .minimum = 0, .count = 1 },
                .{ .column = missing, .minimum = 0, .count = 1 },
            }, &batch);
            try std.testing.expectEqualSlices(u8, try savedLight(&light_workspace, "saved-light", expected), frames[0].?);
            try std.testing.expect(complete[0] and complete[1] and frames[1] == null);
            var dependency: [1]light.Dependencies = .{.{ .revisions = undefined, .clean = true }};
            try store.lightDependencies(&.{.{ .column = column, .minimum = 0, .count = 1 }}, &dependency);
            try std.testing.expectEqualSlices(u64, &expected, &dependency[0].revisions);
            try expectLightPrefix(&store, column, try savedLight(&light_workspace, "saved-light", expected));
            try expectLightPrefix(&store, missing, null);
            try database.waitDurable(try database.commit(1));
        } else {
            const length = try lightSnapshot(&store, column, &frame, &revisions);
            try expectLightPrefix(&store, column, if (phase < 3) try savedLight(&light_workspace, "saved-light", expected) else null);
            if (phase < 3) try std.testing.expectEqualSlices(u8, try savedLight(&light_workspace, "saved-light", expected), frame[0..length.?]) else try std.testing.expect(length == null);
            if (phase < 3) {
                try std.testing.expectEqualSlices(u64, &expected, &revisions);
                try store.putBatch(&.{.{ .key = &neighbor, .value = &.{ 0, 2, 0 } }});
                const previous_revisions = revisions;
                try std.testing.expect(try lightSnapshot(&store, column, &frame, &revisions) == null);
                try expectLightPrefix(&store, column, null);
                try std.testing.expect(!try store.putLight(column, expected, try savedLight(&light_workspace, "stale-light", expected)));
                try std.testing.expect(!std.mem.eql(u64, &revisions, &previous_revisions));
                if (phase == 2) try database.waitDurable(try database.commit(2));
            } else {
                // The neighbour's first section changed what the column's hull reads beside it.
                try std.testing.expect(expected[4] != revisions[4]);
                try std.testing.expect(revisions[5] != expected[5]);
                expected = revisions;
                try std.testing.expect(try store.putLight(column, expected, try savedLight(&light_workspace, "updated-light", expected)));
                try store.putBatch(&.{.{ .key = &distant, .value = &.{ 0, 3, 0 } }});
                const updated_length = (try lightSnapshot(&store, column, &frame, &revisions)).?;
                try std.testing.expectEqualSlices(u8, try savedLight(&light_workspace, "updated-light", expected), frame[0..updated_length]);
                try std.testing.expectEqualSlices(u64, &expected, &revisions);
                try expectLightPrefix(&store, column, try savedLight(&light_workspace, "updated-light", expected));
                try database.waitDurable(try database.commit(3));
            }
        }
    }
}

fn sectionWith(changed: ?u12, output: []u8) []const u8 {
    var dense: [8193]u8 = undefined;
    dense[0] = 1;
    for (0..4096) |index| std.mem.writeInt(u16, dense[1 + index * 2 ..][0..2], if (changed != null and changed.? == index) 2 else 1, .little);
    const encoded = encoding.encode(&dense, output) catch unreachable;
    if (encoded.ptr != output.ptr) @memcpy(output[0..encoded.len], encoded);
    return output[0..encoded.len];
}

fn revisionsOf(store: *ChunkStore, x: i32) ![9]u64 {
    var revisions: [9]u64 = undefined;
    _ = try lightSnapshot(store, .{ .world = 0, .x = x, .z = 0 }, null, &revisions);
    return revisions;
}

test "a block changed on a face changes the revision of the column across it, and no other" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var database = try storage.Store.init(std.testing.allocator, io, .{ .path = "faces", .io_mode = .standard });
    defer database.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 32 });
    defer registry.deinit();
    var store = try ChunkStore.init(arena.allocator(), io, try database.openSpace(chunks.Chunks.id), 2, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
    var buffer: [8200]u8 = undefined;
    const west = chunks.encodeKey(.{ .world = 0, .x = 0, .y = 0, .z = 0 });
    const east = chunks.encodeKey(.{ .world = 0, .x = 1, .y = 0, .z = 0 });
    try store.putBatch(&.{.{ .key = &west, .value = sectionWith(null, &buffer) }});
    const alone = try revisionsOf(&store, 0);
    try std.testing.expectEqual(@as(u64, 0), alone[5]);
    // A first section beside a column changes it, as its hull reads it.
    try store.putBatch(&.{.{ .key = &east, .value = sectionWith(null, &buffer) }});
    const beside = try revisionsOf(&store, 0);
    try std.testing.expect(beside[4] != alone[4] and beside[5] != 0);
    // A block inside the east column leaves the west column's blocks as they were, its light not.
    try store.putBatch(&.{.{ .key = &east, .value = sectionWith(5 * 16 + 5, &buffer) }});
    const inside = try revisionsOf(&store, 0);
    try std.testing.expectEqual(beside[4], inside[4]);
    try std.testing.expect(inside[5] != beside[5]);
    // A block on the east column's far face reaches the column past it, not this one.
    try store.putBatch(&.{.{ .key = &east, .value = sectionWith(5 * 16 + 15, &buffer) }});
    const far = try revisionsOf(&store, 0);
    try std.testing.expectEqual(inside[4], far[4]);
    // A block on the face toward the west column changes it.
    try store.putBatch(&.{.{ .key = &east, .value = sectionWith(7 * 256 + 9 * 16, &buffer) }});
    const facing = try revisionsOf(&store, 0);
    try std.testing.expect(facing[4] != far[4] and facing[5] != far[5]);
    // Only the two columns written are saved, whatever the writes beside others recorded.
    var after: [64]u8 = undefined;
    var cursor: records.ScanCursor = .{ .after = &after };
    var saved: [4]light.Column = undefined;
    const scanned = try store.savedColumns(&cursor, &saved);
    try std.testing.expectEqual(@as(usize, 2), scanned.count);
    try std.testing.expect(!scanned.more);
}

const count = 12;

fn keyFor(id: usize) [16]u8 {
    var key: [16]u8 = undefined;
    std.mem.writeInt(u32, key[0..4], @intCast(id / 4), .big);
    std.mem.writeInt(i32, key[4..8], -2 + @as(i32, @intCast(id % 4 / 2)), .big);
    std.mem.writeInt(i32, key[8..12], -2 + @as(i32, @intCast(id % 2)), .big);
    std.mem.writeInt(i32, key[12..16], @as(i32, @intCast(id / 8)) - 4, .big);
    return key;
}

fn valueFor(tick: u64, id: usize, output: []u8) ?[]const u8 {
    if ((tick == 2 and id % 3 == 0) or tick == 4) return null;
    const states: usize = if (tick == 1) 1279 else if (tick == 2) 5 else 1;
    var dense: [8193]u8 = undefined;
    dense[0] = 1;
    for (0..4096) |index| std.mem.writeInt(u16, dense[1 + index * 2 ..][0..2], @intCast(index % states + id * 1280), .little);
    const encoded = encoding.encode(&dense, output) catch unreachable;
    if (encoded.ptr != output.ptr) @memcpy(output[0..encoded.len], encoded);
    return output[0..encoded.len];
}

fn change(store: *storage.Store, tick: u64) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, store.io, .{ .capacity = 32 });
    defer registry.deinit();
    var chunks_store = try ChunkStore.init(arena.allocator(), store.io, try store.openSpace(chunks.Chunks.id), 2, &registry, try records.Resources.init(arena.allocator(), store.io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
    const properties = try arena.allocator().alloc(u8, count * 1280);
    for (properties, 0..) |*property, index| property.* = @intCast(index % 2);
    _ = try chunks_store.registerClassification(arena.allocator(), properties, 1, null);
    var keys: [count][16]u8 = undefined;
    var values: [count][8193]u8 = undefined;
    var writes: [count]records.Write = undefined;
    for (&keys, &values, &writes, 0..) |*key, *value, *write, id| {
        key.* = keyFor(id);
        write.* = .{ .key = key, .value = valueFor(tick, id, value) };
    }
    try chunks_store.putBatch(&writes);
    // A merge is part of the save its writes are in.
    while (try chunks_store.merge()) {}
    _ = try store.commit(tick);
}

fn verify(store: *storage.Store, tick: u64) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, store.io, .{ .capacity = 32 });
    defer registry.deinit();
    var chunks_store = try ChunkStore.init(arena.allocator(), store.io, try store.openSpace(chunks.Chunks.id), 1, &registry, try records.Resources.init(arena.allocator(), store.io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
    const properties = try arena.allocator().alloc(u8, count * 1280);
    for (properties, 0..) |*property, index| property.* = @intCast(index % 2);
    _ = try chunks_store.registerClassification(arena.allocator(), properties, 1, null);
    var keys: [count][16]u8 = undefined;
    var values: [count][8193]u8 = undefined;
    var requests: [count]records.Get = undefined;
    var lengths: [count]?usize = undefined;
    for (&keys, &values, &requests, 0..) |*key, *value, *request, id| {
        key.* = keyFor(count - 1 - id);
        request.* = .{ .key = key, .destination = value };
    }
    try chunks_store.getBatch(&requests, &lengths);
    var classifications: [count]encoding.Classification = undefined;
    var classification_reads: [count]ChunkStore.ClassificationRead = undefined;
    for (&classification_reads, &keys, &classifications) |*read, *key, *result| read.* = .{ .key = key, .result = result };
    try chunks_store.classify(&classification_reads, properties, 1);
    const decoded_before = chunks_store.loads.value();
    try chunks_store.classify(&classification_reads, properties, 1);
    try std.testing.expectEqual(decoded_before, chunks_store.loads.value());
    var buffer: [8193]u8 = undefined;
    for (values, lengths, 0..) |value, length, id| {
        const expected = valueFor(tick, count - 1 - id, &buffer);
        try std.testing.expectEqual(@as(?usize, if (expected) |bytes| bytes.len else null), length);
        if (expected) |bytes| {
            try std.testing.expectEqualSlices(u8, bytes, value[0..length.?]);
            try std.testing.expectEqualDeep(try encoding.classify(bytes, properties, 1), classifications[id].known);
        } else try std.testing.expect(classifications[id] == .unavailable);
    }
    const before = store.wal_bytes.value();
    try std.testing.expectEqual(before, store.wal_bytes.value());
}

fn scenario(store: *storage.Store, acknowledged: *u64) !void {
    try change(store, 2);
    try store.waitDurable(store.lastCommit());
    acknowledged.* = 2;
    try change(store, 3);
}

test "power loss while repacking spatial records recovers an atomic save" {
    const allocator = std.testing.allocator;
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = "crash/world", .maximum_wal_pages = 1024 };
    var base: DeterministicIo = try .init(allocator, .{});
    defer base.deinit();
    {
        var store = try storage.Store.init(allocator, base.io(), options);
        defer store.deinit();
        try change(&store, 1);
        try store.waitDurable(store.lastCommit());
    }
    for ([_]bool{ false, true }) |short| {
        var events: u64 = 0;
        {
            var trial: DeterministicIo = try .init(allocator, .{ .disk = base.disk.image(.{ .mode = .persist }) });
            defer trial.deinit();
            trial.disk.short_writes = short;
            var store = try storage.Store.init(allocator, trial.io(), options);
            _ = try store.openCache(".cache", .{});
            const before = trial.disk.operations;
            var acknowledged: u64 = 1;
            try scenario(&store, &acknowledged);
            events = trial.disk.operations - before;
            store.deinit();
        }
        try std.testing.expect(events != 0);
        for (1..events + 1) |cut| for (std.enums.values(SimulatedDisk.Mode)) |mode| {
            errdefer std.debug.print("chunk power loss short={} cut={d}/{d} mode={t}\n", .{ short, cut, events, mode });
            var trial: DeterministicIo = try .init(allocator, .{ .disk = base.disk.image(.{ .mode = .persist }) });
            defer trial.deinit();
            var store = try storage.Store.init(allocator, trial.io(), options);
            _ = try store.openCache(".cache", .{});
            trial.disk.short_writes = short;
            trial.disk.cut = trial.disk.operations + cut;
            var acknowledged: u64 = 1;
            scenario(&store, &acknowledged) catch |err| switch (err) {
                error.IoFailure, error.FailedTransaction, error.NoSpace => {},
                else => return err,
            };
            store.deinit();
            trial.disk.crash(.{ .mode = mode, .seed = cut });
            var recovered = try storage.Store.init(allocator, trial.io(), options);
            defer recovered.deinit();
            try std.testing.expect(recovered.lastTick() >= acknowledged and recovered.lastTick() <= 3);
            try verify(&recovered, recovered.lastTick());
        };
    }
}

test "interleaved duplicate base group writes preserve the final caller value across cache windows" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    for ([_]usize{ 1, 2 }) |capacity| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const path = try std.fmt.allocPrint(allocator, "ordered-{d}", .{capacity});
        var disk = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
        defer disk.deinit();
        var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
        defer registry.deinit();
        var store = try ChunkStore.init(allocator, io, try disk.openSpace("chunks"), capacity, &registry, try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
        const a = keyFor(0);
        const b = keyFor(4);
        try store.putBatch(&.{
            .{ .key = &a, .value = &.{ 0, 1, 0 } },
            .{ .key = &b, .value = &.{ 0, 2, 0 } },
            .{ .key = &a, .value = &.{ 0, 3, 0 } },
            .{ .key = &b, .value = null },
            .{ .key = &a, .value = &.{ 0, 4, 0 } },
            .{ .key = &b, .value = &.{ 0, 5, 0 } },
        });
        var values: [3][3]u8 = undefined;
        var lengths: [3]?usize = undefined;
        try store.getBatch(&.{
            .{ .key = &b, .destination = &values[0] },
            .{ .key = &a, .destination = &values[1] },
            .{ .key = &a, .destination = &values[2] },
        }, &lengths);
        for (lengths) |length| try std.testing.expectEqual(@as(?usize, 3), length);
        try std.testing.expectEqualSlices(u8, &.{ 0, 5, 0 }, &values[0]);
        try std.testing.expectEqualSlices(u8, &.{ 0, 4, 0 }, &values[1]);
        try std.testing.expectEqualSlices(u8, &.{ 0, 4, 0 }, &values[2]);
    }
}

test "a group merges exactly when its overlay rows reach its stored base, and reads the same across it" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 7 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var disk = try storage.Store.init(arena.allocator(), io, .{ .path = "due/world", .io_mode = .standard, .maximum_wal_pages = 4096 });
    defer disk.deinit();
    var registry = try metrics.Registry.init(arena.allocator(), io, .{ .capacity = 32 });
    defer registry.deinit();
    var store = try ChunkStore.init(arena.allocator(), io, try disk.openSpace("chunks"), 2, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1 }), .{ .side = 2 });
    // The eight sections of one group, as the test holds them.
    const sections = 8;
    var model: [sections][4096]u16 = undefined;
    var keys: [sections][16]u8 = undefined;
    for (&keys, &model, 0..) |*key, *states, part| {
        // Ids 0 to 3 lie at y -4, 4 to 7 at y -3: the same group of side 2, in world 0 and 1 apart.
        key.* = keyFor(0);
        std.mem.writeInt(i32, key[4..8], -2 + @as(i32, @intCast(part / 4)), .big);
        std.mem.writeInt(i32, key[8..12], -2 + @as(i32, @intCast(part / 2 % 2)), .big);
        std.mem.writeInt(i32, key[12..16], -4 + @as(i32, @intCast(part % 2)), .big);
        @memset(states, @intCast(part));
        try store.putBatch(&.{.{ .key = key, .value = &.{ 0, @intCast(part), 0 } }});
    }
    const group = (try ChunkStore.address(&keys[0], 2)).key;
    for (keys[1..]) |key| try std.testing.expectEqualSlices(u8, &group, &(try ChunkStore.address(&key, 2)).key);
    try disk.waitDurable(try disk.commit(1));
    var random: std.Random.DefaultPrng = .init(11);
    var merges: usize = 0;
    var section: [8193]u8 = undefined;
    for (0..300) |round| {
        const part = random.random().uintLessThan(usize, sections);
        for (0..random.random().uintLessThan(usize, 24) + 1) |_| model[part][random.random().uintLessThan(usize, 4096)] = random.random().uintLessThan(u16, 300);
        section[0] = 1;
        for (model[part], 0..) |state, index| std.mem.writeInt(u16, section[1 + index * 2 ..][0..2], state, .little);
        try store.putBatch(&.{.{ .key = &keys[part], .value = &section }});
        try disk.waitDurable(try disk.commit(round + 2));
        // What the rows weigh, read from the tables themselves.
        var key_slices: [sections][]const u8 = undefined;
        for (&key_slices, &keys) |*slice, *key| slice.* = key;
        var overlay_lengths: [sections]?usize = undefined;
        try store.overlays.lengthsBatch(&key_slices, &overlay_lengths);
        var stored: [1]?usize = undefined;
        try store.bases.lengthsBatch(&.{&group}, &stored);
        var overlays: usize = 0;
        for (overlay_lengths) |length| overlays += length orelse 0;
        const due = overlays != 0 and overlays >= stored[0].?;
        try expectSections(&store, &keys, &model);
        try std.testing.expectEqual(due, try store.merge());
        if (!due) continue;
        try std.testing.expect(!try store.merge());
        merges += 1;
        try store.overlays.lengthsBatch(&key_slices, &overlay_lengths);
        for (overlay_lengths) |length| try std.testing.expectEqual(@as(?usize, null), length);
        try expectSections(&store, &keys, &model);
    }
    // Merges come further apart as the base grows with what is built in it.
    try std.testing.expect(merges > 1 and merges < 300);
}

fn expectSections(store: *ChunkStore, keys: *const [8][16]u8, model: *const [8][4096]u16) !void {
    var outputs: [8][8193]u8 = undefined;
    var requests: [8]records.Get = undefined;
    var lengths: [8]?usize = undefined;
    for (&requests, keys, &outputs) |*request, *key, *output| request.* = .{ .key = key, .destination = output };
    try store.decodeBatch(&requests, &lengths);
    for (outputs, lengths, model) |output, length, states| {
        const view: chunks.View = if (length.? == 3) .{ .uniform = std.mem.readInt(u16, output[1..3], .little) } else .{ .dense = output[1..8193] };
        for (states, 0..) |state, index| try std.testing.expectEqual(state, view.get(@intCast(index)));
    }
}

test "groups written together learn their lengths as each written alone would" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 9 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(arena.allocator(), io, .{ .capacity = 64 });
    defer registry.deinit();
    // More groups than one read of their overlay rows takes: one store is given them a write
    // each, the other all in one.
    const groups = 40;
    const Opener = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        registry: *metrics.Registry,

        fn open(self: @This(), disk: *storage.Store, store: *ChunkStore, path: []const u8) !void {
            disk.* = try storage.Store.init(self.allocator, self.io, .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 4096 });
            store.* = try ChunkStore.init(self.allocator, self.io, try disk.openSpace("chunks"), groups, self.registry, try records.Resources.init(self.allocator, self.io, .{ .readers = 1 }), .{ .side = 2 });
        }
    };
    const opener: Opener = .{ .allocator = arena.allocator(), .io = io, .registry = &registry };
    const paths = [2][]const u8{ "alone/world", "together/world" };
    var disks: [2]storage.Store = undefined;
    var stores: [2]ChunkStore = undefined;
    for (&disks, &stores, paths) |*disk, *store, path| try opener.open(disk, store, path);
    defer for (&disks) |*disk| disk.deinit();
    var commits: u64 = 0;
    try std.testing.expect(stores[1].window >= groups and groups * stores[1].section_count > 192);
    // Two sections of each group, the groups side by side along x. A batch writes one of each
    // group's, so the length of the other's overlay row is the one learnt.
    const written = 2 * groups;
    const model = try arena.allocator().create([written][4096]u16);
    const sections = try arena.allocator().create([written][8193]u8);
    const outputs = try arena.allocator().create([written][8193]u8);
    var keys: [written][16]u8 = undefined;
    var writes: [written]records.Write = undefined;
    for (&keys, model, sections, &writes, 0..) |*key, *states, *section, *write, index| {
        key.* = keyFor(index % 2);
        std.mem.writeInt(i32, key[4..8], @intCast(index), .big);
        @memset(states, @intCast(index));
        section[0..3].* = .{ 0, @intCast(index), 0 };
        write.* = .{ .key = key, .value = section[0..3] };
    }
    var random: std.Random.DefaultPrng = .init(13);
    var merges: [2]usize = .{ 0, 0 };
    for (0..40) |round| {
        const batch = if (round == 0) writes[0..] else writes[0..groups];
        if (round != 0) for (batch, 0..) |*write, group| {
            const index = 2 * group + round % 2;
            const states = &model[index];
            const section = &sections[index];
            for (0..random.random().uintLessThan(usize, 24) + 1) |_| states[random.random().uintLessThan(usize, 4096)] = random.random().uintLessThan(u16, 300);
            section[0] = 1;
            for (states, 0..) |state, at| std.mem.writeInt(u16, section[1 + at * 2 ..][0..2], state, .little);
            write.* = .{ .key = &keys[index], .value = section };
        };
        for (batch) |*write| try stores[0].putBatch(write[0..1]);
        try stores[1].putBatch(batch);
        commits += 1;
        for (&disks) |*disk| try disk.waitDurable(try disk.commit(commits));
        for (&keys) |*key| {
            const group = (try ChunkStore.address(key, 2)).key;
            var tiles: [2]*const @TypeOf(stores[0].tiles[0]) = undefined;
            for (&tiles, &stores) |*tile, *store| tile.* = for (store.tiles) |*each| {
                if (each.held and std.mem.eql(u8, &each.key, &group)) break each;
            } else return error.TestUnexpectedResult;
            try std.testing.expect(tiles[0].overlays_known and tiles[1].overlays_known);
            try std.testing.expectEqual(tiles[0].stored, tiles[1].stored);
            try std.testing.expectEqual(tiles[0].overlay_sum, tiles[1].overlay_sum);
            try std.testing.expectEqualSlices(u16, tiles[0].overlay_lengths[0..8], tiles[1].overlay_lengths[0..8]);
            try std.testing.expectEqual(tiles[0].due, tiles[1].due);
        }
        // Opened again with overlay rows in place, so the next write learns their lengths.
        const reopened = round % 10 == 5;
        if (reopened) {
            commits += 1;
            for (&disks, &stores, paths) |*disk, *store, path| {
                try disk.waitDurable(try disk.commit(commits));
                disk.deinit();
                try opener.open(disk, store, path);
            }
        }
        for (&stores, &merges) |*store, *merged| {
            while (try store.merge()) merged.* += 1;
            var requests: [written]records.Get = undefined;
            var lengths: [written]?usize = undefined;
            for (&requests, &keys, outputs) |*request, *key, *output| request.* = .{ .key = key, .destination = output };
            try store.decodeBatch(&requests, &lengths);
            for (outputs, lengths, model) |output, length, states| {
                const view: chunks.View = if (length.? == 3) .{ .uniform = std.mem.readInt(u16, output[1..3], .little) } else .{ .dense = output[1..8193] };
                for (states, 0..) |state, index| try std.testing.expectEqual(state, view.get(@intCast(index)));
            }
        }
        try std.testing.expectEqual(merges[0], merges[1]);
    }
    try std.testing.expect(merges[1] > groups);
}

test "terrain reads whole ticks while the tick writes them on another thread" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var disk = try storage.Store.init(arena.allocator(), io, .{ .path = "threads/world", .io_mode = .standard, .maximum_wal_pages = 4096 });
    defer disk.deinit();
    var registry = try metrics.Registry.init(arena.allocator(), io, .{ .capacity = 32 });
    defer registry.deinit();
    var kept: Kept = undefined;
    try kept.open(arena.allocator(), &disk);
    defer kept.close();
    // Room for three groups and two sets of two, so each reader's make room for the other's.
    var store = try ChunkStore.init(arena.allocator(), io, try disk.openSpace("chunks"), 3, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
    try kept.start();
    const sections = 4;
    const rounds = 400;
    const Section = struct {
        fn keys(set: usize) [sections][16]u8 {
            var result: [sections][16]u8 = undefined;
            for (&result, 0..) |*key, index| {
                key.* = @splat(0);
                std.mem.writeInt(i32, key[4..8], @intCast(set * 4 + index), .big);
            }
            return result;
        }

        /// Uniform now and then, so a base and its overlay each outweigh the other in turn.
        fn state(round: usize, index: usize) u16 {
            return @intCast(round + if (round % 7 == 0) 0 else index * round % 5);
        }

        fn write(round: usize, output: *[8193]u8) []const u8 {
            output[0] = 1;
            for (0..4096) |index| std.mem.writeInt(u16, output[1 + index * 2 ..][0..2], state(round, index), .little);
            if (round % 7 != 0) return output;
            output[0] = 0;
            return output[0..3];
        }
    };
    const Reader = struct {
        store: *ChunkStore,
        keys: [sections][16]u8,
        written: *std.atomic.Value(usize),
        failure: ?anyerror = null,
        reads: usize = 0,

        fn run(self: *@This()) void {
            self.work() catch |err| {
                self.failure = err;
            };
        }

        fn work(self: *@This()) !void {
            var outputs: [sections][8193]u8 = undefined;
            var requests: [sections]records.Get = undefined;
            var lengths: [sections]?usize = undefined;
            for (&requests, &self.keys, &outputs) |*request, *key, *output| request.* = .{ .key = key, .destination = output };
            var last: usize = 0;
            while (last < rounds) : (self.reads += 1) {
                const written = self.written.load(.acquire);
                try self.store.decodeBatch(&requests, &lengths);
                const round = std.mem.readInt(u16, outputs[0][1..3], .little);
                // Never less than what was handed over before the read, nor than what was read.
                try std.testing.expect(round >= written and round >= last);
                last = round;
                // All the sections of one tick.
                for (outputs, lengths) |output, length| {
                    const view: chunks.View = if (length.? == 3) .{ .uniform = std.mem.readInt(u16, output[1..3], .little) } else .{ .dense = output[1..8193] };
                    for (0..4096) |index| try std.testing.expectEqual(Section.state(round, index), view.get(@intCast(index)));
                }
            }
        }
    };
    var written: std.atomic.Value(usize) = .init(0);
    var value: [8193]u8 = undefined;
    var keys: [2][sections][16]u8 = .{ Section.keys(0), Section.keys(1) };
    // The first round is there before anyone reads.
    for (&keys) |*set| for (set) |*key| try store.putBatch(&.{.{ .key = key, .value = Section.write(0, &value) }});
    var readers: [2]Reader = undefined;
    var threads: [2]std.Thread = undefined;
    for (&readers, &threads, keys) |*reader, *thread, set| {
        reader.* = .{ .store = &store, .keys = set, .written = &written };
        thread.* = try std.Thread.spawn(.{}, Reader.run, .{reader});
    }
    var failure: ?anyerror = null;
    var merges: usize = 0;
    for (1..rounds + 1) |round| {
        const bytes = Section.write(round, &value);
        for (&keys) |*set| {
            var writes: [sections]records.Write = undefined;
            for (&writes, set) |*write, *key| write.* = .{ .key = key, .value = bytes };
            store.putBatch(&writes) catch |err| {
                failure = err;
            };
        }
        written.store(round, .release);
        if (store.merge() catch false) merges += 1;
        _ = disk.commit(round) catch |err| {
            failure = err;
        };
    }
    for (&threads) |thread| thread.join();
    if (failure) |err| return err;
    for (readers) |reader| if (reader.failure) |err| return err;
    try disk.waitDurable(disk.lastCommit());
    try kept.keeper.check();
    try std.testing.expect(merges > 1 and store.loads.value() > 4);
}

test "a section no one could read is refused where it is made, and nothing is written" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var disk = try storage.Store.init(arena.allocator(), io, .{ .path = "refused/world", .io_mode = .standard, .maximum_wal_pages = 1024 });
    defer disk.deinit();
    var registry = try metrics.Registry.init(arena.allocator(), io, .{ .capacity = 32 });
    defer registry.deinit();
    var kept: Kept = undefined;
    try kept.open(arena.allocator(), &disk);
    defer kept.close();
    var store = try ChunkStore.init(arena.allocator(), io, try disk.openSpace("chunks"), 2, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
    try kept.start();
    const good = keyFor(0);
    const bad = keyFor(1);
    const long: [encoding.maximum_decoded_bytes + 1]u8 = @splat(1);
    for ([_][]const u8{ &.{ 0, 1 }, &.{ 9, 1, 0 }, &long }) |value| {
        try std.testing.expectError(error.InvalidArgument, store.putBatch(&.{ .{ .key = &good, .value = &.{ 0, 1, 0 } }, .{ .key = &bad, .value = value } }));
    }
    var output: [encoding.maximum_decoded_bytes]u8 = undefined;
    var lengths: [1]?usize = undefined;
    try store.decodeBatch(&.{.{ .key = &good, .destination = &output }}, &lengths);
    try std.testing.expectEqual(@as(?usize, null), lengths[0]);
    // The keeper goes on.
    try store.putBatch(&.{.{ .key = &good, .value = &.{ 0, 1, 0 } }});
    try disk.waitDurable(try disk.commit(1));
    try kept.keeper.check();
}

test "the last of the writes of one section in a batch stays" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var disk = try storage.Store.init(arena.allocator(), io, .{ .path = "repeated/world", .io_mode = .standard, .maximum_wal_pages = 1024 });
    defer disk.deinit();
    var registry = try metrics.Registry.init(arena.allocator(), io, .{ .capacity = 32 });
    defer registry.deinit();
    var kept: Kept = undefined;
    try kept.open(arena.allocator(), &disk);
    defer kept.close();
    var store = try ChunkStore.init(arena.allocator(), io, try disk.openSpace("chunks"), 2, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
    try kept.start();
    const key = keyFor(0);
    const Value = ?[]const u8;
    const one: Value = &.{ 0, 1, 0 };
    const two: Value = &.{ 0, 2, 0 };
    // Made, changed, changed back to its base, taken out and made again, each twice in its batch.
    for ([_][2]Value{ .{ one, two }, .{ one, two }, .{ two, one }, .{ one, null }, .{ null, two }, .{ null, null }, .{ null, one } }) |pair| {
        try store.putBatch(&.{ .{ .key = &key, .value = pair[0] }, .{ .key = &key, .value = pair[1] } });
        var output: [encoding.maximum_decoded_bytes]u8 = undefined;
        var lengths: [1]?usize = undefined;
        try store.getBatch(&.{.{ .key = &key, .destination = &output }}, &lengths);
        if (pair[1]) |last| {
            try std.testing.expectEqualSlices(u8, last, output[0 .. lengths[0] orelse return error.TestUnexpectedResult]);
        } else try std.testing.expectEqual(@as(?usize, null), lengths[0]);
    }
}

test "a group damaged on the disk stops the keeper with the reason, whoever comes to it first" {
    const allocator = std.testing.allocator;
    const Damaged = enum { page, row };
    for (std.enums.values(Damaged)) |damaged| for ([_]bool{ false, true }) |writes| {
        errdefer std.debug.print("damaged={t} found by a write={}\n", .{ damaged, writes });
        var deterministic: DeterministicIo = try .init(allocator, .{ .threads = true });
        defer deterministic.deinit();
        const io = deterministic.io();
        const key = keyFor(0);
        const other = keyFor(1);
        {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            // Folded into the database, whose pages are read only as they are needed.
            var disk = try storage.Store.init(arena.allocator(), io, .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = 1024, .checkpoint_bytes = 64 });
            defer disk.deinit();
            var registry = try metrics.Registry.init(arena.allocator(), io, .{ .capacity = 32 });
            defer registry.deinit();
            var store = try ChunkStore.init(arena.allocator(), io, try disk.openSpace("chunks"), 1, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
            try store.putBatch(&.{.{ .key = &key, .value = &.{ 0, 1, 0 } }});
            const group = (try ChunkStore.address(&key, 2)).key;
            var frame: [256]u8 = undefined;
            const length = (try store.bases.get(&group, &frame)).?;
            // A row that is whole on the disk and is no group.
            if (damaged == .row) try store.bases.put(&group, "not a group");
            try disk.waitDurable(try disk.commit(1));
            while (try disk.pollMaintenance(disk.maintenanceBudget()) != .idle or disk.end != 64) {}
            if (damaged == .page) {
                const file = try std.Io.Dir.cwd().openFile(io, "world", .{ .mode = .read_write });
                defer file.close(io);
                const bytes = try arena.allocator().alloc(u8, @intCast((try file.stat(io)).size));
                _ = try file.readPositionalAll(io, bytes, 0);
                const at = std.mem.indexOf(u8, bytes, frame[0..length]) orelse return error.TestUnexpectedResult;
                bytes[at] ^= 0xff;
                try file.writePositionalAll(io, bytes[at..][0..1], at);
            }
        }
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var damage: storage.Damage = .{};
        var disk = try storage.Store.init(arena.allocator(), io, .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = 1024, .damage = &damage });
        defer disk.deinit();
        var registry = try metrics.Registry.init(arena.allocator(), io, .{ .capacity = 32 });
        defer registry.deinit();
        var kept: Kept = undefined;
        try kept.open(arena.allocator(), &disk);
        defer kept.close();
        var store = try ChunkStore.init(arena.allocator(), io, try disk.openSpace("chunks"), 1, &registry, try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }), .{ .side = 2 });
        try kept.start();
        var output: [encoding.maximum_decoded_bytes]u8 = undefined;
        var lengths: [1]?usize = undefined;
        if (writes) {
            try store.putBatch(&.{.{ .key = &other, .value = &.{ 0, 2, 0 } }});
            const told = if (store.decodeBatch(&.{.{ .key = &other, .destination = &output }}, &lengths)) |_| return error.TestUnexpectedResult else |err| err;
            // Whoever is told only that the transaction failed asks the keeper what of.
            try std.testing.expectEqual(error.FailedTransaction, told);
            try std.testing.expectEqual(error.Corrupt, kept.keeper.causeOf(told));
        } else try std.testing.expectError(error.Corrupt, store.decodeBatch(&.{.{ .key = &key, .destination = &output }}, &lengths));
        // The keeper has the first reason, and not that something failed before.
        const commit_failure = if (disk.commit(8)) |commit| disk.waitDurable(commit) else |err| err;
        try std.testing.expectError(error.FailedTransaction, commit_failure);
        try std.testing.expectError(error.Corrupt, kept.keeper.check());
        // A checksum that failed names its file. A row does not: the server names the world's file.
        if (damaged == .page) try std.testing.expectEqualStrings("world", damage.name().?) else try std.testing.expectEqual(null, damage.name());
        // Nothing more is committed over it.
        if (disk.commit(9)) |commit| try std.testing.expectError(error.FailedTransaction, disk.waitDurable(commit)) else |err| try std.testing.expectEqual(error.FailedTransaction, err);
    };
}

test "biomes survive block overlays eviction consolidation and reopening" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = "biomes";
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 1024 };
    const key = keyFor(0);
    var section: [encoding.maximum_decoded_bytes]u8 = undefined;
    section[0] = 3;
    for (0..64) |index| std.mem.writeInt(u16, section[1 + index * 2 ..][0..2], @intCast(index), .little);
    section[encoding.biome_header_bytes] = 1;
    for (0..4096) |index| std.mem.writeInt(u16, section[encoding.biome_header_bytes + 1 + index * 2 ..][0..2], @intCast(index % 7), .little);
    {
        var disk = try storage.Store.init(allocator, io, options);
        defer disk.deinit();
        var registry = try metrics.Registry.init(allocator, io, .{ .capacity = 32 });
        defer registry.deinit();
        var store = try ChunkStore.init(allocator, io, try disk.openSpace("chunks"), 1, &registry, try records.Resources.init(allocator, io, .{ .readers = 1 }), .{ .side = 4 });
        try store.putBatch(&.{.{ .key = &key, .value = &section }});
        try disk.waitDurable(try disk.commit(1));
        std.mem.writeInt(u16, section[1..3], 41, .little);
        for (0..4096) |index| std.mem.writeInt(u16, section[encoding.biome_header_bytes + 1 + index * 2 ..][0..2], 65535, .little);
        try store.putBatch(&.{.{ .key = &key, .value = &section }});
        try std.testing.expect(try store.merge());
        try disk.waitDurable(try disk.commit(2));
    }
    var disk = try storage.Store.init(allocator, io, options);
    defer disk.deinit();
    var registry = try metrics.Registry.init(allocator, io, .{ .capacity = 32 });
    defer registry.deinit();
    var store = try ChunkStore.init(allocator, io, try disk.openSpace("chunks"), 1, &registry, try records.Resources.init(allocator, io, .{ .readers = 1 }), .{ .side = 4 });
    var output: [encoding.maximum_decoded_bytes]u8 = undefined;
    var lengths: [1]?usize = undefined;
    try store.decodeBatch(&.{.{ .key = &key, .destination = &output }}, &lengths);
    var expanded: [encoding.maximum_decoded_bytes]u8 = undefined;
    const length = lengths[0].?;
    if (length == section.len) {
        try std.testing.expectEqualSlices(u8, &section, output[0..length]);
    } else {
        @memcpy(expanded[0..encoding.biome_header_bytes], output[0..encoding.biome_header_bytes]);
        expanded[encoding.biome_header_bytes] = 1;
        for (0..4096) |index| std.mem.writeInt(u16, expanded[encoding.biome_header_bytes + 1 + index * 2 ..][0..2], std.mem.readInt(u16, output[encoding.biome_header_bytes + 1 ..][0..2], .little), .little);
        try std.testing.expectEqualSlices(u8, &section, &expanded);
    }
}

test "chunk format and persisted group size reject incompatible configuration" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = "format";
    var disk = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
    defer disk.deinit();
    const space = try disk.openSpace("chunks");
    const resources = try records.Resources.init(allocator, io, .{ .readers = 1 });
    var registry = try metrics.Registry.init(allocator, io, .{ .capacity = 32 });
    defer registry.deinit();
    var store = try ChunkStore.init(allocator, io, space, 1, &registry, resources, .{ .side = 2 });
    store.side = 4;
    try std.testing.expectError(error.UnsupportedFormat, store.open());
    store.side = 2;
    try store.open();
    const root = (try space.getRoot()).?;
    var page: storage.Page = undefined;
    try space.readPages(&.{.{ .id = root, .destination = &page }});
    @memcpy(page[0..8], "LRCHNK03");
    try space.writePages(&.{.{ .id = root, .source = &page }});
    try std.testing.expectError(error.UnsupportedFormat, store.open());
}

test "disposable projections rebuild after deletion without writing the authoritative world" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "derived";
    const properties = [_]u8{ 0, 1, 2, 1 };
    const key = chunks.encodeKey(.{ .world = 0, .x = -7, .y = -2, .z = 9 });
    const Prefix = struct {
        fn encode(value: *const encoding.Classification.Known, output: []u8) storage.Error!usize {
            output[0] = value.common;
            return 1;
        }
    };
    for (0..3) |phase| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var database = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
        defer database.deinit();
        var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
        const resources = try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 });
        var store = try ChunkStore.init(allocator, io, try database.openSpace(chunks.Chunks.id), 1, &registry, resources, .{ .side = 1 });
        const index = try store.registerClassification(allocator, &properties, 1, .{ .identity = if (phase == 2) "test:projection:2" else "test:projection:1", .maximum = 1, .prefix_bytes = 1, .encode = Prefix.encode });
        if (phase == 0) {
            try store.putBatch(&.{.{ .key = &key, .value = &.{ 0, 1, 0 } }});
            try database.waitDurable(try database.commit(1));
        }
        const before = database.wal_bytes.value();
        const commit = database.lastCommit();
        var result: encoding.Classification = undefined;
        var prepared_bytes: [1]u8 = undefined;
        var prepared: chunks.classification.Prepared = .{ .bytes = &prepared_bytes };
        const reads = [_]ChunkStore.ClassificationRead{.{ .key = &key, .result = &result, .prepared = &prepared }};
        try store.classify(&reads, index.properties, 1);
        try std.testing.expectEqualDeep(try encoding.classify(&.{ 0, 1, 0 }, &properties, 1), result.known);
        try std.testing.expectEqual(@as(usize, 1), prepared.length);
        const loaded = store.loads.value();
        try store.classify(&reads, index.properties, 1);
        try std.testing.expectEqual(loaded, store.loads.value());
        try std.testing.expectEqual(before, database.wal_bytes.value());
        try std.testing.expectEqual(commit, database.lastCommit());
        try std.testing.expectEqual(@as(u64, 1), database.lastTick());
        var root: storage.Page = undefined;
        try store.overlays.space.readPages(&.{.{ .id = (try store.overlays.space.getRoot()).?, .destination = &root }});
        try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, root[40..48], .little));
        if (phase == 0) {
            // Unlinking the open cache preserves its lifetime until the store closes.
            // The next process must rebuild from the authoritative file alone.
            try std.Io.Dir.cwd().deleteFile(io, "derived.cache");
        }
    }
}

test "cache stamps distinguish divergent writes after an interrupted tick" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "rollback-cache";
    const properties = [_]u8{ 0, 1, 2, 1 };
    const key = chunks.encodeKey(.{ .world = 0, .x = 0, .y = 0, .z = 0 });
    var abandoned: u64 = undefined;
    for (0..2) |phase| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var database = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
        defer database.deinit();
        var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
        var store = try ChunkStore.init(allocator, io, try database.openSpace(chunks.Chunks.id), 1, &registry, try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
        const index = try store.registerClassification(allocator, &properties, 1, null);
        if (phase == 0) {
            try store.putBatch(&.{.{ .key = &key, .value = &.{ 0, 0, 0 } }});
            try database.waitDurable(try database.commit(1));
        } else try std.testing.expectEqual(@as(u64, 1), database.lastTick());
        const value = [_]u8{ 0, if (phase == 0) 1 else 2, 0 };
        try store.putBatch(&.{.{ .key = &key, .value = &value }});
        var dependencies: [1]light.Dependencies = undefined;
        try store.lightDependencies(&.{.{ .column = .{ .world = 0, .x = 0, .z = 0 }, .minimum = 0, .count = 1 }}, &dependencies);
        if (phase == 0) abandoned = dependencies[0].revisions[4] else try std.testing.expect(abandoned != dependencies[0].revisions[4]);
        var result: encoding.Classification = undefined;
        const reads = [_]ChunkStore.ClassificationRead{.{ .key = &key, .result = &result }};
        try store.classify(&reads, index.properties, 1);
        try std.testing.expectEqualDeep(try encoding.classify(&value, &properties, 1), result.known);
        try store.derived.publish();
        if (phase == 1) {
            store.derived.store.failed = true;
            try store.classify(&reads, index.properties, 1);
            // The cache was emptied in place rather than switched off.
            try std.testing.expectEqual(.ready, store.derived.state.load(.acquire));
            try std.testing.expectEqual(@as(u32, 1), store.derived.generation.load(.acquire));
            try std.testing.expectEqualDeep(try encoding.classify(&value, &properties, 1), result.known);
            try database.waitDurable(try database.commit(2));
            try std.testing.expectEqual(@as(u64, 2), database.lastTick());
        }
    }
}

test "a store opens and works without a place in the cache" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "unplaced";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var database = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
    defer database.deinit();
    var registries = [_]metrics.Registry{ try .init(allocator, io, .{}), try .init(allocator, io, .{}), try .init(allocator, io, .{}) };
    var workspace = try light.Workspace.init(allocator);
    const encoded = try savedLight(&workspace, "unplaced", @splat(0));
    const column: light.Column = .{ .world = 0, .x = 3, .z = 0 };

    // A store placed while the cache had room keeps working when it fills up.
    var placed = try ChunkStore.init(allocator, io, try database.openSpace("placed"), 1, &registries[0], try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
    try std.testing.expect(!placed.derived_unplaced);
    const cache = placed.derived;
    // Every name the cache has is taken, as by stores of other scopes opened before.
    var taken: usize = 0;
    var name_buffer: [32]u8 = undefined;
    while (cache.openSpace(try std.fmt.bufPrint(&name_buffer, "other_{d}", .{taken}))) |_| taken += 1 else |err| try std.testing.expectEqual(error.NoSpace, err);
    try std.testing.expect(taken != 0);

    var late = try ChunkStore.init(allocator, io, try database.openSpace("late"), 1, &registries[1], try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
    try std.testing.expect(late.derived_unplaced);
    // It stores terrain as any store does, and derives everything else each time.
    try late.putBatch(&.{.{ .key = &chunks.encodeKey(.{ .world = 0, .x = 0, .y = 0, .z = 0 }), .value = &.{ 0, 1, 0 } }});
    try std.testing.expect(!try late.putLight(column, @splat(0), encoded));
    try expectLightFrame(&late, column, null);
    try std.testing.expect(!late.putColumnRecords(.layer, &.{column}, &.{"light"}));
    try std.testing.expect(try placed.putLight(column, @splat(0), encoded));
    try expectLightFrame(&placed, column, encoded);

    // A cache dropped for the rest of the process leaves a new store unplaced as well.
    try std.testing.expect(try cache.discard());
    var after = try ChunkStore.init(allocator, io, try database.openSpace("after"), 1, &registries[2], try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
    try std.testing.expect(after.derived_unplaced);
    try expectLightFrame(&after, column, null);
    try expectLightFrame(&placed, column, null);
}

test "a cache written under another fragment table is emptied when opened" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "table";
    const column: light.Column = .{ .world = 0, .x = 100, .z = 0 };
    for (0..3) |phase| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var database = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
        defer database.deinit();
        var registry = try metrics.Registry.init(allocator, io, .{});
        var store = try ChunkStore.init(allocator, io, try database.openSpace(chunks.Chunks.id), 1, &registry, try records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 }), .{ .side = 1 });
        var workspace = try light.Workspace.init(allocator);
        const encoded = try savedLight(&workspace, "table", @splat(0));
        switch (phase) {
            0 => {
                try std.testing.expect(try store.putLight(column, @splat(0), encoded));
                try expectLightFrame(&store, column, encoded);
                // The root page names the table its fragments were coded with, from byte 64.
                const space = store.lights.space;
                const root = (try space.getRoot()).?;
                var page: storage.Page = undefined;
                try space.readPages(&.{.{ .id = root, .destination = &page }});
                page[70] = ~page[70];
                try space.writePages(&.{.{ .id = root, .source = &page }});
                // Published, as a build of another table would have left it.
                try store.derived.publish();
            },
            1 => {
                try expectLightFrame(&store, column, null);
                // The next write empties the file in place.
                try std.testing.expect(try store.putLight(column, @splat(0), encoded));
                try std.testing.expectEqual(@as(u32, 1), store.derived.generation.load(.acquire));
                try expectLightFrame(&store, column, encoded);
            },
            else => {
                // The emptied file carries this table again, so its frames survive a reopen.
                try expectLightFrame(&store, column, encoded);
                try std.testing.expectEqual(@as(u32, 0), store.derived.generation.load(.acquire));
            },
        }
    }
}
