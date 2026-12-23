const std = @import("std");
const storage = @import("storage");
const DeterministicIo = storage.system.DeterministicIo;
const SimulatedDisk = storage.system.SimulatedDisk;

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
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    var memory = storage.system.Memory.init(std.testing.allocator, io);
    defer memory.deinit();
    const allocator = memory.allocator("storage");
    const resources = try storage.Resources.init(allocator, io, .{ .cache_pages = 2, .io_mode = .standard });
    defer resources.deinit();
    var first = try storage.Store.init(allocator, io, .{ .path = "first", .io_mode = .standard, .resources = resources, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
    defer first.deinit();
    var second = try storage.Store.init(allocator, io, .{ .path = "second", .io_mode = .standard, .resources = resources, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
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

test "recreating a database changes its identity and rejects its stale WAL" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "identity";
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = path, .maximum_wal_pages = 32 };
    var original: [16]u8 = undefined;
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        original = store.metadata.identity;
        try store.waitDurable(try store.commit(1));
    }
    try std.Io.Dir.cwd().deleteFile(io, "identity");
    try std.testing.expectError(error.Corrupt, storage.Store.init(std.testing.allocator, io, options));
    try std.Io.Dir.cwd().deleteFile(io, "identity");
    try std.Io.Dir.cwd().deleteFile(io, "identity.wal");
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

test "ranged reads validate the entire page before copying into caller buffers" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = "ranges", .io_mode = .standard });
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
    const frame_size = storage.page_size + 64;
    for ([_]enum { payload, header }{ .payload, .header }) |damage| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        const path = "world";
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
        // Opening writes nothing: the incomplete transaction is cut at the first write.
        try std.testing.expectEqual(committed_end, store.end);
        try std.testing.expectEqual(committed_end + 2 * frame_size, (try store.wal.stat(io)).size);
        const space = try store.openSpace("test");
        var page: storage.Page = undefined;
        try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &page }});
        const expected: storage.Page = @splat(1);
        try std.testing.expectEqualSlices(u8, &expected, &page);
        _ = try store.commit(2);
        try std.testing.expectEqual(committed_end + frame_size, (try store.wal.stat(io)).size);
    }
}

test "transaction checksum rejects a complete stale frame from an earlier write" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "world";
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
    for ([_]enum { unfinished, torn_commit, committed }{ .unfinished, .torn_commit, .committed }) |ending| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        const path = "world";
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
            try std.testing.expectEqual(committed_end, store.end);
            try std.testing.expectEqual(full_end, (try store.wal.stat(io)).size);
            const space = try store.openSpace("test");
            var page: storage.Page = undefined;
            try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &page }});
            const original: storage.Page = @splat(17);
            try std.testing.expectEqualSlices(u8, &original, &page);
        }
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try std.testing.expectEqual(if (ending == .committed) full_end else committed_end, store.end);
        try std.testing.expectEqual(full_end, (try store.wal.stat(io)).size);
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
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "cooperative";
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
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    const resources = try storage.Resources.init(allocator, io, .{ .cache_pages = 1, .io_mode = .standard });
    defer resources.deinit();
    var store = try storage.Store.init(allocator, io, .{ .path = "shared-leases", .io_mode = .standard, .resources = resources });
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

test "maintenance preserves its committed snapshot while newer commits arrive" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = "budget", .io_mode = .standard, .maximum_wal_pages = 64, .checkpoint_bytes = 64 });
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
        gate: *SimulatedDisk.Gate,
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
    for ([_]bool{ false, true }) |rotate| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
        defer deterministic.deinit();
        const io = deterministic.io();
        const path = "paused/world";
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
        var gate: SimulatedDisk.Gate = .{ .file = store.wal, .offset = offset + 32 };
        deterministic.disk.read_gate = &gate;
        defer deterministic.disk.read_gate = null;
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

test "cache misses and read completions each notify a blocked maintenance owner" {
    const Reader = struct {
        space: storage.Space,
        id: storage.PageId,
        gate: *SimulatedDisk.Gate,
        bytes: storage.Page = undefined,
        result: storage.Error!void = {},
        fn run(self: *@This()) void {
            self.gate.thread.store(std.Thread.getCurrentId(), .release);
            self.result = self.space.readPages(&.{.{ .id = self.id, .destination = &self.bytes }});
        }
    };
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "read-notifications/world";
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 64 });
    defer store.deinit();
    const space = try store.openSpace("pages");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const bytes: storage.Page = @splat(41);
    try space.writePages(&.{.{ .id = ids[0], .source = &bytes }});
    try store.waitDurable(try store.commit(1));
    const offset = store.locations.get(@backingInt(ids[0])).?.current + 32;
    store.resources.cache_index.clearRetainingCapacity();
    const raw = std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
    try std.testing.expectEqual(.SUCCESS, std.os.linux.errno(raw));
    const wake: std.Io.File = .{ .handle = @intCast(raw), .flags = .{ .nonblocking = true } };
    defer wake.close(std.testing.io);
    var owner: storage.Maintenance = .{ .store = &store, .wake = wake.handle, .blocked = .init(true) };
    store.resources.background.store(&owner, .release);
    defer store.resources.background.store(null, .release);
    var gate: SimulatedDisk.Gate = .{ .file = store.wal, .offset = offset };
    deterministic.disk.read_gate = &gate;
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
        gate: *SimulatedDisk.Gate,
        leases: [1]storage.PageLease = undefined,
        result: storage.Error!void = {},

        fn run(self: *@This()) void {
            self.gate.thread.store(std.Thread.getCurrentId(), .release);
            self.result = self.space.borrowPages(&.{self.id}, &self.leases);
        }
    };
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "concurrent-publication/world";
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
    const offset = store.locations.get(@backingInt(ids[0])).?.current;
    var gate: SimulatedDisk.Gate = .{ .file = store.wal, .offset = offset + 32 };
    deterministic.disk.read_gate = &gate;
    defer deterministic.disk.read_gate = null;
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

test "corrupt disposable cache roots are discarded without changing the world" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "corrupt-cache";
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

test "a disposable cache written in place past its last publish, as a crash or a failed write leaves it, is replaced when opened" {
    // CI run 51410896668: a full disk failed a cache write after the root was rewritten in place
    // and before the page it named, and the next start allocated that page again under the root.
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const options: storage.Store.Options = .{ .path = "cache-ahead", .io_mode = .standard, .maximum_wal_pages = 64 };
    const page: storage.Page = @splat(7);
    {
        var owner = try storage.Store.init(std.testing.allocator, io, options);
        defer owner.deinit();
        const cache = try owner.openCache(".cache", .{});
        const space = try cache.openSpace("records");
        var ids: [1]storage.PageId = undefined;
        try space.allocatePages(&ids);
        try space.writePages(&.{.{ .id = ids[0], .source = &page }});
        try space.setRoot(ids[0]);
        try cache.publish();
        const rewritten: storage.Page = @splat(8);
        try space.writePages(&.{.{ .id = ids[0], .source = &rewritten }});
        // Closed before the publish that would vouch for it.
    }
    var owner = try storage.Store.init(std.testing.allocator, io, options);
    defer owner.deinit();
    const cache = try owner.openCache(".cache", .{});
    const space = try cache.openSpace("records");
    try std.testing.expectEqual(@as(?storage.PageId, null), try space.getRoot());
}

test "a published disposable cache opens with its pages" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const options: storage.Store.Options = .{ .path = "cache-published", .io_mode = .standard, .maximum_wal_pages = 64 };
    const page: storage.Page = @splat(7);
    var ids: [1]storage.PageId = undefined;
    {
        var owner = try storage.Store.init(std.testing.allocator, io, options);
        defer owner.deinit();
        const cache = try owner.openCache(".cache", .{});
        const space = try cache.openSpace("records");
        try space.allocatePages(&ids);
        try space.writePages(&.{.{ .id = ids[0], .source = &page }});
        try space.setRoot(ids[0]);
        try cache.publish();
        const rewritten: storage.Page = @splat(8);
        try space.writePages(&.{.{ .id = ids[0], .source = &rewritten }});
        try cache.publish();
    }
    var owner = try storage.Store.init(std.testing.allocator, io, options);
    defer owner.deinit();
    const cache = try owner.openCache(".cache", .{});
    const space = try cache.openSpace("records");
    try std.testing.expectEqual(@as(?storage.PageId, ids[0]), try space.getRoot());
    var read: storage.Page = undefined;
    try space.readPages(&.{.{ .id = ids[0], .destination = &read }});
    try std.testing.expectEqual(@as(u8, 8), read[0]);
}

/// A cache with one page of `value` under its root, published, then closed as a clean stop closes
/// it if `close`, then, if `again`, the page written again and published, as a store does after a
/// reload that did not take.
fn writeCache(io: std.Io, options: storage.Store.Options, value: u8, close: bool, again: bool) !void {
    var owner = try storage.Store.init(std.testing.allocator, io, options);
    defer owner.deinit();
    const cache = try owner.openCache(".cache", .{});
    const space = try cache.openSpace("records");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const page: storage.Page = @splat(value);
    try space.writePages(&.{.{ .id = ids[0], .source = &page }});
    try space.setRoot(ids[0]);
    try cache.publish();
    if (close) owner.closeCaches();
    if (!again) return;
    const rewritten: storage.Page = @splat(value +% 1);
    try space.writePages(&.{.{ .id = ids[0], .source = &rewritten }});
    try cache.publish();
}

/// The cache's page under its root when opened again, or null if it started cold.
fn cachedValue(io: std.Io, options: storage.Store.Options) !?u8 {
    var owner = try storage.Store.init(std.testing.allocator, io, options);
    defer owner.deinit();
    const cache = try owner.openCache(".cache", .{});
    const space = try cache.openSpace("records");
    const root = try space.getRoot() orelse return null;
    var read: storage.Page = undefined;
    try space.readPages(&.{.{ .id = root, .destination = &read }});
    return read[0];
}

test "a cache is trusted after a process ends or a clean stop, and after a power cut only if it was closed" {
    const options: storage.Store.Options = .{ .path = "cache-boots", .io_mode = .standard, .maximum_wal_pages = 64 };
    // A killed process: its writes all reached the kernel, which lives on.
    {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        try writeCache(deterministic.io(), options, 7, false, false);
        deterministic.disk.crash(.{ .mode = .persist, .power = false });
        try std.testing.expectEqual(@as(?u8, 7), try cachedValue(deterministic.io(), options));
    }
    // A clean stop, then a restart with the machine up.
    {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        try writeCache(deterministic.io(), options, 7, true, false);
        try std.testing.expectEqual(@as(?u8, 7), try cachedValue(deterministic.io(), options));
    }
    for (std.enums.values(SimulatedDisk.Mode)) |mode| {
        errdefer std.debug.print("mode={t}\n", .{mode});
        // A clean stop, then the machine rebooted, or lost power after the stop: synced, it all stayed.
        {
            var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
            defer deterministic.deinit();
            try writeCache(deterministic.io(), options, 7, true, false);
            deterministic.disk.crash(.{ .mode = mode, .seed = 1 });
            try std.testing.expectEqual(@as(?u8, 7), try cachedValue(deterministic.io(), options));
            // Only read since, it stays closed.
            deterministic.disk.crash(.{ .mode = mode, .seed = 2 });
            try std.testing.expectEqual(@as(?u8, 7), try cachedValue(deterministic.io(), options));
        }
        // A power cut or an OS crash while it ran: whatever the disk kept, it starts cold.
        {
            var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
            defer deterministic.deinit();
            try writeCache(deterministic.io(), options, 7, false, false);
            deterministic.disk.crash(.{ .mode = mode, .seed = 1 });
            try std.testing.expectEqual(@as(?u8, null), try cachedValue(deterministic.io(), options));
        }
        // Closed, then written again, then the power cut: the mark is gone before the page changed.
        {
            var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
            defer deterministic.deinit();
            try writeCache(deterministic.io(), options, 7, true, true);
            deterministic.disk.crash(.{ .mode = mode, .seed = 1 });
            try std.testing.expectEqual(@as(?u8, null), try cachedValue(deterministic.io(), options));
        }
    }
}

test "a cache page found damaged after the cache opened is corrupt and names no file, the world is not damaged" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var damage: storage.Damage = .{};
    const options: storage.Store.Options = .{ .path = "damaged-cache-page", .io_mode = .standard, .maximum_wal_pages = 64, .damage = &damage };
    const page: storage.Page = @splat(7);
    var ids: [2]storage.PageId = undefined;
    {
        var owner = try storage.Store.init(std.testing.allocator, io, options);
        defer owner.deinit();
        const cache = try owner.openCache(".cache", .{});
        const space = try cache.openSpace("records");
        try space.allocatePages(&ids);
        try space.writePages(&.{ .{ .id = ids[0], .source = &page }, .{ .id = ids[1], .source = &page } });
        try space.setRoot(ids[0]);
        try cache.publish();
        // Inside the page that is not the root: the cache opens, and the read finds it.
        try cache.store.database.writePositionalAll(io, &.{0xff}, @backingInt(ids[1]) * 4096 + 100);
    }
    var owner = try storage.Store.init(std.testing.allocator, io, options);
    defer owner.deinit();
    const cache = try owner.openCache(".cache", .{});
    const space = try cache.openSpace("records");
    var read: storage.Page = undefined;
    try space.readPages(&.{.{ .id = ids[0], .destination = &read }});
    try std.testing.expectEqualSlices(u8, &page, &read);
    try std.testing.expectError(error.Corrupt, space.readPages(&.{.{ .id = ids[1], .destination = &read }}));
    try std.testing.expectEqual(@as(?[]const u8, null), damage.name());
}

test "a damaged disposable cache is emptied in place until damage keeps recurring" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "reset-cache";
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
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, "reset-cache.cache", .{}));
    try std.testing.expect(!try cache.reset());
    try std.testing.expect(!try cache.discard());
}

test "a full disk refuses the commit that does not fit, names the file, and the store reopens at the last durable one" {
    // A quarter of a megabyte: a few ticks of new pages fill it.
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .bounds = .{ .capacity_bytes = 256 * 1024 } });
    defer deterministic.deinit();
    const io = deterministic.io();
    var damage: storage.Damage = .{};
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = "full/world", .maximum_wal_pages = 1024, .damage = &damage };
    var durable: u64 = 0;
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        const space = try store.openSpace("test");
        const refused = for (1..1024) |tick| {
            commitPages(&store, space, tick) catch |err| break err;
            durable = tick;
        } else return error.DiskNeverFilled;
        try std.testing.expectEqual(error.DiskFull, refused);
        try std.testing.expect(damage.full);
        try std.testing.expectEqualStrings("world.wal", damage.name().?);
    }
    try std.testing.expect(durable > 1);
    var store = try storage.Store.init(std.testing.allocator, io, options);
    defer store.deinit();
    try std.testing.expectEqual(durable, store.lastTick());
    const space = try store.openSpace("test");
    var page: storage.Page = undefined;
    try space.readPages(&.{.{ .id = (try space.getRoot()).?, .destination = &page }});
    const expected: storage.Page = @splat(@truncate(durable));
    try std.testing.expectEqualSlices(u8, &expected, &page);
}

test "a transaction past the WAL's pages is refused, names the WAL, and the store reopens at the last commit" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var damage: storage.Damage = .{};
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = "wal/world", .maximum_wal_pages = storage.batch_size, .damage = &damage };
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        const space = try store.openSpace("test");
        try commitPages(&store, space, 1);
        // New pages of one transaction, one at a time, until the WAL has no room for the next.
        var ids: [1]storage.PageId = undefined;
        const refused = for (0..storage.batch_size) |_| {
            space.allocatePages(&ids) catch |err| break err;
        } else return error.WalNeverFilled;
        try std.testing.expectEqual(error.NoSpace, refused);
        try std.testing.expect(damage.wal and !damage.full);
        try std.testing.expectEqualStrings("world.wal", damage.name().?);
    }
    var store = try storage.Store.init(std.testing.allocator, io, options);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 1), store.lastTick());
}

/// Four new pages, the root the first of them, committed and synced.
fn commitPages(store: *storage.Store, space: storage.Space, tick: u64) !void {
    var ids: [4]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const page: storage.Page = @splat(@truncate(tick));
    var writes: [ids.len]storage.Write = undefined;
    for (&writes, ids) |*write, id| write.* = .{ .id = id, .source = &page };
    try space.writePages(&writes);
    try space.setRoot(ids[0]);
    try store.waitDurable(try store.commit(tick));
}

test "a store opened just after its WAL was replaced makes the new WAL's name durable before any commit in it" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    // A threshold of a page, so the WAL is replaced once its commit is copied.
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = "renamed/world", .checkpoint_bytes = storage.page_size };
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try commitPages(&store, try store.openSpace("test"), 1);
        // The opening ends as the replacement is renamed, its directory not yet synced.
        for (0..4096) |_| {
            if (store.rotation_pending) break;
            _ = try store.pollMaintenance(.{ .index_entries = 64, .pages = storage.batch_size });
        } else return error.NeverRenamed;
    }
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try commitPages(&store, try store.openSpace("test"), 2);
    }
    deterministic.disk.crash(.{ .mode = .discard });
    var store = try storage.Store.init(std.testing.allocator, io, options);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 2), store.lastTick());
}

test "a page freed while maintenance reads it into the WAL replacement is read again, not taken for damage" {
    // Freeing rewrites the page's uncommitted frame in place, now the free list's. A read still in
    // flight finds that frame, not the one it was sent for.
    var exercised: usize = 0;
    for (0..8) |seed| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = seed, .faults = .{ .latency = storage.system.SimulatedDisk.latency_max } });
        defer deterministic.deinit();
        const io = deterministic.io();
        // Its own late completion is the disk's through the resources.
        const resources = try storage.Resources.init(std.testing.allocator, io, .{ .io_mode = .standard, .simulated = deterministic.disk });
        defer resources.deinit();
        var store = try storage.Store.init(std.testing.allocator, io, .{ .io_mode = .standard, .path = "freed", .resources = resources, .checkpoint_bytes = storage.page_size });
        defer store.deinit();
        const space = try store.openSpace("test");
        try commitPages(&store, space, 1);
        var freed: [1]storage.PageId = undefined;
        try space.allocatePages(&freed);
        const page: storage.Page = @splat(2);
        try space.writePages(&.{.{ .id = freed[0], .source = &page }});
        const budget: storage.MaintenanceBudget = .{ .index_entries = 64, .pages = storage.batch_size };
        for (0..4096) |_| {
            if (store.phase == .replacement_read and store.maintenance_io.remaining != 0) break;
            if (store.phase == .replacement_verify) break;
            _ = try store.pollMaintenance(budget);
        } else return error.NeverReplaced;
        if (store.phase == .replacement_read) {
            exercised += 1;
            try space.freePages(&freed);
        }
        for (0..4096) |_| {
            if (store.phase == .idle) break;
            _ = try store.pollMaintenance(budget);
        } else return error.NeverReplaced;
        try store.waitDurable(try store.commit(2));
    }
    try std.testing.expect(exercised != 0);
}

test "a checkpoint with nothing to copy is recorded, and maintenance rests once it said so" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const options: storage.Store.Options = .{ .io_mode = .standard, .path = "rested", .checkpoint_bytes = storage.page_size };
    const budget: storage.MaintenanceBudget = .{ .index_entries = 64, .pages = storage.batch_size };
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try commitPages(&store, try store.openSpace("test"), 1);
        for (0..4096) |_| {
            if (try store.pollMaintenance(budget) == .idle) break;
        } else return error.NeverRested;
    }
    // Opened again, every commit is in the database and the WAL holds only what is not committed.
    var store = try storage.Store.init(std.testing.allocator, io, options);
    defer store.deinit();
    const space = try store.openSpace("test");
    var ids: [1]storage.PageId = undefined;
    try space.allocatePages(&ids);
    const page: storage.Page = @splat(2);
    try space.writePages(&.{.{ .id = ids[0], .source = &page }});
    for (0..4096) |_| {
        if (try store.pollMaintenance(budget) == .idle) break;
    } else return error.NeverRested;
    try std.testing.expectEqual(store.saved.sequence, store.checkpointed_sequence);
    try std.testing.expectEqual(storage.MaintenanceResult.idle, try store.pollMaintenance(budget));
}
