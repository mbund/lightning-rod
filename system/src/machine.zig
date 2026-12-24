//! What the machine lets the process use, read at startup through the Io.
const std = @import("std");

/// What bounds the memory left: the memory the kernel counts available, or the control group of
/// the process, or one above it, holding it to less.
pub const Bound = enum { available, group };

/// Memory the process may still take, and what bounds it.
pub const Left = struct { bytes: u64, bound: Bound };

/// Memory the process may still take as it starts: what the kernel counts available, or less if a
/// control group of it, or one above, has less left under its limit. Memory the process already
/// touched is not in it. Null if the kernel's count is not there to read.
pub fn memoryLeft(io: std.Io) ?Left {
    var buffer: [512]u8 = undefined;
    // MemAvailable is the third line, well within the first bytes.
    const meminfo = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buffer) catch return null;
    var left: Left = .{ .bytes = available(meminfo) orelse return null, .bound = .available };
    const groups = std.Io.Dir.cwd().readFile(io, "/proc/self/cgroup", &buffer) catch return left;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var path: []const u8 = group(groups) orelse return left;
    while (true) {
        var limit: [32]u8 = undefined;
        var used: [32]u8 = undefined;
        const trimmed = std.mem.trimEnd(u8, path, "/");
        const max_path = std.fmt.bufPrint(&path_buffer, "/sys/fs/cgroup{s}/memory.max", .{trimmed}) catch return left;
        const max_text = std.Io.Dir.cwd().readFile(io, max_path, &limit) catch "";
        const current_path = std.fmt.bufPrint(&path_buffer, "/sys/fs/cgroup{s}/memory.current", .{trimmed}) catch return left;
        const current_text = std.Io.Dir.cwd().readFile(io, current_path, &used) catch "";
        if (groupLeft(max_text, current_text)) |bytes| if (bytes < left.bytes) {
            left = .{ .bytes = bytes, .bound = .group };
        };
        if (path.len <= 1) return left;
        path = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse return left];
    }
}

/// What the process holds in memory now: its resident pages, read through the Io. Null if they
/// are not there to read.
pub fn resident(io: std.Io) ?u64 {
    var buffer: [64]u8 = undefined;
    const statm = std.Io.Dir.cwd().readFile(io, "/proc/self/statm", &buffer) catch return null;
    return residentBytes(statm, std.heap.pageSize());
}

/// The bytes /proc/meminfo counts available, from its text.
pub fn available(meminfo: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, meminfo, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemAvailable:")) continue;
        var words = std.mem.tokenizeScalar(u8, line["MemAvailable:".len..], ' ');
        const kilobytes = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        if (!std.mem.eql(u8, words.next() orelse return null, "kB")) return null;
        return std.math.mul(u64, kilobytes, 1024) catch null;
    }
    return null;
}

/// The group a unified hierarchy names on its line that begins "0::", from /proc/self/cgroup.
pub fn group(cgroup: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, cgroup, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "0::")) return line["0::".len..];
    return null;
}

/// What a group has left under its limit, from its memory.max and memory.current. Null with no
/// limit ("max") or none to read.
pub fn groupLeft(max: []const u8, current: []const u8) ?u64 {
    const limit = std.fmt.parseInt(u64, std.mem.trimEnd(u8, max, "\n"), 10) catch return null;
    const used = std.fmt.parseInt(u64, std.mem.trimEnd(u8, current, "\n"), 10) catch return null;
    return limit -| used;
}

/// The resident bytes /proc/self/statm counts, its second field in pages.
pub fn residentBytes(statm: []const u8, page_bytes: usize) ?u64 {
    var fields = std.mem.tokenizeAny(u8, statm, " \n");
    _ = fields.next() orelse return null;
    const pages = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    return std.math.mul(u64, pages, page_bytes) catch null;
}

test "the memory available is read from meminfo, in kilobytes" {
    const meminfo = "MemTotal:       32562760 kB\nMemFree:          451220 kB\nMemAvailable:   26498880 kB\nBuffers:            4592 kB\n";
    try std.testing.expectEqual(@as(?u64, 26498880 * 1024), available(meminfo));
    try std.testing.expectEqual(@as(?u64, null), available("MemTotal:       32562760 kB\n"));
    try std.testing.expectEqual(@as(?u64, null), available("MemAvailable:   many kB\n"));
}

test "a group's limit leaves what it has not used, and no limit leaves nothing to bound" {
    try std.testing.expectEqual(@as(?u64, 12 * 1024 * 1024 * 1024 - 1000), groupLeft("12884901888\n", "1000\n"));
    try std.testing.expectEqual(@as(?u64, 0), groupLeft("1000\n", "4096\n"));
    try std.testing.expectEqual(@as(?u64, null), groupLeft("max\n", "4096\n"));
    try std.testing.expectEqualStrings("/user.slice/app.slice/x.scope", group("0::/user.slice/app.slice/x.scope\n").?);
    try std.testing.expectEqual(@as(?[]const u8, null), group("1:name=systemd:/\n"));
}

test "what the process holds is its resident pages" {
    try std.testing.expectEqual(@as(?u64, 777 * 4096), residentBytes("58807 777 718 265 0 705 0\n", 4096));
    try std.testing.expectEqual(@as(?u64, null), residentBytes("58807\n", 4096));
}
