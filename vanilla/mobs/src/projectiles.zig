//! Arrows and thrown tridents, as AbstractArrow and ThrownTrident tick: they fall and slow, hit
//! the first block or living thing in their path, stick where they land, and are picked up.
//!
//! Projectiles live on disk, as chunks and entities do, through a records cache of a size set at
//! startup: however many there are, none is dropped; more make the tick slower. A tick streams
//! the flying ones through the cache in tick-list order, which is entity id order, in batches of
//! records that, made together, lie together. Stuck ones are not read at all while their block
//! stands: they come due by time, wake on edits, and are found by block for pickups.
//!
//! A flying projectile traces one ray through block collision shapes a tick, the batch's rays in
//! section order so they share reads, and tests only the living things under its swept box.

const std = @import("std");
const bit_sets = @import("lightning_rod").system.bit_sets;
const IndexSet = @import("lightning_rod").system.IndexSet;
const builtin = @import("builtin");
const chunks = @import("chunks");
const Batch = @import("world_blocks").Batch;
const sessions = @import("sessions");
const entities = @import("entities");
const records = @import("records");
const metrics = @import("metrics");
const storage = @import("storage");
const game_data = @import("game_data");
const inventories = @import("inventories");
const Worlds = @import("worlds").Worlds;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const Items = @import("vanilla_items").items.Items;
const item_data = @import("vanilla_items").item_data;
const attack_effects = @import("vanilla_items").attack_effects;
const enchantment_effects = @import("vanilla_items").enchantment_effects;
const EnchantmentRegistry = @import("vanilla_items").enchantment_registry.EnchantmentRegistry;
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const PlayerDamage = @import("vanilla_survival").player_damage.PlayerDamage;
const clip = @import("vanilla_bodies").clip;
const Levels = @import("vanilla_bodies").levels.Levels;
const world_effects = @import("vanilla_blocks").world_effects;
const explosions_module = @import("vanilla_blocks").explosions;
const entity_effects = @import("vanilla_world").entity_effects;
const body = @import("vanilla_bodies").body;
const mth = @import("vanilla_bodies").mth;
const block_effects = @import("vanilla_bodies").block_effects;
const JavaRandom = @import("vanilla_bodies").java_random.JavaRandom;
const living = @import("living.zig");
const boat_module = @import("boat.zig");
const Mobs = @import("mobs.zig").Mobs;
const Tnt = @import("tnt.zig").Tnt;
const FireStarters = @import("vanilla_blocks").fire_starters.FireStarters;
const playerBox = @import("mobs.zig").playerBox;
const Domains = @import("domains").domains.Domains;
const DomainColumn = @import("domains").domains.Column;
/// Columns by world, then x and z, each flipped to sort as unsigned, to a tick.
const ColumnTicks = @import("lightning_rod").system.Sorted(entities.pool.Pages, u128, u64);

fn columnKey(column: DomainColumn) u128 {
    return @as(u128, column.world) << 64 | @as(u128, @as(u32, @bitCast(column.x)) ^ 0x8000_0000) << 32 | (@as(u32, @bitCast(column.z)) ^ 0x8000_0000);
}

fn columnOfKey(key: u128) DomainColumn {
    return .{ .world = @truncate(key >> 64), .x = @bitCast(@as(u32, @truncate(key >> 32)) ^ 0x8000_0000), .z = @bitCast(@as(u32, @truncate(key)) ^ 0x8000_0000) };
}
const Mob = @import("mob.zig").Mob;
/// AbstractArrow's entity data: its flags, how many it pierces, whether it is stuck, and a
/// trident's loyalty and glint.
pub const Data = struct {
    critical: bool,
    /// Entity.isOnFire, which clients show.
    burning: bool = false,
    pierce: u8,
    in_ground: bool,
    trident: ?struct { loyalty: u8, foil: bool } = null,
};
const store = @import("projectile_store.zig");
const Tracking = @import("replication").tracking.Tracking;

const assert = std.debug.assert;
const registry = game_data.registry;

comptime {
    // Records are the projectile's bytes as they lie in memory.
    assert(builtin.cpu.arch.endian() == .little);
}

pub const Kind = enum(u8) { arrow, spectral_arrow, trident };
pub const Pickup = enum(u8) { disallowed, allowed, creative_only };
pub const HitSound = enum(u8) { arrow, crossbow };

/// What a shot puts in the world.
/// Who shot or threw a projectile: a player by its slot, or a mob by its id.
pub const Owner = union(enum) { player: usize, mob: u64 };

pub const Launch = struct {
    kind: Kind,
    world: u32,
    position: [3]f64,
    velocity: [3]f64,
    owner: Owner,
    /// AbstractArrow.baseDamage, which a mob's shot draws.
    base_damage: f64 = 2.0,
    /// What a pickup gives back.
    stack: inventories.Stack,
    /// The weapon it was shot from, whose enchantments shape its hit, as AbstractArrow keeps a
    /// copy of it.
    weapon: ?inventories.Stack = null,
    critical: bool = false,
    pierce: u8 = 0,
    pickup: Pickup = .allowed,
    /// Ticks alight, as Flame sets it.
    fire_ticks: i32 = 0,
    loyalty: u8 = 0,
    foil: bool = false,
    /// The hit sound, which crossbows change.
    hit_sound: HitSound = .arrow,
};

/// How a record holds a projectile's times, out of memory.
const KeptAs = enum(u8) {
    /// Through the tick it left memory on.
    unloaded = 1,
    /// Through the end of the run whose checkpoint kept it, as it stayed in memory to then.
    resident = 2,
};

/// A projectile as its record holds it. Its pickup stack and weapon are in inventory slots of its
/// own, 0 and 1, which keep their items defined.
const Projectile = extern struct {
    uuid: u128,
    position: [3]f64,
    velocity: [3]f64,
    pierced: [6]u64 = @splat(0),
    landed_at: u64 = 0,
    despawn_at: u64 = 0,
    /// The tick it was launched on, which its age counts from.
    born_at: u64,
    /// Asleep: the tick it fell asleep on, and the tick it wakes on, its state being the one it
    /// wakes in. Awake, `wake_at` is the tick it may next try to sleep.
    slept_at: u64 = 0,
    wake_at: u64 = 0,
    /// Asleep, where it fell asleep, for waking early.
    start_position: [3]f64 = @splat(0),
    start_velocity: [3]f64 = @splat(0),
    start_yaw: f32 = 0,
    start_pitch: f32 = 0,
    id: u64,
    world: u32,
    owner: u32,
    owner_generation: u32,
    yaw: f32 = 0,
    pitch: f32 = 0,
    fire_ticks: i32,
    life: i32 = 0,
    in_ground_time: i32 = 0,
    stuck: [3]i32 = .{ 0, 0, 0 },
    stuck_state: u16 = 0,
    kind: Kind,
    pickup: Pickup,
    hit_sound: HitSound,
    pierce: u8,
    pierced_count: u8 = 0,
    loyalty: u8,
    shake: u8 = 0,
    critical: bool,
    foil: bool,
    has_weapon: bool,
    in_ground: bool = false,
    in_water: bool = false,
    /// Set by a chunk edit: the block it is stuck in may have gone.
    loose: bool = false,
    left_owner: bool = false,
    dealt_damage: bool = false,
    returning: bool = false,
    removed: bool = false,
    /// Whether viewers must be told of a change of motion or state this tick.
    impulse: bool = true,
    data_changed: bool = true,
    /// A stuck arrow leaves the tick: nothing about it changes until its block does, its time is
    /// up, or a player takes it.
    parked: bool = false,
    /// A flying one left alone until it wakes: nothing near its path could change it, so its
    /// ticks are worked out when it wakes, as they would have gone.
    asleep: bool = false,
    /// Asleep through its update tick too: it wakes only to send the update, its state already
    /// past that tick.
    synced: bool = false,
    start_shake: u8 = 0,
    /// It has a sleeping entry instead of a ticking one: asleep, or woken this tick.
    marked: bool = false,
    /// The mob that shot it, by id, where a mob did: zero for a player's.
    owner_mob: u64 = 0,
    /// AbstractArrow.baseDamage.
    base_damage: f64 = 2.0,
    /// The tick its times hold through while it is out of memory, and what says so: it left
    /// memory then, or a checkpoint kept it while in memory, through the end of the run that
    /// began at `saved_run`. Out of memory nothing ticks it, so it comes back that far behind.
    saved_at: u64 = 0,
    saved_run: u64 = 0,
    kept_as: KeptAs = .unloaded,

    /// Back to where it fell asleep.
    fn restart(self: *Projectile) void {
        self.position = self.start_position;
        self.velocity = self.start_velocity;
        self.yaw = self.start_yaw;
        self.pitch = self.start_pitch;
        self.shake = self.start_shake;
    }

    /// Without what sleeping keeps, which a projectile that never sleeps does not have.
    fn forgetSleep(self: *Projectile) void {
        self.asleep = false;
        self.synced = false;
        self.marked = false;
        self.slept_at = 0;
        self.wake_at = 0;
        self.start_position = @splat(0);
        self.start_velocity = @splat(0);
        self.start_yaw = 0;
        self.start_pitch = 0;
        self.start_shake = 0;
    }

    /// Its times moved on by `ticks` it stood still for out of memory: as old, and as long to
    /// wait, as it was, its sleep as far along. Zero is a time it never had.
    fn standStill(self: *Projectile, ticks: u64) void {
        if (ticks == 0) return;
        self.born_at += ticks;
        inline for (.{ "landed_at", "despawn_at", "slept_at", "wake_at" }) |name| {
            if (@field(self, name) != 0) @field(self, name) += ticks;
        }
    }
};

/// A record in hand for a batch: the projectile where memory keeps it, edited in place, and
/// whether it was in the ground when taken, which says what entries it has.
const Held = struct {
    projectile: *Projectile,
    /// Its whole record: the projectile, then `Stored`.
    bytes: []align(16) u8,
    /// Its directory slot, which tracking knows it by.
    slot: u32,
    was_in_ground: bool,
    was_parked: bool,
    was_marked: bool = false,
    /// Woken only to send its update: nothing else happens to it this tick.
    quick: bool = false,
    /// Taking its turn in the tick order, so awake there, whatever it was.
    walked: bool = false,
    /// Its path this tick passes near a block that may act on it: Entity.applyEffectsFromBlocks
    /// reads them, and a path that passes none is not walked for them.
    affected: bool = false,
};

/// A moving projectile of a batch by the section it is in.
const Order = struct {
    index: u32,
    key: u64,

    fn before(_: void, a: Order, b: Order) bool {
        return a.key < b.key;
    }
};

/// A change to an entry of the index.
const IndexOp = struct {
    key: store.Key,
    mark: bool,
};

/// What the store holds of a projectile, after its record in memory: the column it was
/// last saved under, and whether it changed since.
const Stored = extern struct {
    world: u32 = 0,
    x: i32 = 0,
    z: i32 = 0,
    stored: bool = false,
    dirty: bool = false,

    fn column(self: Stored) entities.space.Column {
        return .{ .world = self.world, .x = self.x, .z = self.z };
    }
};

/// A saved projectile to delete at the checkpoint.
const Gone = struct { column: entities.space.Column, id: u64 };

/// Where a player stood, by its connection, and its game mode, which decides what it may pick up.
const Seen = struct { generation: u32 = 0, world: u32 = 0, position: [3]f64 = @splat(0), stage: u8 = 0, gamemode: i8 = 0 };

pub const Projectiles = struct {
    pub const id = "minecraft:projectiles";
    pub const Configuration = struct {
        /// Sections whose blocks of 4x4x4 are known to hold, or not, what affects projectiles: a
        /// power of two. Forgetting one only means looking at it again.
        space_sections: usize = 4096,
        /// Projectiles that may sleep at once; past it they stay awake.
        claims: usize = 65536,
        /// Whether flying projectiles with nothing near their path sleep. Off, every one ticks
        /// every tick, which is what sleeping must match.
        sleep: bool = true,
        seed: u64 = 0x6172726f77,
    };
    pub const Dependencies = struct {
        players: *Players,
        levels: *Levels,
        player_states: *PlayerStates,
        world_border: *WorldBorder,
        mobs: *Mobs,
        worlds: *Worlds,
        chunks: *chunks.Chunks,
        entities: *entities.Entities,
        inventories: *inventories.Inventories,
        items: *Items,
        menus: *PlayerInventory,
        damage: *PlayerDamage,
        enchantments: *EnchantmentRegistry,
        client: *ClientRegistries,
        record_workspaces: *records.Workspaces,
        metrics: *metrics.Registry,
        storage: storage.Space,
        domains: *Domains,
        explosions: *explosions_module.Explosions,
        tnt: *Tnt,
        fire_starters: *FireStarters,
    };
    /// ServerEntity's update interval for arrows.
    pub const update_interval = 20;
    const half_width = 0.25;
    const height = 0.5;
    /// The chunk reads one tick of projectiles shares: a ray's eight cells at most.
    const window_sections = 8;
    /// Records a batch holds, a whole number of scan batches.
    const batch_max = store.Pass.batch;
    // How records lie in memory: a projectile, then `Stored`.
    comptime {
        assert(@sizeOf(Projectile) % @alignOf(u64) == 0 and @alignOf(Projectile) <= 16);
    }
    /// Entry changes a batch's projectiles make: as they land, fly again, sleep or go, five at
    /// most each.
    const ops_per_batch = batch_max * 5 + 1;
    /// Changes a pass holds back across its batches, so a pass sees the index as it began.
    const ops_max = ops_per_batch * 64;
    /// Index entries one projectile has at most: flying or asleep or parked, stuck, due or
    /// frozen, woken; and a removal.
    const keys_per_projectile = 5;
    /// Store prefixes: a projectile under its column, and a frozen column with its tick.
    const record_prefix = 0x30;
    const frozen_prefix = 0x31;
    /// Each run's span, under the tick it began at, holding the tick of its last checkpoint.
    const run_prefix = 0x32;
    /// Counters of stuck projectiles by hashed cell.
    const cell_count = 1 << 16;

    /// A projectile as memory keeps it: its record, then `Stored`.
    const Record = struct { bytes: [record_max]u8 align(16) };
    const record_max = std.mem.alignForward(usize, @sizeOf(Projectile) + @sizeOf(Stored), 16);

    deps: Dependencies,
    /// Every projectile. Read and written as copies, but for the batch in hand.
    records: Records,
    index: store.Index,
    /// The one tick order every entity of every kind keeps a place in, and the kinds that are
    /// projectiles.
    tick_order: *entities.Order,
    kinds: entities.Kinds,
    /// Columns that stopped ticking with stuck arrows in them, and the tick they stopped on, as
    /// many as there are, in the entities' pages.
    frozen_columns: ColumnTicks,
    /// Whether every projectile kept was brought in at once, where nothing follows the loaded domain.
    frozen_changed: bool = false,
    /// The runs before this one, oldest first, and the tick this one began at.
    runs: entities.durable.Runs,
    run_start: u64 = 0,
    /// Projectiles changed since the checkpoint, some since gone; and saved ones gone.
    dirty: []u64,
    dirty_count: usize = 0,
    gone: []Gone,
    gone_count: usize = 0,
    /// Ids for a pass over every projectile in id order.
    id_scratch: []u64,
    /// The columns a restart brings back, at most as many as the loaded domain holds.
    restart_columns: []entities.Column,
    restart_count: usize = 0,
    table: records.Table,
    /// Columns read from the store a run at a time, as they come into memory.
    column_reads: *entities.durable.Prefetch(@sizeOf(Projectile)) = undefined,
    /// A projectile as memory keeps it, `Stored` past it.
    record_bytes: usize,
    /// How many projectiles there are, how many fly, and how many wakings are owed.
    count: u64 = 0,
    ticking: u64 = 0,
    woken: u64 = 0,
    /// Projectiles explosions have pushed, all told.
    pushed: u64 = 0,
    /// Hits on primed TNT, which they bounce off.
    tnt_hits: u64 = 0,
    /// Stuck projectiles by the cell they are in, hashed: a cell whose count is zero holds none,
    /// so pickups and edits look only where something is stuck. A count at its most stays there.
    cells: []u16,
    /// Ticks since the world began, which despawns count by; kept across restarts.
    now: u64 = 0,
    /// A failure in a chunk edit observer, raised at the next tick.
    failure: ?anyerror = null,
    /// Changes to entries that are only keys, waiting for the end of their batch.
    ops: []IndexOp,
    op_count: usize = 0,
    /// Within a pass whose keys its batches do not read back, changes wait for its end.
    holding_index: bool = false,
    /// Whether this tick has projectiles to see to, as found before entities tick.
    active: bool = false,
    /// Who sees projectiles, set by ProjectileReplication.
    tracking: ?*Tracking = null,
    tracker: Tracking.TrackerId = 0,
    sleeping: usize = 0,
    sleep: bool,
    /// Room for the states a sleeper plans.
    plan_states: [update_interval + 1]Motion = undefined,
    plan_scratch: PlanScratch = undefined,
    /// The bodies near a path being weighed for sleep; kept here, as safety fills a fresh one
    /// every time.
    near_bodies: NearBodies = .{},
    /// Sleepers something came near since the last tick, to wake before the flying. With more
    /// than fit, every sleeper wakes.
    rousing: []u32,
    rousing_count: usize = 0,
    rouse_all: bool = false,
    /// Sleepers waking this tick, by slot, for the flying to take among the others: a slot freed
    /// since wakes nothing.
    waking: []u32,
    waking_count: usize = 0,
    /// The batch in hand.
    held: []Held,
    held_count: usize = 0,
    /// Those of the batch settled already.
    held_settled: usize = 0,
    order: []Order,
    traces: []?Traced,
    /// The motion each projectile of the batch began its tick with, which its move goes by.
    motions: [][3]f64,
    row_words: usize,
    /// Where each player was last tick, to tell who moved.
    seen: []Seen,
    moved: std.DynamicBitSetUnmanaged,
    /// The last tick an arrow landed: until it stops shaking, everyone looks for pickups.
    landed_at: u64 = 0,
    effects: world_effects.Effects,
    random: std.Random.DefaultPrng,
    scratch: std.heap.FixedBufferAllocator,
    /// Block effects work in it.
    effects_work: block_effects.Scratch = .{},
    /// Entity.random, which block effects draw from: one for all projectiles, as the rest of
    /// their draws are.
    effects_random: JavaRandom = .init(0x70726f6a),
    entity_types: [3]u32,
    player_type: u32,
    tnt_type: u32,
    /// States an arrow counts as in water in.
    watery: std.DynamicBitSetUnmanaged,
    /// Per block state, bit `affecting`: whether a projectile in or through it can be changed by
    /// it. Space without any is crossed without reading its blocks.
    affecting_states: []u8,
    /// The states of the section occupancy reads.
    section_states: [4096]u16 = undefined,
    /// Which blocks of 4x4x4 of sections read lately hold such states.
    space: chunks.occupancy.Table,
    air_state: u16,
    /// The height of the world last asked about this tick, as definitions change only between
    /// ticks.
    height_world: ?u32 = null,
    world_height: Height = .{ .minimum = 0, .maximum = 0 },
    /// For replication, by slot: projectiles whose data changed or that were pushed since it
    /// last looked, and those pushed; and the pickups players made this tick.
    replicated: IndexSet,
    impulses: IndexSet,
    /// Those whose path this tick met a mob or a player, grown as findTarget sweeps it: a client
    /// steps it against its own copy of them, which lags, so it may hit what the server missed or
    /// miss what it hit. Once it meets none, what clients have of it is put right.
    uncertain: IndexSet,
    /// The projectile ticking met one so far this tick.
    met_body: bool = false,
    pickups: []Taken,
    pickup_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, _: std.Io, configuration: Configuration, deps: Dependencies) !*Projectiles {
        const self = try allocate(allocator, configuration, deps);
        try self.recover();
        return self;
    }

    /// Everything but what the world kept.
    pub fn allocate(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Projectiles {
        const self = try allocator.create(Projectiles);
        const row_words = (deps.players.records.len + 63) / 64;
        const record_bytes = @sizeOf(Projectile);
        const players = deps.players.records.len;
        const cells = try allocator.alloc(u16, cell_count);
        @memset(cells, 0);
        const bound = deps.entities.directory.capacity();
        self.* = .{
            .deps = deps,
            .records = try .init(allocator, deps.entities),
            .index = try store.Index.init(allocator, &deps.entities.pool),
            .frozen_columns = try .init(allocator, &deps.entities.pool),
            .tick_order = &deps.entities.places.order,
            .kinds = .{},
            .dirty = try allocator.alloc(u64, bound),
            .gone = try allocator.alloc(Gone, bound),
            .id_scratch = try allocator.alloc(u64, bound),
            .restart_columns = try allocator.alloc(entities.Column, deps.domains.view.capacity()),
            .runs = try .init(allocator, records.Table.init(deps.storage, deps.record_workspaces.resources), run_prefix, entities.durable.Runs.room),
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .record_bytes = record_bytes,
            .cells = cells,
            .ops = try allocator.alloc(IndexOp, ops_max),
            .held = try allocator.alloc(Held, batch_max),
            .sleep = configuration.sleep,
            .rousing = try allocator.alloc(u32, rousing_max),
            .waking = try allocator.alloc(u32, configuration.claims),
            .order = try allocator.alloc(Order, batch_max),
            .traces = try allocator.alloc(?Traced, batch_max),
            .motions = try allocator.alloc([3]f64, batch_max),
            .row_words = row_words,
            .seen = try allocator.alloc(Seen, players),
            .moved = try .initEmpty(allocator, players),
            .effects = try .init(allocator, deps.players),
            .random = .init(configuration.seed),
            .scratch = .init(try allocator.alloc(u8, 16 * 1024)),
            .entity_types = .{ try entityType("minecraft:arrow"), try entityType("minecraft:spectral_arrow"), try entityType("minecraft:trident") },
            .player_type = try entityType("minecraft:player"),
            .tnt_type = try entityType("minecraft:tnt"),
            .watery = try wetStates(allocator),
            .affecting_states = try affectingStates(allocator),
            .space = try chunks.occupancy.Table.init(allocator, configuration.space_sections),
            .air_state = @intCast(game_data.registry.blockStateId("minecraft:air").?),
            .replicated = try .init(allocator, deps.entities.directory.capacity()),
            .impulses = try .init(allocator, deps.entities.directory.capacity()),
            .uncertain = try .init(allocator, deps.entities.directory.capacity()),
            .pickups = try allocator.alloc(Taken, pickups_max),
        };
        @memset(self.seen, .{});
        self.kinds = .of(&self.entity_types);
        // Projectiles keep their own turns: frozen columns hold them, not the columns' ticking.
        try deps.entities.declare(.{ .kinds = self.kinds, .turns = .own, .sleeps = true, .tracking_range = 4 * 16 });
        // What moves is what can come near a sleeper.
        deps.entities.places.space.keepMovers();
        // Projectiles take their turns in the one tick order, a batch at a time.
        try deps.entities.addTicker(.init(Projectiles, self, self.kinds, batch_max));
        self.column_reads = try allocator.create(entities.durable.Prefetch(@sizeOf(Projectile)));
        try deps.entities.addColumnHolder(.init(Projectiles, self, loadColumns, unloadColumns));
        try self.records.register(&self.entity_types);
        try deps.mobs.deps.world_blocks.follow(.init(Projectiles, self, blocksChanged));
        // Explosions push those flying, sleepers woken first where they are.
        try deps.explosions.registerSettle(.{ .context = self, .run = settleNear });
        try deps.explosions.register(self.kinds, .{ .context = self, .look = lookExploded, .hit = hitExploded });
        // Mobs shoot through the projectiles once they start.
        deps.mobs.projectiles = self;
        return self;
    }

    fn ticksAt(self: *const Projectiles, world: u32, position: [3]f64) bool {
        return self.deps.domains.ticks(.{ .world = world, .x = @intFromFloat(@floor(position[0] / 16)), .z = @intFromFloat(@floor(position[2] / 16)) });
    }

    /// Columns that stopped: the time of the stuck arrows in them stands still from now, and
    /// sleepers whose way crosses one wake to freeze where they are. Columns that started: the
    /// stuck arrows in them take up their time where it stood.
    fn thaw(self: *Projectiles) !void {
        if (self.count == 0) return;
        for (self.deps.domains.stopped(.entities)) |change| {
            const column = change.column;
            // Only stuck arrows keep time, and none can come to be stuck where nothing ticks.
            if (self.columnHoldsStuck(column)) {
                (try self.frozen_columns.getOrAdd(columnKey(column))).value.* = self.now;
                self.frozen_changed = true;
            }
            const low: [3]f64 = .{ @floatFromInt(column.x * 16), -2.0e7, @floatFromInt(column.z * 16) };
            self.rouseMeeting(column.world, .{ .low = low, .high = .{ low[0] + 16, 2.0e7, low[2] + 16 } }, 0);
        }
        for (self.deps.domains.started(.entities)) |change| {
            const column = change.column;
            const stopped_at = self.frozen_columns.remove(columnKey(column)) orelse continue;
            self.frozen_changed = true;
            try self.resumeColumn(column, self.now - stopped_at);
        }
    }

    /// Whether any cell of a column may hold a stuck projectile.
    fn columnHoldsStuck(self: *const Projectiles, column: DomainColumn) bool {
        const side = 16 >> store.cell_shift;
        for (0..side) |cell_x| for (0..side) |cell_z| {
            if (!self.cellEmpty(column.world, column.x * side + @as(i32, @intCast(cell_x)), column.z * side + @as(i32, @intCast(cell_z)))) return true;
        };
        return false;
    }

    /// A column ticks again after `frozen` ticks still: its stuck arrows' clocks move on by as
    /// much, and those whose time came meanwhile go back to waiting for it.
    fn resumeColumn(self: *Projectiles, column: DomainColumn, frozen: u64) !void {
        const side = 16 >> store.cell_shift;
        for (0..side) |cell_x| for (0..side) |cell_z| {
            const x = (column.x * side) + @as(i32, @intCast(cell_x));
            const z = (column.z * side) + @as(i32, @intCast(cell_z));
            if (self.cellEmpty(column.world, x, z)) continue;
            var pass = store.Pass.init(&self.index, store.cell(column.world, x, z));
            var ids: [batch_max]u64 = undefined;
            while (true) {
                const count = try gather(&pass, &ids);
                if (count == 0) break;
                try self.hold(ids[0..count]);
                for (self.held[0..self.held_count]) |*held| {
                    const projectile = held.projectile;
                    if (!projectile.parked) continue;
                    const entity = projectile.id;
                    // Past due, the expiry found it frozen and set it waiting.
                    if (projectile.despawn_at < self.now) self.unmark(store.frozen(column.world, column.x, column.z, entity)) else self.unmark(store.due(projectile.despawn_at, entity));
                    projectile.despawn_at += frozen;
                    projectile.landed_at += frozen;
                    projectile.born_at += frozen;
                    self.mark(store.due(projectile.despawn_at, entity));
                }
                try self.settle();
            }
        };
    }

    /// Projectiles are tracked from now on, boxed while they sleep. ProjectileReplication asks.
    pub fn track(self: *Projectiles, tracking: *Tracking) !void {
        self.tracker = try tracking.register(.{ .kinds = self.kinds, .exact = .of(Projectiles, self) });
        self.tracking = tracking;
    }

    /// Where a sleeping projectile is now, along its plan, for tracking: side effects none.
    pub fn trackingPlace(self: *Projectiles, slot: u32) !entities.Space.Placed {
        const entity = self.deps.entities.directory.entry(slot).id;
        const kept = (try self.records.get(entity)) orelse return error.Corrupt;
        var stored: Projectile = undefined;
        @memcpy(std.mem.asBytes(&stored), kept.bytes[0..@sizeOf(Projectile)]);
        const projectile = self.present(stored, self.now);
        const shape: entities.space.Shape = .{ .kind = self.entity_types[@backingInt(projectile.kind)], .half_width = half_width, .height = height };
        return .{ .entry = .{ .id = entity, .slot = slot, .section = entities.space.coordinate(projectile.position[1]), .entered = 0, .position = projectile.position, .shape = shape }, .world = projectile.world };
    }

    /// The id clients know a projectile in memory by.
    fn networkId(self: *const Projectiles, projectile: *const Projectile) i32 {
        return self.deps.entities.networkOf(projectile.id).?;
    }

    /// The clock, the projectiles and the frozen columns, from what the world kept; the indexes
    /// and counts from the projectiles' states. Clients know of none after a restart.
    fn recover(self: *Projectiles) !void {
        var clock: [8]u8 = undefined;
        if (try self.table.get(&.{0}, &clock)) |length| {
            if (length != 8) return error.Corrupt;
            self.now = std.mem.readInt(u64, &clock, .little);
        }
        // Each run's span of the clock, oldest first, each beginning where the one before ended:
        // how far the records a run's checkpoints kept in memory hold. This run begins now.
        try self.runs.read();
        if (self.runs.last()) |run| if (run.end > self.now) return error.Corrupt;
        self.run_start = self.now;
        var frozen: entities.durable.ColumnReader(8) = .all(self.table, frozen_prefix);
        var frozen_rows: [16]entities.durable.ColumnReader(8).Row = undefined;
        while (true) {
            const found = try frozen.next(&frozen_rows);
            if (found.len == 0) break;
            for (found, frozen.keys[0..found.len]) |row, key| {
                if (row.value.len != 8) return error.Corrupt;
                const column = entities.durable.columnOf(&key);
                (try self.frozen_columns.getOrAdd(columnKey(.{ .world = column.world, .x = column.x, .z = column.z }))).value.* = std.mem.readInt(u64, row.value[0..8], .little);
            }
        }
    }

    /// The last tick a record's times hold through, out of memory: the one it left memory on, or
    /// the end of the run whose checkpoint kept it in memory.
    fn heldThrough(self: *const Projectiles, projectile: *const Projectile) !u64 {
        return switch (projectile.kept_as) {
            .unloaded => projectile.saved_at,
            .resident => try self.runs.endOf(projectile.saved_run),
        };
    }

    /// A column came into memory: its projectiles come back from the store, in id order, as each
    /// joined when shot. One still in memory, its record left behind, is passed over.
    fn loadColumns(self: *Projectiles, columns: []const entities.Column) anyerror!void {
        try self.column_reads.load(self.table, record_prefix, columns, Projectiles, self, loadColumn);
    }

    fn unloadColumns(self: *Projectiles, columns: []const entities.Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column);
    }

    fn loadColumn(self: *Projectiles, _: entities.Column, reader: *entities.durable.Prefetch(@sizeOf(Projectile)).Reader) anyerror!void {
        try self.loadRows(reader);
    }

    fn loadRows(self: *Projectiles, reader: *entities.durable.ColumnReader(@sizeOf(Projectile))) !void {
        var rows: [16]entities.durable.ColumnReader(@sizeOf(Projectile)).Row = undefined;
        while (true) {
            const found = try reader.next(&rows);
            if (found.len == 0) break;
            for (found, reader.keys[0..found.len]) |row, key| {
                if (row.value.len != @sizeOf(Projectile)) return error.Corrupt;
                if (self.records.contains(row.id)) continue;
                var kept: Record = .{ .bytes = @splat(0) };
                const bytes: []align(16) u8 = &kept.bytes;
                @memcpy(bytes[0..row.value.len], row.value);
                const kept_as = bytes[@offsetOf(Projectile, "kept_as")];
                if (kept_as != @backingInt(KeptAs.unloaded) and kept_as != @backingInt(KeptAs.resident)) return error.Corrupt;
                const column = entities.durable.columnOf(&key);
                storedOf(self, bytes).* = .{ .world = column.world, .x = column.x, .z = column.z, .stored = true };
                const projectile: *Projectile = @ptrCast(bytes[0..@sizeOf(Projectile)]);
                if (projectile.id != row.id) return error.Corrupt;
                // Out of memory nothing ticked it: it comes back as it left, its times moved on by
                // as long, but for a stuck one in a frozen column, which thawing moves on.
                const domain_column: DomainColumn = .{ .world = column.world, .x = column.x, .z = column.z };
                const frozen = self.frozen_columns.get(columnKey(domain_column)) != null;
                const through = try self.heldThrough(projectile);
                if (through > self.now) return error.Corrupt;
                if (!(projectile.parked and frozen)) projectile.standStill(self.now - through);
                // Stuck where nothing ticks, it waits for its column as one that stopped does.
                if (projectile.parked and !frozen and !self.deps.domains.ticks(domain_column)) {
                    (try self.frozen_columns.getOrAdd(columnKey(domain_column))).value.* = self.now + 1;
                    self.frozen_changed = true;
                }
                if (self.op_count + keys_per_projectile > self.ops.len) try self.applyIndex();
                self.restoreEntries(projectile);
                // The parked and asleep keep their place without being walked.
                try self.records.add(row.id, self.entity_types[@backingInt(projectile.kind)], kept, if (projectile.parked) .dormant else if (projectile.marked) .asleep else .walked);
                try self.locate(self.records.slotOf(row.id).?, &self.present(projectile.*, self.now));
                // Its record is of an earlier run, or out of memory: this run keeps it again.
                self.touch(row.id, &(try self.records.ptr(row.id)).?.bytes);
                // Claims live in memory: a sleeper brought back wakes on the next tick.
                if (projectile.marked) self.rouse_all = true;
            }
        }
        try self.applyIndex();
    }

    /// A column left memory: its projectiles are saved under it and go, viewers told as of any
    /// removal, their stacks kept with the inventories.
    fn unloadColumn(self: *Projectiles, column: entities.Column) anyerror!void {
        if (self.count == 0) return;
        var batch: entities.durable.Batch(@sizeOf(Projectile)) = .{ .table = self.table };
        const all = self.recordIds();
        var at: usize = 0;
        while (at < all.len) {
            var ids: [batch_max]u64 = undefined;
            var count: usize = 0;
            while (at < all.len and count < ids.len) : (at += 1) {
                const kept = (try self.records.get(all[at])) orelse continue;
                const projectile: *const Projectile = @ptrCast(kept.bytes[0..@sizeOf(Projectile)]);
                if (!std.meta.eql(entities.space.columnOf(projectile.world, projectile.position), column)) continue;
                ids[count] = all[at];
                count += 1;
            }
            if (count == 0) continue;
            if (self.op_count + ops_per_batch > self.ops.len) try self.applyIndex();
            try self.hold(ids[0..count]);
            defer {
                self.held_count = 0;
                self.held_settled = 0;
            }
            for (self.held[0..self.held_count]) |*held| {
                defer self.held_settled += 1;
                const entity = held.projectile.id;
                const stored = self.storedOf(held.bytes);
                if (stored.stored and !std.meta.eql(stored.column(), column)) try batch.delete(entities.durable.key(record_prefix, stored.column(), entity));
                // Out of memory from now: nothing ticks it until it comes back.
                held.projectile.saved_at = self.now;
                held.projectile.kept_as = .unloaded;
                try batch.put(entities.durable.key(record_prefix, column, entity), held.bytes[0..@sizeOf(Projectile)]);
                // Due or frozen, whichever it waits as.
                if (held.was_parked) self.unmark(store.frozen(column.world, column.x, column.z, entity));
                try self.forgetEntries(held, .keep);
                self.records.remove(entity);
            }
        }
        try self.applyIndex();
        try batch.flush();
    }

    /// Saves, forgets everything memory holds, and takes it back from the store, as a restart
    /// does: what the store keeps must be all a projectile needs.
    pub fn restart(self: *Projectiles) !void {
        try self.forgetAll();
        try self.loadAgain();
    }

    /// A restart's first half: what memory holds saved and let go, and the clock read back. What
    /// was in memory comes back with `loadAgain`, however long after: the columns its projectiles
    /// stood in, loaded columns all where entities follow the loaded domain, and every one kept
    /// where nothing does.
    pub fn forgetAll(self: *Projectiles) !void {
        const columns = self.restart_columns;
        var column_count: usize = 0;
        for (self.recordIds()) |entity| {
            const kept = (try self.records.get(entity)).?;
            const projectile: *const Projectile = @ptrCast(kept.bytes[0..@sizeOf(Projectile)]);
            const column = entities.space.columnOf(projectile.world, projectile.position);
            for (columns[0..column_count]) |known| {
                if (std.meta.eql(known, column)) break;
            } else {
                assert(column_count < columns.len);
                columns[column_count] = column;
                column_count += 1;
            }
        }
        try self.checkpoint(self.deps.storage);
        self.records.clear();
        self.index.clear();
        self.frozen_columns.clear();
        @memset(self.cells, 0);
        self.count = 0;
        self.ticking = 0;
        self.woken = 0;
        self.sleeping = 0;
        self.now = 0;
        self.rousing_count = 0;
        self.waking_count = 0;
        try self.recover();
        self.restart_count = column_count;
    }

    /// A restart's second half: what `forgetAll` let go comes back from the store.
    pub fn loadAgain(self: *Projectiles) !void {
        const columns = self.restart_columns[0..self.restart_count];
        std.sort.pdq(entities.Column, columns, {}, columnBefore);
        try self.loadColumns(columns);
    }

    fn columnBefore(_: void, a: entities.Column, b: entities.Column) bool {
        if (a.world != b.world) return a.world < b.world;
        if (a.x != b.x) return a.x < b.x;
        return a.z < b.z;
    }

    /// The entries a projectile's state says it has, as `moveEntries` keeps them.
    fn restoreEntries(self: *Projectiles, projectile: *const Projectile) void {
        const entity = projectile.id;
        self.count += 1;
        if (projectile.marked) {
            self.mark(store.byId(.sleeping, entity));
            self.sleeping += 1;
        } else if (!projectile.parked) self.ticking += 1;
        if (projectile.in_ground) {
            self.mark(self.stuckKey(projectile));
            self.countCell(projectile.stuck, projectile.world, 1);
            if (projectile.loose) {
                self.mark(store.byId(.woken, entity));
                self.woken += 1;
            }
        }
        if (projectile.parked) {
            self.mark(store.parked(group(entity), entity));
            // Due by now, the expiry found its column frozen: it waits for the column.
            if (projectile.despawn_at <= self.now) {
                self.mark(store.frozen(projectile.world, mth.floor(projectile.position[0] / 16), mth.floor(projectile.position[2] / 16), entity));
            } else self.mark(store.due(projectile.despawn_at, entity));
        }
    }

    fn storedOf(self: *const Projectiles, bytes: []align(16) u8) *Stored {
        return @ptrCast(@alignCast(bytes[self.record_bytes..][0..@sizeOf(Stored)]));
    }

    /// Notes a projectile as changed for the checkpoint to save.
    fn touch(self: *Projectiles, entity: u64, bytes: []align(16) u8) void {
        const stored = self.storedOf(bytes);
        if (stored.dirty) return;
        stored.dirty = true;
        if (self.dirty_count == self.dirty.len) {
            // Full of the gone: only those still here stay.
            var kept: usize = 0;
            for (self.dirty[0..self.dirty_count]) |other| if (self.records.contains(other)) {
                self.dirty[kept] = other;
                kept += 1;
            };
            self.dirty_count = kept;
        }
        self.dirty[self.dirty_count] = entity;
        self.dirty_count += 1;
    }

    /// The ids of every projectile, sorted, for passes that may change which there are.
    fn recordIds(self: *Projectiles) []u64 {
        return self.records.ids(self.id_scratch);
    }

    /// A copy of a projectile's record, to write back once changed. One in hand is not read
    /// this way: the batch holds what it is.
    fn loadRecord(self: *Projectiles, entity: u64) !?Record {
        if (std.debug.runtime_safety) for (self.held[self.held_settled..self.held_count]) |held| assert(held.projectile.id != entity);
        return self.records.get(entity);
    }

    /// A projectile's record goes, as its record in hand says it was saved; the checkpoint
    /// deletes what was saved of it.
    fn drop(self: *Projectiles, entity: u64, bytes: []align(16) u8) void {
        const stored = self.storedOf(bytes);
        if (stored.stored) {
            self.gone[self.gone_count] = .{ .column = stored.column(), .id = entity };
            self.gone_count += 1;
        }
        self.records.remove(entity);
    }

    fn cellIndex(world_id: u32, x: i32, z: i32) usize {
        const hash = (@as(u64, @as(u32, @bitCast(x))) *% 0x9e3779b97f4a7c15) ^ (@as(u64, @as(u32, @bitCast(z))) *% 0xc2b2ae3d27d4eb4f) ^ (@as(u64, world_id) *% 0x165667b19e3779f9);
        return @intCast((hash >> 40) & (cell_count - 1));
    }

    /// Counts a stuck projectile into or out of the cell of a block.
    fn countCell(self: *Projectiles, block: [3]i32, world_id: u32, delta: i2) void {
        const counter = &self.cells[cellIndex(world_id, block[0] >> store.cell_shift, block[2] >> store.cell_shift)];
        if (counter.* == std.math.maxInt(u16)) return;
        if (delta > 0) counter.* += 1 else {
            assert(counter.* > 0);
            counter.* -= 1;
        }
    }

    fn cellEmpty(self: *const Projectiles, world_id: u32, cell_x: i32, cell_z: i32) bool {
        return self.cells[cellIndex(world_id, cell_x, cell_z)] == 0;
    }

    /// Saves what changed since the last checkpoint: projectiles under the column each is in,
    /// the frozen columns, and the clock.
    pub fn checkpoint(self: *Projectiles, space: storage.Space) !void {
        errdefer space.fail();
        var batch: entities.durable.Batch(@sizeOf(Projectile)) = .{ .table = self.table };
        for (self.gone[0..self.gone_count]) |gone| try batch.delete(entities.durable.key(record_prefix, gone.column, gone.id));
        self.gone_count = 0;
        for (self.dirty[0..self.dirty_count]) |entity| {
            var kept = try self.loadRecord(entity) orelse continue;
            const bytes: []align(16) u8 = &kept.bytes;
            const stored = self.storedOf(bytes);
            const projectile: *Projectile = @ptrCast(bytes[0..@sizeOf(Projectile)]);
            const here = entities.space.columnOf(projectile.world, projectile.position);
            if (stored.stored and !std.meta.eql(stored.column(), here)) try batch.delete(entities.durable.key(record_prefix, stored.column(), entity));
            // Kept in memory: its times hold through the end of this run.
            projectile.saved_at = self.now;
            projectile.saved_run = self.run_start;
            projectile.kept_as = .resident;
            try batch.put(entities.durable.key(record_prefix, here, entity), bytes[0..@sizeOf(Projectile)]);
            stored.* = .{ .world = here.world, .x = here.x, .z = here.z, .stored = true };
            try self.records.put(entity, kept);
        }
        self.dirty_count = 0;
        if (self.frozen_changed) {
            // Rare: the saved set is replaced whole.
            var reader: entities.durable.ColumnReader(8) = .all(self.table, frozen_prefix);
            var rows: [16]entities.durable.ColumnReader(8).Row = undefined;
            while (true) {
                const found = try reader.next(&rows);
                if (found.len == 0) break;
                for (reader.keys[0..found.len]) |key| try batch.delete(key);
                try batch.flush();
            }
            var columns = self.frozen_columns.range(0, std.math.maxInt(u128));
            while (columns.next()) |entry| {
                var value: [8]u8 = undefined;
                std.mem.writeInt(u64, &value, entry.value.*, .little);
                const column = columnOfKey(entry.key);
                try batch.put(entities.durable.key(frozen_prefix, .{ .world = column.world, .x = column.x, .z = column.z }, 0), &value);
            }
            self.frozen_changed = false;
        }
        // This run reaches the tick checkpointed, in the same commit as what it kept.
        var end: [8]u8 = undefined;
        std.mem.writeInt(u64, &end, self.now, .little);
        try batch.put(self.runs.keyOf(self.run_start), &end);
        try batch.flush();
        var clock: [8]u8 = undefined;
        std.mem.writeInt(u64, &clock, self.now, .little);
        try self.table.put(&.{0}, &clock);
    }

    /// Puts a projectile in the world, moving as shot, with its pickup stack and weapon in slots of
    /// its own.
    pub fn launch(self: *Projectiles, request: Launch) !void {
        const owner_slot: u32, const owner_generation: u32, const owner_mob: u64 = switch (request.owner) {
            .player => |slot| player: {
                assert(slot < self.deps.players.records.len);
                const player = &self.deps.players.records[slot];
                break :player .{ @intCast(slot), if (player.handle) |handle| handle.generation else 0, 0 };
            },
            .mob => |mob_id| mob: {
                assert(mob_id != 0 and request.loyalty == 0);
                break :mob .{ 0, 0, mob_id };
            },
        };
        const entity = try self.deps.entities.reserveIds(1);
        var projectile: Projectile = .{
            .id = entity,
            .uuid = self.random.random().int(u128) & ~@as(u128, 0xf000 << 64) | (@as(u128, 0x4000) << 64),
            .kind = request.kind,
            .world = request.world,
            .position = request.position,
            .velocity = request.velocity,
            .born_at = self.now,
            .owner = owner_slot,
            .owner_generation = owner_generation,
            .owner_mob = owner_mob,
            .base_damage = request.base_damage,
            .has_weapon = request.weapon != null,
            .critical = request.critical,
            .pierce = request.pierce,
            .pickup = request.pickup,
            .fire_ticks = request.fire_ticks,
            .loyalty = request.loyalty,
            .foil = request.foil,
            .hit_sound = request.hit_sound,
        };
        face(&projectile);
        try self.hand(projectile.uuid, 0, request.stack);
        if (request.weapon) |weapon| try self.hand(projectile.uuid, 1, weapon);
        // A new id: its record starts empty.
        if (self.records.contains(entity)) return error.Corrupt;
        var kept: Record = .{ .bytes = @splat(0) };
        const bytes: []align(16) u8 = &kept.bytes;
        @memcpy(bytes[0..@sizeOf(Projectile)], std.mem.asBytes(&projectile));
        self.touch(entity, bytes);
        try self.records.add(entity, self.entity_types[@backingInt(projectile.kind)], kept, .walked);
        try self.locate(self.records.slotOf(entity).?, &projectile);
        try self.applyIndex();
        self.count += 1;
        self.ticking += 1;
    }

    /// Puts a stack in a projectile's own slot, or empties it.
    fn hand(self: *Projectiles, owner: u128, index: u16, stack: ?inventories.Stack) !void {
        const at: inventories.Slot = .{ .owner = owner, .index = index };
        const held = try self.deps.inventories.get(at);
        if (held.stack == null and stack == null) return;
        if (!try self.deps.inventories.set(at, held.revision, stack)) return error.ProjectileSlotConflict;
    }

    /// An entry that is only its key, made with the others of its batch.
    fn mark(self: *Projectiles, key: store.Key) void {
        assert(self.op_count < self.ops.len);
        self.ops[self.op_count] = .{ .key = key, .mark = true };
        self.op_count += 1;
    }

    /// An entry the projectile's state says exists, taken away with the others of its batch.
    fn unmark(self: *Projectiles, key: store.Key) void {
        assert(self.op_count < self.ops.len);
        self.ops[self.op_count] = .{ .key = key, .mark = false };
        self.op_count += 1;
    }

    /// Applies the batch's entry changes in the order they were made: a projectile's state says
    /// which of its entries exist, so a new one is added and a gone one taken away as it is.
    fn applyIndex(self: *Projectiles) !void {
        defer self.op_count = 0;
        for (self.ops[0..self.op_count]) |op| {
            if (op.mark) try self.index.insert(op.key.slice()) else self.index.remove(op.key.slice());
        }
    }

    /// A stuck projectile whose block was edited is woken to look at it on the next tick.
    fn blocksChanged(self: *Projectiles, batch: Batch) !void {
        const section = batch.section;
        const edits = batch.edits;
        self.space.forget(section);
        if (!entities.space.holdsEntities(section.x, section.y, section.z)) return;
        // Sleepers whose path the edited section reaches, within a block, look again.
        const low: [3]f64 = .{ @floatFromInt(section.x * 16 - 1), @floatFromInt(section.y * 16 - 1), @floatFromInt(section.z * 16 - 1) };
        self.rouseMeeting(section.world, .{ .low = low, .high = .{ low[0] + 18, low[1] + 18, low[2] + 18 } }, 0);
        // Clients step their arrows before they hear of the edit: those flying in or next to the
        // section are uncertain this tick.
        self.deps.entities.places.space.each(section.world, .{ .min = low, .max = .{ low[0] + 18, low[1] + 18, low[2] + 18 } }, self.kinds, self, struct {
            fn visit(projectiles: *Projectiles, entry: entities.space.Entry) anyerror!bool {
                projectiles.uncertain.insert(entry.slot);
                return false;
            }
        }.visit) catch |err| {
            self.failure = err;
            return;
        };
        if (self.count == self.ticking + self.sleeping or self.failure != null) return;
        const marks = self.deps.mobs.level(section.world).blocks.marks;
        for (edits) |edit| {
            const index: i32 = edit.index;
            const at: [3]i32 = .{ section.x * 16 + (index & 15), section.y * 16 + (index >> 8), section.z * 16 + ((index >> 4) & 15) };
            self.wakeAt(section.world, at) catch |err| {
                self.failure = err;
                return;
            };
            // A fluid or a block that acts on what is inside it, come near a parked one.
            if (marks[edit.state] & block_effects.acting != 0) self.wakeAround(section.world, at) catch |err| {
                self.failure = err;
                return;
            };
        }
    }

    /// Stuck projectiles whose rest a block at `at` may act on: block effects look a block past a
    /// box that reaches a block past the cell it rests in, beside the one it is stuck in.
    fn wakeAround(self: *Projectiles, world_id: u32, at: [3]i32) !void {
        const reach = 3;
        const shift = store.cell_shift;
        var cell_x = (at[0] - reach) >> shift;
        while (cell_x <= (at[0] + reach) >> shift) : (cell_x += 1) {
            var cell_z = (at[2] - reach) >> shift;
            while (cell_z <= (at[2] + reach) >> shift) : (cell_z += 1) {
                if (self.cellEmpty(world_id, cell_x, cell_z)) continue;
                var x = @max(at[0] - reach, cell_x << shift);
                while (x <= @min(at[0] + reach, (cell_x << shift) + (1 << shift) - 1)) : (x += 1) {
                    var z = @max(at[2] - reach, cell_z << shift);
                    while (z <= @min(at[2] + reach, (cell_z << shift) + (1 << shift) - 1)) : (z += 1) {
                        var y = at[1] - reach;
                        while (y <= at[1] + reach) : (y += 1) try self.wakeAt(world_id, .{ x, y, z });
                    }
                }
            }
        }
    }

    fn wakeAt(self: *Projectiles, world_id: u32, at: [3]i32) !void {
        if (self.cellEmpty(world_id, at[0] >> store.cell_shift, at[2] >> store.cell_shift)) return;
        var pass = store.Pass.init(&self.index, store.stuck(world_id, at[0], at[2], at[1], null));
        while (true) {
            const keys = try pass.next();
            if (keys.len == 0) return;
            var ids: [store.Pass.batch]u64 = undefined;
            for (keys, ids[0..keys.len]) |key, *entity| entity.* = store.Key.id(key.slice());
            for (ids[0..keys.len]) |entity| try self.wakeOne(entity);
        }
    }

    /// Marks a stuck projectile woken, its record too, so what frees it knows to take the mark.
    fn wakeOne(self: *Projectiles, entity: u64) !void {
        var kept = try self.loadRecord(entity) orelse return error.Corrupt;
        const bytes: []align(16) u8 = &kept.bytes;
        const projectile: *Projectile = @ptrCast(bytes[0..@sizeOf(Projectile)]);
        if (projectile.loose) return;
        projectile.loose = true;
        self.touch(entity, bytes);
        try self.records.put(entity, kept);
        try self.index.insert(store.byId(.woken, entity).slice());
        self.woken += 1;
    }

    /// Before entities tick: the clock moves on, columns freeze and thaw, and the parked that
    /// went, came due or were woken by edits are seen to; sleepers due this tick wake to take
    /// their turns.
    pub fn prepareTick(self: *Projectiles) !void {
        self.active = false;
        self.now += 1;
        self.height_world = null;
        if (self.failure) |err| return err;
        try self.deps.mobs.deps.world_blocks.catchUp();
        try self.thaw();
        if (self.count == 0) return;
        self.active = true;
        self.pickup_count = 0;
        self.notice();
        self.watch();
        try self.holdingIndex(rouse);
        try self.expire();
        try self.wake();
        // Sleepers due and those something came near take their turns among the rest.
        for (self.waking[0..self.waking_count]) |slot| try self.tick_order.wakeSlot(slot);
    }

    /// After entities tick: the parked look over their viewers and players pick up. Replication
    /// sends what came of the tick once tracking looked.
    pub fn finishTick(self: *Projectiles) !void {
        if (!self.active) return;
        try self.collect();
    }

    /// The flying next in the tick order, sleepers waking this tick among them, held as one
    /// batch: nothing one does changes another's flight.
    pub fn tickRun(self: *Projectiles, run: []const entities.order.Entry) !void {
        assert(self.active and run.len <= batch_max);
        var ids: [batch_max]u64 = undefined;
        var slots: [batch_max]u32 = undefined;
        for (run, ids[0..run.len], slots[0..run.len]) |entry, *entity, *slot| {
            entity.* = entry.id;
            slot.* = entry.slot;
        }
        const count = run.len;
        {
            try self.holdSlots(ids[0..count], slots[0..count]);
            for (self.held[0..self.held_count]) |*held| held.walked = true;
            for (self.held[0..self.held_count]) |*held| {
                const projectile = held.projectile;
                if (!projectile.asleep) continue;
                if (projectile.synced and self.now == projectile.wake_at) {
                    projectile.asleep = false;
                    projectile.synced = false;
                    held.quick = true;
                } else self.awaken(projectile);
            }
            try self.trace();
            for (self.held[0..self.held_count]) |*held| {
                // Where nothing ticks it stands still, its age with it, until its column ticks.
                if (!held.quick and !self.ticksAt(held.projectile.world, held.projectile.position)) {
                    held.projectile.born_at += 1;
                    held.projectile.marked = false;
                    continue;
                }
                // Its tick was worked out when it fell asleep: only its update is left to send.
                if (!held.quick) {
                    try self.step(held);
                    if (!held.projectile.removed) self.noteChanges(held);
                }
                if (!held.projectile.removed) try self.lull(held);
                // One that did not sleep again ticks from now on.
                if (!held.projectile.asleep) held.projectile.marked = false;
            }
            try self.settle();
        }
    }

    /// Ids from a pass, as many as fill whole scan batches into `output`.
    fn gather(pass: *store.Pass, output: []u64) !usize {
        var count: usize = 0;
        while (count + store.Pass.batch <= output.len) {
            const keys = try pass.next();
            if (keys.len == 0) break;
            for (keys) |key| {
                output[count] = store.Key.id(key.slice());
                count += 1;
            }
        }
        return count;
    }

    /// Takes the records of a batch in hand, in the order given, edited where memory keeps them
    /// until the batch is let go.
    fn hold(self: *Projectiles, ids: []const u64) !void {
        var slots: [batch_max]u32 = undefined;
        for (ids, slots[0..ids.len]) |entity, *slot| slot.* = self.records.slotOf(entity) orelse return error.Corrupt;
        return self.holdSlots(ids, slots[0..ids.len]);
    }

    /// As `hold`, with the slots known, as the tick order gives them.
    fn holdSlots(self: *Projectiles, ids: []const u64, slots: []const u32) !void {
        assert(self.held_count == 0 and ids.len <= batch_max);
        for (ids, slots, self.held[0..ids.len]) |entity, slot, *held| {
            const kept = self.records.table.ref(slot).field("record");
            const bytes: []align(16) u8 = &kept.bytes;
            self.touch(entity, bytes);
            const projectile: *Projectile = @ptrCast(bytes[0..@sizeOf(Projectile)]);
            held.* = .{ .projectile = projectile, .bytes = bytes, .slot = slot, .was_in_ground = projectile.in_ground, .was_parked = projectile.parked, .was_marked = projectile.marked };
        }
        self.held_count = ids.len;
    }

    /// Lets the batch go: each record's entries as it became. A projectile that went leaves its
    /// removal for viewers who knew of it.
    fn settle(self: *Projectiles) !void {
        defer {
            self.held_count = 0;
            self.held_settled = 0;
        }
        for (self.held[0..self.held_count]) |*held| {
            defer self.held_settled += 1;
            const projectile = held.projectile;
            if (projectile.removed) {
                // Its entries and slots go while the record is still in hand, then the record.
                try self.forgetEntries(held, .forget);
                self.drop(projectile.id, held.bytes);
                continue;
            }
            if (projectile.in_ground and projectile.kind != .trident and !projectile.parked and !projectile.loose and try self.restsQuiet(projectile)) {
                projectile.parked = true;
                projectile.despawn_at = projectile.landed_at + 1200;
            }
            self.moveEntries(held);
            // A sleeper is swept; the rest keep their place.
            if (!projectile.asleep) try self.locate(held.slot, projectile);
        }
        if (!self.holding_index or self.op_count + ops_per_batch > self.ops.len) try self.applyIndex();
    }

    /// Runs a pass with its entry changes held back to its end.
    fn holdingIndex(self: *Projectiles, comptime pass: anytype) !void {
        assert(!self.holding_index);
        self.holding_index = true;
        defer self.holding_index = false;
        try pass(self);
        try self.applyIndex();
    }

    /// The entries of a projectile that changed state: flying, stuck, parked.
    fn moveEntries(self: *Projectiles, held: *Held) void {
        const projectile = held.projectile;
        const entity = projectile.id;
        const was_ticking = !held.was_parked and !held.was_marked;
        const ticking = !projectile.parked and !projectile.marked;
        if (held.was_marked and !projectile.marked) {
            self.unmark(store.byId(.sleeping, entity));
            self.sleeping -= 1;
        }
        if (!held.was_marked and projectile.marked) {
            self.mark(store.byId(.sleeping, entity));
            self.sleeping += 1;
        }
        if (was_ticking and !ticking) self.ticking -= 1;
        if (!was_ticking and ticking) self.ticking += 1;
        // Parked or asleep, it keeps its place in the tick order without being walked; one
        // woken for this tick that sleeps on goes back to sleep.
        const walked = was_ticking or held.walked;
        if (ticking and !walked) self.tick_order.wake(entity) catch |err| {
            self.failure = err;
        };
        // Parked, it sleeps long: its row goes dormant.
        if (!ticking and walked) {
            if (projectile.parked) self.tick_order.sleepLong(entity) else self.tick_order.sleep(entity);
        }
        if (held.was_in_ground and !projectile.in_ground) self.unstick(held);
        if (!held.was_in_ground and projectile.in_ground) {
            self.mark(self.stuckKey(projectile));
            self.countCell(projectile.stuck, projectile.world, 1);
        }
        if (held.was_parked and !projectile.parked) {
            self.unmark(store.due(projectile.despawn_at, entity));
            self.unmark(store.parked(group(entity), entity));
        }
        if (!held.was_parked and projectile.parked) {
            self.mark(store.due(projectile.despawn_at, entity));
            self.mark(store.parked(group(entity), entity));
        }
    }

    /// A projectile that went: its entries and slots go. Tracking tells whoever knew of it.
    fn forgetEntries(self: *Projectiles, held: *Held, stacks: enum { forget, keep }) !void {
        const projectile = held.projectile;
        const entity = projectile.id;
        if (held.was_marked) {
            self.unmark(store.byId(.sleeping, entity));
            self.sleeping -= 1;
        } else if (!held.was_parked) self.ticking -= 1;
        self.tick_order.leave(entity);
        if (held.was_in_ground) self.unstick(held);
        if (held.was_parked) {
            self.unmark(store.due(projectile.despawn_at, entity));
            self.unmark(store.parked(group(entity), entity));
        }
        if (stacks == .forget) {
            try self.hand(projectile.uuid, 0, null);
            if (projectile.has_weapon) try self.hand(projectile.uuid, 1, null);
        }
        self.count -= 1;
    }

    /// Takes a projectile's stuck entry away, and with it a waking it is still owed.
    fn unstick(self: *Projectiles, held: *Held) void {
        const projectile = held.projectile;
        self.unmark(self.stuckKey(projectile));
        self.countCell(projectile.stuck, projectile.world, -1);
        if (!projectile.loose) return;
        projectile.loose = false;
        self.unmark(store.byId(.woken, projectile.id));
        self.woken -= 1;
    }

    fn stuckKey(_: *const Projectiles, projectile: *const Projectile) store.Key {
        return store.stuck(projectile.world, projectile.stuck[0], projectile.stuck[2], projectile.stuck[1], projectile.id);
    }

    /// Which tick of a second a parked arrow looks over its viewers on.
    fn group(entity: u64) u8 {
        return @intCast(entity % update_interval);
    }

    /// AbstractArrow.tickDespawn for the parked: a minute in the ground and it goes, in the order
    /// they came due.
    fn expire(self: *Projectiles) !void {
        if (self.count == self.ticking + self.sleeping) return;
        var pass = store.Pass.init(&self.index, store.under(.due));
        var ids: [batch_max]u64 = undefined;
        while (true) {
            var count: usize = 0;
            var past = false;
            while (count + store.Pass.batch <= ids.len and !past) {
                const keys = try pass.next();
                if (keys.len == 0) break;
                for (keys) |key| {
                    if (store.dueAt(key.slice()) > self.now) {
                        past = true;
                        break;
                    }
                    ids[count] = store.Key.id(key.slice());
                    count += 1;
                }
            }
            if (count == 0) return;
            try self.hold(ids[0..count]);
            for (self.held[0..self.held_count]) |*held| {
                const projectile = held.projectile;
                assert(projectile.parked and projectile.despawn_at <= self.now);
                // Frozen, its time stands: it waits for its column, which moves it on.
                if (!self.ticksAt(projectile.world, projectile.position)) {
                    const column: [2]i32 = .{ @intFromFloat(@floor(projectile.position[0] / 16)), @intFromFloat(@floor(projectile.position[2] / 16)) };
                    self.unmark(store.due(projectile.despawn_at, projectile.id));
                    self.mark(store.frozen(projectile.world, column[0], column[1], projectile.id));
                    continue;
                }
                projectile.removed = true;
            }
            try self.settle();
            if (past) return;
        }
    }

    /// Stuck projectiles whose block was edited look at it again, and fall if it went.
    fn wake(self: *Projectiles) !void {
        if (self.woken == 0) return;
        var pass = store.Pass.init(&self.index, store.under(.woken));
        var ids: [batch_max]u64 = undefined;
        while (true) {
            const count = try gather(&pass, &ids);
            if (count == 0) return;
            try self.hold(ids[0..count]);
            for (self.held[0..self.held_count]) |*held| {
                // The mark goes with the waking.
                assert(held.projectile.loose);
                self.unmark(store.byId(.woken, held.projectile.id));
                self.woken -= 1;
                const projectile = held.projectile;
                projectile.loose = false;
                if (!projectile.in_ground) continue;
                const now = try self.blockAt(projectile.world, .{ @floatFromInt(projectile.stuck[0]), @floatFromInt(projectile.stuck[1]), @floatFromInt(projectile.stuck[2]) });
                if (now == projectile.stuck_state) {
                    // Something that acts on it came near: it rests awake, as far into its
                    // minute as the ticks it spent parked.
                    if (!projectile.parked or try self.restsQuiet(projectile)) continue;
                    projectile.parked = false;
                    projectile.life = @intCast(self.now - 1 - projectile.landed_at);
                    projectile.in_ground_time = projectile.life;
                    continue;
                }
                projectile.parked = false;
                self.fall(projectile);
            }
            try self.settle();
        }
    }

    /// PersistentProjectileEntity.tick, with TridentEntity's return before it.
    fn step(self: *Projectiles, held: *Held) !void {
        const projectile = held.projectile;
        if (projectile.shake > 0) projectile.shake -= 1;
        // AbstractArrow.tick: water or rain puts it out.
        if (projectile.fire_ticks != 0 and (projectile.in_water or try self.inRain(projectile))) clearFire(projectile);
        if (projectile.kind == .trident and projectile.in_ground_time > 4) projectile.dealt_damage = true;
        // ThrownTrident.tick: a loyal one returns once it dealt damage, while its owner is in its
        // world; with none, it is an arrow like any other.
        if (projectile.kind == .trident and projectile.loyalty > 0 and (projectile.dealt_damage or projectile.returning) and self.ownerPresent(projectile)) {
            try self.comeBack(projectile);
        } else {
            // A stuck one returns before ProjectileEntity.tick and Entity.baseTick.
            if (projectile.in_ground) return self.rest(projectile);
            projectile.in_ground_time = 0;
            // The water check, the water's slowing and the trace were done in section order; the
            // move is the motion the tick began with.
            const motion = self.motions[self.indexOf(held)];
            turn(projectile, motion, false);
            try self.move(projectile, self.traces[self.indexOf(held)], motion, held.affected);
            if (projectile.removed) return;
            if (!projectile.in_water) scale(&projectile.velocity, air_drag);
            if (!projectile.in_ground) projectile.velocity[1] -= gravity;
        }
        if (!projectile.left_owner) projectile.left_owner = self.leftOwner(projectile);
        try self.baseTick(projectile);
    }

    /// Entity.baseTick after the move: the fire burns down, and what fell past the bottom of the
    /// world goes.
    fn baseTick(self: *Projectiles, projectile: *Projectile) !void {
        if (projectile.fire_ticks > 0) {
            projectile.fire_ticks -= 1;
            if (projectile.fire_ticks == 0) projectile.data_changed = true;
        }
        if (projectile.position[1] < @as(f64, @floatFromInt((try self.heightOf(projectile.world)).minimum - 64))) projectile.removed = true;
    }

    /// Sleepers that may be asked to wake between two ticks before every sleeper wakes instead.
    const rousing_max = 4096;

    /// Asks the sleepers whose paths a box meets, horizontally grown by `reach`, to wake: a path
    /// as findTarget sweeps it, its box grown by 1.5 all round.
    /// Sleeping projectiles boxed in the space: where they pass until they wake, which tracking
    /// answers by and what comes near wakes them for.
    fn boxedCount(self: *const Projectiles) usize {
        return self.deps.entities.places.space.boxCountOf(self.kinds);
    }

    fn rouseMeeting(self: *Projectiles, world: u32, box: entities.Feet, reach: f64) void {
        // Asked to wake are woken by the next tick's rouse; past room for them, all are.
        if (self.boxedCount() == 0 or self.rouse_all) return;
        const path: entities.Feet = .{ .low = .{ box.low[0], box.low[1] - 1.5, box.low[2] }, .high = .{ box.high[0], box.high[1] + 1.5, box.high[2] } };
        const space = &self.deps.entities.places.space;
        const Gather = struct {
            owner: *Projectiles,
            pub fn visit(context: @This(), index: u32) bool {
                const owner = context.owner;
                if (owner.rousing_count == owner.rousing.len) return false;
                owner.rousing[owner.rousing_count] = owner.deps.entities.places.space.boxAt(index).slot;
                owner.rousing_count += 1;
                return true;
            }
        };
        if (!space.eachBox(world, path, reach + 1.5, self.kinds, Gather{ .owner = self }, true)) self.rouse_all = true;
    }

    /// What may have moved since the last tick wakes the sleepers it came near: a mob or player
    /// in a path might be hit. Who sees a sleeper tracking answers by its sweep. While projectiles
    /// fly nothing moves: a hit changes motion, which moves things on their own ticks.
    fn watch(self: *Projectiles) void {
        const space = &self.deps.entities.places.space;
        defer space.clearMovers();
        if (self.boxedCount() == 0) return;
        const mobs = self.deps.mobs;
        // Mobs that moved, or came, since: one that stood still was not near any path boxed
        // since, as none sleeps where a body is. From their places, which hold where each
        // stands and how big it is, without reading their states; the removed have no place.
        const movers = space.moversSince();
        if (movers.overflowed) {
            for (0..mobs.active.count) |active_at| self.rouseMob(@intCast(mobs.active.at(active_at)));
            var others = self.bodies().without(mobs.kinds);
            if (mobs.boats) |boats| {
                for (boats.ids()) |entity| self.rouseMob(self.deps.entities.directory.slotOf(entity).?);
                others = others.without(boats.kinds);
            }
            // The other pickable kinds, primed TNT, from the columns that hold them.
            if (space.countOf(others) > 0) for (0..space.columnCount()) |at| {
                var walk = space.entriesAt(space.live.at(at).*, others);
                while (walk.next()) |entry| self.rouseMob(entry.slot);
            };
        } else for (0..movers.slots.len) |at| {
            const slot = movers.slots.at(at).*;
            if (self.bodies().has(self.deps.entities.directory.entry(slot).kind)) self.rouseMob(slot);
        }
        var moved = self.moved.iterator(.{});
        while (moved.next()) |slot| {
            const player = &self.deps.players.records[slot];
            const box = playerBox(player);
            self.rouseMeeting(player.world, .{ .low = box.min, .high = box.max }, 0);
        }
    }

    fn rouseMob(self: *Projectiles, slot: u32) void {
        const placed = self.deps.entities.places.space.atSlot(slot) orelse return;
        const box = placed.entry.box();
        self.rouseMeeting(placed.world, .{ .low = box.min, .high = box.max }, 0);
    }

    /// How many ticks of a planned path stay clear of every body: the first tick whose path,
    /// grown as findTarget sweeps it, meets a mob or a player, else all of them.
    const NearBodies = struct { boxes: [64]body.Box = undefined, count: usize = 0, overflowed: bool = false };

    /// `low` and `high` bound the positions of `states` through `ticks`.
    fn untilNear(self: *Projectiles, world: u32, states: *const [update_interval + 1]Motion, ticks: u64, low: [3]f64, high: [3]f64) !u64 {
        const path = claimed(low, high);
        const within: body.Box = .{ .min = path.low, .max = path.high };
        const found = &self.near_bodies;
        found.count = 0;
        found.overflowed = false;
        const space = &self.deps.entities.places.space;
        // Every body there, as it is placed, spectators too: one may be hit once it plays.
        try space.each(world, .{ .min = within.min, .max = within.max }, self.bodies().with(.of(&.{Players.entityKind()})), found, struct {
            fn visit(list: *NearBodies, entry: entities.space.Entry) anyerror!bool {
                if (list.count == list.boxes.len) {
                    list.overflowed = true;
                    return true;
                }
                const box = entry.box();
                list.boxes[list.count] = .{ .min = box.min, .max = box.max };
                list.count += 1;
                return false;
            }
        }.visit);
        // Too many to weigh: it does not sleep.
        if (found.overflowed) return 0;
        var free = ticks;
        for (found.boxes[0..found.count]) |box| {
            for (0..@intCast(free)) |tick| {
                const segment = claimed(.{ @min(states[tick].position[0], states[tick + 1].position[0]), @min(states[tick].position[1], states[tick + 1].position[1]), @min(states[tick].position[2], states[tick + 1].position[2]) }, .{ @max(states[tick].position[0], states[tick + 1].position[0]), @max(states[tick].position[1], states[tick + 1].position[1]), @max(states[tick].position[2], states[tick + 1].position[2]) });
                const swept: body.Box = .{ .min = segment.low, .max = segment.high };
                if (swept.intersects(box)) {
                    free = tick;
                    break;
                }
            }
        }
        return free;
    }

    /// Which sleepers wake this tick, before the flying: those something came near and those
    /// due, sorted by id for the flying to take in order. After a restart, when no claim is left,
    /// every sleeper wakes and ticks from then on.
    fn rouse(self: *Projectiles) !void {
        self.waking_count = 0;
        defer {
            self.rousing_count = 0;
            self.rouse_all = false;
        }
        if (self.sleeping == 0) return;
        if (self.rouse_all) {
            // Boxed sleepers among them too, as a full list of those to rouse wakes all: each is
            // placed again as it settles, which takes its box back.
            // One pass: the index changes only once the pass is done.
            var pass = store.Pass.init(&self.index, store.under(.sleeping));
            while (true) {
                const keys = try pass.next();
                if (keys.len == 0) break;
                var ids: [batch_max]u64 = undefined;
                for (keys, ids[0..keys.len]) |key, *entity| entity.* = store.Key.id(key.slice());
                try self.wakeAll(ids[0..keys.len]);
            }
            if (self.sleeping != 0) return error.Corrupt;
            assert(self.boxedCount() == 0);
            return;
        }
        const space = &self.deps.entities.places.space;
        for (self.rousing[0..self.rousing_count]) |slot| {
            // Woken already, or the slot another's since.
            const boxed = space.boxOf(slot) orelse continue;
            if (!self.kinds.has(boxed.kind)) continue;
            _ = space.unbox(slot);
            self.waking[self.waking_count] = slot;
            self.waking_count += 1;
        }
        // Those due join them.
        try space.takeDue(self.now, self.kinds, self.waking, &self.waking_count);
    }

    /// A projectile as it is after a tick: a sleeper on its way along its plan, or where its sleep
    /// ends, which its record holds.
    fn present(self: *const Projectiles, stored: Projectile, tick: u64) Projectile {
        _ = self;
        var projectile = stored;
        if (!projectile.asleep) return projectile;
        const ends_at = if (projectile.synced) projectile.wake_at else projectile.wake_at - 1;
        if (tick >= ends_at) return projectile;
        projectile.restart();
        var at = projectile.slept_at + 1;
        while (at <= tick) : (at += 1) drift(&projectile);
        return projectile;
    }

    /// A projectile takes its place in the space, or moves to it, as every entity keeps one: what
    /// tracking answers by while it is awake. Asleep, it keeps the place it fell asleep at, which
    /// its sweep stands for.
    fn locate(self: *Projectiles, slot: u32, projectile: *const Projectile) !void {
        const space = &self.deps.entities.places.space;
        // Awake, its box is no longer where it is: one due and not boxed again is taken back.
        _ = space.unbox(slot);
        const shape: entities.space.Shape = .{ .kind = self.entity_types[@backingInt(projectile.kind)], .half_width = half_width, .height = height };
        if (space.atSlot(slot)) |placed| {
            if (placed.world == projectile.world and std.meta.eql(placed.entry.position, projectile.position)) return;
            return space.move(slot, projectile.world, projectile.position);
        }
        try space.insert(projectile.id, projectile.world, projectile.position, shape);
    }

    /// A sleeper as it is at the end of the last tick. Woken when due, it is already: its record
    /// holds the state its sleep ends in. Woken early, it flies on from where it fell asleep.
    fn awaken(self: *const Projectiles, projectile: *Projectile) void {
        assert(projectile.asleep and self.now <= projectile.wake_at and self.now > projectile.slept_at);
        assert(!(projectile.synced and self.now == projectile.wake_at));
        projectile.asleep = false;
        const synced = projectile.synced;
        projectile.synced = false;
        if (self.now == projectile.wake_at and !synced) return;
        projectile.restart();
        var at = projectile.slept_at + 1;
        while (at < self.now) : (at += 1) drift(projectile);
    }

    /// Sleepers without claims, after a restart: each catches up and ticks from now on.
    fn wakeAll(self: *Projectiles, ids: []const u64) !void {
        try self.hold(ids);
        for (self.held[0..self.held_count]) |*held| {
            const projectile = held.projectile;
            // Only marked sleepers are queued.
            if (!projectile.asleep or !projectile.marked) return error.Corrupt;
            self.awaken(projectile);
            projectile.marked = false;
        }
        try self.settle();
    }

    /// Before an explosion lists those it reaches: sleepers that may be in its box wake where they
    /// are now, so it finds them there and pushes them as vanilla's pushes the flying. Those woken
    /// to take their turns this tick but not yet come to them wake as well, as their places are
    /// still where they fell asleep.
    fn settleNear(raw: *anyopaque, world: u32, box: body.Box) anyerror!void {
        const self: *Projectiles = @ptrCast(@alignCast(raw));
        if (!self.active or self.sleeping == 0) return;
        assert(self.held_count == 0);
        var slots: [batch_max]u32 = undefined;
        var count: usize = 0;
        for (self.waking[0..self.waking_count]) |slot| {
            if (!self.recordAt(slot).asleep) continue;
            slots[count] = slot;
            count += 1;
            if (count == slots.len) {
                try self.wakeNow(slots[0..count]);
                count = 0;
            }
        }
        if (count != 0) try self.wakeNow(slots[0..count]);
        const Gather = struct {
            space: *const entities.Space,
            slots: *[batch_max]u32,
            count: *usize,
            pub fn visit(found: @This(), index: u32) bool {
                if (found.count.* == found.slots.len) return false;
                found.slots[found.count.*] = found.space.boxAt(index).slot;
                found.count.* += 1;
                return true;
            }
        };
        const space = &self.deps.entities.places.space;
        // Each pass wakes those it found, which leaves them unboxed: the next finds the rest.
        while (true) {
            count = 0;
            const complete = space.eachBox(world, .{ .low = box.min, .high = box.max }, 0, self.kinds, Gather{ .space = space, .slots = &slots, .count = &count }, true);
            if (count != 0) try self.wakeNow(slots[0..count]);
            if (complete) return;
        }
    }

    /// Sleepers woken in the middle of the tick, as they are then: one whose turn has passed as
    /// its tick left it, to take its next turn next tick, the rest as the last tick left them, to
    /// take their turns this tick still.
    fn wakeNow(self: *Projectiles, slots: []const u32) !void {
        var ids: [batch_max]u64 = undefined;
        for (slots, ids[0..slots.len]) |slot, *entity| entity.* = self.deps.entities.directory.entry(slot).id;
        try self.holdSlots(ids[0..slots.len], slots);
        for (self.held[0..self.held_count]) |*held| {
            const projectile = held.projectile;
            assert(projectile.asleep and projectile.marked);
            wakeAs(projectile, if (self.tick_order.hadTurn(held.slot)) self.now else self.now - 1);
            projectile.marked = false;
        }
        try self.settle();
    }

    /// A sleeper as it is after tick `through`, which its sleep reaches: back where it fell asleep,
    /// then drifted a tick at a time.
    fn wakeAs(projectile: *Projectile, through: u64) void {
        assert(projectile.asleep and through >= projectile.slept_at);
        assert(through <= if (projectile.synced) projectile.wake_at else projectile.wake_at - 1);
        projectile.asleep = false;
        projectile.synced = false;
        projectile.restart();
        var at = projectile.slept_at + 1;
        while (at <= through) : (at += 1) drift(projectile);
    }

    /// The record of a projectile in a slot, as memory keeps it.
    fn recordAt(self: *Projectiles, slot: u32) *Projectile {
        const kept = self.records.table.ref(slot).field("record");
        return @ptrCast(kept.bytes[0..@sizeOf(Projectile)]);
    }

    /// A projectile as an explosion finds it, awake as `settleNear` left it. One in the ground is
    /// passed by: AbstractArrow.push moves none, and the motion its hurt sends is none.
    fn lookExploded(raw: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self: *Projectiles = @ptrCast(@alignCast(raw));
        const projectile = self.recordAt(slot);
        assert(!projectile.asleep);
        if (projectile.removed or projectile.in_ground) return null;
        // EntityType's eye height for arrows, spectral arrows and tridents.
        return .{ .position = projectile.position, .box = self.boxOf(projectile), .eye_y = projectile.position[1] + @as(f64, @as(f32, 0.13)) };
    }

    /// Projectile.hurtServer, which marks it hurt for its motion to be sent, then
    /// AbstractArrow.push.
    fn hitExploded(raw: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self: *Projectiles = @ptrCast(@alignCast(raw));
        assert(self.held_count == 0);
        try self.holdSlots(&.{self.deps.entities.directory.entry(slot).id}, &.{slot});
        const held = &self.held[0];
        for (&held.projectile.velocity, hit.direction) |*axis, direction| axis.* += direction * hit.strength;
        held.projectile.impulse = true;
        self.pushed += 1;
        self.noteChanges(held);
        try self.settle();
        return null;
    }

    /// Where a sleeper is after each tick, as `drift` would take it.
    const Motion = struct { position: [3]f64, velocity: [3]f64, yaw: f32, pitch: f32, shake: u8 };

    /// The states `drift` takes a projectile through, up to `ticks` of them or until it would
    /// fall past `floor`, worked out together: the motions first, as they do not depend on its
    /// facing, then every tick's facing at once, a vector of them at a time, then the easing
    /// toward them.
    /// Each lane does what `turn` does alone, so the states are those of `drift` bit for bit.
    const plan_lanes = std.simd.suggestVectorLength(f64) orelse 1;

    /// Each tick's motion as it begins, by axis, a vector's worth past the last, and the angles
    /// it turns toward: kept on the plugin, as safety fills fresh ones every time.
    const PlanScratch = struct {
        xs: [update_interval + plan_lanes]f64,
        ys: [update_interval + plan_lanes]f64,
        zs: [update_interval + plan_lanes]f64,
        yaws: [update_interval + plan_lanes]f32,
        pitches: [update_interval + plan_lanes]f32,
    };

    fn plan(projectile: *const Projectile, ticks: usize, floor: f64, out: *[update_interval + 1]Motion, scratch: *PlanScratch, low: *[3]f64, high: *[3]f64) usize {
        assert(ticks <= update_interval);
        const lanes = plan_lanes;
        const V = @Vector(lanes, f64);
        const P = @Vector(3, f64);
        const xs = &scratch.xs;
        const ys = &scratch.ys;
        const zs = &scratch.zs;
        out[0] = .{ .position = projectile.position, .velocity = projectile.velocity, .yaw = projectile.yaw, .pitch = projectile.pitch, .shake = projectile.shake };
        var v = projectile.velocity;
        var at = projectile.position;
        var least: P = at;
        var most: P = at;
        var count: usize = 0;
        while (count < ticks) {
            const next: [3]f64 = .{ at[0] + v[0], at[1] + v[1], at[2] + v[2] };
            if (next[1] < floor) break;
            xs[count] = v[0];
            ys[count] = v[1];
            zs[count] = v[2];
            v = .{ v[0] * air_drag, v[1] * air_drag - gravity, v[2] * air_drag };
            at = next;
            out[count + 1].position = at;
            out[count + 1].velocity = v;
            // Positions are finite: a plain compare, not @min's care for NaN, in the chain.
            const here: P = at;
            least = @select(f64, here < least, here, least);
            most = @select(f64, here > most, here, most);
            count += 1;
        }
        low.* = least;
        high.* = most;
        // The lanes past the last are only filled, so the table is read in bounds.
        @memset(xs[count..][0..lanes], 0);
        @memset(ys[count..][0..lanes], 0);
        @memset(zs[count..][0..lanes], 0);
        const yaws = &scratch.yaws;
        const pitches = &scratch.pitches;
        const degrees: V = @splat(57.2957763671875);
        var first: usize = 0;
        while (first < count) : (first += lanes) {
            const x: V = xs[first..][0..lanes].*;
            const y: V = ys[first..][0..lanes].*;
            const z: V = zs[first..][0..lanes].*;
            const horizontal = @sqrt(x * x + z * z);
            const yaw: @Vector(lanes, f32) = @floatCast(mth.atan2Many(lanes, x, z) * degrees);
            const pitch: @Vector(lanes, f32) = @floatCast(mth.atan2Many(lanes, y, horizontal) * degrees);
            yaws[first..][0..lanes].* = yaw;
            pitches[first..][0..lanes].* = pitch;
        }
        for (0..count) |index| {
            out[index + 1].pitch = eased(out[index].pitch, pitches[index]);
            out[index + 1].yaw = eased(out[index].yaw, yaws[index]);
            out[index + 1].shake = out[index].shake -| 1;
        }
        return count;
    }

    /// One tick of a sleeper, as `trace`, `step` and `replicate` go with nothing near it: the
    /// shake wears off, it turns toward its motion, moves by it, and air and gravity slow it.
    fn drift(projectile: *Projectile) void {
        if (projectile.shake > 0) projectile.shake -= 1;
        projectile.in_ground_time = 0;
        const motion = projectile.velocity;
        turn(projectile, motion, false);
        for (&projectile.position, motion) |*axis, delta| axis.* += delta;
        scale(&projectile.velocity, air_drag);
        projectile.velocity[1] -= gravity;
    }

    /// After its tick, a flying projectile with nothing near its path until its next update
    /// sleeps until then: each tick's path is clear of blocks that affect it, no entity is within
    /// reach of the paths, no player's view of it changes, and nothing is owed to viewers. Its
    /// record takes the state its sleep ends in, and keeps where it began for an early wake.
    fn lull(self: *Projectiles, held: *Held) !void {
        const projectile = held.projectile;
        // Awake, `wake_at` is when it may next try: one that could not sleep tries again later.
        if (!self.sleep or self.now < projectile.wake_at) return;
        projectile.wake_at = self.now + retry_ticks;
        if (!moves(projectile) or (projectile.kind == .trident and projectile.loyalty > 0)) return;
        if (projectile.in_water or projectile.fire_ticks > 0 or !projectile.left_owner or projectile.impulse or projectile.data_changed) return;
        // It wakes by its next update tick at the latest, which ticks as any other.
        const until: u64 = @intCast(update_interval - @rem(self.age(projectile), update_interval));
        if (until < 3) return;
        const bounds = try self.heightOf(projectile.world);
        // Its states tick by tick, as far as it stays above the void.
        // Kept between calls, as safety fills a fresh one every time.
        const states = &self.plan_states;
        var low: [3]f64 = undefined;
        var high: [3]f64 = undefined;
        // Through its update tick, if all of it is clear: then it wakes only to send the update.
        var ticks: u64 = plan(projectile, @intCast(until), @floatFromInt(bounds.minimum - 64), states, &self.plan_scratch, &low, &high);
        const planned = ticks;
        // Clear all at once, most often; else as far as each tick's path is.
        if (!try self.clear(projectile.world, low, high)) {
            var clear_ticks: u64 = 0;
            while (clear_ticks < ticks and try self.clear(projectile.world, states[clear_ticks].position, states[clear_ticks + 1].position)) clear_ticks += 1;
            ticks = clear_ticks;
        }
        // As far as nothing could be hit: it sleeps up to the first tick its path comes near a body,
        // and what moves near it later wakes it.
        if (ticks != planned) boundStates(states, ticks, &low, &high);
        // What `low` and `high` bound.
        var bounded = ticks;
        ticks = @min(ticks, try self.untilNear(projectile.world, states, ticks, low, high));
        if (ticks < 2) return;
        // Seen alike by every player all along, as tracking answers for the box of its path, and
        // within the columns a box may reach; else along half of it.
        const slot = held.slot;
        while (ticks >= 2) : (ticks /= 2) {
            // A shorter sleep passes through less.
            if (ticks != bounded) {
                boundStates(states, ticks, &low, &high);
                bounded = ticks;
            }
            if (entities.Space.boxFits(.{ .low = low, .high = high }, half_width) and try self.settled(slot, projectile.world, .{ .low = low, .high = high })) break;
        }
        if (ticks < 2) return;
        const synced = ticks == until;
        const wake_at = if (synced) self.now + until else self.now + ticks + 1;
        // Swept where its feet go: what comes near wakes it, and tracking answers by the box.
        if (!try self.deps.entities.places.space.box(slot, projectile.world, .{ .low = low, .high = high }, half_width, height, self.now, wake_at)) return;
        const end = &states[ticks];
        projectile.start_position = projectile.position;
        projectile.start_velocity = projectile.velocity;
        projectile.start_yaw = projectile.yaw;
        projectile.start_pitch = projectile.pitch;
        projectile.start_shake = projectile.shake;
        projectile.position = end.position;
        projectile.velocity = end.velocity;
        projectile.yaw = end.yaw;
        projectile.pitch = end.pitch;
        projectile.shake = end.shake;
        projectile.asleep = true;
        projectile.marked = true;
        projectile.slept_at = self.now;
        projectile.wake_at = wake_at;
        projectile.synced = synced;
    }

    /// The box of the positions of `states` through `ticks`.
    fn boundStates(states: *const [update_interval + 1]Motion, ticks: u64, low: *[3]f64, high: *[3]f64) void {
        low.* = states[0].position;
        high.* = states[0].position;
        for (states[1 .. ticks + 1]) |*state| for (0..3) |axis| {
            low[axis] = @min(low[axis], state.position[axis]);
            high[axis] = @max(high[axis], state.position[axis]);
        };
    }

    /// Ticks between tries to sleep for a projectile that could not.
    const retry_ticks = 10;

    /// findTarget's swept box over paths within a box of positions, and a little more.
    fn claimed(low: [3]f64, high: [3]f64) entities.Feet {
        const reach = half_width + 1 + 0.5;
        return .{
            .low = .{ low[0] - reach, low[1] - 1.5, low[2] - reach },
            .high = .{ high[0] + reach, high[1] + height + 1.5, high[2] + reach },
        };
    }

    /// Whether every player sees a projectile anywhere its feet go in a box as clients have it now.
    fn settled(self: *Projectiles, slot: u32, world: u32, box: entities.Feet) !bool {
        const tracking = self.tracking orelse return true;
        return tracking.settled(slot, world, box, half_width, height);
    }

    /// The box around each world's players, worked out once a tick; with more worlds than room,
    /// the last stands for all the rest by covering everything.
    /// Every projectile as it stands at the end of the tick, sleepers as their ticks would have
    /// left them, for a test to hold sleeping to ticking.
    /// A copy of the projectile with a uuid, if it is in memory.
    pub fn find(self: *Projectiles, uuid: u128) !?Projectile {
        for (self.recordIds()) |entity| {
            const kept = (try self.records.get(entity)).?;
            var projectile: Projectile = undefined;
            @memcpy(std.mem.asBytes(&projectile), kept.bytes[0..@sizeOf(Projectile)]);
            if (projectile.uuid == uuid) return projectile;
        }
        return null;
    }

    /// The uuids of the projectiles in memory, into `output`.
    pub fn uuids(self: *Projectiles, output: []u128) ![]u128 {
        var count: usize = 0;
        for (self.recordIds()) |entity| {
            if (count == output.len) break;
            const kept = (try self.records.get(entity)).?;
            const projectile: *const Projectile = @ptrCast(kept.bytes[0..@sizeOf(Projectile)]);
            output[count] = projectile.uuid;
            count += 1;
        }
        return output[0..count];
    }

    pub fn digest(self: *Projectiles) !u64 {
        return self.digestAs(false);
    }

    /// As `digest`, its times counted back or on from now: alike for a run whose projectiles all
    /// stood still out of memory a while, at the ticks that follow it.
    pub fn relativeDigest(self: *Projectiles) !u64 {
        return self.digestAs(true);
    }

    fn digestAs(self: *Projectiles, relative: bool) !u64 {
        var hasher = std.hash.Wyhash.init(0);
        {
            for (self.recordIds()) |entity| {
                const kept = (try self.records.get(entity)).?;
                var projectile: Projectile = undefined;
                @memcpy(std.mem.asBytes(&projectile), kept.bytes[0..@sizeOf(Projectile)]);
                // A sleeper holds the state it wakes in; before then, it is on its way there.
                // A sleeper holds the state its sleep ends in: after its last tick asleep, or
                // after its update tick when it sleeps through that too.
                const ends_at = if (!projectile.asleep) 0 else if (projectile.synced) projectile.wake_at else projectile.wake_at - 1;
                if (projectile.asleep and self.now < ends_at) {
                    projectile.restart();
                    var at = projectile.slept_at + 1;
                    while (at <= self.now) : (at += 1) drift(&projectile);
                }
                projectile.forgetSleep();
                if (relative) {
                    projectile.born_at = self.now -% projectile.born_at;
                    if (projectile.landed_at != 0) projectile.landed_at = self.now -% projectile.landed_at;
                    if (projectile.despawn_at != 0) projectile.despawn_at -%= self.now;
                }
                // Field by field: padding holds whatever the bytes held.
                inline for (@typeInfo(Projectile).@"struct".field_names) |name| {
                    // A save's marks are not its state.
                    if (comptime (std.mem.eql(u8, name, "saved_at") or std.mem.eql(u8, name, "saved_run") or std.mem.eql(u8, name, "kept_as"))) continue;
                    hasher.update(std.mem.asBytes(&@field(projectile, name)));
                }
            }
        }
        return hasher.final();
    }

    pub fn sleepingCount(self: *const Projectiles) usize {
        return self.sleeping;
    }

    /// PersistentProjectileEntity's drags, floats widened as applyDrag(float) widens them.
    const air_drag: f64 = @as(f32, 0.99);
    const gravity: f64 = 0.05;

    fn waterDrag(projectile: *const Projectile) f64 {
        return if (projectile.kind == .trident) @as(f32, 0.99) else @as(f32, 0.6);
    }

    fn scale(velocity: *[3]f64, by: f64) void {
        for (velocity) |*axis| axis.* *= by;
    }

    /// The rotation a tick eases a fifth of the way toward the motion it began with, in float,
    /// with MathHelper.atan2; a returning trident faces back along it.
    fn turn(projectile: *Projectile, motion: [3]f64, back: bool) void {
        const horizontal = @sqrt(motion[0] * motion[0] + motion[2] * motion[2]);
        const yaw: f32 = @floatCast(if (back) mth.atan2(-motion[0], -motion[2]) * 57.2957763671875 else mth.atan2(motion[0], motion[2]) * 57.2957763671875);
        const pitch: f32 = @floatCast(mth.atan2(motion[1], horizontal) * 57.2957763671875);
        projectile.pitch = eased(projectile.pitch, pitch);
        projectile.yaw = eased(projectile.yaw, yaw);
    }

    /// ProjectileEntity.updateRotation.
    fn eased(last: f32, target: f32) f32 {
        var from = last;
        while (target - from < -180) from -= 360;
        while (target - from >= 180) from += 360;
        return mth.lerp(0.2, from, target);
    }

    /// Ticks since launch, as Entity.age counts them: stuck ones age too.
    fn age(self: *const Projectiles, projectile: *const Projectile) i64 {
        assert(self.now >= projectile.born_at);
        return @intCast(self.now - projectile.born_at);
    }

    fn indexOf(self: *const Projectiles, held: *const Held) usize {
        const index = (@intFromPtr(held) - @intFromPtr(self.held.ptr)) / @sizeOf(Held);
        assert(index < self.held_count);
        return index;
    }

    /// The reads of a batch's moves, in section order so the window holds what the next one
    /// needs: whether each is in water, which slows it first, and the first block in its path.
    /// They read alone, so their order changes nothing; the moves themselves go in tick order.
    fn trace(self: *Projectiles) !void {
        var count: usize = 0;
        for (self.held[0..self.held_count], 0..) |*held, index| {
            self.traces[index] = null;
            held.affected = false;
            const projectile = held.projectile;
            if (held.quick or !moves(projectile)) continue;
            // The move is the motion the tick begins with; water slows only the next.
            const v = projectile.velocity;
            self.motions[index] = v;
            // Nothing that affects it around its path: no water to be in, no block to meet.
            const to: [3]f64 = .{ projectile.position[0] + v[0], projectile.position[1] + v[1], projectile.position[2] + v[2] };
            if (try self.clear(projectile.world, projectile.position, to)) {
                if (self.age(projectile) > 1) projectile.in_water = false;
                continue;
            }
            held.affected = true;
            const at = projectile.position;
            const section: [3]i64 = .{ @divFloor(mth.floor(at[0]), 16), @divFloor(mth.floor(at[1]), 16), @divFloor(mth.floor(at[2]), 16) };
            self.order[count] = .{ .index = @intCast(index), .key = @as(u64, projectile.world) << 60 ^ @as(u64, @bitCast(section[0] & 0xfffff)) << 40 ^ @as(u64, @bitCast(section[2] & 0xfffff)) << 20 ^ @as(u64, @bitCast(section[1] & 0xfffff)) };
            count += 1;
        }
        std.mem.sortUnstable(Order, self.order[0..count], {}, Order.before);
        for (self.order[0..count]) |entry| {
            const projectile = self.held[entry.index].projectile;
            // Entity.baseTick's water state, which vanilla reads a tick later: not yet on the first.
            if (self.age(projectile) > 1) projectile.in_water = self.watery.isSet(try self.blockAt(projectile.world, projectile.position));
            const v = self.motions[entry.index];
            if (projectile.in_water) {
                clearFire(projectile);
                scale(&projectile.velocity, waterDrag(projectile));
            }
            const from = projectile.position;
            const length = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
            self.traces[entry.index] = if (length > 0) try self.clipMove(projectile.world, from, v) else null;
        }
    }

    /// A stuck trident counts its time in the ground, and falls if its block went.
    fn rest(self: *Projectiles, projectile: *Projectile) !void {
        projectile.in_ground_time += 1;
        const fell = fell: {
            if (!projectile.loose) break :fell false;
            projectile.loose = false;
            const now = try self.blockAt(projectile.world, .{ @floatFromInt(projectile.stuck[0]), @floatFromInt(projectile.stuck[1]), @floatFromInt(projectile.stuck[2]) });
            if (now == projectile.stuck_state) break :fell false;
            self.fall(projectile);
            break :fell true;
        };
        // tickDespawn: a minute in the ground, unless a loyal trident waits for its owner.
        if (!fell and !(projectile.pickup == .allowed and projectile.loyalty > 0)) {
            projectile.life += 1;
            if (projectile.life >= 1200) projectile.removed = true;
        }
        // Entity.applyEffectsFromBlocks where it rests, while it is alive, which changes nothing
        // on what does not burn where nothing acts.
        if (projectile.removed or try self.restsQuiet(projectile)) return;
        try self.blockEffects(projectile, projectile.position, projectile.position);
    }

    /// Not burning, where no fluid or block acts on it: its rest changes nothing of it but its
    /// despawn count, so it may park.
    fn restsQuiet(self: *Projectiles, projectile: *const Projectile) !bool {
        if (projectile.fire_ticks != 0) return false;
        const level = self.deps.mobs.level(projectile.world);
        return block_effects.quietAt(&level, projectile.position, half_width * 2, height);
    }

    /// Entity.clearFire, which clients see.
    fn clearFire(projectile: *Projectile) void {
        if (projectile.fire_ticks > 0) projectile.data_changed = true;
        projectile.fire_ticks = 0;
    }

    /// Entity.isInRain.
    fn inRain(self: *Projectiles, projectile: *const Projectile) !bool {
        const level = self.deps.mobs.level(projectile.world);
        return block_effects.inRain(self.deps.mobs.deps.rain, &level, projectile.position, height);
    }

    /// Entity.applyEffectsFromBlocks over a stretch of its move: fire and lava set it alight, water
    /// puts it out, bubble columns push it.
    fn blockEffects(self: *Projectiles, projectile: *Projectile, from: [3]f64, to: [3]f64) !void {
        const level = self.deps.mobs.level(projectile.world);
        const context: EffectsContext = .{ .projectiles = self, .level = &level, .projectile = projectile };
        const host: block_effects.Host(*const EffectsContext) = .{
            .context = &context,
            .level = &level,
            .scratch = &self.effects_work,
            .random = &self.effects_random,
            .level_random = self.deps.mobs.levelRandom(),
            .mob_griefing = self.deps.mobs.mobGriefing(),
            .rain = self.deps.mobs.deps.rain,
            .alive = EffectsAnswers.alive,
            .fire_immune = EffectsAnswers.fireImmune,
            .on_position = EffectsAnswers.onPosition,
            .hurt = EffectsAnswers.hurt,
            .play_sound = EffectsAnswers.playSound,
            .destroy_block = EffectsAnswers.destroyBlock,
            .lower_cauldron = EffectsAnswers.lowerCauldron,
        };
        // What an arrow never reads: how far it fell, how stuck and frozen it is.
        var fall_distance: f64 = 0;
        var stuck: [3]f64 = @splat(0);
        var ticks_frozen: i32 = 0;
        var in_powder_snow = false;
        const before = projectile.fire_ticks;
        _ = try block_effects.apply(*const EffectsContext, &host, .{
            .world = projectile.world,
            .position = to,
            .old_position = from,
            .on_ground = false,
            .removed = projectile.removed,
            .width = half_width * 2,
            .height = height,
            .velocity = &projectile.velocity,
            .fall_distance = &fall_distance,
            .stuck = &stuck,
            .fire_ticks = &projectile.fire_ticks,
            .ticks_frozen = &ticks_frozen,
            .in_powder_snow = &in_powder_snow,
        }, &.{.{ .from = from, .to = to, .original = null }});
        // Entity.setSharedFlagOnFire: clients see it burn or go out.
        if ((before > 0) != (projectile.fire_ticks > 0)) projectile.data_changed = true;
    }

    const EffectsContext = struct { projectiles: *Projectiles, level: *const body.Level, projectile: *Projectile };

    const EffectsAnswers = struct {
        fn alive(at: *const EffectsContext) bool {
            return !at.projectile.removed;
        }
        fn fireImmune(_: *const EffectsContext) anyerror!bool {
            return false;
        }
        /// Never asked: a projectile is never on the ground.
        fn onPosition(at: *const EffectsContext, _: f32) anyerror![3]i32 {
            const position = at.projectile.position;
            return .{ mth.floor(position[0]), mth.floor(position[1]), mth.floor(position[2]) };
        }
        /// AbstractArrow.hurtServer: what blocks deal does not hurt it.
        fn hurt(_: *const EffectsContext, _: @import("vanilla_bodies").damage_types.DamageType, _: f32) anyerror!bool {
            return false;
        }
        fn playSound(at: *const EffectsContext, made: block_effects.Sound, volume: f32, pitch: f32) void {
            const name = switch (made) {
                .generic_burn => "minecraft:entity.generic.burn",
                .generic_extinguish_fire => "minecraft:entity.generic.extinguish_fire",
                .honey_block_slide => "minecraft:block.honey_block.slide",
            };
            at.projectiles.sound(at.projectile, name, volume, pitch);
        }
        fn destroyBlock(at: *const EffectsContext, position: [3]i32) anyerror!void {
            return at.projectiles.deps.mobs.deps.block_edits.destroyBlock(at.level.world, position);
        }
        fn lowerCauldron(at: *const EffectsContext, position: [3]i32) anyerror!void {
            return at.projectiles.deps.mobs.deps.block_edits.lowerCauldron(at.level.world, position);
        }
    };

    /// AbstractArrow.startFalling.
    fn fall(self: *Projectiles, projectile: *Projectile) void {
        const random = self.random.random();
        projectile.in_ground = false;
        for (&projectile.velocity) |*axis| axis.* *= random.float(f64) * 0.2;
        projectile.life = 0;
        projectile.data_changed = true;
        projectile.impulse = true;
    }

    /// stepMoveAndHit: the nearest block in the path, and before it the nearest living thing,
    /// which a piercing arrow passes through to the next.
    fn move(self: *Projectiles, projectile: *Projectile, traced: ?Traced, v: [3]f64, affected: bool) !void {
        const from = projectile.position;
        var block = traced;
        var end: [3]f64 = if (block) |hit| hit.location else .{ from[0] + v[0], from[1] + v[1], from[2] + v[2] };
        // World.getCollisionsIncludingWorldBorder: a way out through the border meets it there.
        var against_border = false;
        const bounds = self.deps.world_border.bounds(projectile.world);
        if (bounds.contains(from[0], from[2]) and !bounds.contains(end[0], end[2])) {
            const clamped = bounds.clamp(end[0], end[2]);
            end = .{ clamped[0], end[1], clamped[1] };
            block = null;
            against_border = true;
        }
        var start = from;
        var passes: usize = 0;
        while (passes < 8) : (passes += 1) {
            const target = (try self.findTarget(projectile, start, end)) orelse break;
            projectile.position = target.at;
            if (affected or projectile.fire_ticks != 0) try self.blockEffects(projectile, start, target.at);
            const went_through = try self.hitTarget(projectile, target.target);
            projectile.impulse = true;
            if (projectile.removed or !went_through) return;
            start = target.at;
        }
        projectile.position = end;
        if (affected or projectile.fire_ticks != 0) try self.blockEffects(projectile, start, end);
        if (block) |hit| {
            const changed = try self.hitBlock(projectile, hit);
            self.land(projectile, hit);
            // AbstractArrow.lastState is what it hit: a block its hit changed drops it next tick.
            if (changed) projectile.loose = true;
        }
        // ProjectileDeflection.SIMPLE: back it comes at half the speed, turned about.
        if (against_border) {
            for (&projectile.velocity) |*axis| axis.* *= -0.5;
            projectile.yaw += 170.0 + self.random.random().float(f32) * 20.0;
            projectile.impulse = true;
        }
    }

    /// Runs an enchantment hook with the weapon a projectile came from, from its own slot.
    fn withWeapon(self: *Projectiles, projectile: *const Projectile, comptime hook: anytype, target_type: u32, amount: f32) !f32 {
        if (!projectile.has_weapon) return amount;
        const weapon = (try self.deps.inventories.get(.{ .owner = projectile.uuid, .index = 1 })).stack orelse return error.Corrupt;
        const pinned = try self.deps.items.acquire(weapon);
        defer pinned.release();
        self.scratch.reset();
        const attack = try attack_effects.Attack.start(.{
            .effects = &self.deps.enchantments.effects,
            .item_tags = &self.deps.items.deps.definitions.tags,
            .registries = &self.deps.client.client,
            .damage_type = if (projectile.kind == .trident) "minecraft:trident" else "minecraft:arrow",
            .attacker = if (projectile.owner_mob == 0) &self.deps.players.records[projectile.owner] else null,
            .location = if (projectile.owner_mob == 0) null else self.mobOwnerLocation(projectile),
            .direct_type = self.entity_types[@backingInt(projectile.kind)],
            .direct = false,
            .random = self.random.random(),
            .scratch = &self.scratch,
        });
        return hook(&attack, pinned.view, target_type, amount);
    }

    fn hitSound(projectile: *const Projectile) []const u8 {
        return switch (projectile.hit_sound) {
            .arrow => "minecraft:entity.arrow.hit",
            .crossbow => "minecraft:item.crossbow.hit",
        };
    }

    /// BlockBehaviour.onProjectileHit, which a burning projectile sets off: TNT primes, an unlit
    /// campfire, candle or candle cake lights. Whether the block it hit changed.
    fn hitBlock(self: *Projectiles, projectile: *const Projectile, hit: Traced) !bool {
        if (projectile.fire_ticks <= 0) return false;
        const position: chunks.Position = .{ .x = hit.cell[0], .y = hit.cell[1], .z = hit.cell[2] };
        if (self.deps.tnt.isBlock(hit.state)) {
            if (!self.mayInteract(projectile)) return false;
            try self.deps.tnt.projectileHit(projectile.world, position, self.ownerUuid(projectile));
        } else if (self.deps.fire_starters.litState(hit.state)) |lit| {
            // CampfireBlock asks whether it may act there, candles do not.
            if (self.deps.fire_starters.isCampfire(hit.state) and !self.mayInteract(projectile)) return false;
            // AbstractCandleBlock.setLit and CampfireBlock: flags 11.
            try self.deps.mobs.deps.world_blocks.set(projectile.world, &.{.{ .position = position, .state = lit }}, .{ .immediate = true });
        } else return false;
        return try self.blockAt(projectile.world, .{ @floatFromInt(hit.cell[0]), @floatFromInt(hit.cell[1]), @floatFromInt(hit.cell[2]) }) != hit.state;
    }

    /// Projectile.mayInteract: a player's always may here, a mob's as the mobGriefing rule says,
    /// and one with no owner may.
    fn mayInteract(self: *Projectiles, projectile: *const Projectile) bool {
        if (projectile.owner_mob == 0) return true;
        if (self.mobOwner(projectile) == null) return true;
        return self.deps.mobs.mobGriefing();
    }

    /// Projectile.getOwner as a living entity's uuid, while it is there.
    fn ownerUuid(self: *Projectiles, projectile: *const Projectile) ?u128 {
        if (projectile.owner_mob != 0) return if (self.mobOwner(projectile)) |mob| mob.entity.uuid else null;
        if (!self.ownerPresent(projectile)) return null;
        return self.deps.players.records[projectile.owner].uuid;
    }

    /// AbstractArrow.onHitBlock: it backs out of the face a little and stays.
    fn land(self: *Projectiles, projectile: *Projectile, hit: Traced) void {
        // It keeps the way it last faced.
        for (&projectile.position, projectile.velocity) |*axis, motion| axis.* -= @as(f64, @floatFromInt(std.math.sign(motion))) * 0.05000000074505806;
        projectile.velocity = @splat(0);
        projectile.in_ground = true;
        projectile.stuck = hit.cell;
        projectile.stuck_state = hit.state;
        projectile.shake = 7;
        projectile.landed_at = self.now;
        self.landed_at = self.now;
        projectile.critical = false;
        projectile.pierce = 0;
        projectile.pierced_count = 0;
        projectile.impulse = true;
        projectile.data_changed = true;
        const random = self.random.random();
        if (projectile.kind == .trident) self.sound(projectile, "minecraft:item.trident.hit_ground", 1, 1) else self.sound(projectile, hitSound(projectile), 1, 1.2 / (random.float(f32) * 0.2 + 0.9));
    }

    /// The mob that shot a projectile, while it is in the projectile's world.
    fn mobOwner(self: *Projectiles, projectile: *const Projectile) ?@import("mob.zig").Mob {
        if (projectile.owner_mob == 0) return null;
        const mob = (self.deps.mobs.byId(projectile.owner_mob) catch return null) orelse return null;
        return if (mob.motion.world == projectile.world) mob else null;
    }

    /// Where the mob that shot a projectile is, for effects that read it, or the projectile where
    /// the mob is gone.
    fn mobOwnerLocation(self: *Projectiles, projectile: *const Projectile) enchantment_effects.Location {
        const at = if (self.mobOwner(projectile)) |mob| mob.motion.position else projectile.position;
        return .{ .world = projectile.world, .position = .{ .x = at[0], .y = at[1], .z = at[2] } };
    }

    /// ProjectileEntity.getOwner: the player who threw it, while in its world.
    fn ownerPresent(self: *Projectiles, projectile: *const Projectile) bool {
        if (projectile.owner_mob != 0) return self.mobOwner(projectile) != null;
        const owner = &self.deps.players.records[projectile.owner];
        const generation = if (owner.handle) |handle| handle.generation else 0;
        return generation == projectile.owner_generation and owner.world == projectile.world;
    }

    /// Entity.dropStack: the projectile's stack as an item at its feet, `lift` up, moving as a new
    /// item does, from the level's random.
    fn dropStack(self: *Projectiles, projectile: *const Projectile, lift: f64) !void {
        const stack = (try self.deps.inventories.get(.{ .owner = projectile.uuid, .index = 0 })).stack orelse return error.Corrupt;
        const random = self.deps.mobs.levelRandom();
        const dx = random.nextDouble() * 0.2 - 0.1;
        const dz = random.nextDouble() * 0.2 - 0.1;
        const at: [3]f64 = .{ projectile.position[0], projectile.position[1] + lift, projectile.position[2] };
        _ = try self.deps.mobs.deps.dropped.create(projectile.world, at, .{ dx, 0.2, dz }, stack);
    }

    /// ThrownTrident's loyalty: it flies back to its owner's eyes through anything.
    fn comeBack(self: *Projectiles, projectile: *Projectile) !void {
        const owner = &self.deps.players.records[projectile.owner];
        // isOwnerAlive: an owner dead or spectating takes nothing back. The trident drops as an
        // item where it is, a tenth of a block up, if it could be picked up, and goes.
        const state = self.deps.player_states.of(owner);
        if (state.health <= 0 or state.gamemode == .spectator) {
            if (projectile.pickup == .allowed) try self.dropStack(projectile, 0.1);
            projectile.removed = true;
            return;
        }
        if (!projectile.returning) {
            projectile.returning = true;
            self.sound(projectile, "minecraft:item.trident.return", 10, 1);
            projectile.in_ground = false;
            projectile.data_changed = true;
        }
        const loyalty: f64 = @floatFromInt(projectile.loyalty);
        const eye: [3]f64 = .{ owner.position.x, owner.position.y + 1.62, owner.position.z };
        const toward: [3]f64 = .{ eye[0] - projectile.position[0], eye[1] - projectile.position[1], eye[2] - projectile.position[2] };
        projectile.position[1] += toward[1] * 0.015 * loyalty;
        const unit = mth.normalize(toward);
        for (&projectile.velocity, unit) |*axis, direction| axis.* = axis.* * 0.95 + direction * 0.05 * loyalty;
        // Then PersistentProjectileEntity.tick without clipping: it faces back along its motion,
        // passes through to where it leads, and air slows it, without gravity.
        const motion = projectile.velocity;
        projectile.in_ground_time = 0;
        if (projectile.in_water) scale(&projectile.velocity, waterDrag(projectile));
        turn(projectile, motion, true);
        for (&projectile.position, motion) |*axis, delta| axis.* += delta;
        if (!projectile.in_water) scale(&projectile.velocity, air_drag);
        projectile.impulse = true;
    }

    /// Who moved, joined or left since last tick.
    fn notice(self: *Projectiles) void {
        self.moved.unsetAll();
        for (self.deps.players.activeSlots()) |slot| {
            const player = &self.deps.players.records[slot];
            const now: Seen = .{ .generation = if (player.handle) |handle| handle.generation else 0, .world = player.world, .position = .{ player.position.x, player.position.y, player.position.z }, .stage = @backingInt(player.stage), .gamemode = @backingInt(self.deps.player_states.of(player).gamemode) };
            if (std.meta.eql(now, self.seen[slot])) continue;
            self.seen[slot] = now;
            self.moved.set(slot);
        }
    }

    /// Player.touch and AbstractArrow.playerTouch: a player whose box, grown by (1, 0.5, 1),
    /// meets a stuck projectile that stopped shaking picks it up, if it may. A player who stood
    /// still finds nothing new, but while an arrow stops shaking.
    fn collect(self: *Projectiles) !void {
        const maturing = self.now <= self.landed_at + 7;
        for (self.deps.players.activeSlots()) |slot| {
            if (!maturing and !self.moved.isSet(slot)) continue;
            const player = &self.deps.players.records[slot];
            if (player.stage != .ready) continue;
            const state = self.deps.player_states.of(player);
            if (state.gamemode == .spectator or state.health <= 0) continue;
            const at = player.position;
            const reach: body.Box = .{ .min = .{ at.x - 1.3, at.y - 0.5, at.z - 1.3 }, .max = .{ at.x + 1.3, at.y + 2.3, at.z + 1.3 } };
            const low: [2]i32 = .{ mth.floor(reach.min[0] - half_width) >> store.cell_shift, mth.floor(reach.min[2] - half_width) >> store.cell_shift };
            const high: [2]i32 = .{ mth.floor(reach.max[0] + half_width) >> store.cell_shift, mth.floor(reach.max[2] + half_width) >> store.cell_shift };
            var x = low[0];
            while (x <= high[0]) : (x += 1) {
                var z = low[1];
                while (z <= high[1]) : (z += 1) {
                    if (self.cellEmpty(player.world, x, z)) continue;
                    try self.collectCell(slot, player.world, x, z, reach, state.gamemode == .creative);
                }
            }
        }
    }

    /// The stuck projectiles in one cell within a player's reach, a batch at a time.
    fn collectCell(self: *Projectiles, slot: usize, world_id: u32, x: i32, z: i32, reach: body.Box, creative: bool) !void {
        var pass = store.Pass.init(&self.index, store.cell(world_id, x, z));
        var ids: [batch_max]u64 = undefined;
        while (true) {
            var count: usize = 0;
            while (count + store.Pass.batch <= ids.len) {
                const keys = try pass.next();
                if (keys.len == 0) break;
                for (keys) |key| {
                    const block = store.stuckBlock(key.slice());
                    if (@as(f64, @floatFromInt(block[1])) > reach.max[1] or @as(f64, @floatFromInt(block[1] + 1)) < reach.min[1]) continue;
                    ids[count] = store.Key.id(key.slice());
                    count += 1;
                }
            }
            if (count == 0) return;
            try self.hold(ids[0..count]);
            for (self.held[0..self.held_count]) |*held| {
                const projectile = held.projectile;
                if (self.now < projectile.landed_at + 7 or !self.boxOf(projectile).intersects(reach)) continue;
                if (projectile.kind == .trident and projectile.owner != slot) continue;
                try self.take(slot, held, creative);
            }
            try self.settle();
        }
    }

    fn take(self: *Projectiles, slot: usize, held: *Held, creative: bool) !void {
        const projectile = held.projectile;
        switch (projectile.pickup) {
            .disallowed => return,
            .creative_only => if (!creative) return,
            // Inventory.add: all of it, or it stays.
            .allowed => {
                const stack = (try self.deps.inventories.get(.{ .owner = projectile.uuid, .index = 0 })).stack orelse return error.Corrupt;
                if (!try self.deps.menus.giveStack(slot, stack)) return;
            },
        }
        // Its pickup, for those who have it, before it goes for them.
        if (self.pickup_count < self.pickups.len) {
            self.pickups[self.pickup_count] = .{ .slot = held.slot, .collector = entity_effects.playerId(slot) };
            self.pickup_count += 1;
        }
        projectile.removed = true;
    }

    /// What replication is told of a projectile's tick: its data changed or it was pushed, and
    /// it is looked at; its interval, which ServerEntity sends on, replication keeps itself.
    fn noteChanges(self: *Projectiles, held: *Held) void {
        const projectile = held.projectile;
        if (projectile.data_changed or projectile.impulse) self.replicated.insert(held.slot);
        if (projectile.impulse) self.impulses.insert(held.slot);
        if (self.met_body) self.uncertain.insert(held.slot);
        self.met_body = false;
        projectile.data_changed = false;
        projectile.impulse = false;
    }

    /// A player took a projectile: its pickup goes to whoever has it.
    pub const Taken = struct { slot: u32, collector: i32 };
    const pickups_max = 1024;

    /// A projectile as clients are shown it: where its plan has it now, a sleeper too.
    pub const Shown = struct {
        uuid: u128,
        entity_type: u32,
        owner: i32,
        position: [3]f64,
        velocity: [3]f64,
        yaw: f32,
        pitch: f32,
        in_ground: bool,
        data: Data,
        /// Ticks since it was shot, which its update interval counts from.
        age: u64,
    };

    pub fn shown(self: *Projectiles, slot: u32) !?Shown {
        const entity = self.deps.entities.directory.entry(slot).id;
        const kept = (try self.records.get(entity)) orelse return null;
        var stored: Projectile = undefined;
        @memcpy(std.mem.asBytes(&stored), kept.bytes[0..@sizeOf(Projectile)]);
        const projectile = self.present(stored, self.now);
        return .{
            .uuid = projectile.uuid,
            .entity_type = self.entity_types[@backingInt(projectile.kind)],
            .owner = if (projectile.owner_mob == 0) entity_effects.playerId(projectile.owner) else self.deps.entities.networkOf(projectile.owner_mob) orelse 0,
            .position = projectile.position,
            .velocity = projectile.velocity,
            .yaw = projectile.yaw,
            .pitch = projectile.pitch,
            .in_ground = projectile.in_ground,
            .data = self.dataOf(&projectile),
            .age = @intCast(self.age(&projectile)),
        };
    }

    /// Whether a slot holds a projectile, for replication's visits.
    pub fn holds(self: *const Projectiles, slot: u32) bool {
        return self.records.ours(slot);
    }

    /// How many projectiles are in the world, flying or stuck.
    pub fn activeCount(self: *const Projectiles) usize {
        return @intCast(self.count);
    }

    /// How many tick: those flying, and tridents.
    pub fn tickingCount(self: *const Projectiles) usize {
        return @intCast(self.ticking);
    }

    fn entityType(name: []const u8) !u32 {
        return @intCast(registry.entityId(name) orelse return error.UnknownEntity);
    }

    /// Water, and the blocks that hold it.
    /// Blocks without a collision shape that still do something to a projectile inside them.
    /// Erring towards more only costs time: their space is looked at block by block.
    const affecting_blocks = [_][]const u8{
        "minecraft:water",         "minecraft:lava",          "minecraft:bubble_column",
        "minecraft:fire",          "minecraft:soul_fire",     "minecraft:cobweb",
        "minecraft:nether_portal", "minecraft:end_portal",    "minecraft:end_gateway",
        "minecraft:tripwire",      "minecraft:powder_snow",   "minecraft:sweet_berry_bush",
        "minecraft:wither_rose",   "minecraft:kelp",          "minecraft:kelp_plant",
        "minecraft:seagrass",      "minecraft:tall_seagrass", "minecraft:pointed_dripstone",
        "minecraft:scaffolding",   "minecraft:light",         "minecraft:structure_void",
    };

    pub const affecting: u8 = 1;

    fn affectingStates(allocator: std.mem.Allocator) ![]u8 {
        const states = try allocator.alloc(u8, registry.block_state_names.len);
        for (registry.block_state_names, states, 0..) |name, *property, state| {
            const shape = game_data.registry.collision_shapes[game_data.registry.block_state_collision_shape[state]];
            const block = name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len];
            const special = for (affecting_blocks) |listed| {
                if (std.mem.eql(u8, block, listed)) break true;
            } else false;
            const pressing = std.mem.endsWith(u8, block, "_pressure_plate") or std.mem.endsWith(u8, block, "_button");
            const wet = std.mem.indexOf(u8, name, "waterlogged=true") != null;
            property.* = if (shape.count > 0 or special or pressing or wet) affecting else 0;
        }
        return states;
    }

    fn wetStates(allocator: std.mem.Allocator) !std.DynamicBitSetUnmanaged {
        var set = try std.DynamicBitSetUnmanaged.initEmpty(allocator, registry.block_state_names.len);
        for (registry.block_state_names, 0..) |name, state| {
            const wet = std.mem.startsWith(u8, name, "minecraft:water[") or std.mem.indexOf(u8, name, "waterlogged=true") != null or
                std.mem.startsWith(u8, name, "minecraft:bubble_column") or std.mem.startsWith(u8, name, "minecraft:kelp") or std.mem.indexOf(u8, name, "seagrass") != null;
            if (wet) set.set(state);
        }
        return set;
    }

    /// Projectile.shoot's rotation: it faces the way it moves.
    fn face(projectile: *Projectile) void {
        const v = projectile.velocity;
        const horizontal = @sqrt(v[0] * v[0] + v[2] * v[2]);
        projectile.yaw = @floatCast(mth.atan2(v[0], v[2]) * 57.2957763671875);
        projectile.pitch = @floatCast(mth.atan2(v[1], horizontal) * 57.2957763671875);
    }

    /// Projectile.applyOnProjectileSpawned for a weapon's enchantments: the ticks its shot burns,
    /// as Flame sets it alight, drawing from the random given.
    pub fn spawnedFire(self: *Projectiles, weapon: inventories.Stack, random: std.Random) !i32 {
        const pinned = try self.deps.items.acquire(weapon);
        defer pinned.release();
        var consequences: [8]enchantment_effects.Consequence = undefined;
        const count = try self.deps.enchantments.effects.projectileSpawned(pinned.view, random, &consequences);
        var ticks: i32 = 0;
        for (consequences[0..count]) |consequence| switch (consequence.action) {
            // Ignite.apply: igniteForSeconds, so Flame's 100 is a hundred seconds.
            .ignite_seconds => |seconds| ticks = @max(ticks, @as(i32, @intFromFloat(@floor(seconds * 20.0)))),
            .damage, .item_damage => {},
        };
        return ticks;
    }

    /// RandomSource.triangle from a projectile's random: the mode, give or take the deviation.
    pub fn triangle(self: *Projectiles, mode: f64, deviation: f64) f64 {
        const random = self.random.random();
        return mode + deviation * (random.float(f64) - random.float(f64));
    }

    /// Projectile.getMovementToShoot: the direction with a little spread, at a speed.
    pub fn aim(self: *Projectiles, direction: [3]f64, speed: f64, inaccuracy: f64) [3]f64 {
        const unit = mth.normalize(direction);
        const random = self.random.random();
        var result: [3]f64 = undefined;
        for (0..3) |axis| result[axis] = (unit[axis] + 0.0172275 * inaccuracy * (random.float(f64) - random.float(f64))) * speed;
        return result;
    }

    /// Whether a projectile moves this tick, rather than resting or flying home.
    fn moves(projectile: *const Projectile) bool {
        if (projectile.in_ground) return false;
        return !(projectile.kind == .trident and projectile.loyalty > 0 and (projectile.dealt_damage or projectile.returning));
    }

    /// What a projectile meets: a mob, a player, a boat, or primed TNT, whose hurtServer takes
    /// nothing so the projectile bounces off.
    const Target = union(enum) { mob: u32, player: usize, boat: u32, tnt: u32 };

    /// What a projectile may hit beside players: every pickable kind, Entity.isPickable.
    fn bodies(self: *const Projectiles) entities.Kinds {
        return self.deps.mobs.deps.collisions.pickable.without(.of(&.{Players.entityKind()}));
    }
    const Found = struct { target: Target, at: [3]f64 };

    /// ProjectileUtil.getEntityHitResult: what the path from `from` to `to` enters of what a
    /// projectile can hit, each box grown by the margin a projectile gains as it flies. Of the
    /// pickable things the level finds, in its order, the nearest, the first of equals.
    fn findTarget(self: *Projectiles, projectile: *const Projectile, from: [3]f64, to: [3]f64) !?Found {
        // In float, as vanilla grows boxes by it.
        const margin: f64 = @max(@as(f32, 0), @min(@as(f32, 0.3), @as(f32, @floatFromInt(self.age(projectile) - 2)) / 20.0));
        const low: [3]f64 = .{ @min(from[0], to[0]) - half_width - 1, @min(from[1], to[1]) - 1, @min(from[2], to[2]) - half_width - 1 };
        const high: [3]f64 = .{ @max(from[0], to[0]) + half_width + 1, @max(from[1], to[1]) + height + 1, @max(from[2], to[2]) + half_width + 1 };
        var search: Search = .{ .projectiles = self, .projectile = projectile, .from = from, .to = to, .margin = margin };
        try self.deps.mobs.deps.collisions.each(projectile.world, .{ .min = low, .max = high }, body.no_slot, .pickable, .{ .context = &search, .visit = Search.visit });
        return search.best;
    }

    const Search = struct {
        projectiles: *Projectiles,
        projectile: *const Projectile,
        from: [3]f64,
        to: [3]f64,
        margin: f64,
        best: ?Found = null,
        best_distance: f64 = std.math.inf(f64),

        fn visit(context: *anyopaque, entry: entities.space.Entry, box: body.Box) anyerror!bool {
            const search: *Search = @ptrCast(@alignCast(context));
            const projectiles = search.projectiles;
            const projectile = search.projectile;
            const target = projectiles.targetAt(entry);
            if (!try projectiles.meetable(projectile, target)) return false;
            // Not its owner, which it leaves at once and seldom turns back to.
            if (!try projectiles.isOwner(projectile, target)) projectiles.met_body = true;
            if (!try projectiles.mayHitTarget(projectile, target)) return false;
            const distance = clip.boxClip(grown(box, search.margin), search.from, search.to) orelse return false;
            if (distance < search.best_distance) {
                search.best_distance = distance;
                search.best = .{ .target = target, .at = along(search.from, search.to, distance) };
            }
            return false;
        }
    };

    /// Whether a target is the projectile's own shooter.
    fn isOwner(self: *const Projectiles, projectile: *const Projectile, target: Target) !bool {
        return switch (target) {
            .player => |other| projectile.owner_mob == 0 and other == projectile.owner,
            .mob => |slot| projectile.owner_mob != 0 and (try self.deps.mobs.inSlot(slot)).entity.id == projectile.owner_mob,
            .boat, .tnt => false,
        };
    }
    /// What a pickable entity in a slot is to a projectile.
    fn targetAt(self: *const Projectiles, entry: entities.space.Entry) Target {
        const mobs = self.deps.mobs;
        if (entry.shape.kind == Players.entityKind()) return .{ .player = Players.playerOfEntity(self.deps.entities.directory.entry(entry.slot).id) };
        if (mobs.boats) |boats| if (boats.kinds.has(entry.shape.kind)) return .{ .boat = entry.slot };
        if (entry.shape.kind == self.tnt_type) return .{ .tnt = entry.slot };
        assert(mobs.kinds.has(entry.shape.kind));
        return .{ .mob = entry.slot };
    }

    /// Entity.canBeHitByProjectile of what is pickable: alive as well, a player playing.
    fn meetable(self: *Projectiles, projectile: *const Projectile, target: Target) !bool {
        return switch (target) {
            .mob => |slot| (try self.deps.mobs.inSlot(slot)).alive(),
            .boat, .tnt => true,
            .player => |other| self.playing(projectile, other),
        };
    }

    /// The rest of Projectile.canHitEntity: not one it pierced, and for a player the owner's rules.
    fn mayHitTarget(self: *Projectiles, projectile: *const Projectile, target: Target) !bool {
        return switch (target) {
            // Projectile.canHitEntity: not the mob that shot it, before it left.
            .mob => |slot| !(try self.isOwner(projectile, target) and !projectile.left_owner) and !self.pierced(projectile, (try self.deps.mobs.inSlot(slot)).entity.id),
            .boat, .tnt => |slot| !self.pierced(projectile, self.deps.entities.directory.entry(slot).id),
            .player => |other| self.mayHit(projectile, other),
        };
    }

    /// A player a projectile may meet: in its world, playing and alive, no spectator.
    fn playing(self: *Projectiles, projectile: *const Projectile, other: usize) bool {
        const player = &self.deps.players.records[other];
        if (player.world != projectile.world or player.stage != .ready or player.handle == null) return false;
        const state = self.deps.player_states.of(player);
        return state.gamemode != .spectator and state.health > 0;
    }

    /// The rest of canHitEntity for a player who is playing: not its owner before it left, one
    /// the owner may harm, and not one it pierced already.
    fn mayHit(self: *const Projectiles, projectile: *const Projectile, other: usize) bool {
        // A mob's shot hits any player: Player.canHarmPlayer is between players.
        if (projectile.owner_mob != 0) return !self.pierced(projectile, @as(u64, @intCast(other + 1)) << 48);
        if (other == projectile.owner and !projectile.left_owner) return false;
        if (other != projectile.owner and !self.deps.damage.configuration.pvp) return false;
        return !self.pierced(projectile, @as(u64, @intCast(other + 1)) << 48);
    }

    fn pierced(_: *const Projectiles, projectile: *const Projectile, key: u64) bool {
        return std.mem.indexOfScalar(u64, projectile.pierced[0..projectile.pierced_count], key) != null;
    }

    /// AbstractArrow.onHitEntity and ThrownTrident's: the hit and what follows it. Returns
    /// whether the projectile goes on through, as a piercing arrow does.
    fn hitTarget(self: *Projectiles, projectile: *Projectile, target: Target) !bool {
        const key: u64 = switch (target) {
            .mob => |index| (try self.deps.mobs.inSlot(index)).entity.id,
            .player => |other| @as(u64, @intCast(other + 1)) << 48,
            .boat, .tnt => |index| self.deps.entities.directory.entry(index).id,
        };
        if (projectile.pierce > 0) {
            if (projectile.pierced_count >= projectile.pierce + 1) {
                projectile.removed = true;
                return false;
            }
            projectile.pierced[projectile.pierced_count] = key;
            projectile.pierced_count += 1;
        }
        const amount = try self.damageAmount(projectile, target);
        const landed = try self.hurt(projectile, target, amount);
        if (target == .tnt) self.tnt_hits += 1;
        if (projectile.kind == .trident) {
            projectile.dealt_damage = true;
            self.reverse(projectile);
            for (&projectile.velocity, [3]f64{ 0.02, 0.2, 0.02 }) |*axis, factor| axis.* *= factor;
            self.sound(projectile, "minecraft:item.trident.hit", 1, 1);
            return false;
        }
        if (!landed) {
            self.reverse(projectile);
            for (&projectile.velocity) |*axis| axis.* *= 0.2;
            const v = projectile.velocity;
            if (v[0] * v[0] + v[1] * v[1] + v[2] * v[2] < 1.0e-7) projectile.removed = true;
            return false;
        }
        try self.knockback(projectile, target);
        const random = self.random.random();
        self.sound(projectile, hitSound(projectile), 1, 1.2 / (random.float(f32) * 0.2 + 0.9));
        if (projectile.pierce == 0) projectile.removed = true;
        return projectile.pierce > 0;
    }

    /// The damage of a hit: an arrow's grows with its speed and a critical one's by chance; a
    /// trident's is its own. Power and Impaling come from the weapon.
    fn damageAmount(self: *Projectiles, projectile: *const Projectile, target: Target) !f32 {
        const base: f64 = if (projectile.kind == .trident) 8.0 else projectile.base_damage;
        const target_type = switch (target) {
            .mob => |index| self.deps.mobs.traits((try self.deps.mobs.inSlot(index)).entity.species).entity_type,
            .player => self.player_type,
            .boat, .tnt => |index| self.deps.entities.directory.entry(index).kind,
        };
        const enchanted = try self.withWeapon(projectile, struct {
            fn call(attack: *const attack_effects.Attack, weapon: ?item_data.View, kind: u32, amount: f32) !f32 {
                return attack.damage(weapon, kind, amount);
            }
        }.call, target_type, @floatCast(base));
        if (projectile.kind == .trident) return enchanted;
        // The damage stays a double but where the weapon's enchantments had it as a float.
        const damage: f64 = if (projectile.has_weapon) enchanted else base;
        const v = projectile.velocity;
        const speed: f32 = @floatCast(@sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]));
        var dealt: i64 = @intFromFloat(@ceil(std.math.clamp(@as(f64, speed) * damage, 0, 2147483647.0)));
        if (projectile.critical) dealt = @min(dealt + self.random.random().intRangeLessThan(i64, 0, @divTrunc(dealt, 2) + 2), std.math.maxInt(i32));
        return @floatFromInt(dealt);
    }

    fn hurt(self: *Projectiles, projectile: *Projectile, target: Target, amount: f32) !bool {
        const owner = projectile.owner;
        const v = projectile.velocity;
        const damage_type: @import("mob.zig").DamageType = if (projectile.kind == .trident) .trident else .arrow;
        // DamageSources.arrow: caused by the mob that shot it, or, where it is gone, the arrow.
        const shooter = if (projectile.owner_mob != 0) self.mobOwner(projectile) else null;
        switch (target) {
            .mob => |index| {
                const mob = try self.deps.mobs.inSlot(index);
                if (projectile.fire_ticks > 0) self.deps.mobs.ignite(mob, 5);
                // The push follows the projectile's motion, as calculateHorizontalHurtKnockbackDirection.
                const source: [3]f64 = .{ mob.motion.position[0] - v[0], mob.motion.position[1], mob.motion.position[2] - v[2] };
                if (projectile.owner_mob != 0) return self.deps.mobs.hurt(mob, .{ .type = damage_type, .mob_attacker = if (shooter) |by| by.entity.id else null, .source = source }, amount);
                return self.deps.mobs.hurt(mob, .{ .type = damage_type, .attacker = @intCast(owner), .source = source }, amount);
            },
            .player => |other| {
                if (projectile.fire_ticks > 0) try self.deps.damage.ignite(other, 5);
                const direct = self.networkId(projectile) + 1;
                if (projectile.owner_mob != 0) {
                    const cause = if (shooter) |by| (self.deps.entities.networkOf(by.entity.id) orelse return error.Corrupt) + 1 else direct;
                    return self.deps.damage.hurt(other, .{ .type = damage_type, .cause_id = cause, .direct_id = direct, .knockback = .{ v[0], v[2] }, .piercing = projectile.pierce > 0, .by_mob = shooter != null, .cause_type = if (shooter) |by| self.deps.mobs.traits(by.entity.species).entity_type else null }, amount);
                }
                const cause = entity_effects.playerId(owner) + 1;
                return self.deps.damage.hurt(other, .{ .type = damage_type, .attacker = owner, .cause_id = cause, .direct_id = direct, .knockback = .{ v[0], v[2] }, .piercing = projectile.pierce > 0 }, amount);
            },
            // VehicleEntity.hurtServer, whose shooter in creative breaks it without a drop.
            .boat => |index| {
                const boats = self.deps.mobs.boats.?;
                if (projectile.fire_ticks > 0) boats.ignite(index, 5);
                if (projectile.owner_mob != 0) return boats.hurt(index, amount, .world);
                const thrower = &self.deps.players.records[owner];
                const creative = thrower.handle != null and self.deps.player_states.of(thrower).gamemode == .creative;
                return boats.hurt(index, amount, .{ .player = .{ .slot = owner, .creative = creative } });
            },
            // PrimedTnt.hurtServer: nothing, and the fire it would have caught is put back.
            .tnt => return false,
        }
    }

    /// AbstractArrow.doKnockback: Punch pushes along the flight.
    fn knockback(self: *Projectiles, projectile: *Projectile, target: Target) !void {
        const kind = switch (target) {
            .mob => |index| self.deps.mobs.traits((try self.deps.mobs.inSlot(index)).entity.species).entity_type,
            .player => self.player_type,
            // AbstractArrow.doKnockback is for the living alone.
            .boat, .tnt => return,
        };
        const strength = try self.withWeapon(projectile, struct {
            fn call(attack: *const attack_effects.Attack, weapon: ?item_data.View, target_type: u32, amount: f32) !f32 {
                return attack.knockback(weapon, target_type, amount);
            }
        }.call, kind, 0);
        if (strength <= 0) return;
        const v = projectile.velocity;
        const flat = mth.normalize(.{ v[0], 0, v[2] });
        switch (target) {
            .mob => |index| {
                const mob = try self.deps.mobs.inSlot(index);
                const resistance = self.deps.mobs.traits(mob.entity.species).attribute(.knockback_resistance);
                const push = @as(f64, strength) * 0.6 * @max(0, 1 - resistance);
                mob.motion.velocity = .{ mob.motion.velocity[0] + flat[0] * push, mob.motion.velocity[1] + 0.1, mob.motion.velocity[2] + flat[2] * push };
                mob.entity.has_impulse = true;
            },
            .player => |other| try self.deps.damage.knockback(other, @as(f64, strength) * 0.6, -flat[0], -flat[2]),
            // Returned before the strength was asked.
            .boat, .tnt => unreachable,
        }
    }

    /// ProjectileDeflection.REVERSE: back the way it came, turned about.
    fn reverse(self: *Projectiles, projectile: *Projectile) void {
        for (&projectile.velocity) |*axis| axis.* *= -0.5;
        projectile.yaw += 170 + self.random.random().float(f32) * 20;
    }

    /// checkLeftOwner: the owner's box, grown by one, no longer meets the swept box.
    fn leftOwner(self: *Projectiles, projectile: *const Projectile) bool {
        var box: body.Box = undefined;
        var world: u32 = undefined;
        if (projectile.owner_mob != 0) {
            // A mob gone is left.
            const mob = self.mobOwner(projectile) orelse return true;
            box = living.box(self.deps.mobs, mob);
            world = mob.motion.world;
        } else {
            const owner = &self.deps.players.records[projectile.owner];
            const at = owner.position;
            box = .{ .min = .{ at.x - 0.3, at.y, at.z - 0.3 }, .max = .{ at.x + 0.3, at.y + 1.8, at.z + 0.3 } };
            world = owner.world;
        }
        const own = self.boxOf(projectile);
        const v = projectile.velocity;
        const swept: body.Box = .{
            .min = .{ @min(own.min[0], own.min[0] + v[0]) - 1, @min(own.min[1], own.min[1] + v[1]) - 1, @min(own.min[2], own.min[2] + v[2]) - 1 },
            .max = .{ @max(own.max[0], own.max[0] + v[0]) + 1, @max(own.max[1], own.max[1] + v[1]) + 1, @max(own.max[2], own.max[2] + v[2]) + 1 },
        };
        return world != projectile.world or !swept.intersects(box);
    }

    fn boxOf(_: *const Projectiles, projectile: *const Projectile) body.Box {
        const at = projectile.position;
        return .{ .min = .{ at[0] - half_width, at[1], at[2] - half_width }, .max = .{ at[0] + half_width, at[1] + height, at[2] + half_width } };
    }

    /// One block, as every body reads it.
    fn blockAt(self: *Projectiles, world: u32, at: [3]f64) !u16 {
        const level = self.deps.levels.level(world);
        return level.state(mth.floor(at[0]), mth.floor(at[1]), mth.floor(at[2]));
    }

    /// ProjectileUtil.getHitResultOnMoveVector's Level.clip: the block a move meets first,
    /// through collision shapes and no fluids.
    fn clipMove(self: *Projectiles, world: u32, from: [3]f64, v: [3]f64) !?Traced {
        const level = self.deps.levels.level(world);
        const to: [3]f64 = .{ from[0] + v[0], from[1] + v[1], from[2] + v[2] };
        const hit = try clip.clip(&level, from, to, .collider, .none, .{ .bottom = from[1] }) orelse return null;
        return .{ .location = hit.location, .cell = hit.cell, .state = try level.state(hit.cell[0], hit.cell[1], hit.cell[2]) };
    }

    /// Whether no block of 4x4x4 within a block of the box from `from` to `to` holds anything that
    /// affects a projectile: then a trace between them meets nothing and neither end is in water.
    fn clear(self: *Projectiles, world: u32, from: [3]f64, to: [3]f64) !bool {
        var low: [3]i32 = undefined;
        var high: [3]i32 = undefined;
        for (0..3) |axis| {
            const a = @min(from[axis], to[axis]);
            const b = @max(from[axis], to[axis]);
            // Far or strange paths are looked at block by block.
            if (!std.math.isFinite(a) or !std.math.isFinite(b) or b - a > 128 or @abs(a) > 30_000_000 or @abs(b) > 30_000_000) return false;
            low[axis] = mth.floor(a) - 1;
            high[axis] = mth.floor(b) + 1;
        }
        const bounds = try self.heightOf(world);
        var sy = low[1] >> 4;
        while (sy <= high[1] >> 4) : (sy += 1) {
            if (sy * 16 >= bounds.maximum or sy * 16 + 15 < bounds.minimum) continue;
            var sx = low[0] >> 4;
            while (sx <= high[0] >> 4) : (sx += 1) {
                var sz = low[2] >> 4;
                while (sz <= high[2] >> 4) : (sz += 1) {
                    const section: chunks.Section = .{ .world = world, .x = sx, .y = sy, .z = sz };
                    const wanted = blocksWithin(section, low, high);
                    if (wanted & try self.occupancy(section) != 0) return false;
                }
            }
        }
        return true;
    }

    /// The blocks of 4x4x4 of a section that a box of cells reaches.
    fn blocksWithin(section: chunks.Section, low: [3]i32, high: [3]i32) u64 {
        const base: [3]i32 = .{ section.x * 16, section.y * 16, section.z * 16 };
        var span: [3][2]u6 = undefined;
        for (0..3) |axis| {
            span[axis] = .{ @intCast(@divFloor(@max(low[axis] - base[axis], 0), 4)), @intCast(@divFloor(@min(high[axis] - base[axis], 15), 4)) };
        }
        const row = (@as(u64, 0xf) >> @intCast(3 - (span[0][1] - span[0][0]))) << span[0][0];
        var result: u64 = 0;
        var y = span[1][0];
        while (y <= span[1][1]) : (y += 1) {
            var z = span[2][0];
            while (z <= span[2][1]) : (z += 1) result |= row << (y * 16 + z * 4);
        }
        return result;
    }

    /// A section's blocks of 4x4x4 that hold what affects projectiles, read once until edited.
    fn occupancy(self: *Projectiles, section: chunks.Section) !u64 {
        if (self.space.get(section)) |mask| return mask;
        const loaded = self.deps.levels.deps.world_blocks;
        // What is not in memory holds nothing yet, and is looked at again.
        const place = loaded.place(section.world, section.x, section.y, section.z) orelse return 0;
        loaded.view(place).copy(&self.section_states);
        const mask = try chunks.occupancy.of(.{ .dense = @ptrCast(&self.section_states) }, self.affecting_states, affecting);
        self.space.put(section, mask);
        return mask;
    }

    /// A world's blocks from `minimum` up to, but not, `maximum`.
    const Height = struct { minimum: i32, maximum: i32 };

    /// The block a move met: where, which, and what stands there.
    const Traced = struct { location: [3]f64, cell: [3]i32, state: u16 };

    fn heightOf(self: *Projectiles, world: u32) !Height {
        if (self.height_world == world) return self.world_height;
        const dimension = (self.deps.worlds.get(world) orelse return error.UnknownWorld).dimension;
        const minimum = dimension.minimumSection() * 16;
        self.world_height = .{ .minimum = minimum, .maximum = minimum + @as(i32, @intCast(dimension.sectionCount() * 16)) };
        self.height_world = world;
        return self.world_height;
    }

    fn dataOf(_: *const Projectiles, projectile: *const Projectile) Data {
        return .{
            .critical = projectile.critical,
            .pierce = projectile.pierce,
            .burning = projectile.fire_ticks > 0,
            .in_ground = projectile.in_ground,
            .trident = if (projectile.kind == .trident) .{ .loyalty = projectile.loyalty, .foil = projectile.foil } else null,
        };
    }

    fn sound(self: *Projectiles, projectile: *const Projectile, name: []const u8, volume: f32, pitch: f32) void {
        self.effects.sound(projectile.world, .{ .x = projectile.position[0], .y = projectile.position[1], .z = projectile.position[2] }, name, .neutral, volume, pitch, @bitCast(self.random.next()), null);
    }
};

fn angle(value: f32) i8 {
    return @bitCast(@as(u8, @intFromFloat(@mod(@floor(@as(f64, value) * 256.0 / 360.0), 256.0))));
}

/// The box around boxes, or none for none.
fn grown(box: body.Box, margin: f64) body.Box {
    return .{ .min = .{ box.min[0] - margin, box.min[1] - margin, box.min[2] - margin }, .max = .{ box.max[0] + margin, box.max[1] + margin, box.max[2] + margin } };
}

fn along(from: [3]f64, to: [3]f64, fraction: f64) [3]f64 {
    return .{ from[0] + (to[0] - from[0]) * fraction, from[1] + (to[1] - from[1]) * fraction, from[2] + (to[2] - from[2]) * fraction };
}

/// Projectiles' records: a row each in the arrows' table, in the tick order's sequence, those
/// parked or frozen in its dormant part. Read and written through the directory by id.
const Records = struct {
    entities: *entities.Entities,
    table: Table,

    const Row = struct { record: Projectiles.Record };
    const Table = entities.KindTable(Row);

    fn init(allocator: std.mem.Allocator, owner: *entities.Entities) !Records {
        return .{ .entities = owner, .table = try .init(allocator, &owner.pool, &owner.directory) };
    }

    /// Walked by the tick order and maintained at the end of each tick, for every kind of
    /// projectile. Called once it is where it stays.
    fn register(self: *Records, kinds: []const u32) !void {
        for (kinds) |kind| try self.entities.addTable(kind, &self.table.core);
    }

    fn ours(self: *const Records, slot: u32) bool {
        const entry = self.entities.directory.entry(slot);
        return entry.block != entities.directory.none and self.entities.places.order.cores[entry.kind] == &self.table.core;
    }

    fn slotOf(self: *const Records, entity: u64) ?u32 {
        const slot = self.entities.directory.slotOf(entity) orelse return null;
        return if (self.ours(slot)) slot else null;
    }

    fn contains(self: *const Records, entity: u64) bool {
        return self.slotOf(entity) != null;
    }

    fn count(self: *const Records) usize {
        return self.table.standingCount();
    }

    /// A projectile's record where it lies, good until the tick's end.
    fn ptr(self: *const Records, entity: u64) !?*Projectiles.Record {
        return self.table.ref(self.slotOf(entity) orelse return null).field("record");
    }

    fn get(self: *const Records, entity: u64) !?Projectiles.Record {
        return (try self.ptr(entity) orelse return null).*;
    }

    /// A record kept again, for a projectile that has one.
    fn put(self: *Records, entity: u64, value: Projectiles.Record) !void {
        (try self.ptr(entity) orelse return error.Corrupt).* = value;
    }

    /// A projectile comes into memory and joins the tick order last: walked, or asleep there, or
    /// asleep long, its row dormant.
    fn add(self: *Records, entity: u64, kind: u32, value: Projectiles.Record, state: enum { walked, asleep, dormant }) !void {
        const slot = try self.entities.enter(entity, kind);
        errdefer self.entities.leave(slot);
        const order = &self.entities.places.order;
        _ = try order.joinSlot(slot);
        switch (state) {
            .walked => {},
            .asleep => order.sleepSlot(slot),
            .dormant => order.sleepLongSlot(slot),
        }
        try self.table.add(slot, .{ .record = value }, state == .dormant);
    }

    fn remove(self: *Records, entity: u64) void {
        const slot = self.slotOf(entity) orelse return;
        self.unplace(slot, entity);
        self.table.remove(slot);
        self.entities.leave(slot);
    }

    /// A projectile leaving memory leaves its place, or its sweep.
    fn unplace(self: *Records, slot: u32, entity: u64) void {
        _ = self.entities.places.space.unbox(slot);
        self.entities.places.space.remove(entity);
    }

    fn ids(self: *const Records, output: []u64) []u64 {
        return self.table.idsInto(output);
    }

    /// Every projectile leaves memory.
    fn clear(self: *Records) void {
        var at: usize = 0;
        while (at < self.entities.directory.high()) : (at += 1) {
            const slot: u32 = @intCast(at);
            if (self.entities.directory.entry(slot).id == 0 or !self.ours(slot)) continue;
            self.unplace(slot, self.entities.directory.entry(slot).id);
            self.table.remove(slot);
            self.entities.leave(slot);
        }
        self.table.clear();
    }
};

test "a frozen column's key gives the column back and sorts by world, x and z" {
    const columns = [_]DomainColumn{
        .{ .world = 0, .x = std.math.minInt(i32), .z = 5 },
        .{ .world = 0, .x = -1, .z = std.math.maxInt(i32) },
        .{ .world = 0, .x = 0, .z = std.math.minInt(i32) },
        .{ .world = 0, .x = 0, .z = -1 },
        .{ .world = 0, .x = 0, .z = 0 },
        .{ .world = 1, .x = std.math.minInt(i32), .z = 0 },
    };
    for (columns, 0..) |column, at| {
        try std.testing.expectEqual(column, columnOfKey(columnKey(column)));
        if (at > 0) try std.testing.expect(columnKey(columns[at - 1]) < columnKey(column));
    }
}
