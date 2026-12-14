const std = @import("std");
const Channel = @import("global_chat.zig").Channel;
const Member = @import("catalog.zig").Member;
const sessions = @import("sessions");

fn delivery(channel: *Channel, players: []const Channel.Recipient, output: *[Channel.maximum_message]u8, recipients: []sessions.Handle, lagged: []sessions.Handle) !?Channel.Delivery {
    var deliveries: [1]Channel.Delivery = undefined;
    var cursor: Channel.Cursor = .{};
    const result = channel.nextBatch(&cursor, players, &deliveries, output, recipients, lagged);
    if (result.lagged.len != 0) return error.Lagged;
    return if (result.count == 0) null else deliveries[0];
}

fn next(channel: *Channel, uuid: u128, output: *[Channel.maximum_message]u8) !?[]const u8 {
    const handle = for (channel.readers) |reader| {
        if (reader.member) |member| if (member.uuid == uuid) break reader.connection;
    } else return null;
    var recipients: [1]sessions.Handle = undefined;
    var lagged: [1]sessions.Handle = undefined;
    const received = (try delivery(channel, &.{.{ .uuid = uuid, .handle = handle }}, output, &recipients, &lagged)) orelse return null;
    return received.text;
}

fn connection(uuid: u128) sessions.Handle {
    return .{ .index = @intCast(uuid), .generation = 1 };
}

fn join(channel: *Channel, member: Member, announce: bool) !void {
    try channel.connect(member, connection(member.uuid));
    try std.testing.expect(channel.join(member.uuid, announce));
}

test "slow chat readers cannot block other players or read overwritten messages" {
    var channel: Channel = .{ .io = std.testing.io };
    var buffer: [Channel.maximum_message]u8 = undefined;
    try join(&channel, Member.named(1, "slow"), false);
    try join(&channel, Member.named(2, "fast"), false);
    for (0..Channel.capacity + 1) |_| {
        channel.post("message");
        try std.testing.expectEqualStrings("message", (try next(&channel, 2, &buffer)).?);
    }
    try std.testing.expectError(error.Lagged, next(&channel, 1, &buffer));
    try std.testing.expect(try next(&channel, 2, &buffer) == null);
    try join(&channel, Member.named(3, "late"), false);
    try std.testing.expect(try next(&channel, 3, &buffer) == null);
    channel.leave(1, connection(1));
    try std.testing.expectEqualStrings("slow left the game", (try next(&channel, 2, &buffer)).?);
    try std.testing.expectEqualStrings("slow left the game", (try next(&channel, 3, &buffer)).?);
}

test "chat presence is bounded and reload attachment is silent" {
    var channel: Channel = .{ .io = std.testing.io };
    var buffer: [Channel.maximum_message]u8 = undefined;
    for (0..channel.readers.len) |index| try join(&channel, Member.named(index + 1, "player"), false);
    try std.testing.expect(try next(&channel, 1, &buffer) == null);
    try std.testing.expectError(error.PlayerLimit, channel.connect(Member.named(1000, "extra"), connection(1000)));
    channel.leave(1, connection(1));
    try join(&channel, Member.named(1000, "extra"), true);
    try std.testing.expectEqualStrings("extra joined the game", (try next(&channel, 1000, &buffer)).?);
}
