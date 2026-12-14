const std = @import("std");
const builtin = @import("builtin");
const backend = @import("io.zig");
const format = @import("format.zig");

test "a failed read batch retains all destinations until successful reads complete" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const file = try temporary.dir.createFile(io, "pages", .{ .read = true });
    defer file.close(io);
    var disk = try backend.Io.init(io, .uring);
    defer disk.deinit();
    const expected: [4096]u8 = @splat(37);
    try disk.write(file, &expected, 0);
    var buffers: [backend.maximum_batch][4096]u8 = @splat(@splat(255));
    var reads: [backend.maximum_batch]backend.Io.Read = undefined;
    for (&reads, &buffers, 0..) |*read, *buffer, index| read.* = .{ .file = if (index == reads.len / 2) .{ .handle = -1, .flags = .{ .nonblocking = false } } else file, .offset = 0, .bytes = buffer };
    try std.testing.expectError(error.IoFailure, disk.read(&reads));
    for (&buffers, 0..) |*buffer, index| {
        if (index == reads.len / 2) continue;
        try std.testing.expectEqualSlices(u8, &expected, buffer);
    }
}

test "split checksum validation matches contiguous pages and detects corruption in every segment" {
    var block: format.Block = undefined;
    var payload: format.Page = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index * 11);
    format.seal(&block, 17, 3, 29, &payload);
    try format.validate(&block, 17, 3);
    const saved = block;
    for ([_][2]usize{ .{ 0, 4064 }, .{ 0, 0 }, .{ 1, 1 }, .{ 31, 97 }, .{ 33, 4000 }, .{ 4064, 0 } }) |range| {
        const begin = 32 + range[0];
        const end = begin + range[1];
        try format.validateParts(block[0..begin], block[begin..end], block[end..], 17, 3);
        try std.testing.expectEqualSlices(u8, &saved, &block);
        for ([_]usize{ 0, 24, 32, 2048, 4095 }) |offset| {
            block[offset] ^= 1;
            try std.testing.expectError(error.Corrupt, format.validateParts(block[0..begin], block[begin..end], block[end..], 17, 3));
            block[offset] ^= 1;
            try std.testing.expectEqualSlices(u8, &saved, &block);
        }
    }
}
