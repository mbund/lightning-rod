const std = @import("std");
const zstandard = @import("zstandard");

test "static contexts reuse bounded memory and reject corrupt frames" {
    var encoder = try zstandard.Compressor.init(std.testing.allocator, 32768);
    defer encoder.deinit();
    var decoder = try zstandard.Decompressor.init(std.testing.allocator);
    defer decoder.deinit();
    var source: [32768]u8 = undefined;
    var random = std.Random.DefaultPrng.init(20261031);
    random.random().bytes(&source);
    const encoded = try std.testing.allocator.alloc(u8, zstandard.bound(source.len));
    defer std.testing.allocator.free(encoded);
    var restored: [32768]u8 = undefined;
    for ([_]usize{ 0, 1, 127, 128, 129, 4096, 32768 }) |length| {
        const frame = try encoder.encode(source[0..length], encoded);
        try std.testing.expectEqual(length, try zstandard.decodedBound(frame, restored.len));
        try std.testing.expectEqualSlices(u8, source[0..length], try decoder.decode(frame, &restored));
        if (length != 0) {
            try std.testing.expectError(error.BufferTooSmall, zstandard.decodedBound(frame, length - 1));
            try std.testing.expectError(error.BufferTooSmall, decoder.decode(frame, restored[0 .. length - 1]));
        }
        for (0..frame.len) |truncated| {
            if (decoder.decode(frame[0..truncated], &restored)) |_| return error.AcceptedTruncation else |_| {}
        }
        encoded[frame.len - 1] ^= 1;
        try std.testing.expectError(error.Corrupt, decoder.decode(frame, &restored));
    }
    try std.testing.expectError(error.BufferTooSmall, encoder.encode(&source, encoded[0..1]));
    const retry = try encoder.encode(&source, encoded);
    try std.testing.expectEqualSlices(u8, &source, try decoder.decode(retry, &restored));
    try std.testing.expectError(error.InvalidArgument, encoder.encode(encoded, encoded));
}
