const vanilla_content = @import("vanilla_definitions").defaults;
const storage = @import("storage");
const persistent_records = @import("records");
const metrics = @import("metrics");
const std = @import("std");
const test_levels = @import("test_levels.zig");
const inventories = @import("inventories");
const game_data = @import("game_data");
const item_data = @import("vanilla_items").item_data;
const Items = @import("vanilla_items").items.Items;
const DeterministicIo = storage.system.DeterministicIo;

test "prepared definitions survive cache reuse and revalidate changed bytes" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var metric_registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 128 });
    defer metric_registry.deinit();
    const path = "items";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const transaction = store.transaction();
    defer transaction.fail();
    const ownership = try inventories.Inventories.init(arena.allocator(), io, .{ .format = @import("vanilla_items").item_data.format, .max_item_bytes = 1024 }, .{ .storage = try transaction.openSpace("inventory"), .record_workspaces = try persistent_records.Workspaces.init(arena.allocator(), io, .{}), .digests = try test_levels.digests(arena.allocator()) });
    const gameplay_definitions = try vanilla_content.prepare(arena.allocator());
    const items = try Items.init(arena.allocator(), .{}, .{ .definitions = gameplay_definitions.items, .inventories = ownership, .registry_identity = undefined });
    const bread: inventories.Stack = .{ .item = try items.define("minecraft:bread"), .count = 1 };
    const stone: inventories.Stack = .{ .item = try items.define("minecraft:stone"), .count = 1 };
    const apple: inventories.Stack = .{ .item = try items.define("minecraft:apple"), .count = 1 };
    for ([_]inventories.Stack{ bread, stone, apple, bread }, [_][]const u8{ "minecraft:bread", "minecraft:stone", "minecraft:apple", "minecraft:bread" }) |stack, name| {
        const prepared = try items.acquire(stack);
        try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId(name).?)), prepared.view.kind);
    }
    const tool: inventories.Stack = .{ .item = try items.define("minecraft:iron_pickaxe"), .count = 1 };
    var limits: [6]u16 = undefined;
    try items.stackLimits(&.{ apple, tool, bread, tool, stone, bread }, &limits);
    try std.testing.expectEqualSlices(u16, &.{ 64, 1, 64, 1, 64, 64 }, &limits);
    // A custom one damaged where it is kept is refused, alone or among others.
    const named: inventories.Stack = .{ .item = try item_data.define(ownership, @intCast(game_data.registry.itemId("minecraft:bread").?), &.{.{ .key = item_data.key(.max_damage), .value = &.{10} }}), .count = 1 };
    @constCast((try ownership.itemView(named.item.definition)).custom.?)[0] ^= 1;
    try std.testing.expectError(error.UnsupportedItemFormat, items.acquire(named));
    var invalid_limits: [3]u16 = undefined;
    try std.testing.expectError(error.UnsupportedItemFormat, items.stackLimits(&.{ stone, named, apple }, &invalid_limits));
}
