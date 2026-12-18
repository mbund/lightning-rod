const std = @import("std");
const game_data = @import("game_data");
const datapacks = @import("datapacks");
const item_registry = @import("vanilla_items").item_registry;
const decoder = @import("datapack_decoder.zig");
const content = @import("content_types.zig");
pub const writeValue = @import("source_values.zig").writeValue;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    var arguments = init.minimal.args.iterate();
    _ = arguments.next();
    const destination = arguments.next() orelse return error.MissingOutput;
    const definitions = try prepare(allocator);
    const format = (try datapacks.Archive.init(game_data.vanilla_pack)).version;
    var output: std.Io.Writer.Allocating = .init(allocator);
    try output.writer.writeAll("const std = @import(\"std\");\n");
    try output.writer.print("pub const datapack_format = .{{ .major = {d}, .minor = {d} }};\n", .{ format.major, format.minor });
    try output.writer.writeAll("pub fn definitions(comptime T: type) T { return ");
    try writeValue(&output.writer, definitions);
    try output.writer.writeAll("; }\n");
    const file = try std.Io.Dir.cwd().createFile(init.io, destination, .{});
    defer file.close(init.io);
    try file.writeStreamingAll(init.io, output.written());
}

pub fn prepare(allocator: std.mem.Allocator) !content.Definitions {
    var builder = datapacks.Builder.init(allocator, allocator, .{});
    try builder.archive("minecraft:vanilla", game_data.vanilla_pack);
    const resources = try builder.finish();
    var definitions = try decoder.decode(allocator, allocator, &resources, .{ .baseline = true });
    var remainders: std.ArrayList(item_registry.RemainderDefinition) = .empty;
    for (game_data.registry.item_names, 0..) |name, index| {
        if (game_data.fuels.remainder(@intCast(index))) |item| try remainders.append(allocator, .{ .input = .{ .item = name }, .item = game_data.registry.item_names[item] });
    }
    definitions.remainders = remainders.items;
    return definitions;
}

