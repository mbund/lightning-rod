const std = @import("std");
const builtin = @import("builtin");
const storage = @import("storage");
const metrics = @import("metrics");
const fault = @import("fault_disk.zig");
const testing = @import("testing.zig");

test "maintenance work limits validate before opening a database" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/maintenance", .{temporary.sub_path});
    var options: storage.Store.Options = .{
        .path = path,
        .io_mode = .standard,
        .maximum_wal_pages = 64,
        .maintenance_work = .{
            .guaranteed = .{ .operations = 2, .bytes = storage.page_size },
            .burst = .{ .operations = 3, .bytes = storage.page_size },
        },
    };
    options.maintenance_work.burst.bytes += 1;
    try std.testing.expectError(error.InvalidMaintenanceBudget, storage.Store.init(std.testing.allocator, std.testing.io, options));
    options.maintenance_work.burst.bytes -= 1;
    options.maintenance_work.guaranteed.bytes = 0;
    try std.testing.expectError(error.InvalidWorkLimits, storage.Store.init(std.testing.allocator, std.testing.io, options));
    options.maintenance_work.guaranteed.bytes = storage.page_size;
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
    defer store.deinit();
    try std.testing.expectEqual(storage.MaintenanceBudget{ .index_entries = 5, .pages = 2 }, store.maintenanceBudget());
}

test "stores retain exclusive shared buffers across native threads" {
    const Writer = struct {
        fn main(store: *storage.Store, io: std.Io, fill: u8, failure: *?anyerror) void {
            run(store, io, fill) catch |err| {
                failure.* = err;
            };
        }
        fn run(store: *storage.Store, _: std.Io, fill: u8) !void {
            const space = try store.openSpace("test");
            var ids: [1]storage.PageId = undefined;
            try space.allocatePages(&ids);
            try space.setRoot(ids[0]);
            for (1..9) |tick| {
                var page: storage.Page = @splat(fill);
                try space.writePages(&.{.{ .id = ids[0], .source = &page }});
                try store.waitDurable(try store.commit(tick));
                const deadline = std.Io.Clock.Timestamp.fromNow(store.io, .{ .clock = .awake, .raw = .fromSeconds(10) });
                while (true) {
                    const result = try store.pollMaintenance(.{ .index_entries = 1, .pages = 1 });
                    if (result == .idle) break;
                    if (std.Io.Clock.now(.awake, store.io).nanoseconds >= deadline.raw.nanoseconds) return error.MaintenanceStalled;
                    if (store.maintenance_io.active) try store.maintenance_io.wait(deadline) else std.Thread.yield() catch {};
                }
                try space.readPages(&.{.{ .id = ids[0], .destination = &page }});
                for (page) |byte| try std.testing.expectEqual(fill, byte);
            }
        }
    };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = std.testing.io;
    var memory = storage.system.Memory.init(std.testing.allocator, std.testing.io);
    defer memory.deinit();
    const allocator = memory.allocator("storage");
    const resources = try storage.Resources.init(allocator, io, .{ .cache_pages = 2 });
    defer resources.deinit();
    var paths: [2][256]u8 = undefined;
    const first_path = try std.fmt.bufPrint(&paths[0], ".zig-cache/tmp/{s}/first", .{temporary.sub_path});
    const second_path = try std.fmt.bufPrint(&paths[1], ".zig-cache/tmp/{s}/second", .{temporary.sub_path});
    var first = try storage.Store.init(allocator, io, .{ .path = first_path, .resources = resources, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
    defer first.deinit();
    var second = try storage.Store.init(allocator, io, .{ .path = second_path, .resources = resources, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
    defer second.deinit();
    memory.seal();
    var failures: [2]?anyerror = @splat(null);
    const first_thread = try std.Thread.spawn(.{}, Writer.main, .{ &first, io, 11, &failures[0] });
    const second_thread = std.Thread.spawn(.{}, Writer.main, .{ &second, io, 22, &failures[1] }) catch |err| {
        first_thread.join();
        return err;
    };
    first_thread.join();
    second_thread.join();
    for (failures) |failure| if (failure) |err| {
        std.debug.print("shared storage owner failed: {t}\n", .{err});
        return err;
    };
}

test "independent storage owners share buffers across native threads" {
    const Writer = struct {
        fn main(io: std.Io, resources: *storage.Resources, path: []const u8, fill: u8, failure: *?anyerror) void {
            run(io, resources, path, fill) catch |err| {
                failure.* = err;
            };
        }
        fn run(io: std.Io, resources: *storage.Resources, path: []const u8, fill: u8) !void {
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .resources = resources, .maximum_wal_pages = 64 });
            defer store.deinit();
            const space = try store.openSpace("test");
            var ids: [1]storage.PageId = undefined;
            try space.allocatePages(&ids);
            for (1..9) |tick| {
                var page: storage.Page = @splat(fill);
                try space.writePages(&.{.{ .id = ids[0], .source = &page }});
                try store.waitDurable(try store.commit(tick));
                try space.readPages(&.{.{ .id = ids[0], .destination = &page }});
                for (page) |byte| try std.testing.expectEqual(fill, byte);
            }
        }
    };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var paths: [2][256]u8 = undefined;
    const first_path = try std.fmt.bufPrint(&paths[0], ".zig-cache/tmp/{s}/first", .{temporary.sub_path});
    const second_path = try std.fmt.bufPrint(&paths[1], ".zig-cache/tmp/{s}/second", .{temporary.sub_path});
    const resources = try storage.Resources.init(std.testing.allocator, std.testing.io, .{ .cache_pages = 2 });
    defer resources.deinit();
    var failures: [2]?anyerror = @splat(null);
    const first_thread = try std.Thread.spawn(.{}, Writer.main, .{ std.testing.io, resources, first_path, 11, &failures[0] });
    errdefer first_thread.join();
    const second_thread = try std.Thread.spawn(.{}, Writer.main, .{ std.testing.io, resources, second_path, 22, &failures[1] });
    first_thread.join();
    second_thread.join();
    for (failures) |failure| if (failure) |err| return err;
}

test "partial storage resource initialization releases all allocations" {
    const Initialization = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const resources = try storage.Resources.init(allocator, std.testing.io, .{});
            defer resources.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Initialization.run, .{});
}

test "new database refuses unavailable secure entropy" {
    const Entropy = struct {
        fn unavailable(_: ?*anyopaque, _: []u8) std.Io.RandomSecureError!void {
            return error.EntropyUnavailable;
        }
        fn fallback(_: ?*anyopaque, _: []u8) void {
            @panic("database identities must not fall back to insecure randomness");
        }
    };
    const base = std.testing.io;
    var vtable = base.vtable.*;
    vtable.randomSecure = Entropy.unavailable;
    vtable.random = Entropy.fallback;
    const io: std.Io = .{ .userdata = base.userdata, .vtable = &vtable };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/entropy", .{temporary.sub_path});
    try std.testing.expectError(error.EntropyUnavailable, storage.Store.init(std.testing.allocator, io, .{ .path = path, .maximum_wal_pages = 32 }));
}

test "recreating a database changes its identity and rejects its stale WAL" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/identity", .{temporary.sub_path});
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = path, .maximum_wal_pages = 32 };
    var original: [16]u8 = undefined;
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        original = store.metadata.identity;
        try store.waitDurable(try store.commit(1));
    }
    try temporary.dir.deleteFile(io, "identity");
    try std.testing.expectError(error.Corrupt, storage.Store.init(std.testing.allocator, io, options));
    try temporary.dir.deleteFile(io, "identity");
    try temporary.dir.deleteFile(io, "identity.wal");
    var replacement: [16]u8 = undefined;
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        replacement = store.metadata.identity;
        try std.testing.expect(!std.mem.eql(u8, &original, &replacement));
    }
    var reopened = try storage.Store.init(std.testing.allocator, io, options);
    defer reopened.deinit();
    try std.testing.expectEqualSlices(u8, &replacement, &reopened.metadata.identity);
}

test "closing a store releases its lock despite retained asynchronous file references" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/lock", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = path, .maximum_wal_pages = 32 };
    var retained: std.Io.File = undefined;
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try store.waitDurable(try store.commit(1));
        try std.testing.expectError(error.DatabaseLocked, storage.Store.init(std.testing.allocator, io, options));

        // A duplicate retains the open file description just as an unfinished io_uring request does.
        const descriptor = std.os.linux.dup(store.database.handle);
        try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(descriptor));
        retained = .{ .handle = @intCast(descriptor), .flags = .{ .nonblocking = false } };
        errdefer retained.close(io);
        try store.maintenance_io.submit(&.{.{ .sync = store.database }});
    }
    defer retained.close(io);

    var store = try storage.Store.init(std.testing.allocator, io, options);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 1), store.lastTick());
    try std.testing.expectError(error.DatabaseLocked, storage.Store.init(std.testing.allocator, io, options));
}

test "ranged reads validate the entire page before copying into caller buffers" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/ranges", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const space = try store.openSpace("ranges");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    var page: storage.Page = undefined;
    for (&page, 0..) |*byte, i| byte.* = @truncate(i * 17);
    try space.writePages(&.{.{ .id = ids[0], .source = &page }});
    try store.waitDurable(try store.commit(1));
    var output: [17]u8 = @splat(255);
    for ([_]u16{ 0, 63, storage.page_size - output.len }) |offset| {
        try space.readPages(&.{.{ .id = ids[0], .destination = output[1..16], .offset = offset }});
        try std.testing.expectEqualSlices(u8, page[offset..][0..15], output[1..16]);
        try std.testing.expectEqual(@as(u8, 255), output[0]);
        try std.testing.expectEqual(@as(u8, 255), output[16]);
    }
    try space.readPages(&.{.{ .id = ids[0], .destination = &.{}, .offset = storage.page_size }});
    store.resources.cache_index.clearRetainingCapacity();
    const location = store.locations.get(@backingInt(ids[0])).?;
    try store.wal.writePositionalAll(io, &.{page[2000] ^ 255}, location.current + 32 + 32 + 2000);
    try std.testing.expectError(error.Corrupt, space.readPages(&.{.{ .id = ids[0], .destination = output[1..16] }}));
    try std.testing.expectEqual(@as(u8, 255), output[0]);
}

test "WAL recovery rejects damaged frames and invalid embedded block headers" {
    const io = std.testing.io;
    const frame_size = storage.page_size + 64;
    for ([_]enum { payload, header }{ .payload, .header }) |damage| {
        var temporary = try testing.directory(.{});
        defer temporary.cleanup();
        const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/world", .{temporary.sub_path});
        defer std.testing.allocator.free(path);
        const options: storage.Store.Options = .{ .io_mode = .standard, .path = path, .maximum_wal_pages = 1024 };
        var committed_end: u64 = undefined;
        var previous_hash: u64 = undefined;
        {
            var store = try storage.Store.init(std.testing.allocator, io, options);
            defer store.deinit();
            const space = try store.openSpace("test");
            var ids: [1]storage.PageId = undefined;
            try space.allocatePages(&ids);
            const original: storage.Page = @splat(1);
            try space.writePages(&.{.{ .id = ids[0], .source = &original }});
            try space.setRoot(ids[0]);
            try store.waitDurable(try store.commit(1));
            committed_end = (try store.wal.stat(io)).size;
            previous_hash = store.commit_hash;
            const changed: storage.Page = @splat(2);
            try space.writePages(&.{.{ .id = ids[0], .source = &changed }});
            _ = try store.commit(2);
            try std.testing.expectEqual(committed_end + 2 * frame_size, (try store.wal.stat(io)).size);
            var frames: [2][frame_size]u8 = undefined;
            try std.testing.expectEqual(@sizeOf(@TypeOf(frames)), try store.wal.readPositionalAll(io, std.mem.asBytes(&frames), committed_end));
            switch (damage) {
                .payload => frames[0][64] ^= 255,
                .header => {
                    frames[0][32] ^= 255;
                    // Keep both outer checksums valid to exercise the embedded header check.
                    @memset(frames[0][16..24], 0);
                    std.mem.writeInt(u64, frames[0][16..24], std.hash.Wyhash.hash(0x4c52504147455231, &frames[0]), .little);
                    var digest = std.hash.Wyhash.init(0x4c52504147455231);
                    var previous: [8]u8 = undefined;
                    std.mem.writeInt(u64, &previous, previous_hash, .little);
                    digest.update(&previous);
                    digest.update(frames[0][16..24]);
                    std.mem.writeInt(u64, frames[1][24..32], digest.final(), .little);
                    @memset(frames[1][16..24], 0);
                    std.mem.writeInt(u64, frames[1][16..24], std.hash.Wyhash.hash(0x4c52504147455231, &frames[1]), .little);
                },
            }
            try store.wal.writePositionalAll(io, std.mem.asBytes(&frames), committed_end);
        }
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try std.testing.expectEqual(@as(u64, 1), store.lastTick());
        try std.testing.expectEqual(committed_end, (try store.wal.stat(io)).size);
        const space = try store.openSpace("test");
        var page: storage.Page = undefined;
        try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &page }});
        const expected: storage.Page = @splat(1);
        try std.testing.expectEqualSlices(u8, &expected, &page);
    }
}

test "transaction checksum rejects a complete stale frame from an earlier write" {
    const io = std.testing.io;
    var temporary = try testing.directory(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/world", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = path, .maximum_wal_pages = 128 };
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        const space = try store.openSpace("test");
        var ids: [2]storage.PageId = undefined;
        try space.allocatePages(&ids);
        const original: storage.Page = @splat(1);
        try space.writePages(&.{ .{ .id = ids[0], .source = &original }, .{ .id = ids[1], .source = &original } });
        try space.setRoot(ids[0]);
        try store.waitDurable(try store.commit(1));
        const offset = store.end;
        const transient: storage.Page = @splat(2);
        try space.writePages(&.{ .{ .id = ids[0], .source = &transient }, .{ .id = ids[1], .source = &transient } });
        var stale: [storage.page_size + 64]u8 = undefined;
        try std.testing.expectEqual(stale.len, try store.wal.readPositionalAll(io, &stale, offset));
        const final: storage.Page = @splat(3);
        try space.writePages(&.{ .{ .id = ids[0], .source = &final }, .{ .id = ids[1], .source = &final } });
        _ = try store.commit(2);
        try store.wal.writePositionalAll(io, &stale, offset);
    }
    var store = try storage.Store.init(std.testing.allocator, io, options);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 1), store.lastTick());
    const space = try store.openSpace("test");
    const root = (try space.getRoot()).?;
    var pages: [2]storage.Page = undefined;
    try space.readPages(&.{ .{ .id = root, .destination = &pages[0] }, .{ .id = @fromBackingInt(@intCast(@backingInt(root) + 1)), .destination = &pages[1] } });
    const expected: storage.Page = @splat(1);
    for (&pages) |*page| try std.testing.expectEqualSlices(u8, &expected, page);
}

test "recovery applies capacity limits only after validating the transaction commit" {
    const io = std.testing.io;
    for ([_]enum { unfinished, torn_commit, committed }{ .unfinished, .torn_commit, .committed }) |ending| {
        var temporary = try testing.directory(.{});
        defer temporary.cleanup();
        const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/world", .{temporary.sub_path});
        defer std.testing.allocator.free(path);
        const options: storage.Store.Options = .{ .io_mode = .standard, .path = path, .maximum_wal_pages = 128 };
        var committed_end: u64 = undefined;
        var full_end: u64 = undefined;
        {
            var store = try storage.Store.init(std.testing.allocator, io, options);
            defer store.deinit();
            const space = try store.openSpace("test");
            var root: [1]storage.PageId = undefined;
            try space.allocatePages(&root);
            const original: storage.Page = @splat(17);
            try space.writePages(&.{.{ .id = root[0], .source = &original }});
            try space.setRoot(root[0]);
            try store.waitDurable(try store.commit(1));
            committed_end = store.end;

            var ids: [64]storage.PageId = undefined;
            try space.allocatePages(&ids);
            const changed: storage.Page = @splat(23);
            var writes: [ids.len]storage.Write = undefined;
            for (&writes, ids) |*write, id| write.* = .{ .id = id, .source = &changed };
            try space.writePages(&writes);
            try space.setRoot(ids[0]);
            if (ending != .unfinished) try store.waitDurable(try store.commit(2));
            if (ending == .torn_commit) try store.wal.setLength(io, store.end - 1);
            full_end = (try store.wal.stat(io)).size;
        }
        var smaller = options;
        smaller.maximum_wal_pages = 32;
        if (ending == .committed) {
            try std.testing.expectError(error.NoSpace, storage.Store.init(std.testing.allocator, io, smaller));
        } else {
            var store = try storage.Store.init(std.testing.allocator, io, smaller);
            defer store.deinit();
            try std.testing.expectEqual(@as(u64, 1), store.lastTick());
            try std.testing.expectEqual(committed_end, (try store.wal.stat(io)).size);
            const space = try store.openSpace("test");
            var page: storage.Page = undefined;
            try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &page }});
            const original: storage.Page = @splat(17);
            try std.testing.expectEqualSlices(u8, &original, &page);
        }
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try std.testing.expectEqual(if (ending == .committed) full_end else committed_end, (try store.wal.stat(io)).size);
        try std.testing.expectEqual(@as(u64, if (ending == .committed) 2 else 1), store.lastTick());
        const space = try store.openSpace("test");
        var page: storage.Page = undefined;
        try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &page }});
        const expected: storage.Page = @splat(if (ending == .committed) 23 else 17);
        try std.testing.expectEqualSlices(u8, &expected, &page);
    }
}

test "uring batches retain buffers while durability and writeback complete" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/world", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .maximum_wal_pages = 1024 });
    defer store.deinit();
    const space = try store.openSpace("test");
    var ids: [64]storage.PageId = undefined;
    try space.allocatePages(&ids);
    var pages: [64]storage.Page = undefined;
    var writes: [64]storage.Write = undefined;
    var reads: [64]storage.Read = undefined;
    for (0..12) |round| {
        for (&pages, &writes, &reads, ids, 0..) |*page, *write, *read, id, index| {
            @memset(page, @intCast(round + index));
            write.* = .{ .id = id, .source = page };
            read.* = .{ .id = id, .destination = page };
        }
        try space.writePages(&writes);
        try store.submitSync(try store.commit(round + 1));
        @memset(std.mem.asBytes(&pages), 0);
        try space.readPages(&reads);
        for (pages, 0..) |page, index| for (page) |byte| try std.testing.expectEqual(@as(u8, @intCast(round + index)), byte);
    }
    try store.waitDurable(store.lastCommit());
    try std.testing.expectEqual(@as(u64, 12), store.durableTick());
}

test "bounded maintenance preserves foreground rewrites and a durable save" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/cooperative", .{temporary.sub_path});
    defer allocator.free(path);
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = path, .maximum_wal_pages = 512, .checkpoint_bytes = 64 };
    var ids: [32]storage.PageId = undefined;
    var model: [32]u8 = @splat(1);
    {
        var store = try storage.Store.init(allocator, io, options);
        defer store.deinit();
        const space = try store.openSpace("world");
        try space.allocatePages(&ids);
        var pages: [32]storage.Page = @splat(@splat(1));
        var writes: [32]storage.Write = undefined;
        for (&writes, ids, &pages) |*write, id, *page| write.* = .{ .id = id, .source = page };
        try space.writePages(&writes);
        try store.waitDurable(try store.commit(1));
        for (&pages) |*page| @memset(page, 2);
        @memset(&model, 2);
        try space.writePages(&writes);
        for (0..128) |round| {
            const index = round % ids.len;
            const value: u8 = @intCast(round + 3);
            @memset(&pages[index], value);
            model[index] = value;
            try space.writePages(writes[index..][0..1]);
            _ = try store.pollMaintenance(.{ .index_entries = 8, .pages = 8 });
            var actual: storage.Page = undefined;
            try space.readPages(&.{.{ .id = ids[index], .destination = &actual }});
            try std.testing.expectEqualSlices(u8, &pages[index], &actual);
        }
        const commit = try store.commit(2);
        _ = try store.pollMaintenance(.{ .index_entries = 8, .pages = 8 });
        try store.waitDurable(commit);
        _ = try store.pollMaintenance(.{ .index_entries = 8, .pages = 8 });
    }
    var recovered = try storage.Store.init(allocator, io, options);
    defer recovered.deinit();
    try std.testing.expectEqual(@as(u64, 2), recovered.lastTick());
    const space = try recovered.openSpace("world");
    for (ids, model) |id, expected| {
        var actual: storage.Page = undefined;
        try space.readPages(&.{.{ .id = id, .destination = &actual }});
        for (actual) |byte| try std.testing.expectEqual(expected, byte);
    }
}

test "page leases remain valid while other threads borrow and release the same page" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/shared-leases", .{temporary.sub_path});
    const resources = try storage.Resources.init(allocator, io, .{ .cache_pages = 1 });
    defer resources.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = path, .resources = resources });
    defer store.deinit();
    const space = try store.openSpace("pages");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const page: storage.Page = @splat(37);
    try space.writePages(&.{.{ .id = ids[0], .source = &page }});
    var leases: [1]storage.PageLease = undefined;
    try space.borrowPages(&ids, &leases);
    defer storage.PageLease.releaseMany(&leases);
    const Borrower = struct {
        space: storage.Space,
        id: storage.PageId,
        start: std.Io.Event = .unset,
        result: anyerror!void = {},

        fn run(self: *@This()) void {
            self.start.waitUncancelable(std.testing.io);
            self.result = self.borrow();
        }

        fn borrow(self: *@This()) !void {
            for (0..2000) |_| {
                var borrowed: [1]storage.PageLease = undefined;
                try self.space.borrowPages(&.{self.id}, &borrowed);
                defer storage.PageLease.releaseMany(&borrowed);
                try std.testing.expect(std.mem.allEqual(u8, borrowed[0].bytes(), 37));
            }
        }
    };
    var borrower: Borrower = .{ .space = space, .id = ids[0] };
    {
        const thread = try std.Thread.spawn(.{}, Borrower.run, .{&borrower});
        defer thread.join();
        borrower.start.set(io);
        for (0..2000) |_| try std.testing.expectEqualSlices(u8, &page, leases[0].bytes());
    }
    try borrower.result;
}

test "maintenance yields on unavailable resources and unfinished I/O while foreground writes proceed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/nonblocking", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
    defer store.deinit();
    const budget: storage.MaintenanceBudget = .{ .index_entries = 1, .pages = 1 };
    {
        try std.testing.expect(store.mutex.tryLock());
        defer store.mutex.unlock(io);
        try std.testing.expectEqual(.pending, try store.pollMaintenance(budget));
    }
    {
        try std.testing.expect(store.resources.mutex.tryLock());
        defer store.resources.mutex.unlock(io);
        try std.testing.expectEqual(.pending, try store.pollMaintenance(budget));
    }
    const raw = std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC);
    try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(raw));
    const file: std.Io.File = .{ .handle = @intCast(raw), .flags = .{ .nonblocking = false } };
    defer file.close(io);
    var bytes: [8]u8 = undefined;
    try store.maintenance_io.submit(&.{.{ .read = .{ .file = file, .offset = 0, .bytes = &bytes } }});
    defer {
        const value: u64 = 1;
        _ = std.os.linux.write(file.handle, std.mem.asBytes(&value).ptr, @sizeOf(u64));
        store.maintenance_io.drain() catch {};
    }
    try std.testing.expectEqual(.pending, try store.pollMaintenance(budget));
    const space = try store.openSpace("foreground");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const expected: storage.Page = @splat(73);
    try space.writePages(&.{.{ .id = ids[0], .source = &expected }});
    try space.setRoot(ids[0]);
    try store.submitSync(try store.commit(1));
    try store.filesystem.wait(null);
    try store.progress();
    try std.testing.expectEqual(@as(u64, 1), store.durableTick());
    var actual: storage.Page = undefined;
    try space.readPages(&.{.{ .id = ids[0], .destination = &actual }});
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try std.testing.expect(store.maintenance_io.active);
    try std.testing.expectEqual(.pending, try store.pollMaintenance(budget));
}

test "maintenance preserves its committed snapshot while newer commits arrive" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/budget", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
    defer store.deinit();
    const space = try store.openSpace("test");
    var ids: [16]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const bytes: storage.Page = @splat(7);
    var writes: [16]storage.Write = undefined;
    for (ids, &writes) |id, *write| write.* = .{ .id = id, .source = &bytes };
    try space.writePages(&writes);
    try store.waitDurable(try store.commit(1));
    const budget: storage.MaintenanceBudget = .{ .index_entries = 3, .pages = 2 };
    _ = try store.pollMaintenance(budget);
    try std.testing.expectEqual(.collecting, store.phase);
    _ = try store.pollMaintenance(budget);
    try std.testing.expectEqual(@as(usize, 3), store.maintenance_at);
    try std.testing.expect(!store.maintenance_io.active);
    const changed: storage.Page = @splat(19);
    for (ids) |id| try space.writePages(&.{.{ .id = id, .source = &changed }});
    try store.waitDurable(try store.commit(2));
    while (store.phase == .collecting) {
        const before = store.maintenance_at;
        _ = try store.pollMaintenance(budget);
        try std.testing.expect(store.maintenance_at > before);
        try std.testing.expect(store.maintenance_at - before <= budget.index_entries);
    }
    try std.testing.expectEqual(@as(u64, 1), store.checkpoint_metadata.sequence);
    for (store.checkpoint_pages[0..store.checkpoint_count]) |page| {
        var block: [storage.page_size + 32]u8 = undefined;
        try std.testing.expectEqual(block.len, try store.wal.readPositionalAll(io, &block, page.offset + 32));
        try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, block[16..24], .little));
        if (page.id != 0) try std.testing.expectEqualSlices(u8, &bytes, block[32..]);
    }
    try std.testing.expectEqual(.copying, store.phase);
    _ = try store.pollMaintenance(budget);
    try std.testing.expectEqual(@as(usize, 2), store.maintenance_io.count);
    try std.testing.expect(store.maintenance_io.active);
}

test "a paused read preserves its WAL image while foreground work and rotation progress" {
    const Reader = struct {
        space: storage.Space,
        id: storage.PageId,
        gate: *fault.Disk.IoGate,
        bytes: storage.Page = undefined,
        result: storage.Error!void = {},
        fn run(self: *@This()) void {
            self.gate.thread.store(std.Thread.getCurrentId(), .release);
            self.result = self.space.readPages(&.{.{ .id = self.id, .destination = &self.bytes }});
        }
    };
    const Foreground = struct {
        space: storage.Space,
        ids: [2]storage.PageId,
        done: std.Io.Event = .unset,
        result: anyerror!void = {},
        fn run(self: *@This()) void {
            self.result = self.execute();
            self.done.set(std.testing.io);
        }
        fn execute(self: *@This()) !void {
            var actual: storage.Page = undefined;
            try self.space.readPages(&.{.{ .id = self.ids[1], .destination = &actual }});
            try std.testing.expect(std.mem.allEqual(u8, &actual, 22));
            const next: storage.Page = @splat(44);
            try self.space.writePages(&.{.{ .id = self.ids[0], .source = &next }});
            try self.space.store.submitSync(try self.space.store.commit(2));
            try self.space.readPages(&.{.{ .id = self.ids[0], .destination = &actual }});
            try std.testing.expectEqualSlices(u8, &next, &actual);
        }
    };
    const io = std.testing.io;
    for ([_]bool{ false, true }) |rotate| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/paused", .{temporary.sub_path});
        defer std.testing.allocator.free(path);
        const resources = try storage.Resources.init(std.testing.allocator, io, .{ .cache_pages = 1, .readers = 2, .io_mode = .standard });
        defer resources.deinit();
        var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .resources = resources, .io_mode = .standard, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
        defer store.deinit();
        const space = try store.openSpace("pages");
        var ids: [2]storage.PageId = undefined;
        try space.allocatePages(&ids);
        const first: storage.Page = @splat(11);
        const second: storage.Page = @splat(22);
        try space.writePages(&.{ .{ .id = ids[0], .source = &first }, .{ .id = ids[1], .source = &second } });
        try store.waitDurable(try store.commit(1));
        var disk = try fault.Disk.init(std.testing.allocator, io, &.{ store.database, store.wal }, std.math.maxInt(usize), false);
        defer disk.deinit();
        const modeled = disk.interface();
        defer disk.detach();
        store.bindIo(modeled);
        const staged: storage.Page = @splat(33);
        try space.writePages(&.{.{ .id = ids[0], .source = &staged }});
        if (rotate) {
            var steps: usize = 0;
            while (store.phase != .replacement_copy) : (steps += 1) {
                if (steps == 1024) return error.MaintenanceStalled;
                _ = try store.pollMaintenance(.{ .index_entries = 16, .pages = 16 });
            }
        }
        var warm: storage.Page = undefined;
        try space.readPages(&.{.{ .id = ids[1], .destination = &warm }});
        const offset = store.locations.get(@backingInt(ids[0])).?.current;
        var gate: fault.Disk.IoGate = .{ .file = store.wal, .offset = offset + 32 };
        disk.read_gate = &gate;
        defer disk.read_gate = null;
        var reader: Reader = .{ .space = space, .id = ids[0], .gate = &gate };
        const background = try std.Thread.spawn(.{}, Reader.run, .{&reader});
        var joined = false;
        defer if (!joined) {
            gate.release.set(io);
            background.join();
        };
        try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        try std.testing.expectEqual(@as(usize, 1), store.inflight_reads);
        if (rotate) {
            var steps: usize = 0;
            while (store.phase != .replacement_rename) : (steps += 1) {
                if (steps == 1024) return error.MaintenanceStalled;
                _ = try store.pollMaintenance(.{ .index_entries = 16, .pages = 16 });
            }
            try std.testing.expectEqual(@as(usize, 1), store.retired_reads);
            try std.testing.expectEqual(.pending, try store.pollMaintenance(.{ .index_entries = 16, .pages = 16 }));
            try std.testing.expect(store.retired_wal != null);
        }
        var foreground: Foreground = .{ .space = space, .ids = ids };
        const worker = try std.Thread.spawn(.{}, Foreground.run, .{&foreground});
        var worker_joined = false;
        defer if (!worker_joined) {
            gate.release.set(io);
            worker.join();
        };
        try foreground.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        worker.join();
        worker_joined = true;
        try foreground.result;
        if (!rotate) try std.testing.expect(store.locations.get(@backingInt(ids[0])).?.current != offset);
        if (rotate) {
            try std.testing.expectEqual(@as(u64, 1), store.durableTick());
            const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(10) });
            try std.testing.expectError(error.Timeout, store.waitDurableUntil(store.lastCommit(), deadline));
            try std.testing.expectEqual(@as(usize, 1), store.retired_reads);
            try std.testing.expectEqual(@as(u64, 1), store.durableTick());
        }
        gate.release.set(io);
        background.join();
        joined = true;
        try reader.result;
        try std.testing.expectEqualSlices(u8, &staged, &reader.bytes);
        try std.testing.expectEqual(@as(usize, 0), store.inflight_reads);
        try std.testing.expectEqual(@as(usize, 0), store.retired_reads);
        try store.waitDurable(store.lastCommit());
        try std.testing.expectEqual(@as(u64, 2), store.durableTick());
        var actual: storage.Page = undefined;
        try space.readPages(&.{.{ .id = ids[0], .destination = &actual }});
        try std.testing.expect(std.mem.allEqual(u8, &actual, 44));
    }
}

test "a paused page overwrite blocks only its cold dependents and not unrelated reads" {
    const Writer = struct {
        space: storage.Space,
        id: storage.PageId,
        gate: *fault.Disk.IoGate,
        result: storage.Error!void = {},
        fn run(self: *@This()) void {
            self.gate.thread.store(std.Thread.getCurrentId(), .release);
            const bytes: storage.Page = @splat(44);
            self.result = self.space.writePages(&.{.{ .id = self.id, .source = &bytes }});
        }
    };
    const Reader = struct {
        space: storage.Space,
        ids: []const storage.PageId,
        expected: []const u8,
        poll: ?*storage.Store = null,
        entered: std.Io.Event = .unset,
        done: std.Io.Event = .unset,
        result: anyerror!void = {},
        fn run(self: *@This()) void {
            self.entered.set(std.testing.io);
            self.result = self.execute();
            self.done.set(std.testing.io);
        }
        fn execute(self: *@This()) !void {
            for (self.ids, self.expected) |id, expected| {
                var bytes: storage.Page = undefined;
                try self.space.readPages(&.{.{ .id = id, .destination = &bytes }});
                try std.testing.expect(std.mem.allEqual(u8, &bytes, expected));
            }
            if (self.poll) |store| {
                try store.progress();
                try std.testing.expectEqual(storage.MaintenanceResult.pending, try store.pollMaintenance(.{ .index_entries = 32, .pages = 32 }));
            }
        }
    };
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/write-pipeline", .{temporary.sub_path});
    defer std.testing.allocator.free(path);
    const resources = try storage.Resources.init(std.testing.allocator, io, .{ .cache_pages = 1, .readers = 2, .io_mode = .standard });
    defer resources.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard, .resources = resources });
    defer store.deinit();
    const space = try store.openSpace("pages");
    var ids: [3]storage.PageId = undefined;
    try space.allocatePages(&ids);
    for (ids, [_]u8{ 11, 22, 55 }) |id, value| {
        const bytes: storage.Page = @splat(value);
        try space.writePages(&.{.{ .id = id, .source = &bytes }});
    }
    var warm: storage.Page = undefined;
    try space.readPages(&.{.{ .id = ids[1], .destination = &warm }});
    const offset = store.locations.get(@backingInt(ids[0])).?.current;
    var disk = try fault.Disk.init(std.testing.allocator, io, &.{ store.database, store.wal }, std.math.maxInt(usize), false);
    defer disk.deinit();
    const modeled = disk.interface();
    defer disk.detach();
    store.bindIo(modeled);
    var gate: fault.Disk.IoGate = .{ .file = store.wal, .offset = offset };
    disk.write_gate = &gate;
    var writer: Writer = .{ .space = space, .id = ids[0], .gate = &gate };
    const writing = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    defer writing.join();
    defer gate.release.set(io);
    try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var dependent: Reader = .{ .space = space, .ids = ids[0..1], .expected = &.{44} };
    const waiting = try std.Thread.spawn(.{}, Reader.run, .{&dependent});
    defer waiting.join();
    defer gate.release.set(io);
    try dependent.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var independent: Reader = .{ .space = space, .ids = ids[1..], .expected = &.{ 22, 55 }, .poll = &store };
    const reading = try std.Thread.spawn(.{}, Reader.run, .{&independent});
    defer reading.join();
    defer gate.release.set(io);
    try independent.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try independent.result;
    try std.testing.expect(!dependent.done.isSet());
    gate.release.set(io);
    try dependent.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try dependent.result;
}

test "native maintenance completes from I/O notifications without simulation polling" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/maintenance-worker", .{directory.sub_path});
    defer std.testing.allocator.free(path);
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .maximum_wal_pages = 256, .checkpoint_bytes = 64 });
    defer store.deinit();
    const space = try store.openSpace("pages");
    var ids: [64]storage.PageId = undefined;
    try space.allocatePages(&ids);
    var maintenance: storage.Maintenance = .{ .store = &store };
    try maintenance.start();
    defer maintenance.stop();
    for (1..3) |tick| {
        if (tick == 2) {
            maintenance.stop();
            try maintenance.start();
        }
        const bytes: storage.Page = @splat(@intCast(36 + tick));
        var writes: [64]storage.Write = undefined;
        for (ids, &writes) |id, *write| write.* = .{ .id = id, .source = &bytes };
        try space.writePages(&writes);
        try store.submitSync(try store.commit(tick));
        const deadline = std.Io.Clock.now(.awake, io).nanoseconds + 10 * std.time.ns_per_s;
        while (true) {
            try maintenance.check();
            const status = store.maintenanceStatus();
            if (!status.pending and @backingInt(status.checkpointed) == tick) break;
            if (std.Io.Clock.now(.awake, io).nanoseconds >= deadline) return error.MaintenanceStalled;
            std.Thread.yield() catch {};
        }
        var actual: storage.Page = undefined;
        try space.readPages(&.{.{ .id = ids[63], .destination = &actual }});
        try std.testing.expectEqualSlices(u8, &bytes, &actual);
    }
    maintenance.stop();
    const raw = std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC);
    try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(raw));
    const gate: std.Io.File = .{ .handle = @intCast(raw), .flags = .{ .nonblocking = false } };
    defer gate.close(io);
    var received: u64 = 0;
    const sent: u64 = 1;
    try store.maintenance_io.submit(&.{.{ .read = .{ .file = gate, .offset = 0, .bytes = std.mem.asBytes(&received) } }});
    defer {
        _ = std.os.linux.write(gate.handle, std.mem.asBytes(&sent).ptr, @sizeOf(u64));
        store.maintenance_io.drain() catch {};
    }
    try maintenance.start();
    maintenance.stop();
    try std.testing.expect(store.maintenance_io.active);
    try std.testing.expectEqual(@sizeOf(u64), std.os.linux.write(gate.handle, std.mem.asBytes(&sent).ptr, @sizeOf(u64)));
    try store.maintenance_io.drain();
    try std.testing.expectEqual(sent, received);
}

test "cache misses and read completions each notify a blocked maintenance owner" {
    const Reader = struct {
        space: storage.Space,
        id: storage.PageId,
        gate: *fault.Disk.IoGate,
        bytes: storage.Page = undefined,
        result: storage.Error!void = {},
        fn run(self: *@This()) void {
            self.gate.thread.store(std.Thread.getCurrentId(), .release);
            self.result = self.space.readPages(&.{.{ .id = self.id, .destination = &self.bytes }});
        }
    };
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/read-notifications", .{directory.sub_path});
    defer std.testing.allocator.free(path);
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 64 });
    defer store.deinit();
    const space = try store.openSpace("pages");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const bytes: storage.Page = @splat(41);
    try space.writePages(&.{.{ .id = ids[0], .source = &bytes }});
    try store.waitDurable(try store.commit(1));
    const offset = store.locations.get(@backingInt(ids[0])).?.current + 32;
    var disk = try fault.Disk.init(std.testing.allocator, io, &.{ store.database, store.wal }, std.math.maxInt(usize), false);
    defer disk.deinit();
    defer disk.detach();
    store.bindIo(disk.interface());
    store.resources.cache_index.clearRetainingCapacity();
    const raw = std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
    try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(raw));
    const wake: std.Io.File = .{ .handle = @intCast(raw), .flags = .{ .nonblocking = true } };
    defer wake.close(io);
    var owner: storage.Maintenance = .{ .store = &store, .wake = wake.handle, .blocked = .init(true) };
    store.resources.background.store(&owner, .release);
    defer store.resources.background.store(null, .release);
    var gate: fault.Disk.IoGate = .{ .file = store.wal, .offset = offset };
    disk.read_gate = &gate;
    var reader: Reader = .{ .space = space, .id = ids[0], .gate = &gate };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    var joined = false;
    defer if (!joined) {
        gate.release.set(io);
        thread.join();
    };
    try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var count: u64 = 0;
    try std.testing.expectEqual(@sizeOf(u64), std.os.linux.read(wake.handle, std.mem.asBytes(&count).ptr, @sizeOf(u64)));
    owner.notified.store(false, .release);
    gate.release.set(io);
    thread.join();
    joined = true;
    try reader.result;
    try std.testing.expectEqualSlices(u8, &bytes, &reader.bytes);
    try std.testing.expectEqual(@sizeOf(u64), std.os.linux.read(wake.handle, std.mem.asBytes(&count).ptr, @sizeOf(u64)));
    owner.notified.store(false, .release);
    var cached: storage.Page = undefined;
    try space.readPages(&.{.{ .id = ids[0], .destination = &cached }});
    try std.testing.expectEqualSlices(u8, &bytes, &cached);
    try std.testing.expectEqual(@sizeOf(u64), std.os.linux.read(wake.handle, std.mem.asBytes(&count).ptr, @sizeOf(u64)));
    try std.testing.expect(store.mutex.tryLock());
    store.mutex.unlock(io);
    try std.testing.expect(store.resources.mutex.tryLock());
    store.resources.mutex.unlock(io);
}

test "concurrent cache publication preserves both leases and indexes the current version" {
    const Reader = struct {
        space: storage.Space,
        id: storage.PageId,
        gate: *fault.Disk.IoGate,
        leases: [1]storage.PageLease = undefined,
        result: storage.Error!void = {},

        fn run(self: *@This()) void {
            self.gate.thread.store(std.Thread.getCurrentId(), .release);
            self.result = self.space.borrowPages(&.{self.id}, &self.leases);
        }
    };
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/concurrent-publication", .{temporary.sub_path});
    const resources = try storage.Resources.init(std.testing.allocator, io, .{ .cache_pages = 2, .readers = 2, .io_mode = .standard });
    defer resources.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .resources = resources, .io_mode = .standard, .maximum_wal_pages = 64 });
    defer store.deinit();
    const space = try store.openSpace("pages");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const first: storage.Page = @splat(17);
    try space.writePages(&.{.{ .id = ids[0], .source = &first }});
    try store.waitDurable(try store.commit(1));
    resources.cache_index.clearRetainingCapacity();
    var disk = try fault.Disk.init(std.testing.allocator, io, &.{ store.database, store.wal }, std.math.maxInt(usize), false);
    defer disk.deinit();
    store.bindIo(disk.interface());
    defer disk.detach();
    const offset = store.locations.get(@backingInt(ids[0])).?.current;
    var gate: fault.Disk.IoGate = .{ .file = store.wal, .offset = offset + 32 };
    disk.read_gate = &gate;
    defer disk.read_gate = null;
    var reader: Reader = .{ .space = space, .id = ids[0], .gate = &gate };
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    var joined = false;
    defer if (!joined) {
        gate.release.set(io);
        thread.join();
        if (reader.result) |_| storage.PageLease.releaseMany(&reader.leases) else |_| {}
    };
    try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var foreground: [1]storage.PageLease = undefined;
    try space.borrowPages(&ids, &foreground);
    defer storage.PageLease.releaseMany(&foreground);
    gate.release.set(io);
    thread.join();
    joined = true;
    try reader.result;
    defer storage.PageLease.releaseMany(&reader.leases);
    try std.testing.expect(foreground[0].index != reader.leases[0].index);
    try std.testing.expectEqualSlices(u8, &first, foreground[0].bytes());
    try std.testing.expectEqualSlices(u8, &first, reader.leases[0].bytes());
    try std.testing.expectEqual(@as(usize, 1), resources.cache_index.count());
    const second: storage.Page = @splat(29);
    try space.writePages(&.{.{ .id = ids[0], .source = &second }});
    var actual: storage.Page = undefined;
    try space.readPages(&.{.{ .id = ids[0], .destination = &actual }});
    try std.testing.expectEqualSlices(u8, &second, &actual);
    try std.testing.expectEqualSlices(u8, &first, foreground[0].bytes());
    try std.testing.expectEqualSlices(u8, &first, reader.leases[0].bytes());
}

test "disposable cache writes exceed pending capacity without a WAL or world commit" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/cache-owner", .{temporary.sub_path});
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 64 };
    for (0..2) |phase| {
        var owner = try storage.Store.init(std.testing.allocator, io, options);
        defer owner.deinit();
        const cache = try owner.openCache(".cache", .{});
        const space = try cache.openSpace("records");
        const content: storage.Page = @splat(0x73);
        if (phase == 0) {
            const commit = owner.lastCommit();
            for (0..64) |batch| {
                var ids: [storage.batch_size]storage.PageId = undefined;
                var writes: [storage.batch_size]storage.Write = undefined;
                try space.allocatePages(&ids);
                for (ids, &writes) |id, *write| write.* = .{ .id = id, .source = &content };
                try space.writePages(&writes);
                if (batch == 0) try space.setRoot(ids[0]);
                try cache.publish();
            }
            try std.testing.expectEqual(commit, owner.lastCommit());
            try std.testing.expectEqual(@as(usize, 0), cache.store.locations.count());
            try std.testing.expectEqual(@as(u64, 2049), cache.store.metadata.pages);
            const wal = temporary.dir.openFile(io, "cache-owner.cache.wal", .{});
            try std.testing.expectError(error.FileNotFound, wal);
        }
        var actual: storage.Page = undefined;
        try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &actual }});
        try std.testing.expectEqualSlices(u8, &content, &actual);
    }
}

test "corrupt disposable cache roots are discarded without changing the world" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/corrupt-cache", .{temporary.sub_path});
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 64 };
    {
        var owner = try storage.Store.init(std.testing.allocator, io, options);
        defer owner.deinit();
        try owner.waitDurable(try owner.commit(5));
        const cache = try owner.openCache(".cache", .{});
        const space = try cache.openSpace("records");
        var ids: [1]storage.PageId = undefined;
        try space.allocatePages(&ids);
        const page: storage.Page = @splat(7);
        try space.writePages(&.{.{ .id = ids[0], .source = &page }});
        try space.setRoot(ids[0]);
        try cache.publish();
        try cache.store.database.writePositionalAll(io, &.{0xff}, @backingInt(ids[0]) * 4096);
    }
    var owner = try storage.Store.init(std.testing.allocator, io, options);
    defer owner.deinit();
    const cache = try owner.openCache(".cache", .{});
    const space = try cache.openSpace("records");
    try std.testing.expectEqual(@as(?storage.PageId, null), try space.getRoot());
    try std.testing.expectEqual(@as(u64, 5), owner.lastTick());
}

test "a damaged disposable cache is emptied in place until damage keeps recurring" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/reset-cache", .{temporary.sub_path});
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 64 };
    const old: storage.Page = @splat(0x11);
    const new: storage.Page = @splat(0x22);
    var actual: storage.Page = undefined;
    {
        var owner = try storage.Store.init(std.testing.allocator, io, options);
        defer owner.deinit();
        const commit = owner.lastCommit();
        const cache = try owner.openCache(".cache", .{});
        const space = try cache.openSpace("records");
        const other = try cache.openSpace("other");
        var ids: [8]storage.PageId = undefined;
        var writes: [8]storage.Write = undefined;
        try space.allocatePages(&ids);
        for (ids, &writes) |id, *write| write.* = .{ .id = id, .source = &old };
        try space.writePages(&writes);
        try space.setRoot(ids[7]);
        try cache.publish();
        // Allocated pages that were never written must not survive either.
        var pending: [4]storage.PageId = undefined;
        try other.allocatePages(&pending);
        try std.testing.expectEqual(@as(usize, 4), cache.store.locations.count());
        const before = try space.revision();
        // A healthy cache is left alone.
        try std.testing.expect(!try cache.reset());
        cache.store.failed = true;
        try std.testing.expectError(error.FailedTransaction, space.getRoot());
        {
            const use = cache.use();
            defer use.end();
            try std.testing.expectEqual(@as(u32, 0), use.generation);
            try std.testing.expect(use.ready());
            try std.testing.expect(use.damage());
            try std.testing.expect(!use.damage());
            try std.testing.expect(!use.ready());
        }
        try std.testing.expect(try cache.reset());
        try std.testing.expect(!try cache.reset());
        const after = try space.revision();
        try std.testing.expect(!std.mem.eql(u8, &before.identity, &after.identity));
        try std.testing.expect(before.mutation != after.mutation);
        try std.testing.expectEqual(@as(?storage.PageId, null), try space.getRoot());
        try std.testing.expectEqual(@as(?storage.PageId, null), try other.getRoot());
        try std.testing.expectEqual(@as(u64, 1), cache.store.metadata.pages);
        try std.testing.expectEqual(@as(usize, 0), cache.store.locations.count());
        try std.testing.expectEqual(@as(usize, 0), cache.store.resources.cache_index.count());
        try std.testing.expectEqual(@as(u64, 4096), (try cache.store.database.stat(io)).size);
        try std.testing.expectEqual(commit, owner.lastCommit());
        {
            const use = cache.use();
            defer use.end();
            try std.testing.expectEqual(@as(u32, 1), use.generation);
            try std.testing.expect(use.ready());
        }

        // The first page ID is issued again and must not serve the page cached under it before.
        var fresh: [1]storage.PageId = undefined;
        try other.allocatePages(&fresh);
        try std.testing.expectEqual(ids[0], fresh[0]);
        try other.writePages(&.{.{ .id = fresh[0], .source = &new }});
        try other.readPages(&.{.{ .id = fresh[0], .destination = &actual }});
        try std.testing.expectEqualSlices(u8, &new, &actual);
        try other.setRoot(fresh[0]);
        try cache.publish();
    }
    var owner = try storage.Store.init(std.testing.allocator, io, options);
    defer owner.deinit();
    const cache = try owner.openCache(".cache", .{});
    const space = try cache.openSpace("records");
    const other = try cache.openSpace("other");
    try std.testing.expectEqual(@as(u64, 2), cache.store.metadata.pages);
    try std.testing.expectEqual(@as(?storage.PageId, null), try space.getRoot());
    try other.readPages(&.{.{ .id = (try other.getRoot()).?, .destination = &actual }});
    try std.testing.expectEqualSlices(u8, &new, &actual);

    // The limit counts resets within one process.
    for (0..storage.DiskCache.resets_max) |round| {
        const use = cache.use();
        try std.testing.expectEqual(@as(u32, @intCast(round)), use.generation);
        try std.testing.expect(use.damage());
        use.end();
        try std.testing.expect(try cache.reset());
    }
    const use = cache.use();
    try std.testing.expect(use.damage());
    use.end();
    try std.testing.expectError(error.RepeatedDamage, cache.reset());
    try std.testing.expectEqual(storage.DiskCache.State.discarded, cache.state.load(.acquire));
    try std.testing.expectError(error.FailedTransaction, other.getRoot());
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "reset-cache.cache", .{}));
    try std.testing.expect(!try cache.reset());
    try std.testing.expect(!try cache.discard());
}
