//! The mobs of every world, in memory with the places they stand, ticked in vanilla's order
//! where the ticking domain reaches and saved at checkpoints. Mobs read blocks through the
//! levels every body shares.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Batch = @import("world_blocks").Batch;
const entities = @import("entities");
const records = @import("records");
const storage = @import("storage");
const lightning_rod = @import("lightning_rod");
const minecraft = @import("minecraft_model");
const worlds = @import("worlds");
const Blocks = @import("vanilla_content").blocks.Blocks;
const Dimensions = @import("vanilla_content").dimensions.Dimensions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const Domains = @import("domains").domains.Domains;
const world_effects = @import("vanilla_blocks").world_effects;
const BlockLoot = @import("vanilla_blocks").block_loot.BlockLoot;
const Rain = @import("vanilla_bodies").rain.Rain;
const body = @import("vanilla_bodies").body;
const EntityCollisions = @import("vanilla_bodies").entity_collisions.EntityCollisions;
const explosions_module = @import("vanilla_blocks").explosions;
const hits_module = @import("vanilla_bodies").hits;
const Levels = @import("vanilla_bodies").levels.Levels;
const BlockEdits = @import("vanilla_bodies").block_edits.BlockEdits;
const living = @import("living.zig");
const mth = @import("vanilla_bodies").mth;
const content_tags = @import("vanilla_content").content_tags;
const mob_tick = @import("mob_tick.zig");
const mob_blocks = @import("vanilla_bodies").mob_blocks;
const species_data = @import("species.zig");
const mob_state = @import("mob.zig");
const JavaRandom = @import("vanilla_bodies").java_random.JavaRandom;
const pathfinding = @import("pathfinding.zig");
const navigation = @import("navigation.zig");
const herd_state = @import("herd.zig");
const mob_extras = @import("extras.zig");
const goals = @import("goals.zig");
const senses = @import("senses.zig");
const mob_combat = @import("mob_combat.zig");
const mob_effects = @import("mob_effects.zig");
const survival_effects = @import("vanilla_survival").effects;
const custom_data = @import("vanilla_content").custom_data;
const inventories = @import("inventories");
const Lighting = @import("terrain").lighting.Lighting;
const LightSample = @import("terrain").lighting.Sample;
const Time = @import("vanilla_world").time.Time;
const Weather = @import("vanilla_world").weather.Weather;
const Difficulty = @import("vanilla_difficulty").Difficulty;
const LocalDifficulty = @import("vanilla_difficulty").LocalDifficulty;
const Items = @import("vanilla_items").items.Items;
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
const Experience = @import("vanilla_survival").experience.Experience;
const PlayerDamage = @import("vanilla_survival").player_damage.PlayerDamage;
const damage_types = @import("vanilla_bodies").damage_types;
const DamageTypes = damage_types.DamageTypes;
const Loot = @import("vanilla_items").loot_registry.Loot;
const loot = @import("vanilla_items").loot;
const item_data = @import("vanilla_items").item_data;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const EnchantmentRegistry = @import("vanilla_items").enchantment_registry.EnchantmentRegistry;
const Enchantments = @import("vanilla_items").enchantments.Enchantments;
const item_properties = @import("vanilla_items").item_properties;
const damage = @import("damage.zig");

const Mob = mob_state.Mob;
const MobState = mob_state.MobState;
const Species = mob_state.Species;
const max_species = mob_state.max_species;
const assert = std.debug.assert;

/// Sounds mobs make, by vanilla's sound event names.
pub const Sound = enum {
    generic_small_fall,
    generic_big_fall,
    generic_swim,
    generic_splash,
    /// Entity.getSwimHighSpeedSplashSound, the generic splash for every mob.
    high_speed_splash,
    generic_burn,
    generic_extinguish_fire,
    generic_eat,
    honey_block_slide,
    amethyst_block_chime,

    pub fn name(self: Sound) []const u8 {
        return switch (self) {
            .generic_small_fall => "minecraft:entity.generic.small_fall",
            .generic_big_fall => "minecraft:entity.generic.big_fall",
            .generic_swim => "minecraft:entity.generic.swim",
            .generic_splash, .high_speed_splash => "minecraft:entity.generic.splash",
            .generic_burn => "minecraft:entity.generic.burn",
            .generic_extinguish_fire => "minecraft:entity.generic.extinguish_fire",
            .generic_eat => "minecraft:entity.generic.eat",
            .honey_block_slide => "minecraft:block.honey_block.slide",
            .amethyst_block_chime => "minecraft:block.amethyst_block.chime",
        };
    }

    /// What a Monster hears instead: its own swim, splash and falls.
    pub fn hostileName(self: Sound) []const u8 {
        return switch (self) {
            .generic_small_fall => "minecraft:entity.hostile.small_fall",
            .generic_big_fall => "minecraft:entity.hostile.big_fall",
            .generic_swim => "minecraft:entity.hostile.swim",
            .generic_splash => "minecraft:entity.hostile.splash",
            else => self.name(),
        };
    }
};

pub const Mobs = struct {
    pub const id = "minecraft:mobs";

    pub const Configuration = struct {
        /// Events held for the replication between its ticks; past them, it sends them early.
        events: usize = 1024,
        /// Windows of blocks around awake mobs kept across ticks, by slot: a mob still in the
        /// block it was in, with no section around it changed since, reads its window again rather
        /// than filling it. Mobs whose slots share one fill it in turn.
        windows: u32 = 8192,
        /// Block edits held for paths to answer in a batch, from the first that changes a
        /// collision. When they fill, the paths answer them at once.
        edits: u32 = 16384,
        seed: u64 = 0x6d6f6273,
        /// Idle mobs tick as the herd's, counters and draws over their idle group alone; off, every
        /// one takes its full tick, which checks of the herd compare against.
        herd: bool = true,
    };

    pub const Dependencies = struct {
        chunks: *chunks.Chunks,
        world_blocks: *WorldBlocks,
        worlds: *worlds.Worlds,
        block_definitions: *Blocks,
        dimensions: *Dimensions,
        players: *Players,
        player_states: *PlayerStates,
        world_border: *WorldBorder,
        domains: *Domains,
        entities: *entities.Entities,
        record_workspaces: *records.Workspaces,
        storage: storage.Space,
        lighting: *Lighting,
        time: *Time,
        weather: *Weather,
        rain: *Rain,
        difficulty: *Difficulty,
        local_difficulty: *LocalDifficulty,
        items: *Items,
        inventories: *inventories.Inventories,
        client: *ClientRegistries,
        experience: *Experience,
        damage_types: *DamageTypes,
        loot: *Loot,
        block_loot: *BlockLoot,
        dropped: *ItemEntities,
        enchantment_registry: *EnchantmentRegistry,
        collisions: *EntityCollisions,
        explosions: *explosions_module.Explosions,
        hits: *hits_module.Hits,
        levels: *Levels,
        block_edits: *BlockEdits,
        /// What hurts players, as cramming does.
        damage: *PlayerDamage,
        /// The /effect command, which reaches mobs too where the server has it.
        effect_commands: ?*@import("vanilla_survival").effect_commands.EffectCommands = null,
    };

    deps: Dependencies,
    config: Configuration,
    /// Every mob's components, a row each in the mobs' table, in the tick order's sequence, each
    /// component a column: `inSlot` gives where a mob's records lie, good until the tick's end.
    rows: Table,
    /// Where every entity is, by section and in the order each came into its own, as vanilla's
    /// entity sections keep them, and the order they tick in: shared by every kind.
    places: *entities.Places,
    /// What lookups of mobs are after, among every kind in the space.
    kinds: entities.Kinds,
    /// The places' ticking columns as mobs last learned their places in the order.
    /// Half the width of the widest mob, and the height of the tallest, which a box query
    /// reaches out by from the places of mobs' feet.
    widest_half: f64,
    tallest: f64,
    /// Mobs' rare parts, behind their rows' links.
    extras: mob_extras.Store,
    /// Mobs' effects, each chain behind its mob's effects part.
    effect_store: survival_effects.Store,
    /// What the last change to any mob's effects showed it as, never 0 once one did.
    effect_looks: u32 = 0,
    /// Room for one mob's effects row.
    effect_row: *[mob_effects.max_row_bytes]u8,
    /// By species, the entity type tags its effects read: inverted_healing_and_harm and
    /// ignores_poison_and_regen.
    inverted: [max_species]bool = @splat(false),
    ignores_poison: [max_species]bool = @splat(false),
    /// Mobs in memory, by their directory slots.
    active: entities.pool.IndexSet,
    /// Every mob's slot in the order replication sends them, as `collectOrder` last found.
    ordered: entities.Array(u32),
    /// The classes of blocks, as the levels have them.
    blocks: *mob_blocks.MobBlocks,
    /// The species registered, by their Species.
    species: [max_species]species_data.Traits = undefined,
    species_count: u8 = 0,
    /// Told of every species as it registers, and of those before when they start listening.
    species_listeners: [4]SpeciesListener = undefined,
    species_listener_count: usize = 0,
    /// Seeds for new mobs' randoms, as RandomSupport.generateUniqueSeed gives each entity its own.
    seeds: std.Random.DefaultPrng,
    /// Seeds of sound packets, which vanilla draws from a separate random that nothing else reads.
    sound_seeds: std.Random.DefaultPrng,
    effects: world_effects.Effects,
    table: records.Table,
    /// Columns read from the store a run at a time, as they come into memory.
    column_reads: *entities.durable.Prefetch(encoded_size) = undefined,
    /// Whether every kept mob was brought in at once, where nothing follows the loaded domain.
    air_state: u16,
    /// The working memory of path searches, one at a time on the simulation thread.
    search: pathfinding.Search,
    /// The nodes of the paths mobs are following, each path a blob in the entities' pool, and
    /// a path's nodes read whole while its navigation works on them.
    path_nodes: entities.extras.Blobs,
    path_work: []pathfinding.PathNode,
    /// Edits since the first that changed a collision, which paths answer in a batch, in order.
    edits: []body.Edit,
    edit_count: usize = 0,
    /// While held edits are answered early: the rest of the section being told of, which the
    /// world shows already.
    later: ?Later = null,
    /// Times the held edits filled and were answered early, for measuring.
    edits_answered_early: u64 = 0,
    /// What went wrong answering edits early, inside a notification, told at the next tick.
    failure: ?anyerror = null,
    /// What befell mobs since the replication last sent it, in order.
    events: []mob_state.Event,
    event_count: usize = 0,
    /// Sends the events at once, when they fill within a tick; without it, as with no
    /// replication, nobody hears and they are let go.
    events_full: ?EventsFull = null,
    /// The projectiles, which mobs shoot, once they start.
    projectiles: ?*@import("projectiles.zig").Projectiles = null,
    /// Attacks' enchantment hooks: their scratch, and the random their effects draw from.
    attack_scratch: std.heap.FixedBufferAllocator,
    attack_random: std.Random.DefaultPrng,
    /// What hears of mobs that go, as the vehicles they ride.
    release_listeners: [4]ReleaseListener = undefined,
    release_listener_count: usize = 0,
    /// The boxes the last move collided with but blocks.
    /// Path searches run, and recomputations edits asked for, for measuring.
    path_searches: u64 = 0,
    edit_recomputes: u64 = 0,
    /// Travels resting mobs skipped, and travels run, for measuring.
    travels_skipped: u64 = 0,
    travels_run: u64 = 0,
    /// Ticks idle mobs took in the herd, for measuring.
    idle_ticks: u64 = 0,
    /// Blocks of idle mobs, one per lane, advanced together, and lanes in them left to the scalar tick.
    idle_blocks: u64 = 0,
    rare_lanes: u64 = 0,
    /// Blocks as they stood after the edit being answered, which levels read while it is set.
    overlay: body.Overlay,
    overlay_view: ?*const body.Overlay = null,
    /// The blocks around awake mobs, kept across ticks by slot, `Configuration.windows` of them.
    windows: []KeptWindow,
    /// The window of the awake mob ticking, which levels read while it is set.
    window_view: ?*body.Window = null,
    effects_scratch: @import("block_effects.zig").Scratch = .{},
    /// What each player answers as pushable through the players' pushes, by player slot.
    player_pushable: []?body.Box,
    /// By player slot, a bit by Species for those whose food the player holds in either hand,
    /// noted as mobs start ticking: tempting asks every other tick for every mob, and hands
    /// change only between.
    holding_food: []u16,
    /// The players idle mobs look for this tick.
    present: []herd_state.Audience.Player,
    present_count: usize = 0,
    /// By species, the present players holding its food.
    holders: [max_species][]herd_state.Audience.Player,
    holder_counts: [max_species]usize = @splat(0),
    /// Set while Debug checks an idle tick against the full one, which then plays no sound.
    muted: bool = false,
    /// Worlds' levels found this tick, kept only while mobs tick.
    views: [8]WorldView = undefined,
    view_count: usize = 0,
    ticking: bool = false,
    /// Entity.movementThisTick for the mob ticking, which only it adds to and reads.
    movements: [8]mob_state.Movement = undefined,
    /// While entities tick: the players idle mobs look for and what they know of their kind.
    context: TickContext = undefined,
    /// What a goal's canUse chose, which its start takes up at once: a place to go, a mob, or
    /// a player.
    chosen: struct { target: [3]f64 = .{ 0, 0, 0 }, partner: ?u64 = null, player: ?u32 = null, target_entity: ?mob_state.Target = null, path: navigation.Created = .none } = .{},
    /// What the AI step of the mob ticking found of what it sees.
    sight: senses.Sight = .{},
    /// The last path found, until a navigation takes it.
    scratch_path: []pathfinding.PathNode,
    scratch: struct { count: u16 = 0, target: [3]i32 = .{ 0, 0, 0 }, reached: bool = false } = .{},
    /// By species, its food item tag, read when definitions change.
    food_tags: [max_species]?content_tags.Tags.Id = @splat(null),
    /// The dirt trampled farmland turns to.
    dirt_state: u16,
    /// Loot tables draw from their own random, as each vanilla table has its own sequence.
    loot_scratch: std.heap.FixedBufferAllocator,
    /// By damage type: what its tags say, and its id in the registry.
    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Mobs {
        return allocate(allocator, config, deps);
    }

    pub fn allocate(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Mobs {
        if (config.edits == 0) return error.InvalidEditCapacity;
        const self = try allocator.create(Mobs);
        const pool = &deps.entities.pool;
        self.* = .{
            .deps = deps,
            .config = config,
            .rows = try .init(allocator, pool, &deps.entities.directory),
            .places = &deps.entities.places,
            .kinds = .{},
            .widest_half = 0,
            .tallest = 0,
            .active = try .init(allocator, pool),
            .extras = try .init(allocator, pool),
            .effect_store = try .init(allocator, pool),
            .effect_row = try allocator.create([mob_effects.max_row_bytes]u8),
            .ordered = try .init(allocator, pool),
            .blocks = deps.levels.blocks,
            .windows = try allocator.alloc(KeptWindow, config.windows),
            .seeds = .init(config.seed ^ 0x73656564),
            .sound_seeds = .init(config.seed ^ 0x736f756e64),
            .loot_scratch = .init(try allocator.alloc(u8, 16 * 1024)),
            .effects = try .init(allocator, deps.players),
            .player_pushable = try allocator.alloc(?body.Box, deps.players.records.len),
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .air_state = @intCast(game_data.registry.blockStateId("minecraft:air").?),
            .search = try .init(allocator, search_nodes),
            .path_nodes = try .init(allocator, pool),
            .path_work = try allocator.alloc(pathfinding.PathNode, path_capacity),
            .scratch_path = try allocator.alloc(pathfinding.PathNode, path_capacity),
            .edits = try allocator.alloc(body.Edit, config.edits),
            .events = try allocator.alloc(mob_state.Event, config.events),
            .holding_food = try allocator.alloc(u16, deps.players.records.len),
            .present = try allocator.alloc(herd_state.Audience.Player, deps.players.records.len),
            .holders = undefined,
            .dirt_state = @intCast(game_data.registry.blockStateId("minecraft:dirt").?),
            .attack_scratch = .init(try allocator.alloc(u8, 16 * 1024)),
            .attack_random = .init(config.seed ^ 0x61747461636b),
            .overlay = try .init(allocator, &deps.world_blocks.pool),
        };
        @memset(self.windows, .{});
        for (&self.holders) |*held| held.* = try allocator.alloc(herd_state.Audience.Player, deps.players.records.len);
        try self.readTags();
        try deps.items.deps.definitions.registry.onChange(self, readTags);
        try deps.world_blocks.follow(.init(Mobs, self, blocksChanged));
        try deps.client.registry.onChange(self, readTags);
        // Mobs take their turns in the one tick order, as many as fill a pass's run, each species'
        // kind added as it registers.
        try deps.entities.addTicker(.init(Mobs, self, .{}, entities.Entities.run_max));
        self.column_reads = try allocator.create(entities.durable.Prefetch(encoded_size));
        try deps.entities.addColumnHolder(.init(Mobs, self, loadColumns, unloadColumns));
        if (deps.effect_commands) |effect_commands| try effect_commands.useOthers(mob_effects.commandTargets(self));
        try deps.collisions.registerRule(.of(&.{Players.entityKind()}), .{ .context = self, .pushable = playerPushable, .pickable = playerPickable, .living = playerPickable, .position = playerPosition });
        return self;
    }

    /// A species' plugin says what it is, while the server starts: its mobs tick, collide, are
    /// tracked at its range and kept from then on.
    pub fn register(self: *Mobs, definition: species_data.Definition) !Species {
        if (self.species_count == max_species) return error.TooManySpecies;
        const made = try species_data.traits(definition);
        for (self.species[0..self.species_count]) |known| if (known.entity_type == made.entity_type) return error.SpeciesRegisteredTwice;
        const species: Species = @fromBackingInt(@intCast(self.species_count));
        self.species[self.species_count] = made;
        self.species_count += 1;
        const kind = made.entity_type;
        const one: entities.Kinds = .of(&.{kind});
        self.kinds.bits.set(kind);
        // Each species tracks at its own range, as EntityType clientTrackingRange says.
        try self.deps.entities.declare(.{ .kinds = one, .sleeps = .never, .tracking_range = @as(u32, made.tracking_range) * 16 });
        try self.deps.entities.addTable(kind, &self.rows.core);
        try self.deps.entities.addTickerKind(self, kind);
        // How mobs meet others, living bodies all: pushable, which vehicles collide with and what
        // pushes, and pickable.
        try self.deps.collisions.registerRule(one, .{ .context = self, .pushable = mobPushable, .pickable = mobPickable, .living = mobPickable, .position = mobPosition, .nudge = mobNudge, .touched = mobTouched });
        try self.deps.explosions.registerTarget(one, .{ .context = self, .look = explosionLook, .hit = explosionHit });
        try self.deps.hits.registerHurt(one, .{ .context = self, .hurt = hurtEntity });
        self.widest_half = @max(self.widest_half, @as(f64, made.width) / 2);
        self.tallest = @max(self.tallest, @as(f64, made.height));
        try self.readTags();
        for (self.species_listeners[0..self.species_listener_count]) |listener| try listener.registered(listener.context, species);
        return species;
    }

    fn explosionLook(raw: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self: *Mobs = @ptrCast(@alignCast(raw));
        const mob = try self.inSlot(slot);
        if (mob.entity.removed) return null;
        return .{ .position = mob.motion.position, .box = living.box(self, mob), .eye_y = living.eyeY(self, mob) };
    }

    /// LivingEntity.hurtServer from an explosion, then the push, less its explosion knockback
    /// resistance.
    fn explosionHit(raw: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self: *Mobs = @ptrCast(@alignCast(raw));
        const mob = try self.inSlot(slot);
        _ = try self.hurt(mob, .{ .type = hit.damage.type, .attacker = if (hit.damage.player) |player| @intCast(player) else null, .source = hit.damage.position }, hit.amount);
        const resistance = mob_combat.attribute(self, mob, .explosion_knockback_resistance, "minecraft:explosion_knockback_resistance", 1.0);
        const strength = hit.strength * (1.0 - resistance);
        for (&mob.motion.velocity, hit.direction) |*axis, direction| axis.* += direction * strength;
        mob.entity.has_impulse = true;
        try self.rouse(slot);
        return null;
    }

    /// LivingEntity.hurtServer of a mob by its slot, for what is not an attack.
    fn hurtEntity(raw: *anyopaque, slot: u32, dealt: hits_module.Damage, amount: f32) anyerror!bool {
        const self: *Mobs = @ptrCast(@alignCast(raw));
        const mob = try self.inSlot(slot);
        if (mob.entity.removed) return false;
        return self.hurt(mob, .{ .type = dealt.type, .source = dealt.position }, amount);
    }

    /// Told of a mob that goes, by its slot, before it is forgotten.
    pub const ReleaseListener = struct {
        context: *anyopaque,
        released: *const fn (context: *anyopaque, slot: u32) void,
    };

    /// Startup only: listens for mobs that go.
    pub fn onRelease(self: *Mobs, listener: ReleaseListener) !void {
        if (self.release_listener_count == self.release_listeners.len) return error.TooManyReleaseListeners;
        self.release_listeners[self.release_listener_count] = listener;
        self.release_listener_count += 1;
    }

    /// Told of each species as it registers.
    pub const SpeciesListener = struct {
        context: *anyopaque,
        registered: *const fn (context: *anyopaque, species: Species) anyerror!void,
    };

    /// Listens for species, told at once of those registered before.
    pub fn onSpecies(self: *Mobs, listener: SpeciesListener) !void {
        if (self.species_listener_count == self.species_listeners.len) return error.TooManySpeciesListeners;
        self.species_listeners[self.species_listener_count] = listener;
        self.species_listener_count += 1;
        for (0..self.species_count) |index| try listener.registered(listener.context, @fromBackingInt(@intCast(index)));
    }

    pub fn traits(self: *const Mobs, species: Species) *const species_data.Traits {
        return &self.species[@backingInt(species)];
    }

    /// The species registered.
    pub fn allSpecies(self: *const Mobs) []const species_data.Traits {
        return self.species[0..self.species_count];
    }

    /// The species whose mobs are entities of a type, if one registered.
    pub fn speciesOfType(self: *const Mobs, entity_type: u32) ?Species {
        for (self.species[0..self.species_count], 0..) |known, index| if (known.entity_type == entity_type) return @fromBackingInt(@intCast(index));
        return null;
    }

    pub fn level(self: *Mobs, world: u32) body.Level {
        var result = self.view(world).level;
        result.overlay = self.overlay_view;
        result.window = self.window_view;
        return result;
    }

    pub fn ultrawarm(self: *Mobs, world: u32) bool {
        return self.view(world).ultrawarm;
    }

    /// A world's level and dimension facts, found once a tick, as definitions change only
    /// between ticks.
    fn view(self: *Mobs, world: u32) *const WorldView {
        for (self.views[0..self.view_count]) |*known| if (known.world == world) return known;
        const definition = self.deps.worlds.get(world).?;
        const dimension = self.deps.dimensions.get(definition.dimension.name);
        const made: WorldView = .{
            .world = world,
            .level = self.deps.levels.level(world),
            .ultrawarm = if (dimension) |found| found.ultrawarm else false,
            .fixed_time = if (dimension) |found| found.fixed_time else false,
            .ambient_light = if (dimension) |found| found.ambient_light else 0,
        };
        // Outside the tick nothing is kept, and more worlds than places only means finding one again.
        const at = if (!self.ticking) 0 else if (self.view_count < self.views.len) self.view_count else self.views.len - 1;
        if (self.ticking) self.view_count = @max(self.view_count, at + 1);
        self.views[at] = made;
        return &self.views[at];
    }

    fn tickViews(self: *Mobs, ticking: bool) void {
        self.view_count = 0;
        self.ticking = ticking;
    }

    pub fn levelRandom(self: *Mobs) *JavaRandom {
        return self.deps.levels.random;
    }

    /// The mobGriefing game rule, which this server keeps at vanilla's default.
    pub fn mobGriefing(_: *const Mobs) bool {
        return true;
    }

    pub const Spawn = struct {
        species: Species,
        world: u32,
        position: [3]f64,
        yaw: f32,
        baby: bool = false,
        /// What its species keeps of it, where the request knows: else zero, and spawning that
        /// finalizes lets the species say.
        kin: mob_state.Kin = .{},
        /// Mob.finalizeSpawn, which spawning from eggs and commands runs and breeding does not.
        finalize: bool = true,
    };

    /// Adds a mob as EntityType.create and Mob.finalizeSpawn leave it, at a position.
    pub fn spawn(self: *Mobs, request: Spawn) !u64 {
        const entity = try self.deps.entities.reserveIds(1);
        var random = entityRandom(self.config.seed, entity);
        const traits_entry = self.traits(request.species);
        var created: MobState = .{
            .entity = .{
                .id = entity,
                .uuid = randomUuid(&random),
                .species = request.species,
            },
            .idle = .{
                .random = random,
                .head_yaw = request.yaw,
                .body_yaw = request.yaw,
            },
            .motion = .{
                .world = request.world,
                .position = request.position,
                .old_position = request.position,
                .yaw = request.yaw,
                .old_yaw = request.yaw,
            },
            .living = .{
                .health = @floatCast(traits_entry.attribute(.max_health)),
            },
            .kin = request.kin,
        };
        if (request.finalize) {
            // The species' own finalizeSpawn first, as Sheep's takes its colour before Mob's draws.
            const hooks = traits_entry.definition.hooks;
            if (hooks.finalize) |finalize| try finalize(hooks.context, self, &created);
            // Mob.finalizeSpawn: a random bonus to the follow range, then the left hand chance.
            created.living.follow_range_bonus = self.deps.levels.random.triangle(0.0, 0.11485000000000001);
            created.control.left_handed = self.deps.levels.random.nextFloat() < 0.05;
        } else {
            // LivingEntity's constructor turns the head by Math.random in radians, read as degrees,
            // and snapTo leaves it while the body faces the given yaw.
            created.idle.head_yaw = @floatCast(@as(f64, @floatFromInt(self.seeds.next() >> 11)) / (1 << 53) * @as(f64, @as(f32, std.math.pi * 2.0)));
        }
        if (request.baby) created.idle.age = -24000;
        const made = try self.insert(created);
        // Mob.finalizeSpawn's part after Mob's draws, as a skeleton takes its gear, in the table
        // under its uuid.
        if (request.finalize) if (traits_entry.definition.hooks.finalized) |finalized| try finalized(traits_entry.definition.hooks.context, self, (try self.byId(made)).?);
        return made;
    }

    /// Entity.random, which vanilla seeds anew for each entity. Seeded by the entity id, which
    /// no two mobs share across restarts, it draws each a UUID of its own, as clients keep only
    /// the first entity with a UUID.
    fn entityRandom(seed: u64, entity: u64) JavaRandom {
        return .init(@bitCast(std.hash.int(seed ^ entity)));
    }

    fn randomUuid(random: *JavaRandom) u128 {
        // UUID.randomUUID, a version 4 identifier, from the entity's own random.
        var bytes: u128 = (@as(u128, @as(u64, @bitCast(random.nextLong()))) << 64) | @as(u64, @bitCast(random.nextLong()));
        bytes &= ~(@as(u128, 0xf000) << 64);
        bytes |= @as(u128, 0x4000) << 64;
        bytes &= ~(@as(u128, 0xc000_0000_0000_0000));
        bytes |= @as(u128, 0x8000_0000_0000_0000);
        return bytes;
    }

    fn insert(self: *Mobs, created: MobState) !u64 {
        const held = self.deps.entities;
        // A mob's slot is its directory slot.
        const index = try held.enter(created.entity.id, self.traits(created.entity.species).entity_type);
        errdefer held.leave(index);
        // Dormant until placed: the tick order gives it its place in `locate`.
        try self.rows.add(index, rowOf(created), true);
        errdefer self.rows.remove(index);
        try self.extras.write(self.rows.ref(index).field("extras"), created.rare);
        try self.active.insert(index);
        try self.locate(index);
        // A mob appearing touches the mobs around it.
        const placed = living.box(self, try self.inSlot(index));
        self.wake(created.motion.world, placed.min, placed.max);
        return created.entity.id;
    }

    /// Keeps a mob's place where it stands: into a new section it comes last, and removed it
    /// leaves its section, as vanilla's entity sections hear of every move at once.
    pub fn locate(self: *Mobs, index: u32) !void {
        const mob = try self.inSlot(index);
        if (mob.entity.removed) {
            if (mob.entity.placed) self.places.remove(mob.entity.id);
            mob.entity.placed = false;
            return;
        }
        if (mob.entity.placed and mob.entity.placed_world == mob.motion.world and std.meta.eql(mob.entity.placed_position, mob.motion.position)) return;
        // Into a column that does not tick, it leaves the tick list; back into one, it joins last.
        if (mob.entity.placed) try self.places.move(index, mob.motion.world, mob.motion.position) else try self.places.insert(mob.entity.id, mob.motion.world, mob.motion.position, self.shapeOf(mob));
        _ = !mob.entity.placed or mob.entity.placed_world != mob.motion.world or !std.meta.eql(entities.space.columnOf(mob.entity.placed_world, mob.entity.placed_position), entities.space.columnOf(mob.motion.world, mob.motion.position));
        mob.entity.placed = true;
        mob.entity.placed_world = mob.motion.world;
        mob.entity.placed_position = mob.motion.position;
        // What it came near that pushes it or takes it aboard wakes.
        try self.deps.collisions.arrived(mob.motion.world, living.box(self, mob));
    }

    /// Forgets a removed mob. Its viewers have been told, so the slot is free.
    pub fn release(self: *Mobs, index: u32) !void {
        const mob = try self.inSlot(index);
        assert(mob.entity.removed);
        for (self.release_listeners[0..self.release_listener_count]) |listener| listener.released(listener.context, index);
        if (mob.entity.placed) self.places.remove(mob.entity.id);
        mob.entity.placed = false;
        self.releasePath(mob);
        const entity = mob.entity.id;
        if (!mob.entity.unloaded) {
            try self.forgetRecord(index, entity);
            try self.forgetGear(mob);
        }
        if (mob.part(.effects)) |part| self.effect_store.clear(&part.head);
        self.active.remove(index);
        self.extras.free(self.rows.ref(index).field("extras"));
        self.rows.remove(index);
        self.deps.entities.leave(index);
    }

    /// A mob gone for good leaves nothing in the inventories: what it held and did not drop goes
    /// with it.
    fn forgetGear(self: *Mobs, mob: Mob) !void {
        for (mob.gear.kinds, 0..) |kind, at| {
            if (kind == 0) continue;
            const slot: inventories.Slot = .{ .owner = mob.entity.uuid, .index = @intCast(at) };
            const contents = try self.deps.inventories.get(slot);
            if (!try self.deps.inventories.set(slot, contents.revision, null)) return error.EquipmentChanged;
        }
        mob.gear.kinds = @splat(0);
    }

    /// The slot of a mob in the world, if it is.
    pub fn slotOf(self: *const Mobs, entity: u64) ?u32 {
        const directory = &self.deps.entities.directory;
        const slot = directory.slotOf(entity) orelse return null;
        return if (self.isMob(slot)) slot else null;
    }

    /// Where the components of the mob in a slot lie, good until the tick's end.
    pub fn inSlot(self: *Mobs, index: u32) !Mob {
        const row = self.rows.ref(index);
        var mob: Mob = undefined;
        inline for (Mob.groups) |name| @field(mob, name) = row.field(name);
        mob.extras = .{ .table = .{ .link = row.field("extras"), .store = &self.extras } };
        return mob;
    }

    fn rowOf(state: MobState) Row {
        var row: Row = undefined;
        row.tracking = .{ .species = state.entity.species };
        row.extras = mob_extras.none;
        inline for (Mob.groups) |name| @field(row, name) = @field(state, name);
        return row;
    }

    /// Every mob's slot into `ordered`: those in the tick order in its order, then the rest by id.
    /// How many there are.
    pub fn collectOrder(self: *Mobs) !usize {
        const core = &self.rows.core;
        var count: usize = 0;
        for ([_]*const entities.Array(u32){ &core.ticking, &core.dormant }, 0..) |list, part| {
            const first = count;
            for (0..list.len) |at| {
                const block = core.page(list.at(at).*);
                for (0..entities.kind_table.Core.counter(block).*) |r| {
                    const row: u32 = @intCast(r);
                    if (!core.bit(block, core.layout.alive, row)) continue;
                    try self.ordered.ensure(count + 1);
                    self.ordered.at(count).* = core.slots(block)[row];
                    count += 1;
                }
            }
            if (part == 0) continue;
            const ById = struct {
                mobs: *Mobs,
                fn id(sort: @This(), at: usize) u64 {
                    return sort.mobs.deps.entities.directory.entry(sort.mobs.ordered.at(at).*).id;
                }
                pub fn lessThan(sort: @This(), a: usize, b: usize) bool {
                    return sort.id(a) < sort.id(b);
                }
                pub fn swap(sort: @This(), a: usize, b: usize) void {
                    std.mem.swap(u32, sort.mobs.ordered.at(a), sort.mobs.ordered.at(b));
                }
            };
            std.sort.pdqContext(first, count, ById{ .mobs = self });
        }
        return count;
    }

    /// How many slots there may be: one for every entity the directory may hold.
    pub fn slotCount(self: *const Mobs) usize {
        return self.deps.entities.directory.capacity();
    }

    /// A placed mob's box as lookups meet it, read from its place without its state.
    pub fn placedBox(self: *const Mobs, index: u32) ?body.Box {
        const placed = self.places.space.atSlot(index) orelse return null;
        const box = placed.entry.box();
        return .{ .min = box.min, .max = box.max };
    }

    /// A copy of the mob in a slot, as it stands, idle hot fields aside.
    pub fn copyAt(self: *Mobs, index: u32) !MobState {
        const row = self.rows.ref(index);
        var state: MobState = undefined;
        inline for (Mob.groups) |name| @field(state, name) = row.field(name).*;
        state.rare = self.extras.read(row.field("extras").*);
        return state;
    }

    /// A mob for systems outside the tick, which may change it, so it stops idling first.
    pub fn get(self: *Mobs, entity: u64) !?Mob {
        const index = self.slotOf(entity) orelse return null;
        try self.stopIdling(index);
        // It may be moved, so whether it ticks is asked again.
        self.trackingOf(index).dormant_revision = std.math.maxInt(u64);
        return try self.inSlot(index);
    }

    /// Another mob a mob keeps track of, as a partner or a parent, if it is still in the world.
    /// Read as it stands, idle or not, as goals read their targets.
    pub fn byId(self: *Mobs, entity: u64) !?Mob {
        const index = self.slotOf(entity) orelse return null;
        const mob = try self.inSlot(index);
        if (mob.entity.removed) return null;
        return mob;
    }

    /// The mob stops idling, if it does: whatever changes it next, its full tick follows.
    fn stopIdling(self: *Mobs, index: u32) !void {
        self.trackingOf(index).idling = false;
    }

    /// What the mobs keep beside a mob's state, good until the tick's end.
    pub fn trackingOf(self: *Mobs, index: u32) *Tracking {
        return self.rows.ref(index).field("tracking");
    }

    /// Whether the mob idles, so nothing about it changes but its idle group.
    pub fn idles(self: *Mobs, index: u32) bool {
        return self.trackingOf(index).idling;
    }

    /// Wakes a resting mob, which then ticks in full.
    pub fn rouse(self: *Mobs, index: u32) !void {
        self.rouseHeld(index, try self.inSlot(index));
    }

    /// Wakes a resting mob in hand.
    fn rouseHeld(self: *Mobs, index: u32, mob: Mob) void {
        self.trackingOf(index).idling = false;
        mob.motion.resting = false;
    }

    pub const EventsFull = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

    /// Notes what befell a mob for its viewers. Full, everything held goes now, as vanilla
    /// sends each when it happens. Copies Debug checks run on tell nobody.
    fn happen(self: *Mobs, mob: Mob, what: @FieldType(mob_state.Event, "what")) void {
        if (!self.inPool(mob)) return;
        if (self.event_count == self.events.len) {
            if (self.events_full) |hook| hook.call(hook.context);
            self.event_count = 0;
        }
        self.events[self.event_count] = .{ .slot = self.slotOf(mob.entity.id).?, .id = mob.entity.id, .what = what };
        self.event_count += 1;
    }

    /// The events held since last taken, which the taker sends.
    pub fn takeEvents(self: *Mobs) []const mob_state.Event {
        defer self.event_count = 0;
        return self.events[0..self.event_count];
    }

    /// Before entities tick: mobs learn their places in the order, edits held are answered,
    /// and what idle mobs look for is noted.
    pub fn prepareTick(self: *Mobs) !void {
        if (self.failure) |err| return err;
        self.tickViews(true);
        try self.deps.world_blocks.catchUp();
        try self.noteHeldFood();
        try self.answerEdits();
        try self.wakeTouched();
        const audience = self.noteAudience();
        self.context = .{ .audience = audience };
        for (self.allSpecies(), 0..) |known, index| self.context.species[index] = .{ .which = @fromBackingInt(@intCast(index)), .tempt_range = known.attribute(.tempt_range), .eye_height = known.eye_height, .ambient_interval = known.ambient_interval, .look_around = known.shared[@backingInt(species_data.Shared.look_around)] orelse 0, .own_roll = known.idle_roll };
    }

    /// A mob's pushEntities finds the players its box meets, and each pushes it, which one
    /// resting or idling skips: so each a player touches wakes first. Waking one more than
    /// needed, as by a player on a ladder, which is not pushable, changes nothing.
    fn wakeTouched(self: *Mobs) !void {
        if (self.active.count == 0) return;
        const players = self.deps.players;
        for (players.activeSlots()) |index| {
            const player = &players.records[index];
            if (!player.inWorld()) continue;
            const state = self.deps.player_states.of(player);
            if (state.gamemode == .spectator or state.health <= 0) continue;
            var touch: Wake = .{ .mobs = self, .box = playerBox(player) };
            try self.places.space.each(player.world, .{ .min = touch.box.min, .max = touch.box.max }, self.kinds, &touch, Wake.visit);
        }
    }

    const Wake = struct {
        mobs: *Mobs,
        box: body.Box,

        fn visit(touch: *Wake, entry: entities.space.Entry) anyerror!bool {
            const mob = try touch.mobs.inSlot(entry.slot);
            if (mob.entity.removed or !living.box(touch.mobs, mob).intersects(touch.box)) return false;
            touch.mobs.rouseHeld(entry.slot, mob);
            return false;
        }
    };

    /// Mobs next in ServerLevel's entity tick list: runs of idle ones side by side in the mobs'
    /// table, one per lane, advance at once.
    pub fn tickRun(self: *Mobs, entries: []const entities.order.Entry) !void {
        const context = &self.context;
        var at: usize = 0;
        while (at < entries.len) {
            if (at + herd_state.lane_count <= entries.len) if (self.idleRun(entries[at..][0..herd_state.lane_count], &context.ticking)) |first| {
                try self.tickBlock(first, context);
                at += herd_state.lane_count;
                continue;
            };
            defer at += 1;
            // One gone from the world since the pass began is passed over.
            const index = self.slotOf(entries[at].id) orelse continue;
            // ServerLevel ticks a passenger after what it rides, not on its own turn.
            if (self.rides(index)) continue;
            try self.tickPlace(index, context);
        }
    }

    /// The id a mob was given in memory, the wire's: what vanilla's getId gives.
    pub fn givenId(self: *const Mobs, mob: Mob) u32 {
        return @intCast(self.deps.entities.networkOf(mob.entity.id).?);
    }

    /// The id a mob in a slot was given, as `givenId`.
    fn givenOfSlot(slot: u32) i32 {
        return entities.Entities.networkOfSlot(slot);
    }

    /// How a mob in a slot rests, for those looking at how mobs spare work: null for no mob.
    pub fn restOf(self: *const Mobs, slot: u32) ?enum { awake, resting, idling } {
        if (!self.isMob(slot)) return null;
        const row = self.rows.ref(slot);
        if (row.field("tracking").idling) return .idling;
        return if (row.field("motion").resting) .resting else .awake;
    }

    /// Whether an entity's slot holds a mob of the mobs' table.
    fn isMob(self: *const Mobs, slot: u32) bool {
        const entry = self.deps.entities.directory.entry(slot);
        return entry.block != entities.directory.none and self.places.order.cores[entry.kind] == &self.rows.core;
    }

    pub fn finishTick(self: *Mobs) !void {
        try self.playersPush();
        self.tickViews(false);
    }

    /// LivingEntity.pushEntities for each player, which ServerPlayer.doTick runs from its
    /// connection's tick, after the levels' entities have ticked, in the order the players
    /// connected: what is pushable by the player and in its box steps apart from it, and the
    /// player, whose client moves it, stays. A spectator pushes nothing, as Entity.push(Entity)
    /// passes by what has noPhysics.
    fn playersPush(self: *Mobs) !void {
        const players = self.deps.players;
        const collisions = self.deps.collisions;
        // Whether each player is pushable, which nothing in the pass changes but a hurt: asked once.
        @memset(self.player_pushable, null);
        for (players.activeSlots()) |index| if (players.entitySlot(index)) |slot| {
            self.player_pushable[index] = try playerPushable(self, slot);
        };
        for (players.activeSlots()) |index| {
            const player = &players.records[index];
            if (!player.inWorld() or self.deps.player_states.of(player).gamemode == .spectator) continue;
            const slot = players.entitySlot(index) orelse continue;
            const own = playerBox(player);
            const others = collisions.pushable.without(player_kinds);
            var found: Found = .{ .entities = self.deps.entities };
            try collisions.eachOf(player.world, own, slot, .pushable, others, found.visitor());
            // Another player stays as it is, as the player does, so the two pushing changes nothing:
            // other players count only towards the cramming rule, by what they answered this pass, and
            // only as far as the rule asks: past 23 in all, then, one tick in four, past 23 riding nothing.
            if (try self.crowded(player.world, own, slot, found.all, false)) {
                // The maxEntityCramming rule at its default, as for a mob, from the player's random.
                if (self.deps.damage.random.random().uintLessThan(u32, 4) == 0 and try self.crowded(player.world, own, slot, found.free, true)) {
                    _ = try self.deps.damage.hurt(index, .{ .type = .cramming }, 6.0);
                    self.player_pushable[index] = try playerPushable(self, slot);
                }
            }
            if (found.all > 0) try found.pushAll(collisions, player.world, own, slot, others, self.player_pushable[index]);
        }
    }

    /// Whether `found` others and the players a player's pushEntities finds, as each answered
    /// pushable this pass, pass the cramming rule: those riding nothing alone, when `free`.
    fn crowded(self: *Mobs, world: u32, query: body.Box, except: u32, found: u32, free: bool) !bool {
        if (found > cramming - 1) return true;
        var crowd: Crowd = .{ .mobs = self, .query = query, .except = except, .free = free, .count = found };
        try self.places.space.each(world, .{ .min = query.min, .max = query.max }, player_kinds, &crowd, Crowd.visit);
        return crowd.count > cramming - 1;
    }

    const Crowd = struct {
        mobs: *Mobs,
        query: body.Box,
        except: u32,
        free: bool,
        count: u32,

        fn visit(crowd: *Crowd, entry: entities.space.Entry) anyerror!bool {
            if (entry.slot == crowd.except) return false;
            const owned = crowd.mobs.deps.entities;
            const box = crowd.mobs.player_pushable[Players.playerOfEntity(owned.directory.entry(entry.slot).id)] orelse return false;
            if (!box.intersects(crowd.query)) return false;
            if (crowd.free and owned.vehicleOf(entry.slot) != null) return false;
            crowd.count += 1;
            // Enough to pass the rule: no need to count on.
            return crowd.count > cramming - 1;
        }
    };

    /// A mob's box as lookups meet it: its kind's size, a baby's when young.
    fn shapeOf(self: *const Mobs, mob: Mob) entities.Shape {
        return .{ .kind = self.traits(mob.entity.species).entity_type, .half_width = living.width(self, mob) / 2.0, .height = living.height(self, mob) };
    }

    const TickContext = struct {
        audience: herd_state.Audience,
        /// By Species, what idle ticks need of it.
        species: [max_species]herd_state.Species = undefined,
        ticking: TickingMemo = .{},
    };

    /// Whether an idle mob's column ticks, which holds until the domains change.
    fn idleTicks(self: *Mobs, tracking: *Tracking, motion: *const mob_state.Motion, ticking: *TickingMemo) bool {
        return self.knownTicks(tracking, motion.world, chunkOf(motion.position), ticking);
    }

    /// Where the run of mobs next in the tick list lies in the mobs' table, if all are idle and
    /// ticking and side by side in one block.
    fn idleRun(self: *Mobs, entries: []const entities.order.Entry, ticking: *TickingMemo) ?Table.Ref {
        const directory = &self.deps.entities.directory;
        const first = directory.entry(entries[0].slot);
        if (first.block == entities.directory.none or first.dormant or @as(usize, first.row) + entries.len > Table.rows) return null;
        const block = self.rows.core.page(first.block);
        const trackings = Table.columnOf(block, "tracking");
        const motions = Table.columnOf(block, "motion");
        for (entries, 0..) |entry, offset| {
            const held = directory.entry(entry.slot);
            const row = first.row + offset;
            if (held.block != first.block or held.row != row or held.kind != first.kind or !self.isMob(entry.slot)) return null;
            if (!trackings[row].idling or !self.idleTicks(&trackings[row], &motions[row], ticking)) return null;
        }
        return .{ .block = block, .row = first.row };
    }

    fn tickBlock(self: *Mobs, first: Table.Ref, context: *TickContext) !void {
        const lanes = herd_state.lane_count;
        const slots = self.rows.core.slots(first.block)[first.row..][0..lanes];
        var before: [lanes]MobState = undefined;
        if (verify_idle) for (&before, slots) |*lane, slot| {
            lane.* = try self.copyAt(slot);
        };
        const trackings = Table.columnOf(first.block, "tracking")[first.row..][0..lanes];
        const controls = Table.columnOf(first.block, "control")[first.row..][0..lanes];
        var run: herd_state.Run = .{
            .idle = Table.columnOf(first.block, "idle")[first.row..][0..lanes],
            .motion = Table.columnOf(first.block, "motion")[first.row..][0..lanes],
            .persistent = undefined,
            .given = undefined,
            .gaze_yaw = undefined,
        };
        inline for (0..lanes) |lane| {
            run.persistent[lane] = controls[lane].persistence_required;
            run.given[lane] = givenOfSlot(slots[lane]);
            run.gaze_yaw[lane] = trackings[lane].gaze_yaw;
        }
        // A run is of one kind, so of one species.
        const block = herd_state.advanceBlock(run, context.audience, context.species[@backingInt(Table.columnOf(first.block, "entity")[first.row].species)]);
        self.idle_blocks += 1;
        if (!block.any_rare) {
            herd_state.commitBlock(run, &block);
            self.idle_ticks += lanes;
            if (verify_idle) for (before, slots) |lane, slot| try self.checkIdle(slot, lane);
            return;
        }
        // In order: a rare lane takes its own tick, which may wake the lanes after it.
        for (0..lanes) |offset| {
            const slot = slots[offset];
            if (block.rare[offset] or !trackings[offset].idling) {
                if (block.rare[offset]) self.rare_lanes += 1;
                try self.tickPlace(slot, context);
                continue;
            }
            herd_state.commitLane(&run.idle[offset], &block, offset);
            self.idle_ticks += 1;
            if (verify_idle) try self.checkIdle(slot, before[offset]);
        }
    }

    /// A window kept for the mob in a slot.
    const KeptWindow = struct { slot: u32 = std.math.maxInt(u32), window: body.Window = .{} };

    /// The blocks around an awake mob: its window from an earlier tick while it is still in the
    /// block it was filled around and no section it was filled from has changed, otherwise
    /// filled anew. An edit renews only the windows of the sections it touched.
    fn windowOf(self: *Mobs, index: u32, mob: Mob) !*body.Window {
        const at = mob.blockPosition();
        const kept = &self.windows[index % self.windows.len];
        const around = self.level(mob.motion.world);
        if (kept.slot == index and kept.window.around(mob.motion.world, at) and kept.window.unchanged(self.deps.levels.deps.world_blocks)) {
            if (@import("builtin").mode == .debug) assert(try kept.window.matches(&around));
            return &kept.window;
        }
        try kept.window.fill(&around, at);
        kept.slot = index;
        return &kept.window;
    }

    fn tickPlace(self: *Mobs, index: u32, context: *TickContext) !void {
        const row = self.rows.ref(index);
        const tracking = row.field("tracking");
        // An idle mob is read from its idle group alone, without touching the rest.
        if (tracking.idling) {
            const motion = row.field("motion");
            if (!self.idleTicks(tracking, motion, &context.ticking)) return;
            const before = if (verify_idle) try self.copyAt(index) else {};
            const still: herd_state.Still = .{ .world = motion.world, .position = motion.position, .persistent = row.field("control").persistence_required, .given = givenOfSlot(index) };
            const species = tracking.species;
            switch (herd_state.advance(row.field("idle"), still, &tracking.gaze_yaw, context.audience, context.species[@backingInt(species)])) {
                .idled => |sound| {
                    self.idle_ticks += 1;
                    // Mob.playAmbientSound, once the tick is sure to stand.
                    if (sound) |pitch| {
                        const at = motion.position;
                        self.effects.sound(motion.world, .{ .x = at[0], .y = at[1], .z = at[2] }, self.traits(species).definition.sounds.ambient, self.traits(species).definition.sound_category, self.traits(species).definition.sound_volume, pitch, @bitCast(self.sound_seeds.next()), null);
                    }
                    if (verify_idle) try self.checkIdle(index, before);
                    return;
                },
                // Something starts, so the mob takes its full tick from the start.
                .started => tracking.idling = false,
            }
        }
        if (tracking.dormant_revision == self.deps.domains.revision) return;
        const mob = try self.inSlot(index);
        if (mob.entity.removed) return;
        if (!self.columnTicks(index, mob, &context.ticking)) {
            tracking.dormant_revision = self.deps.domains.revision;
            return;
        }
        // An awake mob reads the blocks around it many times over, so they are read once. A resting
        // one reads almost none.
        if (!mob.motion.resting) self.window_view = try self.windowOf(index, mob);
        {
            defer self.window_view = null;
            try mob_tick.tick(self, mob);
        }
        // Done, its path's nodes are read no more.
        if (navigation.done(mob)) self.releasePath(mob);
        try self.locate(index);
        // Blocks the mob changed, as trampled farmland, before the next mob moves.
        try self.answerEdits();
        if (!tracking.idling and !self.rides(index) and herd_state.idle(self, mob)) {
            tracking.idling = true;
            tracking.gaze_yaw = herd_state.gazeYaw(mob);
            tracking.fresh = true;
        }
    }

    /// Whether a mob rides something, which ticks it after itself.
    pub fn rides(self: *const Mobs, slot: u32) bool {
        return self.deps.entities.vehicleOf(slot) != null;
    }

    /// Mob.rideTick for a mob a boat carries: Entity.rideTick's still start and full tick, then
    /// LivingEntity.rideTick's fall forgotten. Its vehicle places it after.
    pub fn rideTick(self: *Mobs, slot: u32) !void {
        const mob = try self.inSlot(slot);
        if (mob.entity.removed) return;
        mob.motion.velocity = .{ 0, 0, 0 };
        mob.motion.resting = false;
        self.trackingOf(slot).idling = false;
        try self.tickPlace(slot, &self.context);
        (try self.inSlot(slot)).motion.fall_distance = 0;
    }

    /// Entity.positionRider for a mob, with AbstractBoat.positionRider's turns: at the seat, its
    /// body the vehicle's way, its look within 105 degrees of it, and a quarter turn out for an
    /// animal in a full boat, by its id. The boat's own turn it would add is none on a server,
    /// as only a client steering turns one.
    pub fn seatRider(self: *Mobs, slot: u32, seat: [3]f64, vehicle_yaw: f32, full: bool) !void {
        const mob = try self.inSlot(slot);
        if (mob.entity.removed) return;
        mob.motion.position = seat;
        // AbstractBoat.clampRotation.
        mob.idle.body_yaw = vehicle_yaw;
        const off = mth.wrapDegrees(mob.motion.yaw - vehicle_yaw);
        const kept = mth.clamp(off, -105.0, 105.0);
        mob.motion.old_yaw += kept - off;
        mob.motion.yaw += kept - off;
        mob.idle.head_yaw = mob.motion.yaw;
        if (full) {
            const turn: f32 = if (@rem(givenOfSlot(slot), 2) == 0) 90 else 270;
            mob.idle.body_yaw += turn;
            mob.idle.head_yaw += turn;
        }
        try self.locate(slot);
    }

    /// Where a mob is set down off a vehicle, and placed there: Entity.dismountTo.
    pub fn dismountTo(self: *Mobs, slot: u32, at: [3]f64) !void {
        const mob = try self.inSlot(slot);
        mob.motion.position = at;
        mob.motion.resting = false;
        try self.locate(slot);
    }

    /// The players idle mobs look for, as mobs start ticking and players stand still.
    fn noteAudience(self: *Mobs) herd_state.Audience {
        self.present_count = 0;
        self.holder_counts = @splat(0);
        for (self.deps.players.activeSlots()) |slot| {
            const player = &self.deps.players.records[slot];
            if (player.stage != .ready or self.deps.player_states.of(player).gamemode == .spectator) continue;
            const entry: herd_state.Audience.Player = .{ .world = player.world, .position = .{ player.position.x, player.position.y, player.position.z } };
            self.present[self.present_count] = entry;
            self.present_count += 1;
            for (0..self.species_count) |at| {
                if (self.holding_food[slot] & (@as(u16, 1) << @intCast(at)) == 0) continue;
                self.holders[at][self.holder_counts[at]] = entry;
                self.holder_counts[at] += 1;
            }
        }
        var holding: [max_species][]const herd_state.Audience.Player = undefined;
        for (&holding, self.holders, self.holder_counts) |*each, held, count| each.* = held[0..count];
        return .{ .present = self.present[0..self.present_count], .holding_food = holding };
    }

    /// Debug builds check every idle tick against the full tick it stands for.
    const verify_idle = @import("builtin").mode == .debug;

    fn checkIdle(self: *Mobs, index: u32, before: MobState) !void {
        var expected = before;
        // The full tick on the copy plays nothing, as the idle tick already did.
        self.muted = true;
        defer self.muted = false;
        try mob_tick.tick(self, Mob.of(&expected));
        const actual = try self.copyAt(index);
        if (!std.meta.eql(expected, actual)) {
            std.debug.print("idle tick diverged for mob {d}\n", .{actual.entity.id});
            unreachable;
        }
    }

    /// Whether a mob's chunk ticks, remembering the last chunk asked about.
    const TickingMemo = struct {
        world: u32 = 0,
        chunk: ?[2]i32 = null,
        result: bool = false,

        fn ticks(self: *TickingMemo, mobs: *Mobs, world: u32, chunk: [2]i32) bool {
            if (self.chunk) |known| if (known[0] == chunk[0] and known[1] == chunk[1] and self.world == world) return self.result;
            self.world = world;
            self.chunk = chunk;
            self.result = mobs.deps.domains.ticks(.{ .world = world, .x = chunk[0], .z = chunk[1] });
            return self.result;
        }
    };

    /// Whether a mob's column ticks, asking the domains only when they or the column changed.
    fn columnTicks(self: *Mobs, index: u32, mob: Mob, ticking: *TickingMemo) bool {
        return self.knownTicks(self.trackingOf(index), mob.motion.world, chunkOf(mob.motion.position), ticking);
    }

    fn knownTicks(self: *Mobs, tracking: *Tracking, world: u32, chunk: [2]i32, ticking: *TickingMemo) bool {
        const known = &tracking.column;
        if (known.revision == self.deps.domains.revision and known.world == world and std.meta.eql(known.chunk, chunk)) return known.ticks;
        known.* = .{ .revision = self.deps.domains.revision, .world = world, .chunk = chunk, .ticks = ticking.ticks(self, world, chunk) };
        return known.ticks;
    }

    /// ServerLevel.sendBlockUpdated, first half. Edits come here after they apply, a batch at a
    /// time, with what they replaced. From the first that changes a collision shape on, every edit
    /// is kept until the next answer, so each path that recomputes can see the world as it stood.
    fn blocksChanged(self: *Mobs, batch: Batch) !void {
        const section = batch.section;
        const edits = batch.edits;
        const previous = batch.previous;
        if (self.active.count == 0 or !entities.space.holdsEntities(section.x, section.y, section.z)) return;
        // The window around the mob ticking shows edits as they happen.
        if (self.window_view) |window| for (edits) |edit| {
            const at: i32 = edit.index;
            window.edit(section.world, .{ section.x * 16 + (at & 15), section.y * 16 + (at >> 8), section.z * 16 + ((at >> 4) & 15) }, edit.state);
        };
        // Resting mobs near any edit wake, a section's batch at a time.
        var low: [3]i32 = .{ 15, 15, 15 };
        var high: [3]i32 = .{ 0, 0, 0 };
        for (edits) |edit| {
            const index: i32 = edit.index;
            const cell: [3]i32 = .{ index & 15, index >> 8, (index >> 4) & 15 };
            for (0..3) |axis| {
                low[axis] = @min(low[axis], cell[axis]);
                high[axis] = @max(high[axis], cell[axis]);
            }
        }
        const origin: [3]i32 = .{ section.x * 16, section.y * 16, section.z * 16 };
        self.wake(section.world, .{ @floatFromInt(origin[0] + low[0]), @floatFromInt(origin[1] + low[1]), @floatFromInt(origin[2] + low[2]) }, .{ @floatFromInt(origin[0] + high[0] + 1), @floatFromInt(origin[1] + high[1] + 1), @floatFromInt(origin[2] + high[2] + 1) });
        for (edits, previous, 0..) |edit, old, at| {
            const collision = self.blocks.get(old).collision != self.blocks.get(edit.state).collision;
            if (self.edit_count == self.edits.len) {
                // Full: what is held is answered now, against the world before this edit.
                self.later = .{ .section = section, .edits = edits[at..], .previous = previous[at..] };
                defer self.later = null;
                self.edits_answered_early += 1;
                self.answerEdits() catch |err| {
                    self.failure = err;
                    return;
                };
            }
            if (!collision and self.edit_count == 0) continue;
            const index: i32 = edit.index;
            self.edits[self.edit_count] = .{
                .world = section.world,
                .position = .{ section.x * 16 + (index & 15), section.y * 16 + (index >> 8), section.z * 16 + ((index >> 4) & 15) },
                .previous = old,
                .collision = collision,
                .game_time = self.gameTime(),
            };
            self.edit_count += 1;
        }
    }

    /// ServerLevel.sendBlockUpdated, second half, for the edits held since the last answer, in
    /// their order. A mob following a path near an edit that changed a collision finds the way
    /// again, at the edit's game time and against the world as of the edit. Mobs have not moved
    /// since, as edits are answered before mobs tick and after each one that ticks.
    ///
    /// A path is found against blocks alone, so each mob may answer every edit in turn before
    /// the next mob.
    fn answerEdits(self: *Mobs) !void {
        if (self.edit_count == 0) return;
        defer self.edit_count = 0;
        defer self.overlay_view = null;
        var laid_after: ?usize = null;
        for (0..self.active.count) |active_at| {
            const index = self.active.at(active_at);
            try self.answerFor(@intCast(index), &laid_after);
        }
    }

    /// One mob following a path answers the held edits that changed collisions, in order.
    fn answerFor(self: *Mobs, index: u32, laid_after: *?usize) !void {
        const mob = try self.inSlot(index);
        if (mob.entity.removed or navigation.done(mob) or mob.navigation.has_delayed_recomputation) return;
        if (!self.loaded(mob.motion.world, mob.blockPosition())) return;
        for (self.edits[0..self.edit_count], 0..) |edit, at| {
            if (!edit.collision) continue;
            if (mob.motion.world != edit.world or !navigation.shouldRecomputePath(self, mob, edit.position)) continue;
            if (laid_after.* != at) {
                try self.layOver(at);
                laid_after.* = at;
            }
            self.edit_recomputes += 1;
            try navigation.recomputePath(self, mob, edit.game_time);
        }
    }

    fn layOver(self: *Mobs, at: usize) !void {
        try self.overlay.layAfter(self.edits[0..self.edit_count], at);
        // Answered early, the edits after the held ones show already: they are undone too.
        if (self.later) |later| {
            try layLaterSection(&self.overlay, later.section, later.edits, later.previous);
            var untold = self.deps.world_blocks.untold();
            while (true) {
                const changes = self.deps.world_blocks.changes.next(&untold);
                if (changes.len == 0) break;
                for (changes) |change| try self.overlay.layLater(change.world, .{ change.x, change.y, change.z }, change.old);
            }
        }
        self.overlay_view = if (self.overlay.states.len == 0) null else &self.overlay;
    }

    const Later = struct { section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16 };

    fn layLaterSection(overlay: *body.Overlay, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) !void {
        for (edits, previous) |edit, old| {
            const index: i32 = edit.index;
            try overlay.layLater(section.world, .{ section.x * 16 + (index & 15), section.y * 16 + (index >> 8), section.z * 16 + ((index >> 4) & 15) }, old);
        }
    }

    /// The game time, Level.getGameTime, which navigation times stalls and recomputations by.
    pub fn gameTime(self: *const Mobs) i64 {
        return self.deps.time.game_time;
    }

    /// Every mob's place, motion and path, for telling two runs apart; idle mobs as the herd has them.
    pub fn digest(self: *Mobs) !u64 {
        var sum: u64 = 0;
        for (0..self.active.count) |active_at| {
            const index = self.active.at(active_at);
            var current = try self.copyAt(@intCast(index));
            if (current.entity.removed) continue;
            var hasher = std.hash.Wyhash.init(current.entity.id);
            hasher.update(std.mem.asBytes(&current.motion.position));
            hasher.update(std.mem.asBytes(&current.motion.velocity));
            const path = current.navigation.path;
            hasher.update(std.mem.asBytes(&[_]u64{ @intFromBool(path.active), path.count, path.next }));
            if (path.active) hasher.update(std.mem.asBytes(&path.fingerprint));
            sum +%= hasher.final();
        }
        return sum;
    }

    /// One node of the path a mob follows.
    pub fn pathNode(self: *Mobs, mob: Mob, index: usize) pathfinding.PathNode {
        const path = mob.navigation.path;
        assert(path.nodes != mob_state.no_nodes and index < path.count);
        var node: pathfinding.PathNode = undefined;
        self.path_nodes.read(path.nodes, index * @sizeOf(pathfinding.PathNode), std.mem.asBytes(&node));
        return node;
    }

    /// The nodes of the path a mob follows, read whole into the mobs' working copy, good until
    /// the next read; `writePathNodes` keeps changes to them.
    pub fn pathNodes(self: *Mobs, mob: Mob) []pathfinding.PathNode {
        const path = mob.navigation.path;
        if (path.nodes == mob_state.no_nodes) {
            assert(path.count == 0 or navigation.done(mob));
            return &.{};
        }
        const nodes = self.path_work[0..path.count];
        self.path_nodes.read(path.nodes, 0, std.mem.sliceAsBytes(nodes));
        return nodes;
    }

    pub fn writePathNodes(self: *Mobs, mob: Mob, nodes: []const pathfinding.PathNode) void {
        self.path_nodes.write(mob.navigation.path.nodes, 0, std.mem.sliceAsBytes(nodes));
    }

    /// The path last found becomes the mob's, its nodes in a blob of their own.
    pub fn takeFoundPath(self: *Mobs, mob: Mob) !void {
        assert(self.inPool(mob));
        self.releasePath(mob);
        const fresh = self.scratch_path[0..self.scratch.count];
        var path: mob_state.Path = .{ .active = true, .count = self.scratch.count, .next = 0, .target = self.scratch.target, .reached = self.scratch.reached, .fingerprint = navigation.fingerprint(fresh) };
        if (fresh.len > 0) {
            path.nodes = try self.path_nodes.create(std.mem.sliceAsBytes(fresh));
            const last = fresh[fresh.len - 1];
            path.end = .{ last.x, last.y, last.z };
        }
        mob.navigation.path = path;
    }

    /// Gives back the nodes of a mob's path, if it holds any.
    pub fn releasePath(self: *Mobs, mob: Mob) void {
        const path = &mob.navigation.path;
        if (path.nodes == mob_state.no_nodes) return;
        self.path_nodes.free(path.nodes);
        path.nodes = mob_state.no_nodes;
    }

    /// Whether the chunk holding a position is loaded, as ChunkSource.getChunkNow asks: a
    /// column mobs may read.
    pub fn loaded(self: *const Mobs, world: u32, position: [3]i32) bool {
        return self.deps.domains.readable(.{ .world = world, .x = @divFloor(position[0], 16), .z = @divFloor(position[2], 16) });
    }

    /// Tags come with the definitions, which a datapack may change.
    fn readTags(self: *Mobs) !void {
        const tags = &self.deps.items.deps.definitions.tags;
        for (self.allSpecies(), 0..) |known, index| self.food_tags[index] = tags.find(known.definition.food_tag);
        try self.readEffectTags();
    }

    /// The entity type tags effects read, by species: EntityTypeTags.INVERTED_HEALING_AND_HARM and
    /// IGNORES_POISON_AND_REGEN.
    fn readEffectTags(self: *Mobs) !void {
        self.inverted = @splat(false);
        self.ignores_poison = @splat(false);
        const registry = self.deps.client.client.get("minecraft:entity_type") orelse return;
        const inverted = registry.tags.find("minecraft:inverted_healing_and_harm");
        const ignores = registry.tags.find("minecraft:ignores_poison_and_regen");
        for (self.allSpecies(), 0..) |known, index| {
            if (inverted) |tag| self.inverted[index] = registry.tags.contains(tag, known.entity_type);
            if (ignores) |tag| self.ignores_poison[index] = registry.tags.contains(tag, known.entity_type);
        }
    }

    pub fn invertedHealAndHarm(self: *const Mobs, species: Species) bool {
        return self.inverted[@backingInt(species)];
    }

    pub fn ignoresPoisonAndRegen(self: *const Mobs, species: Species) bool {
        return self.ignores_poison[@backingInt(species)];
    }

    /// A new look for a mob whose effects changed what they show.
    pub fn nextEffectLook(self: *Mobs) u32 {
        self.effect_looks +%= 1;
        if (self.effect_looks == 0) self.effect_looks = 1;
        return self.effect_looks;
    }

    pub fn damageFlags(self: *const Mobs, damage_type: mob_state.DamageType) damage_types.Flags {
        return self.deps.damage_types.flagsOf(damage_type);
    }

    /// The damage type's id in the registry players were sent.
    pub fn damageTypeId(self: *const Mobs, damage_type: mob_state.DamageType) i32 {
        return self.deps.damage_types.idOf(damage_type);
    }

    fn noteHeldFood(self: *Mobs) !void {
        for (self.deps.players.activeSlots()) |slot| self.holding_food[slot] = try self.foodHeldNow(@intCast(slot));
    }

    /// A bit by Species for those whose food a player holds in either hand.
    fn foodHeldNow(self: *Mobs, slot: u32) !u16 {
        const player = &self.deps.players.records[slot];
        const state = self.deps.player_states.of(player);
        const slots = [_]inventories.Slot{
            .{ .owner = player.uuid, .index = 36 + @as(u16, state.selected_slot) },
            .{ .owner = player.uuid, .index = 45 },
        };
        var result: u16 = 0;
        for (slots) |held| {
            const stack = (try self.deps.inventories.get(held)).stack orelse continue;
            for (0..self.species_count) |at| {
                if (try self.isFood(stack, @fromBackingInt(@intCast(at)))) result |= @as(u16, 1) << @intCast(at);
            }
        }
        return result;
    }

    /// Whether the player held the species' food when mobs started ticking.
    pub fn holdsFood(self: *const Mobs, slot: u32, species: Species) bool {
        assert(self.ticking);
        return self.holding_food[slot] & (@as(u16, 1) << @intCast(@backingInt(species))) != 0;
    }

    /// Whether a player wears the head of a mob's kind, which LivingEntity.getVisibilityPercent
    /// halves the mob's sight of.
    pub fn wearsHeadOf(self: *Mobs, slot: u32, species: Species) !bool {
        const head = self.traits(species).head_item orelse return false;
        const player = &self.deps.players.records[slot];
        // The player's head slot, as its inventory menu numbers it.
        const contents = try self.deps.inventories.get(.{ .owner = player.uuid, .index = 5 });
        const stack = contents.stack orelse return false;
        const pinned = try self.deps.items.acquire(stack);
        defer pinned.release();
        return pinned.view.kind == head;
    }

    /// Animal.isFood: the species' food item tag.
    pub fn isFood(self: *Mobs, stack: inventories.Stack, species: Species) !bool {
        const tag = self.food_tags[@backingInt(species)] orelse return false;
        const pinned = try self.deps.items.acquire(stack);
        defer pinned.release();
        return self.deps.items.deps.definitions.tags.contains(tag, pinned.view.kind);
    }

    /// Mob.ate, as the species overrides it.
    pub fn ate(self: *Mobs, mob: Mob) !void {
        const hooks = self.traits(mob.entity.species).definition.hooks;
        if (hooks.ate) |ate_hook| try ate_hook(hooks.context, self, mob);
    }

    /// A species' kin changed what viewers see of the mob, as its synced data.
    pub fn kinChanged(_: *Mobs, mob: Mob) void {
        mob.entity.revision +%= 1;
    }

    /// PanicGoal.shouldPanic: damage of a type in panic_causes, in the last two seconds, as
    /// LivingEntity.getLastDamageSource forgets older damage.
    pub fn shouldPanic(self: *Mobs, mob: Mob) bool {
        const memory = mob.part(.hurt) orelse return false;
        if (self.gameTime() - memory.stamp > 40) {
            mob.drop(.hurt);
            return false;
        }
        return self.damageFlags(memory.damage.type).panic;
    }

    /// AbstractSkeleton.reassessWeaponGoal: the weapon goal running stops, and the next is the bow
    /// goal for a bow in hand, loosing every second on hard and every two seconds else, or melee.
    pub fn reassessWeapon(self: *Mobs, mob: Mob) void {
        goals.stopShared(self, mob, .weapon);
        const bow: u16 = @intCast(game_data.registry.itemId("minecraft:bow").?);
        const hand: mob_state.EquipmentSlot = if (mob.gear.kind(.mainhand) == bow) .mainhand else .offhand;
        if (mob.gear.kind(hand) == bow) {
            mob.combat.weapon = .bow;
            mob.combat.bow.attack_interval_min = if (self.deps.difficulty.level == .hard) 20 else 40;
        } else mob.combat.weapon = .melee;
    }

    /// How worn a stack that wears down is, and its most: none for one that does not.
    pub const Worn = struct { damage: i32, maximum: i32 };

    /// ItemStack.isDamageableItem, with its damage and maximum.
    pub fn damageable(self: *Mobs, stack: inventories.Stack) !?Worn {
        const pinned = try self.deps.items.acquire(stack);
        defer pinned.release();
        const maximum = try item_properties.maximumDamage(self.deps.items.deps.definitions, pinned.view);
        if (maximum == 0) return null;
        return .{ .damage = item_properties.damageOf(stack.item), .maximum = maximum };
    }

    /// ItemStack.setDamageValue.
    pub fn withDamage(self: *Mobs, stack: inventories.Stack, worn: i32) !inventories.Stack {
        const pinned = try self.deps.items.acquire(stack);
        defer pinned.release();
        return item_properties.withDamage(self.deps.inventories, self.deps.items.deps.definitions, stack, pinned.view, worn);
    }

    /// EnchantmentHelper.getDamageProtection: the damage_protection of what a mob holds and
    /// wears, in EquipmentSlot's order, against a type of damage.
    pub fn damageProtection(self: *Mobs, mob: Mob, damage_type: mob_state.DamageType) !f32 {
        const registry = self.deps.client.client.get("minecraft:damage_type") orelse return error.MissingDamageRegistry;
        const type_id = registry.id(self.deps.damage_types.name(damage_type)) orelse return error.UnknownDamageType;
        var protection: f32 = 0;
        for (mob.gear.kinds, 0..) |kind, at| {
            if (kind == 0) continue;
            const stack = (try self.deps.inventories.get(.{ .owner = mob.entity.uuid, .index = @intCast(at) })).stack orelse continue;
            const pinned = try self.deps.items.acquire(stack);
            defer pinned.release();
            self.attack_scratch.reset();
            protection = try self.deps.enchantment_registry.effects.modifyFloat(.{
                .item = pinned.view,
                .slot = @intCast(at),
                .amount = protection,
                .channel = .damage_protection,
                .random = self.attackRandom(),
                .location = .{ .world = mob.motion.world, .position = .{ .x = mob.motion.position[0], .y = mob.motion.position[1], .z = mob.motion.position[2] } },
                .scratch = &self.attack_scratch,
                .item_tags = &self.deps.items.deps.definitions.tags,
                .damage_source = .{ .registry = registry, .id = type_id },
            });
        }
        return protection;
    }

    /// The random attacks' enchantment effects draw from.
    pub fn attackRandom(self: *Mobs) std.Random {
        return self.attack_random.random();
    }

    /// Mob.doHurtTarget.
    pub fn attack(self: *Mobs, mob: Mob, target: mob_state.Target) !void {
        return mob_combat.attack(self, mob, target);
    }

    // What monsters ask of the light and the sky.
    /// Entity.isInWaterOrRain.
    pub fn inWaterOrRain(self: *Mobs, mob: Mob) !bool {
        if (mob.entity.touching_water) return true;
        const reader = self.level(mob.motion.world);
        return @import("vanilla_bodies").block_effects.inRain(self.deps.rain, &reader, mob.motion.position, living.height(self, mob));
    }

    /// Level.isBrightOutside: never where the dimension keeps its own time, else while the sky
    /// darkens by less than four.
    pub fn brightOutside(self: *Mobs, world: u32) bool {
        return !self.view(world).fixed_time and self.skyDarken() < 4;
    }

    /// BlockAndTintGetter.canSeeSky: the full sky light.
    pub fn canSeeSky(self: *Mobs, world: u32, position: [3]i32) !bool {
        return self.deps.rain.canSeeSky(world, position);
    }

    /// LevelReader.getLightLevelDependentMagicValue.
    pub fn lightMagic(self: *Mobs, world: u32, position: [3]i32) !f32 {
        const brightness: f32 = @floatFromInt(try self.rawBrightness(world, position));
        const fraction = brightness / 15.0;
        const curve = fraction / (4.0 - 3.0 * fraction);
        return mth.lerp(self.view(world).ambient_light, curve, 1.0);
    }

    /// Entity.getLightLevelDependentMagicValue: at the mob's eyes.
    pub fn eyeLightMagic(self: *Mobs, mob: Mob) !f32 {
        const at: [3]i32 = .{ mth.floor(mob.motion.position[0]), mth.floor(living.eyeY(self, mob)), mth.floor(mob.motion.position[2]) };
        return self.lightMagic(mob.motion.world, at);
    }

    /// Mob.setAggressive, which its viewers see.
    pub fn setAggressive(self: *Mobs, mob: Mob, aggressive: bool) void {
        if (mob.combat.aggressive == aggressive) return;
        mob.combat.aggressive = aggressive;
        self.kinChanged(mob);
    }

    /// LivingEntity.swing of the main hand: viewers see the arm swing.
    pub fn swing(self: *Mobs, mob: Mob) void {
        self.happen(mob, .{ .animation = 0 });
    }

    /// Mob.isWithinMeleeAttackRange: its box, reaching out across, meets the target's.
    pub fn withinMeleeRange(self: *Mobs, mob: Mob, target: mob_state.Target) bool {
        const reach = @sqrt(@as(f64, 2.0399999618530273)) - 0.6000000238418579;
        var own = living.box(self, mob);
        own.min[0] -= reach;
        own.min[2] -= reach;
        own.max[0] += reach;
        own.max[2] += reach;
        const other = switch (target) {
            .player => |player| playerBox(&self.deps.players.records[player.slot]),
            .mob => |other_id| living.box(self, (self.byId(other_id) catch return false) orelse return false),
        };
        return own.intersects(other);
    }

    /// RangedAttackMob.performRangedAttack, as the species shoots.
    pub fn rangedAttack(self: *Mobs, mob: Mob, target: mob_state.Target, power: f32) !void {
        const hooks = self.traits(mob.entity.species).definition.hooks;
        const shoot = hooks.ranged_attack orelse return error.NoRangedAttack;
        try shoot(hooks.context, self, mob, target, power);
    }

    /// PathfinderMob.getWalkTargetValue as the species' class has it: Animal's grass underfoot is
    /// best, else the light, and Monster's the dark, through
    /// LevelReader.getPathfindingCostFromLightLevels.
    pub fn walkTargetValue(self: *Mobs, mob: Mob, position: [3]i32) !f32 {
        if (self.traits(mob.entity.species).definition.monster) return -(try self.lightMagic(mob.motion.world, position) - 0.5);
        const reader = self.level(mob.motion.world);
        if (reader.blocks.get(try reader.state(position[0], position[1] - 1, position[2])).kind == .grass_block) return 10.0;
        return try self.lightMagic(mob.motion.world, position) - 0.5;
    }

    /// LevelLightEngine.getRawBrightness with the sky darkened by time and weather. Light not
    /// in memory reads as dark, which a loaded chunk in vanilla never is.
    fn rawBrightness(self: *Mobs, world: u32, position: [3]i32) !u8 {
        var sample: [1]?LightSample = undefined;
        try self.deps.lighting.sampleMany(world, &.{.{ .x = position[0], .y = position[1], .z = position[2] }}, &sample);
        const light = sample[0] orelse return 0;
        return @max(light.block, light.sky -| self.skyDarken());
    }

    /// Level.calculateAmbientDarkness, as growth computes it.
    fn skyDarken(self: *const Mobs) u4 {
        const day: f64 = @floatFromInt(@mod(self.deps.time.day_time, 24000));
        const turn = day / 24000 - 0.25 - @floor(day / 24000 - 0.25);
        const angle = (turn * 2 + (0.5 - @cos(turn * std.math.pi) / 2)) / 3;
        var light = 1 - std.math.clamp(1 - (@cos(angle * 2 * std.math.pi) * 2 + 0.5), 0, 1);
        light *= 1 - @as(f64, self.deps.weather.rain_level) * 5 / 16;
        light *= 1 - @as(f64, self.deps.weather.thunder_level) * 5 / 16;
        return @intFromFloat((1 - light) * 11);
    }

    /// Animal.spawnChildFromBreeding with Cow.getBreedOffspring.
    pub fn breed(self: *Mobs, mob: Mob, partner: Mob) !void {
        _ = try self.spawnOffspring(mob, partner);
        // Animal.finalizeSpawnChildFromBreeding.
        self.setAge(mob, 6000);
        self.setAge(partner, 6000);
        mob.endLove();
        partner.endLove();
        self.entityEvent(mob, 18);
        // One orb of one to seven, from the mob's own random, when mobs drop loot.
        const value = mob.idle.random.nextIntBounded(7) + 1;
        try self.deps.experience.spawnOrb(mob.motion.world, mob.motion.position, value);
    }

    /// AgeableMob.getBreedOffspring, as breeding and a spawn egg used on a mob ask it, then setBaby
    /// and snapTo the parent with no rotation: the young one's kin as its species makes it.
    pub fn spawnOffspring(self: *Mobs, parent: Mob, other: Mob) !u64 {
        var request: Spawn = .{ .species = parent.entity.species, .world = parent.motion.world, .position = parent.motion.position, .yaw = 0, .baby = true, .finalize = false };
        const hooks = self.traits(parent.entity.species).definition.hooks;
        if (hooks.offspring) |offspring| try offspring(hooks.context, self, parent, other, &request.kin);
        return self.spawn(request);
    }

    // What moving and living cause.

    pub fn playSound(self: *Mobs, mob: Mob, sound: Sound, volume: f32, pitch: f32) void {
        self.playNamed(mob, if (self.traits(mob.entity.species).definition.monster) sound.hostileName() else sound.name(), volume, pitch);
    }

    /// Mob.playSound of a sound event by name, as a species names its voice.
    pub fn playNamed(self: *Mobs, mob: Mob, name: []const u8, volume: f32, pitch: f32) void {
        if (self.muted) return;
        const at: minecraft.Position = .{ .x = mob.motion.position[0], .y = mob.motion.position[1], .z = mob.motion.position[2] };
        self.effects.sound(mob.motion.world, at, name, self.traits(mob.entity.species).definition.sound_category, volume, pitch, @bitCast(self.sound_seeds.next()), null);
    }

    /// Level.playSeededSound at the mob, in its sound category, with the seed its caller drew.
    pub fn soundAt(self: *Mobs, mob: Mob, name: []const u8, volume: f32, pitch: f32, seed: i64) void {
        if (self.muted) return;
        const at: minecraft.Position = .{ .x = mob.motion.position[0], .y = mob.motion.position[1], .z = mob.motion.position[2] };
        self.effects.sound(mob.motion.world, at, name, self.traits(mob.entity.species).definition.sound_category, volume, pitch, seed, null);
    }

    pub fn blockSound(self: *Mobs, world: u32, at: [3]f64, sound: Sound, volume: f32, pitch: f32) void {
        self.effects.sound(world, .{ .x = at[0], .y = at[1], .z = at[2] }, sound.name(), .blocks, volume, pitch, @bitCast(self.sound_seeds.next()), null);
    }

    /// Mob.playStepSound as each species overrides it.
    pub fn stepSound(self: *Mobs, mob: Mob, _: u16) void {
        self.playNamed(mob, self.traits(mob.entity.species).definition.sounds.step, 0.15, 1.0);
    }

    /// The block's fall sound at half volume and three quarters pitch. Block sound types are not
    /// in the snapshot yet, so this plays the generic fall sound.
    pub fn blockFallSound(self: *Mobs, mob: Mob, _: u16) void {
        self.playSound(mob, .generic_small_fall, 0.5, 0.75);
    }

    /// ServerLevel.sendParticles of block particles. Particle packets are not written yet.
    pub fn blockParticles(_: *Mobs, _: u32, _: [3]f64, _: u16, _: i32, _: f32) void {}

    pub fn hurt(self: *Mobs, mob: Mob, dealt: mob_state.Damage, amount: f32) !bool {
        return damage.hurt(self, mob, dealt, amount);
    }

    /// ServerPlayer.crit and magicCrit's ClientboundAnimatePacket, for the replication to send.
    pub fn animate(self: *Mobs, mob: Mob, animation: Animation) void {
        self.happen(mob, .{ .animation = @backingInt(animation) });
    }

    pub const Animation = enum(u8) { critical_hit = 4, enchanted_hit = 5 };

    /// Entity.igniteForSeconds through LivingEntity.igniteForTicks: whole ticks, lengthened by
    /// the burning_time attribute, and never shortening a fire already burning.
    pub fn ignite(self: *Mobs, mob: Mob, seconds: f32) void {
        assert(std.math.isFinite(seconds));
        const base: f64 = @floatFromInt(mth.floorFloat(seconds * 20.0));
        const ticks = std.math.lossyCast(i32, @ceil(base * self.traits(mob.entity.species).attribute(.burning_time)));
        if (mob.entity.fire_ticks >= ticks) return;
        mob.entity.fire_ticks = ticks;
        mob.entity.revision += 1;
        self.rouseMob(mob);
    }

    /// ServerLevel.broadcastDamageEvent, for the replication to send.
    pub fn damageEvent(self: *Mobs, mob: Mob, dealt: mob_state.Damage) void {
        self.happen(mob, .{ .damage = dealt });
    }

    /// LivingEntity.knockback. A direction too short to normalize turns random, from Math.random
    /// rather than the mob's random.
    pub fn knockback(self: *Mobs, mob: Mob, strength_in: f64, x_in: f64, z_in: f64) void {
        const strength = strength_in * (1.0 - self.traits(mob.entity.species).attribute(.knockback_resistance));
        if (strength <= 0) return;
        mob.entity.has_impulse = true;
        var x = x_in;
        var z = z_in;
        const random = self.seeds.random();
        while (x * x + z * z < @as(f64, @as(f32, 1.0e-5))) {
            x = (random.float(f64) - random.float(f64)) * 0.01;
            z = (random.float(f64) - random.float(f64)) * 0.01;
        }
        const direction = mth.normalize(.{ x, 0, z });
        const velocity = mob.motion.velocity;
        mob.motion.velocity = .{
            velocity[0] / 2.0 - direction[0] * strength,
            if (mob.motion.on_ground) @min(0.4, velocity[1] / 2.0 + strength) else velocity[1],
            velocity[2] / 2.0 - direction[2] * strength,
        };
    }

    /// LivingEntity.makeSound: at the mob's volume and voice pitch.
    pub fn makeSound(self: *Mobs, mob: Mob, sound: []const u8) void {
        const volume = self.traits(mob.entity.species).definition.sound_volume;
        const pitch = self.voicePitch(mob);
        self.playNamed(mob, sound, volume, pitch);
    }

    /// Animal.setInLove: ten seconds of hearts.
    pub fn setInLove(self: *Mobs, mob: Mob, cause: ?u128) !void {
        _ = try mob.put(.breeding, .{ .in_love = 600, .love_cause = cause });
        self.entityEvent(mob, 18);
    }

    /// AgeableMob.ageUp: a baby grows by seconds, and the growth fed to it is remembered.
    pub fn ageUp(self: *Mobs, mob: Mob, seconds: i32, forced: bool) !void {
        const before = mob.idle.age;
        var age = before + seconds * 20;
        if (age > 0) age = 0;
        const grown = age - before;
        self.setAge(mob, age);
        if (forced) {
            const ageing = mob.part(.ageing) orelse try mob.put(.ageing, .{});
            ageing.forced_age += grown;
            if (ageing.forced_age_timer == 0) ageing.forced_age_timer = 40;
        }
        if (mob.idle.age == 0) self.setAge(mob, if (mob.part(.ageing)) |ageing| ageing.forced_age else 0);
    }

    /// ExperienceOrb.award at the mob, as LivingEntity.dropExperience does.
    pub fn awardExperience(self: *Mobs, mob: Mob, amount: i32) !void {
        if (!self.deps.experience.canAward(amount)) return;
        try self.deps.experience.award(mob.motion.world, mob.motion.position, amount);
    }

    /// The level of an enchantment on what a player holds in the main hand.
    pub fn weaponLevel(self: *Mobs, slot: u32, enchantment: []const u8) !u32 {
        const held = (try self.deps.inventories.get(self.weaponSlot(slot))).stack orelse return 0;
        const pinned = try self.deps.items.acquire(held);
        defer pinned.release();
        return Enchantments.level(pinned.view, enchantment);
    }

    /// Where a player's main hand is in its inventory.
    fn weaponSlot(self: *Mobs, slot: u32) inventories.Slot {
        const player = &self.deps.players.records[slot];
        return .{ .owner = player.uuid, .index = 36 + @as(u16, self.deps.player_states.of(player).selected_slot) };
    }

    /// Entity.spawnAtLocation: an item where the mob stands, thrown up a little, its spread drawn
    /// from the level's random as ItemEntity is made.
    fn dropRequest(self: *Mobs, mob: Mob, stack: inventories.Stack) ItemEntities.Spawn {
        const dx = self.deps.levels.random.nextDouble() * 0.2 - 0.1;
        const dz = self.deps.levels.random.nextDouble() * 0.2 - 0.1;
        return .{ .world = mob.motion.world, .position = mob.motion.position, .velocity = .{ dx, 0.2, dz }, .stack = stack };
    }

    pub fn spawnItem(self: *Mobs, mob: Mob, stack: inventories.Stack) !void {
        var spawned: [1]entities.Id = undefined;
        try self.deps.dropped.createMany(&.{self.dropRequest(mob, stack)}, &spawned);
    }

    /// LivingEntity.dropFromLootTable: the species' table, knowing whether the mob burned, who
    /// killed it and with what, dropped where it died as Entity.spawnAtLocation drops items.
    pub fn dropLoot(self: *Mobs, mob: Mob, dealt: mob_state.Damage, by_player: bool) !void {
        const table = self.deps.loot.tables.get(self.traits(mob.entity.species).definition.loot_table) orelse return;
        self.loot_scratch.reset();
        var weapon: ?Items.Prepared = null;
        defer if (weapon) |pinned| pinned.release();
        if (dealt.attacker) |slot| {
            if ((try self.deps.inventories.get(self.weaponSlot(slot))).stack) |stack| weapon = try self.deps.items.acquire(stack);
        }
        var buffer: [loot.maximum_drops]loot.Drop = undefined;
        const context: loot.Context = .{
            .items = self.deps.items.deps.definitions,
            .location = .{ .world = mob.motion.world, .x = mob.motion.position[0], .y = mob.motion.position[1], .z = mob.motion.position[2] },
            .on_fire = mob.entity.fire_ticks > 0,
            .killed_by_player = by_player,
            .attacker_weapon = if (weapon) |pinned| pinned.view else null,
            .smelter = self.deps.loot.smelter,
            .enchantment_tags = .{ .context = self, .contains = enchantmentInTag },
            .entity_facts = self.factsOf(mob),
            .random = self.deps.levels.random,
            .scratch = &self.loot_scratch,
        };
        const drops = table.evaluate(&context, &buffer) catch |err| switch (err) {
            error.OutOfMemory, error.LootCapacity => return,
            else => return err,
        };
        if (drops.len == 0) return;
        var requests: [loot.maximum_drops]ItemEntities.Spawn = undefined;
        var spawned: [loot.maximum_drops]entities.Id = undefined;
        for (drops, requests[0..drops.len]) |drop, *request| {
            request.* = self.dropRequest(mob, .{ .item = try item_data.define(self.deps.inventories, drop.kind, drop.components), .count = @intCast(drop.count) });
        }
        try self.deps.dropped.createMany(requests[0..drops.len], spawned[0..drops.len]);
    }

    /// What a mob's loot tables' entity_properties may ask of it, as its species says.
    pub fn factsOf(self: *const Mobs, mob: Mob) ?loot.EntityFacts {
        const facts = self.traits(mob.entity.species).definition.hooks.facts orelse return null;
        return facts(mob);
    }

    fn enchantmentInTag(context: *const anyopaque, tag: []const u8, enchantment: []const u8) bool {
        const self: *const Mobs = @ptrCast(@alignCast(context));
        const registry = self.deps.enchantment_registry.client.get("minecraft:enchantment") orelse return false;
        const found = registry.tags.find(tag) orelse return false;
        const member = registry.id(enchantment) orelse return false;
        return registry.tags.contains(found, member);
    }

    /// Level.broadcastEntityEvent: a status byte every viewer gets.
    pub fn entityEvent(self: *Mobs, mob: Mob, event: u8) void {
        self.happen(mob, .{ .status = event });
    }

    /// LivingEntity.tickDeath: the body lies twenty ticks, then goes in a puff.
    pub fn tickDeath(self: *Mobs, mob: Mob) void {
        mob.living.death_time += 1;
        if (mob.living.death_time >= 20 and !mob.entity.removed) {
            self.entityEvent(mob, 60);
            mob.entity.removed = true;
        }
    }

    /// LivingEntity.getVoicePitch.
    pub fn voicePitch(_: *Mobs, mob: Mob) f32 {
        const spread = (mob.idle.random.nextFloat() - mob.idle.random.nextFloat()) * 0.2;
        return spread + (if (mob.baby()) @as(f32, 1.5) else 1.0);
    }

    /// Mob.playAmbientSound.
    pub fn ambientSound(self: *Mobs, mob: Mob) void {
        const definition = self.traits(mob.entity.species).definition;
        const pitch = self.voicePitch(mob);
        self.playNamed(mob, definition.sounds.ambient, definition.sound_volume, pitch);
    }

    /// AgeableMob.setAge: growing up or becoming a baby changes the size viewers see.
    pub fn setAge(self: *Mobs, mob: Mob, age: i32) void {
        const was_baby = mob.idle.age < 0;
        mob.idle.age = age;
        if (was_baby == (age < 0)) return;
        mob.entity.revision +%= 1;
        // A new size reaches new blocks and mobs, and others find it by its new box at once.
        const grown = living.box(self, mob);
        self.wake(mob.motion.world, grown.min, grown.max);
        if (self.inPool(mob) and mob.entity.placed) self.places.space.reshape(mob.entity.id, self.shapeOf(mob));
    }

    /// Whether a mob is one the plugin holds, and not a copy Debug checks run on.
    fn inPool(self: *const Mobs, mob: Mob) bool {
        const address = @intFromPtr(mob.entity);
        const memory = self.deps.entities.pool.memory;
        return address >= @intFromPtr(memory.ptr) and address < @intFromPtr(memory.ptr + memory.len);
    }

    /// Wakes the resting mobs within reach of a region, which then tick in full. A resting mob
    /// reads blocks up to two outside its box, and touches mobs inside it.
    pub fn wake(self: *Mobs, world: u32, low: [3]f64, high: [3]f64) void {
        const margin = 2.0;
        const reach: body.Box = .{ .min = .{ low[0] - margin, low[1] - margin, low[2] - margin }, .max = .{ high[0] + margin, high[1] + margin, high[2] + margin } };
        self.deps.collisions.eachOf(world, reach, body.no_slot, .living, self.kinds, .{ .context = self, .visit = rouseResting }) catch |err| {
            self.failure = err;
        };
    }

    fn rouseResting(context: *anyopaque, entry: entities.space.Entry, _: body.Box) anyerror!bool {
        const self: *Mobs = @ptrCast(@alignCast(context));
        const mob = try self.inSlot(entry.slot);
        if (mob.motion.resting) self.rouseMob(mob);
        return false;
    }

    /// Level.getEntitiesOfClass of the mob's own class: the others of its species whose boxes
    /// meet the box, the dying too, in the level's order.
    pub fn eachOfSpecies(self: *Mobs, mob: Mob, query: body.Box, visitor: EntityCollisions.Visitor) !void {
        const kind = self.traits(mob.entity.species).entity_type;
        try self.deps.collisions.eachOf(mob.motion.world, query, self.slotOf(mob.entity.id).?, .living, .of(&.{kind}), visitor);
    }

    /// The squared distance to the nearest player in the world who is not a spectator, as
    /// EntityGetter.getNearestPlayer with no range finds them: of the players the tick began with,
    /// who stand where they are until it ends.
    pub fn nearestPlayerDistanceSquared(self: *Mobs, world: u32, position: [3]f64) ?f64 {
        return self.context.audience.nearestSquared(world, position);
    }

    /// LivingEntity.pushEntities: what is pushable by the mob and in its box, in the order the
    /// level finds it, after the cramming check, each pushing back as LivingEntity.doPush has it.
    /// How many it found, each of which wakes, as resting mobs skip their own query.
    pub fn pushEntities(self: *Mobs, mob: Mob) !u32 {
        const own = living.box(self, mob);
        const slot = self.slotOf(mob.entity.id).?;
        const collisions = self.deps.collisions;
        var found: Found = .{ .entities = self.deps.entities };
        try collisions.each(mob.motion.world, own, slot, .pushable, found.visitor());
        if (found.all == 0) return 0;
        // The maxEntityCramming rule at its default: past 23, one tick in four, those that ride
        // nothing are counted, and past 23 of them it hurts. The hurt moves nothing.
        if (found.all > cramming - 1 and mob.idle.random.nextIntBounded(4) == 0 and found.free > cramming - 1) {
            _ = try self.hurt(mob, .{ .type = .cramming }, 6.0);
        }
        try found.pushAll(collisions, mob.motion.world, own, slot, .all, try mobPushable(self, slot));
        return found.all;
    }

    /// The maxEntityCramming rule at its default: past 23, one tick in four, those that ride
    /// nothing are counted, and past 23 of them it hurts.
    const cramming = 24;
    const player_kinds: entities.Kinds = .of(&.{Players.entityKind()});

    /// What LivingEntity.pushEntities finds: how many, how many ride nothing, and the first of
    /// them, which push from here as vanilla pushes from its list.
    const Found = struct {
        entities: *entities.Entities,
        all: u32 = 0,
        free: u32 = 0,
        near: [16]Near = undefined,

        const Near = struct { slot: u32, box: body.Box };

        fn visitor(found: *Found) EntityCollisions.Visitor {
            return .{ .context = found, .visit = visit };
        }

        fn visit(context: *anyopaque, entry: entities.space.Entry, box: body.Box) anyerror!bool {
            const found: *Found = @ptrCast(@alignCast(context));
            if (found.all < found.near.len) found.near[found.all] = .{ .slot = entry.slot, .box = box };
            found.all += 1;
            if (found.entities.vehicleOf(entry.slot) == null) found.free += 1;
            return false;
        }

        /// LivingEntity.doPush for each found. Past the first, which the list kept, a second query
        /// finds them all again in order, as the pushes before move nothing and wake no answer.
        fn pushAll(found: *const Found, collisions: *EntityCollisions, world: u32, query: body.Box, except: u32, within: entities.Kinds, own: ?body.Box) !void {
            if (found.all <= found.near.len) {
                for (found.near[0..found.all]) |kept| try collisions.push(kept.slot, kept.box, except, own);
                return;
            }
            var pushing: Pushing = .{ .collisions = collisions, .pusher = except, .own = own };
            try collisions.eachOf(world, query, except, .pushable, within, .{ .context = &pushing, .visit = Pushing.visit });
        }
    };

    /// LivingEntity.doPush: each found pushes back, Entity.push(the pusher), a mob or a player.
    const Pushing = struct {
        collisions: *EntityCollisions,
        pusher: u32,
        /// The pusher's own pushable box, null where it is not pushable, as on a ladder.
        own: ?body.Box,

        fn visit(context: *anyopaque, entry: entities.space.Entry, found: body.Box) anyerror!bool {
            const pushing: *Pushing = @ptrCast(@alignCast(context));
            try pushing.collisions.push(entry.slot, found, pushing.pusher, pushing.own);
            return false;
        }
    };

    /// Where a mob is now.
    fn mobPosition(context: *anyopaque, slot: u32) [3]f64 {
        const self: *Mobs = @ptrCast(@alignCast(context));
        return (self.inSlot(slot) catch unreachable).motion.position;
    }

    /// Entity.push(x, y, z) on a mob: its velocity changes, and replication sends it.
    fn mobNudge(context: *anyopaque, slot: u32, by: [2]f64) void {
        const self: *Mobs = @ptrCast(@alignCast(context));
        const mob = self.inSlot(slot) catch unreachable;
        mob.motion.velocity[0] += by[0];
        mob.motion.velocity[2] += by[1];
        mob.entity.has_impulse = true;
    }

    /// A mob something pushable met wakes.
    fn mobTouched(context: *anyopaque, slot: u32) void {
        const self: *Mobs = @ptrCast(@alignCast(context));
        self.rouseHeld(slot, self.inSlot(slot) catch unreachable);
    }

    /// Where a player is now.
    fn playerPosition(context: *anyopaque, slot: u32) [3]f64 {
        const self: *Mobs = @ptrCast(@alignCast(context));
        const player = &self.deps.players.records[Players.playerOfEntity(self.deps.entities.directory.entry(slot).id)];
        return .{ player.position.x, player.position.y, player.position.z };
    }

    /// LivingEntity.isPickable for a mob: any not removed, its box, which is what a query of the
    /// living finds too.
    fn mobPickable(context: *anyopaque, slot: u32) anyerror!?body.Box {
        const self: *Mobs = @ptrCast(@alignCast(context));
        const mob = try self.inSlot(slot);
        if (mob.entity.removed) return null;
        return living.box(self, mob);
    }

    /// LivingEntity.isPushable for a mob: alive and off climbables, its box.
    fn mobPushable(context: *anyopaque, slot: u32) anyerror!?body.Box {
        const self: *Mobs = @ptrCast(@alignCast(context));
        const mob = try self.inSlot(slot);
        if (mob.entity.removed or !mob.alive() or try living.onClimbable(self, mob)) return null;
        return living.box(self, mob);
    }

    /// Player.isPickable: in the world and no spectator, its box, as a query of the living finds
    /// it, which passes spectators by.
    fn playerPickable(context: *anyopaque, slot: u32) anyerror!?body.Box {
        const self: *Mobs = @ptrCast(@alignCast(context));
        const player = &self.deps.players.records[Players.playerOfEntity(self.deps.entities.directory.entry(slot).id)];
        if (!player.inWorld() or self.deps.player_states.of(player).gamemode == .spectator) return null;
        return playerBox(player);
    }

    /// LivingEntity.isPushable for a player: in the world, alive, no spectator, off climbables.
    fn playerPushable(context: *anyopaque, slot: u32) anyerror!?body.Box {
        const self: *Mobs = @ptrCast(@alignCast(context));
        const player = &self.deps.players.records[Players.playerOfEntity(self.deps.entities.directory.entry(slot).id)];
        if (!player.inWorld()) return null;
        const state = self.deps.player_states.of(player);
        if (state.gamemode == .spectator or state.health <= 0) return null;
        const around = self.level(player.world);
        if (try body.climbableAt(&around, .{ mth.floor(player.position.x), mth.floor(player.position.y), mth.floor(player.position.z) })) return null;
        return playerBox(player);
    }

    /// Wakes a resting mob, one the plugin holds or a copy Debug checks run on.
    pub fn rouseMob(self: *Mobs, mob: Mob) void {
        if (self.inPool(mob)) return self.rouseHeld(self.slotOf(mob.entity.id).?, mob);
        mob.motion.resting = false;
    }

    /// FarmBlock.turnToDirt.
    pub fn trampleFarmland(self: *Mobs, world: u32, position: [3]i32, _: u16) !void {
        try self.deps.world_blocks.set(world, &.{.{ .position = .{ .x = position[0], .y = position[1], .z = position[2] }, .state = self.dirt_state }}, .{});
    }

    /// Level.destroyBlock with drops, as a boat breaks a lily pad: the block's break effect, what
    /// its loot table drops with no tool, each as Block.popResource drops it from the level's
    /// random, then what fluid the block held, or air.
    pub fn breakBlock(self: *Mobs, world: u32, position: [3]i32) !void {
        const level_view = self.level(world);
        const state = try level_view.state(position[0], position[1], position[2]);
        const physics = game_data.physics.get(state);
        if (physics.air) return;
        self.effects.worldEvent(world, .{ .x = position[0], .y = position[1], .z = position[2] }, 2001, state);
        try self.deps.block_loot.dropResources(&.{.{ .world = world, .position = .{ .x = position[0], .y = position[1], .z = position[2] }, .state = state }});
        // FluidState.createLegacyBlock: a waterlogged block leaves its water.
        const left: u16 = if (physics.fluid == .water and physics.amount == 8 and !physics.falling) @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?) else self.air_state;
        try self.deps.world_blocks.set(world, &.{.{ .position = .{ .x = position[0], .y = position[1], .z = position[2] }, .state = left }}, .{});
    }

    // Saving.

    const encoded_size = 160;

    /// A mob's record as read back, before its species is found by its entity type.
    const Saved = struct { state: MobState, entity_type: u32 };

    /// The record format written, its first byte. The second is 0.
    const record_version = 3;

    fn encode(mob: *const MobState, entity_type: u32) [encoded_size]u8 {
        var bytes: [encoded_size]u8 = @splat(0);
        var writer = std.Io.Writer.fixed(&bytes);
        writer.writeByte(record_version) catch unreachable;
        writer.writeByte(0) catch unreachable;
        writer.writeInt(u128, mob.entity.uuid, .little) catch unreachable;
        writer.writeInt(u32, mob.motion.world, .little) catch unreachable;
        for (mob.motion.position ++ mob.motion.velocity) |value| writer.writeInt(u64, @bitCast(value), .little) catch unreachable;
        writer.writeInt(u32, @bitCast(mob.motion.yaw), .little) catch unreachable;
        writer.writeInt(u32, @bitCast(mob.motion.pitch), .little) catch unreachable;
        writer.writeInt(u64, @bitCast(mob.motion.fall_distance), .little) catch unreachable;
        writer.writeInt(i16, @intCast(std.math.clamp(mob.entity.fire_ticks, std.math.minInt(i16), std.math.maxInt(i16))), .little) catch unreachable;
        writer.writeInt(i16, @intCast(std.math.clamp(mob.living.air_supply, std.math.minInt(i16), std.math.maxInt(i16))), .little) catch unreachable;
        writer.writeByte(@intFromBool(mob.motion.on_ground)) catch unreachable;
        writer.writeInt(u32, @bitCast(mob.living.health), .little) catch unreachable;
        writer.writeInt(i16, @intCast(mob.living.hurt_time), .little) catch unreachable;
        writer.writeInt(i16, @intCast(mob.living.death_time), .little) catch unreachable;
        writer.writeInt(i32, mob.idle.age, .little) catch unreachable;
        const breeding = mob.rare.breeding orelse mob_state.Breeding{};
        writer.writeInt(i32, if (mob.rare.ageing) |ageing| ageing.forced_age else 0, .little) catch unreachable;
        writer.writeInt(i32, breeding.in_love, .little) catch unreachable;
        writer.writeInt(u128, breeding.love_cause orelse 0, .little) catch unreachable;
        writer.writeByte(@as(u8, @intFromBool(breeding.love_cause != null)) | @as(u8, @intFromBool(mob.control.persistence_required)) << 1 | @as(u8, @intFromBool(mob.control.left_handed)) << 2 | @as(u8, @intFromBool(mob.control.no_ai)) << 3 | @as(u8, @intFromBool(mob.rare.effects != null)) << 4) catch unreachable;
        writer.writeInt(u64, @bitCast(mob.living.follow_range_bonus), .little) catch unreachable;
        writer.writeByte(mob.kin.bytes[0]) catch unreachable;
        writer.writeInt(u64, mob.idle.random.state(), .little) catch unreachable;
        writer.writeAll(mob.kin.bytes[1..]) catch unreachable;
        writer.writeInt(u16, @intCast(entity_type), .little) catch unreachable;
        // From version 3, what it holds and whether it picks things up, and what surely drops:
        // the stacks themselves lie in the inventories.
        writer.writeByte(@as(u8, mob.gear.held()) | @as(u8, @intFromBool(mob.gear.can_pick_up_loot)) << 6) catch unreachable;
        writer.writeByte(mob.gear.guaranteed) catch unreachable;
        writer.writeByte(mob.gear.never_drops) catch unreachable;
        return bytes;
    }

    fn decode(entity: u64, bytes: []const u8) !Saved {
        if (bytes.len != encoded_size or bytes[0] != record_version) return error.CorruptMob;
        var reader = std.Io.Reader.fixed(bytes[1..]);
        if (try reader.takeByte() != 0) return error.CorruptMob;
        const uuid = try reader.takeInt(u128, .little);
        const world = try reader.takeInt(u32, .little);
        var vectors: [6]f64 = undefined;
        for (&vectors) |*value| value.* = @bitCast(try reader.takeInt(u64, .little));
        const yaw: f32 = @bitCast(try reader.takeInt(u32, .little));
        const pitch: f32 = @bitCast(try reader.takeInt(u32, .little));
        const fall_distance: f64 = @bitCast(try reader.takeInt(u64, .little));
        const fire_ticks = try reader.takeInt(i16, .little);
        const air_supply = try reader.takeInt(i16, .little);
        const on_ground = try reader.takeByte();
        const health: f32 = @bitCast(try reader.takeInt(u32, .little));
        const hurt_time = try reader.takeInt(i16, .little);
        const death_time = try reader.takeInt(i16, .little);
        const age = try reader.takeInt(i32, .little);
        const forced_age = try reader.takeInt(i32, .little);
        const in_love = try reader.takeInt(i32, .little);
        const love_cause = try reader.takeInt(u128, .little);
        const flags = try reader.takeByte();
        const follow_range_bonus: f64 = @bitCast(try reader.takeInt(u64, .little));
        var kin: mob_state.Kin = .{};
        kin.bytes[0] = try reader.takeByte();
        const random_state = try reader.takeInt(u64, .little);
        try reader.readSliceAll(kin.bytes[1..]);
        const stored_type = try reader.takeInt(u16, .little);
        const held = try reader.takeByte();
        const guaranteed = try reader.takeByte();
        const never_drops = try reader.takeByte();
        if (held >> 7 != 0 or guaranteed >> 6 != 0 or never_drops >> 6 != 0) return error.CorruptMob;
        const entity_type: u32 = stored_type;
        for (vectors) |value| if (!std.math.isFinite(value)) return error.CorruptMob;
        if (!std.math.isFinite(yaw) or !std.math.isFinite(pitch) or !std.math.isFinite(health) or on_ground > 1) return error.CorruptMob;
        const position: [3]f64 = vectors[0..3].*;
        return .{
            .entity_type = entity_type,
            .state = .{
                .entity = .{
                    .id = entity,
                    .uuid = uuid,
                    // Found by its entity type once read.
                    .species = undefined,
                    .fire_ticks = fire_ticks,
                },
                .idle = .{
                    .random = .restore(random_state),
                    .head_yaw = yaw,
                    .body_yaw = yaw,
                    .age = age,
                },
                .motion = .{
                    .world = world,
                    .position = position,
                    .old_position = position,
                    .velocity = vectors[3..6].*,
                    .yaw = yaw,
                    .pitch = pitch,
                    .old_yaw = yaw,
                    .old_pitch = pitch,
                    .fall_distance = fall_distance,
                    .on_ground = on_ground != 0,
                },
                .living = .{
                    .air_supply = air_supply,
                    .health = health,
                    .hurt_time = hurt_time,
                    .death_time = death_time,
                    .follow_range_bonus = follow_range_bonus,
                },
                .control = .{
                    .persistence_required = flags & 2 != 0,
                    .left_handed = flags & 4 != 0,
                    .no_ai = flags & 8 != 0,
                },
                .rare = .{
                    .ageing = if (forced_age != 0) .{ .forced_age = forced_age } else null,
                    // Read from their own row once found.
                    .effects = if (flags & 16 != 0) .{ .head = survival_effects.none, .look = 0 } else null,
                    .breeding = if (in_love != 0 or flags & 1 != 0) .{ .in_love = in_love, .love_cause = if (flags & 1 != 0) love_cause else null } else null,
                },
                .kin = kin,
                // The held slots, of a kind the inventories say once restored.
                .gear = .{ .kinds = gearMarks(@truncate(held)), .guaranteed = @truncate(guaranteed), .never_drops = @truncate(never_drops), .can_pick_up_loot = held & 0x40 != 0 },
            },
        };
    }

    /// A record read back as a mob of its species, which must be registered.
    fn restore(self: *Mobs, entity: u64, bytes: []const u8) !MobState {
        const saved = try decode(entity, bytes);
        var state = saved.state;
        state.entity.species = self.speciesOfType(saved.entity_type) orelse return error.UnknownSpecies;
        if (state.rare.effects != null) state.rare.effects = try self.loadEffects(state.entity.uuid);
        // What it holds, by kind, from the stacks the inventories keep for it.
        for (&state.gear.kinds, 0..) |*kind, at| {
            if (kind.* == 0) continue;
            const stack = (try self.deps.inventories.get(.{ .owner = state.entity.uuid, .index = @intCast(at) })).stack orelse return error.CorruptMob;
            kind.* = @intCast(try self.deps.items.kind(stack));
        }
        return state;
    }

    /// Held slots marked, their kinds to be read.
    fn gearMarks(held: u6) [6]u16 {
        var kinds: [6]u16 = @splat(0);
        for (&kinds, 0..) |*kind, at| {
            if (held & (@as(u6, 1) << @intCast(at)) != 0) kind.* = std.math.maxInt(u16);
        }
        return kinds;
    }

    /// Mobs are kept under the column each stood in when saved, so a column comes back with one
    /// scan: written as their column leaves memory and at checkpoints, read as it comes back.
    const record_prefix = 3;

    /// Where a mob's record lies in the store, once it has been saved, and what it said there
    /// but for its random state.
    const Stored = struct { column: entities.Column = .{ .world = 0, .x = 0, .z = 0 }, kept: bool = false, said: u64 = 0, effects_kept: bool = false };

    /// Where a record's random state lies. A mob rolls it nearly every tick, so a change of it
    /// alone writes nothing: vanilla keeps none, and after a restart the mob goes on from the one
    /// its last record held.
    const random_bytes = .{ 137, 145 };

    fn said(bytes: *const [encoded_size]u8) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(bytes[0..random_bytes[0]]);
        hash.update(bytes[random_bytes[1]..]);
        return hash.final();
    }

    /// A column came into memory: its mobs come back from the store. One whose column left a
    /// moment ago and is still going stays; a record left behind by a mob since gone elsewhere is
    /// passed over.
    fn loadColumns(self: *Mobs, columns: []const entities.Column) anyerror!void {
        try self.column_reads.load(self.table, record_prefix, columns, Mobs, self, loadColumn);
    }

    fn unloadColumns(self: *Mobs, columns: []const entities.Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column);
    }

    fn loadColumn(self: *Mobs, column: entities.Column, reader: *entities.durable.Prefetch(encoded_size).Reader) anyerror!void {
        var rows: [16]entities.durable.ColumnReader(encoded_size).Row = undefined;
        while (true) {
            const found = try reader.next(&rows);
            if (found.len == 0) return;
            for (found) |row| try self.loadRow(column, row.id, row.value);
        }
    }

    fn loadRow(self: *Mobs, column: entities.Column, entity: u64, value: []const u8) !void {
        if (self.slotOf(entity)) |index| {
            const mob = try self.inSlot(index);
            if (!mob.entity.unloaded) return;
            mob.entity.unloaded = false;
            mob.entity.removed = false;
            try self.locate(index);
            return;
        }
        const restored = try self.restore(entity, value);
        if (self.deps.worlds.get(restored.motion.world) == null) return error.CorruptMob;
        _ = try self.insert(restored);
        const record: *const [encoded_size]u8 = value[0..encoded_size];
        self.trackingOf(self.slotOf(entity).?).stored = .{ .column = column, .kept = true, .said = said(record), .effects_kept = restored.rare.effects != null };
    }

    /// A column left memory: its mobs are saved under it and go, told to their viewers as gone
    /// and let go once they are.
    fn unloadColumn(self: *Mobs, column: entities.Column) anyerror!void {
        var leaving: [64]u64 = undefined;
        while (true) {
            // Taken a run at a time, as each leaving changes the column.
            var count: usize = 0;
            var walk = self.places.space.entries(column, self.kinds);
            while (count < leaving.len) {
                const entry = walk.next() orelse break;
                leaving[count] = entry.id;
                count += 1;
            }
            if (count == 0) return;
            var batch: entities.durable.Batch(encoded_size) = .{ .table = self.table };
            for (leaving[0..count]) |entity| {
                const index = self.slotOf(entity) orelse return error.CorruptMob;
                const mob = try self.inSlot(index);
                self.trackingOf(index).idling = false;
                var state = mob.state();
                try self.save(&batch, index, &state);
                mob.entity.unloaded = true;
                mob.entity.removed = true;
                try self.locate(index);
            }
            try batch.flush();
        }
    }

    /// A mob's record put under the column it stands in, the one it left behind removed.
    fn save(self: *Mobs, batch: *entities.durable.Batch(encoded_size), index: u32, state: *const MobState) !void {
        try self.saveEffects(index, state);
        const here = entities.space.columnOf(state.motion.world, state.motion.position);
        const stored = &self.trackingOf(index).stored;
        const record = encode(state, self.traits(state.entity.species).entity_type);
        const now = said(&record);
        // Written already: only its random state moved on.
        if (stored.kept and std.meta.eql(stored.column, here) and stored.said == now) return;
        if (stored.kept and !std.meta.eql(stored.column, here)) try batch.delete(entities.durable.key(record_prefix, stored.column, state.entity.id));
        try batch.put(entities.durable.key(record_prefix, here, state.entity.id), &record);
        stored.* = .{ .column = here, .kept = true, .said = now };
    }

    /// A mob's effects are kept apart from its record, by its uuid, as long as it has any: they
    /// count down every tick, so they are written at every save.
    const effects_prefix = 4;

    fn effectsKey(uuid: u128) [17]u8 {
        var key: [17]u8 = undefined;
        key[0] = effects_prefix;
        std.mem.writeInt(u128, key[1..17], uuid, .big);
        return key;
    }

    fn saveEffects(self: *Mobs, index: u32, state: *const MobState) !void {
        const stored = &self.trackingOf(index).stored;
        const part = state.rare.effects orelse {
            if (stored.effects_kept) try self.forgetEffects(index);
            return;
        };
        const key = effectsKey(state.entity.uuid);
        try self.table.putBatch(&.{.{ .key = &key, .value = mob_effects.encodeRow(self, part, self.effect_row) }});
        stored.effects_kept = true;
    }

    fn forgetEffects(self: *Mobs, index: u32) !void {
        const stored = &self.trackingOf(index).stored;
        const key = effectsKey(self.rows.ref(index).field("entity").uuid);
        try self.table.putBatch(&.{.{ .key = &key, .value = null }});
        stored.effects_kept = false;
    }

    /// The effects a mob's record says it has, read back into the store.
    fn loadEffects(self: *Mobs, uuid: u128) !mob_state.Effects {
        const key = effectsKey(uuid);
        var length: [1]?usize = undefined;
        try self.table.getBatch(&.{.{ .key = &key, .destination = self.effect_row }}, &length);
        return mob_effects.decodeRow(self, self.effect_row[0..(length[0] orelse return error.CorruptMob)]);
    }

    /// A removed mob's record goes from the store, if it has one.
    fn forgetRecord(self: *Mobs, index: u32, entity: u64) !void {
        const stored = &self.trackingOf(index).stored;
        if (stored.effects_kept) try self.forgetEffects(index);
        if (!stored.kept) return;
        var batch: entities.durable.Batch(encoded_size) = .{ .table = self.table };
        try batch.delete(entities.durable.key(record_prefix, stored.column, entity));
        try batch.flush();
        stored.kept = false;
    }

    /// Saves every mob in memory, and removes the records of the removed whose viewers are not yet
    /// told. Those whose columns left were saved as they did.
    pub fn checkpoint(self: *Mobs, space: storage.Space) !void {
        errdefer space.fail();
        var batch: entities.durable.Batch(encoded_size) = .{ .table = self.table };
        for (0..self.active.count) |active_at| {
            const index = self.active.at(active_at);
            var current = try self.copyAt(@intCast(index));
            if (current.entity.removed) {
                if (current.entity.unloaded) continue;
                const stored = &self.trackingOf(index).stored;
                if (stored.kept) try batch.delete(entities.durable.key(record_prefix, stored.column, current.entity.id));
                stored.kept = false;
                continue;
            }
            try self.save(&batch, @intCast(index), &current);
        }
        try batch.flush();
    }

    /// A mob a world import brings, as vanilla saved it: what a record keeps of one, but its
    /// effects. Its held stacks go in the inventories under its uuid, a slot each by
    /// EquipmentSlot's ordinal, as the import puts them.
    pub const Imported = struct {
        entity: u64,
        entity_type: u32,
        uuid: u128,
        world: u32,
        position: [3]f64,
        velocity: [3]f64,
        yaw: f32,
        pitch: f32,
        fall_distance: f64,
        fire_ticks: i16,
        air_supply: i16,
        on_ground: bool,
        health: f32,
        hurt_time: i16,
        death_time: i16,
        age: i32,
        forced_age: i32,
        in_love: i32,
        love_cause: ?u128,
        persistence_required: bool,
        left_handed: bool,
        no_ai: bool,
        follow_range_bonus: f64,
        kin: mob_state.Kin,
        held: u6,
        guaranteed: u6,
        never_drops: u6,
        can_pick_up_loot: bool,
    };

    /// Imported mobs' records under the columns they stand in, as `save` writes them, each with
    /// an entity random of its own, as vanilla gives a mob it loads a new one.
    pub fn storeImported(table: records.Table, imported: []const Imported) !void {
        var batch: entities.durable.Batch(encoded_size) = .{ .table = table };
        for (imported) |mob| {
            const state = importedState(mob);
            const record = encode(&state, mob.entity_type);
            try batch.put(entities.durable.key(record_prefix, entities.space.columnOf(mob.world, mob.position), mob.entity), &record);
        }
        try batch.flush();
    }

    fn importedState(mob: Imported) MobState {
        assert(mob.entity_type <= std.math.maxInt(u16));
        const breeding: ?mob_state.Breeding = if (mob.in_love != 0 or mob.love_cause != null) .{ .in_love = mob.in_love, .love_cause = mob.love_cause } else null;
        var kinds: [6]u16 = @splat(0);
        for (&kinds, 0..) |*kind, at| {
            if (mob.held & (@as(u6, 1) << @intCast(at)) != 0) kind.* = std.math.maxInt(u16);
        }
        return .{
            .entity = .{ .id = mob.entity, .uuid = mob.uuid, .species = @fromBackingInt(0), .fire_ticks = mob.fire_ticks },
            .idle = .{ .random = entityRandom((Configuration{}).seed, mob.entity), .head_yaw = mob.yaw, .body_yaw = mob.yaw, .age = mob.age },
            .motion = .{
                .world = mob.world,
                .position = mob.position,
                .old_position = mob.position,
                .velocity = mob.velocity,
                .yaw = mob.yaw,
                .pitch = mob.pitch,
                .old_yaw = mob.yaw,
                .old_pitch = mob.pitch,
                .fall_distance = mob.fall_distance,
                .on_ground = mob.on_ground,
            },
            .living = .{
                .air_supply = mob.air_supply,
                .health = mob.health,
                .hurt_time = mob.hurt_time,
                .death_time = mob.death_time,
                .follow_range_bonus = mob.follow_range_bonus,
            },
            .control = .{ .persistence_required = mob.persistence_required, .left_handed = mob.left_handed, .no_ai = mob.no_ai },
            .rare = .{ .ageing = if (mob.forced_age != 0) .{ .forced_age = mob.forced_age } else null, .breeding = breeding },
            .kin = mob.kin,
            .gear = .{ .kinds = kinds, .guaranteed = mob.guaranteed, .never_drops = mob.never_drops, .can_pick_up_loot = mob.can_pick_up_loot },
        };
    }
};

test "imported mobs are recorded as saved ones are" {
    const sheep_type: u32 = @intCast(game_data.registry.entityId("minecraft:sheep").?);
    const imported: Mobs.Imported = .{
        .entity = 9,
        .entity_type = sheep_type,
        .uuid = 0xabcd,
        .world = 2,
        .position = .{ -3.5, 70, 12.25 },
        .velocity = .{ 0, -0.0784, 0 },
        .yaw = -45,
        .pitch = 10,
        .fall_distance = 0.5,
        .fire_ticks = -1,
        .air_supply = 300,
        .on_ground = true,
        .health = 6,
        .hurt_time = 0,
        .death_time = 0,
        .age = -1200,
        .forced_age = 60,
        .in_love = 0,
        .love_cause = null,
        .persistence_required = true,
        .left_handed = true,
        .no_ai = false,
        .follow_range_bonus = 0.03,
        .kin = .{ .bytes = .{ 0x14, 0, 0, 0 } },
        .held = 0b100001,
        .guaranteed = 0b000001,
        .never_drops = 0b100000,
        .can_pick_up_loot = true,
    };
    const bytes = Mobs.encode(&Mobs.importedState(imported), sheep_type);
    const saved = try Mobs.decode(9, &bytes);
    try std.testing.expectEqual(sheep_type, saved.entity_type);
    try std.testing.expectEqual(@as(u128, 0xabcd), saved.state.entity.uuid);
    try std.testing.expectEqual(imported.position, saved.state.motion.position);
    try std.testing.expectEqual(@as(i32, -1200), saved.state.idle.age);
    try std.testing.expectEqual(@as(i32, 60), saved.state.rare.ageing.?.forced_age);
    try std.testing.expect(saved.state.rare.breeding == null);
    try std.testing.expect(saved.state.control.persistence_required and saved.state.control.left_handed);
    try std.testing.expectEqual(imported.kin, saved.state.kin);
    try std.testing.expectEqual(@as(u6, 0b100001), saved.state.gear.held());
    try std.testing.expectEqual(@as(u6, 0b100000), saved.state.gear.never_drops);
    try std.testing.expect(saved.state.gear.can_pick_up_loot);
    // Each gets a random of its own, by its entity id.
    try std.testing.expectEqual(Mobs.entityRandom((Mobs.Configuration{}).seed, 9).state(), saved.state.idle.random.state());
}

test "mob records round trip" {
    var random = JavaRandom.init(7);
    const original: MobState = .{
        .idle = .{ .random = random, .age = -100 },
        .motion = .{
            .world = 1,
            .position = .{ 1.5, 64, -3.25 },
            .old_position = .{ 1.5, 64, -3.25 },
            .velocity = .{ 0, -0.0784, 0 },
            .yaw = 90,
        },
        .entity = .{
            .id = 5,
            .uuid = 0x1234,
            .species = @fromBackingInt(@intCast(0)),
        },
        .living = .{
            .health = 7.5,
        },
        .rare = .{ .breeding = .{ .in_love = 30, .love_cause = 99 }, .effects = .{ .head = survival_effects.none, .look = 1 } },
        .kin = .{ .bytes = .{ 2, 0x13, 0, 7 } },
    };
    _ = random.nextInt();
    const sheep_type: u32 = @intCast(game_data.registry.entityId("minecraft:sheep").?);
    var bytes = Mobs.encode(&original, sheep_type);
    const saved = try Mobs.decode(5, &bytes);
    try std.testing.expectEqual(sheep_type, saved.entity_type);
    try std.testing.expectEqual(original.kin, saved.state.kin);
    // A record of another format is refused.
    bytes[0] = 1;
    try std.testing.expectError(error.CorruptMob, Mobs.decode(5, &bytes));
    const decoded = saved.state;
    try std.testing.expectEqual(original.motion.position, decoded.motion.position);
    try std.testing.expectEqual(original.living.health, decoded.living.health);
    try std.testing.expectEqual(original.rare.breeding.?.love_cause, decoded.rare.breeding.?.love_cause);
    try std.testing.expectEqual(original.idle.random.state(), decoded.idle.random.state());
    // Effects are only marked in the record: their own row holds them.
    try std.testing.expect(decoded.rare.effects != null);
    var plain = original;
    plain.rare.effects = null;
    try std.testing.expect((try Mobs.decode(5, &Mobs.encode(&plain, sheep_type))).state.rare.effects == null);
}

test "mobs draw UUIDs of their own across restarts" {
    // Each start used to draw the same first UUIDs from a fixed seed; ids never repeat.
    var seen: [256]u128 = undefined;
    for (&seen, 0..) |*uuid, entity| {
        var random = Mobs.entityRandom(0x6d6f6273, 12000 + entity);
        uuid.* = Mobs.randomUuid(&random);
    }
    std.sort.pdq(u128, &seen, {}, std.sort.asc(u128));
    for (seen[1..], seen[0 .. seen.len - 1]) |uuid, previous| try std.testing.expect(uuid != previous);
}

fn mth_floor(value: f64) i32 {
    return @intFromFloat(@floor(value));
}

/// What the mobs keep of each mob beside its state: whether it idles and the look an idle
/// tick keeps, whether its column ticks, and where its record lies in the store.
const Tracking = struct {
    idling: bool = false,
    /// The mob's species, which an idle tick reads beside the rest here.
    species: Species = undefined,
    gaze_yaw: f32 = 0,
    /// Began idling since replication last sent the mob in full, which it does once to catch
    /// anything that changed on the way in; then it sends on the ticks the phase says.
    fresh: bool = false,
    send_phase: u8 = 0,
    column: ColumnTicks = .{},
    /// The domains revision as of which its column did not tick, so it waits unread.
    dormant_revision: u64 = std.math.maxInt(u64),
    stored: Mobs.Stored = .{},
};

/// A row of the mobs' table: each group of a mob's state a column, and what the mobs keep beside.
const Row = struct {
    idle: mob_state.Idle,
    motion: mob_state.Motion,
    entity: mob_state.EntityPart,
    living: mob_state.Living,
    control: mob_state.Control,
    goals: mob_state.Goals,
    combat: mob_state.Combat,
    gear: mob_state.Gear,
    navigation: mob_state.Navigation,
    kin: mob_state.Kin,
    tracking: Tracking,
    /// The link to the mob's rare parts in `extras`, or none.
    extras: u32,
};
pub const Table = entities.KindTable(Row);

const ColumnTicks = struct { revision: u64 = std.math.maxInt(u64), world: u32 = 0, chunk: [2]i32 = .{ 0, 0 }, ticks: bool = false };

const WorldView = struct { world: u32, level: body.Level, ultrawarm: bool, fixed_time: bool, ambient_light: f32 };

/// The chunk column a position is in.
pub fn chunkOf(position: [3]f64) [2]i32 {
    return .{ @divFloor(mth_floor(position[0]), 16), @divFloor(mth_floor(position[2]), 16) };
}

/// Nodes one path search may make. A cow visits at most 285 and makes a few per visit.
const search_nodes = 16384;
/// Nodes one path may hold: the most a search can visit, plus its start.
const path_capacity = 320;

/// A player's box, standing or sneaking, as its pose makes it.
pub const playerBox = body.playerBox;

test "a mob record changed in its random state alone says the same, in anything else not" {
    var state: MobState = .{
        .idle = .{ .random = JavaRandom.init(7), .age = -100 },
        .motion = .{ .world = 1, .position = .{ 1.5, 64, -3.25 }, .old_position = .{ 1.5, 64, -3.25 }, .velocity = .{ 0, -0.0784, 0 }, .yaw = 90 },
        .entity = .{ .id = 5, .uuid = 0x1234, .species = @fromBackingInt(@intCast(0)) },
        .living = .{ .health = 7.5 },
    };
    const before = Mobs.encode(&state, 3);
    _ = state.idle.random.nextInt();
    const rolled = Mobs.encode(&state, 3);
    // Only the random state's bytes differ, and they do.
    var differ = false;
    for (before, rolled, 0..) |a, b, at| if (a != b) {
        try std.testing.expect(at >= Mobs.random_bytes[0] and at < Mobs.random_bytes[1]);
        differ = true;
    };
    try std.testing.expect(differ);
    try std.testing.expectEqual(Mobs.said(&before), Mobs.said(&rolled));
    state.living.health = 7;
    const hurt = Mobs.encode(&state, 3);
    try std.testing.expect(Mobs.said(&hurt) != Mobs.said(&rolled));
    state.living.health = 7.5;
    state.idle.age += 1;
    const older = Mobs.encode(&state, 3);
    try std.testing.expect(Mobs.said(&older) != Mobs.said(&rolled));
}
