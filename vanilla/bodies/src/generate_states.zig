//! Writes what game data alone decides about each block state for mobs (`fixed_states.derive`)
//! at build time, so a server reads it instead of deriving it at every start.
const std = @import("std");
const fixed_states = @import("fixed_states.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    var arguments = init.minimal.args.iterate();
    _ = arguments.next();
    const destination = arguments.next() orelse return error.MissingOutput;
    const bytes = try fixed_states.derive(allocator);
    const file = try std.Io.Dir.cwd().createFile(init.io, destination, .{});
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, bytes);
}
