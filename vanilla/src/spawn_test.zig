const std = @import("std");
const game_data = @import("game_data");
test "spawn collision offsets preserve vanilla float rounding and signed coordinate hashing" {
    const x = [_]i32{ 0, 1, -1, 5000 };
    const expected = [_][3]f64{
        .{ 0.016666680574417114, 0, -0.0833333283662796 },
        .{ 0.050000011920928955, 0, 0.25 },
        .{ 0.0833333432674408, 0, 0.25 },
        .{ -0.04999999701976776, 0, 0.050000011920928955 },
    };
    for (x, expected) |coordinate, value| try std.testing.expectEqual(value, game_data.physics_data.offset(coordinate, -5, 0.25, 0));
}
