//! The crafting grid's recipes: shaped, shapeless, and the custom ones plugins run. It compiles
//! those of its types from every recipe given, and gives the book its part.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const game_data = @import("game_data");
const registry = @import("vanilla_content").registry;
const recipes = @import("recipes.zig");
const ItemRegistry = @import("vanilla_items").item_registry.ItemRegistry;
const Recipes = @import("recipe_registry.zig").Recipes;
const RecipeBookRegistry = @import("recipe_book_registry.zig").RecipeBookRegistry;

/// CraftingBookCategory by the name a recipe gives it, misc when it gives none.
const categories = [_]recipes.NamedCategory{
    .{ .name = "misc", .category = .crafting_misc },
    .{ .name = "building", .category = .crafting_building_blocks },
    .{ .name = "redstone", .category = .crafting_redstone },
    .{ .name = "equipment", .category = .crafting_equipment },
};
const types = [_]recipes.Type{
    .{ .name = "minecraft:crafting_shaped", .categories = &categories },
    .{ .name = "minecraft:crafting_shapeless", .categories = &categories },
};

pub const Crafting = struct {
    pub const id = "minecraft:crafting_registry";
    pub const Definitions = struct {};
    pub const Data = struct { table: recipes.CraftingTable };
    pub const Dependencies = struct { items: *ItemRegistry, recipes: *Recipes, book: *RecipeBookRegistry };
    pub const Configuration = registry.Registry(Crafting).Configuration;
    registry: registry.Registry(Crafting),
    deps: Dependencies,
    table: recipes.CraftingTable,
    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Crafting {
        const self = try allocator.create(Crafting);
        self.deps = deps;
        try registry.Registry(Crafting).init(self, allocator, configuration);
        // Compiled again from what is staged, so a recipe this type refuses refuses the change.
        try deps.items.registry.addFollower(self);
        try deps.recipes.registry.addFollower(self);
        try deps.book.addSource(.{ .context = self, .part = part });
        try self.registry.addFollower(deps.book);
        return self;
    }
    fn part(context: *const anyopaque) RecipeBookRegistry.Part {
        const self: *const Crafting = @ptrCast(@alignCast(context));
        return .{ .book = self.table.book, .alternatives = self.table.alternatives };
    }
    pub fn compile(self: *Crafting, allocator: std.mem.Allocator, scratch: std.mem.Allocator, _: Definitions) !Data {
        return .{ .table = (try self.prepare(allocator, scratch, self.deps.recipes.entries)).craftingTable() };
    }
    fn prepare(self: *const Crafting, allocator: std.mem.Allocator, scratch: std.mem.Allocator, entries: []const recipes.Entry) !recipes.Prepared {
        const table = try recipes.prepare(allocator, scratch, &self.deps.items.tags, game_data.registry.item_names, .{
            .types = &types,
            .algorithms = true,
            .station = @intCast(game_data.registry.itemId("minecraft:crafting_table").?),
            .properties = self.deps.items.properties,
            .item_remainders = self.deps.items.remainders,
        }, entries);
        for (table.book) |entry| {
            if (entry.result.count == 0 or entry.result.count > try self.deps.items.maximumDefinition(entry.result.kind, entry.result.components)) return error.InvalidRecipeResult;
        }
        for (table.algorithms) |algorithm| if (algorithm.binding.maximum_inputs > 9 or algorithm.binding.minimum_inputs > algorithm.binding.maximum_inputs) return error.InvalidRecipeInputs;
        return table;
    }
    pub fn close(self: *Crafting, _: *lightning_rod.Closing) void {
        self.registry.close();
    }
};
