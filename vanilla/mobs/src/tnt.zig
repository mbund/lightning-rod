//! TNT: the block, which a redstone signal, flint and steel, a fire charge or an explosion primes,
//! and PrimedTnt, which falls, counts its fuse down and explodes. Primed TNT is a row of its
//! body, vanilla's Entity and its own, kept with its column, ticked in the tick list's order.
//! Explosions reach mobs and boats through what this registers for them.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const entities = @import("entities");
const records = @import("records");
const storage = @import("storage");
const lightning_rod = @import("lightning_rod");
const Reserved = lightning_rod.system.Reserved;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const item_actions = @import("vanilla_items").item_actions;
const ItemActions = item_actions.ItemActions;
const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
const state_names = @import("vanilla_content").state_names;
const explosions_module = @import("vanilla_blocks").explosions;
const bodies = @import("vanilla_bodies");
const Mobs = @import("mobs.zig").Mobs;
const entity_sync = @import("replication").entity_sync;

const Explosions = explosions_module.Explosions;
const Fire = @import("vanilla_blocks").fire.Fire;
const body = bodies.body;
const entity_move = bodies.entity_move;
const fluids = bodies.fluids;
const block_effects = bodies.block_effects;
const hits_module = bodies.hits;
const Hits = hits_module.Hits;
const JavaRandom = bodies.java_random.JavaRandom;
const Box = body.Box;
const registry = game_data.registry;
const assert = std.debug.assert;

/// EntityType.TNT: 0.98 by 0.98.
pub const box_size: f32 = 0.98;
/// PrimedTnt.getDefaultGravity.
const gravity = 0.04;
/// PrimedTnt.DEFAULT_FUSE_TIME.
pub const default_fuse = 80;
/// PrimedTnt.DEFAULT_EXPLOSION_POWER.
const default_power: f32 = 4.0;

/// PrimedTnt's own: what it has beyond vanilla's Entity.
pub const Primed = struct {
    fuse: i16 = default_fuse,
    /// PrimedTnt.owner, the living entity that lit it, by uuid.
    owner: ?u128 = null,
    power: f32 = default_power,
};

/// A primed TNT in memory: its body, vanilla's Entity, and its own.
pub const Row = struct { body: entities.Body, entity: bodies.Entity, tnt: Primed };

/// What TNT keeps beside its body, as PrimedTnt saves its fuse, owner and power, and Entity its
/// fall, fire, frost and ground. Its fuse and fall, which change every tick, follow its motion.
pub const Saved = struct {
    pub const encoded_size = 29;
    pub const tail_bytes = 10;
    fuse: i16,
    owner: ?u128,
    power: f32,
    fall_distance: f64,
    fire_ticks: i16,
    ticks_frozen: i32,
    on_ground: bool,

    pub fn of(row: Row) Saved {
        return .{
            .fuse = row.tnt.fuse,
            .owner = row.tnt.owner,
            .power = row.tnt.power,
            .fall_distance = row.entity.fall_distance,
            .fire_ticks = @intCast(std.math.clamp(row.entity.fire_ticks, std.math.minInt(i16), std.math.maxInt(i16))),
            .ticks_frozen = row.entity.ticks_frozen,
            .on_ground = row.body.on_ground,
        };
    }

    pub fn encode(self: Saved) [encoded_size]u8 {
        var bytes: [encoded_size]u8 = undefined;
        bytes[0] = 1;
        bytes[1] = @intFromBool(self.owner != null);
        std.mem.writeInt(u128, bytes[2..18], self.owner orelse 0, .little);
        std.mem.writeInt(u32, bytes[18..22], @bitCast(self.power), .little);
        std.mem.writeInt(i16, bytes[22..24], self.fire_ticks, .little);
        std.mem.writeInt(i32, bytes[24..28], self.ticks_frozen, .little);
        bytes[28] = @intFromBool(self.on_ground);
        return bytes;
    }

    pub fn encodeTail(self: Saved) [tail_bytes]u8 {
        var bytes: [tail_bytes]u8 = undefined;
        std.mem.writeInt(i16, bytes[0..2], self.fuse, .little);
        std.mem.writeInt(u64, bytes[2..10], @bitCast(self.fall_distance), .little);
        return bytes;
    }

    pub fn decode(bytes: []const u8, tail: *const [tail_bytes]u8) !Saved {
        if (bytes.len != encoded_size or bytes[0] != 1 or bytes[1] > 1 or bytes[28] > 1) return error.CorruptTnt;
        const power: f32 = @bitCast(std.mem.readInt(u32, bytes[18..22], .little));
        const fall_distance: f64 = @bitCast(std.mem.readInt(u64, tail[2..10], .little));
        if (!std.math.isFinite(power) or power <= 0 or power > Explosions.max_radius or !std.math.isFinite(fall_distance)) return error.CorruptTnt;
        return .{
            .fuse = std.mem.readInt(i16, tail[0..2], .little),
            .owner = if (bytes[1] == 1) std.mem.readInt(u128, bytes[2..18], .little) else null,
            .power = power,
            .fall_distance = fall_distance,
            .fire_ticks = std.mem.readInt(i16, bytes[22..24], .little),
            .ticks_frozen = std.mem.readInt(i32, bytes[24..28], .little),
            .on_ground = bytes[28] == 1,
        };
    }
};

/// Which way a block's weak signal reaches its neighbours, as far as this server has redstone:
/// redstone blocks, lit torches, and levers and buttons switched on.
const Signal = enum(u8) {
    none,
    /// Every way.
    all,
    /// Every way but up, RedstoneTorchBlock.getSignal.
    not_up,
    /// Every way but the way it faces, RedstoneWallTorchBlock.getSignal.
    not_north,
    not_south,
    not_west,
    not_east,

    fn reaches(self: Signal, direction: reactions.Direction) bool {
        return switch (self) {
            .none => false,
            .all => true,
            .not_up => direction != .up,
            .not_north => direction != .north,
            .not_south => direction != .south,
            .not_west => direction != .west,
            .not_east => direction != .east,
        };
    }
};

pub const Tnt = struct {
    pub const id = "minecraft:tnt";
    pub const Configuration = struct {
        seed: u64 = 0x746e74,
    };
    pub const Dependencies = struct {
        entities: *entities.Entities,
        players: *Players,
        player_states: *PlayerStates,
        mobs: *Mobs,
        explosions: *Explosions,
        hits: *Hits,
        fire: *Fire,
        world_blocks: *WorldBlocks,
        actions: *ItemActions,
        held_items: *HeldItems,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
        syncs: *entity_sync.EntitySyncs,
        generators: *lightning_rod.Generators,
        digests: *lightning_rod.Digests,
    };

    const record_prefix = 0x54;
    /// Its rows: its motion, fuse and fall, and its identity and the rest.
    const Kept = entities.durable.Rows(.{ .prefix = record_prefix, .tail = Saved.tail_bytes, .rest = entities.identity_bytes + Saved.encoded_size });

    deps: Dependencies,
    config: Configuration,
    kind: u32,
    kinds: entities.Kinds,
    primed: entities.KindTable(Row),
    places: *entities.Places,
    scratch: []entities.Id,
    seeds: std.Random.DefaultPrng,
    table: records.Table,
    /// Rows of its table, which come with their column.
    rows_here: records.Arriving = undefined,
    retired: []entities.Id,
    retired_count: usize = 0,
    /// Hits on primed TNT, which projectiles bounce off, all told.
    struck: u64 = 0,
    /// What clients are sent of primed TNT.
    sync: *Sync = undefined,
    work: block_effects.Scratch = .{},
    /// By state, the weak signal it gives its neighbours.
    signals: []Signal,
    tnt_state: u16,
    air_state: u16,
    flint_and_steel: u32,
    fire_charge: u32,

    pub const allocate = init;

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Tnt {
        const self = try allocator.create(Tnt);
        const bound = deps.entities.directory.capacity();
        const kind: u32 = @intCast(registry.entityId("minecraft:tnt") orelse return error.UnknownEntityType);
        const kinds: entities.Kinds = .of(&.{kind});
        self.* = .{
            .deps = deps,
            .config = config,
            .kind = kind,
            .kinds = kinds,
            .primed = try .init(allocator, &deps.entities.pool, &deps.entities.directory, kinds),
            .places = &deps.entities.places,
            .scratch = try Reserved(entities.Id).places(allocator, bound),
            .seeds = .init(config.seed),
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .retired = try Reserved(entities.Id).places(allocator, bound),
            .signals = try allocator.alloc(Signal, registry.block_state_names.len),
            .tnt_state = state_names.id("minecraft:tnt[unstable=false]") orelse return error.UnknownBlockState,
            .air_state = state_names.id("minecraft:air") orelse return error.UnknownBlockState,
            .flint_and_steel = @intCast(registry.itemId("minecraft:flint_and_steel") orelse return error.UnknownItem),
            .fire_charge = @intCast(registry.itemId("minecraft:fire_charge") orelse return error.UnknownItem),
        };
        try deps.digests.register(.init(Tnt, self, id, Tnt.digest));
        try deps.generators.keep(id ++ ".seeds", .xoshiro(&self.seeds));
        for (registry.blocks) |info| {
            const first: usize = @intCast(info.min_state);
            const signals = self.signals[first .. @as(usize, @intCast(info.max_state)) + 1];
            const default = registry.block_state_names[@intCast(info.default_state)];
            if (!signalling(default[0 .. std.mem.indexOfScalar(u8, default, '[') orelse default.len])) {
                @memset(signals, .none);
                continue;
            }
            for (signals, first..) |*signal, state| signal.* = signalOf(registry.block_state_names[state]);
        }
        // EntityType.TNT's clientTrackingRange of 10 chunks.
        try deps.entities.declare(.{ .kinds = kinds, .tracking_range = 10 * 16, .half_width = box_size / 2 });
        self.sync = try Sync.register(allocator, deps.syncs, .{
            .kind = self,
            .order = 50,
            .tracking = .{ .kinds = kinds },
            .write_data = writeData,
            .body = syncBody,
            .identity = identity,
            .visit = visit,
            .gone = gone,
            // EntityType.TNT's updateInterval.
            .client = .{ .unpredictable = .{ .update_interval = 10 } },
        });
        try deps.entities.addTicker(.init(Tnt, self, kinds, 1));
        self.rows_here = try Kept.bring(deps.record_workspaces, self.table);
        try deps.entities.addColumnHolder(.init(Tnt, self, loadColumns, unloadColumns));
        try self.primed.register(deps.entities);
        // PrimedTnt.isPickable: what projectiles hit and bounce off, and where no boat is placed.
        try deps.mobs.deps.collisions.registerRule(kinds, .{ .context = self, .pickable = pickableBox });
        try deps.explosions.registerTarget(kinds, .{ .context = self, .look = lookPrimed, .hit = hitPrimed });
        // PrimedTnt.hurtServer takes nothing, so what strikes it bounces off.
        try deps.hits.registerStruck(kinds, .{ .context = self, .solid = struckSolid, .box = struckBox, .on_ground = struckOnGround, .hurt = struckHurt, .attackable = false });
        const tnt_states = state_names.statesOf("minecraft:tnt") orelse return error.UnknownBlock;
        // TntBlock.dropFromExplosion: none, it primes instead.
        try deps.explosions.registerExploded(&.{"minecraft:tnt"}, .{ .context = self, .run = wasExploded }, false);
        try deps.fire.registerCaughtFire(&.{"minecraft:tnt"}, .{ .context = self, .run = caughtFire });
        try deps.hits.registerProjectileHit(&.{"minecraft:tnt"}, .{ .context = self, .run = projectileHitBlock });
        try deps.world_blocks.on(.placed, tnt_states, .init(Tnt, self, placed));
        try deps.world_blocks.on(.neighbour, tnt_states, .init(Tnt, self, neighbourChanged));
        try deps.actions.on(item_actions.Binding.bind(Tnt, self, use));
        return self;
    }

    /// Whether a block, by its name without properties, is one `signalOf` gives a signal to in some state.
    fn signalling(block: []const u8) bool {
        for ([_][]const u8{ "minecraft:redstone_block", "minecraft:redstone_torch", "minecraft:redstone_wall_torch", "minecraft:lever" }) |name| {
            if (std.mem.eql(u8, block, name)) return true;
        }
        return std.mem.endsWith(u8, block, "_button");
    }

    /// The weak signal of a state, by its name.
    fn signalOf(name: []const u8) Signal {
        if (std.mem.eql(u8, name, "minecraft:redstone_block")) return .all;
        if (std.mem.startsWith(u8, name, "minecraft:redstone_torch[")) return if (std.mem.findPosLinear(u8, name, 0, "lit=true") != null) .not_up else .none;
        if (std.mem.startsWith(u8, name, "minecraft:redstone_wall_torch[")) {
            if (std.mem.findPosLinear(u8, name, 0, "lit=true") == null) return .none;
            if (std.mem.findPosLinear(u8, name, 0, "facing=north") != null) return .not_north;
            if (std.mem.findPosLinear(u8, name, 0, "facing=south") != null) return .not_south;
            if (std.mem.findPosLinear(u8, name, 0, "facing=west") != null) return .not_west;
            return .not_east;
        }
        const powered = std.mem.findPosLinear(u8, name, 0, "powered=true") != null;
        if (powered and (std.mem.startsWith(u8, name, "minecraft:lever[") or std.mem.findPosLinear(u8, name, 0, "_button[") != null)) return .all;
        return .none;
    }

    pub fn count(self: *const Tnt) usize {
        return self.primed.standingCount();
    }

    pub fn ids(self: *Tnt) []const entities.Id {
        return self.primed.idsInto(self.scratch);
    }

    pub fn shape(self: *const Tnt) entities.Shape {
        return .{ .kind = self.kind, .half_width = box_size / 2, .height = box_size };
    }

    pub fn boxAt(position: [3]f64) Box {
        return body.makeBox(position, box_size, box_size);
    }

    pub const Spawn = struct {
        world: u32,
        position: [3]f64,
        owner: ?u128 = null,
        /// The fuse it is given, or the constructor's own.
        fuse: ?i16 = null,
    };

    /// new PrimedTnt(level, x, y, z, owner) and Level.addFreshEntity: thrown a little to one side
    /// and up, by a draw of the level's random.
    pub fn spawn(self: *Tnt, request: Spawn) !entities.Id {
        const random = self.deps.mobs.levelRandom();
        const angle = random.nextDouble() * @as(f64, @as(f32, std.math.pi * 2.0));
        const velocity: [3]f64 = .{ -@sin(angle) * 0.02, @as(f32, 0.2), -@cos(angle) * 0.02 };
        return self.add(request, velocity);
    }

    /// EntityType.create's PrimedTnt, as /summon makes one: still, drawing nothing, with the fuse
    /// its data starts with unless given.
    pub fn summon(self: *Tnt, request: Spawn) !entities.Id {
        return self.add(request, @splat(0));
    }

    /// TntBlock.wasExploded's PrimedTnt: the constructor's draw, then a short fuse of the level's
    /// random.
    fn spawnShort(self: *Tnt, request: Spawn) !entities.Id {
        const random = self.deps.mobs.levelRandom();
        const angle = random.nextDouble() * @as(f64, @as(f32, std.math.pi * 2.0));
        const velocity: [3]f64 = .{ -@sin(angle) * 0.02, @as(f32, 0.2), -@cos(angle) * 0.02 };
        var short = request;
        short.fuse = @intCast(random.nextIntBounded(default_fuse / 4) + default_fuse / 8);
        return self.add(short, velocity);
    }

    fn add(self: *Tnt, request: Spawn, velocity: [3]f64) !entities.Id {
        for (request.position) |component| assert(std.math.isFinite(component) and @abs(component) <= 30_000_000);
        errdefer self.deps.storage.fail();
        const entity = self.deps.entities.next_id;
        const state: entities.Body = .{ .uuid = self.uuidOf(entity), .world = request.world, .position = request.position, .velocity = velocity };
        if (!entities.valid(state)) return error.InvalidEntity;
        const created = try self.deps.entities.reserveIds(1);
        assert(created == entity);
        const slot = try self.primed.enter(self.deps.entities, entity, self.shape(), .{
            .body = state,
            .entity = .{ .random = JavaRandom.init(@bitCast(self.seeds.next())), .old_position = request.position },
            .tnt = .{ .fuse = request.fuse orelse default_fuse, .owner = request.owner },
        });
        self.sync.mark(slot);
        return entity;
    }

    fn uuidOf(self: *Tnt, entity: entities.Id) u128 {
        var random = std.Random.DefaultPrng.init(self.config.seed ^ entity);
        var uuid = random.random().int(u128);
        uuid = (uuid & ~(@as(u128, 0xf) << 76)) | (@as(u128, 4) << 76);
        uuid = (uuid & ~(@as(u128, 0x3) << 62)) | (@as(u128, 2) << 62);
        return uuid;
    }

    // The block.

    /// TntBlock.prime: TNT in its place, lit by whoever lit it, with the sound of its fuse.
    fn prime(self: *Tnt, world: u32, position: chunks.Position, owner: ?u128) !void {
        const at: [3]f64 = .{ @as(f64, @floatFromInt(position.x)) + 0.5, @floatFromInt(position.y), @as(f64, @floatFromInt(position.z)) + 0.5 };
        _ = try self.spawn(.{ .world = world, .position = at, .owner = owner });
        const mobs = self.deps.mobs;
        mobs.effects.sound(world, .{ .x = at[0], .y = at[1], .z = at[2] }, "minecraft:entity.tnt.primed", .blocks, 1.0, 1.0, @bitCast(mobs.sound_seeds.next()), null);
    }

    /// Level.hasNeighborSignal, as far as weak signals go: a neighbour that gives one this way.
    fn hasNeighborSignal(self: *Tnt, world: u32, position: chunks.Position) !bool {
        var around: [6]chunks.Position = undefined;
        for (reactions.neighbour_order, &around) |direction, *at| at.* = direction.from(position);
        const states = try self.deps.world_blocks.read(6, world, around);
        for (reactions.neighbour_order, states) |direction, state| if (self.signals[state].reaches(direction)) return true;
        return false;
    }

    /// TntBlock.onPlace: TNT placed by a signal goes off at once.
    fn placed(self: *Tnt, reaction: reactions.Reaction) !void {
        if (reaction.other == self.tnt_state or reaction.other == reaction.state) return;
        try self.primeIfPowered(reaction);
    }

    /// TntBlock.neighborChanged.
    fn neighbourChanged(self: *Tnt, reaction: reactions.Reaction) !void {
        try self.primeIfPowered(reaction);
    }

    fn primeIfPowered(self: *Tnt, reaction: reactions.Reaction) !void {
        if (!try self.hasNeighborSignal(reaction.world, reaction.position)) return;
        try self.prime(reaction.world, reaction.position, null);
        // Level.removeBlock.
        try self.deps.world_blocks.set(reaction.world, &.{.{ .position = reaction.position, .state = self.air_state }}, .{});
    }

    /// TntBlock.wasExploded: an explosion primes it on a short fuse, lit by whoever set it off.
    fn wasExploded(context: *anyopaque, world: u32, position: chunks.Position, _: u16, owner: ?u128) anyerror!void {
        const self: *Tnt = @ptrCast(@alignCast(context));
        const at: [3]f64 = .{ @as(f64, @floatFromInt(position.x)) + 0.5, @floatFromInt(position.y), @as(f64, @floatFromInt(position.z)) + 0.5 };
        _ = try self.spawnShort(.{ .world = world, .position = at, .owner = owner });
    }

    /// Whether a state is a TNT block.
    pub fn isBlock(self: *const Tnt, state: u16) bool {
        return state == self.tnt_state or std.mem.startsWith(u8, registry.block_state_names[state], "minecraft:tnt[");
    }

    /// TntBlock.onProjectileHit, for a burning projectile that may act there: lit by whoever shot
    /// it, the block goes.
    pub fn projectileHit(self: *Tnt, world: u32, position: chunks.Position, owner: ?u128) !void {
        try self.prime(world, position, owner);
        try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = self.air_state }}, .{});
    }

    /// TntBlock.prime from FireBlock.checkBurnOut: the fire took the block already, and nobody lit it.
    fn caughtFire(context: *anyopaque, world: u32, position: chunks.Position) anyerror!void {
        const self: *Tnt = @ptrCast(@alignCast(context));
        try self.prime(world, position, null);
    }

    /// TntBlock.useItemOn: flint and steel or a fire charge lights it, wearing the one or using up
    /// the other. Sneaking with something in hand passes the block's use by.
    fn use(self: *Tnt, context: *const item_actions.Context) !item_actions.Result {
        const hit = context.hit orelse return .pass;
        const kind = context.item.kind;
        if (kind != self.flint_and_steel and kind != self.fire_charge) return .pass;
        const player = context.player;
        if (player.flags.sneaking) return .pass;
        const position: chunks.Position = .{ .x = hit.position.x, .y = hit.position.y, .z = hit.position.z };
        const state = (try self.deps.world_blocks.read(1, player.world, .{position}))[0];
        if (!self.isBlock(state)) return .pass;
        try self.prime(player.world, position, player.uuid);
        try self.deps.world_blocks.set(player.world, &.{.{ .position = position, .state = self.air_state }}, .{});
        if (kind == self.flint_and_steel) try self.deps.held_items.wear(context.player, context.hand, 1) else try self.deps.held_items.consume(context.player, context.hand);
        return .applied;
    }

    // Ticking.

    pub fn prepareTick(self: *Tnt) !void {
        errdefer self.deps.storage.fail();
        try self.forgetRetired();
    }

    pub fn tickRun(self: *Tnt, stretch: entities.Entities.Stretch) !void {
        errdefer self.deps.storage.fail();
        for (stretch.slots) |slot| try self.tickOne(slot);
    }

    pub fn finishTick(self: *Tnt) !void {
        errdefer self.deps.storage.fail();
        try self.forgetRetired();
    }

    /// PrimedTnt.tick, which no Entity.baseTick precedes: it falls, moves, meets the blocks it
    /// passed, slows, and on its fuse's last tick goes and explodes. Until then water and lava
    /// push it.
    fn tickOne(self: *Tnt, slot: u32) !void {
        const row = self.primed.ref(slot);
        const state = row.field("body");
        if (state.removed) return;
        const entity = row.field("entity");
        const primed = row.field("tnt");
        if (!self.places.ticks(entities.space.columnOf(state.world, state.position))) return;
        const before = state.position;
        const level = self.deps.mobs.level(state.world);
        entity.old_position = state.position;
        // Entity.applyGravity adds (0, -gravity, 0), which turns a zero along x or z positive.
        state.velocity = .{ state.velocity[0] + 0.0, state.velocity[1] - gravity, state.velocity[2] + 0.0 };
        const movement = try self.move(&level, slot, state, entity);
        try self.applyEffects(&level, slot, state, entity, if (movement) |kept| &.{kept} else &.{});
        // Entity.getAirDrag, the float 0.98, from 26.2.
        for (&state.velocity) |*axis| axis.* *= @as(f64, @as(f32, 0.98));
        if (state.on_ground) state.velocity = .{ state.velocity[0] * 0.7, state.velocity[1] * -0.5, state.velocity[2] * 0.7 };
        primed.fuse -= 1;
        state.changes.dirty = true;
        self.sync.mark(slot);
        if (primed.fuse <= 0) {
            self.discard(slot);
            try self.explode(slot, state.*, primed.*);
        } else {
            try self.updateFluids(&level, state, entity);
        }
        if (!std.meta.eql(before, state.position)) try self.places.move(slot, state.world, state.position);
    }

    /// PrimedTnt.explode: from a sixteenth of the way up its box, TNT's interaction.
    fn explode(self: *Tnt, slot: u32, state: entities.Body, primed: Primed) !void {
        const center: [3]f64 = .{ state.position[0], state.position[1] + @as(f64, box_size) * 0.0625, state.position[2] };
        try self.deps.explosions.explode(.{
            .world = state.world,
            .center = center,
            .radius = primed.power,
            .interaction = .destroy,
            .direct = .{ .slot = slot, .position = state.position },
            .owner = primed.owner,
        });
    }

    /// Entity.discard: gone at once to the world, its record let go after the tick.
    fn discard(self: *Tnt, slot: u32) void {
        const state = self.primed.group(slot, "body");
        if (state.removed) return;
        state.removed = true;
        self.retired[self.retired_count] = self.deps.entities.directory.entry(slot).id;
        self.retired_count += 1;
    }

    /// Primed TNT as Entity.move takes it, never stepping up.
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

    /// Entity.move(MoverType.SELF) for TNT, which emits nothing: the movement it keeps for the
    /// block effects, if it moved.
    fn move(self: *Tnt, level: *const body.Level, slot: u32, state: *entities.Body, entity: *bodies.Entity) !?block_effects.Movement {
        const moving = mover(slot, state, entity);
        const moved = try entity_move.begin(level, moving, state.velocity);
        self.checkFallDamage(level, state, entity, moved.moved[1], moved.on_state);
        try entity_move.finish(level, moving, moved, .{ .gravity = gravity, .air_drag = 0.98 });
        return moved.kept;
    }

    /// Entity.checkFallDamage: it falls further out of water, and lands. Of the blocks it may land
    /// on, only farmland draws from the level's random for what is not living.
    fn checkFallDamage(self: *Tnt, level: *const body.Level, state: *const entities.Body, entity: *bodies.Entity, moved_y: f64, on_state: u16) void {
        if (!entity.touching_water and moved_y < 0) entity.fall_distance -= @as(f64, @as(f32, @floatCast(moved_y)));
        if (!state.on_ground) return;
        if (entity.fall_distance > 0 and level.blocks.get(on_state).kind == .farmland) _ = self.deps.mobs.levelRandom().nextFloat();
        entity.fall_distance = 0;
    }

    /// Entity.updateInWaterStateAndDoFluidPushing. TNT is never past its first tick, as it never
    /// runs baseTick, so it never splashes.
    fn updateFluids(self: *Tnt, level: *const body.Level, state: *entities.Body, entity: *bodies.Entity) !void {
        const box = boxAt(state.position);
        const water = try fluids.heightAndPush(level, box, &state.velocity, .water, 0.014);
        if (water.touching) {
            entity.fall_distance = 0;
            entity.touching_water = true;
        } else entity.touching_water = false;
        _ = try fluids.heightAndPush(level, box, &state.velocity, .lava, if (self.deps.mobs.ultrawarm(state.world)) 0.007 else 0.0023333333333333335);
    }

    fn applyEffects(self: *Tnt, level: *const body.Level, slot: u32, state: *entities.Body, entity: *bodies.Entity, recorded: []const block_effects.Movement) !void {
        const effects_context: EffectsContext = .{ .tnt = self, .level = level, .slot = slot, .state = state, .entity = entity };
        const host: EffectsHost = .{
            .context = &effects_context,
            .level = level,
            .scratch = &self.work,
            .random = &entity.random,
            .level_random = self.deps.mobs.levelRandom(),
            .mob_griefing = self.deps.mobs.mobGriefing(),
            .rain = self.deps.mobs.deps.rain,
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

    const EffectsContext = struct { tnt: *Tnt, level: *const body.Level, slot: u32, state: *const entities.Body, entity: *const bodies.Entity };
    const EffectsHost = block_effects.Host(*const EffectsContext);

    const EffectsAnswers = struct {
        fn alive(at: *const EffectsContext) bool {
            return !at.state.removed;
        }
        /// EntityType.TNT is fireImmune.
        fn fireImmune(_: *const EffectsContext) anyerror!bool {
            return true;
        }
        fn onPosition(at: *const EffectsContext, depth: f32) anyerror![3]i32 {
            return body.onPos(at.level, at.entity.supporting, at.state.position, depth);
        }
        /// PrimedTnt.hurtServer: nothing hurts it.
        fn hurt(_: *const EffectsContext, _: bodies.damage_types.DamageType, _: f32) anyerror!bool {
            return false;
        }
        fn playSound(at: *const EffectsContext, name: []const u8, volume: f32, pitch: f32) void {
            const mobs = at.tnt.deps.mobs;
            const position = at.state.position;
            mobs.effects.sound(at.level.world, .{ .x = position[0], .y = position[1], .z = position[2] }, name, .neutral, volume, pitch, @bitCast(mobs.sound_seeds.next()), null);
        }
        fn destroyBlock(at: *const EffectsContext, position: [3]i32) anyerror!void {
            return at.tnt.deps.mobs.deps.block_edits.destroyBlock(at.level.world, position);
        }
    };

    // What explosions and projectiles do to TNT.

    fn pickableBox(raw: *anyopaque, slot: u32) anyerror!?Box {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        const state = self.primed.group(slot, "body");
        if (state.removed) return null;
        return boxAt(state.position);
    }

    fn lookPrimed(raw: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        const state = self.primed.group(slot, "body");
        if (state.removed) return null;
        // ServerExplosion pushes primed TNT from its feet.
        return .{ .position = state.position, .box = boxAt(state.position), .eye_y = state.position[1] };
    }

    /// PrimedTnt.hurtServer takes nothing: the push alone moves it.
    fn hitPrimed(raw: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        const state = self.primed.group(slot, "body");
        assert(!state.removed);
        for (&state.velocity, hit.direction) |*axis, direction| axis.* += direction * hit.strength;
        // Entity.needsSync.
        state.changes.impulse = true;
        state.changes.dirty = true;
        self.sync.mark(slot);
        return null;
    }

    fn struckSolid(raw: *anyopaque, slot: u32) bool {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        return !self.primed.group(slot, "body").removed;
    }

    fn struckBox(raw: *anyopaque, slot: u32) Box {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        return boxAt(self.primed.group(slot, "body").position);
    }

    fn struckOnGround(raw: *anyopaque, slot: u32) bool {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        return self.primed.group(slot, "body").on_ground;
    }

    fn struckHurt(raw: *anyopaque, _: u32, _: f32, _: hits_module.Attacker) anyerror!bool {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        self.struck += 1;
        return false;
    }

    /// TntBlock.onProjectileHit: a burning projectile that may act there lights it, by whoever
    /// shot it, and the block goes.
    fn projectileHitBlock(raw: *anyopaque, hit: hits_module.BlockHit) anyerror!void {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        if (!hit.burning or !hit.may_interact) return;
        try self.projectileHit(hit.world, hit.position, hit.owner);
    }

    // Storage.

    /// Removed, they leave the world and the store at once. Their slots stay until replication has
    /// told every client, as a slot taken again before then would be another entity to them.
    fn forgetRetired(self: *Tnt) !void {
        var writer: Kept.Writer = .init(self.table);
        for (self.retired[0..self.retired_count]) |entity| {
            const slot = self.primed.slotOf(entity) orelse continue;
            assert(self.primed.group(slot, "body").removed);
            try writer.forget(entity, self.deps.entities.stored(slot));
            self.deps.entities.places.remove(entity);
        }
        try writer.flush();
        self.retired_count = 0;
    }

    // Replication: ServerEntity on EntityType.TNT's interval, its fuse going as it burns down.

    /// Lets go of a removed one in a slot, once no client knows of it, its slot free to be taken
    /// again.
    fn release(self: *Tnt, slot: u32) !void {
        if (self.sync.viewed(slot)) return;
        if (self.primed.slotOf(self.deps.entities.directory.entry(slot).id) != slot or !self.primed.group(slot, "body").removed) return;
        try self.sync.forget(slot);
        self.primed.leave(self.deps.entities, slot);
    }

    fn gone(self: *Tnt, slot: u32) !void {
        try self.sync.gone(slot);
        try self.release(slot);
    }

    fn visit(self: *Tnt, slots: []const u32) !void {
        for (slots) |slot| {
            if (self.primed.slotOf(self.deps.entities.directory.entry(slot).id) != slot) continue;
            const row = self.primed.ref(slot);
            const state = row.field("body");
            // Removed: its removal goes with tracking's changes, and the slot once no client has it.
            if (state.removed) {
                try self.release(slot);
                continue;
            }
            try self.sync.update(slot, .{ .impulse = state.changes.impulse, .data = .{ .burning = row.field("entity").fire_ticks > 0, .fuse = row.field("tnt").fuse } });
            state.changes.impulse = false;
        }
    }

    fn writeData(_: *Tnt, entries: *entity_sync.Entries, data: Data, changes: Sync.DataChanges) !void {
        if (changes.contains(.burning)) try entries.putByte(0, if (data.burning) 1 else 0);
        if (changes.contains(.fuse)) try entries.putInt(8, data.fuse);
    }

    fn identity(self: *Tnt, slot: u32) Sync.Identity {
        return .{ .uuid = self.primed.group(slot, "body").uuid, .entity_type = self.deps.entities.directory.entry(slot).kind };
    }

    fn syncBody(self: *Tnt, slot: u32) Sync.Body {
        const state = self.primed.group(slot, "body");
        return .{ .position = state.position, .velocity = state.velocity, .yaw = state.yaw, .pitch = state.pitch, .on_ground = state.on_ground };
    }

    /// What vanilla synchronizes for primed TNT that changes: Entity's flags and PrimedTnt's fuse.
    /// Its block state stays TNT's, as nothing here sets another.
    const Data = struct {
        burning: bool = false,
        fuse: i32 = default_fuse,
    };
    const Sync = entity_sync.Sync(Data, Tnt);

    /// Every primed TNT's state and body, for telling two runs apart.
    pub fn digest(self: *Tnt) !u64 {
        var sum: u64 = 0;
        for (self.ids()) |entity| {
            const row = self.primed.ref(self.primed.slotOf(entity).?).get();
            var hasher = std.hash.Wyhash.init(entity);
            // The owner by value and whether there is one: a null optional's payload is undefined,
            // whatever the memory last held.
            hasher.update(std.mem.asBytes(&row.tnt.fuse));
            const owner: u128 = row.tnt.owner orelse 0;
            hasher.update(&.{@intFromBool(row.tnt.owner != null)});
            hasher.update(std.mem.asBytes(&owner));
            hasher.update(std.mem.asBytes(&row.tnt.power));
            hasher.update(std.mem.asBytes(&row.body.on_ground));
            inline for (.{ "fall_distance", "stuck", "fire_ticks", "touching_water" }) |name| hasher.update(std.mem.asBytes(&@field(row.entity, name)));
            hasher.update(std.mem.asBytes(&row.body.removed));
            if (!row.body.removed) entities.hashBody(&hasher, self.kind, row.body);
            sum +%= hasher.final();
        }
        return sum;
    }

    fn unloadColumn(self: *Tnt, column: entities.Column) anyerror!void {
        var writer: Kept.Writer = .init(self.table);
        var leaving_count: usize = 0;
        var walk = self.places.space.entries(column, self.kinds);
        while (walk.next()) |entry| {
            self.scratch[leaving_count] = entry.id;
            leaving_count += 1;
        }
        for (self.scratch[0..leaving_count]) |entity| {
            const slot = self.primed.slotOf(entity).?;
            const row = self.primed.ref(slot).get();
            const stored = self.deps.entities.stored(slot);
            if (row.body.removed) {
                try writer.forget(entity, stored);
            } else {
                try writer.save(entity, stored, entities.space.columnOf(row.body.world, row.body.position), &record(self.kind, row));
            }
            self.primed.leave(self.deps.entities, slot);
        }
        try writer.flush();
    }

    fn loadColumns(self: *Tnt, columns: []const entities.Column) anyerror!void {
        try Kept.load(self.rows_here, columns, Tnt, self, loadColumn);
    }

    fn unloadColumns(self: *Tnt, columns: []const entities.Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column);
    }

    fn loadColumn(self: *Tnt, column: entities.Column, reader: *Kept.Reader) anyerror!void {
        while (try reader.next()) |found| {
            if (self.primed.contains(found.id)) continue;
            const decoded = try entities.decode(found.record.rest[0..entities.identity_bytes], found.record.motion[0..entities.durable.Motion.bytes]);
            if (decoded.kind != self.kind) return error.CorruptTnt;
            const saved = try Saved.decode(found.record.rest[entities.identity_bytes..], found.record.motion[entities.durable.Motion.bytes..]);
            var state = decoded.body;
            state.on_ground = saved.on_ground;
            state.changes.dirty = false;
            const slot = try self.primed.enter(self.deps.entities, found.id, self.shape(), .{
                .body = state,
                .entity = .{
                    .random = JavaRandom.init(@bitCast(self.seeds.next())),
                    .old_position = state.position,
                    .fall_distance = saved.fall_distance,
                    .fire_ticks = saved.fire_ticks,
                    .ticks_frozen = saved.ticks_frozen,
                },
                .tnt = .{ .fuse = saved.fuse, .owner = saved.owner, .power = saved.power },
            });
            self.deps.entities.stored(slot).* = Kept.said(found.record, column);
        }
    }

    /// Its rows as they would be written now.
    fn record(kind: u32, row: Row) Kept.Record {
        var out: Kept.Record = undefined;
        entities.encode(kind, row.body, out.rest[0..entities.identity_bytes], out.motion[0..entities.durable.Motion.bytes]);
        const saved = Saved.of(row);
        out.motion[entities.durable.Motion.bytes..].* = saved.encodeTail();
        out.rest[entities.identity_bytes..].* = saved.encode();
        return out;
    }

    pub fn checkpoint(self: *Tnt, space: storage.Space) !void {
        errdefer space.fail();
        var writer: Kept.Writer = .init(self.table);
        for (self.ids()) |entity| {
            const slot = self.primed.slotOf(entity).?;
            const row = self.primed.ref(slot);
            const state = row.field("body");
            if (state.removed or !state.changes.dirty) continue;
            try writer.save(entity, self.deps.entities.stored(slot), entities.space.columnOf(state.world, state.position), &record(self.kind, row.get()));
            state.changes.dirty = false;
        }
        try writer.flush();
    }
};

test "saved TNT reads back as written" {
    const saved: Saved = .{ .fuse = 37, .owner = 0x1234, .power = 4, .fall_distance = 1.5, .fire_ticks = -1, .ticks_frozen = 3, .on_ground = true };
    try std.testing.expectEqualDeep(saved, try Saved.decode(&saved.encode(), &saved.encodeTail()));
}
