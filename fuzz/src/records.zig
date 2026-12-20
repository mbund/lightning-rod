const std = @import("std");
const model = @import("records_model");
const environment = @import("environment.zig");

/// The input each run draws, kept here rather than on the stack, where release builds fill it on
/// every run.
const Context = struct { input: [512]u8 = undefined };

fn fuzz(context: *Context, smith: *std.testing.Smith) !void {
    const input = &context.input;
    smith.bytesWithHash(input, 1);
    var state = try environment.Environment.init(std.hash.Wyhash.hash(0, input), input.len + 1);
    defer state.deinit();
    try model.fuzz(state.model("records"), input);
}

test "fuzz the records model" {
    var context: Context = .{};
    try std.testing.fuzz(&context, fuzz, .{ .corpus = &.{ &.{ 0, 0, 5, 4, 0, 7, 7, 63, 255, 6, 0, 0, 5, 0, 0, 2, 0, 0, 4, 0, 3, 5, 0, 0, 6, 0, 0 }, &@as([64]u8, @splat(200)) } });
}
