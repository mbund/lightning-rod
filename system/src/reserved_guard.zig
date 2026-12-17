//! Reads past what reserved room holds stop the process: each case reads one place too far, and
//! the build expects the assertion to fire.

const std = @import("std");
const Reserved = @import("reserved.zig").Reserved;
const IndexSet = @import("index_set.zig").IndexSet;
const Pages = @import("pages.zig").Pages(4096);

pub const std_options: std.Options = .{ .log_level = .err };
pub const panic = std.debug.FullPanic(failed);

fn failed(message: []const u8, _: ?usize) noreturn {
    std.debug.print("{s}\n", .{message});
    std.process.exit(86);
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.page_allocator;
    var arguments = init.minimal.args.iterate();
    _ = arguments.skip();
    const operation = arguments.next() orelse return error.MissingOperation;
    var reserved: Reserved(u32) = try .init(allocator, 8);
    defer reserved.deinit(allocator);
    try reserved.fillTo(3, 0);
    var set: IndexSet = try .init(allocator, 8);
    defer set.deinit(allocator);
    var pool: Pages.Pool = try .init(allocator, 2 * Pages.page_bytes);
    defer pool.deinit(allocator);
    if (std.mem.eql(u8, operation, "past_high")) {
        _ = reserved.at(3);
    } else if (std.mem.eql(u8, operation, "past_room")) {
        _ = reserved.first(9);
    } else if (std.mem.eql(u8, operation, "set_past_room")) {
        set.insert(8);
    } else if (std.mem.eql(u8, operation, "give_never_taken")) {
        pool.give(1);
    } else return error.UnknownOperation;
    return error.GuardDidNotFire;
}
