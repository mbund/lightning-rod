//! CampfireCookingRecipe: what campfires cook, compiled from every recipe given, the book's part,
//! and the minecraft:campfire_input set clients read to put food on a campfire rather than eat it.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const game_data = @import("game_data");
const registry = @import("vanilla_content").registry;
const crafting_package = @import("vanilla_crafting");
const recipes = crafting_package.recipes;
const Recipes = crafting_package.recipe_registry.Recipes;
const RecipeBookRegistry = crafting_package.recipe_book_registry.RecipeBookRegistry;
const ItemRegistry = @import("vanilla_items").item_registry.ItemRegistry;

/// Its CookingBookCategory is food, blocks or misc as any cooking recipe's, but its book category
/// is the campfire's whichever it names. Its time is 100 ticks when none is given.
const campfire_type: recipes.Type = .{
    .name = "minecraft:campfire_cooking",
    .categories = &.{
        .{ .name = "misc", .category = .campfire },
        .{ .name = "food", .category = .campfire },
        .{ .name = "blocks", .category = .campfire },
    },
    .ticks = 100,
};

pub const CampfireRecipes = struct {
    pub const id = "minecraft:campfire_recipes";
    pub const Definitions = struct {};
    pub const Data = struct { table: recipes.CookingTable, inputs: recipes.PropertySet };
    pub const Dependencies = struct { items: *ItemRegistry, recipes: *Recipes, book: *RecipeBookRegistry };
    pub const Configuration = registry.Registry(CampfireRecipes).Configuration;
    registry: registry.Registry(CampfireRecipes),
    deps: Dependencies,
    /// By input item, RecipeManager.getRecipeFor's: the first by name that takes it.
    table: recipes.CookingTable,
    inputs: recipes.PropertySet,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*CampfireRecipes {
        const self = try allocator.create(CampfireRecipes);
        self.deps = deps;
        try registry.Registry(CampfireRecipes).init(self, allocator, configuration);
        // Compiled again from what is staged, so a recipe this type refuses refuses the change.
        try deps.items.registry.addFollower(self);
        try deps.recipes.registry.addFollower(self);
        try deps.book.addSource(.{ .context = self, .part = part });
        try self.registry.addFollower(deps.book);
        return self;
    }

    fn part(context: *const anyopaque) RecipeBookRegistry.Part {
        const self: *const CampfireRecipes = @ptrCast(@alignCast(context));
        return .{ .book = self.table.book, .alternatives = self.table.alternatives, .property_sets = (&self.inputs)[0..1] };
    }

    /// CampfireBlockEntity cooks with nothing but a recipe's result and time, so none carries a
    /// callback, and the experience the book shows is never given.
    pub fn compile(self: *CampfireRecipes, allocator: std.mem.Allocator, scratch: std.mem.Allocator, _: Definitions) !Data {
        const table = try self.prepare(allocator, scratch, self.deps.recipes.entries);
        return .{ .table = table.cookingTable(), .inputs = try recipes.propertySet(allocator, "minecraft:campfire_input", table.recipes) };
    }

    fn prepare(self: *const CampfireRecipes, allocator: std.mem.Allocator, scratch: std.mem.Allocator, entries: []const recipes.Entry) !recipes.Prepared {
        return recipes.prepare(allocator, scratch, &self.deps.items.tags, game_data.registry.item_names, .{
            .types = &.{campfire_type},
            .tables = .cooking,
            .station = @intCast(game_data.registry.itemId("minecraft:campfire").?),
            .properties = self.deps.items.properties,
            .item_remainders = self.deps.items.remainders,
        }, entries);
    }

    pub fn close(self: *CampfireRecipes, _: *lightning_rod.Closing) void {
        self.registry.close();
    }
};
