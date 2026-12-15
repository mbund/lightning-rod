const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const chunks = @import("chunks");
const inventories = @import("inventories");
const metrics = @import("metrics");
const fault = @import("fault_disk");
const testing = @import("storage_testing");
const lightning_rod = @import("lightning_rod");
const Plugins = struct {
    world: *chunks.Chunks,
    reader: chunks.Chunks.Client,
    inventory: *inventories.Inventories,
    workspaces: *records.Workspaces,

    fn init(allocator: std.mem.Allocator, store: *storage.Store, registry: *metrics.Registry) !Plugins {
        const workspaces = try records.Workspaces.init(allocator, store.io, .{});
        const digests = try allocator.create(lightning_rod.Digests);
        digests.* = .{};
        const world = try chunks.Chunks.init(allocator, store.io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 3, .cache_groups = 1 }, .{ .metrics = registry, .storage = try store.openSpace(chunks.Chunks.id), .record_workspaces = workspaces });
        return .{
            .world = world,
            .reader = try world.client(.{ .name = "test", .sections = 2 }),
            .inventory = try inventories.Inventories.init(allocator, store.io, .{ .cache_slots = 2, .cache_items = 2 }, .{ .metrics = registry, .storage = try store.openSpace(inventories.Inventories.id), .record_workspaces = workspaces, .digests = digests }),
            .workspaces = workspaces,
        };
    }

    fn checkpoint(self: Plugins, store: *storage.Store) !void {
        try self.world.checkpoint(try store.openSpace(chunks.Chunks.id));
        try self.inventory.checkpoint(try store.openSpace(inventories.Inventories.id));
    }
};

fn section(id: usize) chunks.Section {
    return .{ .world = @intCast(id / 8), .x = @as(i32, @intCast(id % 8 / 2)) - 2, .z = @as(i32, @intCast(id % 2)) - 1, .y = -4 };
}

fn slot(id: usize) inventories.Slot {
    return .{ .owner = 100 + id / 16, .index = @intCast(if (id / 16 % 2 == 0) id % 16 else if (id % 16 == 15) 65535 else id % 16 * 4096) };
}

fn definition(tag: u32, output: []u8) []const u8 {
    const lengths = [_]usize{ 3, 519, 4064, 4065, 65536 };
    const length = lengths[tag % lengths.len];
    var random = std.Random.DefaultPrng.init(tag);
    random.random().bytes(output[0..length]);
    return output[0..length];
}

fn change(store: *storage.Store, tick: u64) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, store.io, .{ .enabled = false });
    defer registry.deinit();
    const plugins = try Plugins.init(arena.allocator(), store, &registry);
    var edits: [4096]chunks.BlockEdit = undefined;
    for (&edits, 0..) |*edit, index| edit.* = .{ .index = @intCast(index), .state = @intCast(index % (tick * 7)) };
    try plugins.world.setBlocks(section(0), &edits);
    try plugins.world.setBlocks(section(9), &edits);
    var buffer: [65536]u8 = undefined;
    const item = try plugins.inventory.defineItem(&.{definition(@intCast(tick + 2), &buffer)});
    for ([_]usize{ 0, 31 }) |id| {
        const previous = try plugins.inventory.get(slot(id));
        try std.testing.expect(try plugins.inventory.set(slot(id), previous.revision, .{ .item = .{ .definition = item }, .count = @intCast(tick) }));
    }
    try plugins.checkpoint(store);
    var value: [8]u8 = undefined;
    std.mem.writeInt(u64, &value, tick, .little);
    try records.Value.init(try store.openSpace("metadata"), plugins.workspaces.resources).write(&value);
    _ = try store.commit(tick);
}

fn scenario(store: *storage.Store, acknowledged: *u64) !void {
    try change(store, 2);
    try store.waitDurable(store.lastCommit());
    acknowledged.* = 2;
    try change(store, 3);
}

fn recovered(store: *storage.Store) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, store.io, .{ .enabled = false });
    defer registry.deinit();
    const plugins = try Plugins.init(arena.allocator(), store, &registry);
    const tick = store.lastTick();
    for ([_]usize{ 0, 9 }) |id| {
        const lease = try plugins.reader.acquire(section(id));
        defer lease.release();
        for (0..4096) |index| try std.testing.expectEqual(@as(u16, @intCast(index % (tick * 7))), lease.get(@intCast(index)));
    }
    var buffer: [65536]u8 = undefined;
    const bytes = definition(@intCast(tick + 2), &buffer);
    for ([_]usize{ 0, 31 }) |id| {
        const value = try plugins.inventory.get(slot(id));
        try std.testing.expectEqual(@as(u16, @intCast(tick)), value.stack.?.count);
        const item = try plugins.inventory.acquireItem(value.stack.?.item.definition);
        defer item.release();
        try std.testing.expectEqualSlices(u8, bytes, item.read());
    }
    var value: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 8), try records.Value.init(try store.openSpace("metadata"), plugins.workspaces.resources).read(&value));
    try std.testing.expectEqual(tick, std.mem.readInt(u64, &value, .little));
}

test "power loss cannot mix chunk inventory item and metadata versions" {
    const io = std.testing.io;
    var directory = try testing.directory(.{});
    defer directory.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/atomic", .{directory.sub_path});
    defer std.testing.allocator.free(path);
    const options: storage.Store.Options = .{ .path = path, .maximum_wal_pages = 1024, .io_mode = .standard };
    {
        var store = try storage.Store.init(std.testing.allocator, io, options);
        defer store.deinit();
        try change(&store, 1);
        try store.waitDurable(store.lastCommit());
    }
    for ([_]bool{ false, true }) |short| {
        var events: usize = 0;
        {
            var store = try storage.Store.init(std.testing.allocator, io, options);
            var disk = try fault.Disk.init(std.testing.allocator, io, &.{ store.database, store.wal }, std.math.maxInt(usize), short);
            defer disk.deinit();
            const modeled = disk.interface();
            store.io = modeled;
            store.filesystem.io = modeled;
            store.maintenance_io.io = modeled;
            var acknowledged: u64 = 1;
            try scenario(&store, &acknowledged);
            events = disk.events;
            store.deinit();
            disk.detach();
        }
        for (1..events + 1) |cut| for (std.enums.values(fault.Disk.Mode)) |mode| {
            errdefer std.debug.print("mixed power loss short={} cut={d}/{d} mode={t}\n", .{ short, cut, events, mode });
            var store = try storage.Store.init(std.testing.allocator, io, options);
            var disk = try fault.Disk.init(std.testing.allocator, io, &.{ store.database, store.wal }, cut, short);
            defer disk.deinit();
            const modeled = disk.interface();
            store.io = modeled;
            store.filesystem.io = modeled;
            store.maintenance_io.io = modeled;
            var acknowledged: u64 = 1;
            scenario(&store, &acknowledged) catch |err| switch (err) {
                error.IoFailure, error.FailedTransaction, error.NoSpace => {},
                else => return err,
            };
            store.deinit();
            disk.detach();
            disk.crash(mode);
            disk.cut = std.math.maxInt(usize);
            disk.failed = false;
            var restored = try storage.Store.init(std.testing.allocator, disk.interface(), options);
            defer {
                restored.deinit();
                disk.detach();
            }
            try std.testing.expect(restored.lastTick() >= acknowledged and restored.lastTick() <= 3);
            try recovered(&restored);
        };
        try std.testing.expect(events != 0);
    }
}
