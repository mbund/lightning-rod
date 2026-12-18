//! Every recipe the server is given, of every type, from datapacks and plugins alike. The plugin of
//! each type compiles its own from here, and a recipe whose type no plugin takes is passed by, as
//! vanilla passes by a recipe of a serializer it does not know. Each type follows this registry,
//! so it compiles what is staged, and one that refuses a recipe refuses the change whole.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const registry = @import("vanilla_content").registry;
const values = @import("vanilla_content").content_values;
const recipes = @import("recipes.zig");

pub const Recipes = struct {
    pub const id = "minecraft:recipes";
    pub const Definitions = struct { recipes: []const recipes.Entry = &.{} };
    pub const Data = struct { entries: []const recipes.Entry };
    pub const Configuration = registry.Registry(Recipes).Configuration;
    registry: registry.Registry(Recipes),
    entries: []const recipes.Entry,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration) !*Recipes {
        const self = try allocator.create(Recipes);
        try registry.Registry(Recipes).init(self, allocator, configuration, &.{});
        return self;
    }

    pub fn addRecipes(self: *Recipes, entries: []const recipes.Entry) !void {
        try self.registry.add(.{ .recipes = entries });
    }

    pub fn compile(_: *Recipes, allocator: std.mem.Allocator, _: std.mem.Allocator, definitions: Definitions) !Data {
        for (definitions.recipes) |entry| if (entry.type.len == 0) return error.InvalidRecipe;
        return .{ .entries = try values.clone(allocator, definitions.recipes, 0) };
    }

    pub fn close(self: *Recipes, _: *lightning_rod.Closing) void {
        self.registry.close();
    }
};
