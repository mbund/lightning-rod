//! Fire and soul fire, as vanilla 1.21.8's FireBlock, SoulFireBlock and BaseFireBlock: where they
//! can be and what state they take, the fire's scheduled tick that ages it, burns out what is
//! beside it and spreads into air near what burns, and what goes out when it can no longer stay.
//! Nether portals that fire would light are left out, as is everything but the block itself:
//! what lights fire calls `stateAt` and sets it.

const std = @import("std");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const chunks = @import("chunks");
const game_data = @import("game_data");
const ticks = @import("ticks").ticks;
const random_ticks = @import("random_ticks").random_ticks;
const Worlds = @import("worlds").Worlds;
const Blocks = @import("vanilla_content").blocks.Blocks;
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
const Dimensions = @import("vanilla_content").dimensions.Dimensions;
const state_names = @import("vanilla_content").state_names;
const Levels = @import("vanilla_bodies").levels.Levels;
const difficulty = @import("vanilla_difficulty");
const Rain = @import("vanilla_bodies").rain.Rain;
const Touch = @import("vanilla_bodies").block_effects.Touch;

const assert = std.debug.assert;
const registry = game_data.registry;

/// What a block that catches fire does as it burns away, which the block is gone for by then:
/// TntBlock.prime, as FireBlock.checkBurnOut calls it.
pub const CaughtFire = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, world: u32, position: chunks.Position) anyerror!void,
};

/// The sides a fire clings to, as FireBlock.PROPERTY_BY_DIRECTION: every direction but down.
pub const Faces = packed struct(u5) {
    up: bool = false,
    north: bool = false,
    south: bool = false,
    west: bool = false,
    east: bool = false,
};

/// Direction.values(): down, up, north, south, west, east.
const directions = [6][3]i32{ .{ 0, -1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 }, .{ -1, 0, 0 }, .{ 1, 0, 0 } };
/// The bit of a sturdy up face in the physics snapshot, whose faces go west, east, north, south,
/// down, up.
const sturdy_up: u8 = 1 << 5;
const age_max = 15;
/// Soul fire's one state, which burns bodies harder.
var soul_fire_state: u16 = undefined;

/// Fire's states by age and faces, and the age of each, read from the state names once.
pub const States = struct {
    first: u16,
    last: u16,
    by: [age_max + 1][32]u16,
    ages: [512]u4,
    faces: [512]Faces,
    soul_fire: u16,

    pub fn init() !States {
        var self: States = undefined;
        const fire = registry.blocks[registry.block_state_to_block[try stateId("minecraft:fire[age=0,east=false,north=false,south=false,up=false,west=false]")]];
        self.first = @intCast(fire.min_state);
        self.last = @intCast(fire.max_state);
        if (self.last - self.first + 1 != self.ages.len) return error.UnknownBlockState;
        var name: [96]u8 = undefined;
        for (0..age_max + 1) |aged| for (0..32) |bits| {
            const faces: Faces = @bitCast(@as(u5, @intCast(bits)));
            const state = try stateId(try std.fmt.bufPrint(&name, "minecraft:fire[age={d},east={},north={},south={},up={},west={}]", .{ aged, faces.east, faces.north, faces.south, faces.up, faces.west }));
            self.by[aged][bits] = state;
            self.ages[state - self.first] = @intCast(aged);
            self.faces[state - self.first] = faces;
        };
        self.soul_fire = try stateId("minecraft:soul_fire");
        return self;
    }

    pub fn isFire(self: *const States, state: u16) bool {
        return state >= self.first and state <= self.last;
    }

    pub fn age(self: *const States, state: u16) u4 {
        assert(self.isFire(state));
        return self.ages[state - self.first];
    }

    pub fn of(self: *const States, age_value: u4, faces: Faces) u16 {
        return self.by[age_value][@as(u5, @bitCast(faces))];
    }

    /// The same fire, of another age.
    pub fn withAge(self: *const States, state: u16, age_value: u4) u16 {
        assert(self.isFire(state));
        return self.of(age_value, self.faces[state - self.first]);
    }
};

fn stateId(name: []const u8) !u16 {
    return @intCast(registry.blockStateId(name) orelse return error.UnknownBlockState);
}

/// FireBlock.getIgniteOdds and getBurnOdds of a state, none for a waterlogged one.
fn odds(state: u16) game_data.physics_data.Flammability {
    return game_data.physics.flammability(state);
}

/// FireBlock.canBurn.
fn canBurn(state: u16) bool {
    return odds(state).ignite > 0;
}

/// FireBlock.getStateForPlacement, of the states below and around: a plain fire over a block
/// that burns or holds it up, otherwise one on every side that burns. `around` is in
/// Direction.values() order.
pub fn placementFaces(below_sturdy: bool, around: [6]u16) Faces {
    if (canBurn(around[0]) or below_sturdy) return .{};
    return .{ .up = canBurn(around[1]), .north = canBurn(around[2]), .south = canBurn(around[3]), .west = canBurn(around[4]), .east = canBurn(around[5]) };
}

/// FireBlock.isValidFireLocation: something beside it burns.
pub fn validLocation(around: [6]u16) bool {
    for (around) |state| if (canBurn(state)) return true;
    return false;
}

/// FireBlock.canSurvive: held up from below, or beside something that burns.
pub fn survives(below_sturdy: bool, around: [6]u16) bool {
    return below_sturdy or validLocation(around);
}

/// How likely a cell catches from a fire this old, out of the spread's draw: the tick's
/// `(odds + 40 + difficulty * 7) / (age + 30)`, halved where fire burns out sooner.
pub fn spreadChance(ignite: i32, difficulty_id: i32, age: i32, burnout: bool) i32 {
    const chance = @divTrunc(ignite + 40 + difficulty_id * 7, age + 30);
    return if (burnout) @divTrunc(chance, 2) else chance;
}

pub const Fire = struct {
    pub const id = "minecraft:fire";
    pub const Configuration = struct {
        /// GameRules.RULE_DOFIRETICK: whether fire ages, burns and spreads.
        do_fire_tick: bool = true,
        /// GameRules.RULE_ALLOWFIRETICKAWAYFROMPLAYERS: whether fire does so where no player is
        /// near enough for mobs to spawn.
        allow_fire_ticks_away_from_player: bool = false,
    };
    pub const Dependencies = struct {
        world_blocks: *WorldBlocks,
        ticks: *ticks.Ticks,
        block_definitions: *Blocks,
        client: *ClientRegistries,
        dimensions: *Dimensions,
        worlds: *Worlds,
        levels: *Levels,
        rain: *Rain,
        difficulty: *difficulty.Difficulty,
        local_difficulty: *difficulty.LocalDifficulty,
        random_ticks: *random_ticks.RandomTicks.Registry,
    };

    /// A world's infiniburn tag, by block.
    const Infiniburn = struct { world: u32, blocks: []bool };

    config: Configuration,
    deps: Dependencies,
    states: States,
    air: u16,
    fire_tick: ticks.Kind,
    /// By block: #soul_fire_base_blocks.
    soul_base: []bool,
    /// By biome: #increased_fire_burnout.
    burnout: [registry.biome_names.len]bool = @splat(false),
    /// By world, as it was first asked for since the tags last changed: worlds are few and each
    /// is asked often.
    infiniburn: []Infiniburn,
    infiniburn_count: usize = 0,
    /// By state: what a block does as it burns away.
    caught: []?CaughtFire,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Fire {
        const self = try allocator.create(Fire);
        self.* = .{
            .config = config,
            .deps = deps,
            .states = try .init(),
            .air = try stateId("minecraft:air"),
            .fire_tick = undefined,
            .soul_base = try allocator.alloc(bool, registry.blocks.len),
            .infiniburn = try allocator.alloc(Infiniburn, deps.worlds.entries.len),
            .caught = try allocator.alloc(?CaughtFire, registry.block_state_names.len),
        };
        for (self.infiniburn) |*entry| entry.* = .{ .world = 0, .blocks = try allocator.alloc(bool, registry.blocks.len) };
        @memset(self.caught, null);
        try self.readTags();
        try deps.block_definitions.registry.onChange(self, readTags);
        try self.readBiomeTags();
        try deps.client.registry.onChange(self, readBiomeTags);
        try deps.dimensions.registry.onChange(self, forgetInfiniburn);
        self.fire_tick = try deps.ticks.register("minecraft:fire", .block, .init(Fire, self, tick));
        for (self.states.first..@as(usize, self.states.last) + 1) |value| {
            const state = [1]u16{@intCast(value)};
            try deps.world_blocks.on(.placed, &state, .init(Fire, self, firePlaced));
            try deps.world_blocks.on(.shape, &state, .init(Fire, self, fireShape));
        }
        try deps.world_blocks.on(.placed, &.{self.states.soul_fire}, .init(Fire, self, soulFirePlaced));
        try deps.world_blocks.on(.shape, &.{self.states.soul_fire}, .init(Fire, self, soulFireShape));
        const lava = try deps.random_ticks.addSet();
        for (0..registry.block_state_names.len) |index| {
            if (deps.block_definitions.get(@intCast(index)).fluid == .lava) deps.random_ticks.include(lava, @intCast(index));
        }
        try deps.random_ticks.register(.{ .selected = lava }, .init(Fire, self, lavaRandomTick));
        try registerBodies(deps.levels);
        return self;
    }

    /// What fire does to the bodies inside it, which fixtures without fire's ticks register too.
    pub fn registerBodies(levels: *Levels) !void {
        soul_fire_state = state_names.id("minecraft:soul_fire") orelse return error.UnknownBlockState;
        try levels.registerBehaviour(&.{ "minecraft:fire", "minecraft:soul_fire" }, .{ .context = &soul_fire_state, .inside = inside });
    }

    /// BaseFireBlock.entityInside: it sets alight, then burns, soul fire twice as hard.
    fn inside(context: *anyopaque, touch: *Touch) anyerror!void {
        const soul: *const u16 = @ptrCast(@alignCast(context));
        touch.apply(.fire_ignite);
        touch.hurtAfter(.fire_ignite, .in_fire, if (touch.state == soul.*) 2.0 else 1.0);
    }

    /// Startup only: what blocks do as they burn away, by name.
    pub fn registerCaughtFire(self: *Fire, names: []const []const u8, caught: CaughtFire) !void {
        for (names) |name| for (state_names.statesOf(name) orelse return error.UnknownBlock) |state| {
            if (self.caught[state] != null) return error.CaughtFireTaken;
            self.caught[state] = caught;
        };
    }

    /// Tags come with the definitions, which a datapack may change.
    fn readTags(self: *Fire) !void {
        @memset(self.soul_base, false);
        self.infiniburn_count = 0;
        if (self.deps.block_definitions.client.get("minecraft:block")) |blocks| {
            if (blocks.tags.find("minecraft:soul_fire_base_blocks")) |found| for (blocks.tags.members(found)) |member| {
                if (member >= blocks.entries.len) continue;
                self.soul_base[state_names.block(blocks.entries[member].name) orelse continue] = true;
            };
        }
    }

    /// Biome tags come with the registries clients are sent.
    fn readBiomeTags(self: *Fire) !void {
        @memset(&self.burnout, false);
        if (self.deps.client.client.get("minecraft:worldgen/biome")) |biomes| {
            if (biomes.tags.find("minecraft:increased_fire_burnout")) |found| for (biomes.tags.members(found)) |member| {
                if (member >= biomes.entries.len) continue;
                self.burnout[@intCast(registry.biomeId(biomes.entries[member].name) orelse continue)] = true;
            };
        }
    }

    fn forgetInfiniburn(self: *Fire) !void {
        self.infiniburn_count = 0;
    }

    /// The world's DimensionType.infiniburn, by block: what fire burns on forever there.
    fn infiniburnOf(self: *Fire, world: u32) ![]const bool {
        for (self.infiniburn[0..self.infiniburn_count]) |entry| if (entry.world == world) return entry.blocks;
        // Worlds that went leave their entries until the tags change: a full list starts over.
        if (self.infiniburn_count == self.infiniburn.len) self.infiniburn_count = 0;
        const entry = &self.infiniburn[self.infiniburn_count];
        self.infiniburn_count += 1;
        entry.world = world;
        @memset(entry.blocks, false);
        const definition = self.deps.worlds.get(world) orelse return entry.blocks;
        const dimension = self.deps.dimensions.get(definition.dimension.name) orelse return entry.blocks;
        const blocks = self.deps.block_definitions.client.get("minecraft:block") orelse return entry.blocks;
        const found = blocks.tags.find(dimension.infiniburn) orelse return entry.blocks;
        for (blocks.tags.members(found)) |member| {
            if (member >= blocks.entries.len) continue;
            entry.blocks[state_names.block(blocks.entries[member].name) orelse continue] = true;
        }
        return entry.blocks;
    }

    fn block(state: u16) u16 {
        return registry.block_state_to_block[state];
    }

    fn offset(position: chunks.Position, by: [3]i32) chunks.Position {
        return .{ .x = position.x + by[0], .y = position.y + by[1], .z = position.z + by[2] };
    }

    /// Level.getBlockState: void air outside the world's height.
    fn get(self: *Fire, world: u32, position: chunks.Position) !u16 {
        if (!self.deps.world_blocks.inside(world, position)) return self.air;
        return (try self.deps.world_blocks.read(1, world, .{position}))[0];
    }

    /// The six around a place, in Direction.values() order.
    fn around(self: *Fire, world: u32, position: chunks.Position) ![6]u16 {
        var states: [6]u16 = undefined;
        for (&states, directions) |*state, direction| state.* = try self.get(world, offset(position, direction));
        return states;
    }

    fn sturdyUp(self: *Fire, state: u16) bool {
        return self.deps.block_definitions.get(state).sturdy & sturdy_up != 0;
    }

    /// FireBlock.canSurvive.
    fn fireSurvives(self: *Fire, world: u32, position: chunks.Position) !bool {
        const states = try self.around(world, position);
        return survives(self.sturdyUp(states[0]), states);
    }

    /// SoulFireBlock.canSurvive: on a soul fire base.
    fn soulFireSurvives(self: *Fire, world: u32, position: chunks.Position) !bool {
        return self.soul_base[block(try self.get(world, offset(position, directions[0])))];
    }

    /// BaseFireBlock.getState: the fire a place takes, soul fire on its base, otherwise fire
    /// clinging to what burns around it.
    pub fn stateAt(self: *Fire, world: u32, position: chunks.Position) !u16 {
        const states = try self.around(world, position);
        if (self.soul_base[block(states[0])]) return self.states.soul_fire;
        return self.states.of(0, placementFaces(self.sturdyUp(states[0]), states));
    }

    /// FireBlock.getStateWithAge.
    fn stateWithAge(self: *Fire, world: u32, position: chunks.Position, age: u4) !u16 {
        const state = try self.stateAt(world, position);
        return if (self.states.isFire(state)) self.states.withAge(state, age) else state;
    }

    /// Level.setBlock with flags 3.
    fn set(self: *Fire, world: u32, position: chunks.Position, state: u16) !void {
        try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = state }}, .{});
    }

    /// Level.removeBlock: what fire burns away and fire that goes out hold no fluid.
    fn remove(self: *Fire, world: u32, position: chunks.Position) !void {
        try self.set(world, position, self.air);
    }

    fn rainingAt(self: *Fire, world: u32, position: chunks.Position) !bool {
        const level = self.deps.levels.level(world);
        return self.deps.rain.at(&level, .{ position.x, position.y, position.z });
    }

    /// FireBlock.isNearRain: rain on it or on a side of it.
    fn nearRain(self: *Fire, world: u32, position: chunks.Position) !bool {
        if (try self.rainingAt(world, position)) return true;
        // West, east, north, south.
        for ([_][3]i32{ .{ -1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 } }) |side| {
            if (try self.rainingAt(world, offset(position, side))) return true;
        }
        return false;
    }

    /// FireBlock.getIgniteOdds of a place: air takes the most of what burns around it.
    fn igniteOddsAt(self: *Fire, world: u32, position: chunks.Position) !i32 {
        if (!self.deps.block_definitions.get(try self.get(world, position)).air) return 0;
        var most: i32 = 0;
        for (try self.around(world, position)) |state| most = @max(most, odds(state).ignite);
        return most;
    }

    fn schedule(self: *Fire, world: u32, position: chunks.Position) !void {
        // FireBlock.getFireTickDelay.
        const delay = 30 + self.deps.levels.random.nextIntBounded(10);
        try self.deps.ticks.schedule(.{ .world = world, .position = .{ .x = position.x, .y = position.y, .z = position.z }, .kind = self.fire_tick }, @intCast(delay));
    }

    /// FireBlock.tick.
    fn tick(self: *Fire, event: ticks.Event) !void {
        const world = event.world;
        const position: chunks.Position = .{ .x = event.position.x, .y = event.position.y, .z = event.position.z };
        // ServerLevel.tickBlock: only what is still fire ticks as fire.
        const state = try self.get(world, position);
        if (!self.states.isFire(state)) return;
        const random = self.deps.levels.random;
        try self.schedule(world, position);
        if (!self.burns(world, position)) return;
        // A fire that cannot stay goes out, and the tick goes on as vanilla's does.
        if (!try self.fireSurvives(world, position)) try self.remove(world, position);
        const below = try self.get(world, offset(position, directions[0]));
        const infinite = (try self.infiniburnOf(world))[block(below)];
        const age: i32 = self.states.age(state);
        if (!infinite and self.deps.rain.raining() and try self.nearRain(world, position) and
            random.nextFloat() < 0.2 + @as(f32, @floatFromInt(age)) * 0.03)
        {
            try self.remove(world, position);
            return;
        }
        const aged: u4 = @intCast(@min(age_max, age + @divTrunc(random.nextIntBounded(3), 2)));
        if (aged != age) {
            // Flags 260: unseen by clients and neighbours, though shapes still follow.
            try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = self.states.withAge(state, aged) }}, .{
                .neighbours = false,
                .clients = false,
                .invisible = true,
                .skip_block_entity = true,
            });
        }
        if (!infinite) {
            if (!try self.validLocationAt(world, position)) {
                if (!self.sturdyUp(try self.get(world, offset(position, directions[0]))) or age > 3) try self.remove(world, position);
                return;
            }
            if (age == age_max and random.nextIntBounded(4) == 0 and !canBurn(try self.get(world, offset(position, directions[0])))) {
                try self.remove(world, position);
                return;
            }
        }
        const level = self.deps.levels.level(world);
        const burnout = if (try level.biome(.{ position.x, position.y, position.z })) |biome| self.burnout[biome] else false;
        const less: i32 = if (burnout) -50 else 0;
        // East, west, down, up, north, south.
        try self.checkBurnOut(world, offset(position, .{ 1, 0, 0 }), 300 + less, age);
        try self.checkBurnOut(world, offset(position, .{ -1, 0, 0 }), 300 + less, age);
        try self.checkBurnOut(world, offset(position, .{ 0, -1, 0 }), 250 + less, age);
        try self.checkBurnOut(world, offset(position, .{ 0, 1, 0 }), 250 + less, age);
        try self.checkBurnOut(world, offset(position, .{ 0, 0, -1 }), 300 + less, age);
        try self.checkBurnOut(world, offset(position, .{ 0, 0, 1 }), 300 + less, age);
        const difficulty_id: i32 = @backingInt(self.deps.difficulty.level);
        var x: i32 = -1;
        while (x <= 1) : (x += 1) {
            var z: i32 = -1;
            while (z <= 1) : (z += 1) {
                var y: i32 = -1;
                while (y <= 4) : (y += 1) {
                    if (x == 0 and y == 0 and z == 0) continue;
                    const bound: i32 = if (y > 1) 100 + (y - 1) * 100 else 100;
                    const target = offset(position, .{ x, y, z });
                    const ignite = try self.igniteOddsAt(world, target);
                    if (ignite <= 0) continue;
                    const chance = spreadChance(ignite, difficulty_id, age, burnout);
                    if (chance <= 0 or random.nextIntBounded(bound) > chance) continue;
                    if (self.deps.rain.raining() and try self.nearRain(world, target)) continue;
                    const spread: u4 = @intCast(@min(age_max, age + @divTrunc(random.nextIntBounded(5), 4)));
                    try self.set(world, target, try self.stateWithAge(world, target, spread));
                }
            }
        }
    }

    /// The fire tick gamerules: whether fire and lava set things alight here.
    fn burns(self: *Fire, world: u32, position: chunks.Position) bool {
        if (!self.config.do_fire_tick) return false;
        return self.config.allow_fire_ticks_away_from_player or
            self.deps.local_difficulty.playerNearForSpawning(.{ .world = world, .x = position.x >> 4, .z = position.z >> 4 });
    }

    /// Level.isLoaded: in the world's height, in a column whose blocks are in memory.
    fn loaded(self: *Fire, world: u32, position: chunks.Position) bool {
        return self.deps.world_blocks.inside(world, position) and
            self.deps.world_blocks.holds(.{ .world = world, .x = position.x >> 4, .z = position.z >> 4 });
    }

    /// LavaFluid.isFlammable: lava lights what is lit by it, and nothing it cannot see.
    fn lavaLights(self: *Fire, world: u32, position: chunks.Position) !bool {
        if (self.deps.world_blocks.inside(world, position) and !self.loaded(world, position)) return false;
        return self.deps.block_definitions.get(try self.get(world, position)).ignited_by_lava;
    }

    /// A hit on lava ticks it twice, as LiquidBlock.randomTick and then as the lava's own
    /// FluidState.randomTick, which ServerLevel.tickChunk both runs.
    fn lavaRandomTick(self: *Fire, hit: random_ticks.Hit) !void {
        try self.lavaTick(hit.world, hit.position);
        try self.lavaTick(hit.world, hit.position);
    }

    /// LavaFluid.randomTick: lava sets fire in the air above it where something beside that
    /// burns, or on what burns beside it.
    fn lavaTick(self: *Fire, world: u32, position: chunks.Position) !void {
        if (!self.burns(world, position)) return;
        const random = self.deps.levels.random;
        const rises = random.nextIntBounded(3);
        if (rises > 0) {
            var at = position;
            for (0..@intCast(rises)) |_| {
                const x = random.nextIntBounded(3) - 1;
                const z = random.nextIntBounded(3) - 1;
                at = offset(at, .{ x, 1, z });
                if (!self.loaded(world, at)) return;
                const state = try self.get(world, at);
                const physics = self.deps.block_definitions.get(state);
                if (physics.air) {
                    // LavaFluid.hasFlammableNeighbours.
                    for (directions) |direction| {
                        if (!try self.lavaLights(world, offset(at, direction))) continue;
                        try self.set(world, at, try self.stateAt(world, at));
                        return;
                    }
                } else if (physics.blocks_motion) return;
            }
            return;
        }
        for (0..3) |_| {
            const x = random.nextIntBounded(3) - 1;
            const z = random.nextIntBounded(3) - 1;
            const beside = offset(position, .{ x, 0, z });
            if (!self.loaded(world, beside)) return;
            const above = offset(beside, directions[1]);
            if (self.deps.block_definitions.get(try self.get(world, above)).air and try self.lavaLights(world, beside)) {
                try self.set(world, above, try self.stateAt(world, above));
            }
        }
    }

    /// BaseFireBlock.canBePlacedAt, but for nether portals: air that the fire it would take can
    /// stay in.
    pub fn canBePlacedAt(self: *Fire, world: u32, position: chunks.Position) !bool {
        if (!self.deps.block_definitions.get(try self.get(world, position)).air) return false;
        if (try self.stateAt(world, position) == self.states.soul_fire) return self.soulFireSurvives(world, position);
        return self.fireSurvives(world, position);
    }

    fn validLocationAt(self: *Fire, world: u32, position: chunks.Position) !bool {
        return validLocation(try self.around(world, position));
    }

    /// FireBlock.checkBurnOut: what burns beside a fire may catch, or burn away.
    fn checkBurnOut(self: *Fire, world: u32, position: chunks.Position, bound: i32, age: i32) !void {
        const random = self.deps.levels.random;
        const state = try self.get(world, position);
        if (random.nextIntBounded(bound) >= odds(state).burn) return;
        if (random.nextIntBounded(age + 10) < 5 and !try self.rainingAt(world, position)) {
            const caught: u4 = @intCast(@min(age + @divTrunc(random.nextIntBounded(5), 4), age_max));
            try self.set(world, position, try self.stateWithAge(world, position, caught));
        } else try self.remove(world, position);
        if (self.caught[state]) |hook| try hook.run(hook.context, world, position);
    }

    /// BaseFireBlock.onPlace, then FireBlock.onPlace: a fire put where it cannot stay goes out,
    /// and every fire set, of any age, asks for its tick.
    fn firePlaced(self: *Fire, reaction: reactions.Reaction) !void {
        if (block(reaction.other) != block(reaction.state) and !try self.fireSurvives(reaction.world, reaction.position)) {
            try self.remove(reaction.world, reaction.position);
        }
        try self.schedule(reaction.world, reaction.position);
    }

    /// BaseFireBlock.onPlace.
    fn soulFirePlaced(self: *Fire, reaction: reactions.Reaction) !void {
        if (block(reaction.other) == block(reaction.state)) return;
        if (!try self.soulFireSurvives(reaction.world, reaction.position)) try self.remove(reaction.world, reaction.position);
    }

    /// FireBlock.updateShape: the fire this place takes now, of the same age, or none.
    fn fireShape(self: *Fire, reaction: reactions.Reaction) !void {
        const updated = if (try self.fireSurvives(reaction.world, reaction.position))
            try self.stateWithAge(reaction.world, reaction.position, self.states.age(reaction.state))
        else
            self.air;
        try self.updateOrDestroy(reaction, updated);
    }

    /// SoulFireBlock.updateShape.
    fn soulFireShape(self: *Fire, reaction: reactions.Reaction) !void {
        try self.updateOrDestroy(reaction, if (try self.soulFireSurvives(reaction.world, reaction.position)) self.states.soul_fire else self.air);
    }

    /// Block.updateOrDestroy: fire that goes is destroyed, which shows no particles for fire and
    /// drops nothing, and fire that changes is set with the shape's flags.
    fn updateOrDestroy(self: *Fire, reaction: reactions.Reaction, updated: u16) !void {
        if (updated == reaction.state) return;
        if (updated == self.air) {
            // Level.destroyBlock: set as flags 3 say, however deep.
            try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = self.air }}, .{}, reaction.limit);
            return;
        }
        var flags = reaction.flags;
        flags.suppress_drops = false;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = updated }}, flags, reaction.limit);
    }
};

test "fire's states are its age and faces, as vanilla numbers them" {
    const states = try States.init();
    try std.testing.expectEqual(512, states.last - states.first + 1);
    const plain = try stateId("minecraft:fire[age=0,east=false,north=false,south=false,up=false,west=false]");
    try std.testing.expectEqual(plain, states.of(0, .{}));
    const aged = try stateId("minecraft:fire[age=7,east=true,north=false,south=false,up=true,west=false]");
    try std.testing.expectEqual(aged, states.of(7, .{ .east = true, .up = true }));
    try std.testing.expectEqual(7, states.age(aged));
    try std.testing.expectEqual(try stateId("minecraft:fire[age=15,east=true,north=false,south=false,up=true,west=false]"), states.withAge(aged, 15));
    try std.testing.expect(!states.isFire(states.soul_fire));
}

test "fire clings to what burns beside it unless what is below holds it" {
    const air = try stateId("minecraft:air");
    const planks = try stateId("minecraft:oak_planks");
    const stone = try stateId("minecraft:stone");
    // Down, up, north, south, west, east.
    try std.testing.expectEqual(Faces{}, placementFaces(true, .{ stone, planks, planks, air, air, air }));
    try std.testing.expectEqual(Faces{}, placementFaces(false, .{ planks, planks, air, air, air, air }));
    try std.testing.expectEqual(Faces{ .up = true, .east = true }, placementFaces(false, .{ air, planks, air, air, air, planks }));
    try std.testing.expect(survives(true, .{ stone, air, air, air, air, air }));
    try std.testing.expect(survives(false, .{ air, air, air, air, planks, air }));
    try std.testing.expect(!survives(false, .{ air, stone, stone, stone, stone, stone }));
    // Waterlogged, a block that burns does not.
    const wet = try stateId("minecraft:oak_stairs[facing=north,half=bottom,shape=straight,waterlogged=true]");
    try std.testing.expect(!survives(false, .{ wet, wet, wet, wet, wet, wet }));
}

test "fire spreads by vanilla's odds" {
    // Planks ignite at 5: on normal, a fresh fire gives (5 + 40 + 14) / 30.
    try std.testing.expectEqual(1, spreadChance(5, 2, 0, false));
    // Leaves at 30 on hard, a fire of age 15: (30 + 40 + 21) / 45, halved where fire burns out.
    try std.testing.expectEqual(2, spreadChance(30, 3, 15, false));
    try std.testing.expectEqual(1, spreadChance(30, 3, 15, true));
    try std.testing.expectEqual(0, spreadChance(5, 0, 15, true));
}
