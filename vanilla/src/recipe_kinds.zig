//! Vanilla's recipe types, set up on prepared content outside a simulation, as tests, benches and
//! the importer use them. A simulation has them as plugins instead.

const std = @import("std");
const provider = @import("vanilla_definitions").definition_provider;
const Crafting = @import("vanilla_crafting").crafting_registry.Crafting;
const Furnaces = @import("vanilla_furnaces").furnaces.Furnaces;
const CampfireRecipes = @import("vanilla_campfires").campfire_recipes.CampfireRecipes;

pub const RecipeKinds = struct {
    crafting: *Crafting,
    furnaces: *Furnaces,
    campfires: *CampfireRecipes,

    pub fn init(allocator: std.mem.Allocator, content: provider.Dependencies) !RecipeKinds {
        return .{
            .crafting = try Crafting.init(allocator, .{}, .{ .items = content.items, .recipes = content.recipes, .book = content.book }),
            .furnaces = try Furnaces.init(allocator, .{}, .{ .items = content.items, .recipes = content.recipes, .book = content.book, .loot = content.loot }),
            .campfires = try CampfireRecipes.init(allocator, .{}, .{ .items = content.items, .recipes = content.recipes, .book = content.book }),
        };
    }
};
