const fuel = @import("vanilla_crafting").fuel;
const game_data = @import("game_data");
const std = @import("std");
const ItemRegistry = @import("vanilla_items").item_registry.ItemRegistry;
const Crafting = @import("vanilla_crafting").crafting_registry.Crafting;
const Furnaces = @import("vanilla_furnaces").furnaces.Furnaces;
const Mining = @import("vanilla_blocks").mining_registry.MiningRegistry;
const Placement = @import("vanilla_blocks").placement_registry.PlacementRegistry;
const Loot = @import("vanilla_items").loot_registry.Loot;
const Dimensions = @import("vanilla_content").dimensions.Dimensions;
const Blocks = @import("vanilla_content").blocks.Blocks;
const Enchantments = @import("vanilla_items").enchantment_registry.EnchantmentRegistry;
const Book = @import("vanilla_crafting").recipe_book_registry.RecipeBookRegistry;
const Recipes = @import("vanilla_crafting").recipe_registry.Recipes;
const Client = @import("vanilla_content").client_registries.ClientRegistries;
const provider = @import("vanilla_definitions").definition_provider;
const Vanilla = @import("vanilla_definitions").defaults.Vanilla;
const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;

test "subsystem registries initialize without vanilla providers" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const items = try ItemRegistry.init(allocator, .{});
    const recipes = try Recipes.init(allocator, .{});
    const book = try Book.init(allocator, .{}, .{ .items = items });
    const crafting = try Crafting.init(allocator, .{}, .{ .items = items, .recipes = recipes, .book = book });
    _ = try Furnaces.init(allocator, .{}, .{ .items = items, .recipes = recipes, .book = book, .loot = try Loot.init(allocator, .{}, .{ .items = items }) });
    _ = try Mining.init(allocator, .{}, .{ .items = items });
    _ = try Placement.init(allocator, .{});
    _ = try Loot.init(allocator, .{}, .{ .items = items });
    _ = try Dimensions.init(allocator, .{});
    _ = try Blocks.init(allocator, .{});
    _ = try Enchantments.init(allocator, .{});
    _ = try Client.init(allocator, .{});
    try std.testing.expectEqual(@as(usize, 0), crafting.table.book.len);
    try std.testing.expectEqual(@as(usize, 0), book.table.book.len);
}

test "vanilla provider configures independent registries" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const deps = try provider.prepare(allocator);
    const deps_kinds = try RecipeKinds.init(allocator, deps);
    _ = try Vanilla.init(allocator, deps);
    try std.testing.expect(deps_kinds.crafting.table.book.len > 100);
    try std.testing.expect(deps_kinds.furnaces.table.book.len > 10);
    try std.testing.expect(deps.items.tags.find("minecraft:logs") != null);
}

test "failed recipe registration preserves independently owned mechanics" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const items = try ItemRegistry.init(allocator, .{});
    const recipes = try Recipes.init(allocator, .{});
    const book = try Book.init(allocator, .{}, .{ .items = items });
    const crafting = try Crafting.init(allocator, .{}, .{ .items = items, .recipes = recipes, .book = book });
    const furnaces = try Furnaces.init(allocator, .{}, .{ .items = items, .recipes = recipes, .book = book, .loot = try Loot.init(allocator, .{}, .{ .items = items }) });
    try items.addDefinitions(.{ .items = &.{.{ .name = "minecraft:paper", .stack_size = 8 }} });
    try furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:paper" }, .ticks = 37 }});
    const before = crafting.table.book.ptr;
    try std.testing.expectError(error.InvalidRecipeResult, recipes.addRecipes(&.{.{ .name = "test:oversized", .type = "minecraft:crafting_shapeless", .definition = .{ .shapeless = .{
        .ingredients = &.{.{ .item = "minecraft:dirt" }},
        .result = .{ .item = "minecraft:paper", .count = 9 },
    } } }}));
    try std.testing.expectEqual(before, crafting.table.book.ptr);
    try std.testing.expectEqual(@as(usize, 0), crafting.table.book.len);
    const paper = @as(usize, @intCast(game_data.registry.itemId("minecraft:paper").?));
    try std.testing.expectEqual(@as(u32, 37), furnaces.table.fuels[paper].ticks);
    try std.testing.expectEqual(@as(u16, 8), items.properties[paper].stack_size);
}

test "native exclusions affect only earlier contributions and cancellation restores them" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const items = try ItemRegistry.init(allocator, .{});
    const paper: u32 = @intCast(game_data.registry.itemId("minecraft:paper").?);
    const diamond: u32 = @intCast(game_data.registry.itemId("minecraft:diamond").?);
    const tag = "test:ingredients";
    try items.addDefinitions(.{ .tags = &.{.{ .registry = "minecraft:item", .name = tag, .values = &.{.{ .id = "minecraft:paper" }} }} });
    var change = try items.registry.stageExcluded(null, .{ .tags = &.{.{ .registry = "minecraft:item", .name = tag, .values = &.{.{ .id = "minecraft:diamond" }} }} }, &.{.{ .field = .tags, .name = tag, .registry = "minecraft:item" }});
    try std.testing.expect(!items.tags.contains(items.tags.find(tag).?, paper));
    try std.testing.expect(items.tags.contains(items.tags.find(tag).?, diamond));
    change.cancel();
    try std.testing.expect(items.tags.contains(items.tags.find(tag).?, paper));
    change = try items.registry.stageExcluded(null, .{}, &.{.{ .field = .tags, .name = tag, .registry = "minecraft:item" }});
    try change.commit();
    try items.registry.refresh();
    try std.testing.expect(items.tags.find(tag) == null);
    try items.addDefinitions(.{ .tags = &.{.{ .registry = "minecraft:item", .name = tag, .values = &.{.{ .id = "minecraft:diamond" }} }} });
    try std.testing.expect(items.tags.contains(items.tags.find(tag).?, diamond));
    try std.testing.expect(!items.tags.contains(items.tags.find(tag).?, paper));
}

const DefaultFuel = struct {
    pub const Parameters = struct {};
    pub fn prepare(_: *DefaultFuel, _: *const Parameters, context: *const fuel.Context) !?fuel.Plan {
        return .{ .properties = context.standard };
    }
};

test "fuel callbacks inherit declarative defaults and later declarative rules replace callbacks" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const deps = try provider.prepare(allocator);
    const deps_kinds = try RecipeKinds.init(allocator, deps);
    _ = try Vanilla.init(allocator, deps);
    const coal: u32 = @intCast(game_data.registry.itemId("minecraft:coal").?);
    var owner: DefaultFuel = .{};
    try deps_kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:coal" }, .callback = try fuel.Handler(DefaultFuel, DefaultFuel.Parameters, DefaultFuel.prepare).define(allocator, &owner, .{}) }});
    try std.testing.expectEqual(@as(u32, 1600), deps_kinds.furnaces.table.fuels[coal].ticks);
    try std.testing.expect(deps_kinds.furnaces.table.fuels[coal].callback != null);
    try deps_kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:coal" }, .ticks = 7 }});
    try std.testing.expectEqual(@as(u32, 7), deps_kinds.furnaces.table.fuels[coal].ticks);
    try std.testing.expect(deps_kinds.furnaces.table.fuels[coal].callback == null);
    try std.testing.expectError(error.InvalidFuelDefinition, deps_kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:coal" } }}));
    try std.testing.expectEqual(@as(u32, 7), deps_kinds.furnaces.table.fuels[coal].ticks);
}
