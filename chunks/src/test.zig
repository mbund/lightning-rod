const storage = @import("storage");
const std = @import("std");
const chunks = @import("chunks.zig");
const metrics = @import("metrics");
const records = @import("records");

test {
    _ = @import("prepared.zig");
    _ = @import("store_test.zig");
    _ = @import("patch_test.zig");
    _ = @import("sections.zig");
}

test "simulation reads and edits progress without the attached background thread" {
    const Worker = struct {
        terrain: *chunks.Chunks,
        ready: std.Io.Event = .unset,
        stop_requested: std.Io.Event = .unset,
        io: std.Io = undefined,
        failure: ?anyerror = null,

        fn main(self: *@This()) void {
            self.execute() catch |err| {
                self.failure = err;
                self.ready.set(std.testing.io);
            };
        }
        fn execute(self: *@This()) !void {
            self.io = std.testing.io;
            self.terrain.attach();
            defer self.terrain.stop();
            self.ready.set(std.testing.io);
            self.stop_requested.waitUncancelable(self.io);
        }
        fn stop(self: *@This(), thread: std.Thread) void {
            self.stop_requested.set(self.io);
            self.terrain.ready().set(self.io);
            thread.join();
        }
    };
    const Source = struct {
        reads: std.atomic.Value(usize) = .init(0),
        destination: std.atomic.Value(usize) = .init(0),
        caller: std.Thread.Id = undefined,
        blocked: i32 = std.math.maxInt(i32),
        entered: std.Io.Event = .unset,
        release_read: std.Io.Event = .unset,
        fn read(self: *@This(), io: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests, 0..) |*request, index| {
                request.result = self.readOne(io, request.section, request.output);
                batch.complete(batch.requests[index..][0..1]);
            }
        }

        fn readOne(self: *@This(), source_io: std.Io, at: chunks.Section, destination: []u8) !usize {
            if (at.x == self.blocked) {
                self.entered.set(source_io);
                self.release_read.waitUncancelable(source_io);
            } else try std.testing.expectEqual(self.caller, std.Thread.getCurrentId());
            _ = self.reads.fetchAdd(1, .release);
            self.destination.store(@intFromPtr(destination.ptr), .release);
            return chunks.uniform(7, destination);
        }
    };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/demand", .{temporary.sub_path});
    defer allocator.free(path);
    var store = try storage.Store.init(allocator, io, .{ .path = path, .maximum_wal_pages = 256 });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(allocator, io, .{});
    defer registry.deinit();
    const space = try store.openSpace(chunks.Chunks.id);
    const terrain = try chunks.Chunks.init(arena.allocator(), io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 3, .cache_groups = 2 }, .{ .metrics = &registry, .storage = space, .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}) });
    const reader = try terrain.client(.{ .name = "test", .sections = @min(192, terrain.unbudgeted()) });
    var source: Source = .{ .caller = std.Thread.getCurrentId() };
    terrain.setSource(chunks.Source.init(&source, Source.read));
    var worker: Worker = .{ .terrain = terrain };
    const thread = try std.Thread.spawn(.{}, Worker.main, .{&worker});
    worker.ready.waitUncancelable(io);
    if (worker.failure) |err| {
        thread.join();
        return err;
    }
    defer worker.stop(thread);
    const section: chunks.Section = .{ .world = 0, .x = 3, .y = 4, .z = -2 };
    const old = try reader.acquire(section);
    try std.testing.expectEqual(source.destination.load(.acquire), @intFromPtr(old.record.bytes.?.ptr));
    try std.testing.expectEqual(@as(u16, 7), old.get(0));
    const hit = try reader.acquire(section);
    try std.testing.expectEqual(old.record.bytes.?.ptr, hit.record.bytes.?.ptr);
    hit.release();
    try std.testing.expectEqual(@as(usize, 1), source.reads.load(.acquire));
    const second = try reader.acquire(.{ .world = 0, .x = 4, .y = 4, .z = -2 });
    // Holding its whole budget, the reader may take no more.
    try std.testing.expectError(error.CacheBudgetExceeded, reader.acquire(.{ .world = 0, .x = 5, .y = 4, .z = -2 }));
    second.release();
    const third = try reader.acquire(.{ .world = 0, .x = 5, .y = 4, .z = -2 });
    try std.testing.expectEqual(@as(u16, 7), old.get(0));
    third.release();
    const Writer = struct {
        terrain: *chunks.Chunks,
        section: chunks.Section,
        entered: std.Io.Event = .unset,
        done: std.atomic.Value(bool) = .init(false),
        result: anyerror!void = {},
        fn run(self: *@This()) void {
            self.entered.set(std.testing.io);
            self.result = self.terrain.setBlocks(self.section, &.{.{ .index = 0, .state = 19 }});
            self.done.store(true, .release);
        }
    };
    var writer: Writer = .{ .terrain = terrain, .section = section };
    const writer_thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    {
        defer {
            old.release();
            writer_thread.join();
        }
        writer.entered.waitUncancelable(io);
        try std.testing.expect(!writer.done.load(.acquire));
        try std.testing.expectEqual(@as(u16, 7), old.get(0));
    }
    try writer.result;
    const updated = try reader.acquire(section);
    try std.testing.expectEqual(@as(u16, 19), updated.get(0));
    updated.release();
    try terrain.checkpoint(space);
    try store.waitDurable(try store.commit(42));
    try std.testing.expectEqual(@as(u64, 42), store.lastTick());
    try std.testing.expectEqual(@as(u64, 42), store.durableTick());
    const Reader = struct {
        reader: chunks.Chunks.Client,
        section: chunks.Section,
        done: std.Io.Event = .unset,
        result: anyerror!u16 = error.NotRead,
        fn run(self: *@This()) void {
            self.result = self.read();
            self.done.set(std.testing.io);
        }
        fn read(self: *@This()) !u16 {
            const lease = try self.reader.acquire(self.section);
            defer lease.release();
            return lease.get(0);
        }
    };
    source.blocked = 6;
    var miss: Reader = .{ .reader = reader, .section = .{ .world = 0, .x = 6, .y = 4, .z = -2 } };
    const missing_thread = try std.Thread.spawn(.{}, Reader.run, .{&miss});
    defer missing_thread.join();
    defer source.release_read.set(io);
    try source.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    var cached: Reader = .{ .reader = reader, .section = section };
    const cached_thread = try std.Thread.spawn(.{}, Reader.run, .{&cached});
    defer cached_thread.join();
    errdefer source.release_read.set(io);
    try cached.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    try std.testing.expectEqual(@as(u16, 19), try cached.result);
    source.release_read.set(io);
    try miss.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    try std.testing.expectEqual(@as(u16, 7), try miss.result);
}

test {
    _ = @import("generation.zig");
    _ = @import("topology.zig");
    _ = @import("layer.zig");
    _ = @import("occupancy.zig");
}

test "checkpoint releases its dirty snapshot across multiple batches and failures" {
    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(7, request.output);
        }
    };
    for ([_]bool{ false, true }) |fail| {
        var directory = std.testing.tmpDir(.{});
        defer directory.cleanup();
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/checkpoint", .{directory.sub_path});
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .capacity = 64 });
        defer registry.deinit();
        const space = try store.openSpace("chunks");
        const terrain = try chunks.Chunks.init(arena.allocator(), std.testing.io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 193, .cache_groups = 8 }, .{
            .storage = space,
            .metrics = &registry,
            .record_workspaces = try records.Workspaces.init(arena.allocator(), std.testing.io, .{}),
        });
        const reader = try terrain.client(.{ .name = "test", .sections = @min(192, terrain.unbudgeted()) });
        var source: Source = .{};
        terrain.setSource(chunks.Source.init(&source, Source.read));
        var sections: [193]chunks.Section = undefined;
        var leases: [193]chunks.Lease = undefined;
        for (&sections, 0..) |*section, index| section.* = .{ .world = 0, .x = @intCast(index / 24), .y = @intCast(index % 24), .z = 0 };
        // More dirty sections than one batch writes, leased in two batches as no budget holds them all.
        for ([_][2]usize{ .{ 0, 192 }, .{ 192, 193 } }) |range| {
            try reader.acquireMany(sections[range[0]..range[1]], leases[range[0]..range[1]]);
            terrain.releaseMany(leases[range[0]..range[1]]);
        }
        if (fail) {
            terrain.cache.backend.store.bases.failed = true;
            try std.testing.expectError(error.FailedTransaction, terrain.checkpoint(space));
        } else {
            try terrain.checkpoint(space);
            try std.testing.expectEqual(@as(u64, sections.len), terrain.cache.metrics.writes.value());
            try terrain.setBlock(0, .{ .x = 0, .y = 0, .z = 0 }, 3);
            try terrain.checkpoint(space);
            try std.testing.expectEqual(@as(u64, sections.len + 1), terrain.cache.metrics.writes.value());
            try std.testing.expectEqual(@as(u16, 3), try reader.getBlock(0, .{ .x = 0, .y = 0, .z = 0 }));
        }
        try std.testing.expectEqual(@as(usize, 0), terrain.cache.pinned_entries);
        try std.testing.expectEqual(@as(usize, 0), terrain.writing_count);
        try std.testing.expect(!terrain.checkpointing);
        for (terrain.writing) |writing| try std.testing.expect(!writing);
    }
}

test "a waiter is told of what is kept in and beside its columns, and of room once turned away" {
    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(1, request.output);
        }
    };
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/waiter", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .capacity = 64 });
    defer registry.deinit();
    const space = try store.openSpace("chunks");
    const terrain = try chunks.Chunks.init(arena.allocator(), std.testing.io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 16, .cache_groups = 8 }, .{
        .storage = space,
        .metrics = &registry,
        .record_workspaces = try records.Workspaces.init(arena.allocator(), std.testing.io, .{}),
    });
    const reader = try terrain.client(.{ .name = "reader", .sections = 2 });
    var source: Source = .{};
    terrain.setSource(chunks.Source.init(&source, Source.read));
    const waiter = try chunks.Waiter.init(arena.allocator(), reader);
    const waited: [1]chunks.classification.Column = .{.{ .world = 0, .x = 0, .z = 0, .minimum = 0, .count = 1 }};
    const far: chunks.Section = .{ .world = 0, .x = 3, .y = 0, .z = 0 };
    const beside: chunks.Section = .{ .world = 0, .x = 1, .y = 0, .z = 1 };
    var leases: [2]chunks.Lease = undefined;

    // Blocks generated and edited it hears nothing of. Sections written it hears of beside it, and
    // not far off.
    waiter.wait(&waited);
    try reader.acquireMany(&.{far}, leases[0..1]);
    terrain.releaseMany(leases[0..1]);
    try terrain.setBlock(0, .{ .x = 3 * 16, .y = 0, .z = 0 }, 2);
    try terrain.checkpoint(space);
    try std.testing.expect(!waiter.changed());
    try reader.acquireMany(&.{beside}, leases[0..1]);
    terrain.releaseMany(leases[0..1]);
    try terrain.setBlock(0, .{ .x = 16, .y = 0, .z = 16 }, 2);
    try std.testing.expect(!waiter.changed());
    try terrain.checkpoint(space);
    try std.testing.expect(waiter.changed());

    // Its client's sections generating far off fill its budget: a batch turned away for it hears
    // of them as they finish.
    const generating: [2]chunks.Section = .{ .{ .world = 0, .x = 10, .y = 0, .z = 0 }, .{ .world = 0, .x = 11, .y = 0, .z = 0 } };
    var ready: [1]bool = undefined;
    try reader.prepareMany(&.{.{ .sections = &generating, .leases = &leases, .priority = .{ .urgency = .occupied } }}, &ready);
    try std.testing.expect(!ready[0]);
    waiter.wait(&waited);
    const another: chunks.Section = .{ .world = 0, .x = 12, .y = 0, .z = 0 };
    try reader.prepareMany(&.{.{ .sections = &.{another}, .leases = leases[0..1], .priority = .{ .urgency = .occupied } }}, &ready);
    try std.testing.expect(!ready[0]);
    try std.testing.expect(!waiter.changed());
    while (try terrain.generation.processOne(std.testing.io)) {}
    try terrain.poll();
    try std.testing.expect(waiter.changed());
}

test "read windows release optional leases to fit their budget and ignore other clients" {
    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(@intCast(request.section.x + 7), request.output);
        }
    };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/retention", .{temporary.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = failing.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .capacity = 128 });
    defer registry.deinit();
    const terrain = try chunks.Chunks.init(allocator, std.testing.io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 5, .cache_groups = 2 }, .{
        .metrics = &registry,
        .storage = try store.openSpace(chunks.Chunks.id),
        .record_workspaces = try records.Workspaces.init(allocator, std.testing.io, .{}),
    });
    const windowed = try terrain.client(.{ .name = "window", .sections = 2 });
    const other = try terrain.client(.{ .name = "other", .sections = 2 });
    var source: Source = .{};
    terrain.setSource(chunks.Source.init(&source, Source.read));
    failing.fail_index = failing.alloc_index;
    const a: chunks.Section = .{ .world = 0, .x = 0, .y = 0, .z = 0 };
    const b: chunks.Section = .{ .world = 0, .x = 1, .y = 0, .z = 0 };
    const c: chunks.Section = .{ .world = 0, .x = 2, .y = 0, .z = 0 };
    const d: chunks.Section = .{ .world = 0, .x = 3, .y = 0, .z = 0 };
    const e: chunks.Section = .{ .world = 0, .x = 4, .y = 0, .z = 0 };
    // The window may retain more than its budget holds, and holds no more than the budget.
    var window = chunks.ReadWindow(4).init(windowed);
    defer window.deinit();
    var views: [2]chunks.View = undefined;
    try window.readMany(&.{ a, b }, &views);
    const before = terrain.cache.metrics.acquired.value();
    try window.readMany(&.{b}, views[0..1]);
    try window.readMany(&.{ a, b }, &views);
    try std.testing.expectEqual(before, terrain.cache.metrics.acquired.value());
    try std.testing.expectEqual(@as(usize, 2), window.count);

    // Another client holding the rest of the cache takes nothing from the window.
    var external: [2]chunks.Lease = undefined;
    try other.acquireMany(&.{ c, d }, &external);
    const after = terrain.cache.metrics.acquired.value();
    try window.readMany(&.{ a, b }, &views);
    try std.testing.expectEqual(after, terrain.cache.metrics.acquired.value());
    try std.testing.expectEqual(@as(usize, 4), terrain.borrowed_count);

    // A new section displaces a retained one to fit the budget, and the required view stays.
    try window.readMany(&.{ a, e }, &views);
    try std.testing.expectEqual(@as(u16, 7), views[0].get(0));
    try std.testing.expectEqual(@as(u16, 11), views[1].get(0));
    try std.testing.expectEqual(@as(usize, 2), window.count);
    try std.testing.expectEqual(@as(usize, 4), terrain.borrowed_count);
    var three: [3]chunks.View = undefined;
    try std.testing.expectError(error.WorkingSetTooLarge, window.readMany(&.{ a, b, e }, &three));
    terrain.releaseMany(&external);
    window.deinit();
    try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
}

test {
    _ = chunks.Delivery;
    _ = chunks.Light;
}

