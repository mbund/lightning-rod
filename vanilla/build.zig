const std = @import("std");
const protocols = @import("protocols");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("lightning_rod_vanilla_1_21_6", .{ .root_source_file = b.path("src/lib.zig"), .target = target, .optimize = optimize });
    inline for (.{ "block_properties", "bossbars", "chat", "chunks", "commands", "connection", "domains", "entities", "game_data", "inventories", "lightning_rod", "metrics", "minecraft_model", "minecraft_packets", "players", "random_ticks", "records", "reload", "replication", "sessions", "storage", "terrain", "ticks", "vanilla_blocks", "vanilla_bodies", "vanilla_containers", "vanilla_chests", "vanilla_crafting_tables", "vanilla_campfires", "vanilla_falling_blocks", "vanilla_furnaces", "vanilla_content", "vanilla_crafting", "vanilla_definitions", "vanilla_equipment", "vanilla_inventory", "vanilla_item_entities", "vanilla_items", "vanilla_mobs", "vanilla_cow", "vanilla_sheep", "vanilla_skeleton", "vanilla_debug", "vanilla_difficulty", "vanilla_player", "vanilla_survival", "vanilla_world", "world_blocks", "worlds" }) |name|
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    module.addImport("protocol_support", b.dependency("protocol_support", .{ .target = target, .optimize = optimize }).module("encoding"));
    module.addImport("wire_1_21_5", b.dependency("protocols", .{ .target = target, .optimize = optimize }).module("wire_1_21_5"));
    // The game's own registries, compiled when the server is built so its start compiles none.
    module.addAnonymousImport("compiled_registries", .{ .root_source_file = compiledRegistries(b, b.dependency("game_data", .{ .target = b.graph.host, .optimize = .debug }).module("game_data"), null) });

    // Standalone development selects every supported release, as a server does by default,
    // so encodings that differ between releases are always compiled and tested. Consumers
    // supply their own selection.
    if (b.dep_prefix.len == 0) {
        b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols.select(b, target, optimize, protocols.option(b)));
    }

    const filter = b.option([]const u8, "test-filter", "Run matching tests");
    const test_step = b.step("test", "Verify vanilla gameplay across its packages");
    const Root = struct { source: []const u8, step: ?[]const u8 = null, description: []const u8 = "" };
    for ([_]Root{
        .{ .source = "batch_test" },
        .{ .source = "pickup_test" },
        .{ .source = "creative_inventory_test" },
        .{ .source = "spawn_test", .step = "test-spawn", .description = "Verify vanilla world and player spawn selection" },
        .{ .source = "enchantment_test", .step = "test-enchantments", .description = "Verify native and datapack enchantment behavior" },
        .{ .source = "menu_test", .step = "test-menus", .description = "Verify crafting and container ownership across persistence" },
        .{ .source = "recipe_book_test", .step = "test-recipe-book", .description = "Verify recipe book displays placement and persistence" },
        .{ .source = "content_test", .step = "test-content", .description = "Verify content composition, datapacks and client registries" },
        .{ .source = "mobs_test", .step = "test-mobs", .description = "Verify mob path types and loot against vanilla" },
        .{ .source = "boats_test", .step = "test-boats", .description = "Verify boats against vanilla" },
    }) |root| {
        const test_module = b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{root.source})), .target = target, .optimize = optimize });
        for (module.import_table.keys(), module.import_table.values()) |name, dependency| test_module.addImport(name, dependency);
        const run = b.addRunArtifact(b.addTest(.{ .root_module = test_module, .filters = if (filter) |value| &.{value} else &.{} }));
        test_step.dependOn(&run.step);
        if (root.step) |name| b.step(name, root.description).dependOn(&run.step);
    }

    const check = b.addLibrary(.{ .name = "vanilla", .root_module = module });
    b.step("check", "Check the Vanilla module").dependOn(&check.step);
}

/// Builds the vanilla server for game data other than the default, such as an older canonical
/// release. Every package that reads game data gets this one, and the vanilla definitions are
/// generated again with the host build of it, as are the bodies' state tables.
pub fn replaceGameData(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, gameplay: *std.Build.Module, host_gameplay: *std.Build.Module) void {
    inline for (.{ "players", "occlusion", "terrain", "replication", "vanilla_content", "vanilla_world", "vanilla_items", "vanilla_crafting", "vanilla_item_entities", "vanilla_inventory", "vanilla_survival", "vanilla_blocks", "vanilla_bodies", "vanilla_mobs", "vanilla_cow", "vanilla_sheep", "vanilla_skeleton", "vanilla_containers", "vanilla_chests", "vanilla_crafting_tables", "vanilla_campfires", "vanilla_falling_blocks", "vanilla_furnaces", "vanilla_definitions" }) |name|
        b.dependency(name, .{ .target = target, .optimize = optimize }).module(name).addImport("game_data", gameplay);
    b.modules.get("lightning_rod_vanilla_1_21_6").?.addImport("game_data", gameplay);
    const definitions = b.dependency("vanilla_definitions", .{ .target = target, .optimize = optimize });
    // A server built for the host in debug shares its packages with the generator, which then
    // reads the server's game data.
    const shared = definitions.builder.dependency("vanilla_items", .{ .target = b.graph.host, .optimize = .debug }) == definitions.builder.dependency("vanilla_items", .{ .target = target, .optimize = optimize });
    const generator = @import("vanilla_definitions").contentGenerator(definitions.builder, if (shared) gameplay else host_gameplay);
    const prepared = b.addRunArtifact(generator).addOutputFileArg("vanilla_content.zig");
    definitions.module("vanilla_definitions").addAnonymousImport("generated_definitions", .{ .root_source_file = prepared });
    b.modules.get("lightning_rod_vanilla_1_21_6").?.addAnonymousImport("compiled_registries", .{ .root_source_file = compiledRegistries(b, if (shared) gameplay else host_gameplay, prepared) });
    const bodies = b.dependency("vanilla_bodies", .{ .target = target, .optimize = optimize });
    bodies.module("vanilla_bodies").addAnonymousImport("body_states", .{ .root_source_file = @import("vanilla_bodies").stateTable(bodies.builder, if (shared) gameplay else host_gameplay) });
}

/// The game's own registries compiled by the host build of their packages with the given game
/// data, and the definitions generated from it when they are not the default ones.
fn compiledRegistries(b: *std.Build, gameplay: *std.Build.Module, definitions: ?std.Build.LazyPath) std.Build.LazyPath {
    const host = b.graph.host;
    const module = b.createModule(.{ .root_source_file = b.path("src/compile_registries.zig"), .target = host, .optimize = .debug });
    module.addImport("game_data", gameplay);
    inline for (.{ "vanilla_blocks", "vanilla_campfires", "vanilla_content", "vanilla_crafting", "vanilla_definitions", "vanilla_furnaces", "vanilla_items" }) |name| {
        const package = b.dependency(name, .{ .target = host, .optimize = .debug }).module(name);
        package.addImport("game_data", gameplay);
        module.addImport(name, package);
    }
    if (definitions) |prepared| module.import_table.get("vanilla_definitions").?.addAnonymousImport("generated_definitions", .{ .root_source_file = prepared });
    const compiler = b.addExecutable(.{ .name = "compile-vanilla-registries", .root_module = module });
    return b.addRunArtifact(compiler).addOutputFileArg("compiled_registries.zig");
}
