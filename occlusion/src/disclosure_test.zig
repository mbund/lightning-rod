const std = @import("std");
const section_views = @import("lighting").section_views;
/// Row views stride by the lighting workspace's width.
const stride = section_views.side;
const geometry = @import("bounds.zig");
const production = @import("section_visibility_world.zig");
const game_data = @import("game_data");

const Fixture = struct {
    const count = 8;
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    world: production.World,
    states: []u16,
    sections: [9 * count]section_views.Section = undefined,
    disclosed: u32 = 0,
    column: production.Column = .{ .world = 3, .x = 0, .z = 0, .minimum = -4 },

    fn init(allocator: std.mem.Allocator) !*Fixture {
        const self = try allocator.create(Fixture);
        self.* = .{
            .world = try .init(allocator, .{ .columns = 9, .views = 1, .radius = 1 }),
            .states = try allocator.alloc(u16, count * 16 * stride * stride),
        };
        for (0..9) |neighbor| for (0..count) |y| {
            self.sections[neighbor * count + y] = .{ .stamp = .{}, .view = .{ .rows = self.states[(y * 16 * stride + neighbor / 3 * 16) * stride + neighbor % 3 * 16 ..] } };
        };
        return self;
    }

    fn set(self: *Fixture, point: [3]i32, state: u16) void {
        const x: usize = @intCast(point[0] + 16);
        const y: usize = @intCast(point[1] + 64);
        const z: usize = @intCast(point[2] + 16);
        self.states[(y * stride + z) * stride + x] = state;
    }

    fn fill(self: *Fixture, box: geometry.Box, state: u16) void {
        var y = box.minimum[1];
        while (y < box.maximum[1]) : (y += 1) {
            var z = box.minimum[2];
            while (z < box.maximum[2]) : (z += 1) {
                var x = box.minimum[0];
                while (x < box.maximum[0]) : (x += 1) self.set(.{ x, y, z }, state);
            }
        }
    }

    fn learn(self: *Fixture) void {
        self.world.invalidate();
        for (0..9) |neighbor| {
            var column = self.column;
            column.x += @as(i32, @intCast(neighbor % 3)) - 1;
            column.z += @as(i32, @intCast(neighbor / 3)) - 1;
            self.world.learn(column, self.sections[neighbor * count ..][0..count]);
        }
    }

    fn disclose(self: *Fixture, eye: [3]i32) !void {
        var source_storage: production.Source = undefined;
        const source = self.world.narrowSource(self.column.world, self.column.minimum, count, eye, .head, &source_storage).?;
        const view_index = @as(usize, 0);
        self.world.begin(view_index, source, self.column.minimum, count, 1);
        while (!self.world.ready(view_index)) try std.testing.expectEqual(@as(usize, 0), self.world.advance().requests.len);
        self.disclosed = self.world.mask(view_index, self.column.x, self.column.z);
    }

    fn visible(self: *const Fixture, point: [3]i32) bool {
        const section: u5 = @intCast(@divFloor(point[1], 16) - self.column.minimum);
        return self.disclosed & (@as(u32, 1) << section) != 0;
    }
};

test "section disclosure separates surface observers and sealed caves at different depths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    for ([_]u16{ Fixture.stone, @intCast(game_data.registry.block_netherrack_default_state) }) |wall| {
        @memset(fixture.states, wall);
        fixture.fill(.{ .minimum = .{ -16, 9, -16 }, .maximum = .{ 32, 64, 32 } }, 0);
        fixture.fill(.{ .minimum = .{ 2, -24, 2 }, .maximum = .{ 7, -16, 7 } }, 0);
        fixture.fill(.{ .minimum = .{ 10, -56, 10 }, .maximum = .{ 15, -48, 15 } }, 0);
        fixture.set(.{ 4, -20, 4 }, @intCast(game_data.registry.block_spawner_default_state));
        fixture.set(.{ 12, -52, 12 }, @intCast(game_data.registry.block_lava_default_state));
        fixture.learn();
        try fixture.disclose(.{ 4, 52, 4 });
        try std.testing.expect(fixture.visible(.{ 4, 8, 4 }));
        try std.testing.expect(!fixture.visible(.{ 4, -20, 4 }));
        try std.testing.expect(!fixture.visible(.{ 12, -52, 12 }));
        try fixture.disclose(.{ 3, -22, 3 });
        try std.testing.expect(fixture.visible(.{ 4, -20, 4 }));
        try std.testing.expect(fixture.visible(.{ 4, -16, 4 }));
        try std.testing.expect(!fixture.visible(.{ 12, -52, 12 }));
        try std.testing.expect(!fixture.visible(.{ 4, 52, 4 }));
    }
}
