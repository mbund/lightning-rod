//! A column's delivery bundle: its frame, kept beside the light so a delivery reads both at once.
//! The packets made from it are written as they go, so nothing derived is kept with it.

const std = @import("std");
const light = @import("light.zig");
const records = @import("records");
const assert = std.debug.assert;

pub const key_bytes = 13;

pub fn key(column: light.Column) [key_bytes]u8 {
    return column.key(.light);
}

pub const ReadBatch = struct { keys: []const [key_bytes]u8, output: *records.PackedRead, submitted: bool = false };

pub const Column = struct {
    pub const header_size = light.cache_header_bytes;
    /// The bound of a bundle, the most its frame takes.
    pub const bound = header_size + light.maximum_bytes;
    bytes: []const u8,
    frame: []const u8,
    column: light.Column,

    pub fn common(bytes: []const u8) ![]const u8 {
        if (bytes.len < header_size) return error.Corrupt;
        if (!std.mem.eql(u8, bytes[0..4], "LRC3")) return error.Outdated;
        const length = std.mem.readInt(u32, bytes[4..8], .little);
        if (length > light.maximum_bytes or length > bytes.len - header_size) return error.Corrupt;
        const frame = bytes[header_size..][0..length];
        if (std.mem.readInt(u64, bytes[28..36], .little) != frameChecksum(bytes[16..28], frame)) return error.Corrupt;
        return frame;
    }

    pub fn read(bytes: []const u8) !Column {
        const frame = try common(bytes);
        // Bundles once carried records derived for a protocol after the frame. None are made now.
        if (std.mem.readInt(u32, bytes[8..12], .little) != 0) return error.Outdated;
        const length = std.mem.readInt(u32, bytes[12..16], .little);
        if (length > bytes.len) return error.Incomplete;
        if (std.mem.readInt(u64, bytes[36..44], .little) != checksum(bytes)) return error.Corrupt;
        if (length != bytes.len or length != header_size + frame.len) return error.Corrupt;
        return .{ .bytes = bytes, .frame = frame, .column = .{ .world = std.mem.readInt(u32, bytes[16..20], .little), .x = std.mem.readInt(i32, bytes[20..24], .little), .z = std.mem.readInt(i32, bytes[24..28], .little) } };
    }

    /// Writes the bundle of `frame` into `bytes`.
    pub fn write(bytes: []u8, column: light.Column, frame: []const u8) ![]const u8 {
        assert(frame.len <= light.maximum_bytes);
        const end = header_size + frame.len;
        if (bytes.len < end) return error.NoSpaceLeft;
        bytes[0..4].* = "LRC3".*;
        std.mem.writeInt(u32, bytes[4..8], @intCast(frame.len), .little);
        std.mem.writeInt(u32, bytes[8..12], 0, .little);
        std.mem.writeInt(u32, bytes[12..16], @intCast(end), .little);
        std.mem.writeInt(u32, bytes[16..20], column.world, .little);
        std.mem.writeInt(i32, bytes[20..24], column.x, .little);
        std.mem.writeInt(i32, bytes[24..28], column.z, .little);
        std.mem.writeInt(u64, bytes[28..36], frameChecksum(bytes[16..28], frame), .little);
        @memcpy(bytes[header_size..end], frame);
        std.mem.writeInt(u64, bytes[36..44], checksum(bytes[0..end]), .little);
        return bytes[0..end];
    }

    fn frameChecksum(coordinates: []const u8, frame: []const u8) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0x4c52434f4c554d4e, coordinates), frame);
    }

    fn checksum(bytes: []const u8) u64 {
        var hash = std.hash.Wyhash.init(0x4c5244454c495645);
        hash.update(bytes[0..36]);
        hash.update(bytes[44..]);
        return hash.final();
    }
};

test "delivery bundles keep their frame and reject damage" {
    var bytes: [1024]u8 = undefined;
    const at: light.Column = .{ .world = 3, .x = -8, .z = 12 };
    const encoded = try Column.write(&bytes, at, "shared");
    const column = try Column.read(encoded);
    try std.testing.expectEqualDeep(at, column.column);
    try std.testing.expectEqualSlices(u8, "shared", column.frame);
    try std.testing.expectEqualSlices(u8, "shared", try Column.common(encoded[0 .. Column.header_size + 6]));
    try std.testing.expectError(error.Corrupt, Column.read(encoded[0 .. encoded.len - 1]));
    bytes[Column.header_size] ^= 1;
    try std.testing.expectError(error.Corrupt, Column.common(encoded));
    bytes[Column.header_size] ^= 1;
    bytes[8] = 1;
    try std.testing.expectError(error.Outdated, Column.read(encoded));
    bytes[8] = 0;
    bytes[40] ^= 1;
    try std.testing.expectError(error.Corrupt, Column.read(encoded));
    bytes[40] ^= 1;
    _ = try Column.read(encoded);
    var tiny: [Column.header_size + 5]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, Column.write(&tiny, at, "shared"));
}
