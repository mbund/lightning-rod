//! Item physics for tests, over levels of their own: the blocks of the test's chunks, in memory
//! around the middle of its world, read as every body reads them.

const std = @import("std");
const LevelRandom = @import("vanilla_world").level_random.LevelRandom;
const game_data = @import("game_data");
const chunks = @import("chunks");
const worlds = @import("worlds");
const storage = @import("storage");
const Blocks = @import("vanilla_content").blocks.Blocks;
const Levels = @import("vanilla_bodies").levels.Levels;
const ItemPhysics = @import("vanilla_item_entities").item_physics.ItemPhysics;
const BlockEdits = @import("vanilla_bodies").block_edits.BlockEdits;
const Rain = @import("vanilla_bodies").rain.Rain;
const Weather = @import("vanilla_world").weather.Weather;
const Domains = @import("domains").domains.Domains;
const Players = @import("players").players.Players;
const WorldBlocks = @import("world_blocks").WorldBlocks;

pub fn itemPhysics(allocator: std.mem.Allocator, blocks: *Blocks, terrain: *chunks.Chunks, dimensions: *worlds.Worlds) !*ItemPhysics {
    const loaded = try worldBlocks(allocator, terrain, dimensions);
    const levels = try Levels.init(allocator, .{}, .{ .chunks = terrain, .world_blocks = loaded, .worlds = dimensions, .block_definitions = blocks, .level_random = try LevelRandom.init(allocator, .{}) });
    try bringIn(loaded, dimensions.entries[0].id, 0);
    return ItemPhysics.init(allocator, .{ .blocks = blocks, .levels = levels });
}

pub fn worldBlocks(allocator: std.mem.Allocator, terrain: *chunks.Chunks, dimensions: *worlds.Worlds) !*WorldBlocks {
    const players = try allocator.create(Players);
    players.* = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = 0, .records = try allocator.alloc(Players.Player, 1), .dig_handlers = &.{} };
    players.records[0] = .{};
    try players.initIndexes(allocator);
    const domains = try Domains.init(allocator, .{ .forced = 1 }, .{ .players = players });
    // Block entities keep what clients are sent of them, as vanilla's blocks say.
    const definitions = try @import("vanilla_definitions").defaults.blocks(allocator);
    return WorldBlocks.init(allocator, .{ .memory = 16 * 1024 * 1024, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = terrain, .domains = domains, .worlds = dimensions, .blocks = &definitions.published });
}

/// The blocks around a column come into memory, the terrain thread's work done here.
pub fn bringIn(loaded: *WorldBlocks, world: u32, x: i32) !void {
    const domains = loaded.deps.domains;
    const terrain = loaded.deps.chunks;
    domains.simulation.move(0, .{ .world = world, .x = x, .z = 0, .radius = 1 });
    for (0..10_000) |_| {
        domains.update();
        try loaded.tick();
        if (domains.ticks(.{ .world = world, .x = x, .z = 0 })) return;
        _ = try terrain.generation.processBatch(terrain.io);
        try terrain.poll();
    }
    return error.TestColumnsNeverCame;
}

/// A world of sixteen sections from y 0, the first the test makes.
pub fn testWorlds(allocator: std.mem.Allocator, space: storage.Space) !*worlds.Worlds {
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = space });
    _ = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
    return dimensions;
}

/// What bodies do to blocks, over the levels `physics` reads.
pub fn blockEdits(allocator: std.mem.Allocator, physics: *ItemPhysics, players: *Players) !*BlockEdits {
    const levels = physics.deps.levels;
    return BlockEdits.init(allocator, .{ .world_blocks = levels.deps.world_blocks, .players = players, .levels = levels });
}

/// Rain that never falls, for fixtures with no weather: dry, it reads nothing but the weather.
pub fn dryRain(allocator: std.mem.Allocator) !*Rain {
    const weather = try allocator.create(Weather);
    weather.* = .{ .weather_cycle = false };
    const rain = try allocator.create(Rain);
    rain.* = .{ .config = .{}, .deps = .{ .weather = weather, .lighting = undefined, .client = undefined }, .climate = .init() };
    return rain;
}
