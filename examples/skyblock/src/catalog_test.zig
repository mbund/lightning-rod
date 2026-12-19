const std = @import("std");
const lightning_rod = @import("lightning_rod");
const DeterministicIo = lightning_rod.storage.system.DeterministicIo;
const catalog = @import("catalog.zig");
const records = lightning_rod.records;
fn join(directory: *catalog.Catalog, uuid: u128, name: []const u8, index: usize) !catalog.Member {
    const member = catalog.Member.named(uuid, name);
    try directory.arrive(index, member, .{ .index = @intCast(uuid), .generation = 1 });
    return member;
}

test "island and membership limits do not partially mutate state" {
    var directory: catalog.Catalog = .{ .io = std.testing.io };
    const owner = try join(&directory, 1, "owner", 0);
    const index = try directory.create(owner);
    for (2..catalog.maximum_members + 1) |uuid| {
        const member = try join(&directory, uuid, "member", 0);
        try directory.invite(owner.uuid, member.uuid);
        try directory.accept(member, owner.uuid);
    }
    const extra = try join(&directory, 10, "extra", 0);
    try std.testing.expectError(error.IslandFull, directory.invite(owner.uuid, extra.uuid));
    try std.testing.expectEqual(@as(usize, catalog.maximum_members), directory.snapshot(index).count);
    for (1..catalog.maximum) |slot| {
        const member = try join(&directory, 100 + slot, "owner", 0);
        _ = try directory.create(member);
    }
    try std.testing.expectError(error.IslandLimit, directory.create(extra));
    try std.testing.expectEqual(@as(usize, 0), directory.destination(extra.uuid));
}

test "membership is atomically saved with its world and restored after reopen" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const resources = try records.Resources.init(std.testing.allocator, io, .{ .readers = 1, .writers = 1 });
    defer resources.deinit();
    const path = "world";
    var directory: catalog.Catalog = .{ .io = io };
    const alice = try join(&directory, 1, "alice", 0);
    const bob = try join(&directory, 2, "bob", 0);
    const index = try directory.create(alice);
    try directory.invite(alice.uuid, bob.uuid);
    try directory.accept(bob, alice.uuid);
    const state = directory.snapshot(index);
    {
        var store = try lightning_rod.storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
        defer store.deinit();
        try state.write(try store.openSpace(catalog.island_namespace), resources);
        try store.waitDurable(try store.commit(7));
        var uncommitted = state;
        uncommitted.count = 1;
        try uncommitted.write(try store.openSpace(catalog.island_namespace), resources);
    }
    var store = try lightning_rod.storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const restored = try catalog.State.read(try store.openSpace(catalog.island_namespace), resources);
    try std.testing.expectEqualDeep(state, restored);
    var restarted: catalog.Catalog = .{ .io = io };
    try restarted.load(index, restored);
    try std.testing.expectEqual(index, restarted.destination(bob.uuid));
    try std.testing.expectError(error.DuplicateIslandMembership, restarted.load(index + 1, restored));
    try std.testing.expectEqual(@as(usize, 0), restarted.snapshot(index + 1).count);
}
