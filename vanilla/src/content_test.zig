//! Content composition: native vanilla definitions, plugin registrations, datapacks and client
//! registries, each registration staged whole and committed or cancelled.

const std = @import("std");
const game_data = @import("game_data");
const lightning_rod = @import("lightning_rod");
const protocols = @import("minecraft_packets").protocols;
const vanilla = @import("lib.zig");
const defaults = @import("vanilla_definitions").defaults;
const provider = @import("vanilla_definitions").definition_provider;
const Datapacks = @import("vanilla_definitions").datapacks.Datapacks;
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;
const Registries = @import("vanilla_content").content_registries.Registries;
const native_nbt = @import("vanilla_content").native_nbt;
const crafting = @import("vanilla_crafting").crafting;
const fuel = @import("vanilla_crafting").fuel;
const Enchantments = @import("vanilla_items").enchantments.Enchantments;
const item_data = @import("vanilla_items").item_data;
const loot = @import("vanilla_items").loot;
const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;

fn item(name: []const u8) u32 {
    return @intCast(game_data.registry.itemId(name).?);
}

/// Writes a file under the directory, making its parents.
fn write(directory: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try directory.createDirPath(std.testing.io, parent);
    try directory.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

/// Where a test directory is, as datapack sources name it.
fn packPath(allocator: std.mem.Allocator, directory: *const std.testing.TmpDir, sub_path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}{s}{s}", .{ &directory.sub_path, if (sub_path.len == 0) "" else "/", sub_path });
}

const pack_meta = "{\"pack\":{\"pack_format\":81,\"description\":\"test\"}}";

test "vanilla content composes without the datapack plugin and configures every client" {
    try std.testing.expect(lightning_rod.plugin.indexOfId(@TypeOf(vanilla.plugins()), "minecraft:datapacks") == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Recipe types set up before the vanilla definitions compile them when they arrive, and the
    // book holds what the recipe types give it.
    const content = try provider.prepare(allocator);
    const kinds = try RecipeKinds.init(allocator, content);
    _ = try defaults.Vanilla.init(allocator, content);
    try std.testing.expect(content.book.table.book.len > 100);
    try std.testing.expect(kinds.crafting.table.book.len > 100);
    try std.testing.expect(kinds.crafting.table.crafting.len > 100);
    try std.testing.expect(kinds.furnaces.table.book.len > 10);
    try std.testing.expect(content.items.tags.find("minecraft:logs") != null);
    try std.testing.expectEqual(@as(u16, 24), (try content.dimensions.dimension("minecraft:overworld")).section_count);
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    try std.testing.expect(content.loot.tables.blocks[game_data.registry.block_state_to_block[stone]] != null);
    try std.testing.expect(content.enchantments.effects.values.len > 0);
    try std.testing.expect(content.book.unlocks.rules.len > 100);
    var selected = try protocols.Default.init(allocator);
    try provider.configureProtocols(content, protocols.Default, allocator, &selected);
}

test "registries start empty, keep each owner's registrations and accept native ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const content = try provider.prepare(allocator);
    const kinds = try RecipeKinds.init(allocator, content);
    // Client configuration does not install vanilla gameplay definitions.
    var selected = try protocols.Default.init(allocator);
    try provider.configureProtocols(content, protocols.Default, allocator, &selected);
    try std.testing.expectEqual(@as(usize, 0), content.book.table.book.len);
    try std.testing.expectEqual(@as(usize, 0), kinds.crafting.table.book.len);
    try std.testing.expectEqual(@as(usize, 0), kinds.crafting.table.crafting.len);
    try std.testing.expectEqual(@as(usize, 0), content.loot.tables.named.count());
    // Fuels are the furnace's own, as in vanilla, but nothing cooks without recipes.
    for (kinds.furnaces.table.recipes) |recipe| try std.testing.expect(recipe == null);
    for (content.book.table.remainders) |remainder| try std.testing.expect(remainder == null);
    try std.testing.expectError(error.UnknownDimension, content.dimensions.dimension("minecraft:overworld"));

    // A failed recipe registration leaves what other owners registered.
    const paper = item("minecraft:paper");
    try content.items.addDefinitions(.{ .items = &.{.{ .name = "minecraft:paper", .stack_size = 8 }} });
    try kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:paper" }, .ticks = 37 }});
    const before = kinds.crafting.table.book.ptr;
    try std.testing.expectError(error.InvalidRecipeResult, content.recipes.addRecipes(&.{.{ .name = "test:oversized", .type = "minecraft:crafting_shapeless", .definition = .{ .shapeless = .{
        .ingredients = &.{.{ .item = "minecraft:dirt" }},
        .result = .{ .item = "minecraft:paper", .count = 9 },
    } } }}));
    try std.testing.expectEqual(before, kinds.crafting.table.book.ptr);
    try std.testing.expectEqual(@as(usize, 0), kinds.crafting.table.book.len);
    try std.testing.expectEqual(@as(u32, 37), kinds.furnaces.table.fuels[paper].ticks);
    try std.testing.expectEqual(@as(u16, 8), content.items.properties[paper].stack_size);

    _ = try provider.register(content, allocator, .{
        .tags = &.{.{ .registry = "minecraft:item", .name = "test:fuels", .values = &.{ .{ .id = "minecraft:paper" }, .{ .id = "minecraft:stick" } } }},
        .remainders = &.{.{ .input = .{ .item = "minecraft:paper" }, .item = "minecraft:glass_bottle" }},
        .recipes = &.{
            .{ .name = "test:craft", .type = "minecraft:crafting_shapeless", .definition = .{ .shapeless = .{ .ingredients = &.{.{ .item = "minecraft:dirt" }}, .result = .{ .item = "minecraft:diamond" } } } },
            .{ .name = "test:cook", .type = "minecraft:smelting", .definition = .{ .cooking = .{ .input = .{ .item = "minecraft:stone" }, .result = .{ .item = "minecraft:emerald" }, .ticks = 7 } } },
        },
    }, null);
    // Fuels are the furnace's own, vanilla's from the start, and changed through it.
    try kinds.furnaces.addFuels(&.{.{ .input = .{ .tag = "test:fuels" }, .ticks = 37 }});
    const stick = item("minecraft:stick");
    try std.testing.expectEqual(@as(u32, 37), kinds.furnaces.table.fuels[paper].ticks);
    try std.testing.expectEqual(@as(u32, 37), kinds.furnaces.table.fuels[stick].ticks);
    try std.testing.expectEqual(@as(u32, 1600), kinds.furnaces.table.fuels[item("minecraft:coal")].ticks);
    try std.testing.expectEqual(@as(?u32, item("minecraft:glass_bottle")), content.book.table.remainders[paper]);
    try std.testing.expectEqualStrings("test:craft", kinds.crafting.table.matches(&.{ item("minecraft:dirt"), null, null, null }, 2).?.name);
    try std.testing.expectEqual(@as(u32, 7), kinds.furnaces.table.recipes[item("minecraft:stone")].?.ticks);
    _ = try provider.register(content, allocator, .{ .remainders = &.{.{ .input = .{ .item = "minecraft:paper" }, .item = null }} }, null);
    try kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:paper" }, .ticks = 0 }});
    try std.testing.expectEqual(@as(u32, 0), kinds.furnaces.table.fuels[paper].ticks);
    try std.testing.expectEqual(@as(u32, 37), kinds.furnaces.table.fuels[stick].ticks);
    try std.testing.expect(content.book.table.remainders[paper] == null);
}

test "native exclusions affect only earlier contributions and cancellation restores them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = (try provider.prepare(arena.allocator())).items;
    const paper = item("minecraft:paper");
    const diamond = item("minecraft:diamond");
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

test "native contributions preserve source order, resolve current tags and reject invalid content whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const content = try defaults.prepare(allocator);
    const kinds = try RecipeKinds.init(allocator, content);
    const reward: loot.TableDefinition = .{ .pools = &.{.{ .entries = &.{.{ .kind = .{ .item = item("minecraft:diamond") } }} }} };
    const source = try provider.register(content, allocator, .{
        .tags = &.{.{ .registry = "minecraft:item", .name = "test:ingredients", .values = &.{.{ .id = "minecraft:paper" }} }},
        .recipes = &.{.{ .name = "test:craft", .type = "minecraft:crafting_shapeless", .definition = .{ .shapeless = .{ .ingredients = &.{.{ .tag = "test:ingredients" }}, .result = .{ .item = "minecraft:diamond" } } } }},
        .dimension_types = &.{.{ .name = "test:sky", .definition = .{ .height = 256, .logical_height = 256 } }},
        .loot_tables = &.{.{ .name = "test:reward", .table = reward }},
    }, null);
    const paper = item("minecraft:paper");
    const emerald = item("minecraft:emerald");
    try std.testing.expect(content.items.tags.contains(content.items.tags.find("test:ingredients").?, paper));
    try std.testing.expect(content.loot.tables.get("test:reward") != null);
    try std.testing.expectEqual(@as(u16, 16), (try content.dimensions.dimension("test:sky")).section_count);
    _ = try provider.register(content, allocator, .{ .tags = &.{.{ .registry = "minecraft:item", .name = "test:ingredients", .replace = true, .values = &.{.{ .id = "minecraft:emerald" }} }} }, null);
    _ = try provider.register(content, allocator, .{
        .tags = &.{.{ .registry = "minecraft:item", .name = "test:ingredients", .values = &.{.{ .id = "minecraft:diamond" }} }},
        .recipes = &.{.{ .name = "test:craft", .type = "minecraft:crafting_shapeless", .definition = .{ .shapeless = .{ .ingredients = &.{.{ .tag = "test:ingredients" }}, .result = .{ .item = "minecraft:diamond" } } } }},
    }, source);
    const tag = content.items.tags.find("test:ingredients").?;
    try std.testing.expect(!content.items.tags.contains(tag, paper));
    try std.testing.expect(content.items.tags.contains(tag, emerald));
    try std.testing.expect(kinds.crafting.table.matches(&.{ emerald, null, null, null }, 2) != null);
    try std.testing.expect(kinds.crafting.table.matches(&.{ paper, null, null, null }, 2) == null);
    try std.testing.expectError(error.InvalidDimension, provider.register(content, allocator, .{ .dimension_types = &.{.{ .name = "test:invalid", .definition = .{ .height = 17 } }} }, null));
    try std.testing.expect(content.items.tags.contains(content.items.tags.find("test:ingredients").?, emerald));
    // Loot references are checked for cycles before anything is published.
    const first: loot.TableDefinition = .{ .pools = &.{.{ .entries = &.{.{ .kind = .{ .table = "test:second" } }} }} };
    const second: loot.TableDefinition = .{ .pools = &.{.{ .entries = &.{.{ .kind = .{ .table = "test:first" } }} }} };
    const book = content.book.table.book.ptr;
    try std.testing.expectError(error.LootTableCycle, provider.register(content, allocator, .{ .loot_tables = &.{ .{ .name = "test:first", .table = first }, .{ .name = "test:second", .table = second } } }, null));
    try std.testing.expectEqual(book, content.book.table.book.ptr);
    var selected = try protocols.Default.init(allocator);
    try provider.configureProtocols(content, protocols.Default, allocator, &selected);
}

test "custom registry entries need a presentation every client knows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const content = try defaults.prepare(allocator);
    const native = try native_nbt.encode(allocator, .{
        .sound_event = @as([]const u8, "test:new_sound"),
        .description = @as([]const u8, "Custom song"),
        .length_in_seconds = @as(f64, 1),
        .comparator_output = @as(i32, 1),
    });
    _ = try provider.register(content, allocator, .{ .registries = &.{.{ .registry = "minecraft:jukebox_song", .name = "test:song", .nbt = native }} }, null);
    var selected = try protocols.Default.init(allocator);
    try std.testing.expectError(error.UnsupportedClientSound, provider.configureProtocols(content, protocols.Default, allocator, &selected));
    const fallback = try native_nbt.encode(allocator, .{
        .sound_event = @as([]const u8, "minecraft:block.note_block.harp"),
        .description = @as([]const u8, "Custom song"),
        .length_in_seconds = @as(f64, 1),
        .comparator_output = @as(i32, 1),
    });
    var presentations: [protocols.Default.versions.len]Registries.Presentation = undefined;
    inline for (protocols.Default.versions, &presentations) |Version, *entry| entry.* = .{
        .protocol = Version.protocol_number,
        .registry = "minecraft:jukebox_song",
        .name = "test:song",
        .nbt = fallback,
    };
    _ = try provider.register(content, allocator, .{ .client_registries = &presentations }, null);
    try provider.configureProtocols(content, protocols.Default, allocator, &selected);
    for (&selected.values) |*version| _ = try version.registryId("minecraft:jukebox_song", "test:song");
    try std.testing.expectEqualSlices(u8, native, content.client.client.get("minecraft:jukebox_song").?.get("test:song").?.nbt);
    const original = content.book.table.book.ptr;
    try std.testing.expectError(error.UnknownRegistryEntry, provider.register(content, allocator, .{ .client_registries = &.{.{
        .protocol = protocols.Default.versions[0].protocol_number,
        .registry = "minecraft:jukebox_song",
        .name = "test:missing",
        .nbt = fallback,
    }} }, null));
    try std.testing.expectEqual(original, content.book.table.book.ptr);
}

test "vanilla campfires cook what their recipes name, in their time, and the client is told what they take" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const content = try defaults.prepare(arena.allocator());
    const kinds = try RecipeKinds.init(arena.allocator(), content);
    const furnace = &kinds.furnaces.table;
    const campfire = &kinds.campfires.table;
    const beef = item("minecraft:beef");
    const cobblestone = item("minecraft:cobblestone");
    try std.testing.expectEqual(item("minecraft:cooked_beef"), campfire.recipes[beef].?.output);
    try std.testing.expectEqual(@as(u32, 600), campfire.recipes[beef].?.ticks);
    try std.testing.expectEqual(@as(u32, 200), furnace.recipes[beef].?.ticks);
    // Furnaces smelt stone, campfires only cook.
    try std.testing.expect(furnace.recipes[cobblestone] != null and campfire.recipes[cobblestone] == null);
    // Each type tells clients what its blocks take.
    const sets = content.book.table.property_sets;
    try std.testing.expectEqual(@as(usize, 2), sets.len);
    for (sets) |set| {
        try std.testing.expect(std.mem.indexOfScalar(u32, set.items, beef) != null);
        try std.testing.expectEqual(std.mem.eql(u8, set.name, "minecraft:furnace_input"), std.mem.indexOfScalar(u32, set.items, cobblestone) != null);
    }
    // The book lists it at a campfire, with the experience it shows, and an advancement unlocks it.
    const book = content.book.table.book;
    const listed = for (book, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.name, "minecraft:cooked_beef_from_campfire_cooking")) break index;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(item("minecraft:campfire"), book[listed].station);
    try std.testing.expectEqual(@as(@TypeOf(book[listed].category), .campfire), book[listed].category);
    try std.testing.expectEqual(@as(@TypeOf(book[listed].layout), .cooking), book[listed].layout);
    try std.testing.expectEqual(@as(f32, 0.35), book[listed].experience);
    try std.testing.expectEqual(@as(u32, 600), book[listed].ticks);
    const unlocked = for (content.book.unlocks.rules) |rule| {
        if (std.mem.indexOfScalar(u32, rule.recipes, @intCast(listed)) != null) break true;
    } else false;
    try std.testing.expect(unlocked);
}

test "vanilla block loot uses state conditions silk touch and random count functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const content = try defaults.prepare(arena.allocator());
    const Case = struct { block: []const u8, output: []const u8, minimum: u16 = 1, maximum: u16 = 1, silk: bool = false, fortune: u32 = 0 };
    for ([_]Case{
        .{ .block = "minecraft:stone", .output = "minecraft:cobblestone" },
        .{ .block = "minecraft:stone", .output = "minecraft:stone", .silk = true },
        .{ .block = "minecraft:clay", .output = "minecraft:clay_ball", .minimum = 4, .maximum = 4 },
        .{ .block = "minecraft:clay", .output = "minecraft:clay", .silk = true },
        .{ .block = "minecraft:bookshelf", .output = "minecraft:book", .minimum = 3, .maximum = 3 },
        .{ .block = "minecraft:oak_slab[type=double,waterlogged=false]", .output = "minecraft:oak_slab", .minimum = 2, .maximum = 2 },
        .{ .block = "minecraft:diamond_ore", .output = "minecraft:diamond", .maximum = 4, .fortune = 3 },
        .{ .block = "minecraft:lapis_ore", .output = "minecraft:lapis_lazuli", .minimum = 4, .maximum = 9 },
        .{ .block = "minecraft:nether_gold_ore", .output = "minecraft:gold_nugget", .minimum = 2, .maximum = 6 },
        .{ .block = "minecraft:sculk", .output = "minecraft:sculk", .silk = true },
    }) |case| {
        var random: JavaRandom = .init(7);
        var enchantment_bytes: [128]u8 = undefined;
        var enchantments: [1]Enchantments.Entry = .{.{ .name = if (case.silk) "minecraft:silk_touch" else "minecraft:fortune", .level = if (case.silk) 1 else case.fortune }};
        const enchantment_data = try Enchantments.encode(&enchantments, &enchantment_bytes);
        var tool_bytes: [256]u8 = undefined;
        @memcpy(tool_bytes[0..4], "LRI2");
        std.mem.writeInt(u32, tool_bytes[4..8], item("minecraft:diamond_pickaxe"), .little);
        std.mem.writeInt(u16, tool_bytes[8..10], 1, .little);
        std.mem.writeInt(u64, tool_bytes[10..18], item_data.key(.enchantments), .little);
        std.mem.writeInt(u32, tool_bytes[18..22], @intCast(enchantment_data.len), .little);
        @memcpy(tool_bytes[22..][0..enchantment_data.len], enchantment_data);
        const view = try item_data.View.parse(tool_bytes[0 .. 22 + enchantment_data.len]);
        const state_id: u16 = @intCast(game_data.registry.blockStateId(case.block).?);
        const table = content.loot.tables.blocks[game_data.registry.block_state_to_block[state_id]].?;
        var maximum_seen: u16 = 0;
        for (0..64) |_| {
            var buffer: [16384]u8 = undefined;
            var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
            var output: [loot.maximum_drops]loot.Drop = undefined;
            const drops = try table.evaluate(&.{ .items = content.items, .state = state_id, .tool = view, .random = &random, .scratch = &scratch }, &output);
            try std.testing.expectEqual(@as(usize, 1), drops.len);
            try std.testing.expectEqual(item(case.output), drops[0].kind);
            try std.testing.expect(drops[0].count >= case.minimum and drops[0].count <= case.maximum);
            maximum_seen = @max(maximum_seen, drops[0].count);
        }
        if (case.fortune != 0) try std.testing.expect(maximum_seen > 1);
    }
}

const DefaultFuel = struct {
    pub const Parameters = struct {};
    pub fn prepare(_: *DefaultFuel, _: *const Parameters, context: *const fuel.Context) !?fuel.Plan {
        return .{ .properties = context.standard };
    }
};

test "fuel callbacks inherit declarative defaults and later declarative rules replace callbacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const content = try provider.prepare(allocator);
    const kinds = try RecipeKinds.init(allocator, content);
    _ = try defaults.Vanilla.init(allocator, content);
    const coal = item("minecraft:coal");
    var owner: DefaultFuel = .{};
    try kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:coal" }, .callback = try fuel.Handler(DefaultFuel, DefaultFuel.Parameters, DefaultFuel.prepare).define(allocator, &owner, .{}) }});
    try std.testing.expectEqual(@as(u32, 1600), kinds.furnaces.table.fuels[coal].ticks);
    try std.testing.expect(kinds.furnaces.table.fuels[coal].callback != null);
    try kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:coal" }, .ticks = 7 }});
    try std.testing.expectEqual(@as(u32, 7), kinds.furnaces.table.fuels[coal].ticks);
    try std.testing.expect(kinds.furnaces.table.fuels[coal].callback == null);
    try std.testing.expectError(error.InvalidFuelDefinition, kinds.furnaces.addFuels(&.{.{ .input = .{ .item = "minecraft:coal" } }}));
    try std.testing.expectEqual(@as(u32, 7), kinds.furnaces.table.fuels[coal].ticks);
}

test "native Zig loot handlers compose and own their parameters" {
    const Gate = struct {
        pub const kind: loot.Kind = .condition;
        pub const Parameters = struct { player: u128 };
        pub fn matches(_: *const @This(), parameters: *const Parameters, context: *const loot.Context) !bool {
            return context.player == parameters.player;
        }
    };
    const Multiply = struct {
        pub const kind: loot.Kind = .function;
        pub const Parameters = struct { multiplier: u16 };
        pub fn apply(_: *const @This(), parameters: *const Parameters, _: *const loot.Context, stack: *loot.Stack) !void {
            stack.count *|= parameters.multiplier;
        }
    };
    const Generate = struct {
        pub const kind: loot.Kind = .entry;
        pub const Parameters = struct { count: u16 };
        pub fn generate(_: *const @This(), parameters: *const Parameters, _: *const loot.Context, output: *loot.Output) !void {
            try output.append(.{ .kind = item("minecraft:paper"), .count = parameters.count });
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const gate: Gate = .{};
    const multiply: Multiply = .{};
    const generate: Generate = .{};
    const content = try defaults.prepare(allocator);
    {
        var temporary = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer temporary.deinit();
        const scratch = temporary.allocator();
        const table: loot.TableDefinition = .{
            .pools = &.{.{
                .conditions = &.{.{ .custom = try loot.Implementation(Gate).define(scratch, &gate, .{ .player = 7 }) }},
                .entries = &.{.{ .kind = .{ .custom = try loot.Implementation(Generate).define(scratch, &generate, .{ .count = 40 }) }, .functions = &.{.{ .operation = .{ .custom = try loot.Implementation(Multiply).define(scratch, &multiply, .{ .multiplier = 2 }) } }} }},
                .functions = &.{.{ .operation = .{ .count = .{ .value = .{ .constant = 1 }, .add = true } } }},
            }},
            .functions = &.{.{ .operation = .{ .custom = try loot.Implementation(Multiply).define(scratch, &multiply, .{ .multiplier = 2 }) } }},
        };
        _ = try provider.register(content, allocator, .{ .loot_tables = &.{.{ .name = "test:reward", .table = table }} }, null);
    }
    var random: JavaRandom = .init(7);
    var bytes: [8192]u8 = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(&bytes);
    var output: [3]loot.Drop = undefined;
    const table = content.loot.tables.get("test:reward").?;
    var context: loot.Context = .{ .items = content.items, .player = 7, .random = &random, .scratch = &scratch };
    const drops = try table.evaluate(&context, &output);
    try std.testing.expectEqual(@as(usize, 3), drops.len);
    try std.testing.expectEqual(@as(u16, 34), drops[2].count);
    scratch.reset();
    try std.testing.expectError(error.LootCapacity, table.evaluate(&context, output[0..2]));
    context.player = 8;
    scratch.reset();
    try std.testing.expectEqual(@as(usize, 0), (try table.evaluate(&context, &output)).len);
}

const Reward = struct {
    pub const id = "test:reward";
    pub const kind: loot.Kind = .function;
    pub const Parameters = struct { count: u16 };
    pub fn apply(_: *const Reward, parameters: *const Parameters, context: *const loot.Context, stack: *loot.Stack) !void {
        if (context.player != 7) return error.LootContextMissing;
        stack.count = parameters.count;
    }
};

const CustomRecipe = struct {
    pub const id = "test:custom";
    pub const Parameters = struct { label: []const u8 };
    pub fn prepare(_: *CustomRecipe, parameters: *const Parameters, _: *const crafting.Context) !?crafting.Implementation(CustomRecipe).Prepared {
        if (!std.mem.eql(u8, parameters.label, "owned")) return error.InvalidParameters;
        return null;
    }
};

test "datapacks register files through native APIs and preserve ownership" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    try write(directory.dir, "pack.mcmeta", pack_meta);
    try write(directory.dir, "data/test/recipe/custom.json", "{\"type\":\"test:custom\",\"label\":\"owned\"}");
    try write(directory.dir, "data/test/tags/item/ingredients.json", "{\"values\":[\"minecraft:paper\",{\"id\":\"test:absent\",\"required\":false}]}");
    try write(directory.dir, "data/test/loot_table/reward.json", "{\"pools\":[{\"rolls\":1,\"entries\":[{\"type\":\"minecraft:item\",\"name\":\"minecraft:diamond\"}]}],\"functions\":[{\"function\":\"test:reward\",\"count\":128}]}");
    try write(directory.dir, "data/test/dimension_type/sky.json", "{\"min_y\":0,\"height\":256,\"logical_height\":256}");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try packPath(allocator, &directory, "");
    const content = try defaults.prepare(allocator);
    const packs = try Datapacks.init(allocator, std.testing.io, .{}, content);
    const reward: Reward = .{};
    var recipe: CustomRecipe = .{};
    try packs.add(.{ .sources = &.{.{ .directory = path }}, .recipe_types = &.{Datapacks.Recipe(CustomRecipe).register(&recipe)}, .loot_types = &.{Datapacks.Loot(Reward).register(&reward)} });
    const paper = item("minecraft:paper");
    try std.testing.expect(content.items.tags.contains(content.items.tags.find("test:ingredients").?, paper));
    try std.testing.expectEqual(@as(u16, 16), (try content.dimensions.dimension("test:sky")).section_count);
    _ = try provider.register(content, allocator, .{ .tags = &.{.{ .registry = "minecraft:item", .name = "test:ingredients", .replace = true, .values = &.{.{ .id = "minecraft:diamond" }} }} }, null);
    // Re-decoding the same files must not move their priority after native registrations.
    try packs.add(.{});
    try std.testing.expect(!content.items.tags.contains(content.items.tags.find("test:ingredients").?, paper));
    var random: JavaRandom = .init(7);
    var bytes: [8192]u8 = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(&bytes);
    var drops: [2]loot.Drop = undefined;
    const output = try content.loot.tables.get("test:reward").?.evaluate(&.{ .items = content.items, .player = 7, .random = &random, .scratch = &scratch }, &drops);
    try std.testing.expectEqual(@as(usize, 2), output.len);
    try std.testing.expectEqual(@as(u16, 64), output[1].count);
    var selected = try protocols.Default.init(allocator);
    try provider.configureProtocols(content, protocols.Default, allocator, &selected);
    for (&selected.values) |*version| _ = try version.registryId("minecraft:dimension_type", "test:sky");
    try write(directory.dir, "data/test/tags/item/ingredients.json", "{\"values\":[{\"id\":17}]}");
    const fresh = try Datapacks.init(allocator, std.testing.io, .{}, content);
    const before = content.loot.tables.get("test:reward").?;
    try std.testing.expectError(error.InvalidDefinition, fresh.add(.{ .sources = &.{.{ .directory = path }} }));
    try std.testing.expectEqual(before, content.loot.tables.get("test:reward").?);
}

test "empty datapack collections do not rebuild native content" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const content = try defaults.prepare(allocator);
    const original = content.book.table.book.ptr;
    const packs = try Datapacks.init(allocator, std.testing.io, .{ .sources = &.{.{ .collection = try packPath(allocator, &directory, "") }} }, content);
    try std.testing.expectEqual(original, content.book.table.book.ptr);
    try std.testing.expect(packs.source == null);
}

test "mixed pack formats share native compilation and preserve layer formats after registration" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]u32{ 48, 71, 81 }) |format| {
        try write(directory.dir, try std.fmt.allocPrint(allocator, "{d}/pack.mcmeta", .{format}), try std.fmt.allocPrint(allocator, "{{\"pack\":{{\"pack_format\":{d},\"description\":\"test\"}}}}", .{format}));
        const ingredient = if (format == 48) "{\"tag\":\"test:ingredients\"}" else "\"#test:ingredients\"";
        const components = if (format == 48)
            \\"minecraft:custom_name":"{\"text\":\"Reward\"}","minecraft:enchantments":{"levels":{"minecraft:mending":1}}
        else
            \\"minecraft:custom_name":{"text":"Reward"},"minecraft:enchantments":{"minecraft:mending":1}
        ;
        const recipe = try std.fmt.allocPrint(allocator, "{{\"type\":\"minecraft:crafting_shapeless\",\"ingredients\":[{s}],\"result\":{{\"id\":\"minecraft:diamond\",\"components\":{{{s}}}}}}}", .{ ingredient, components });
        try write(directory.dir, try std.fmt.allocPrint(allocator, "{d}/data/test/recipe/reward_{d}.json", .{ format, format }), recipe);
        try write(directory.dir, try std.fmt.allocPrint(allocator, "{d}/data/test/tags/item/ingredients.json", .{format}), "{\"values\":[\"minecraft:paper\"]}");
        try write(directory.dir, try std.fmt.allocPrint(allocator, "{d}/data/test/loot_table/reward_{d}.json", .{ format, format }), "{\"pools\":[{\"rolls\":1,\"entries\":[{\"type\":\"minecraft:item\",\"name\":\"minecraft:diamond\"}]}]}");
        try write(directory.dir, try std.fmt.allocPrint(allocator, "{d}/data/test/dimension_type/sky_{d}.json", .{ format, format }), "{\"min_y\":0,\"height\":256,\"logical_height\":256}");
    }
    const content = try defaults.prepare(allocator);
    _ = try RecipeKinds.init(allocator, content);
    const packs = try Datapacks.init(allocator, std.testing.io, .{}, content);
    // A later add re-decodes inherited files after releasing the previous loader arena.
    for ([_]u32{ 81, 48, 71 }) |format| try packs.add(.{ .sources = &.{.{ .directory = try packPath(allocator, &directory, try std.fmt.allocPrint(allocator, "{d}", .{format})) }} });
    var first: ?[]const item_data.Component = null;
    var count: usize = 0;
    for (content.book.table.book) |recipe| {
        if (!std.mem.startsWith(u8, recipe.name, "test:reward_")) continue;
        if (first) |components| {
            try std.testing.expectEqual(components.len, recipe.result.components.len);
            for (components, recipe.result.components) |a, b| {
                try std.testing.expectEqual(a.key, b.key);
                try std.testing.expectEqualSlices(u8, a.value.?, b.value.?);
            }
        } else first = recipe.result.components;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    for ([_]u32{ 48, 71, 81 }) |format| {
        try std.testing.expect(content.loot.tables.get(try std.fmt.allocPrint(allocator, "test:reward_{d}", .{format})) != null);
        try std.testing.expectEqual(@as(u16, 16), (try content.dimensions.dimension(try std.fmt.allocPrint(allocator, "test:sky_{d}", .{format}))).section_count);
    }
    const original = content.book.table.book.ptr;
    try write(directory.dir, "unsupported/pack.mcmeta", "{\"pack\":{\"pack_format\":999,\"description\":\"test\"}}");
    try std.testing.expectError(error.IncompatiblePackFormat, packs.add(.{ .sources = &.{.{ .directory = try packPath(allocator, &directory, "unsupported") }} }));
    try std.testing.expectEqual(original, content.book.table.book.ptr);
    var selected = try protocols.Default.init(allocator);
    try provider.configureProtocols(content, protocols.Default, allocator, &selected);
}

test "unsupported advancement behavior rejects the whole registration and preserves installed content" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    try write(directory.dir, "pack.mcmeta", pack_meta);
    try write(directory.dir, "data/test/tags/item/paper.json", "{\"values\":[\"minecraft:paper\"]}");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try packPath(allocator, &directory, "");
    const content = try defaults.prepare(allocator);
    const packs = try Datapacks.init(allocator, std.testing.io, .{}, content);
    const original = content.book.table.book.ptr;
    const Case = struct { bytes: []const u8, failure: anyerror };
    for ([_]Case{
        .{ .bytes =
        \\{"criteria":{"tick":{"trigger":"minecraft:tick"}},"rewards":{"recipes":["minecraft:oak_planks"],"experience":5}}
        , .failure = error.UnsupportedAdvancementReward },
        .{ .bytes =
        \\{"criteria":{"tick":{"trigger":"minecraft:tick"}},"rewards":{"function":"test:reward"}}
        , .failure = error.UnsupportedAdvancementReward },
        .{ .bytes =
        \\{"criteria":{"tick":{"trigger":"minecraft:tick"}}}
        , .failure = error.UnsupportedAdvancement },
        .{ .bytes =
        \\{"display":{},"criteria":{"tick":{"trigger":"minecraft:tick"}},"rewards":{"recipes":["minecraft:oak_planks"]}}
        , .failure = error.UnsupportedAdvancementDisplay },
    }) |case| {
        try write(directory.dir, "data/test/advancement/reward.json", case.bytes);
        try std.testing.expectError(case.failure, packs.add(.{ .sources = &.{.{ .directory = path }} }));
        try std.testing.expectEqual(original, content.book.table.book.ptr);
        try std.testing.expect(content.items.tags.find("test:paper") == null);
        try std.testing.expect(packs.state == null and packs.source == null);
    }
    try write(directory.dir, "data/test/advancement/reward.json", "{\"criteria\":{\"tick\":{\"trigger\":\"minecraft:tick\"}},\"rewards\":{\"recipes\":[\"minecraft:oak_planks\"]}}");
    try packs.add(.{ .sources = &.{.{ .directory = path }} });
    try std.testing.expect(content.items.tags.find("test:paper") != null);
}

test "pack filters suppress earlier native definitions and survive subsequent registrations" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    try write(directory.dir, "pack.mcmeta",
        \\{"pack":{"pack_format":81,"description":"filters"},"filter":{"block":[{"namespace":"minecraft","path":"recipe/oak_planks\\.json"},{"namespace":"minecraft","path":"loot_table/blocks/stone\\.json"},{"namespace":"test","path":"tags/item/hidden\\.json"},{"namespace":"minecraft","path":"dimension_type/overworld_caves\\.json"}]}}
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const content = try defaults.prepare(allocator);
    const kinds = try RecipeKinds.init(allocator, content);
    try content.items.addDefinitions(.{ .tags = &.{.{ .registry = "minecraft:item", .name = "test:hidden", .values = &.{.{ .id = "minecraft:paper" }} }} });
    try std.testing.expect(content.loot.tables.get("minecraft:blocks/stone") != null);
    try std.testing.expect(content.dimensions.get("minecraft:overworld_caves") != null);
    const packs = try Datapacks.init(allocator, std.testing.io, .{ .sources = &.{.{ .directory = try packPath(allocator, &directory, "") }} }, content);
    for (0..2) |_| {
        for (kinds.crafting.table.book) |entry| try std.testing.expect(!std.mem.eql(u8, entry.name, "minecraft:oak_planks"));
        try std.testing.expect(content.loot.tables.get("minecraft:blocks/stone") == null);
        try std.testing.expect(content.items.tags.find("test:hidden") == null);
        try std.testing.expect(content.dimensions.get("minecraft:overworld_caves") == null);
        try std.testing.expect(content.dimensions.client.get("minecraft:dimension_type").?.get("minecraft:overworld_caves") == null);
        try packs.add(.{});
    }
    var selected = try protocols.Default.init(allocator);
    try provider.configureProtocols(content, protocols.Default, allocator, &selected);
    for (&selected.values) |*version| try std.testing.expectError(error.UnknownRegistryEntry, version.registryId("minecraft:dimension_type", "minecraft:overworld_caves"));
    try content.recipes.addRecipes(&.{.{ .name = "minecraft:oak_planks", .type = "minecraft:crafting_shapeless", .definition = .{ .shapeless = .{
        .ingredients = &.{.{ .item = "minecraft:paper" }},
        .result = .{ .item = "minecraft:diamond" },
    } } }});
    try packs.add(.{});
    const result = for (kinds.crafting.table.book) |entry| {
        if (std.mem.eql(u8, entry.name, "minecraft:oak_planks")) break entry.result;
    } else return error.MissingRecipe;
    try std.testing.expectEqual(item("minecraft:diamond"), result.kind);
}
