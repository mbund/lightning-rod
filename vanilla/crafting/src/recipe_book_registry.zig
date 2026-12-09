const std = @import("std");
const lightning_rod = @import("lightning_rod");
const game_data = @import("game_data");
const registry = @import("vanilla_content").registry;
const recipes = @import("recipes.zig");
const ItemRegistry = @import("vanilla_items").item_registry.ItemRegistry;
const unlocks = @import("recipe_unlocks.zig");

/// The recipe book: what each recipe type's plugin gives it, sorted by name and grouped, and the
/// advancements that unlock them. It knows no type, only what is given.
pub const RecipeBookRegistry = struct {
    pub const id = "minecraft:recipe_unlocks";
    pub const Definitions = struct { unlocks: []const unlocks.Definition = &.{} };
    pub const Data = struct { table: recipes.BookTable, unlocks: unlocks.Rules };
    pub const Dependencies = struct { items: *ItemRegistry };
    pub const Configuration = registry.Registry(RecipeBookRegistry).Configuration;
    /// What a recipe type gives the book: its entries, the alternatives their ingredients index, and
    /// the property sets clients are told.
    pub const Part = struct { book: []const recipes.BookEntry, alternatives: []const u32, property_sets: []const recipes.PropertySet = &.{} };
    /// A recipe type's plugin, which calls refresh whenever its part changes.
    pub const Source = struct { context: *const anyopaque, part: *const fn (*const anyopaque) Part };
    registry: registry.Registry(RecipeBookRegistry),
    deps: Dependencies,
    sources: std.ArrayList(Source),
    allocator: std.mem.Allocator,
    table: recipes.BookTable,
    unlocks: unlocks.Rules,
    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*RecipeBookRegistry {
        const self = try allocator.create(RecipeBookRegistry);
        self.deps = deps;
        self.sources = .empty;
        self.allocator = allocator;
        try registry.Registry(RecipeBookRegistry).init(self, allocator, configuration);
        try deps.items.registry.addFollower(self);
        return self;
    }
    pub fn addDefinitions(self: *RecipeBookRegistry, entries: []const unlocks.Definition) !void {
        try self.registry.add(.{ .unlocks = entries });
    }
    /// Takes a recipe type's part into the book, from now on.
    pub fn addSource(self: *RecipeBookRegistry, source: Source) !void {
        try self.sources.append(self.allocator, source);
        try self.refresh();
    }
    pub fn refresh(self: *RecipeBookRegistry) !void {
        try self.registry.refresh();
    }
    pub fn compile(self: *RecipeBookRegistry, allocator: std.mem.Allocator, scratch: std.mem.Allocator, definitions: Definitions) !Data {
        var entry_count: usize = 0;
        var alternative_count: usize = 0;
        var set_count: usize = 0;
        for (self.sources.items) |source| {
            const part = source.part(source.context);
            entry_count += part.book.len;
            alternative_count += part.alternatives.len;
            set_count += part.property_sets.len;
        }
        const entries = try allocator.alloc(recipes.BookEntry, entry_count);
        const alternatives = try allocator.alloc(u32, alternative_count);
        const property_sets = try allocator.alloc(recipes.PropertySet, set_count);
        var entry_at: usize = 0;
        var alternative_at: usize = 0;
        var set_at: usize = 0;
        // Each part's ingredients index its own alternatives, which follow those of the parts before.
        for (self.sources.items) |source| {
            const part = source.part(source.context);
            for (part.book, entries[entry_at..][0..part.book.len]) |entry, *placed| {
                placed.* = entry;
                const ingredients = try allocator.dupe(recipes.BookIngredient, entry.ingredients);
                for (ingredients) |*ingredient| ingredient.ingredient.offset += @intCast(alternative_at);
                placed.ingredients = ingredients;
            }
            @memcpy(alternatives[alternative_at..][0..part.alternatives.len], part.alternatives);
            @memcpy(property_sets[set_at..][0..part.property_sets.len], part.property_sets);
            entry_at += part.book.len;
            alternative_at += part.alternatives.len;
            set_at += part.property_sets.len;
        }
        std.mem.sortUnstable(recipes.BookEntry, entries, {}, struct {
            fn less(_: void, a: recipes.BookEntry, b: recipes.BookEntry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        for (entries, 0..) |*entry, index| {
            if (index > 0 and std.mem.eql(u8, entries[index - 1].name, entry.name)) return error.DuplicateRecipe;
            entry.group_id = 0;
            if (entry.group.len == 0) continue;
            entry.group_id = @intCast(index + 1);
            for (entries[0..index]) |previous| if (entry.category == previous.category and std.mem.eql(u8, entry.group, previous.group)) {
                entry.group_id = previous.group_id;
                break;
            };
        }
        const table: recipes.BookTable = .{
            .book = entries,
            .alternatives = alternatives,
            .remainders = self.deps.items.remainders,
            .property_sets = property_sets,
        };
        return .{ .table = table, .unlocks = try unlocks.Rules.prepare(allocator, scratch, definitions.unlocks, table.book, &self.deps.items.tags) };
    }
    pub fn close(self: *RecipeBookRegistry, _: *lightning_rod.Closing) void {
        self.registry.close();
    }
};
