//! A chunk's pending ticks, vanilla's block_ticks and fluid_ticks, as the server's scheduled ticks
//! keep them: fluids under their own names, blocks under the kind of tick the server has for
//! them. Block ticks the server has nothing for are reported.

const std = @import("std");
const nbt = @import("nbt");
const vanilla = @import("vanilla");
const fields = @import("nbt.zig");
const world_import = @import("import.zig");

const Tick = vanilla.Ticks.Import.Tick;

/// The fluids a fluid tick names, which the server's fluid ticks are registered as.
const fluids = [_][]const u8{ "minecraft:water", "minecraft:flowing_water", "minecraft:lava", "minecraft:flowing_lava" };

pub fn column(owner: *world_import.Import, scratch: std.mem.Allocator, doc: nbt.Document, world: u32, x: i32, z: i32) !void {
    var listed: std.ArrayList(Tick) = .empty;
    // As SerializableChunkData reads them, blocks then fluids, each in its list's order.
    for ([_][]const u8{ "block_ticks", "fluid_ticks" }) |list_name| {
        const list = doc.childNamed(list_name) orelse continue;
        var iterator = list.childIterator(doc.nodes);
        while (iterator.next()) |entry| {
            const id = try (try fields.field(doc, entry, "i")).string();
            const name = if (std.mem.eql(u8, list_name, "fluid_ticks")) fluidKind(id) else blockKind(id);
            const kind = name orelse {
                try owner.unsupported(list_name, id);
                continue;
            };
            const priority = try fields.integer(try fields.field(doc, entry, "p"));
            if (priority < -3 or priority > 3) return error.InvalidTick;
            try listed.append(scratch, .{
                .name = kind,
                .position = .{ .x = try coordinate(doc, entry, "x"), .y = try coordinate(doc, entry, "y"), .z = try coordinate(doc, entry, "z") },
                .delay = try fields.integer(try fields.field(doc, entry, "t")),
                .priority = @fromBackingInt(@as(i8, @intCast(priority))),
            });
        }
    }
    try owner.ticks.column(.{ .world = world, .x = x, .z = z }, listed.items);
    owner.counts.ticks += listed.items.len;
}

fn coordinate(doc: nbt.Document, entry: nbt.Node, name: []const u8) !i32 {
    return std.math.cast(i32, try fields.integer(try fields.field(doc, entry, name))) orelse error.InvalidTick;
}

fn fluidKind(id: []const u8) ?[]const u8 {
    for (fluids) |fluid| if (std.mem.eql(u8, id, fluid)) return fluid;
    return null;
}

/// The server's kind of tick for a block's: every leaves block's is the leaves'.
fn blockKind(id: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, id, "_leaves")) return "minecraft:leaves";
    for ([_][]const u8{ "minecraft:fire", "minecraft:sugar_cane", "minecraft:chest" }) |kind| {
        if (std.mem.eql(u8, id, kind)) return kind;
    }
    return null;
}
