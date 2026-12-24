//! Item physics for tests, over levels of their own: the blocks of the test's chunks, in memory
//! around the middle of its world, read as every body reads them.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const LevelRandom = @import("vanilla_world").level_random.LevelRandom;
const game_data = @import("game_data");
const chunks = @import("chunks");
const worlds = @import("worlds");
const storage = @import("storage");
const records = @import("records");
const Blocks = @import("vanilla_content").blocks.Blocks;
const Levels = @import("vanilla_bodies").levels.Levels;
const ItemPhysics = @import("vanilla_item_entities").item_physics.ItemPhysics;
const BlockEdits = @import("vanilla_bodies").block_edits.BlockEdits;
const Rain = @import("vanilla_bodies").rain.Rain;
const Weather = @import("vanilla_world").weather.Weather;
const Domains = @import("domains").domains.Domains;
const Players = @import("players").players.Players;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const DamageTypes = @import("vanilla_bodies").damage_types.DamageTypes;
const MobBlocks = @import("vanilla_bodies").mob_blocks.MobBlocks;
const BlockBehaviours = @import("vanilla_blocks").block_behaviours.BlockBehaviours;
const Fire = @import("vanilla_blocks").fire.Fire;
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;

/// Item physics over levels whose blocks act on bodies as vanilla's (`bodyBlocks`), registered
/// before the first column comes in.
pub fn actingItemPhysics(allocator: std.mem.Allocator, blocks: *Blocks, terrain: *chunks.Chunks, dimensions: *worlds.Worlds, client: *ClientRegistries, players: *Players) !*ItemPhysics {
    return itemPhysicsOver(allocator, blocks, terrain, dimensions, .{ .client = client, .players = players });
}

const Acting = struct { client: *ClientRegistries, players: *Players };

fn itemPhysicsOver(allocator: std.mem.Allocator, blocks: *Blocks, terrain: *chunks.Chunks, dimensions: *worlds.Worlds, acting: ?Acting) !*ItemPhysics {
    const loaded = try worldBlocks(allocator, blocks, terrain, dimensions);
    const levels = try levelsOver(allocator, blocks, terrain, dimensions, loaded);
    if (acting) |with| try bodyBlocks(allocator, levels, with.client, with.players);
    try bringIn(loaded, dimensions.entries[0].id, 0);
    return ItemPhysics.init(allocator, .{ .blocks = blocks, .levels = levels });
}

/// A digest of its own, for a plugin a test starts outside a simulation.
pub fn digests(allocator: std.mem.Allocator) !*lightning_rod.Digests {
    const made = try allocator.create(lightning_rod.Digests);
    made.* = .{};
    return made;
}

/// Inputs of its own, idle as outside a simulation: nothing is recorded and a release frees at once.
pub fn inputs(allocator: std.mem.Allocator) !*lightning_rod.Inputs {
    const made = try allocator.create(lightning_rod.Inputs);
    made.* = .{};
    return made;
}

/// Generators of its own, for a plugin a test starts outside a simulation.
pub fn generators(allocator: std.mem.Allocator) !*lightning_rod.Generators {
    const made = try allocator.create(lightning_rod.Generators);
    made.* = .{};
    return made;
}

/// The world as bodies read it, over the blocks `loaded` keeps.
pub fn levelsOver(allocator: std.mem.Allocator, blocks: *Blocks, terrain: *chunks.Chunks, dimensions: *worlds.Worlds, loaded: *WorldBlocks) !*Levels {
    return Levels.init(allocator, .{}, .{ .chunks = terrain, .world_blocks = loaded, .worlds = dimensions, .block_definitions = blocks, .level_random = try LevelRandom.init(allocator, .{}, .{ .generators = try generators(allocator) }) });
}

/// Block entities keep what clients are sent of them, as the kinds registered on `blocks` bound it.
pub fn worldBlocks(allocator: std.mem.Allocator, blocks: *Blocks, terrain: *chunks.Chunks, dimensions: *worlds.Worlds) !*WorldBlocks {
    const players = try allocator.create(Players);
    players.* = .{ .deps = undefined, .config = .{ .render_distance = 2, .simulation_distance = 1 }, .spawn_world = 0, .records = try allocator.alloc(Players.Player, 1), .dig_handlers = &.{} };
    players.records[0] = .{};
    try players.initIndexes(allocator);
    const domains = try Domains.init(allocator, .{ .forced = 1 }, .{ .players = players });
    return WorldBlocks.init(allocator, .{ .memory = 16 * 1024 * 1024, .blocks_of = game_data.registry.block_state_to_block }, .{ .chunks = terrain, .domains = domains, .worlds = dimensions, .blocks = &blocks.published, .digests = try digests(allocator), .inputs = try inputs(allocator) });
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
        _ = loaded.arrivals.poll();
    }
    return error.TestColumnsNeverCame;
}

/// A world of sixteen sections from y 0, the first the test makes.
pub fn testWorlds(allocator: std.mem.Allocator, space: storage.Space, workspaces: *records.Workspaces) !*worlds.Worlds {
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = space, .record_workspaces = workspaces });
    _ = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
    return dimensions;
}

/// What bodies do to blocks, over the levels `physics` reads.
pub fn blockEdits(allocator: std.mem.Allocator, physics: *ItemPhysics, players: *Players) !*BlockEdits {
    const levels = physics.deps.levels;
    return BlockEdits.init(allocator, .{ .world_blocks = levels.deps.world_blocks, .players = players, .levels = levels, .generators = try generators(allocator) });
}

/// Rain that never falls, for fixtures with no weather: dry, it reads nothing but the weather.
pub fn dryRain(allocator: std.mem.Allocator) !*Rain {
    const weather = try allocator.create(Weather);
    weather.* = .{ .weather_cycle = false };
    const rain = try allocator.create(Rain);
    rain.* = .{ .config = .{}, .deps = .{ .weather = weather, .lighting = undefined, .client = undefined }, .climate = .init() };
    return rain;
}

/// The damage types bodies take, read from the client registries `client` has.
pub fn damageTypes(allocator: std.mem.Allocator, client: *ClientRegistries) !*DamageTypes {
    return DamageTypes.init(allocator, .{ .client = client });
}

/// What vanilla's blocks do to the bodies that meet them, fire's among them, registered on
/// `levels` before the blocks are placed. It reads damage types of `client`.
pub fn bodyBlocks(allocator: std.mem.Allocator, levels: *Levels, client: *ClientRegistries, players: *Players) !void {
    const edits = try BlockEdits.init(allocator, .{ .world_blocks = levels.deps.world_blocks, .players = players, .levels = levels, .generators = try generators(allocator) });
    _ = try BlockBehaviours.init(allocator, .{ .levels = levels, .damage_types = try damageTypes(allocator, client), .block_edits = edits });
    try Fire.registerBodies(levels);
}

/// What vanilla's blocks without plugins of their own do to bodies, on mob blocks read without
/// levels. Their edits go nowhere a test reads.
pub fn behaviourBlocks(allocator: std.mem.Allocator, blocks: *MobBlocks, client: *ClientRegistries) !void {
    const behaviours = try BlockBehaviours.create(allocator, .{ .levels = undefined, .damage_types = try damageTypes(allocator, client), .block_edits = undefined });
    for (behaviours.entries()) |entry| try blocks.registerBehaviour(entry.names, entry.behaviour);
}
