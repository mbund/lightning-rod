//! Values written as Zig source, which a module the build generates holds as constants: what the
//! build decodes and compiles, referenced by a server instead of made at its start. Pointers are
//! written as what they point at, so a value with handlers or cycles cannot be written.

const std = @import("std");

pub fn writeValue(writer: *std.Io.Writer, value: anytype) anyerror!void {
    switch (@typeInfo(@TypeOf(value))) {
        .pointer => |pointer| switch (pointer.size) {
            .slice => {
                if (pointer.child == u8) {
                    try writer.print("\"{f}\"", .{std.zig.fmtString(value)});
                } else {
                    try writer.writeAll("&.{");
                    for (value) |element| {
                        try writeValue(writer, element);
                        try writer.writeAll(",\n");
                    }
                    try writer.writeByte('}');
                }
            },
            .one => {
                if (@typeInfo(pointer.child) == .@"opaque" or @typeInfo(pointer.child) == .@"fn") return error.UnexpectedVanillaHandler;
                try writer.writeByte('&');
                try writeValue(writer, value.*);
            },
            else => return error.InvalidDefinitionPointer,
        },
        .@"struct" => |info| {
            try writer.writeAll(".{");
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                const omitted = if (comptime attrs.default_value_ptr != null) blk: {
                    const value_field = @field(value, name);
                    const default = attrs.defaultValue(Field).?;
                    const equal = if (comptime @typeInfo(Field) == .pointer and @typeInfo(Field).pointer.size == .slice)
                        value_field.len == 0 and default.len == 0
                    else
                        std.meta.eql(value_field, default);
                    break :blk equal;
                } else false;
                if (!omitted) {
                    try writer.print(".@\"{s}\"=", .{name});
                    try writeValue(writer, @field(value, name));
                    try writer.writeAll(",\n");
                }
            }
            try writer.writeByte('}');
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                try writer.print(".{{.@\"{s}\"=", .{@tagName(tag)});
                try writeValue(writer, payload);
                try writer.writeByte('}');
            },
        },
        .@"enum" => |info| switch (info.mode) {
            .exhaustive => try writer.print(".@\"{s}\"", .{@tagName(value)}),
            .nonexhaustive => try writer.print("@fromBackingInt({d})", .{@backingInt(value)}),
        },
        .optional => if (value) |present| try writeValue(writer, present) else try writer.writeAll("null"),
        .array => {
            try writer.writeAll(".{");
            for (value) |element| {
                try writeValue(writer, element);
                try writer.writeAll(",\n");
            }
            try writer.writeByte('}');
        },
        .int => try writer.print("{d}", .{value}),
        .float => if (std.math.isFinite(value))
            try writer.print("{e}", .{value})
        else if (std.math.isNan(value))
            return error.UnexpectedNan
        else
            try writer.writeAll(if (value > 0) "std.math.inf(f64)" else "-std.math.inf(f64)"),
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .void => try writer.writeAll("{}"),
        else => return error.UnexpectedDefinitionType,
    }
}
