const std = @import("std");
const recipes = @import("vanilla_crafting").recipes;
const Format = @import("datapack_formats.zig").Format;
const Definition = recipes.Definition;
const Input = @import("vanilla_items").item_inputs.Input;
const Result = recipes.Result;
const Key = recipes.Key;
const Book = recipes.Book;
const Cooking = recipes.Cooking;
/// A recipe by the schema its fields follow: a pattern with a key is shaped, ingredients shapeless, and one
/// ingredient with a result is cooked. Its type, which plugins give meaning, is kept beside it, so
/// none is named here. Null when it follows none.
pub fn decode(allocator: std.mem.Allocator, json: std.json.Value, format: Format) !?Definition {
    if (json != .object) return error.InvalidRecipe;
    _ = try stringField(json, "type");
    if (json.object.get("key")) |keys_value| {
        const pattern_value = json.object.get("pattern") orelse return error.InvalidRecipe;
        if (pattern_value != .array or keys_value != .object) return error.InvalidRecipe;
        const pattern = try allocator.alloc([]const u8, pattern_value.array.items.len);
        for (pattern_value.array.items, pattern) |row, *value| {
            if (row != .string) return error.InvalidRecipe;
            value.* = row.string;
        }
        const keys = try allocator.alloc(Key, keys_value.object.count());
        var entries = keys_value.object.iterator();
        var index: usize = 0;
        while (entries.next()) |entry| {
            if (entry.key_ptr.len == 0 or entry.key_ptr.len > 3) return error.InvalidRecipe;
            const symbol = std.unicode.utf8Decode(entry.key_ptr.*) catch return error.InvalidRecipe;
            keys[index] = .{ .symbol = symbol, .input = try decodeInput(allocator, entry.value_ptr.*, format) };
            index += 1;
        }
        return .{ .shaped = .{ .book = try decodeBook(json), .pattern = pattern, .keys = keys, .result = try decodeResult(allocator, json.object.get("result") orelse return error.InvalidRecipe, format) } };
    }
    if (json.object.get("ingredients")) |values| {
        if (values != .array) return error.InvalidRecipe;
        const inputs = try allocator.alloc(Input, values.array.items.len);
        for (values.array.items, inputs) |value, *input| input.* = try decodeInput(allocator, value, format);
        return .{ .shapeless = .{ .book = try decodeBook(json), .ingredients = inputs, .result = try decodeResult(allocator, json.object.get("result") orelse return error.InvalidRecipe, format) } };
    }
    // AbstractCookingRecipe.Serializer's fields, whose default time is the type's.
    if (json.object.get("ingredient") != null and json.object.get("result") != null) {
        var value: Cooking = .{ .book = try decodeBook(json), .input = try decodeInput(allocator, json.object.get("ingredient") orelse return error.InvalidRecipe, format), .result = try decodeResult(allocator, json.object.get("result") orelse return error.InvalidRecipe, format) };
        if (json.object.get("cookingtime")) |ticks| {
            if (ticks != .integer or ticks.integer <= 0 or ticks.integer > std.math.maxInt(i32)) return error.InvalidRecipe;
            value.ticks = @intCast(ticks.integer);
        }
        if (json.object.get("experience")) |experience| value.experience = switch (experience) {
            .integer => @floatFromInt(experience.integer),
            .float => @floatCast(experience.float),
            else => return error.InvalidRecipe,
        };
        return .{ .cooking = value };
    }
    return null;
}

fn decodeInput(allocator: std.mem.Allocator, json: std.json.Value, format: Format) !Input {
    if (json == .array) {
        if (json.array.items.len == 0) return error.InvalidRecipe;
        const values = try allocator.alloc(Input, json.array.items.len);
        for (json.array.items, values) |value, *input| {
            input.* = try decodeIngredient(value, format);
            if (format != .v1_21 and input.* == .tag) return error.InvalidRecipe;
        }
        return .{ .alternatives = values };
    }
    return decodeIngredient(json, format);
}

fn decodeIngredient(json: std.json.Value, format: Format) !Input {
    if (format == .v1_21) {
        if (json != .object or json.object.count() != 1) return error.InvalidRecipe;
        if (json.object.get("item")) |item| {
            if (item != .string) return error.InvalidRecipe;
            return itemInput(item.string);
        }
        if (json.object.get("tag")) |tag| {
            if (tag != .string or tag.string.len == 0) return error.InvalidRecipe;
            return .{ .tag = tag.string };
        }
        return error.InvalidRecipe;
    }
    if (json != .string or json.string.len == 0) return error.InvalidRecipe;
    if (json.string[0] == '#') {
        if (json.string.len == 1) return error.InvalidRecipe;
        return .{ .tag = json.string[1..] };
    }
    return itemInput(json.string);
}

fn itemInput(name: []const u8) !Input {
    if (name.len == 0 or std.mem.eql(u8, name, "minecraft:air") or std.mem.eql(u8, name, "air")) return error.InvalidRecipe;
    return .{ .item = name };
}

fn decodeResult(allocator: std.mem.Allocator, json: std.json.Value, format: Format) !Result {
    if (json != .object) return error.InvalidRecipe;
    var result: Result = .{ .item = try stringField(json, "id") };
    if (json.object.get("count")) |count| {
        if (count != .integer or count.integer <= 0 or count.integer > 99) return error.InvalidRecipe;
        result.count = @intCast(count.integer);
    }
    if (json.object.get("components")) |components| result.components = try format.components(allocator, components);
    return result;
}

fn stringField(json: std.json.Value, key: []const u8) ![]const u8 {
    const value = json.object.get(key) orelse return error.InvalidRecipe;
    if (value != .string) return error.InvalidRecipe;
    return value.string;
}

/// The book fields, the category by name as the type gives it meaning.
fn decodeBook(json: std.json.Value) !Book {
    var metadata: Book = .{};
    if (json.object.get("group")) |group| {
        if (group != .string) return error.InvalidRecipe;
        metadata.group = group.string;
    }
    if (json.object.get("show_notification")) |notification| {
        if (notification != .bool) return error.InvalidRecipe;
        metadata.show_notification = notification.bool;
    }
    if (json.object.get("category")) |category| {
        if (category != .string) return error.InvalidRecipe;
        metadata.category = category.string;
    }
    return metadata;
}

test "format adapters reject ingredients from a different schema and empty alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const legacy = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"type":"minecraft:crafting_shapeless","ingredients":[{"item":"minecraft:paper"}],"result":{"id":"minecraft:diamond"}}
    , .{});
    const modern = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"type":"minecraft:crafting_shapeless","ingredients":["minecraft:paper"],"result":{"id":"minecraft:diamond"}}
    , .{});
    try std.testing.expect((try decode(allocator, legacy, .v1_21)).? == .shapeless);
    try std.testing.expectError(error.InvalidRecipe, decode(allocator, modern, .v1_21));
    for ([_]Format{ .v1_21_5, .v1_21_8, .v1_21_9 }) |format| {
        try std.testing.expect((try decode(allocator, modern, format)).? == .shapeless);
        try std.testing.expectError(error.InvalidRecipe, decode(allocator, legacy, format));
        for ([_][]const u8{ "[]", "[\"#minecraft:logs\"]", "\"minecraft:air\"", "\"#\"", "\"\"" }) |invalid| {
            const json = try std.json.parseFromSliceLeaky(std.json.Value, allocator, invalid, .{});
            try std.testing.expectError(error.InvalidRecipe, decodeInput(allocator, json, format));
        }
    }
}
