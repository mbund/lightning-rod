//! What the machine lets the process use, read at startup through the Io.
const std = @import("std");

/// Memory the process may use: the machine's, or less if a control group of its, or one above,
/// holds it to less. Null if the machine's is not known.
pub fn usableMemory(io: std.Io) ?u64 {
    var usable: u64 = std.process.totalSystemMemory() catch return null;
    var buffer: [512]u8 = undefined;
    const groups = std.Io.Dir.cwd().readFile(io, "/proc/self/cgroup", &buffer) catch return usable;
    // A unified hierarchy names its group on the line that begins "0::".
    var lines = std.mem.splitScalar(u8, groups, '\n');
    const group = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "0::")) break line["0::".len..];
    } else return usable;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var path: []const u8 = group;
    while (true) {
        const file = std.fmt.bufPrint(&path_buffer, "/sys/fs/cgroup{s}/memory.max", .{std.mem.trimEnd(u8, path, "/")}) catch return usable;
        var limit_buffer: [32]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, file, &limit_buffer)) |text| {
            // "max" where there is no limit.
            if (std.fmt.parseInt(u64, std.mem.trimEnd(u8, text, "\n"), 10)) |limit| usable = @min(usable, limit) else |_| {}
        } else |_| {}
        if (path.len <= 1) return usable;
        path = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse return usable];
    }
}

test "the memory the process may use is at most the machine's" {
    const usable = usableMemory(std.testing.io) orelse return error.SkipZigTest;
    try std.testing.expect(usable > 0 and usable <= try std.process.totalSystemMemory());
}
