//! The id of the boot the machine is in, which Linux draws anew at each boot. Read through the Io,
//! so a simulated disk gives its own, which a power cut changes.
const std = @import("std");
const SimulatedDisk = @import("simulated_disk.zig").SimulatedDisk;

pub const Id = [16]u8;

/// None when the boot cannot be told: no file, or not the form Linux writes. Matches no boot.
pub const unknown: Id = @splat(0);

pub fn id(io: std.Io) Id {
    var buffer: [64]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, SimulatedDisk.boot_id_path, &buffer) catch return unknown;
    var result: Id = undefined;
    var digits: usize = 0;
    for (std.mem.trimEnd(u8, text, "\n")) |char| {
        if (char == '-') continue;
        const value = std.fmt.charToDigit(char, 16) catch return unknown;
        if (digits == 32) return unknown;
        if (digits % 2 == 0) result[digits / 2] = value << 4 else result[digits / 2] |= value;
        digits += 1;
    }
    if (digits != 32 or std.mem.eql(u8, &result, &unknown)) return unknown;
    return result;
}

test "the boot id is the same until the power is cut" {
    const DeterministicIo = @import("deterministic_io.zig").DeterministicIo;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const first = id(deterministic.io());
    try std.testing.expect(!std.mem.eql(u8, &first, &unknown));
    try std.testing.expectEqual(first, id(deterministic.io()));
    var killed: DeterministicIo = try .init(std.testing.allocator, .{ .disk = deterministic.disk.image(.{ .mode = .persist, .power = false }) });
    defer killed.deinit();
    try std.testing.expectEqual(first, id(killed.io()));
    var cut: DeterministicIo = try .init(std.testing.allocator, .{ .disk = deterministic.disk.image(.{ .mode = .persist }) });
    defer cut.deinit();
    const next = id(cut.io());
    try std.testing.expect(!std.mem.eql(u8, &next, &unknown) and !std.mem.eql(u8, &next, &first));
    try std.testing.expectEqual(0, cut.disk.openCount());
}
