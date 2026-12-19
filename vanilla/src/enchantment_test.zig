const std = @import("std");
const entities = @import("entities");
const damage_fixture = @import("damage_test_fixture.zig");
const Test = damage_fixture.Test;
test "transient entity IDs survive a checkpoint without storing transient entity bodies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var context = try Test.init(arena.allocator());
    defer context.deinit();
    const bodies = context.fixture.bodies;
    const first = bodies.next_id;
    try std.testing.expectEqual(first, try bodies.reserveIds(8));
    try bodies.checkpoint(bodies.deps.storage, .tick);
    try context.store.waitDurable(try context.store.commit(1));
    // A server starting again: inputs of its own.
    var deps = bodies.deps;
    deps.inputs = try @import("test_levels.zig").inputs(arena.allocator());
    const restored = try entities.Entities.init(arena.allocator(), context.store.io, .{}, deps);
    try std.testing.expectEqual(first + 8, try restored.reserveIds(2));
    try std.testing.expectEqual(@as(usize, 0), restored.directory.count());
    const before = restored.next_id;
    try std.testing.expectError(error.IdExhausted, restored.reserveIds(std.math.maxInt(usize)));
    try std.testing.expectEqual(before, restored.next_id);
}
