const std = @import("std");
const patch = @import("patch.zig");

const Section = struct {
    blocks: [4096]u16 = @splat(0),
    biomes: [64]u16 = @splat(0),

    fn equal(a: *const Section, b: *const Section) bool {
        return std.mem.eql(u16, &a.blocks, &b.blocks) and std.mem.eql(u16, &a.biomes, &b.biomes);
    }
};

test "section overlays coalesce repeated edits and select bounded encodings" {
    var bytes: [patch.maximum]u8 = undefined;
    for ([_]usize{ 0, 1, 100, 256, 257, 3839, 3840, 4096 }) |count| {
        var section: Section = .{};
        var changes: [4096]patch.Change = undefined;
        for (&changes, 0..) |*change, i| change.* = .{ .position = @intCast(i), .state = @intCast(i + 1) };
        var overlay: patch.Patch = .{};
        overlay.apply(&section.blocks, changes[0..count]);
        overlay.apply(&section.blocks, changes[0..count]);
        try std.testing.expectEqual(count, overlay.count);
        section.biomes = @splat(9);
        overlay.biomes = true;
        const encoded = try overlay.encode(&section.blocks, &section.biomes, 77, &bytes);
        try std.testing.expect(encoded.len <= patch.maximum);
        var restored: Section = .{};
        var loaded = try patch.Patch.decode(encoded, 77, &restored.blocks, &restored.biomes);
        try std.testing.expect(Section.equal(&section, &restored));
        loaded.apply(&restored.blocks, &.{.{ .position = 7, .state = 0 }});
        section.blocks[7] = 0;
        const next = try loaded.encode(&restored.blocks, &restored.biomes, 77, &bytes);
        restored = .{};
        _ = try patch.Patch.decode(next, 77, &restored.blocks, &restored.biomes);
        try std.testing.expect(Section.equal(&section, &restored));
    }
}

test "invalid or stale overlays cannot partially alter a section" {
    var section: Section = .{};
    var overlay: patch.Patch = .{};
    overlay.apply(&section.blocks, &.{ .{ .position = 0, .state = 17 }, .{ .position = 4095, .state = 31 } });
    var bytes: [patch.maximum]u8 = undefined;
    const encoded = try overlay.encode(&section.blocks, &section.biomes, 7, &bytes);
    var target: Section = .{};
    try std.testing.expectError(error.StaleBase, patch.Patch.decode(encoded, 8, &target.blocks, &target.biomes));
    for (0..encoded.len) |length| try std.testing.expectError(error.Corrupt, patch.Patch.decode(encoded[0..length], 7, &target.blocks, &target.biomes));
    bytes[16..18].* = bytes[12..14].*;
    try std.testing.expectError(error.Corrupt, patch.Patch.decode(encoded, 7, &target.blocks, &target.biomes));
    const unchanged: Section = .{};
    try std.testing.expect(Section.equal(&unchanged, &target));
}
