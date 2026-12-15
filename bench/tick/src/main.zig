const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Chunks = @import("chunks").Chunks;
const Inventories = @import("inventories").Inventories;
const Players = @import("players").players.Players;
const Replication = @import("replication").replication.Replication;
const Visibility = @import("replication").visibility.Visibility;
const sessions = @import("sessions");
const network = @import("networking");
const protocols = @import("protocols");
const tps = @import("tps");
const game_data = @import("game_data");
const entities = @import("entities");
const BlockSynchronization = @import("terrain").block_sync.BlockSynchronization;
const Streaming = @import("terrain").streaming.Streaming;
const Terrain = @import("terrain").terrain.Terrain;
const ThreadedTerrain = @import("terrain").terrain.ThreadedTerrain;
const Generation = @import("terrain").generation.Generation;
const fuzzing_module = @import("fuzz.zig");
const Fuzz = fuzzing_module.Fuzz;

/// With --stream, the terrain work a server does beside the simulation, done on the same thread
/// after each tick, so players' streams open and entities reach them, the same every run.
var streamed: ?*Terrain = null;
/// The fuzz runner's: the terrain work on a thread of its own, as a server runs it, so what reaches
/// each tick from it comes when it comes.
var threaded: ?*ThreadedTerrain = null;
/// The fuzz runner's: the run whose ticks record their inputs, and the run that replays them.
var recording: ?*fuzzing_module.Run = null;
var replaying: ?*fuzzing_module.Run = null;

pub const std_options: std.Options = .{ .log_level = .err };

const Mode = enum { idle, moving, one_moving, spread, hidden, boundary };
const Protocol = protocols.implementations[0].Protocol;
const Sink = struct {
    pub fn notify(_: *Sink, _: std.Io) void {}
    pub fn queueReceive(_: *Sink, _: std.Io, _: network.Handle, _: []u8) network.QueueError!void {
        unreachable;
    }
    pub fn queueSend(_: *Sink, _: std.Io, _: network.Handle, _: []const std.posix.iovec_const) network.QueueError!void {
        unreachable;
    }
    pub fn close(_: *Sink, _: std.Io, _: network.Handle, _: network.CloseReason) void {
        unreachable;
    }
    pub fn releaseConnection(_: *Sink, _: std.Io, _: network.Handle) void {
        unreachable;
    }
    pub fn submit(_: *Sink, _: std.Io) !void {
        unreachable;
    }
    pub fn poll(_: *Sink, _: std.Io, _: ?std.Io.Timeout, _: []network.Event) !usize {
        unreachable;
    }
};

const Policy = struct {
    pub const id = "benchmark:visibility";
    pub const Configuration = struct {};
    pub const Dependencies = struct { visibility: *Visibility };
    layer: Visibility.Layer,
    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Policy {
        const self = try allocator.create(Policy);
        self.* = .{ .layer = try deps.visibility.createLayer() };
        return self;
    }
};
const defaults = lightning_rod.plugin.compose(.{ vanilla.plugins(), lightning_rod.plugin.configured(tps.Tps, .{}), lightning_rod.plugin.configured(Policy, .{}) });
pub const Simulation = lightning_rod.Simulation(@TypeOf(defaults));

/// Ticks the ground items have before measuring, to settle and reach their clients.
const ground_settle = 200;
/// Blocks between drops: wide enough, and the far ones lie beyond every player's view.
const drop_spacing: usize = 2;

const Options = struct {
    players: ?usize = null,
    /// Columns players keep in view, and simulate, each way.
    view_distance: i32 = 8,
    simulation_distance: i32 = 8,
    mode: ?Mode = null,
    ticks: usize = 1000,
    samples: usize = 3,
    instrumentation: bool = true,
    detail: bool = false,
    /// Cows on a grid around the players, settled before measuring.
    cows: usize = 0,
    /// Sheep in a field of their own beside the cows', and whether idle mobs tick as the herd.
    sheep: usize = 0,
    /// Skeletons in a field of their own north of the cows, or in their place where there are none.
    skeletons: usize = 0,
    /// Items lying on the ground around the players a third of a block apart, nine kinds in turn,
    /// aged to last, as mc-server-bench's items scenario lays them.
    ground: usize = 0,
    /// Items carried round mc-server-bench's water loop for good, never picked up nor merged.
    loop: usize = 0,
    /// How many of the nine kinds the ground items take in turn: with fewer, neighbours merge.
    ground_kinds: usize = 9,
    /// The ground items lie on and in low blocks, a kind each block in turn, every seventh of
    /// them aged never to despawn, and while measuring one block in turn goes and comes back.
    ground_blocks: bool = false,
    /// Players in survival, whom monsters attack, rather than creative.
    survival: bool = false,
    /// The time of day the run starts at, as /time set gives it.
    time: ?i64 = null,
    herd: bool = true,
    /// Blocks between neighbouring cows, and how far east of the players the field's middle is.
    cow_spacing: f64 = 2,
    cow_offset: f64 = 0,
    /// Ticks the cows get to settle before measuring.
    settle: usize = 400,
    /// Ticks before anything is placed: with streaming, enough for every column to reach every
    /// client, so what is measured is the rest.
    warm: usize = 200,
    /// Every tick, tracking's answers held to the rule asked of every pair: slow, for checking.
    check_tracking: bool = false,
    /// Every cow in love once they settle, so they breed and their calves follow them.
    love: bool = false,
    /// Every player holds wheat once the cows settle, so the cows near follow them.
    tempt: bool = false,
    /// A perf control FIFO to enable recording on as measuring starts (perf record -D -1 --control).
    perf_control: ?[]const u8 = null,
    /// Ticks between block edits among the cows, a fence placed then taken away.
    edit_interval: usize = 0,
    /// Edits each edit interval puts among the cows at once, over four sections in one batch:
    /// fences one time, air the next.
    edit_flood: usize = 0,
    /// Block edits mobs hold for their paths; past them they answer early.
    mob_edits: u32 = 16384,
    /// Experience orbs scattered around the players, apart enough not to merge or follow anyone.
    orbs: usize = 0,
    /// Blocks between orbs: under one, those of a value merge.
    orb_spacing: f64 = 3,
    /// The orbs' grid's corner on both axes: near the players at 8, 8, they follow.
    orb_origin: f64 = 40.5,
    /// Blocks the first player walks east each measured tick where players move, from where it
    /// stands: it comes near what rests on the way.
    walk: f64 = 0,
    /// The measured tick the walking player turns back on, to walk home at the same pace and stay
    /// there: what it leaves behind stops ticking while it is away, and ticks again once it is back.
    walk_back: ?usize = null,
    /// Boats dropped in a grid around the players, three blocks apart, to land and rest.
    boats: usize = 0,
    /// The boats' grid is a pool of still water a block deep, walled with stone, that they float on.
    boats_water: bool = false,
    /// Patches of ice on still water, where the volleys' arrows come down and under a corner of the
    /// drops' grid: arrows stick in ice over water, and items land and slide on it.
    ice: bool = false,
    /// After every measured tick, the kernel drops what it caches of the world's files, so
    /// reads reach the disk.
    drop_page_cache: bool = false,
    /// Arrows in a volley, shot from above the players by the first of them.
    arrows: usize = 0,
    /// Volleys throw tridents, a third each with no loyalty, loyal to be picked up, and loyal
    /// not to be.
    tridents: bool = false,
    /// Ticks between volleys while measuring; zero shoots one that lands before measuring.
    volley_interval: usize = 0,
    /// Dropped items spread around the players, left to settle before measuring.
    drops: usize = 0,
    /// Items dropped together on each spot, of two kinds, to merge as they land.
    drop_stack: usize = 1,
    /// Flying arrows far from every player with their columns not forced: they freeze.
    unforced: bool = false,
    /// Drops stand on a stone platform, and every so many ticks the block under the next one
    /// goes, so it falls, on its own tick of four.
    drop_edits: usize = 0,
    /// Arrows that fly the whole run: high above the world and far from players, they read no
    /// chunks and have no viewers, so what they cost is their ticks and their paging.
    flying: usize = 0,
    /// The measured tick before which projectiles and items save, forget and load again, as on a
    /// restart.
    restart_at: ?usize = null,
    /// Measured ticks between item checkpoints, none at zero: a restart then loads records some
    /// checkpoints old.
    item_checkpoints: usize = 0,
    /// Measured ticks a restart leaves projectiles out of memory before they come back: their
    /// columns tick on without them, as after a restart the players come back later.
    restart_gap: usize = 0,
    /// Projectile digests with their times counted from now, which a restart gap leaves alike.
    relative_digests: bool = false,
    /// Items sent as vanilla's ServerEntity sends them, to hold what is sent to: on their interval
    /// and whenever ItemEntity.tick marks them needing sync.
    vanilla_item_sync: bool = false,
    /// Streams chunks to the players after each tick, as the terrain thread does, so replication
    /// sends what it would: off, players never see anything.
    stream: bool = false,
    /// Seeds, first to last, each run in a scene of its own and replayed from the inputs it
    /// recorded: random events every tick around a player who walks off and back now and then,
    /// with terrain on its own thread, the run and its replay held to each other tick by tick.
    fuzz: ?[2]u64 = null,
    fuzz_mode: fuzzing_module.Mode = .replay,
    /// Ticks between checkpoints, none as the bench measures ticks alone.
    autosave: ?u32 = null,
    /// Rows go through the log between commits, as a server keeps them.
    keeper: bool = false,
    /// Bytes each measured tick makes durable, by kind.
    durable: bool = false,
    /// The keeper holds each row handed over to what its table stores: rows written unchanged are
    /// counted, and each table's rows hashed at each commit. A read a row.
    audit: bool = false,
    /// Print a digest of every projectile and the packets so far after each measured tick, for
    /// runs to be compared line by line.
    digest: bool = false,
    /// Storage through io_uring, as servers run, rather than buffered reads.
    uring: bool = false,
    /// Block edits each measured tick through the world's blocks, as gameplay makes them: stone one
    /// tick, air the next, so every edit changes something.
    block_edits: usize = 0,
    /// Where they are: in one section's worth of a cluster, or one or two to a column spread over the
    /// chunks around the players.
    edit_layout: EditLayout = .cluster,
    /// Edits each call takes, all in one call at zero.
    edit_batch: usize = 0,
    /// The grid layout: sections edited each tick, the chunks round the players in turn, and cells
    /// edited in each, the same seeded ones every tick.
    edit_sections: usize = 1,
    edit_per_section: usize = 1,
    /// The grid layout: the height of the sections edited, and what is set on even ticks.
    edit_y: i32 = 64,
    edit_block: []const u8 = "minecraft:stone",
    /// Primed TNT set off on the ground each TNT interval, apart enough not to reach each other.
    tnt: usize = 0,
    tnt_interval: usize = 20,
    /// Sand let fall each sand interval from sand height above the ground, a spot each, four
    /// blocks apart over the chunks round the players: rain.
    sand: usize = 0,
    sand_interval: usize = 20,
    sand_height: usize = 40,
    /// The side of a square slab of sand, sand depth deep and sand height above the ground, let
    /// fall all at once as each sample starts: a collapse.
    sand_slab: usize = 0,
    sand_depth: usize = 4,
    /// The side of a cube of TNT blocks, its middle one primed as each sample starts: a chain.
    tnt_cube: usize = 0,
    /// Primed TNT stacked in one spot of water each TNT interval, as a cannon fires.
    tnt_stack: usize = 0,
    /// mc-server-bench's TNT scenes, beside the players in a box of obsidian: TNT summoned into
    /// water each 20 ticks, `tnt_water` of it, or a cube of `tnt_chain` TNT blocks filled again and
    /// lit each 200.
    tnt_water: usize = 0,
    tnt_chain: usize = 0,
    /// Prints the TNT box's state after each measured tick, as lr.Trace prints vanilla's, the
    /// level's random seeded first: water runs no ticks before measuring.
    tnt_trace: ?i64 = null,
    /// A room of oak planks with wool pillars in the TNT box's place, lit in its middle, and its
    /// cells printed after each measured tick as lr.Trace prints vanilla's, the level's random
    /// seeded first.
    fire_trace: ?i64 = null,
    /// The fuse the stacked TNT is lit with.
    tnt_fuse: i16 = 1,
    /// Arrows thrown up over the stack each TNT interval, for its blast to push as an arrow
    /// cannon's does.
    cannon_arrows: usize = 0,
    /// The cannon's arrows fall onto the stack from above instead, and bounce off its primed TNT.
    cannon_rain: bool = false,
    /// Each measured tick's wall time, a line each.
    tick_times: bool = false,
};

const EditLayout = enum { cluster, spread, grid };

/// A volley of arrows from a cannon above the players, fanned out and falling within the
/// chunks around them.
fn volley(simulation: *Simulation, world: u32, count: usize, round: usize, tridents: bool) !void {
    const projectiles = simulation.get(vanilla.Projectiles);
    const items = simulation.get(vanilla.Items);
    const arrow = try items.define(if (tridents) "minecraft:trident" else "minecraft:arrow");
    for (0..count) |index| {
        // Between runs of spawns nothing is held: memory makes room for the next.
        if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
        const turn = @as(f64, @floatFromInt(index + round * 7)) * 2.399963;
        const direction: [3]f64 = .{ @cos(turn), 0.3, @sin(turn) };
        const third = index % 3;
        try projectiles.launch(.{
            .kind = if (tridents) .trident else .arrow,
            .world = world,
            .position = .{ 8.5, 72, 8.5 },
            .velocity = projectiles.aim(direction, 1.2, 1.0),
            .owner = .{ .player = 0 },
            .stack = .{ .item = arrow, .count = 1 },
            .pickup = if (tridents and third == 1) .allowed else .disallowed,
            .loyalty = if (tridents and third != 0) 3 else 0,
        });
    }
}

/// Arrows thrown up over a cannon's pool in a ring, to come down on it while its stack is lit.
fn cannonVolley(simulation: *Simulation, world: u32, count: usize, round: usize, rain: bool) !void {
    const projectiles = simulation.get(vanilla.Projectiles);
    const arrow = try simulation.get(vanilla.Items).define("minecraft:arrow");
    for (0..count) |index| {
        if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
        const turn = @as(f64, @floatFromInt(index + round * 7)) * 2.399963;
        const out = 0.1 + @as(f64, @floatFromInt(index % 5)) * 0.05;
        try projectiles.launch(.{
            .kind = .arrow,
            .world = world,
            .position = .{ @as(f64, @floatFromInt(stack_spot[0])) + 0.5, @as(f64, @floatFromInt(stack_spot[1])) + if (rain) @as(f64, 8) else 2.5, @as(f64, @floatFromInt(stack_spot[2])) + 0.5 },
            .velocity = if (rain) .{ @cos(turn) * out * 0.1, -1.5, @sin(turn) * out * 0.1 } else .{ @cos(turn) * out, 0.7, @sin(turn) * out },
            .owner = .{ .player = 0 },
            .stack = .{ .item = arrow, .count = 1 },
            .pickup = .disallowed,
        });
    }
}

/// `count` edits among the cows over the four sections around the middle, one batch, each a
/// spread of blocks a round picks.
fn flood(chunks: *Chunks, world: u32, count: usize, round: usize, state: u16) !void {
    var edits: [4][1024]@import("chunks").BlockEdit = undefined;
    var sections: [4]@import("chunks").SectionEdits = undefined;
    const each = @min(count / 4, 1024);
    for (&sections, &edits, 0..) |*section, *list, at| {
        for (list[0..each], 0..) |*edit, index| {
            // Spread over the section's floor and the layer above it, by a stride coprime to 512.
            const cell: u16 = @intCast(((index + round) * 197) % 512);
            edit.* = .{ .index = @intCast((1 + (cell >> 8)) << 8 | (cell & 0xff)), .state = state };
        }
        section.* = .{ .section = .{ .world = world, .x = @as(i32, @intCast(at % 2)) - 1, .y = 4, .z = @as(i32, @intCast(at / 2)) - 1 }, .edits = list[0..each] };
    }
    try chunks.setSections(&sections);
}

/// A measured tick's block edits through the world's blocks, as gameplay makes them, `batch` to a
/// call: stone on even ticks, air on odd, so each changes what is there.
fn blockEdits(simulation: *Simulation, world: u32, options: Options, tick: usize, edits: []vanilla.BlockEdit) !void {
    const placed: u16 = if (options.edit_layout == .grid) @intCast(game_data.registry.blockStateId(options.edit_block) orelse return error.UnknownBlock) else game_data.registry.block_stone_default_state;
    const state: u16 = if (tick % 2 == 0) placed else game_data.registry.block_air_default_state;
    for (edits[0..options.block_edits], 0..) |*edit, index| edit.* = .{ .position = editPosition(options, index), .state = state };
    const blocks = simulation.get(vanilla.WorldBlocks);
    const batch = if (options.edit_batch == 0) options.block_edits else options.edit_batch;
    var at: usize = 0;
    while (at < options.block_edits) : (at += batch) try blocks.set(world, edits[at..@min(options.block_edits, at + batch)], .{});
}

/// Where edit `index` of the grid layout goes: the edits of a section together, its cells a seeded
/// odd stride apart, so all differ.
fn gridPosition(options: Options, index: usize) @import("chunks").Position {
    const chunk: i32 = @intCast(index / options.edit_per_section);
    const cell: i32 = @intCast((index % options.edit_per_section * 2654435761 + 0x5bd1) % 4096);
    const section_y = options.edit_y >> 4;
    return .{ .x = (@mod(chunk, 17) - 8) * 16 + @mod(cell, 16), .y = section_y * 16 + @divFloor(cell, 256), .z = (@divFloor(chunk, 17) - 8) * 16 + @mod(@divFloor(cell, 16), 16) };
}

/// Where edit `index` goes: a cluster fills a 16 by 16 floor a layer at a time above the ground,
/// a spread takes the columns of the 17 by 17 chunks round the players in turn, a stride apart.
fn editPosition(options: Options, index: usize) @import("chunks").Position {
    const i: i32 = @intCast(index);
    return switch (options.edit_layout) {
        .grid => gridPosition(options, index),
        .cluster => .{ .x = @mod(i, 16), .y = 70 + @divFloor(i, 256), .z = @mod(@divFloor(i, 16), 16) },
        .spread => spread: {
            const chunk = @mod(i, 289);
            const cell = @mod(@divFloor(i, 289) * 37 + 5, 256);
            break :spread .{ .x = (@mod(chunk, 17) - 8) * 16 + @mod(cell, 16), .y = 70 + @mod(@divFloor(i, 289 * 256), 32), .z = (@divFloor(chunk, 17) - 8) * 16 + @divFloor(cell, 16) };
        },
    };
}

/// Spots on the ground TNT goes off at, twelve blocks apart over the chunks round the players:
/// round after round takes the next.
fn tntSpot(index: usize) [3]f64 {
    const side = 14;
    const spot: i32 = @intCast(index % (side * side));
    return .{ @as(f64, @floatFromInt((@mod(spot, side) - side / 2) * 12)) + 0.5, 65, @as(f64, @floatFromInt((@divFloor(spot, side) - side / 2) * 12)) + 0.5 };
}

/// A cube of TNT blocks of `side` standing on the ground, its middle one primed: each sample's
/// own, apart from the last.
/// Spots on the ground sand lands on, three blocks apart over a square of 144: round after round
/// takes the next, each one higher as sand piles up. Two never share a spot in the air.
fn sandSpot(index: usize) @import("chunks").Position {
    const side = 48;
    const spot: i32 = @intCast(index % (side * side));
    return .{ .x = (@mod(spot, side) - side / 2) * 3 + 1, .y = 65, .z = (@divFloor(spot, side) - side / 2) * 3 + 1 };
}

fn sandRain(simulation: *Simulation, world: u32, options: Options, round: usize) !void {
    const falling = simulation.get(vanilla.FallingBlocks);
    for (0..options.sand) |index| {
        const spot = sandSpot(round * options.sand + index);
        _ = try falling.fall(world, .{ .x = spot.x, .y = spot.y + @as(i32, @intCast(options.sand_height)), .z = spot.z }, game_data.registry.block_sand_default_state);
    }
}

/// A slab of sand let fall at once, a fresh spot each sample so it lands on the ground.
fn sandSlab(simulation: *Simulation, world: u32, options: Options, sample: usize) !void {
    const falling = simulation.get(vanilla.FallingBlocks);
    const width: i32 = @intCast(options.sand_slab);
    const base: [3]i32 = .{ -24 - @as(i32, @intCast(sample)) * (width + 4) - width, 65 + @as(i32, @intCast(options.sand_height)), 24 };
    for (0..options.sand_depth) |y| for (0..options.sand_slab) |z| for (0..options.sand_slab) |x| {
        _ = try falling.fall(world, .{ .x = base[0] + @as(i32, @intCast(x)), .y = base[1] + @as(i32, @intCast(y)), .z = base[2] + @as(i32, @intCast(z)) }, game_data.registry.block_sand_default_state);
    };
}

fn tntCube(simulation: *Simulation, world: u32, side: usize, sample: usize) !void {
    const tnt: u16 = @intCast(game_data.registry.blockStateId("minecraft:tnt[unstable=false]").?);
    const width: i32 = @intCast(side);
    const base: [3]i32 = .{ 24 + @as(i32, @intCast(sample)) * (width + 16), 65, 24 };
    const blocks = simulation.get(vanilla.WorldBlocks);
    var y: i32 = 0;
    while (y < width) : (y += 1) {
        var z: i32 = 0;
        while (z < width) : (z += 1) {
            var row: [64]vanilla.BlockEdit = undefined;
            var x: i32 = 0;
            while (x < width) : (x += 1) row[@intCast(x)] = .{ .position = .{ .x = base[0] + x, .y = base[1] + y, .z = base[2] + z }, .state = tnt };
            try blocks.set(world, row[0..side], .{});
        }
    }
    const middle: @import("chunks").Position = .{ .x = base[0] + @divFloor(width, 2), .y = base[1] + @divFloor(width, 2), .z = base[2] + @divFloor(width, 2) };
    try blocks.set(world, &.{.{ .position = middle, .state = game_data.registry.block_air_default_state }}, .{});
    _ = try simulation.get(vanilla.Tnt).spawn(.{ .world = world, .position = .{ @as(f64, @floatFromInt(middle.x)) + 0.5, @floatFromInt(middle.y), @as(f64, @floatFromInt(middle.z)) + 0.5 }, .fuse = 1 });
}

/// The pool a cannon's TNT goes off in: water three by three in the ground, two deep.
const stack_spot: [3]i32 = .{ -32, 63, -32 };

/// Still water a block deep on the ground under the boats' grid, a ring of stone round it.
fn boatPool(simulation: *Simulation, world: u32, side: usize) !void {
    const water: u16 = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?);
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    const low: [2]i32 = .{ -42, 19 };
    const high: [2]i32 = .{ -42 + @as(i32, @intCast(side * 3)) + 1, 19 + @as(i32, @intCast(side * 3)) + 1 };
    var row: [512]vanilla.BlockEdit = undefined;
    var z = low[1];
    while (z <= high[1]) : (z += 1) {
        var count: usize = 0;
        var x = low[0];
        while (x <= high[0]) : (x += 1) {
            const edge = x == low[0] or x == high[0] or z == low[1] or z == high[1];
            row[count] = .{ .position = .{ .x = x, .y = 65, .z = z }, .state = if (edge) stone else water };
            count += 1;
        }
        try simulation.get(vanilla.WorldBlocks).set(world, row[0..count], .{});
    }
}

/// Ice on still water in the ground: south of the players where volleys come down, 26 blocks
/// out, and under the drops' corner. Both in one section, so its marks hold water.
fn icePatches(simulation: *Simulation, world: u32) !void {
    const water: u16 = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?);
    const ice: u16 = @intCast(game_data.registry.blockStateId("minecraft:ice").?);
    const patches = [_][4]i32{ .{ -2, 18, 30, 36 }, .{ -41, -30, -41, -30 } };
    var row: [64]vanilla.BlockEdit = undefined;
    for (patches) |patch| {
        var z = patch[2];
        while (z <= patch[3]) : (z += 1) {
            var count: usize = 0;
            var x = patch[0];
            while (x <= patch[1]) : (x += 1) {
                row[count] = .{ .position = .{ .x = x, .y = 64, .z = z }, .state = water };
                row[count + 1] = .{ .position = .{ .x = x, .y = 65, .z = z }, .state = ice };
                count += 2;
            }
            try simulation.get(vanilla.WorldBlocks).set(world, row[0..count], .{});
        }
    }
}

fn buildPool(simulation: *Simulation, world: u32) !void {
    const water: u16 = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?);
    var edits: [18]vanilla.BlockEdit = undefined;
    for (&edits, 0..) |*edit, index| {
        const i: i32 = @intCast(index);
        edit.* = .{ .position = .{ .x = stack_spot[0] + @mod(i, 3) - 1, .y = stack_spot[1] + @divFloor(i, 9), .z = stack_spot[2] + @mod(@divFloor(i, 3), 3) - 1 }, .state = water };
    }
    try simulation.get(vanilla.WorldBlocks).set(world, &edits, .{});
}

/// mc-server-bench's TNT box for a player at 8.5 65 8.5, as its tnt.zig lays it out: the lowest
/// corner of its inside and the inside's size, water 16 by 4 by 16 or a cube's with two blocks of
/// air round it.
const TntBox = struct {
    low: [3]i32,
    size: [3]i32,
    /// The chain's cube: its side and whole layers.
    side: i32 = 0,

    fn of(water: bool, count: usize) TntBox {
        if (water) return .{ .low = .{ 17, 66, 0 }, .size = .{ 16, 4, 16 } };
        var side: usize = 1;
        while (side * side * side < count) side += 1;
        const layers: i32 = @intCast(std.math.divCeil(usize, count, side * side) catch unreachable);
        const width: i32 = @intCast(side + 4);
        return .{ .low = .{ 17, 66, 8 - @divFloor(width, 2) }, .size = .{ width, layers + 4, width }, .side = @intCast(side) };
    }

    /// Sets the blocks from `from` to `to`, both inside, a row at a time.
    fn fill(simulation: *Simulation, world: u32, from: [3]i32, to: [3]i32, state: u16) !void {
        const blocks = simulation.get(vanilla.WorldBlocks);
        var row: [64]vanilla.BlockEdit = undefined;
        var y = from[1];
        while (y <= to[1]) : (y += 1) {
            var z = from[2];
            while (z <= to[2]) : (z += 1) {
                var x = from[0];
                while (x <= to[0]) : (x += 1) row[@intCast(x - from[0])] = .{ .position = .{ .x = x, .y = y, .z = z }, .state = state };
                try blocks.set(world, row[0..@intCast(to[0] - from[0] + 1)], .{});
            }
        }
    }

    fn build(self: TntBox, simulation: *Simulation, world: u32, water: bool) !void {
        const high: [3]i32 = .{ self.low[0] + self.size[0] - 1, self.low[1] + self.size[1] - 1, self.low[2] + self.size[2] - 1 };
        try fill(simulation, world, .{ self.low[0] - 1, self.low[1] - 1, self.low[2] - 1 }, .{ high[0] + 1, high[1] + 1, high[2] + 1 }, @intCast(game_data.registry.blockStateId("minecraft:obsidian").?));
        try fill(simulation, world, self.low, high, if (water) @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?) else game_data.registry.block_air_default_state);
    }

    /// Water: a second's TNT summoned in the middle of the floor's cells, in layers above past
    /// 256, each box inside its cell and so inside the walls.
    /// Chain: the cube filled again, whole layers, rows and blocks, and lit in its middle.
    fn feed(self: TntBox, simulation: *Simulation, world: u32, water: bool, count: usize) !void {
        const tnt = simulation.get(vanilla.Tnt);
        if (water) {
            for (0..count) |index| {
                if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
                const cell = index % 256;
                const layer = index / 256;
                _ = try tnt.summon(.{ .world = world, .position = .{
                    @as(f64, @floatFromInt(self.low[0] + @as(i32, @intCast(cell % 16)))) + 0.5,
                    @as(f64, @floatFromInt(self.low[1])) + 1 + @as(f64, @floatFromInt(layer % 3)),
                    @as(f64, @floatFromInt(self.low[2] + @as(i32, @intCast(cell / 16)))) + 0.5,
                } });
            }
            return;
        }
        const state: u16 = @intCast(game_data.registry.blockStateId("minecraft:tnt[unstable=false]").?);
        const low: [3]i32 = .{ self.low[0] + 2, self.low[1] + 2, self.low[2] + 2 };
        const area: usize = @intCast(self.side * self.side);
        const whole: i32 = @intCast(count / area);
        const rows: i32 = @intCast(count % area / @as(usize, @intCast(self.side)));
        const rest: i32 = @intCast(count % area % @as(usize, @intCast(self.side)));
        const far = self.side - 1;
        if (whole > 0) try fill(simulation, world, low, .{ low[0] + far, low[1] + whole - 1, low[2] + far }, state);
        if (rows > 0) try fill(simulation, world, .{ low[0], low[1] + whole, low[2] }, .{ low[0] + far, low[1] + whole, low[2] + rows - 1 }, state);
        if (rest > 0) try fill(simulation, world, .{ low[0], low[1] + whole, low[2] + rows }, .{ low[0] + rest - 1, low[1] + whole, low[2] + rows }, state);
        _ = try tnt.summon(.{ .world = world, .position = .{
            @as(f64, @floatFromInt(low[0] + @divFloor(self.side, 2))) + 0.5,
            @floatFromInt(low[1] + @divFloor(@max(whole, 1) - 1, 2)),
            @as(f64, @floatFromInt(low[2] + @divFloor(self.side, 2))) + 0.5,
        } });
    }
};

/// A room in the water TNT box's place: a floor of oak planks, white wool pillars three high on
/// every fourth cell, and fire lit in the middle as /setblock lights it, all inside obsidian. Each
/// tick it prints the level's random, the fires and the cells that changed, as lr.Trace does.
const FireRoom = struct {
    const box: TntBox = .{ .low = .{ 17, 66, 0 }, .size = .{ 16, 6, 16 } };
    const cells: usize = 16 * 6 * 16;
    const lit: [3]i32 = .{ 25, 67, 8 };

    codes: [cells]u16 = @splat(0),

    fn build(simulation: *Simulation, world: u32) !FireRoom {
        try box.build(simulation, world, false);
        const low = box.low;
        try TntBox.fill(simulation, world, low, .{ low[0] + 15, low[1], low[2] + 15 }, @intCast(game_data.registry.blockStateId("minecraft:oak_planks").?));
        const wool: u16 = @intCast(game_data.registry.blockStateId("minecraft:white_wool").?);
        var x: i32 = 2;
        while (x < 16) : (x += 4) {
            var z: i32 = 2;
            while (z < 16) : (z += 4) try TntBox.fill(simulation, world, .{ low[0] + x, low[1] + 1, low[2] + z }, .{ low[0] + x, low[1] + 3, low[2] + z }, wool);
        }
        const fire = simulation.get(vanilla.Fire);
        try simulation.get(vanilla.WorldBlocks).set(world, &.{.{ .position = .{ .x = lit[0], .y = lit[1], .z = lit[2] }, .state = fire.states.of(0, .{}) }}, .{});
        return .{};
    }

    /// A cell as both traces write it: air 0, what is not fire 1, fire 2 with its age times 32
    /// and its faces north 1, east 2, south 4, west 8 and up 16 added.
    fn code(fire: *const vanilla.Fire, state: u16) u16 {
        if (state == game_data.registry.block_air_default_state) return 0;
        if (!fire.states.isFire(state)) return 1;
        const faces = fire.states.faces[state - fire.states.first];
        return 2 + @as(u16, fire.states.age(state)) * 32 + @as(u16, @intFromBool(faces.north)) + @as(u16, @intFromBool(faces.east)) * 2 +
            @as(u16, @intFromBool(faces.south)) * 4 + @as(u16, @intFromBool(faces.west)) * 8 + @as(u16, @intFromBool(faces.up)) * 16;
    }

    fn trace(self: *FireRoom, simulation: *Simulation, world: u32, writer: *std.Io.Writer, tick: usize) !void {
        const fire = simulation.get(vanilla.Fire);
        const blocks = simulation.get(vanilla.WorldBlocks);
        var fires: usize = 0;
        var changed: [cells]u16 = undefined;
        var changes: usize = 0;
        for (&self.codes, 0..) |*cell, index| {
            const x: i32 = @intCast(index % 16);
            const z: i32 = @intCast(index / 16 % 16);
            const y: i32 = @intCast(index / 256);
            const now = code(fire, blocks.get(world, .{ .x = box.low[0] + x, .y = box.low[1] + y, .z = box.low[2] + z }) orelse return error.RoomNotHeld);
            fires += @intFromBool(now >= 2);
            if (now == cell.*) continue;
            cell.* = now;
            changed[changes] = @intCast(index);
            changes += 1;
        }
        try writer.print("trace tick={d} random={x} fires={d}\n", .{ tick, simulation.get(vanilla.Levels).random.state(), fires });
        for (changed[0..changes]) |index| {
            try writer.print(" {d} {d} {d} {d}\n", .{ box.low[0] + @as(i32, @intCast(index % 16)), box.low[1] + @as(i32, @intCast(index / 256)), box.low[2] + @as(i32, @intCast(index / 16 % 16)), self.codes[index] });
        }
    }
};

/// The TNT box after a tick, the lines lr.Trace prints of vanilla's: the level's random, whether
/// each cell inside holds TNT as one FNV-1a hash, and every primed TNT by id, exactly.
fn traceTnt(simulation: *Simulation, allocator: std.mem.Allocator, world: u32, box: TntBox, writer: *std.Io.Writer, tick: usize) !void {
    const state: u16 = @intCast(game_data.registry.blockStateId("minecraft:tnt[unstable=false]").?);
    const blocks = simulation.get(vanilla.WorldBlocks);
    var hash: u64 = 0xcbf29ce484222325;
    var y = box.low[1];
    while (y < box.low[1] + box.size[1]) : (y += 1) {
        var z = box.low[2];
        while (z < box.low[2] + box.size[2]) : (z += 1) {
            var x = box.low[0];
            while (x < box.low[0] + box.size[0]) : (x += 1) {
                hash ^= @intFromBool(blocks.get(world, .{ .x = x, .y = y, .z = z }) == state);
                hash *%= 0x100000001b3;
            }
        }
    }
    const tnt = simulation.get(vanilla.Tnt);
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(allocator);
    for (tnt.ids()) |id| if (tnt.deps.entities.hasById(id)) try ids.append(allocator, id);
    std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));
    try writer.print("trace tick={d} random={x} tnt={d} blocks={x}\n", .{ tick, simulation.get(vanilla.Levels).random.state(), ids.items.len, hash });
    for (ids.items) |id| {
        const row = tnt.primed.ref(tnt.primed.slotOf(id).?);
        const at = row.field("body");
        try writer.print(" {x} {x} {x} {x} {x} {x} {d}\n", .{
            @as(u64, @bitCast(at.position[0])), @as(u64, @bitCast(at.position[1])), @as(u64, @bitCast(at.position[2])),
            @as(u64, @bitCast(at.velocity[0])), @as(u64, @bitCast(at.velocity[1])), @as(u64, @bitCast(at.velocity[2])),
            row.field("tnt").fuse,
        });
    }
}

/// What covers a block under the ground items, a kind each block in turn: none, blocks an item
/// lies inside of, ones it lies in or on above the ground, and ones lower than the ground's.
/// Covered, or bare again: grass gone, a path or farmland plain dirt.
fn groundCover(simulation: *Simulation, world: u32, x: i32, z: i32, covered: bool) !void {
    const above = [_][]const u8{ "minecraft:leaf_litter[facing=north,segment_amount=1]", "minecraft:short_grass", "minecraft:poppy", "minecraft:white_carpet", "minecraft:oak_slab[type=bottom,waterlogged=false]", "minecraft:snow[layers=1]" };
    const in_ground = [_][]const u8{ "minecraft:farmland[moisture=0]", "minecraft:dirt_path" };
    const chunks = simulation.get(Chunks);
    const kind: usize = @intCast(@mod(x * 5 + z * 3, 9));
    if (kind == 0) return;
    if (kind <= above.len) {
        const state = if (covered) game_data.registry.blockStateId(above[kind - 1]).? else game_data.registry.block_air_default_state;
        return chunks.setBlock(world, .{ .x = x, .y = 65, .z = z }, @intCast(state));
    }
    const state = if (covered) game_data.registry.blockStateId(in_ground[kind - 1 - above.len]).? else game_data.registry.blockStateId("minecraft:dirt").?;
    try chunks.setBlock(world, .{ .x = x, .y = 64, .z = z }, @intCast(state));
}

/// mc-server-bench's item loop: a channel a block wide round a square of 10 by 10, over blue ice,
/// in glass, in four stretches of water each from a sign, so the water flows one way round and
/// carries the items on for good. Its base is its north-west corner, in the air off the players.
const loop_length = 36;
const loop_base: [3]i32 = .{ 12, 68, 12 };

fn loopCell(index: usize) [2]i32 {
    const i: i32 = @intCast(index % loop_length);
    if (i < 10) return .{ i, 0 };
    if (i < 19) return .{ 9, i - 9 };
    if (i < 28) return .{ 27 - i, 9 };
    return .{ 0, 36 - i };
}

fn buildLoop(simulation: *Simulation, world: u32) !void {
    const Fill = struct { from: [3]i32, to: [3]i32, state: []const u8 };
    var fills: [16]Fill = undefined;
    const walls = [_]Fill{
        .{ .from = .{ -1, -1, -1 }, .to = .{ 10, -1, 10 }, .state = "minecraft:glass" },
        .{ .from = .{ 0, -1, 0 }, .to = .{ 9, -1, 9 }, .state = "minecraft:blue_ice" },
        .{ .from = .{ -1, 0, -1 }, .to = .{ 10, 0, -1 }, .state = "minecraft:glass" },
        .{ .from = .{ -1, 0, 10 }, .to = .{ 10, 0, 10 }, .state = "minecraft:glass" },
        .{ .from = .{ -1, 0, 0 }, .to = .{ -1, 0, 9 }, .state = "minecraft:glass" },
        .{ .from = .{ 10, 0, 0 }, .to = .{ 10, 0, 9 }, .state = "minecraft:glass" },
        .{ .from = .{ 1, 0, 1 }, .to = .{ 8, 0, 8 }, .state = "minecraft:glass" },
        .{ .from = .{ -1, 1, -1 }, .to = .{ 10, 1, 10 }, .state = "minecraft:glass" },
    };
    @memcpy(fills[0..walls.len], &walls);
    // Each stretch: a sign, which items pass and water does not, then the source flowing on.
    for ([_]usize{ 4, 13, 22, 31 }, 0..) |at, n| {
        const sign = loopCell(at);
        const source = loopCell(at + 1);
        fills[walls.len + 2 * n] = .{ .from = .{ sign[0], 0, sign[1] }, .to = .{ sign[0], 0, sign[1] }, .state = "minecraft:oak_sign[rotation=0,waterlogged=false]" };
        fills[walls.len + 2 * n + 1] = .{ .from = .{ source[0], 0, source[1] }, .to = .{ source[0], 0, source[1] }, .state = "minecraft:water[level=0]" };
    }
    const blocks = simulation.get(vanilla.WorldBlocks);
    for (fills) |fill| {
        const state: u16 = @intCast(game_data.registry.blockStateId(fill.state) orelse return error.UnknownBlockState);
        var x = fill.from[0];
        while (x <= fill.to[0]) : (x += 1) {
            var y = fill.from[1];
            while (y <= fill.to[1]) : (y += 1) {
                var z = fill.from[2];
                while (z <= fill.to[2]) : (z += 1) try blocks.set(world, &.{.{ .position = .{ .x = loop_base[0] + x, .y = loop_base[1] + y, .z = loop_base[2] + z }, .state = state }}, .{});
            }
        }
    }
}

/// Where loop item `index` starts: spread round the channel, a quarter of a block apart in a place.
fn loopPosition(index: usize) [3]f64 {
    const cell = loopCell(index);
    const offset = @as(f64, @floatFromInt(index / loop_length % 4)) * 0.25 - 0.375;
    return .{
        @as(f64, @floatFromInt(loop_base[0] + cell[0])) + 0.5 + offset,
        @as(f64, @floatFromInt(loop_base[1])) + 0.1,
        @as(f64, @floatFromInt(loop_base[2] + cell[1])) + 0.5 + offset,
    };
}

/// The block a drop on the platform stands on.
fn dropSupport(index: usize, side: usize) @import("chunks").Position {
    return .{ .x = -41 + @as(i32, @intCast(index % side)) * 2, .y = 99, .z = -41 + @as(i32, @intCast(index / side)) * 2 };
}

/// Arrows falling from far above, a block apart, a long way from every player.
fn flyers(simulation: *Simulation, world: u32, count: usize, forced: bool) !void {
    const projectiles = simulation.get(vanilla.Projectiles);
    const arrow = try simulation.get(vanilla.Items).define("minecraft:arrow");
    const side = std.math.sqrt(count) + 1;
    // No player is up there: the columns are forced to tick, or the arrows would freeze.
    const domains = simulation.get(vanilla.Domains);
    var x: i32 = @divFloor(100_000, 16);
    while (forced and x <= @divFloor(100_000 + @as(i32, @intCast(side)), 16)) : (x += 1) {
        var z: i32 = @divFloor(100_000, 16);
        while (z <= @divFloor(100_000 + @as(i32, @intCast(side)), 16)) : (z += 1) try domains.force(.{ .world = world, .x = x, .z = z });
    }
    for (0..count) |index| {
        // Between runs of spawns nothing is held: memory makes room for the next.
        if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
        try projectiles.launch(.{
            .kind = .arrow,
            .world = world,
            .position = .{ 100_000.5 + @as(f64, @floatFromInt(index % side)), 4000, 100_000.5 + @as(f64, @floatFromInt(index / side)) },
            .velocity = .{ 0, 0, 0 },
            .owner = .{ .player = 0 },
            .stack = .{ .item = arrow, .count = 1 },
            .pickup = .disallowed,
        });
    }
}

/// What each tick made durable, the rows handed over against what reached the files, sampled after
/// each tick from counters that only rise, and each table's rows over the whole run.
const Durable = struct {
    const Keeper = lightning_rod.records.Keeper;
    const Kind = enum { rows, logical, log_define, log_rows, log_commit, wal, database_copy, physical, page_writes, fsyncs, commits, empty_commits, settles };
    const kinds = @typeInfo(Kind).@"enum".field_names.len;
    const tables_max = 256;

    samples: [kinds]std.ArrayList(u64) = @splat(.empty),
    last: [kinds]u64 = @splat(0),
    /// Each table's rows and audit as counting began.
    handed: [tables_max]Keeper.Handed = @splat(.{}),
    audits: [tables_max]Keeper.Audit = @splat(.{}),

    fn totals(server: *const Server) [kinds]u64 {
        const store = &server.store;
        var now: [kinds]u64 = @splat(0);
        const keeper = server.keeper orelse {
            now[@backingInt(Kind.wal)] = store.wal_commit_bytes.value();
            now[@backingInt(Kind.database_copy)] = store.checkpoint_bytes.value();
            now[@backingInt(Kind.physical)] = now[@backingInt(Kind.wal)] + now[@backingInt(Kind.database_copy)];
            now[@backingInt(Kind.page_writes)] = store.page_write_bytes.value();
            now[@backingInt(Kind.fsyncs)] = store.fsyncs.value();
            return now;
        };
        var handed: [tables_max]Keeper.Handed = undefined;
        var all: Keeper.Handed = .{};
        for (keeper.handedTables(&handed)) |table| all.add(table);
        const log = keeper.log.counters;
        now[@backingInt(Kind.rows)] = all.rows;
        now[@backingInt(Kind.logical)] = all.bytes;
        now[@backingInt(Kind.log_define)] = log.define.value();
        now[@backingInt(Kind.log_rows)] = log.rows.value();
        now[@backingInt(Kind.log_commit)] = log.commit.value();
        now[@backingInt(Kind.wal)] = store.wal_commit_bytes.value();
        now[@backingInt(Kind.database_copy)] = store.checkpoint_bytes.value();
        now[@backingInt(Kind.page_writes)] = store.page_write_bytes.value();
        now[@backingInt(Kind.fsyncs)] = store.fsyncs.value() + log.fsyncs.value();
        now[@backingInt(Kind.commits)] = keeper.counters.commits.value();
        now[@backingInt(Kind.empty_commits)] = keeper.counters.empty_commits.value();
        now[@backingInt(Kind.settles)] = keeper.counters.settles.value();
        var physical: u64 = 0;
        for ([_]Kind{ .log_define, .log_rows, .log_commit, .wal, .database_copy }) |kind| physical += now[@backingInt(kind)];
        now[@backingInt(Kind.physical)] = physical;
        return now;
    }

    /// Where counting begins: what came before is not a tick's.
    fn begin(self: *Durable, server: *const Server) void {
        self.last = totals(server);
        if (server.keeper) |keeper| {
            _ = keeper.handedTables(&self.handed);
            if (keeper.audit != null) _ = keeper.audited(&self.audits);
        }
    }

    /// After a tick ran: what every counter rose by.
    fn sample(self: *Durable, allocator: std.mem.Allocator, server: *const Server) !void {
        const now = totals(server);
        for (&self.samples, now, self.last) |*samples, value, before| try samples.append(allocator, value - before);
        self.last = now;
    }

    fn deinit(self: *Durable, allocator: std.mem.Allocator) void {
        for (&self.samples) |*samples| samples.deinit(allocator);
    }

    /// Mean, median, 99th percentile and largest a tick, of each kind, write amplification, and
    /// each table's rows, the largest writers first.
    fn print(self: *Durable, allocator: std.mem.Allocator, writer: *std.Io.Writer, server: *const Server) !void {
        const ticks = self.samples[0].items.len;
        if (ticks == 0) return;
        try writer.print("  durable per tick over {d} ticks{s}: kind mean p50 p99 max total\n", .{ ticks, if (server.keeper == null) " (no keeper: rows go to pages alone)" else "" });
        for (&self.samples, 0..) |*samples, kind| try printRow(allocator, writer, @tagName(@as(Kind, @fromBackingInt(@intCast(kind)))), samples.items);
        const sum = struct {
            fn of(values: []const u64) u64 {
                var total: u64 = 0;
                for (values) |value| total += value;
                return total;
            }
        }.of;
        const logical = sum(self.samples[@backingInt(Kind.logical)].items);
        const physical = sum(self.samples[@backingInt(Kind.physical)].items);
        try writer.print("    logical: keys and values handed over. physical: the log, the WAL's frames as commits of the store's pages sync them, and their copy into the database. page_writes: pages into the file cache\n", .{});
        if (logical > 0) try writer.print("  write amplification {d:.2} (physical {d} over logical {d})\n", .{ @as(f64, @floatFromInt(physical)) / @as(f64, @floatFromInt(logical)), physical, logical });
        const keeper = server.keeper orelse return;
        var handed: [tables_max]Keeper.Handed = undefined;
        const tables = keeper.handedTables(&handed);
        var audits: [tables_max]Keeper.Audit = @splat(.{});
        const auditing = keeper.audit != null;
        if (auditing) _ = keeper.audited(&audits);
        var order: [tables_max]usize = undefined;
        for (order[0..tables.len], 0..) |*slot, index| slot.* = index;
        const Context = struct {
            durable: *const Durable,
            handed: []const Keeper.Handed,
            fn more(context: @This(), a: usize, b: usize) bool {
                return context.handed[a].since(context.durable.handed[a]).bytes > context.handed[b].since(context.durable.handed[b]).bytes;
            }
        };
        std.mem.sort(usize, order[0..tables.len], Context{ .durable = self, .handed = tables }, Context.more);
        try writer.print("  tables by logical bytes: name rows/tick bytes/tick deletes{s} row bytes p50 p99 max\n", .{if (auditing) " unchanged_rows unchanged_bytes" else ""});
        const per_tick = @as(f64, @floatFromInt(ticks));
        for (order[0..tables.len]) |number| {
            const these = tables[number].since(self.handed[number]);
            if (these.rows == 0) continue;
            var name_buffer: [128]u8 = undefined;
            try writer.print("    {s: <40} {d: >9.2} {d: >10.1} {d: >7}", .{ keeper.tableName(number, &name_buffer), @as(f64, @floatFromInt(these.rows)) / per_tick, @as(f64, @floatFromInt(these.bytes)) / per_tick, these.deletes });
            if (auditing) try writer.print(" {d: >8} {d: >10}", .{ audits[number].unchanged - self.audits[number].unchanged, audits[number].unchanged_bytes - self.audits[number].unchanged_bytes });
            try writer.print(" {s} {s} {s}\n", .{ classAt(these, 500), classAt(these, 990), classAt(these, 1000) });
        }
    }

    /// The size class a row at a permille of the table's rows falls in, as its bound.
    fn classAt(handed: Keeper.Handed, permille: u64) []const u8 {
        const names = [Keeper.Handed.size_classes][]const u8{ "<16", "<32", "<64", "<128", "<256", "<512", "<1K", "<2K", "<4K", "<8K", "<16K", "<32K", "<64K", "<128K", "<256K", "more" };
        const wanted = @max(1, (handed.rows * permille + 999) / 1000);
        var seen: u64 = 0;
        for (handed.sizes, 0..) |count, class| {
            seen += count;
            if (seen >= wanted) return names[class];
        }
        return names[names.len - 1];
    }

    fn printRow(allocator: std.mem.Allocator, writer: *std.Io.Writer, name: []const u8, values: []const u64) !void {
        const sorted = try allocator.dupe(u64, values);
        defer allocator.free(sorted);
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        var total: u64 = 0;
        for (sorted) |value| total += value;
        const at = struct {
            fn percentile(items: []const u64, permille: usize) u64 {
                return items[@min(items.len - 1, items.len * permille / 1000)];
            }
        };
        try writer.print("    {s: <16} {d: >10.1} {d: >8} {d: >8} {d: >9} {d: >11}\n", .{ name, @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(sorted.len)), at.percentile(sorted, 500), at.percentile(sorted, 990), sorted[sorted.len - 1], total });
    }
};

/// A server as the bench runs one: its store in a directory, its sessions, its simulation and the
/// threads beside it. Opened again on the same directory after a crash, it restarts from the
/// store's last checkpoint, as a server that stopped does.
const Server = struct {
    io: std.Io,
    memory: lightning_rod.Memory,
    backing: std.mem.Allocator,
    store: lightning_rod.storage.Store,
    /// What the store counts of what it writes, and the log that keeps rows between commits if there is one.
    store_metrics: lightning_rod.metrics.Registry,
    keeper: ?*lightning_rod.records.Keeper = null,
    maintenance: ?lightning_rod.storage.Maintenance = null,
    /// The page cache belongs to the file, so descriptors of our own can drop it.
    cached_files: [2]?std.Io.File = .{ null, null },
    sink: Sink = .{},
    catalog: protocols.Default,
    service: *sessions.Service,
    simulation: *Simulation,
    generation: ?*Generation = null,
    terrain: Terrain = undefined,
    terrain_thread: ThreadedTerrain = undefined,
    handles: []sessions.Handle,
    buffers: [2][][64]u8,
    payloads: [2][][1][]const u8,

    const Start = enum { fresh, restart };

    /// Startup, in place: fresh, the players are placed as the scene has them, and restarted, the
    /// checkpoint has them.
    fn open(self: *Server, allocator: std.mem.Allocator, io: std.Io, options: Options, count: usize, mode: Mode, path: []const u8, start: Start, fuzzed: bool) !void {
        self.io = io;
        self.memory = lightning_rod.Memory.init(allocator, io);
        errdefer self.memory.deinit();
        self.cached_files = .{ null, null };
        self.sink = .{};
        self.generation = null;
        const backing = self.memory.allocator("tick-bench");
        self.backing = backing;
        self.store_metrics = try .init(backing, io, .{ .capacity = 64 });
        self.store = try lightning_rod.storage.Store.init(backing, io, .{ .path = path, .io_mode = if (options.uring) .uring else .standard, .metrics = &self.store_metrics });
        errdefer self.store.deinit();
        self.keeper = null;
        self.maintenance = null;
        if (options.keeper) {
            self.keeper = try lightning_rod.records.Keeper.open(backing, io, &self.store, .{ .metrics = &self.store_metrics, .audit = options.audit });
            self.maintenance = .{ .store = &self.store };
        }
        errdefer if (self.keeper) |keeper| keeper.close();
        errdefer for (self.cached_files) |file| if (file) |open_file| open_file.close(io);
        if (options.drop_page_cache) for (&self.cached_files, [_][]const u8{ "", ".wal" }) |*file, suffix| {
            const name = try std.fmt.allocPrint(backing, "{s}{s}", .{ path, suffix });
            file.* = try std.Io.Dir.cwd().openFile(io, name, .{});
        };
        self.catalog = try protocols.Default.init(backing);
        errdefer self.catalog.deinit(backing);
        const selected = &self.catalog.values;
        const maximum = @max(32, count);
        self.service = try sessions.Service.init(backing, io, .{ .context = &self.sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = maximum, .page_bytes = 65536, .protocols = selected });
        errdefer self.service.deinit();
        const plugins = lightning_rod.plugin.compose(.{
            lightning_rod.plugin.replace(vanilla.plugins(), .{
                lightning_rod.plugin.configured(Players, .{ .maximum = maximum, .render_distance = options.view_distance, .simulation_distance = options.simulation_distance }),
                lightning_rod.plugin.configured(Chunks, Chunks.Configuration.forPlayers(maximum)),
                // Players apart each keep 441 rows of blocks, 5.3 KB a flat column as measured with 128 of
                // them, so past about a hundred the default runs out and their columns never tick.
                lightning_rod.plugin.configured(vanilla.WorldBlocks, vanilla.WorldBlocks.Configuration{ .memory = @max(256 * 1024 * 1024, maximum * 441 * 6 * 1024), .blocks_of = game_data.registry.block_state_to_block }),
                lightning_rod.plugin.configured(vanilla.Entities, vanilla.Entities.Configuration.forPlayers(maximum)),
                lightning_rod.plugin.configured(vanilla.Mobs, .{ .edits = options.mob_edits, .herd = options.herd }),
                lightning_rod.plugin.configured(vanilla.EntitySyncs, .{ .trace_sends = options.digest }),
                lightning_rod.plugin.configured(vanilla.ItemTick, .{ .vanilla_sync = options.vanilla_item_sync }),
                lightning_rod.plugin.configured(Inventories, .{ .cache_items = 10, .format = vanilla.item_data.format }),
                lightning_rod.plugin.configured(sessions.World, .{ .endpoint = self.service }),
                lightning_rod.plugin.configured(vanilla.RecipeBook, .{ .packet_bytes = self.service.config.page_bytes }),
            }),
            lightning_rod.plugin.configured(tps.Tps, .{}),
            lightning_rod.plugin.configured(Policy, .{}),
        });
        self.simulation = try Simulation.init(backing, io, &self.store, .{ .boundary = lightning_rod.Boundary.init(sessions.Service, self.service, sessions.Service.beginRecorded, sessions.Service.endAndFlush), .autosave = .{ .ticks = options.autosave }, .temporary_bytes = 256 * 1024, .metrics = .{ .capacity = 512, .enabled = options.instrumentation }, .verify = entities.verify });
        errdefer self.simulation.deinit(backing);
        errdefer self.simulation.abandon(deadline(io)) catch {};
        try self.simulation.initialize(plugins, .{ .metrics = &self.simulation.metrics });
        const simulation = self.simulation;
        const players = simulation.get(Players);
        const player_states = simulation.get(vanilla.PlayerStates);
        const spawn_world = try players.spawnWorld();
        self.handles = try backing.alloc(sessions.Handle, count);
        self.buffers = .{ try backing.alloc([64]u8, count), try backing.alloc([64]u8, count) };
        self.payloads = .{ try backing.alloc([1][]const u8, count), try backing.alloc([1][]const u8, count) };
        for (players.records[0..count], 0..) |*player, index| {
            self.handles[index] = .{ .index = @intCast(index), .generation = 1 };
            if (start == .fresh) {
                player.* = .{ .handle = self.handles[index], .uuid = index + 1, .name_len = 1, .protocol = selected[0].number, .world = spawn_world, .stage = .ready, .loaded = true, .on_ground = true, .position = .{ .x = if (mode == .spread) @as(f64, @floatFromInt(index * 512)) + 8 else 8, .y = 65, .z = 8 } };
                player_states.records[index] = .{ .uuid = player.uuid, .gamemode = if (options.survival) .survival else .creative };
                player.name[0] = 'p';
            }
            for (0..2) |phase| {
                const packet = try Protocol.play.toServer.write(&self.buffers[phase][index]).move_player_pos_rot();
                const x = try packet.x(player.position.x + @as(f64, @floatFromInt(phase)) * 0.125);
                const y = try x.y(player.position.y);
                const z = try y.z(player.position.z);
                const yaw = try z.yRot(@as(f32, @floatFromInt(phase)) * 5);
                const pitch = try yaw.xRot(0);
                self.payloads[phase][index][0] = (try pitch.value(.{ .onGround = true, .horizontalCollision = false })).finish();
            }
        }
        if (start == .fresh) try players.rebuildIndexes();
        const visibility = simulation.get(Visibility);
        const layer = simulation.get(Policy).layer;
        if (mode == .hidden) try layer.updateMany(&.{.{ .subjects = self.handles[0..count], .channels = &.{visibility.player_entity}, .excluded = true }});
        // Streaming asks for chunks the tick never reads, which only a worker generates, as the
        // server's do.
        if (options.stream) self.generation = try Generation.init(backing, io, simulation.get(Chunks).generation, 1);
        errdefer if (self.generation) |worker| worker.deinit();
        if (self.generation) |worker| try worker.start();
        errdefer if (self.generation) |worker| worker.stop();
        if (self.maintenance) |*maintenance| try maintenance.start();
        if (self.keeper) |keeper| try keeper.start();
        self.memory.seal();
        self.terrain = .{ .chunks = simulation.get(Chunks), .streaming = simulation.get(Streaming), .blocks = simulation.get(BlockSynchronization), .io = io };
        self.terrain_thread = .{ .terrain = self.terrain, .io = io };
        if (options.stream and fuzzed) {
            try self.terrain_thread.start();
            threaded = &self.terrain_thread;
        } else if (options.stream) {
            self.terrain.start();
            streamed = &self.terrain;
        }
    }

    fn stopThreads(self: *Server) void {
        if (self.keeper) |keeper| keeper.stop();
        if (self.maintenance) |*maintenance| maintenance.stop();
        if (threaded != null) {
            threaded = null;
            self.terrain_thread.stop();
        } else if (streamed != null) {
            streamed = null;
            self.terrain.stop();
        }
        if (self.generation) |worker| worker.stop();
    }

    fn release(self: *Server) void {
        self.simulation.deinit(self.backing);
        if (self.generation) |worker| worker.deinit();
        self.service.deinit();
        self.catalog.deinit(self.backing);
        for (self.cached_files) |file| if (file) |open_file| open_file.close(self.io);
        if (self.keeper) |keeper| keeper.close();
        self.store.deinit();
        self.memory.deinit();
    }

    /// Stops as a server does, checkpointing on the way out.
    fn close(self: *Server) void {
        self.stopThreads();
        self.simulation.close(deadline(self.io)) catch @panic("benchmark shutdown failed");
        self.release();
    }

    /// Stops as a crash would: nothing more is written, and what the store holds is its last
    /// checkpoint.
    fn crash(self: *Server) void {
        self.stopThreads();
        self.simulation.abandon(deadline(self.io)) catch @panic("benchmark crash failed");
        self.release();
    }
};

fn deadline(io: std.Io) std.Io.Clock.Timestamp {
    return .{ .clock = .awake, .raw = .{ .nanoseconds = std.Io.Clock.now(.awake, io).nanoseconds + 5 * std.time.ns_per_s } };
}

fn run(allocator: std.mem.Allocator, io: std.Io, options: Options, count: usize, mode: Mode, writer: *std.Io.Writer) !void {
    const directory = try std.fmt.allocPrint(allocator, ".zig-cache/tick-bench/{d}-{d}-{s}", .{ std.os.linux.getpid(), count, @tagName(mode) });
    defer allocator.free(directory);
    try std.Io.Dir.cwd().createDirPath(io, directory);
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    const path = try std.fmt.allocPrint(allocator, "{s}/world", .{directory});
    defer allocator.free(path);
    var server: Server = undefined;
    try server.open(allocator, io, options, count, mode, path, .fresh, false);
    defer server.close();
    const simulation = server.simulation;
    const service = server.service;
    const handles = server.handles;
    const payloads = server.payloads;
    const buffers = server.buffers;
    const players = simulation.get(Players);
    const player_states = simulation.get(vanilla.PlayerStates);
    const spawn_world = try players.spawnWorld();
    if (options.digest) {
        wire_streams = try allocator.alloc(u64, count);
        @memset(wire_streams, 0);
    }
    const stages = try allocator.alloc(lightning_rod.metrics.Snapshot, simulation.metrics.count);
    defer allocator.free(stages);
    const before = try allocator.alloc(lightning_rod.metrics.Snapshot, simulation.metrics.count);
    defer allocator.free(before);
    const cpus = try allocator.alloc(u64, options.samples);
    defer allocator.free(cpus);
    const walls = try allocator.alloc(u64, options.samples);
    defer allocator.free(walls);
    if (options.detail) {
        const replication = simulation.get(Replication);
        const mining = simulation.get(vanilla.Mining);
        const equipment = simulation.get(vanilla.Equipment);
        try writer.print("# protocols={d} metrics={d} instrumentation={any} assigned_bytes={d}\n", .{ server.catalog.values.len, simulation.metrics.count, options.instrumentation, server.memory.assigned_bytes });
        try writer.print("# replication_records_bytes={d} mining_masks_bytes={d} equipment_masks_bytes={d}\n", .{ replication.lifecycle.memoryBytes(), mining.selections.memoryBytes(), equipment.selections.memoryBytes() });
    }
    const cached_files = server.cached_files;
    var durable: Durable = .{};
    defer durable.deinit(allocator);
    var tick_time: u64 = 0;
    var packets: u64 = 0;
    var recipients: u64 = 0;
    checking_tracking = options.check_tracking;
    for (0..options.warm) |tick| try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
    // Nothing ticks in a column before the blocks around it are in memory, which the terrain thread
    // brings. Without one its work is done here, until all of it is there.
    if (!options.stream and count > 0) {
        const blocks = simulation.get(vanilla.WorldBlocks);
        const simulated = &blocks.deps.domains.simulation;
        // Each pass brings rows, two as measured with 128 spread players: one pass a row is enough,
        // and one more registers them, as boundary warm ticks leave the simulation unticked.
        var passes: usize = 0;
        while (true) : (passes += 1) {
            if (passes > simulated.count() + 1) return error.BlocksNeverCame;
            var rows = simulated.iterator(.readable);
            const all = while (rows.next()) |change| {
                if (!blocks.thereRow(change.row)) break false;
            } else true;
            if (all and simulated.count() > 0) break;
            for (0..8) |_| {
                _ = try blocks.deps.chunks.generation.processBatch(io);
                try blocks.deps.chunks.poll();
            }
            try advance(simulation, service, handles[0..count], payloads[passes % 2], .idle, &packets, &recipients, &tick_time);
        }
    }
    const mobs = simulation.get(vanilla.Mobs);
    const cow_species = simulation.get(vanilla.Cow).species;
    if (options.time) |day_time| simulation.get(vanilla.Time).set(day_time);
    if (options.cows + options.sheep + options.skeletons > 0) {
        // A square field on the flat grass, its middle east of the players at 8, 8 by the offset,
        // and the sheep's as large south of it, or in its place where there are no cows.
        const side = std.math.sqrt(@max(options.cows, @max(options.sheep, options.skeletons)) -| 1) + 1;
        const beside = options.cow_spacing * @as(f64, @floatFromInt(side)) + 4;
        for ([_]struct { vanilla.Species, usize, f64 }{ .{ cow_species, options.cows, 0 }, .{ simulation.get(vanilla.Sheep).species, options.sheep, if (options.cows == 0) 0 else beside }, .{ simulation.get(vanilla.Skeleton).species, options.skeletons, if (options.cows == 0) 0 else -beside } }) |field| {
            for (0..field[1]) |index| {
                const x = 8.5 + options.cow_offset + options.cow_spacing * (@as(f64, @floatFromInt(index % side)) - @as(f64, @floatFromInt(side / 2)));
                const z = 8.5 + field[2] + options.cow_spacing * (@as(f64, @floatFromInt(index / side)) - @as(f64, @floatFromInt(side / 2)));
                _ = try mobs.spawn(.{ .species = field[0], .world = spawn_world, .position = .{ x, 65, z }, .yaw = 0 });
                // Between runs of spawns nothing is held: memory makes room for the next.
                if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
            }
        }
        for (0..options.settle) |tick| try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
        if (options.love) for (0..mobs.active.count) |active_at| {
            const index = mobs.active.at(active_at);
            try mobs.setInLove((try mobs.get(simulation.get(vanilla.Entities).directory.entry(@intCast(index)).id)).?, null);
        };
        if (options.tempt) {
            const wheat = try simulation.get(vanilla.Items).define("minecraft:wheat");
            const held = simulation.get(Inventories);
            for (players.records[0..count]) |player| {
                const at: @import("inventories").Slot = .{ .owner = player.uuid, .index = 36 + @as(u16, player_states.of(&player).selected_slot) };
                const was = try held.get(at);
                if (!try held.set(at, was.revision, .{ .item = wheat, .count = 1 })) return error.WheatConflict;
            }
        }
    }
    if (options.ice) try icePatches(simulation, spawn_world);
    if (options.arrows > 0 and options.volley_interval == 0) {
        if (count == 0) return error.ArrowsNeedAPlayer;
        try volley(simulation, spawn_world, options.arrows, 0, options.tridents);
        for (0..100) |tick| {
            try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
            if (options.detail and tick % 10 == 0) try writer.print("  settle tick={d} arrows={d}\n", .{ tick, simulation.get(vanilla.Projectiles).activeCount() });
        }
    }
    if (options.ground > 0) {
        const dropped = simulation.get(vanilla.ItemEntities);
        const names = [9][]const u8{ "minecraft:cobblestone", "minecraft:dirt", "minecraft:oak_log", "minecraft:sand", "minecraft:gravel", "minecraft:stone", "minecraft:oak_planks", "minecraft:wheat_seeds", "minecraft:bone" };
        var kinds: [9]@FieldType(@FieldType(vanilla.ItemEntities.Spawn, "stack"), "item") = undefined;
        for (&kinds, names) |*kind, name| kind.* = try simulation.get(vanilla.Items).define(name);
        // A square of them, its middle at the players', a ring left free within pickup reach.
        const side = std.math.sqrt(options.ground + 81) + 1;
        if (options.ground_blocks) {
            const reach: i32 = @intCast(side / 6 + 1);
            var bx: i32 = 8 - reach;
            while (bx <= 8 + reach) : (bx += 1) {
                var bz: i32 = 8 - reach;
                while (bz <= 8 + reach) : (bz += 1) try groundCover(simulation, spawn_world, bx, bz, true);
            }
        }
        var placed: usize = 0;
        var at: usize = 0;
        while (placed < options.ground) : (at += 1) {
            const cell: [2]i64 = .{ @as(i64, @intCast(at % side)) - @as(i64, @intCast(side / 2)), @as(i64, @intCast(at / side)) - @as(i64, @intCast(side / 2)) };
            if (@abs(cell[0]) <= 4 and @abs(cell[1]) <= 4) continue;
            var requests: [1]vanilla.ItemEntities.Spawn = .{.{
                .world = spawn_world,
                .position = .{ 8.5 + @as(f64, @floatFromInt(cell[0])) / 3.0, if (options.ground_blocks) 66 else 65, 8.5 + @as(f64, @floatFromInt(cell[1])) / 3.0 },
                .stack = .{ .item = kinds[@as(usize, @intCast(@mod(cell[0], 3) * 3 + @mod(cell[1], 3))) % options.ground_kinds], .count = 1 },
                // Among blocks, some stand for good: they never despawn or merge on their own.
                .metadata = .{ .age = if (options.ground_blocks and placed % 7 == 0) -32768 else -32767, .pickup_delay = 0 },
            }};
            var made: [1]u64 = undefined;
            try dropped.createMany(&requests, &made);
            placed += 1;
            if (placed % 64 == 0) try simulation.get(vanilla.Entities).settle();
        }
        // Settled, through their first merge checks and their first sending, before measuring.
        for (0..ground_settle) |tick| try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
    }
    if (options.loop > 0) {
        try buildLoop(simulation, spawn_world);
        // The water flows its stretches out before the items come.
        for (0..100) |tick| try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
        const dropped = simulation.get(vanilla.ItemEntities);
        const cobblestone = try simulation.get(vanilla.Items).define("minecraft:cobblestone");
        // All in one tick, 128 at a time, as mc-server-bench's plugin summons them.
        var requests: [128]vanilla.ItemEntities.Spawn = undefined;
        var made: [128]u64 = undefined;
        var index: usize = 0;
        while (index < options.loop) {
            const batch = @min(requests.len, options.loop - index);
            for (requests[0..batch], index..) |*request, at| request.* = .{ .world = spawn_world, .position = loopPosition(at), .stack = .{ .item = cobblestone, .count = 1 }, .metadata = .{ .age = -32767, .pickup_delay = 32767 } };
            try dropped.createMany(requests[0..batch], made[0..batch]);
            index += batch;
        }
        for (0..ground_settle) |tick| try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
    }
    if (options.drops > 0) {
        const dropped = simulation.get(vanilla.ItemEntities);
        const stone = try simulation.get(vanilla.Items).define("minecraft:stone");
        const dirt = try simulation.get(vanilla.Items).define("minecraft:dirt");
        const side = std.math.sqrt(options.drops) + 1;
        for (0..options.drops) |index| {
            // Two blocks apart, so they do not merge, in the chunks around the players.
            const spacing: f64 = @floatFromInt(drop_spacing);
            const x: f64 = -40.5 + @as(f64, @floatFromInt(index % side)) * spacing;
            const z: f64 = -40.5 + @as(f64, @floatFromInt(index / side)) * spacing;
            if (options.drop_edits > 0) try simulation.get(Chunks).setBlock(spawn_world, dropSupport(index, side), game_data.registry.block_stone_default_state);
            for (0..options.drop_stack) |level| {
                const offset: f64 = @floatFromInt(level);
                const kind = if (level % 3 == 2) dirt else stone;
                _ = try dropped.create(spawn_world, .{ x + offset * 0.07, (if (options.drop_edits > 0) @as(f64, 100) else 90) + offset * 0.3, z - offset * 0.05 }, .{ offset * 0.01, 0, 0 }, .{ .item = kind, .count = 1 });
            }
            // Between runs of spawns nothing is held: memory makes room for the next.
            if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
        }
        for (0..200) |tick| {
            try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
            if (options.digest) try writer.print("settle tick={d} items={x}\n", .{ tick, try simulation.get(vanilla.ItemEntities).digest() });
        }
    }
    if (options.orbs > 0) {
        const experience = simulation.get(vanilla.Experience);
        const side = std.math.sqrt(options.orbs) + 1;
        for (0..options.orbs) |index| {
            // Three blocks apart, more than an orb's merge reach, and out past the players' pull.
            const x: f64 = options.orb_origin + @as(f64, @floatFromInt(index % side)) * options.orb_spacing;
            const z: f64 = options.orb_origin + @as(f64, @floatFromInt(index / side)) * options.orb_spacing;
            try experience.award(spawn_world, .{ x, 70, z }, 1 + @as(i32, @intCast(index % 7)));
            // Between runs of spawns nothing is held: memory makes room for the next.
            if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
        }
    }
    if (options.boats > 0) {
        const boats = simulation.get(vanilla.Boats);
        const side = std.math.sqrt(options.boats) + 1;
        if (options.boats_water) try boatPool(simulation, spawn_world, side);
        for (0..options.boats) |index| {
            // Three blocks apart, more than a boat is wide, in the chunks around the players.
            const x: f64 = -40.5 + @as(f64, @floatFromInt(index % side)) * 3;
            const z: f64 = 20.5 + @as(f64, @floatFromInt(index / side)) * 3;
            _ = try boats.spawn(.{ .model = .{ .variant = @fromBackingInt(@intCast(index % 10)) }, .world = spawn_world, .position = .{ x, 80, z } });
            // Between runs of spawns nothing is held: memory makes room for the next.
            if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
        }
    }
    if (options.flying > 0) {
        if (count == 0) return error.ArrowsNeedAPlayer;
        try flyers(simulation, spawn_world, options.flying, !options.unforced);
        for (0..40) |tick| {
            try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
            if (options.digest) try writer.print("warm tick={d} projectiles={x} sent={x}\n", .{ tick, try simulation.get(vanilla.Projectiles).digest(), simulation.get(vanilla.Projectiles).sync.traced });
        }
    }
    var volleys: usize = 0;
    const edit_buffer = try allocator.alloc(vanilla.BlockEdit, options.block_edits);
    defer allocator.free(edit_buffer);
    var tnt_rounds: usize = 0;
    var sand_rounds: usize = 0;
    var falling_peak: usize = 0;
    var max_tick: u64 = 0;
    if (options.tnt_stack > 0) {
        try buildPool(simulation, spawn_world);
        for (0..40) |tick| try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
    }
    // The water box runs 100 ticks before measuring, five seconds of TNT and so four primed at once.
    const box_water = options.tnt_water > 0;
    const box_count = if (box_water) options.tnt_water else options.tnt_chain;
    const box: ?TntBox = if (box_count > 0) TntBox.of(box_water, box_count) else null;
    const box_period: usize = if (box_water) 20 else 200;
    var box_tick: usize = 0;
    if (box) |tnt_box| {
        if (options.tnt_trace) |seed| simulation.get(vanilla.Levels).random.* = .init(seed);
        try tnt_box.build(simulation, spawn_world, box_water);
        for (0..if (box_water and options.tnt_trace == null) 100 else 0) |tick| {
            if (box_tick % box_period == 0) try tnt_box.feed(simulation, spawn_world, box_water, box_count);
            box_tick += 1;
            try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
        }
    }
    var fire_room: ?FireRoom = null;
    if (options.fire_trace) |seed| {
        simulation.get(vanilla.Levels).random.* = .init(seed);
        fire_room = try FireRoom.build(simulation, spawn_world);
    }
    const fence: u16 = @intCast(game_data.registry.blockStateId("minecraft:oak_fence[east=false,north=false,south=false,waterlogged=false,west=false]").?);
    const air: u16 = @intCast(game_data.registry.blockStateId("minecraft:air").?);
    var edits: usize = 0;
    const ticks_before = try allocator.alloc(i32, mobs.slotCount());
    defer allocator.free(ticks_before);
    for (0..mobs.active.count) |active_at| {
        const index = mobs.active.at(active_at);
        ticks_before[index] = (try mobs.copyAt(@intCast(index))).idle.tick_count;
    }
    const searches_before = mobs.path_searches;
    const skipped_before = mobs.travels_skipped;
    const idle_before = mobs.idle_ticks;
    const blocks_before = mobs.idle_blocks;
    const rare_before = mobs.rare_lanes;
    const run_before = mobs.travels_run;
    const recomputes_before = mobs.edit_recomputes;
    const tracking_before = simulation.get(vanilla.Tracking).stats;
    if (options.perf_control) |control| {
        const fifo = try std.Io.Dir.cwd().openFile(io, control, .{ .mode = .write_only });
        defer fifo.close(io);
        try fifo.writeStreamingAll(io, "enable\n");
    }
    const inventories = simulation.get(Inventories);
    const chunks = simulation.get(Chunks);
    const reads = inventories.cache.metrics.reads.value() + inventories.items.metrics.reads.value() + chunks.cache.metrics.reads.value();
    _ = simulation.metrics.snapshot(before);
    tick_time = 0;
    packets = 0;
    recipients = 0;
    // Every thread's, the store's readers among them.
    measuring = true;
    defer measuring = false;
    var process_cpus: u64 = 0;
    for (0..options.samples) |sample| {
        if (options.tnt_cube > 0) try tntCube(simulation, spawn_world, options.tnt_cube, sample);
        if (options.sand_slab > 0) try sandSlab(simulation, spawn_world, options, sample);
        const cpu = std.Io.Clock.now(.cpu_thread, io).nanoseconds;
        const process_cpu = std.Io.Clock.now(.cpu_process, io).nanoseconds;
        const wall = std.Io.Clock.now(.awake, io).nanoseconds;
        if (options.durable) durable.begin(&server);
        for (0..options.ticks) |tick| {
            const out = if (options.walk_back) |back| @min(tick + 1, (2 * back) -| (tick + 1)) else tick + 1;
            const walk_to: ?f64 = if (options.walk != 0) 8 + options.walk * @as(f64, @floatFromInt(out)) else null;
            if (walk_to != null and count > 0) {
                const start = players.records[0].position;
                const packet = try Protocol.play.toServer.write(&buffers[tick % 2][0]).move_player_pos_rot();
                const x = try packet.x(walk_to.?);
                const y = try x.y(start.y);
                const z = try y.z(start.z);
                const yaw = try z.yRot(0);
                const pitch = try yaw.xRot(0);
                payloads[tick % 2][0][0] = (try pitch.value(.{ .onGround = true, .horizontalCollision = false })).finish();
            }
            if (options.edit_flood > 0 and options.edit_interval > 0 and tick % options.edit_interval == 0) {
                try flood(simulation.get(Chunks), spawn_world, options.edit_flood, tick / options.edit_interval, if ((tick / options.edit_interval) % 2 == 0) fence else air);
            } else if (options.edit_interval > 0 and tick % options.edit_interval == 0) {
                // Eight spots among the cows in turn, each a fence one time and air again the next.
                const spot: i32 = @intCast((edits / 2) % 8);
                try simulation.get(Chunks).setBlock(spawn_world, .{ .x = 8 + 4 * (spot - 4), .y = 65, .z = 9 }, if (edits % 2 == 0) fence else air);
                edits += 1;
            }
            if (options.ground_blocks and tick % 5 == 0) {
                // One block under the ground items in turn loses what covers it, then has it back.
                const reach: i32 = @intCast((std.math.sqrt(options.ground + 81) + 1) / 6 + 1);
                const width: usize = @intCast(2 * reach + 1);
                const spot = (tick / 10 * 37) % (width * width);
                try groundCover(simulation, spawn_world, 8 - reach + @as(i32, @intCast(spot % width)), 8 - reach + @as(i32, @intCast(spot / width)), tick % 10 != 0);
            }
            if (options.drop_edits > 0 and tick % options.drop_edits == 0) {
                const side = std.math.sqrt(options.drops) + 1;
                const index = (tick / options.drop_edits) % options.drops;
                try simulation.get(Chunks).setBlock(spawn_world, dropSupport(index, side), game_data.registry.block_air_default_state);
            }
            if (options.arrows > 0 and options.volley_interval > 0 and tick % options.volley_interval == 0) {
                if (count == 0) return error.ArrowsNeedAPlayer;
                try volley(simulation, spawn_world, options.arrows, volleys, options.tridents);
                volleys += 1;
            }
            if (options.block_edits > 0) try blockEdits(simulation, spawn_world, options, tick, edit_buffer);
            if ((options.tnt > 0 or options.tnt_stack > 0) and tick % options.tnt_interval == 0) {
                const tnt = simulation.get(vanilla.Tnt);
                for (0..options.tnt) |index| _ = try tnt.spawn(.{ .world = spawn_world, .position = tntSpot(tnt_rounds * options.tnt + index), .fuse = 1 });
                // Every other round the arrows come after the stack in the tick order: its blast
                // meets them before their turns, the rest after.
                const arrows_first = tnt_rounds % 2 == 0;
                if (options.cannon_arrows > 0 and arrows_first) try cannonVolley(simulation, spawn_world, options.cannon_arrows, tnt_rounds, options.cannon_rain);
                for (0..options.tnt_stack) |index| {
                    if (index % 64 == 63) try simulation.get(vanilla.Entities).settle();
                    _ = try tnt.spawn(.{ .world = spawn_world, .position = .{ @as(f64, @floatFromInt(stack_spot[0])) + 0.5, @floatFromInt(stack_spot[1]), @as(f64, @floatFromInt(stack_spot[2])) + 0.5 }, .fuse = options.tnt_fuse });
                }
                if (options.cannon_arrows > 0 and !arrows_first) try cannonVolley(simulation, spawn_world, options.cannon_arrows, tnt_rounds, options.cannon_rain);
                tnt_rounds += 1;
            }
            if (options.sand > 0 and tick % options.sand_interval == 0) {
                try sandRain(simulation, spawn_world, options, sand_rounds);
                sand_rounds += 1;
            }
            if (box) |tnt_box| {
                if (box_tick % box_period == 0) try tnt_box.feed(simulation, spawn_world, box_water, box_count);
                box_tick += 1;
            }
            if (options.item_checkpoints > 0 and tick % options.item_checkpoints == 0) {
                const dropped = simulation.get(vanilla.ItemEntities);
                try dropped.checkpoint(dropped.deps.storage);
            }
            if (options.restart_gap > 0 and options.restart_at != null and tick == options.restart_at.? + options.restart_gap) try simulation.get(vanilla.Projectiles).loadAgain();
            if (options.restart_at == tick) {
                if (options.restart_gap == 0) try simulation.get(vanilla.Projectiles).restart() else try simulation.get(vanilla.Projectiles).forgetAll();
                try simulation.get(vanilla.ItemEntities).restart();
            }
            const before_tick = tick_time;
            try advance(simulation, service, handles[0..count], payloads[tick % 2], mode, &packets, &recipients, &tick_time);
            if (options.durable) try durable.sample(allocator, &server);
            max_tick = @max(max_tick, tick_time - before_tick);
            falling_peak = @max(falling_peak, simulation.get(vanilla.FallingBlocks).count());
            if (options.tick_times) try writer.print("tick_time tick={d} us={d:.1}\n", .{ tick, @as(f64, @floatFromInt(tick_time - before_tick)) / 1000 });
            if (options.tnt_trace != null) try traceTnt(simulation, allocator, spawn_world, box.?, writer, tick);
            if (fire_room) |*room| try room.trace(simulation, spawn_world, writer, tick);
            for (cached_files) |file| if (file) |open| {
                _ = std.os.linux.fadvise(open.handle, 0, 0, std.os.linux.POSIX_FADV.DONTNEED);
            };
            if (options.digest) try writer.print("digest tick={d} mobs={x} orbs={x} projectiles={x} sent={x} items={x} mob_sent={x} item_sent={x} orb_sent={x} boats={x} boat_sent={x} tnt={x} tnt_sent={x} sand={x} sand_sent={x} packets={d} recipients={d} inhabited={d} wire={x}\n", .{ tick, try mobs.digest(), try simulation.get(vanilla.Experience).digest(), if (options.relative_digests) try simulation.get(vanilla.Projectiles).relativeDigest() else try simulation.get(vanilla.Projectiles).digest(), simulation.get(vanilla.Projectiles).sync.traced, try simulation.get(vanilla.ItemEntities).digest(), mobs.sync.traced, simulation.get(vanilla.ItemTick).sends.?.sync.traced, simulation.get(vanilla.Experience).sync.traced, try simulation.get(vanilla.Boats).digest(), simulation.get(vanilla.Boats).sync.traced, try simulation.get(vanilla.Tnt).digest(), simulation.get(vanilla.Tnt).sync.traced, try simulation.get(vanilla.FallingBlocks).digest(), simulation.get(vanilla.FallingBlocks).sync.traced, packets, recipients, try firstInhabited(simulation), wireDigest() });
        }
        cpus[sample] = @intCast(std.Io.Clock.now(.cpu_thread, io).nanoseconds - cpu);
        process_cpus += @intCast(std.Io.Clock.now(.cpu_process, io).nanoseconds - process_cpu);
        walls[sample] = @intCast(std.Io.Clock.now(.awake, io).nanoseconds - wall);
    }
    if (options.perf_control) |control| {
        const fifo = try std.Io.Dir.cwd().openFile(io, control, .{ .mode = .write_only });
        defer fifo.close(io);
        try fifo.writeStreamingAll(io, "disable\n");
    }
    // Cows walk into sections they have not read yet, so only a world without them is steady.
    // Items streaming through caches smaller than they are read on purpose, as are columns streamed.
    // Items kept awake read their stacks every tick.
    if (!options.stream and options.loop == 0 and options.cows + options.sheep + options.skeletons == 0 and options.orbs == 0 and options.volley_interval == 0 and options.drop_edits == 0 and options.block_edits + options.tnt + options.tnt_cube + options.tnt_stack + box_count + options.sand + options.sand_slab == 0 and reads != inventories.cache.metrics.reads.value() + inventories.items.metrics.reads.value() + chunks.cache.metrics.reads.value()) return error.UnexpectedSteadyStateReads;
    const snapshots = simulation.metrics.snapshot(stages);
    std.mem.sort(u64, cpus, {}, std.sort.asc(u64));
    std.mem.sort(u64, walls, {}, std.sort.asc(u64));
    const ticks = options.ticks * options.samples;
    const tick_ns = tick_time / ticks;
    try writer.print("{s: <10} {d: >7} {d: >7} {d: >11.2} {d: >11.2} {d: >11.2} {d: >10.2} {d: >12.2}\n", .{ @tagName(mode), count, @max(32, count), @as(f64, @floatFromInt(cpus[options.samples / 2])) / @as(f64, @floatFromInt(options.ticks)) / 1000, @as(f64, @floatFromInt(walls[options.samples / 2])) / @as(f64, @floatFromInt(options.ticks)) / 1000, @as(f64, @floatFromInt(tick_ns)) / 1000, @as(f64, @floatFromInt(packets)) / @as(f64, @floatFromInt(ticks)), @as(f64, @floatFromInt(recipients)) / @as(f64, @floatFromInt(ticks)) });
    try writer.print("  process_cpu={d:.2}us/tick (every thread)\n", .{@as(f64, @floatFromInt(process_cpus)) / @as(f64, @floatFromInt(ticks)) / 1000});
    try writer.print("  max_tick={d:.2}us\n", .{@as(f64, @floatFromInt(max_tick)) / 1000});
    if (options.tnt + options.tnt_cube + options.tnt_stack + box_count > 0) try writer.print("  tnt primed={d} explosions={d} arrows_pushed={d} arrows_on_tnt={d}\n", .{ simulation.get(vanilla.Tnt).count(), simulation.get(vanilla.Explosions).explosions, simulation.get(vanilla.Projectiles).pushed, simulation.get(vanilla.Tnt).struck });
    if (options.boats > 0) try writer.print("  boats now={d}\n", .{simulation.get(vanilla.Boats).count()});
    if (options.sand + options.sand_slab > 0) try writer.print("  falling now={d} peak={d}\n", .{ simulation.get(vanilla.FallingBlocks).count(), falling_peak });
    try writer.print("  bytes={d:.1}/tick (every client, measured ticks)\n", .{@as(f64, @floatFromInt(measured_bytes)) / @as(f64, @floatFromInt(ticks))});
    if (options.durable) try durable.print(allocator, writer, &server);
    var resting: usize = 0;
    var ticked: usize = 0;
    for (0..mobs.active.count) |active_at| {
        const index = mobs.active.at(active_at);
        const copy = try mobs.copyAt(@intCast(index));
        const mob = &copy;
        const rests = mobs.restOf(@intCast(index)) != .awake;
        if (rests) resting += 1;
        if (mob.idle.tick_count != ticks_before[index]) ticked += 1;
        if (options.detail and !rests and mob.idle.tick_count != ticks_before[index] and ticked % 97 == 0) try writer.print("  awake {any} v={any} ground={} hc={} fall={d} water={}\n", .{ mob.motion.position, mob.motion.velocity, mob.motion.on_ground, mob.motion.horizontal_collision, mob.motion.fall_distance, mob.entity.touching_water });
    }
    {
        const pool = &simulation.get(vanilla.Entities).pool;
        const held = simulation.get(vanilla.Entities);
        try writer.print("  entity pool pages={d} used={d} entities={d}\n", .{ pool.pageCount(), pool.pageCount() - pool.freeCount(), held.directory.count() });
    }
    {
        const tracking = simulation.get(vanilla.Tracking);
        const done = tracking.stats;
        const was = tracking_before;
        const per: f64 = @floatFromInt(ticks);
        try writer.print("  tracking logged={d:.1} quiet={d:.1} anchored={d:.2} slack_moves={d:.1} columns={d:.1} measured={d:.1} asked={d:.1} changed={d:.1} near={d:.1} walks={d:.2} tiles={d} /tick\n", .{ @as(f64, @floatFromInt(done.logged - was.logged)) / per, @as(f64, @floatFromInt(done.logged_quiet - was.logged_quiet)) / per, @as(f64, @floatFromInt(done.anchored - was.anchored)) / per, @as(f64, @floatFromInt(done.slack_moves - was.slack_moves)) / per, @as(f64, @floatFromInt(done.columns - was.columns)) / per, @as(f64, @floatFromInt(done.measured - was.measured)) / per, @as(f64, @floatFromInt(done.asked - was.asked)) / per, @as(f64, @floatFromInt(done.changed - was.changed)) / per, @as(f64, @floatFromInt(done.near_measured - was.near_measured)) / per, @as(f64, @floatFromInt(done.edge_walks - was.edge_walks)) / per, done.tiles_made });
    }
    if (options.arrows > 0 or options.flying > 0) try writer.print("  arrows={d} volleys={d}\n", .{ simulation.get(vanilla.Projectiles).activeCount(), volleys });
    if (options.cows + options.sheep + options.skeletons > 0) try writer.print("  domain_revision={d} audience_changes={d} cows={d} ticked={d} resting={d} idle_ticks={d} blocks={d} rare_lanes={d} travels_skipped={d} travels_run={d} path_searches={d:.3}/tick edits={d} edit_recomputes={d} edits_answered_early={d}\n", .{ mobs.deps.domains.revision, mobs.audience_changes, mobs.active.count, ticked, resting, mobs.idle_ticks - idle_before, mobs.idle_blocks - blocks_before, mobs.rare_lanes - rare_before, mobs.travels_skipped - skipped_before, mobs.travels_run - run_before, @as(f64, @floatFromInt(mobs.path_searches - searches_before)) / @as(f64, @floatFromInt(ticks)), edits, mobs.edit_recomputes - recomputes_before, mobs.edits_answered_early });
    if (options.detail) for (snapshots, before[0..snapshots.len]) |after, previous| {
        if (after.kind == .counter) {
            const operations = after.value - previous.value;
            if (operations != 0) try writer.print("  {s} {d:.2} /tick\n", .{ after.name, @as(f64, @floatFromInt(operations)) / @as(f64, @floatFromInt(ticks)) });
            continue;
        }
        if (after.kind != .timer or !(std.mem.endsWith(u8, after.name, ".tick") or std.mem.endsWith(u8, after.name, ".checkpoint"))) continue;
        const calls = after.count - previous.count;
        if (calls == 0) continue;
        try writer.print("  {s} {d:.2} us/tick\n", .{ after.name, @as(f64, @floatFromInt(after.total - previous.total)) / @as(f64, @floatFromInt(ticks)) / 1000 });
    };
    try writer.flush();
}

/// Whether each tick holds tracking to the rule, as `--check-tracking` asks.
var checking_tracking = false;

/// Each player's stream of packets so far, hashed, when digests are asked: what clients receive,
/// however replication groups its sends.
var wire_streams: []u64 = &.{};
/// Bytes every client got over the measured ticks, every packet's, for runs to be held to.
var measured_bytes: u64 = 0;
var measuring = false;
/// boss_bar in 1.21.8, the release the check builds: other releases hash it too.
const boss_bar_id: ?u8 = if (protocols.implementations[0].protocol_number == 772) 9 else null;

/// A packet's id, its first varint: 255 for one too short to have it.
/// The fuzz runner's scene: one player walking through terrain streamed far around before it
/// starts, a second coming and going. The sweep's is small, so a restart at every tick of it is
/// quick.
fn fuzzScene(options: Options) Options {
    var scene = options;
    scene.players = 1;
    scene.mode = .one_moving;
    scene.stream = true;
    scene.samples = 1;
    scene.durable = true;
    // Rows through the log, each held to what its table stores, so each table's writes are counted.
    scene.keeper = options.fuzz_mode == .replay;
    scene.audit = scene.keeper;
    scene.uring = scene.keeper;
    switch (options.fuzz_mode) {
        .replay, .restarts => {
            scene.view_distance = 20;
            scene.simulation_distance = 7;
            scene.warm = 800;
        },
        .sweep => {
            scene.view_distance = 8;
            scene.simulation_distance = 7;
            scene.warm = 60;
        },
    }
    return scene;
}

/// Where a fuzz run keeps its world, made empty.
fn fuzzWorld(allocator: std.mem.Allocator, io: std.Io, seed: u64, which: []const u8) ![]u8 {
    const directory = try std.fmt.allocPrint(allocator, ".zig-cache/tick-bench/{d}-fuzz-{d}-{s}", .{ std.os.linux.getpid(), seed, which });
    defer allocator.free(directory);
    std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    try std.Io.Dir.cwd().createDirPath(io, directory);
    return std.fmt.allocPrint(allocator, "{s}/world", .{directory});
}

fn removeWorld(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, std.fs.path.dirname(path).?) catch {};
}

/// The events before a tick and the tick itself, as both the straight run and its replays meet
/// them: live, the tick's input comes from the connections and is recorded; replayed, from the
/// record, and the second player's comings and goings are in it.
const guest_name: [16]u8 = .{'q'} ++ @as([15]u8, @splat(0));

fn fuzzTick(server: *Server, fuzz: *?Fuzz, straight: *fuzzing_module.Run, scene: Options, index: usize, counters: *[3]u64) !void {
    const simulation = server.simulation;
    const tick = index + 1;
    if (index == scene.warm) fuzz.* = try Fuzz.init(simulation, straight.seed);
    if (fuzz.*) |*events| {
        const world = try simulation.get(Players).spawnWorld();
        try events.step(simulation, world, tick, straight, !server.service.occupied[1].load(.acquire));
        const player = simulation.get(Players).records[0];
        const packet = try Protocol.play.toServer.write(&server.buffers[index % 2][0]).move_player_pos_rot();
        const x = try packet.x(events.playerX());
        const y = try x.y(player.position.y);
        const z = try y.z(player.position.z);
        const yaw = try z.yRot(0);
        const pitch = try yaw.xRot(0);
        server.payloads[index % 2][0][0] = (try pitch.value(.{ .onGround = true, .horizontalCollision = false })).finish();
        if (replaying == null) if (events.presence) |presence| {
            const handle: sessions.Handle = .{ .index = 1, .generation = events.generation };
            // No connection comes in for the guest: its slot is taken here, as accepting it would.
            if (presence == .join) server.service.occupied[1].store(true, .release);
            const event: sessions.Event = switch (presence) {
                .join => .{ .joined = .{ .handle = handle, .protocol = protocols.implementations[0].protocol_number, .uuid = 2, .name = guest_name, .name_len = 1 } },
                .leave => .{ .left = handle },
            };
            if (!server.service.push(event)) return error.BenchmarkInputFull;
        };
    }
    try advance(simulation, server.service, server.handles[0..1], server.payloads[index % 2], .one_moving, &counters[0], &counters[1], &counters[2]);
}

/// Why a restart after this tick is hard: something is under way across it.
fn hardReason(server: *Server, fuzz: ?Fuzz) ?fuzzing_module.Why {
    const simulation = server.simulation;
    if (fuzz) |events| if (events.presence) |presence| return switch (presence) {
        .join => .join,
        .leave => .leave,
    };
    if (simulation.inputs.next_count > 0) return .releases;
    if (simulation.get(vanilla.Tnt).count() > 0) return .fuses;
    const blocks = simulation.get(vanilla.WorldBlocks);
    if (blocks.asked_count > 0) return .asks;
    const domains = &blocks.deps.domains.simulation;
    if (domains.started(.readable).len + domains.stopped(.readable).len > 0) return .columns;
    return null;
}

/// A seed's straight run: every tick recorded, its digest kept, and a checkpoint after each tick a
/// trial will restart from.
fn fuzzStraight(allocator: std.mem.Allocator, io: std.Io, scene: Options, straight: *fuzzing_module.Run, writer: *std.Io.Writer) !void {
    const path = try fuzzWorld(allocator, io, straight.seed, "straight");
    defer allocator.free(path);
    defer removeWorld(io, path);
    var server: Server = undefined;
    try server.open(allocator, io, scene, 1, .one_moving, path, .fresh, true);
    defer server.close();
    recording = straight;
    defer recording = null;
    const total = scene.warm + scene.ticks;
    // Restarts at random ticks, drawn apart from the events so those are the same with or without.
    var planner: std.Random.DefaultPrng = .init(straight.seed ^ 0x5eed_7e57_a11);
    const r = planner.random();
    var planned: [4]u64 = undefined;
    for (&planned) |*tick| tick.* = 1 + r.uintLessThan(u64, total - 1);
    var taken: [@typeInfo(fuzzing_module.Why).@"enum".field_names.len]usize = @splat(0);
    var durable: Durable = .{};
    defer durable.deinit(allocator);
    var fuzz: ?Fuzz = null;
    var counters: [3]u64 = @splat(0);
    for (0..total) |index| {
        const tick: u64 = index + 1;
        try fuzzTick(&server, &fuzz, straight, scene, index, &counters);
        if (index == scene.warm) durable.begin(&server) else if (index > scene.warm) try durable.sample(allocator, &server);
        const simulation = server.simulation;
        const why: ?fuzzing_module.Why = why: {
            if (simulation.inputs.checkpoint) break :why .requested;
            if (tick == total) break :why null;
            if (scene.fuzz_mode == .replay) break :why null;
            if (scene.fuzz_mode == .sweep) break :why .sweep;
            if (tick == 1) break :why .first;
            if (tick == total - 1) break :why .last;
            if (std.mem.indexOfScalar(u64, &planned, tick) != null) break :why .random;
            // Two of each hard kind at the most, spread out.
            const hard = hardReason(&server, fuzz) orelse break :why null;
            if (taken[@backingInt(hard)] < 2 and fuzzing_module.chance(r, 20)) break :why hard;
            break :why null;
        };
        if (why) |reason| {
            if (!simulation.inputs.checkpoint) {
                try simulation.checkpointNow();
                straight.amendInputs(simulation.inputs.record());
            }
            taken[@backingInt(reason)] += 1;
            try straight.checkpointed(tick, reason);
        }
        try straight.record(simulation);
    }
    if (scene.durable) try durable.print(allocator, writer, &server);
}

/// Replays a straight run from its records, restarting from the store after each tick named, and
/// holds every tick to the straight run's. Whether all agreed.
fn fuzzTrial(allocator: std.mem.Allocator, io: std.Io, scene: Options, straight: *fuzzing_module.Run, restarts: []const u64, writer: *std.Io.Writer) !bool {
    const path = try fuzzWorld(allocator, io, straight.seed, "trial");
    defer allocator.free(path);
    defer removeWorld(io, path);
    var server: Server = undefined;
    try server.open(allocator, io, scene, 1, .one_moving, path, .fresh, true);
    var open = true;
    defer if (open) server.close();
    replaying = straight;
    defer replaying = null;
    straight.replayed = 0;
    var fuzz: ?Fuzz = null;
    var counters: [3]u64 = @splat(0);
    var next: usize = 0;
    std.log.info("trial seed={d} restarts={any}", .{ straight.seed, restarts });
    for (0..straight.inputs.items.len) |index| {
        const tick: u64 = index + 1;
        fuzzTick(&server, &fuzz, straight, scene, index, &counters) catch |err| {
            std.log.err("trial seed={d} tick={d} after restarts {any}: {t}", .{ straight.seed, tick, restarts[0..next], err });
            return err;
        };
        if (!try straight.agrees(server.simulation, tick, restarts[0..next], writer)) return false;
        if (next < restarts.len and restarts[next] == tick) {
            open = false;
            server.crash();
            try server.open(allocator, io, scene, 1, .one_moving, path, .restart, true);
            open = true;
            next += 1;
        }
    }
    if (straight.replayed != straight.inputs.items.len) return error.ReplayLeftTicks;
    return true;
}

/// Each seed's straight run, then its trials: a restart from each checkpoint alone, then from all
/// of them in turn. Whether every trial agreed with its straight run.
fn fuzzSeed(allocator: std.mem.Allocator, io: std.Io, options: Options, seed: u64, writer: *std.Io.Writer) !bool {
    const scene = fuzzScene(options);
    var straight: fuzzing_module.Run = .{ .allocator = allocator, .seed = seed };
    defer straight.deinit();
    const started = std.Io.Clock.now(.awake, io).nanoseconds;
    try fuzzStraight(allocator, io, scene, &straight, writer);
    var agreed = true;
    var trials: usize = 0;
    var restarts: usize = 0;
    if (scene.fuzz_mode == .replay) {
        trials += 1;
        if (!try fuzzTrial(allocator, io, scene, &straight, &.{}, writer)) agreed = false;
    }
    if (scene.fuzz_mode != .replay) {
        for (straight.checkpoints.items) |checkpoint| {
            trials += 1;
            restarts += 1;
            if (!try fuzzTrial(allocator, io, scene, &straight, &.{checkpoint.tick}, writer)) {
                agreed = false;
                break;
            }
            try writer.flush();
        }
    }
    if (agreed and scene.fuzz_mode == .restarts and straight.checkpoints.items.len > 1) {
        const every = try allocator.alloc(u64, straight.checkpoints.items.len);
        defer allocator.free(every);
        for (every, straight.checkpoints.items) |*tick, checkpoint| tick.* = checkpoint.tick;
        trials += 1;
        restarts += every.len;
        if (!try fuzzTrial(allocator, io, scene, &straight, every, writer)) agreed = false;
    }
    const seconds = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - started)) / std.time.ns_per_s;
    try writer.print("fuzz seed={d} mode={s}: {d} ticks, {d} trials, {d} restarts, {s} on {d} parts, {d:.1} s\n", .{ seed, @tagName(scene.fuzz_mode), straight.inputs.items.len, trials, restarts, if (agreed) "every one agrees" else "PARTED", straight.count, seconds });
    try writer.flush();
    return agreed;
}

fn packetId(bytes: []const u8) u8 {
    var at: usize = 0;
    const id = varint(bytes, &at) orelse return 255;
    return @intCast(@min(id, 255));
}

fn varint(bytes: []const u8, at: *usize) ?u32 {
    var value: u32 = 0;
    var shift: u5 = 0;
    while (at.* < bytes.len) {
        const byte = bytes[at.*];
        at.* += 1;
        value |= @as(u32, byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return value;
        if (shift == 28) return null;
        shift += 7;
    }
    return null;
}

fn wireDigest() u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.sliceAsBytes(wire_streams));
    return hasher.final();
}

fn advance(simulation: *Simulation, service: *sessions.Service, handles: []const sessions.Handle, payloads: []const [1][]const u8, mode: Mode, packets: *u64, recipients: *u64, tick_time: *u64) !void {
    for (handles) |handle| {
        service.credit[handle.index].store(@as(u64, handle.generation) << 32 | sessions.Service.active, .release);
        // A replayed tick takes its input from the record, nothing from the connections.
        if (replaying == null and mode != .idle and mode != .boundary and (mode != .one_moving or handle.index == 0)) {
            service.releases[handle.index].store(0, .release);
            if (!service.push(.{ .input = .{ .handle = handle, .protocol = protocols.implementations[0].protocol_number, .packets = .{ .packets = &payloads[handle.index] } } })) return error.BenchmarkInputFull;
        }
    }
    // As a server does: a bound nearly reached stops it before the next tick.
    if (simulation.stopReason()) |reason| return reason;
    const tick_started = std.Io.Clock.now(.awake, simulation.io).nanoseconds;
    const timer = simulation.server_tick.start();
    if (mode == .boundary) {
        service.beginTick();
        service.endTick(true);
        service.flush();
    } else if (replaying) |source| {
        try simulation.replay(try source.nextInputs());
    } else {
        try simulation.tick(.{ .milliseconds = 0 });
        if (recording) |target| try target.keepInputs(simulation.inputs.record());
    }
    if (checking_tracking) try simulation.get(vanilla.Tracking).check();
    if (streamed) |terrain| try terrain.poll();
    if (threaded) |terrain| try terrain.check();
    timer.end();
    tick_time.* += @intCast(std.Io.Clock.now(.awake, simulation.io).nanoseconds - tick_started);
    var batch = service.outputBatch();
    while (batch.next()) |packet| {
        // Its clients take each batch of chunks as it comes.
        if (streamed) |terrain| terrain.streaming.clientsTook(packet) else if (threaded) |terrain| terrain.terrain.streaming.clientsTook(packet);
        // Packet by packet, as each recipient's client gets them, however they were packed.
        var pieces = sessions.Pieces.ofBytes(packet.bytes, packet.meta.pieces);
        while (pieces.next()) |bytes| {
            packets.* += 1;
            if (measuring) measured_bytes += bytes.len * packet.recipients.len;
            recipients.* += packet.recipients.len;
            if (wire_streams.len != 0) {
                // The bench's boss bar shows its tick times, which no two runs share.
                if (packetId(bytes) == boss_bar_id) continue;
                var each = packet.recipients.iterator();
                while (each.next()) |handle| wire_streams[handle.index] = std.hash.Wyhash.hash(wire_streams[handle.index], bytes);
            }
        }
    }
    for (handles) |handle| _ = service.releases[handle.index].swap(0, .acq_rel);
}

pub fn main(init: std.process.Init) !void {
    var options: Options = .{};
    var args = init.minimal.args.iterate();
    _ = args.skip();
    while (args.next()) |argument| {
        if (std.mem.startsWith(u8, argument, "--players=")) {
            options.players = try std.fmt.parseInt(usize, argument[10..], 10);
        } else if (std.mem.startsWith(u8, argument, "--view-distance=")) {
            options.view_distance = try std.fmt.parseInt(i32, argument[16..], 10);
        } else if (std.mem.startsWith(u8, argument, "--simulation-distance=")) {
            options.simulation_distance = try std.fmt.parseInt(i32, argument[22..], 10);
        } else if (std.mem.startsWith(u8, argument, "--mode=")) {
            options.mode = std.meta.stringToEnum(Mode, argument[7..]) orelse return error.InvalidMode;
        } else if (std.mem.startsWith(u8, argument, "--ticks=")) {
            options.ticks = try std.fmt.parseInt(usize, argument[8..], 10);
        } else if (std.mem.startsWith(u8, argument, "--samples=")) {
            options.samples = try std.fmt.parseInt(usize, argument[10..], 10);
        } else if (std.mem.startsWith(u8, argument, "--cows=")) {
            options.cows = try std.fmt.parseInt(usize, argument[7..], 10);
        } else if (std.mem.eql(u8, argument, "--ground-blocks")) {
            options.ground_blocks = true;
        } else if (std.mem.startsWith(u8, argument, "--ground-kinds=")) {
            options.ground_kinds = std.math.clamp(try std.fmt.parseInt(usize, argument[15..], 10), 1, 9);
        } else if (std.mem.startsWith(u8, argument, "--loop=")) {
            options.loop = try std.fmt.parseInt(usize, argument[7..], 10);
        } else if (std.mem.startsWith(u8, argument, "--ground=")) {
            options.ground = try std.fmt.parseInt(usize, argument[9..], 10);
        } else if (std.mem.startsWith(u8, argument, "--skeletons=")) {
            options.skeletons = try std.fmt.parseInt(usize, argument[12..], 10);
        } else if (std.mem.eql(u8, argument, "--survival")) {
            options.survival = true;
        } else if (std.mem.startsWith(u8, argument, "--time=")) {
            options.time = try std.fmt.parseInt(i64, argument[7..], 10);
        } else if (std.mem.startsWith(u8, argument, "--sheep=")) {
            options.sheep = try std.fmt.parseInt(usize, argument[8..], 10);
        } else if (std.mem.eql(u8, argument, "--no-herd")) {
            options.herd = false;
        } else if (std.mem.startsWith(u8, argument, "--cow-spacing=")) {
            options.cow_spacing = try std.fmt.parseFloat(f64, argument[14..]);
        } else if (std.mem.startsWith(u8, argument, "--perf-control=")) {
            options.perf_control = argument[15..];
        } else if (std.mem.eql(u8, argument, "--love")) {
            options.love = true;
        } else if (std.mem.eql(u8, argument, "--tempt")) {
            options.tempt = true;
        } else if (std.mem.startsWith(u8, argument, "--settle=")) {
            options.settle = try std.fmt.parseInt(usize, argument[9..], 10);
        } else if (std.mem.startsWith(u8, argument, "--cow-offset=")) {
            options.cow_offset = try std.fmt.parseFloat(f64, argument[13..]);
        } else if (std.mem.startsWith(u8, argument, "--arrows=")) {
            options.arrows = try std.fmt.parseInt(usize, argument[9..], 10);
        } else if (std.mem.startsWith(u8, argument, "--restart-at=")) {
            options.restart_at = try std.fmt.parseInt(usize, argument[13..], 10);
        } else if (std.mem.startsWith(u8, argument, "--restart-gap=")) {
            options.restart_gap = try std.fmt.parseInt(usize, argument[14..], 10);
        } else if (std.mem.eql(u8, argument, "--vanilla-item-sync")) {
            options.vanilla_item_sync = true;
        } else if (std.mem.eql(u8, argument, "--relative-digests")) {
            options.relative_digests = true;
        } else if (std.mem.startsWith(u8, argument, "--item-checkpoints=")) {
            options.item_checkpoints = try std.fmt.parseInt(usize, argument[19..], 10);
        } else if (std.mem.eql(u8, argument, "--stream")) {
            options.stream = true;
        } else if (std.mem.eql(u8, argument, "--unforced")) {
            options.unforced = true;
        } else if (std.mem.startsWith(u8, argument, "--drop-stack=")) {
            options.drop_stack = try std.fmt.parseInt(usize, argument[13..], 10);
        } else if (std.mem.startsWith(u8, argument, "--drop-edits=")) {
            options.drop_edits = try std.fmt.parseInt(usize, argument[13..], 10);
        } else if (std.mem.startsWith(u8, argument, "--drops=")) {
            options.drops = try std.fmt.parseInt(usize, argument[8..], 10);
        } else if (std.mem.eql(u8, argument, "--check-tracking")) {
            options.check_tracking = true;
        } else if (std.mem.startsWith(u8, argument, "--warm=")) {
            options.warm = try std.fmt.parseInt(usize, argument[7..], 10);
        } else if (std.mem.startsWith(u8, argument, "--flying=")) {
            options.flying = try std.fmt.parseInt(usize, argument[9..], 10);
        } else if (std.mem.eql(u8, argument, "--tridents")) {
            options.tridents = true;
        } else if (std.mem.startsWith(u8, argument, "--volley-interval=")) {
            options.volley_interval = try std.fmt.parseInt(usize, argument[18..], 10);
        } else if (std.mem.startsWith(u8, argument, "--edit-interval=")) {
            options.edit_interval = try std.fmt.parseInt(usize, argument[16..], 10);
        } else if (std.mem.eql(u8, argument, "--detail")) {
            options.detail = true;
        } else if (std.mem.startsWith(u8, argument, "--fuzz=")) {
            const seeds = argument[7..];
            const dash = std.mem.indexOfScalar(u8, seeds, '-');
            const first = try std.fmt.parseInt(u64, seeds[0 .. dash orelse seeds.len], 10);
            options.fuzz = .{ first, if (dash) |at| try std.fmt.parseInt(u64, seeds[at + 1 ..], 10) else first };
        } else if (std.mem.startsWith(u8, argument, "--fuzz-mode=")) {
            options.fuzz_mode = std.meta.stringToEnum(fuzzing_module.Mode, argument[12..]) orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, argument, "--keeper")) {
            options.keeper = true;
        } else if (std.mem.eql(u8, argument, "--durable")) {
            options.durable = true;
        } else if (std.mem.eql(u8, argument, "--audit")) {
            options.audit = true;
        } else if (std.mem.startsWith(u8, argument, "--autosave=")) {
            options.autosave = try std.fmt.parseInt(u32, argument[11..], 10);
        } else if (std.mem.startsWith(u8, argument, "--edit-flood=")) {
            options.edit_flood = try std.fmt.parseInt(usize, argument[13..], 10);
        } else if (std.mem.startsWith(u8, argument, "--orbs=")) {
            options.orbs = try std.fmt.parseInt(usize, argument[7..], 10);
        } else if (std.mem.startsWith(u8, argument, "--orb-spacing=")) {
            options.orb_spacing = try std.fmt.parseFloat(f64, argument[14..]);
        } else if (std.mem.startsWith(u8, argument, "--orb-origin=")) {
            options.orb_origin = try std.fmt.parseFloat(f64, argument[13..]);
        } else if (std.mem.startsWith(u8, argument, "--walk=")) {
            options.walk = try std.fmt.parseFloat(f64, argument[7..]);
        } else if (std.mem.startsWith(u8, argument, "--walk-back=")) {
            options.walk_back = try std.fmt.parseInt(usize, argument[12..], 10);
        } else if (std.mem.startsWith(u8, argument, "--boats=")) {
            options.boats = try std.fmt.parseInt(usize, argument[8..], 10);
        } else if (std.mem.eql(u8, argument, "--boats-water")) {
            options.boats_water = true;
        } else if (std.mem.eql(u8, argument, "--ice")) {
            options.ice = true;
        } else if (std.mem.eql(u8, argument, "--drop-page-cache")) {
            options.drop_page_cache = true;
        } else if (std.mem.startsWith(u8, argument, "--mob-edits=")) {
            options.mob_edits = try std.fmt.parseInt(u32, argument[12..], 10);
        } else if (std.mem.eql(u8, argument, "--digest")) {
            options.digest = true;
        } else if (std.mem.eql(u8, argument, "--uring")) {
            options.uring = true;
        } else if (std.mem.startsWith(u8, argument, "--block-edits=")) {
            options.block_edits = try std.fmt.parseInt(usize, argument[14..], 10);
        } else if (std.mem.startsWith(u8, argument, "--edit-layout=")) {
            options.edit_layout = std.meta.stringToEnum(EditLayout, argument[14..]) orelse return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, argument, "--edit-sections=")) {
            options.edit_sections = try std.fmt.parseInt(usize, argument[16..], 10);
        } else if (std.mem.startsWith(u8, argument, "--edit-per-section=")) {
            options.edit_per_section = try std.fmt.parseInt(usize, argument[19..], 10);
        } else if (std.mem.startsWith(u8, argument, "--edit-y=")) {
            options.edit_y = try std.fmt.parseInt(i32, argument[9..], 10);
        } else if (std.mem.startsWith(u8, argument, "--edit-block=")) {
            options.edit_block = argument[13..];
        } else if (std.mem.startsWith(u8, argument, "--edit-batch=")) {
            options.edit_batch = try std.fmt.parseInt(usize, argument[13..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt=")) {
            options.tnt = try std.fmt.parseInt(usize, argument[6..], 10);
        } else if (std.mem.startsWith(u8, argument, "--sand=")) {
            options.sand = try std.fmt.parseInt(usize, argument[7..], 10);
        } else if (std.mem.startsWith(u8, argument, "--sand-interval=")) {
            options.sand_interval = try std.fmt.parseInt(usize, argument[16..], 10);
        } else if (std.mem.startsWith(u8, argument, "--sand-height=")) {
            options.sand_height = try std.fmt.parseInt(usize, argument[14..], 10);
        } else if (std.mem.startsWith(u8, argument, "--sand-slab=")) {
            options.sand_slab = try std.fmt.parseInt(usize, argument[12..], 10);
        } else if (std.mem.startsWith(u8, argument, "--sand-depth=")) {
            options.sand_depth = try std.fmt.parseInt(usize, argument[13..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt-interval=")) {
            options.tnt_interval = try std.fmt.parseInt(usize, argument[15..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt-cube=")) {
            options.tnt_cube = try std.fmt.parseInt(usize, argument[11..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt-stack=")) {
            options.tnt_stack = try std.fmt.parseInt(usize, argument[12..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt-water=")) {
            options.tnt_water = try std.fmt.parseInt(usize, argument[12..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt-chain=")) {
            options.tnt_chain = try std.fmt.parseInt(usize, argument[12..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt-trace=")) {
            options.tnt_trace = try std.fmt.parseInt(i64, argument[12..], 10);
        } else if (std.mem.startsWith(u8, argument, "--fire-trace=")) {
            options.fire_trace = try std.fmt.parseInt(i64, argument[13..], 10);
        } else if (std.mem.startsWith(u8, argument, "--tnt-fuse=")) {
            options.tnt_fuse = try std.fmt.parseInt(i16, argument[11..], 10);
        } else if (std.mem.startsWith(u8, argument, "--cannon-arrows=")) {
            options.cannon_arrows = try std.fmt.parseInt(usize, argument[16..], 10);
        } else if (std.mem.eql(u8, argument, "--cannon-rain")) {
            options.cannon_rain = true;
        } else if (std.mem.eql(u8, argument, "--tick-times")) {
            options.tick_times = true;
        } else if (std.mem.eql(u8, argument, "--no-instrumentation")) {
            options.instrumentation = false;
        } else return error.InvalidArgument;
    }
    if (options.ticks == 0 or options.samples == 0 or options.samples > 99) return error.InvalidArgument;
    if (options.edit_layout == .grid) {
        if (options.edit_sections == 0 or options.edit_sections > 289 or options.edit_per_section == 0 or options.edit_per_section > 4096) return error.InvalidArgument;
        options.block_edits = options.edit_sections * options.edit_per_section;
    }
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &output_buffer);
    if (options.fuzz) |seeds| {
        // A replay that agrees proves little of a still path or a checkpoint, the simulation checked
        // against itself as it runs does.
        if (!entities.verify) {
            std.debug.print("the fuzz runner checks every still path against its full tick and every checkpoint against the tick digest: build with -Dverify or in Debug\n", .{});
            return error.SimulationUnchecked;
        }
        var parted = false;
        var seed = seeds[0];
        while (seed <= seeds[1]) : (seed += 1) {
            if (!try fuzzSeed(std.heap.page_allocator, init.io, options, seed, &output.interface)) parted = true;
        }
        if (parted) return error.RunsPart;
        return;
    }
    try output.interface.writeAll("# Synthetic sessions, vanilla gameplay plus TPS, autosave off, terrain worker excluded. Boundary mode measures Sessions lifecycle without gameplay.\n# CPU/wall columns include harness work. Tick is mean simulation wall time including instrumentation.\n");
    try output.interface.writeAll("mode       players   slots      cpu_us     wall_us     tick_us    packets   recipients\n");
    const counts = [_]usize{ 0, 2, 16, 64, 256 };
    const selected_counts = [_]usize{options.players orelse 0};
    const selected: []const usize = if (options.players != null) &selected_counts else &counts;
    for (selected) |count| {
        for (std.enums.values(Mode)) |mode| {
            if (options.mode) |chosen| if (chosen != mode) continue;
            try run(std.heap.page_allocator, init.io, options, count, mode, &output.interface);
        }
    }
    try output.interface.flush();
}

/// How long players have spent near the first player's column: one more each tick a player is
/// near it.
fn firstInhabited(simulation: *Simulation) !i64 {
    const player = simulation.get(Players).records[0];
    if (!player.inWorld()) return 0;
    return simulation.get(vanilla.LocalDifficulty).inhabited(.{ .world = player.world, .x = @intFromFloat(@floor(player.position.x / 16)), .z = @intFromFloat(@floor(player.position.z / 16)) });
}
