//! Falling blocks, as vanilla 1.21.8's FallingBlock and FallingBlockEntity: a block whose class
//! falls looks, a few ticks after it is placed or a neighbour changes, at what is below it, and
//! where that is free it becomes a falling block entity, which falls until it lands as the block
//! again or breaks into its item. Which blocks fall, and after how long, is game data. What a
//! block does beyond falling, as it starts, lands or breaks, its own plugin registers.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const entities = @import("entities");
const records = @import("records");
const storage = @import("storage");
const inventories = @import("inventories");
const lightning_rod = @import("lightning_rod");
const ticks_module = @import("ticks").ticks;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const Effects = @import("vanilla_world").world_effects.Effects;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const item_data = @import("vanilla_items").item_data;
const Blocks = @import("vanilla_content").blocks.Blocks;
const state_names = @import("vanilla_content").state_names;
const replaceable = @import("vanilla_blocks").replaceable;
const explosions_module = @import("vanilla_blocks").explosions;
const bodies = @import("vanilla_bodies");
const entity_sync = @import("replication").entity_sync;

const Ticks = ticks_module.Ticks;
const Explosions = explosions_module.Explosions;
const Levels = bodies.levels.Levels;
const BlockEdits = bodies.block_edits.BlockEdits;
const Rain = bodies.rain.Rain;
const EntityCollisions = bodies.entity_collisions.EntityCollisions;
const hits = bodies.hits;
const Hits = hits.Hits;
const body = bodies.body;
const mth = bodies.mth;
const clip = bodies.clip;
const entity_move = bodies.entity_move;
const block_effects = bodies.block_effects;
const JavaRandom = bodies.java_random.JavaRandom;
const damage_types = bodies.damage_types;
const Box = body.Box;
const registry = game_data.registry;
const assert = std.debug.assert;

/// EntityType.FALLING_BLOCK: 0.98 by 0.98.
pub const box_size: f32 = 0.98;
/// FallingBlockEntity.getDefaultGravity.
const gravity = 0.04;

/// FallingBlockEntity's own: what it has beyond vanilla's Entity.
pub const Falling = struct {
    /// FallingBlockEntity.blockState.
    state: u16,
    /// FallingBlockEntity.time: ticks it has fallen.
    time: i32 = 0,
    drop_item: bool = true,
    cancel_drop: bool = false,
    /// FallingBlockEntity.hurtEntities and what it deals, which FallingBlock.falling sets.
    hurt_entities: bool = false,
    fall_damage_per_distance: f32 = 0,
    fall_damage_max: i32 = 40,
    /// DATA_START_POS: the block it fell from, which clients seed its look with.
    start: chunks.Position,
    /// Asleep along its path since the end of tick `slept_at`: its row holds it as it was then,
    /// and each tick since is a `drift`.
    asleep: bool = false,
    slept_at: u64 = 0,
};

/// A falling block in memory: its body, vanilla's Entity, and its own.
pub const Row = struct { body: entities.Body, entity: bodies.Entity, falling: Falling };

/// What a falling block keeps in the store beside its body, as FallingBlockEntity saves its
/// block, time and drops, and Entity its fall, fire, frost and ground.
pub const Saved = struct {
    pub const encoded_size = 46;
    state: u16,
    time: i32,
    drop_item: bool,
    cancel_drop: bool,
    hurt_entities: bool,
    fall_damage_per_distance: f32,
    fall_damage_max: i32,
    start: chunks.Position,
    fall_distance: f64,
    fire_ticks: i16,
    on_ground: bool,

    pub fn of(row: Row) Saved {
        const falling = row.falling;
        return .{
            .state = falling.state,
            .time = falling.time,
            .drop_item = falling.drop_item,
            .cancel_drop = falling.cancel_drop,
            .hurt_entities = falling.hurt_entities,
            .fall_damage_per_distance = falling.fall_damage_per_distance,
            .fall_damage_max = falling.fall_damage_max,
            .start = falling.start,
            .fall_distance = row.entity.fall_distance,
            .fire_ticks = @intCast(std.math.clamp(row.entity.fire_ticks, std.math.minInt(i16), std.math.maxInt(i16))),
            .on_ground = row.body.on_ground,
        };
    }

    pub fn encode(self: Saved) [encoded_size]u8 {
        var bytes: [encoded_size]u8 = @splat(0);
        bytes[0] = 1;
        std.mem.writeInt(u16, bytes[1..3], self.state, .little);
        std.mem.writeInt(i32, bytes[3..7], self.time, .little);
        bytes[7] = @as(u8, @intFromBool(self.drop_item)) | @as(u8, @intFromBool(self.cancel_drop)) << 1 | @as(u8, @intFromBool(self.hurt_entities)) << 2 | @as(u8, @intFromBool(self.on_ground)) << 3;
        std.mem.writeInt(u32, bytes[8..12], @bitCast(self.fall_damage_per_distance), .little);
        std.mem.writeInt(i32, bytes[12..16], self.fall_damage_max, .little);
        std.mem.writeInt(i32, bytes[16..20], self.start.x, .little);
        std.mem.writeInt(i32, bytes[20..24], self.start.y, .little);
        std.mem.writeInt(i32, bytes[24..28], self.start.z, .little);
        std.mem.writeInt(u64, bytes[28..36], @bitCast(self.fall_distance), .little);
        std.mem.writeInt(i16, bytes[36..38], self.fire_ticks, .little);
        return bytes;
    }

    pub fn decode(bytes: []const u8) !Saved {
        if (bytes.len != encoded_size or bytes[0] != 1 or bytes[7] > 0xf) return error.CorruptFallingBlock;
        const state = std.mem.readInt(u16, bytes[1..3], .little);
        const per_distance: f32 = @bitCast(std.mem.readInt(u32, bytes[8..12], .little));
        const fall_distance: f64 = @bitCast(std.mem.readInt(u64, bytes[28..36], .little));
        if (state >= registry.block_state_names.len or !std.math.isFinite(per_distance) or !std.math.isFinite(fall_distance)) return error.CorruptFallingBlock;
        return .{
            .state = state,
            .time = std.mem.readInt(i32, bytes[3..7], .little),
            .drop_item = bytes[7] & 1 != 0,
            .cancel_drop = bytes[7] & 2 != 0,
            .hurt_entities = bytes[7] & 4 != 0,
            .on_ground = bytes[7] & 8 != 0,
            .fall_damage_per_distance = per_distance,
            .fall_damage_max = std.mem.readInt(i32, bytes[12..16], .little),
            .start = .{ .x = std.mem.readInt(i32, bytes[16..20], .little), .y = std.mem.readInt(i32, bytes[20..24], .little), .z = std.mem.readInt(i32, bytes[24..28], .little) },
            .fall_distance = fall_distance,
            .fire_ticks = std.mem.readInt(i16, bytes[36..38], .little),
        };
    }
};

/// A falling block that landed as its block: Fallable.onLand's arguments.
pub const Landing = struct {
    world: u32,
    position: chunks.Position,
    /// What landed, as it was placed.
    state: u16,
    /// What was there before.
    replaced: u16,
    /// The falling block's slot, gone at the tick's end.
    slot: u32,
};

/// What a block does beyond falling, which its plugin registers: FallingBlock.falling,
/// Fallable.onLand and onBrokenAfterFall, and the water check ConcretePowderBlock asks of
/// FallingBlockEntity.tick.
pub const Fallable = struct {
    context: *anyopaque,
    /// FallingBlock.falling: what it sets on the falling block as it starts to fall.
    falling: ?*const fn (context: *anyopaque, falling: *Falling) void = null,
    on_land: ?*const fn (context: *anyopaque, landing: Landing) anyerror!void = null,
    /// Fallable.onBrokenAfterFall: it broke instead of landing.
    on_broken: ?*const fn (context: *anyopaque, world: u32, position: chunks.Position, state: u16, slot: u32) anyerror!void = null,
    /// Its own updateShape, run before FallingBlock's: true where the block took another state,
    /// which then never looks below.
    shape: ?*const fn (context: *anyopaque, reaction: reactions.Reaction) anyerror!bool = null,
    /// Fallable.getFallDamageSource: what it deals where it hurts as it lands, else falling_block.
    damage: ?damage_types.DamageType = null,
    /// AnvilBlock.damage, for the anvil tag: the state an anvil chips to as it lands on what it
    /// hurts, none where it breaks.
    chip: ?*const fn (context: *anyopaque, state: u16) ?u16 = null,
    /// It lands where its path crosses a water source, and lands in water as if on the ground.
    hardens_in_water: bool = false,
};

pub const FallingBlocks = struct {
    pub const id = "minecraft:falling_blocks";
    pub const Configuration = struct {
        seed: u64 = 0x66616c6c,
        /// GameRules.RULE_DOENTITYDROPS.
        entity_drops: bool = true,
        /// Whether a falling block falling through clear air sleeps along its path. Off, every
        /// one ticks every tick, which is what sleeping must match.
        sleep: bool = true,
    };
    pub const Dependencies = struct {
        entities: *entities.Entities,
        ticks: *Ticks,
        world_blocks: *WorldBlocks,
        levels: *Levels,
        block_edits: *BlockEdits,
        rain: *Rain,
        collisions: *EntityCollisions,
        explosions: *Explosions,
        hits: *Hits,
        damage_types: *damage_types.DamageTypes,
        dropped: *ItemEntities,
        inventories: *inventories.Inventories,
        players: *Players,
        block_definitions: *Blocks,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
        syncs: *entity_sync.EntitySyncs,
    };

    const record_prefix = 0x46;
    pub const record_bytes = entities.encoded_bytes + Saved.encoded_size;

    deps: Dependencies,
    config: Configuration,
    kind: u32,
    kinds: entities.Kinds,
    falling: entities.KindTable(Row),
    places: *entities.Places,
    scratch: []entities.Id,
    seeds: std.Random.DefaultPrng,
    sound_seeds: std.Random.DefaultPrng,
    table: records.Table,
    column_reads: *entities.durable.Prefetch(record_bytes) = undefined,
    retired: []entities.Id,
    retired_count: usize = 0,
    /// What clients are sent of falling blocks.
    sync: *Sync = undefined,
    work: block_effects.Scratch = .{},
    effects: Effects,
    /// By block: the tick kind it falls by, for the blocks that fall.
    tick_kinds: []?ticks_module.Kind,
    /// By tick kind, from the first of ours: the block it ticks.
    kind_blocks: []u16,
    first_kind: ticks_module.Kind = 0,
    /// By block: what its plugin registered beyond falling.
    fallables: []?Fallable,
    /// By block: the item it breaks into, if any.
    items: []?u32,
    /// By block: the fire tag, which FallingBlock.isFree counts free.
    fire: []bool,
    moving_piston: u16,
    /// DamageTypes.fallingBlock.
    falling_block_damage: damage_types.DamageType,
    /// The ticks counted, which sleepers sleep by.
    now: u64 = 0,
    /// The tick order's count of passes when this tick was prepared: one more once its pass began.
    prepared_at: u32 = std.math.maxInt(u32),

    pub const allocate = init;

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*FallingBlocks {
        replaceable.prepare();
        const self = try allocator.create(FallingBlocks);
        const bound = deps.entities.directory.capacity();
        const kind: u32 = @intCast(registry.entityId("minecraft:falling_block") orelse return error.UnknownEntityType);
        const kinds: entities.Kinds = .of(&.{kind});
        var falling_count: usize = 0;
        for (0..registry.blocks.len) |block| falling_count += @intFromBool(game_data.physics.fallDelay(@intCast(block)) != null);
        self.* = .{
            .deps = deps,
            .config = config,
            .kind = kind,
            .kinds = kinds,
            .falling = try .init(allocator, &deps.entities.pool, &deps.entities.directory, kinds),
            .places = &deps.entities.places,
            .scratch = try allocator.alloc(entities.Id, bound),
            .seeds = .init(config.seed),
            .sound_seeds = .init(config.seed ^ 0x736f756e64),
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .retired = try allocator.alloc(entities.Id, bound),
            .effects = try .init(allocator, deps.players),
            .tick_kinds = try allocator.alloc(?ticks_module.Kind, registry.blocks.len),
            .kind_blocks = try allocator.alloc(u16, falling_count),
            .fallables = try allocator.alloc(?Fallable, registry.blocks.len),
            .items = try allocator.alloc(?u32, registry.blocks.len),
            .fire = try allocator.alloc(bool, registry.blocks.len),
            .moving_piston = state_names.block("minecraft:moving_piston") orelse return error.UnknownBlock,
            .falling_block_damage = try deps.damage_types.register("minecraft:falling_block"),
        };
        @memset(self.tick_kinds, null);
        @memset(self.fallables, null);
        @memset(self.items, null);
        // EntityType.FALLING_BLOCK's clientTrackingRange of 10 chunks.
        try deps.entities.declare(.{ .kinds = kinds, .sleeps = .{ .sleeper = .{ .context = self, .now = sleeperNow, .woken = sleepersWoken, .present = sleeperPresent } }, .tracking_range = 10 * 16 });
        self.sync = try Sync.register(allocator, deps.syncs, .{
            .kind = self,
            .order = 60,
            .tracking = .{ .kinds = kinds },
            .write_data = writeData,
            .body = syncBody,
            .identity = identity,
            .visit = visit,
            .gone = gone,
            // EntityType.FALLING_BLOCK's updateInterval.
            .client = .{ .unpredictable = .{ .update_interval = 20 } },
        });
        try deps.entities.addTicker(.init(FallingBlocks, self, kinds, 1));
        self.column_reads = try allocator.create(entities.durable.Prefetch(record_bytes));
        try deps.entities.addColumnHolder(.init(FallingBlocks, self, loadColumns, unloadColumns));
        try self.falling.register(deps.entities);
        // FallingBlockEntity.isPickable: what projectiles hit, and where no boat is placed.
        try deps.collisions.registerRule(kinds, .{ .context = self, .pickable = pickableBox });
        try deps.explosions.registerTarget(kinds, .{ .context = self, .look = explosionLook, .hit = explosionHit });
        // FallingBlockEntity.isAttackable is false and hurtServer takes nothing.
        try deps.hits.registerStruck(kinds, .{ .context = self, .solid = struckSolid, .box = struckBox, .on_ground = struckOnGround, .hurt = struckHurt, .attackable = false });
        // Each falling block ticks by its own kind, as vanilla schedules a tick by its block.
        var at: usize = 0;
        for (0..registry.blocks.len) |index| {
            const block: u16 = @intCast(index);
            if (game_data.physics.fallDelay(block) == null) continue;
            const name = state_names.nameOf(block);
            const tick_kind = try deps.ticks.register(name, .block, .init(FallingBlocks, self, blockTick));
            if (at == 0) self.first_kind = tick_kind;
            assert(tick_kind == self.first_kind + at);
            self.tick_kinds[block] = tick_kind;
            self.kind_blocks[at] = block;
            at += 1;
            if (registry.itemId(name)) |item| self.items[block] = @intCast(item);
            const states = state_names.statesOfBlock(block);
            try deps.world_blocks.on(.placed, states, .init(FallingBlocks, self, placed));
            try deps.world_blocks.on(.shape, states, .init(FallingBlocks, self, shapeChanged));
        }
        try self.readTags();
        try deps.block_definitions.registry.onChange(self, readTags);
        return self;
    }

    /// Startup only: what blocks do beyond falling, by name.
    pub fn registerFallable(self: *FallingBlocks, names: []const []const u8, fallable: Fallable) !void {
        for (names) |name| {
            const block = state_names.block(name) orelse return error.UnknownBlock;
            if (self.tick_kinds[block] == null) return error.BlockDoesNotFall;
            if (self.fallables[block] != null) return error.FallableTaken;
            self.fallables[block] = fallable;
        }
    }

    /// The fire tag comes with the definitions, which a datapack may change.
    fn readTags(self: *FallingBlocks) !void {
        @memset(self.fire, false);
        const blocks = self.deps.block_definitions.client.get("minecraft:block") orelse return;
        const found = blocks.tags.find("minecraft:fire") orelse return;
        for (blocks.tags.members(found)) |member| {
            if (member >= blocks.entries.len) continue;
            const block = state_names.block(blocks.entries[member].name) orelse continue;
            self.fire[block] = true;
        }
    }

    pub fn count(self: *const FallingBlocks) usize {
        return self.falling.standingCount();
    }

    pub fn ids(self: *FallingBlocks) []const entities.Id {
        return self.falling.idsInto(self.scratch);
    }

    pub fn shape(self: *const FallingBlocks) entities.Shape {
        return .{ .kind = self.kind, .half_width = box_size / 2, .height = box_size };
    }

    pub fn boxAt(position: [3]f64) Box {
        return body.makeBox(position, box_size, box_size);
    }

    // The block.

    /// FallingBlock.onPlace: it looks below after its delay.
    fn placed(self: *FallingBlocks, reaction: reactions.Reaction) !void {
        try self.schedule(reaction.world, reaction.position, reaction.state);
    }

    /// FallingBlock.updateShape: a neighbour changed, so it looks below after its delay.
    fn shapeChanged(self: *FallingBlocks, reaction: reactions.Reaction) !void {
        if (self.fallables[registry.block_state_to_block[reaction.state]]) |fallable| if (fallable.shape) |shape_hook| if (try shape_hook(fallable.context, reaction)) return;
        try self.schedule(reaction.world, reaction.position, reaction.state);
    }

    fn schedule(self: *FallingBlocks, world: u32, position: chunks.Position, state: u16) !void {
        const block = registry.block_state_to_block[state];
        const tick_kind = self.tick_kinds[block] orelse return;
        const delay = game_data.physics.fallDelay(block).?;
        try self.deps.ticks.schedule(.{ .world = world, .position = .{ .x = position.x, .y = position.y, .z = position.z }, .kind = tick_kind }, delay);
    }

    /// LevelTicks runs a block's tick only while the block is still there, then FallingBlock.tick:
    /// it falls where what is below is free and it is above the world's floor.
    fn blockTick(self: *FallingBlocks, event: ticks_module.Event) !void {
        const position: chunks.Position = .{ .x = event.position.x, .y = event.position.y, .z = event.position.z };
        const level = self.deps.levels.level(event.world);
        const state = try level.state(position.x, position.y, position.z);
        if (registry.block_state_to_block[state] != self.kind_blocks[event.kind - self.first_kind]) return;
        // Below the world is void air, which is free.
        if (!self.isFree(try level.state(position.x, position.y - 1, position.z)) or position.y < level.minimum_y) return;
        _ = try self.fall(event.world, position, state);
    }

    /// FallingBlock.isFree: air, fire, a liquid, or what gives way.
    pub fn isFree(self: *const FallingBlocks, state: u16) bool {
        const physics = game_data.physics.get(state);
        return physics.air or self.fire[registry.block_state_to_block[state]] or physics.liquid_block or replaceable.isReplaceable(state);
    }

    /// FallingBlockEntity.fall: the block, dry, becomes a falling block in the middle of its cell,
    /// leaving its fluid behind, and FallingBlock.falling has its say. The falling block takes its id
    /// first and joins the world last, after what the change itself spawns.
    pub fn fall(self: *FallingBlocks, world: u32, position: chunks.Position, state: u16) !entities.Id {
        const dry = withWaterlogged(state, false);
        const at: [3]f64 = .{ @as(f64, @floatFromInt(position.x)) + 0.5, @floatFromInt(position.y), @as(f64, @floatFromInt(position.z)) + 0.5 };
        const entity = try self.deps.entities.reserveIds(1);
        try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = fluidBlock(state) }}, .{});
        const slot = try self.add(entity, world, at, dry, position);
        const block = registry.block_state_to_block[state];
        if (self.fallables[block]) |fallable| if (fallable.falling) |falling| falling(fallable.context, self.falling.group(slot, "falling"));
        return entity;
    }

    fn add(self: *FallingBlocks, entity: entities.Id, world: u32, position: [3]f64, state: u16, start: chunks.Position) !u32 {
        for (position) |component| assert(std.math.isFinite(component) and @abs(component) <= 30_000_000);
        errdefer self.deps.storage.fail();
        const body_state: entities.Body = .{ .uuid = self.uuidOf(entity), .world = world, .position = position };
        if (!entities.valid(body_state)) return error.InvalidEntity;
        const slot = try self.falling.enter(self.deps.entities, entity, self.shape(), .{
            .body = body_state,
            .entity = .{ .random = JavaRandom.init(@bitCast(self.seeds.next())), .old_position = position },
            .falling = .{ .state = state, .start = start },
        });
        self.sync.mark(slot);
        return slot;
    }

    fn uuidOf(self: *FallingBlocks, entity: entities.Id) u128 {
        var random = std.Random.DefaultPrng.init(self.config.seed ^ entity);
        var uuid = random.random().int(u128);
        uuid = (uuid & ~(@as(u128, 0xf) << 76)) | (@as(u128, 4) << 76);
        uuid = (uuid & ~(@as(u128, 0x3) << 62)) | (@as(u128, 2) << 62);
        return uuid;
    }

    /// BlockState.getFluidState().createLegacyBlock: water where it was waterlogged, else air.
    fn fluidBlock(state: u16) u16 {
        const name = registry.block_state_names[state];
        if (std.mem.indexOf(u8, name, "waterlogged=true") != null) return @intCast(registry.block_water_default_state);
        return @intCast(registry.block_air_default_state);
    }

    /// The same state, waterlogged or not, for a block that can be.
    fn withWaterlogged(state: u16, waterlogged: bool) u16 {
        const name = registry.block_state_names[state];
        const from = if (waterlogged) "waterlogged=false" else "waterlogged=true";
        const to = if (waterlogged) "waterlogged=true" else "waterlogged=false";
        const at = std.mem.indexOf(u8, name, from) orelse return state;
        for (state_names.statesOfBlock(registry.block_state_to_block[state])) |other| {
            const candidate = registry.block_state_names[other];
            if (candidate.len == name.len - from.len + to.len and std.mem.startsWith(u8, candidate, name[0..at]) and std.mem.startsWith(u8, candidate[at..], to) and std.mem.eql(u8, candidate[at + to.len ..], name[at + from.len ..])) return other;
        }
        unreachable;
    }

    // Ticking.

    pub fn prepareTick(self: *FallingBlocks) !void {
        errdefer self.deps.storage.fail();
        self.now += 1;
        self.prepared_at = self.places.order.tick;
        try self.forgetRetired();
    }

    pub fn tickRun(self: *FallingBlocks, stretch: entities.Entities.Stretch) !void {
        const run = stretch.entries;
        errdefer self.deps.storage.fail();
        for (run) |entry| try self.tickOne(entry.slot);
    }

    pub fn finishTick(self: *FallingBlocks) !void {
        errdefer self.deps.storage.fail();
        try self.forgetRetired();
    }

    /// FallingBlockEntity.tick, which no Entity.baseTick precedes: air goes at once; else it
    /// falls, moves and meets the blocks it passed, then lands, breaks or, outside the world or
    /// after long enough, drops, and slows.
    fn tickOne(self: *FallingBlocks, slot: u32) !void {
        const row = self.falling.ref(slot);
        const state = row.field("body");
        if (state.removed) return;
        const entity = row.field("entity");
        const falling = row.field("falling");
        // Due: its sleep ran out, and it ticks from where the last tick of it left it.
        if (falling.asleep) try self.rouse(slot, self.now - 1);
        if (!self.places.ticks(entities.space.columnOf(state.world, state.position))) return;
        if (game_data.physics.get(falling.state).air) {
            self.discard(slot);
            return;
        }
        const before = state.position;
        const level = self.deps.levels.level(state.world);
        entity.old_position = state.position;
        falling.time += 1;
        // Entity.applyGravity adds (0, -gravity, 0), which turns a zero along x or z positive.
        state.velocity = .{ state.velocity[0] + 0.0, state.velocity[1] - gravity, state.velocity[2] + 0.0 };
        const movement = try self.move(&level, slot, state, entity, falling);
        try self.applyEffects(&level, slot, state, entity, if (movement) |kept| &.{kept} else &.{});
        if (!state.removed) try self.settle(&level, slot, state, entity, falling);
        state.velocity = .{ state.velocity[0] * 0.98, state.velocity[1] * 0.98, state.velocity[2] * 0.98 };
        state.changes.dirty = true;
        self.sync.mark(slot);
        if (!std.meta.eql(before, state.position)) try self.places.move(slot, state.world, state.position);
        if (!state.removed and self.config.sleep) try self.lull(slot, state, entity, falling);
    }

    /// The tick its pass is on, which sleepers sleep by.
    fn sleeperNow(context: *anyopaque) u64 {
        const self: *FallingBlocks = @ptrCast(@alignCast(context));
        return self.now;
    }

    /// Where a falling block asleep along its path is now.
    fn sleeperPresent(context: *anyopaque, slot: u32) anyerror![3]f64 {
        const self: *FallingBlocks = @ptrCast(@alignCast(context));
        return (try self.present(slot)).body.position;
    }

    /// Sleepers woken early, each as it is now and placed there, where what woke it finds it.
    fn sleepersWoken(context: *anyopaque, slots: []const u32) anyerror!void {
        const self: *FallingBlocks = @ptrCast(@alignCast(context));
        for (slots) |slot| if (self.falling.group(slot, "falling").asleep) try self.rouse(slot, self.lastTick(slot));
    }

    /// Whether a falling block had its turn of the tick `now` counts: in the pass, as the order
    /// says; out of it, whether the pass of the tick prepared began.
    fn hadTurn(self: *const FallingBlocks, slot: u32) bool {
        const order = &self.places.order;
        if (order.pass != null) return order.hadTurn(slot);
        return order.tick != self.prepared_at;
    }

    /// The last tick a falling block's state has been through.
    fn lastTick(self: *const FallingBlocks, slot: u32) u64 {
        return if (self.hadTurn(slot)) self.now else self.now - 1;
    }

    /// FallingBlockEntity.tick through clear air, where nothing is met: it falls, moves the whole
    /// way, falls further, and slows. As `tickOne` takes it where the space around holds nothing
    /// that affects it.
    fn drift(state: *entities.Body, entity: *bodies.Entity, falling: *Falling) void {
        entity.old_position = state.position;
        falling.time += 1;
        const velocity: [3]f64 = .{ state.velocity[0] + 0.0, state.velocity[1] - gravity, state.velocity[2] + 0.0 };
        state.position = .{ state.position[0] + velocity[0], state.position[1] + velocity[1], state.position[2] + velocity[2] };
        if (velocity[1] < 0) entity.fall_distance -= @as(f64, @as(f32, @floatCast(velocity[1])));
        state.velocity = .{ velocity[0] * 0.98, velocity[1] * 0.98, velocity[2] * 0.98 };
    }

    /// The most ticks a falling block sleeps at once: the wheel holds sleeps of under its 64
    /// ticks, the one it wakes on with them. At its top speed of 1.96 a tick it falls 122 blocks
    /// in them, within the 128 the clear check looks at.
    const plan_ticks = entities.space.wheel_ticks - 2;

    /// After its tick: falling through clear air, it sleeps along its path for as long as the
    /// space about the path holds nothing that affects it, every column of it ticks, no solid
    /// body is near, and it stays within the border and short of being dropped. Blocks edited
    /// and bodies moving near, explosions, and what looks for something to hit wake it.
    fn lull(self: *FallingBlocks, slot: u32, state: *entities.Body, entity: *bodies.Entity, falling: *Falling) !void {
        if (state.on_ground or entity.on_ground_no_blocks or entity.supporting != null) return;
        if (entity.fire_ticks != 0 or entity.ticks_frozen != 0 or entity.in_powder_snow or state.changes.impulse) return;
        if (entity.stuck[0] != 0 or entity.stuck[1] != 0 or entity.stuck[2] != 0) return;
        const level = self.deps.levels.level(state.world);
        var positions: [plan_ticks + 1][3]f64 = undefined;
        positions[0] = state.position;
        var body_then = state.*;
        var entity_then = entity.*;
        var falling_then = falling.*;
        var ticks: usize = 0;
        while (ticks < plan_ticks) {
            drift(&body_then, &entity_then, &falling_then);
            // FallingBlockEntity.tick drops it after long enough, or outside the world.
            const y = mth.floor(body_then.position[1]);
            const outside = y <= level.minimum_y or y > level.minimum_y + level.height - 1;
            if (falling_then.time > 600 or (falling_then.time > 100 and outside)) break;
            ticks += 1;
            positions[ticks] = body_then.position;
        }
        const half: f32 = box_size / 2;
        while (ticks >= 2) : (ticks /= 2) {
            var low = positions[0];
            var high = positions[0];
            for (positions[1 .. ticks + 1]) |position| for (0..3) |axis| {
                low[axis] = @min(low[axis], position[axis]);
                high[axis] = @max(high[axis], position[axis]);
            };
            if (try self.quietPath(slot, &level, state.world, low, high)) {
                if (try self.deps.entities.sleeping.path(slot, state.world, .{ .low = low, .high = high }, half, box_size, self.now + ticks + 1, .{ .blocks = true, .bodies = true, .explosions = true })) {
                    falling.asleep = true;
                    falling.slept_at = self.now;
                }
                return;
            }
        }
    }

    /// Whether nothing about a path from `low` to `high` of a falling block's feet affects it:
    /// no block, no column that does not tick, no border, no solid body.
    fn quietPath(self: *FallingBlocks, slot: u32, level: *const body.Level, world: u32, low: [3]f64, high: [3]f64) !bool {
        const half: f64 = box_size / 2;
        if (!entities.Space.boxFits(.{ .low = low, .high = high }, box_size / 2)) return false;
        if (level.border) |border| {
            if (low[0] - half - 1 < border.west or high[0] + half + 1 > border.east) return false;
            if (low[2] - half - 1 < border.north or high[2] + half + 1 > border.south) return false;
        }
        var x = mth.floor(low[0] - half - 1) >> 4;
        while (x <= mth.floor(high[0] + half + 1) >> 4) : (x += 1) {
            var z = mth.floor(low[2] - half - 1) >> 4;
            while (z <= mth.floor(high[2] + half + 1) >> 4) : (z += 1) {
                if (!self.places.ticks(.{ .world = world, .x = x, .z = z })) return false;
            }
        }
        if (!try self.deps.levels.clear(world, low, high)) return false;
        const Found = struct {
            any: bool = false,
            fn visit(context: *anyopaque, _: entities.space.Entry, _: Box) anyerror!bool {
                const found: *@This() = @ptrCast(@alignCast(context));
                found.any = true;
                return true;
            }
        };
        var found: Found = .{};
        const near: Box = .{ .min = .{ low[0] - half - 1, low[1] - 1, low[2] - half - 1 }, .max = .{ high[0] + half + 1, high[1] + box_size + 1, high[2] + half + 1 } };
        try self.deps.collisions.each(world, near, slot, .solid, .{ .context = &found, .visit = Found.visit });
        return !found.any;
    }

    /// A sleeper wakes as it is after tick `through`, and takes its place there again.
    fn rouse(self: *FallingBlocks, slot: u32, through: u64) !void {
        const row = self.falling.ref(slot);
        const falling = row.field("falling");
        assert(falling.asleep and through >= falling.slept_at);
        const state = row.field("body");
        if (state.removed) return error.CorruptFallingBlock;
        const entity = row.field("entity");
        var at = falling.slept_at;
        while (at < through) : (at += 1) drift(state, entity, falling);
        falling.asleep = false;
        state.changes.dirty = true;
        // Awake, its box is no longer where it is: one due and not boxed again is taken back.
        const space = &self.places.space;
        _ = space.unbox(slot);
        if (space.atSlot(slot)) |held| {
            if (held.world == state.world and std.meta.eql(held.entry.position, state.position)) return;
            return space.move(slot, state.world, state.position);
        }
        try space.insert(self.deps.entities.directory.entry(slot).id, state.world, state.position, self.shape());
    }

    /// A falling block as it is: one asleep as far along its path as the ticks since.
    pub fn present(self: *const FallingBlocks, slot: u32) !Row {
        var row = self.falling.ref(slot).get();
        if (row.body.removed) return error.CorruptFallingBlock;
        if (row.falling.asleep) {
            var at = row.falling.slept_at;
            while (at < self.lastTick(slot)) : (at += 1) drift(&row.body, &row.entity, &row.falling);
            row.falling.asleep = false;
        }
        return row;
    }

    /// The part of FallingBlockEntity.tick past the move, on the server, while it lives.
    fn settle(self: *FallingBlocks, level: *const body.Level, slot: u32, state: *entities.Body, entity: *const bodies.Entity, falling: *Falling) !void {
        const block = registry.block_state_to_block[falling.state];
        const fallable = self.fallables[block];
        const hardens = if (fallable) |known| known.hardens_in_water else false;
        var at = blockPosition(state.position);
        var in_water = hardens and game_data.physics.get(try level.state(at.x, at.y, at.z)).fluid == .water;
        const speed = state.velocity[0] * state.velocity[0] + state.velocity[1] * state.velocity[1] + state.velocity[2] * state.velocity[2];
        if (hardens and speed > 1.0) {
            const context: body.Context = .{ .bottom = state.position[1], .fall_distance = entity.fall_distance, .slot = slot };
            if (try clip.clip(level, entity.old_position, state.position, .collider, .source_only, context)) |hit| {
                if (game_data.physics.get(try level.state(hit.cell[0], hit.cell[1], hit.cell[2])).fluid == .water) {
                    at = .{ .x = hit.cell[0], .y = hit.cell[1], .z = hit.cell[2] };
                    in_water = true;
                }
            }
        }
        if (!state.on_ground and !in_water) {
            const outside = at.y <= level.minimum_y or at.y > level.minimum_y + level.height - 1;
            if ((falling.time > 100 and outside) or falling.time > 600) {
                if (falling.drop_item and self.config.entity_drops) try self.dropItem(state.*, block);
                self.discard(slot);
            }
            return;
        }
        const here = try level.state(at.x, at.y, at.z);
        state.velocity = .{ state.velocity[0] * 0.7, state.velocity[1] * -0.5, state.velocity[2] * 0.7 };
        if (registry.block_state_to_block[here] == self.moving_piston) return;
        if (falling.cancel_drop) {
            self.discard(slot);
            try self.brokenAfterFall(fallable, state.world, at, falling.state, slot);
            return;
        }
        const can_replace = replaceable.canReplace(here, null, false);
        const below_free = self.isFree(try level.state(at.x, at.y - 1, at.z)) and !(hardens and in_water);
        // Every falling block of this server survives where it lands.
        const survives = !below_free;
        if (!can_replace or !survives) {
            self.discard(slot);
            if (falling.drop_item and self.config.entity_drops) {
                try self.brokenAfterFall(fallable, state.world, at, falling.state, slot);
                try self.dropItem(state.*, block);
            }
            return;
        }
        var landed = falling.state;
        if (game_data.physics.get(here).fluid == .water and isWaterSource(here)) landed = withWaterlogged(landed, true);
        falling.state = landed;
        try self.deps.world_blocks.set(state.world, &.{.{ .position = at, .state = landed }}, .{});
        self.discard(slot);
        if (fallable) |known| if (known.on_land) |on_land| try on_land(known.context, .{ .world = state.world, .position = at, .state = landed, .replaced = here, .slot = slot });
    }

    /// level.getFluidState(pos).getType() == Fluids.WATER: a source, not flowing water.
    fn isWaterSource(state: u16) bool {
        const physics = game_data.physics.get(state);
        return physics.fluid == .water and physics.amount == 8 and !physics.falling;
    }

    fn brokenAfterFall(self: *FallingBlocks, fallable: ?Fallable, world: u32, position: chunks.Position, state: u16, slot: u32) !void {
        _ = self;
        const known = fallable orelse return;
        const on_broken = known.on_broken orelse return;
        try on_broken(known.context, world, position, state, slot);
    }

    /// Entity.spawnAtLocation of the block's item where the falling block is, its spread drawn
    /// from the level's random as ItemEntity is made.
    fn dropItem(self: *FallingBlocks, state: entities.Body, block: u16) !void {
        const item = self.items[block] orelse return;
        const random = self.deps.levels.random;
        const dx = random.nextDouble() * 0.2 - 0.1;
        const dz = random.nextDouble() * 0.2 - 0.1;
        const stack: inventories.Stack = .{ .item = try item_data.define(self.deps.inventories, item, &.{}), .count = 1 };
        _ = try self.deps.dropped.create(state.world, state.position, .{ dx, 0.2, dz }, stack);
    }

    fn blockPosition(position: [3]f64) chunks.Position {
        return .{ .x = @intFromFloat(@floor(position[0])), .y = @intFromFloat(@floor(position[1])), .z = @intFromFloat(@floor(position[2])) };
    }

    /// Entity.discard: gone at once to the world, its record let go after the tick.
    fn discard(self: *FallingBlocks, slot: u32) void {
        const state = self.falling.group(slot, "body");
        if (state.removed) return;
        state.removed = true;
        self.retired[self.retired_count] = self.deps.entities.directory.entry(slot).id;
        self.retired_count += 1;
    }

    /// A falling block as Entity.move takes it, never stepping up.
    fn mover(slot: u32, state: *entities.Body, entity: *bodies.Entity) entity_move.Mover {
        return .{
            .position = &state.position,
            .velocity = &state.velocity,
            .stuck = &entity.stuck,
            .on_ground = &state.on_ground,
            .on_ground_no_blocks = &entity.on_ground_no_blocks,
            .supporting = &entity.supporting,
            .fall_distance = &entity.fall_distance,
            .width = box_size,
            .height = box_size,
            .context = .{ .bottom = state.position[1], .fall_distance = entity.fall_distance, .slot = slot },
        };
    }

    /// Entity.move(MoverType.SELF), which a falling block emits nothing of: the movement it keeps
    /// for the block effects, if it moved.
    fn move(self: *FallingBlocks, level: *const body.Level, slot: u32, state: *entities.Body, entity: *bodies.Entity, falling: *Falling) !?block_effects.Movement {
        const moving = mover(slot, state, entity);
        const moved = try entity_move.begin(level, moving, state.velocity);
        try self.checkFallDamage(level, slot, state.*, entity, falling, moved.moved[1], moved.on_state);
        try entity_move.finish(level, moving, moved, .{ .gravity = gravity, .air_drag = 0.98 });
        return moved.kept;
    }

    /// Entity.checkFallDamage: it falls further, and lands. A falling block never touches water as
    /// Entity counts it, as it never runs baseTick. Of the blocks it may land on, only farmland
    /// draws from the level's random for what is not living, and every block it lands on calls
    /// causeFallDamage.
    fn checkFallDamage(self: *FallingBlocks, level: *const body.Level, slot: u32, state: entities.Body, entity: *bodies.Entity, falling: *Falling, moved_y: f64, on_state: u16) !void {
        if (moved_y < 0) entity.fall_distance -= @as(f64, @as(f32, @floatCast(moved_y)));
        if (!state.on_ground) return;
        if (entity.fall_distance > 0) {
            if (level.blocks.get(on_state).kind == .farmland) _ = self.deps.levels.random.nextFloat();
            try self.causeFallDamage(slot, state, entity, falling);
        }
        entity.fall_distance = 0;
    }

    /// FallingBlockEntity.causeFallDamage: one that hurts deals by how far it fell, at most its
    /// cap, to each living one its box meets, and an anvil may chip, or break if chipped as far as
    /// it goes.
    fn causeFallDamage(self: *FallingBlocks, slot: u32, state: entities.Body, entity: *bodies.Entity, falling: *Falling) !void {
        if (!falling.hurt_entities) return;
        const fallen: i32 = std.math.lossyCast(i32, @ceil(entity.fall_distance - 1.0));
        if (fallen < 0) return;
        const fallable = self.fallables[registry.block_state_to_block[falling.state]];
        const per_distance: f32 = @as(f32, @floatFromInt(fallen)) * falling.fall_damage_per_distance;
        const amount: f32 = @floatFromInt(@min(std.math.lossyCast(i32, @floor(per_distance)), falling.fall_damage_max));
        const network = entities.Entities.networkOfSlot(slot) + 1;
        const Hurting = struct {
            hits: *Hits,
            damage: hits.Damage,
            amount: f32,

            fn visit(context: *anyopaque, entry: entities.space.Entry, _: Box) anyerror!bool {
                const hurting: *@This() = @ptrCast(@alignCast(context));
                const hurt = hurting.hits.hurtOf(entry.shape.kind) orelse return false;
                _ = try hurt.hurt(hurt.context, entry.slot, hurting.damage, hurting.amount);
                return false;
            }
        };
        var hurting: Hurting = .{
            .hits = self.deps.hits,
            .damage = .{ .type = (if (fallable) |known| known.damage else null) orelse self.falling_block_damage, .cause_id = network, .direct_id = network, .position = state.position },
            .amount = amount,
        };
        try self.deps.collisions.each(state.world, boxAt(state.position), slot, .living, .{ .context = &hurting, .visit = Hurting.visit });
        const chip = (fallable orelse return).chip orelse return;
        if (amount > 0 and entity.random.nextFloat() < 0.05 + @as(f32, @floatFromInt(fallen)) * 0.05) {
            if (chip(fallable.?.context, falling.state)) |chipped| falling.state = chipped else falling.cancel_drop = true;
        }
    }

    fn applyEffects(self: *FallingBlocks, level: *const body.Level, slot: u32, state: *entities.Body, entity: *bodies.Entity, recorded: []const block_effects.Movement) !void {
        const effects_context: EffectsContext = .{ .blocks = self, .level = level, .slot = slot, .state = state, .entity = entity };
        const host: EffectsHost = .{
            .context = &effects_context,
            .level = level,
            .scratch = &self.work,
            .random = &entity.random,
            .level_random = self.deps.levels.random,
            .mob_griefing = true,
            .rain = self.deps.rain,
            .alive = EffectsAnswers.alive,
            .fire_immune = EffectsAnswers.fireImmune,
            .on_position = EffectsAnswers.onPosition,
            .hurt = EffectsAnswers.hurt,
            .play_sound = EffectsAnswers.playSound,
            .destroy_block = EffectsAnswers.destroyBlock,
        };
        _ = try block_effects.apply(*const EffectsContext, &host, .{
            .world = state.world,
            .position = state.position,
            .old_position = entity.old_position,
            .on_ground = state.on_ground,
            .removed = state.removed,
            .width = box_size,
            .height = box_size,
            .velocity = &state.velocity,
            .fall_distance = &entity.fall_distance,
            .stuck = &entity.stuck,
            .fire_ticks = &entity.fire_ticks,
            .ticks_frozen = &entity.ticks_frozen,
            .in_powder_snow = &entity.in_powder_snow,
        }, recorded);
    }

    const EffectsContext = struct { blocks: *FallingBlocks, level: *const body.Level, slot: u32, state: *const entities.Body, entity: *const bodies.Entity };
    const EffectsHost = block_effects.Host(*const EffectsContext);

    const EffectsAnswers = struct {
        fn alive(at: *const EffectsContext) bool {
            return !at.state.removed;
        }
        fn fireImmune(_: *const EffectsContext) anyerror!bool {
            return false;
        }
        fn onPosition(at: *const EffectsContext, depth: f32) anyerror![3]i32 {
            return body.onPos(at.level, at.entity.supporting, at.state.position, depth);
        }
        /// FallingBlockEntity.hurtServer: nothing hurts it.
        fn hurt(_: *const EffectsContext, _: bodies.damage_types.DamageType, _: f32) anyerror!bool {
            return false;
        }
        fn playSound(at: *const EffectsContext, name: []const u8, volume: f32, pitch: f32) void {
            const self = at.blocks;
            const position = at.state.position;
            self.effects.sound(at.level.world, .{ .x = position[0], .y = position[1], .z = position[2] }, name, .neutral, volume, pitch, @bitCast(self.sound_seeds.next()), null);
        }
        fn destroyBlock(at: *const EffectsContext, position: [3]i32) anyerror!void {
            return at.blocks.deps.block_edits.destroyBlock(at.level.world, position);
        }
    };

    // What explosions and projectiles do to falling blocks.

    fn pickableBox(raw: *anyopaque, slot: u32) anyerror!?Box {
        const self: *FallingBlocks = @ptrCast(@alignCast(raw));
        const state = self.falling.group(slot, "body");
        if (state.removed) return null;
        return boxAt(state.position);
    }

    fn explosionLook(raw: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self: *FallingBlocks = @ptrCast(@alignCast(raw));
        const state = self.falling.group(slot, "body");
        if (state.removed) return null;
        const position = state.position;
        // Entity.getEyeHeight: EntityType.FALLING_BLOCK's 0.85 of its height.
        return .{ .position = position, .box = boxAt(position), .eye_y = position[1] + @as(f64, box_size * 0.85) };
    }

    /// FallingBlockEntity.hurtServer takes nothing: the push alone moves it.
    fn explosionHit(raw: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self: *FallingBlocks = @ptrCast(@alignCast(raw));
        const state = self.falling.group(slot, "body");
        assert(!state.removed);
        for (&state.velocity, hit.direction) |*axis, direction| axis.* += direction * hit.strength;
        // Entity.needsSync.
        state.changes.impulse = true;
        state.changes.dirty = true;
        self.sync.mark(slot);
        return null;
    }

    fn struckSolid(raw: *anyopaque, slot: u32) bool {
        const self: *FallingBlocks = @ptrCast(@alignCast(raw));
        return !self.falling.group(slot, "body").removed;
    }

    fn struckBox(raw: *anyopaque, slot: u32) Box {
        const self: *FallingBlocks = @ptrCast(@alignCast(raw));
        const now = self.present(slot) catch unreachable;
        return boxAt(now.body.position);
    }

    fn struckOnGround(raw: *anyopaque, slot: u32) bool {
        const self: *FallingBlocks = @ptrCast(@alignCast(raw));
        return self.falling.group(slot, "body").on_ground;
    }

    fn struckHurt(_: *anyopaque, _: u32, _: f32, _: hits.Attacker) anyerror!bool {
        return false;
    }

    // Storage.

    /// Removed, they leave the world and the store at once. Their slots stay until replication has
    /// told every client, as a slot taken again before then would be another entity to them.
    fn forgetRetired(self: *FallingBlocks) !void {
        for (self.retired[0..self.retired_count]) |entity| {
            const state = self.falling.group(self.falling.slotOf(entity) orelse continue, "body");
            assert(state.removed);
            if (state.stored) |column| try self.table.putBatch(&.{.{ .key = &entities.durable.key(record_prefix, column, entity), .value = null }});
            state.stored = null;
            self.deps.entities.places.remove(entity);
        }
        self.retired_count = 0;
    }

    // Replication: ServerEntity on EntityType.FALLING_BLOCK's interval.

    /// Lets go of a removed one in a slot, once no client knows of it, its slot free to be taken
    /// again.
    fn release(self: *FallingBlocks, slot: u32) !void {
        if (self.sync.viewed(slot)) return;
        const entry = self.deps.entities.directory.entry(slot);
        if (self.falling.slotOf(entry.id) != slot or !self.falling.group(slot, "body").removed) return;
        try self.sync.forget(slot);
        self.falling.leave(self.deps.entities, slot);
    }

    fn gone(self: *FallingBlocks, slot: u32) !void {
        try self.sync.gone(slot);
        try self.release(slot);
    }

    fn visit(self: *FallingBlocks, slots: []const u32) !void {
        for (slots) |slot| {
            if (self.falling.slotOf(self.deps.entities.directory.entry(slot).id) != slot) continue;
            const row = self.falling.ref(slot);
            const state = row.field("body");
            // Removed: its removal goes with tracking's changes, and the slot once no client has it.
            if (state.removed) {
                try self.release(slot);
                continue;
            }
            const start = row.field("falling").start;
            try self.sync.update(slot, .{
                .impulse = state.changes.impulse,
                .data = .{ .burning = row.field("entity").fire_ticks > 0, .start = .{ .x = start.x, .y = start.y, .z = start.z } },
            });
            state.changes.impulse = false;
        }
    }

    fn writeData(_: *FallingBlocks, entries: *entity_sync.Entries, data: Data, changes: Sync.DataChanges) !void {
        if (changes.contains(.burning)) try entries.putByte(0, if (data.burning) 1 else 0);
        if (changes.contains(.start)) try entries.putBlockPos(8, data.start);
    }

    /// FallingBlockEntity.getAddEntityPacket: the spawn's data is the block, as Block.getId numbers it.
    fn identity(self: *FallingBlocks, slot: u32) Sync.Identity {
        return .{ .uuid = self.falling.group(slot, "body").uuid, .entity_type = self.deps.entities.directory.entry(slot).kind, .object_data = .{ .block_state = self.falling.group(slot, "falling").state } };
    }

    /// Where it is, one asleep as far along its path as the ticks since.
    fn syncBody(self: *FallingBlocks, slot: u32) Sync.Body {
        const now = self.present(slot) catch unreachable;
        return .{ .position = now.body.position, .velocity = now.body.velocity, .yaw = now.body.yaw, .pitch = now.body.pitch, .on_ground = now.body.on_ground };
    }

    /// What vanilla synchronizes for a falling block: Entity's flags and DATA_START_POS.
    const Data = struct {
        burning: bool = false,
        start: entity_sync.BlockPos = .{ .x = 0, .y = 0, .z = 0 },
    };
    const Sync = entity_sync.Sync(Data, FallingBlocks);

    /// Every falling block's state and body, for telling two runs apart.
    pub fn digest(self: *FallingBlocks) !u64 {
        var sum: u64 = 0;
        for (self.ids()) |entity| {
            const slot = self.falling.slotOf(entity).?;
            const row = if (self.falling.group(slot, "body").removed) self.falling.ref(slot).get() else try self.present(slot);
            var hasher = std.hash.Wyhash.init(entity);
            inline for (.{ "state", "time", "drop_item", "cancel_drop", "hurt_entities" }) |name| hasher.update(std.mem.asBytes(&@field(row.falling, name)));
            hasher.update(std.mem.asBytes(&row.body.on_ground));
            inline for (.{ "fall_distance", "stuck", "fire_ticks" }) |name| hasher.update(std.mem.asBytes(&@field(row.entity, name)));
            hasher.update(std.mem.asBytes(&row.body.removed));
            if (!row.body.removed) entities.hashBody(&hasher, self.kind, row.body);
            sum +%= hasher.final();
        }
        return sum;
    }

    fn unloadColumn(self: *FallingBlocks, column: entities.Column) anyerror!void {
        var batch: entities.durable.Batch(record_bytes) = .{ .table = self.table };
        var leaving_count: usize = 0;
        var walk = self.places.space.entries(column, self.kinds);
        while (walk.next()) |entry| {
            self.scratch[leaving_count] = entry.id;
            leaving_count += 1;
        }
        for (self.scratch[0..leaving_count]) |entity| {
            const slot = self.falling.slotOf(entity).?;
            const row = self.falling.ref(slot).get();
            // Sleepers whose paths cross it woke where they are as it stopped.
            assert(!row.falling.asleep);
            self.falling.leave(self.deps.entities, slot);
            if (row.body.removed) {
                if (row.body.stored) |was| try batch.delete(entities.durable.key(record_prefix, was, entity));
                continue;
            }
            try save(&batch, self.kind, entity, row);
        }
        try batch.flush();
    }

    fn loadColumns(self: *FallingBlocks, columns: []const entities.Column) anyerror!void {
        try self.column_reads.load(self.table, record_prefix, columns, FallingBlocks, self, loadColumn);
    }

    fn unloadColumns(self: *FallingBlocks, columns: []const entities.Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column);
    }

    fn loadColumn(self: *FallingBlocks, column: entities.Column, reader: *entities.durable.Prefetch(record_bytes).Reader) anyerror!void {
        var records_read: [16]entities.durable.ColumnReader(record_bytes).Row = undefined;
        while (true) {
            const found = try reader.next(&records_read);
            if (found.len == 0) break;
            for (found) |record| {
                if (self.falling.contains(record.id)) continue;
                if (record.value.len != record_bytes) return error.CorruptFallingBlock;
                const decoded = try entities.decode(record.value[0..entities.encoded_bytes]);
                if (decoded.kind != self.kind) return error.CorruptFallingBlock;
                const saved = try Saved.decode(record.value[entities.encoded_bytes..]);
                var state = decoded.body;
                if (!entities.valid(state)) return error.InvalidEntity;
                state.on_ground = saved.on_ground;
                state.stored = column;
                state.changes.dirty = false;
                _ = try self.falling.enter(self.deps.entities, record.id, self.shape(), .{
                    .body = state,
                    .entity = .{
                        .random = JavaRandom.init(@bitCast(self.seeds.next())),
                        .old_position = state.position,
                        .fall_distance = saved.fall_distance,
                        .fire_ticks = saved.fire_ticks,
                    },
                    .falling = .{
                        .state = saved.state,
                        .time = saved.time,
                        .drop_item = saved.drop_item,
                        .cancel_drop = saved.cancel_drop,
                        .hurt_entities = saved.hurt_entities,
                        .fall_damage_per_distance = saved.fall_damage_per_distance,
                        .fall_damage_max = saved.fall_damage_max,
                        .start = saved.start,
                    },
                });
            }
        }
    }

    fn save(batch: *entities.durable.Batch(record_bytes), kind: u32, entity: entities.Id, row: Row) !void {
        const here = entities.space.columnOf(row.body.world, row.body.position);
        if (row.body.stored) |was| if (!std.meta.eql(was, here)) try batch.delete(entities.durable.key(record_prefix, was, entity));
        var value: [record_bytes]u8 = undefined;
        entities.encode(kind, row.body, value[0..entities.encoded_bytes]);
        @memcpy(value[entities.encoded_bytes..], &Saved.of(row).encode());
        try batch.put(entities.durable.key(record_prefix, here, entity), &value);
    }

    pub fn checkpoint(self: *FallingBlocks, space: storage.Space) !void {
        errdefer space.fail();
        var batch: entities.durable.Batch(record_bytes) = .{ .table = self.table };
        for (self.ids()) |entity| {
            const slot = self.falling.slotOf(entity).?;
            const state = self.falling.group(slot, "body");
            // A sleeper moves each tick as one awake does, so is kept each tick as it is.
            if (state.removed or !(state.changes.dirty or self.falling.group(slot, "falling").asleep)) continue;
            const now = try self.present(slot);
            try save(&batch, self.kind, entity, now);
            state.stored = entities.space.columnOf(now.body.world, now.body.position);
            state.changes.dirty = false;
        }
        try batch.flush();
    }
};

test "a saved falling block reads back as written" {
    const saved: Saved = .{
        .state = @intCast(registry.blockStateId("minecraft:sand").?),
        .time = 37,
        .drop_item = true,
        .cancel_drop = false,
        .hurt_entities = true,
        .fall_damage_per_distance = 2,
        .fall_damage_max = 40,
        .start = .{ .x = -3, .y = 70, .z = 12 },
        .fall_distance = 4.5,
        .fire_ticks = -1,
        .on_ground = true,
    };
    try std.testing.expectEqualDeep(saved, try Saved.decode(&saved.encode()));
}

test "the water a waterlogged falling block leaves, and its dry state" {
    const ladder_wet: u16 = @intCast(registry.blockStateId("minecraft:ladder[facing=north,waterlogged=true]").?);
    const ladder_dry: u16 = @intCast(registry.blockStateId("minecraft:ladder[facing=north,waterlogged=false]").?);
    try std.testing.expectEqual(ladder_dry, FallingBlocks.withWaterlogged(ladder_wet, false));
    try std.testing.expectEqual(ladder_wet, FallingBlocks.withWaterlogged(ladder_dry, true));
    try std.testing.expectEqual(@as(u16, @intCast(registry.block_water_default_state)), FallingBlocks.fluidBlock(ladder_wet));
    const sand: u16 = @intCast(registry.blockStateId("minecraft:sand").?);
    try std.testing.expectEqual(sand, FallingBlocks.withWaterlogged(sand, true));
    try std.testing.expectEqual(@as(u16, @intCast(registry.block_air_default_state)), FallingBlocks.fluidBlock(sand));
}
