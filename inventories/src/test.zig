const std = @import("std");
const lightning_rod = @import("lightning_rod");
const records = @import("records");
const inventories = @import("inventories");
const storage = @import("storage");
const metrics = @import("metrics");

const DeterministicIo = storage.system.DeterministicIo;

test "inventory slot blocks and large shared definitions survive reopen and reclamation" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "world";
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 1024 };
    var definition: [65536]u8 = undefined;
    for (&definition, 0..) |*byte, index| byte.* = @truncate(index *% 73);
    var item: inventories.ItemId = undefined;
    const indexes = [_]u16{ 0, 63, 64, 65535 };
    for (0..2) |round| {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
        defer registry.deinit();
        const space = try store.openSpace(inventories.Inventories.id);
        var digests: lightning_rod.Digests = .{};
        const inventory = try inventories.Inventories.init(arena.allocator(), io, .{ .cache_items = 2, .cache_slots = 2 }, .{ .metrics = &registry, .digests = &digests, .storage = space, .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}) });
        if (round == 0) {
            item = try inventory.defineItem(&.{&definition});
            const split = try inventory.defineItem(&.{ definition[0..1], &.{}, definition[1..8193], definition[8193..] });
            try std.testing.expectEqual(item, split);
            for (indexes) |index| try std.testing.expect(try inventory.set(.{ .owner = 99, .index = index }, 0, .{ .item = .{ .definition = item }, .count = 10 }));
            try inventory.checkpoint(space);
            try store.waitDurable(try store.commit(1));
            continue;
        }
        for (indexes) |index| {
            const value = try inventory.get(.{ .owner = 99, .index = index });
            try std.testing.expectEqual(@as(u16, 10), value.stack.?.count);
            try std.testing.expectEqual(item, value.stack.?.item.definition);
        }
        {
            const lease = try inventory.acquireItem(item);
            defer lease.release();
            try std.testing.expectEqualSlices(u8, &definition, lease.read());
        }
        for (indexes) |index| try std.testing.expect(try inventory.set(.{ .owner = 99, .index = index }, 1, null));
        try inventory.checkpoint(space);
        try std.testing.expectError(error.UnknownItem, inventory.acquireItem(item));
        try store.waitDurable(try store.commit(2));
        const high_water = store.metadata.pages;
        for (0..10) |cycle| {
            // Gone, an item defined again is given a new id: anything that kept the old one sees it gone.
            const recreated = try inventory.defineItem(&.{&definition});
            try std.testing.expect(recreated != item);
            item = recreated;
            const slot: inventories.Slot = .{ .owner = 100, .index = 0 };
            const previous = try inventory.get(slot);
            try std.testing.expect(try inventory.set(slot, previous.revision, .{ .item = .{ .definition = item }, .count = 1 }));
            try inventory.retainItems(&.{item});
            try std.testing.expect(try inventory.set(slot, previous.revision + 1, null));
            try inventory.checkpoint(space);
            const lease = try inventory.acquireItem(item);
            try std.testing.expectEqualSlices(u8, &definition, lease.read());
            lease.release();
            try inventory.releaseItems(&.{item});
            try inventory.checkpoint(space);
            try std.testing.expectError(error.UnknownItem, inventory.acquireItem(item));
            try store.waitDurable(try store.commit(cycle + 3));
        }
        try std.testing.expect(store.metadata.pages <= high_water + 8);
    }
}

test "a checkpoint scans retired items only after one retired, and a reopened store once" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const options: storage.Store.Options = .{ .path = "retired", .io_mode = .standard };
    var item: inventories.ItemId = undefined;
    const slot: inventories.Slot = .{ .owner = 7, .index = 0 };
    for (0..2) |round| {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
        defer registry.deinit();
        const space = try store.openSpace(inventories.Inventories.id);
        var digests: lightning_rod.Digests = .{};
        const inventory = try inventories.Inventories.init(arena.allocator(), io, .{ .cache_items = 2, .cache_slots = 2 }, .{ .metrics = &registry, .digests = &digests, .storage = space, .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}) });
        const backend = &inventory.references.backend;
        // Opened, the store may hold items retired before it stopped.
        try std.testing.expect(backend.retired_pending);
        if (round == 0) {
            item = try inventory.defineItem(&.{"kept until a checkpoint"});
            try std.testing.expect(try inventory.set(slot, 0, .{ .item = .{ .definition = item }, .count = 1 }));
            try inventory.checkpoint(space);
            try std.testing.expect(!backend.retired_pending);
            // A checkpoint with nothing retired since leaves it so.
            try inventory.checkpoint(space);
            try std.testing.expect(!backend.retired_pending);
            // Retired and written, but stopped before a checkpoint reclaims it.
            try std.testing.expect(try inventory.set(slot, 1, null));
            try inventory.cache.flush();
            try inventory.references.flush();
            try std.testing.expect(backend.retired_pending);
            try store.waitDurable(try store.commit(1));
            continue;
        }
        {
            const lease = try inventory.acquireItem(item);
            lease.release();
        }
        try inventory.checkpoint(space);
        try std.testing.expect(!backend.retired_pending);
        try std.testing.expectError(error.UnknownItem, inventory.acquireItem(item));
        try store.waitDurable(try store.commit(2));
    }
}

test "reference batches coalesce duplicates and slot swaps cancel reference changes" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "references";
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 64 });
    defer registry.deinit();
    const space = try store.openSpace(inventories.Inventories.id);
    var digests: lightning_rod.Digests = .{};
    const inventory = try inventories.Inventories.init(arena.allocator(), io, .{ .cache_slots = 2, .cache_items = 1 }, .{
        .metrics = &registry,
        .digests = &digests,
        .storage = space,
        .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}),
    });
    const first = try inventory.defineItem(&.{"first"});
    const second = try inventory.defineItem(&.{"second"});
    const before = inventory.references.metrics.batches.value();
    try inventory.retainItems(&.{ first, second, first, second, first });
    try std.testing.expectEqual(before + 1, inventory.references.metrics.batches.value());
    {
        var leases: [2]@TypeOf(inventory.references).Lease = undefined;
        var keys: [2][4]u8 = undefined;
        for (&keys, [_]inventories.ItemId{ first, second }) |*key, item| std.mem.writeInt(u32, key, item, .big);
        try inventory.references.acquireMany(&.{ &keys[0], &keys[1] }, &leases);
        defer for (leases) |lease| lease.release();
        try std.testing.expectEqual(@as(u64, 3), std.mem.readInt(u64, leases[0].read().?[0..8], .little));
        try std.testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, leases[1].read().?[0..8], .little));
    }
    const a: inventories.Slot = .{ .owner = 1, .index = 0 };
    const b: inventories.Slot = .{ .owner = 1, .index = 1 };
    try std.testing.expect(try inventory.editMany(&.{
        .{ .slot = a, .revision = 0, .stack = .{ .item = .{ .definition = first }, .count = 1 } },
        .{ .slot = b, .revision = 0, .stack = .{ .item = .{ .definition = second }, .count = 1 } },
    }));
    const before_swap = inventory.references.metrics.batches.value();
    try std.testing.expect(try inventory.editMany(&.{
        .{ .slot = a, .revision = 1, .stack = .{ .item = .{ .definition = second }, .count = 1 } },
        .{ .slot = b, .revision = 1, .stack = .{ .item = .{ .definition = first }, .count = 1 } },
    }));
    try std.testing.expectEqual(before_swap, inventory.references.metrics.batches.value());
    try inventory.releaseItems(&.{ first, second, first, second, first });
    try std.testing.expect(try inventory.editMany(&.{
        .{ .slot = a, .revision = 2, .stack = null },
        .{ .slot = b, .revision = 2, .stack = null },
    }));
    try inventory.checkpoint(space);
    try std.testing.expectError(error.UnknownItem, inventory.acquireItem(first));
    try std.testing.expectError(error.UnknownItem, inventory.acquireItem(second));
    try store.waitDurable(try store.commit(1));
}

test "slot backend scratch preserves duplicate ordering and survives reuse" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "slot-scratch";
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
    defer registry.deinit();
    var digests: lightning_rod.Digests = .{};
    const inventory = try inventories.Inventories.init(arena.allocator(), io, .{ .cache_slots = 4, .cache_items = 1 }, .{
        .metrics = &registry,
        .digests = &digests,
        .storage = try store.openSpace(inventories.Inventories.id),
        .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}),
    });
    const backend = &inventory.cache.backend;
    var keys: [4][18]u8 = undefined;
    for (&keys, [_]u16{ 0, 1, 16, 17 }) |*key, index| {
        std.mem.writeInt(u128, key[0..16], 1, .big);
        std.mem.writeInt(u16, key[16..18], index, .big);
    }
    const first: [18]u8 = @splat(1);
    const second: [18]u8 = @splat(2);
    var values: [4][18]u8 = undefined;
    var reads: [4]records.Get = undefined;
    var lengths: [4]?usize = undefined;
    for (&keys, &values, &reads) |*key, *value, *read| read.* = .{ .key = key, .destination = value };
    for (0..3) |_| {
        try backend.putBatch(&.{
            .{ .key = &keys[0], .value = &first },
            .{ .key = &keys[2], .value = &second },
            .{ .key = &keys[1], .value = &first },
            .{ .key = &keys[0], .value = &second },
        });
        try backend.getBatch(&reads, &lengths);
        try std.testing.expectEqualSlices(?usize, &.{ 18, 18, 18, null }, &lengths);
        try std.testing.expectEqualSlices(u8, &second, &values[0]);
        try std.testing.expectEqualSlices(u8, &first, &values[1]);
        try std.testing.expectEqualSlices(u8, &second, &values[2]);
        try backend.putBatch(&.{
            .{ .key = &keys[0], .value = null },
            .{ .key = &keys[1], .value = null },
            .{ .key = &keys[2], .value = null },
        });
        try backend.getBatch(&reads, &lengths);
        try std.testing.expectEqualSlices(?usize, &.{ null, null, null, null }, &lengths);
    }
}
