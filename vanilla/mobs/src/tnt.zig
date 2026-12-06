//! TNT: the block, which a redstone signal, flint and steel, a fire charge or an explosion primes,
//! and PrimedTnt, which falls, counts its fuse down and explodes. Primed TNT is kept as boats are,
//! a record beside its body kept with its column, ticked in the tick list's order. Explosions
//! reach mobs and boats through what this registers for them.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const entities = @import("entities");
const records = @import("records");
const storage = @import("storage");
const inventories = @import("inventories");
const lightning_rod = @import("lightning_rod");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const item_actions = @import("vanilla_items").item_actions;
const ItemActions = item_actions.ItemActions;
const Durability = @import("vanilla_items").item_properties.Durability;
const state_names = @import("vanilla_content").state_names;
const explosions_module = @import("vanilla_blocks").explosions;
const bodies = @import("vanilla_bodies");
const Mobs = @import("mobs.zig").Mobs;
const Boats = @import("boats.zig").Boats;
const living = @import("living.zig");
const mob_combat = @import("mob_combat.zig");

const Explosions = explosions_module.Explosions;
const body = bodies.body;
const mth = bodies.mth;
const fluids = bodies.fluids;
const clip = bodies.clip;
const block_effects = bodies.block_effects;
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

/// A primed TNT in memory, and where its record in the store lies.
pub const Primed = struct {
    fuse: i16 = default_fuse,
    /// PrimedTnt.owner, the living entity that lit it, by uuid.
    owner: ?u128 = null,
    power: f32 = default_power,
    /// Entity.random, which only block effects draw from.
    random: JavaRandom,
    old_position: [3]f64,
    on_ground: bool = false,
    on_ground_no_blocks: bool = false,
    supporting: ?[3]i32 = null,
    fall_distance: f64 = 0,
    stuck: [3]f64 = .{ 0, 0, 0 },
    fire_ticks: i32 = 0,
    ticks_frozen: i32 = 0,
    in_powder_snow: bool = false,
    was_touching_water: bool = false,
    removed: bool = false,
    /// Entity.needsSync: an explosion pushed it.
    impulse: bool = false,
    stored: ?entities.Column = null,
    dirty: bool = true,
};

/// What TNT keeps in the store beside its body, as PrimedTnt saves its fuse, owner and power,
/// and Entity its fall, fire, frost and ground.
pub const Saved = struct {
    pub const encoded_size = 39;
    fuse: i16,
    owner: ?u128,
    power: f32,
    fall_distance: f64,
    fire_ticks: i16,
    ticks_frozen: i32,
    on_ground: bool,

    pub fn of(primed: Primed) Saved {
        return .{
            .fuse = primed.fuse,
            .owner = primed.owner,
            .power = primed.power,
            .fall_distance = primed.fall_distance,
            .fire_ticks = @intCast(std.math.clamp(primed.fire_ticks, std.math.minInt(i16), std.math.maxInt(i16))),
            .ticks_frozen = primed.ticks_frozen,
            .on_ground = primed.on_ground,
        };
    }

    pub fn encode(self: Saved) [encoded_size]u8 {
        var bytes: [encoded_size]u8 = @splat(0);
        bytes[0] = 1;
        std.mem.writeInt(i16, bytes[1..3], self.fuse, .little);
        bytes[3] = @intFromBool(self.owner != null);
        std.mem.writeInt(u128, bytes[4..20], self.owner orelse 0, .little);
        std.mem.writeInt(u32, bytes[20..24], @bitCast(self.power), .little);
        std.mem.writeInt(u64, bytes[24..32], @bitCast(self.fall_distance), .little);
        std.mem.writeInt(i16, bytes[32..34], self.fire_ticks, .little);
        std.mem.writeInt(i32, bytes[34..38], self.ticks_frozen, .little);
        bytes[38] = @intFromBool(self.on_ground);
        return bytes;
    }

    pub fn decode(bytes: []const u8) !Saved {
        if (bytes.len != encoded_size or bytes[0] != 1 or bytes[3] > 1 or bytes[38] > 1) return error.CorruptTnt;
        const power: f32 = @bitCast(std.mem.readInt(u32, bytes[20..24], .little));
        const fall_distance: f64 = @bitCast(std.mem.readInt(u64, bytes[24..32], .little));
        if (!std.math.isFinite(power) or power <= 0 or power > Explosions.max_radius or !std.math.isFinite(fall_distance)) return error.CorruptTnt;
        return .{
            .fuse = std.mem.readInt(i16, bytes[1..3], .little),
            .owner = if (bytes[3] == 1) std.mem.readInt(u128, bytes[4..20], .little) else null,
            .power = power,
            .fall_distance = fall_distance,
            .fire_ticks = std.mem.readInt(i16, bytes[32..34], .little),
            .ticks_frozen = std.mem.readInt(i32, bytes[34..38], .little),
            .on_ground = bytes[38] == 1,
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
        boats: *Boats,
        explosions: *Explosions,
        world_blocks: *WorldBlocks,
        actions: *ItemActions,
        durability: *Durability,
        menus: *PlayerInventory,
        inventories: *inventories.Inventories,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
    };

    const record_prefix = 0x54;
    pub const record_bytes = entities.encoded_bytes + Saved.encoded_size;

    deps: Dependencies,
    config: Configuration,
    kind: u32,
    kinds: entities.Kinds,
    primed: entities.BodyTable(Primed),
    places: *entities.Places,
    scratch: []entities.Id,
    seeds: std.Random.DefaultPrng,
    table: records.Table,
    column_reads: *entities.durable.Prefetch(record_bytes) = undefined,
    retired: []entities.Id,
    retired_count: usize = 0,
    /// Primed TNT whose replicated state changed since replication last looked.
    replicated: lightning_rod.system.IndexSet,
    work: block_effects.Scratch = .{},
    /// By state, the weak signal it gives its neighbours.
    signals: []Signal,
    tnt_state: u16,
    air_state: u16,
    flint_and_steel: u32,
    fire_charge: u32,
    item_scratch: std.heap.FixedBufferAllocator,
    wear_random: std.Random.DefaultPrng,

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
            .primed = try .init(allocator, deps.entities, kinds),
            .places = &deps.entities.places,
            .scratch = try allocator.alloc(entities.Id, bound),
            .seeds = .init(config.seed),
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .retired = try allocator.alloc(entities.Id, bound),
            .replicated = try .init(allocator, bound),
            .signals = try allocator.alloc(Signal, registry.block_state_names.len),
            .tnt_state = state_names.id("minecraft:tnt[unstable=false]") orelse return error.UnknownBlockState,
            .air_state = state_names.id("minecraft:air") orelse return error.UnknownBlockState,
            .flint_and_steel = @intCast(registry.itemId("minecraft:flint_and_steel") orelse return error.UnknownItem),
            .fire_charge = @intCast(registry.itemId("minecraft:fire_charge") orelse return error.UnknownItem),
            .item_scratch = .init(try allocator.alloc(u8, 1024)),
            .wear_random = .init(config.seed ^ 0x77656172),
        };
        for (self.signals, 0..) |*signal, state| signal.* = signalOf(registry.block_state_names[state]);
        // EntityType.TNT's clientTrackingRange of 10 chunks.
        try deps.entities.declare(.{ .kinds = kinds, .tracking_range = 10 * 16 });
        try deps.entities.addTicker(.init(Tnt, self, kinds, 1));
        self.column_reads = try allocator.create(entities.durable.Prefetch(record_bytes));
        try deps.entities.addColumnHolder(.init(Tnt, self, loadColumns, unloadColumns));
        try self.primed.register();
        try deps.explosions.register(kinds, .{ .context = self, .look = lookPrimed, .hit = hitPrimed });
        try deps.explosions.register(deps.mobs.kinds, .{ .context = self, .look = lookMob, .hit = hitMob });
        try deps.explosions.register(deps.boats.kinds, .{ .context = self, .look = lookBoat, .hit = hitBoat });
        const tnt_states = [_]u16{ self.tnt_state, state_names.id("minecraft:tnt[unstable=true]") orelse return error.UnknownBlockState };
        // TntBlock.dropFromExplosion: none, it primes instead.
        try deps.explosions.onExploded(&tnt_states, .{ .context = self, .run = wasExploded }, false);
        try deps.world_blocks.on(.placed, &tnt_states, .init(Tnt, self, placed));
        try deps.world_blocks.on(.neighbour, &tnt_states, .init(Tnt, self, neighbourChanged));
        try deps.actions.on(item_actions.Binding.bind(Tnt, self, use));
        return self;
    }

    /// The weak signal of a state, by its name.
    fn signalOf(name: []const u8) Signal {
        if (std.mem.eql(u8, name, "minecraft:redstone_block")) return .all;
        if (std.mem.startsWith(u8, name, "minecraft:redstone_torch[")) return if (std.mem.indexOf(u8, name, "lit=true") != null) .not_up else .none;
        if (std.mem.startsWith(u8, name, "minecraft:redstone_wall_torch[")) {
            if (std.mem.indexOf(u8, name, "lit=true") == null) return .none;
            if (std.mem.indexOf(u8, name, "facing=north") != null) return .not_north;
            if (std.mem.indexOf(u8, name, "facing=south") != null) return .not_south;
            if (std.mem.indexOf(u8, name, "facing=west") != null) return .not_west;
            return .not_east;
        }
        const powered = std.mem.indexOf(u8, name, "powered=true") != null;
        if (powered and (std.mem.startsWith(u8, name, "minecraft:lever[") or std.mem.indexOf(u8, name, "_button[") != null)) return .all;
        return .none;
    }

    pub fn count(self: *const Tnt) usize {
        return self.primed.count();
    }

    pub fn ids(self: *Tnt) []const entities.Id {
        return self.primed.ids(self.scratch);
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
        const random = self.deps.explosions.levelRandom();
        const angle = random.nextDouble() * @as(f64, @as(f32, std.math.pi * 2.0));
        const velocity: [3]f64 = .{ -@sin(angle) * 0.02, @as(f32, 0.2), -@cos(angle) * 0.02 };
        return self.add(request, velocity);
    }

    /// TntBlock.wasExploded's PrimedTnt: the constructor's draw, then a short fuse of the level's
    /// random.
    fn spawnShort(self: *Tnt, request: Spawn) !entities.Id {
        const random = self.deps.explosions.levelRandom();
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
        const state: entities.State = .{ .uuid = self.uuidOf(entity), .kind = self.kind, .world = request.world, .position = request.position, .velocity = velocity };
        if (!entities.valid(state)) return error.InvalidEntity;
        const created = try self.deps.entities.reserveIds(1);
        assert(created == entity);
        const primed: Primed = .{
            .fuse = request.fuse orelse default_fuse,
            .owner = request.owner,
            .random = JavaRandom.init(@bitCast(self.seeds.next())),
            .old_position = request.position,
        };
        try self.primed.add(entity, state, primed, self.shape());
        self.replicated.insert(self.primed.slotOf(entity).?);
        return entity;
    }

    fn uuidOf(self: *Tnt, entity: entities.Id) u128 {
        var random = std.Random.DefaultPrng.init(self.config.seed ^ entity);
        var uuid = random.random().int(u128);
        uuid = (uuid & ~(@as(u128, 0xf) << 76)) | (@as(u128, 4) << 76);
        uuid = (uuid & ~(@as(u128, 0x3) << 62)) | (@as(u128, 2) << 62);
        return uuid;
    }

    pub fn get(self: *Tnt, entity: entities.Id) !?struct { primed: Primed, body: ?entities.State } {
        const primed = try self.primed.getById(entity) orelse return null;
        return .{ .primed = primed, .body = try self.deps.entities.getById(entity) };
    }

    // The block.

    /// TntBlock.prime: TNT in its place, lit by whoever lit it, with the sound of its fuse.
    fn prime(self: *Tnt, world: u32, position: chunks.Position, owner: ?u128) !void {
        const at: [3]f64 = .{ @as(f64, @floatFromInt(position.x)) + 0.5, @floatFromInt(position.y), @as(f64, @floatFromInt(position.z)) + 0.5 };
        const entity = try self.spawn(.{ .world = world, .position = at, .owner = owner });
        const placed_at = (try self.deps.entities.getById(entity)).?.position;
        const mobs = self.deps.mobs;
        mobs.effects.sound(world, .{ .x = placed_at[0], .y = placed_at[1], .z = placed_at[2] }, "minecraft:entity.tnt.primed", .blocks, 1.0, 1.0, @bitCast(mobs.sound_seeds.next()), null);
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
        if (state != self.tnt_state and !std.mem.startsWith(u8, registry.block_state_names[state], "minecraft:tnt[")) return .pass;
        try self.prime(player.world, position, player.uuid);
        try self.deps.world_blocks.set(player.world, &.{.{ .position = position, .state = self.air_state }}, .{});
        if (kind == self.flint_and_steel) try self.wear(context) else try self.consume(context);
        return .applied;
    }

    fn heldSlot(self: *Tnt, context: *const item_actions.Context) inventories.Slot {
        const player = context.player;
        const index: u16 = if (context.hand == .off) 45 else 36 + @as(u16, self.deps.player_states.of(player).selected_slot);
        return .{ .owner = player.uuid, .index = index };
    }

    /// ItemStack.hurtAndBreak by one, but in creative.
    fn wear(self: *Tnt, context: *const item_actions.Context) !void {
        const player = context.player;
        if (self.deps.player_states.of(player).gamemode == .creative) return;
        const at = self.heldSlot(context);
        const held = try self.deps.inventories.get(at);
        const stack = held.stack orelse return;
        self.item_scratch.reset();
        const worn = try self.deps.durability.wear(stack, .{ .amount = 1, .slot = if (context.hand == .off) 1 else 0, .actor = player, .random = self.wear_random.random(), .scratch = &self.item_scratch });
        if (std.meta.eql(worn, held.stack)) return;
        const committed = try self.deps.inventories.set(at, held.revision, worn);
        assert(committed);
        self.deps.menus.changed(player.handle.?.index);
    }

    /// ItemStack.consume of one, but for who has infinite materials.
    fn consume(self: *Tnt, context: *const item_actions.Context) !void {
        const player = context.player;
        if (self.deps.player_states.of(player).gamemode == .creative) return;
        const at = self.heldSlot(context);
        const held = try self.deps.inventories.get(at);
        var stack = held.stack orelse return;
        const left: ?inventories.Stack = if (stack.count <= 1) null else left: {
            stack.count -= 1;
            break :left stack;
        };
        const committed = try self.deps.inventories.set(at, held.revision, left);
        assert(committed);
        self.deps.menus.changed(player.handle.?.index);
    }

    // Ticking.

    pub fn prepareTick(self: *Tnt) !void {
        errdefer self.deps.storage.fail();
        try self.forgetRetired();
    }

    pub fn tickRun(self: *Tnt, run: []const entities.order.Entry) !void {
        errdefer self.deps.storage.fail();
        for (run) |entry| try self.tickOne(entry.slot);
    }

    pub fn finishTick(self: *Tnt) !void {
        errdefer self.deps.storage.fail();
        try self.forgetRetired();
    }

    /// PrimedTnt.tick, which no Entity.baseTick precedes: it falls, moves, meets the blocks it
    /// passed, slows, and on its fuse's last tick goes and explodes. Until then water and lava
    /// push it.
    fn tickOne(self: *Tnt, slot: u32) !void {
        const primed = self.primed.ptr(slot);
        if (primed.removed) return;
        const state = self.deps.entities.body(slot) orelse return error.CorruptTnt;
        if (!self.places.ticks(entities.space.columnOf(state.world, state.position))) return;
        const before = state.*;
        const level = self.deps.mobs.level(state.world);
        primed.old_position = state.position;
        state.velocity[1] -= gravity;
        const movement = try self.move(&level, slot, state, primed);
        try self.applyEffects(&level, slot, state, primed, if (movement) |kept| &.{kept} else &.{});
        for (&state.velocity) |*axis| axis.* *= 0.98;
        if (primed.on_ground) state.velocity = .{ state.velocity[0] * 0.7, state.velocity[1] * -0.5, state.velocity[2] * 0.7 };
        primed.fuse -= 1;
        primed.dirty = true;
        self.replicated.insert(slot);
        if (primed.fuse <= 0) {
            self.discard(slot);
            try self.explode(slot, state.*, primed.*);
        } else {
            try self.updateFluids(&level, state, primed);
        }
        if (!std.meta.eql(before.position, state.position)) try self.places.move(slot, state.world, state.position);
    }

    /// PrimedTnt.explode: from a sixteenth of the way up its box, TNT's interaction.
    fn explode(self: *Tnt, slot: u32, state: entities.State, primed: Primed) !void {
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
        const primed = self.primed.ptr(slot);
        if (primed.removed) return;
        primed.removed = true;
        self.retired[self.retired_count] = self.deps.entities.directory.entry(slot).id;
        self.retired_count += 1;
    }

    fn moverContext(slot: u32, state: *const entities.State, primed: *const Primed) body.Context {
        return .{ .bottom = state.position[1], .fall_distance = primed.fall_distance, .slot = slot };
    }

    /// Entity.move(MoverType.SELF) for TNT, which never steps up and emits nothing: the movement
    /// it keeps for the block effects, if it moved.
    fn move(self: *Tnt, level: *const body.Level, slot: u32, state: *entities.State, primed: *Primed) !?block_effects.Movement {
        var kept: ?block_effects.Movement = null;
        var requested = state.velocity;
        if (lengthSquared(primed.stuck) > 1.0e-7) {
            requested = .{ requested[0] * primed.stuck[0], requested[1] * primed.stuck[1], requested[2] * primed.stuck[2] };
            primed.stuck = .{ 0, 0, 0 };
            state.velocity = .{ 0, 0, 0 };
        }
        const moved = try body.collide(level, boxAt(state.position), requested, moverContext(slot, state, primed), primed.on_ground, 0);
        const moved_squared = lengthSquared(moved);
        if (moved_squared > 1.0e-7 or lengthSquared(requested) - moved_squared < 1.0e-7) {
            const destination: [3]f64 = .{ state.position[0] + moved[0], state.position[1] + moved[1], state.position[2] + moved[2] };
            if (primed.fall_distance != 0 and moved_squared >= 1.0) {
                if (try clip.clip(level, state.position, destination, .fall_damage_resetting, .water, moverContext(slot, state, primed)) != null) primed.fall_distance = 0;
            }
            kept = .{ .from = state.position, .to = destination, .axis_independent = true };
            state.position = destination;
        }
        const blocked_x = !mth.equal(requested[0], moved[0]);
        const blocked_z = !mth.equal(requested[2], moved[2]);
        const vertical = requested[1] != moved[1];
        primed.on_ground = vertical and requested[1] < 0;
        try self.checkSupportingBlock(level, state, primed, moved);
        const on_position = try onPosition(level, state.position, primed, 0.2);
        const on_state = try level.state(on_position[0], on_position[1], on_position[2]);
        self.checkFallDamage(level, primed, moved[1], on_state);
        if (blocked_x) state.velocity[0] = 0;
        if (blocked_z) state.velocity[2] = 0;
        if (vertical) afterFallOn(level, state, on_state);
        const factor = try blockSpeedFactor(level, state.position, primed);
        state.velocity[0] *= factor;
        state.velocity[2] *= factor;
        return kept;
    }

    /// Entity.checkSupportingBlock.
    fn checkSupportingBlock(_: *Tnt, level: *const body.Level, state: *const entities.State, primed: *Primed, moved: [3]f64) !void {
        if (!primed.on_ground) {
            primed.on_ground_no_blocks = false;
            primed.supporting = null;
            return;
        }
        const current = boxAt(state.position);
        const below: Box = .{ .min = .{ current.min[0], current.min[1] - 1.0e-6, current.min[2] }, .max = .{ current.max[0], current.min[1], current.max[2] } };
        const at: body.Context = .{ .bottom = state.position[1], .fall_distance = primed.fall_distance };
        var found = try body.findSupportingBlock(level, below, at, state.position);
        if (found == null and !primed.on_ground_no_blocks) found = try body.findSupportingBlock(level, below.move(.{ -moved[0], 0, -moved[2] }), at, state.position);
        primed.supporting = found;
        primed.on_ground_no_blocks = found == null;
    }

    /// Entity.checkFallDamage: it falls further out of water, and lands. Of the blocks it may land
    /// on, only farmland draws from the level's random for what is not living.
    fn checkFallDamage(self: *Tnt, level: *const body.Level, primed: *Primed, moved_y: f64, on_state: u16) void {
        if (!primed.was_touching_water and moved_y < 0) primed.fall_distance -= @as(f64, @as(f32, @floatCast(moved_y)));
        if (!primed.on_ground) return;
        if (primed.fall_distance > 0 and level.blocks.get(on_state).kind == .farmland) _ = self.deps.mobs.levelRandom().nextFloat();
        primed.fall_distance = 0;
    }

    /// Entity.updateInWaterStateAndDoFluidPushing. TNT is never past its first tick, as it never
    /// runs baseTick, so it never splashes.
    fn updateFluids(self: *Tnt, level: *const body.Level, state: *entities.State, primed: *Primed) !void {
        const box = boxAt(state.position);
        const water = try fluids.heightAndPush(level, box, &state.velocity, .water, 0.014);
        if (water.touching) {
            primed.fall_distance = 0;
            primed.was_touching_water = true;
        } else primed.was_touching_water = false;
        _ = try fluids.heightAndPush(level, box, &state.velocity, .lava, if (self.deps.mobs.ultrawarm(state.world)) 0.007 else 0.0023333333333333335);
    }

    fn applyEffects(self: *Tnt, level: *const body.Level, slot: u32, state: *entities.State, primed: *Primed, recorded: []const block_effects.Movement) !void {
        const effects_context: EffectsContext = .{ .tnt = self, .level = level, .slot = slot, .primed = primed, .position = state.position };
        const host: EffectsHost = .{
            .context = &effects_context,
            .level = level,
            .scratch = &self.work,
            .random = &primed.random,
            .level_random = self.deps.mobs.levelRandom(),
            .mob_griefing = self.deps.mobs.mobGriefing(),
            .alive = EffectsAnswers.alive,
            .fire_immune = EffectsAnswers.fireImmune,
            .on_position = EffectsAnswers.onPosition,
            .hurt = EffectsAnswers.hurt,
            .play_sound = EffectsAnswers.playSound,
            .destroy_block = EffectsAnswers.destroyBlock,
            .lower_cauldron = EffectsAnswers.lowerCauldron,
        };
        _ = try block_effects.apply(*const EffectsContext, &host, .{
            .world = state.world,
            .position = state.position,
            .old_position = primed.old_position,
            .on_ground = primed.on_ground,
            .removed = primed.removed,
            .width = box_size,
            .height = box_size,
            .velocity = &state.velocity,
            .fall_distance = &primed.fall_distance,
            .stuck = &primed.stuck,
            .fire_ticks = &primed.fire_ticks,
            .ticks_frozen = &primed.ticks_frozen,
            .in_powder_snow = &primed.in_powder_snow,
        }, recorded);
    }

    const EffectsContext = struct { tnt: *Tnt, level: *const body.Level, slot: u32, primed: *Primed, position: [3]f64 };
    const EffectsHost = block_effects.Host(*const EffectsContext);

    const EffectsAnswers = struct {
        fn alive(at: *const EffectsContext) bool {
            return !at.primed.removed;
        }
        /// EntityType.TNT is fireImmune.
        fn fireImmune(_: *const EffectsContext) anyerror!bool {
            return true;
        }
        fn onPosition(at: *const EffectsContext, depth: f32) anyerror![3]i32 {
            return Tnt.onPosition(at.level, at.position, at.primed, depth);
        }
        /// PrimedTnt.hurtServer: nothing hurts it.
        fn hurt(_: *const EffectsContext, _: block_effects.Damage, _: f32) anyerror!bool {
            return false;
        }
        fn playSound(at: *const EffectsContext, sound: block_effects.Sound, volume: f32, pitch: f32) void {
            const name = switch (sound) {
                .generic_burn => "minecraft:entity.generic.burn",
                .generic_extinguish_fire => "minecraft:entity.generic.extinguish_fire",
                .honey_block_slide => "minecraft:block.honey_block.slide",
            };
            const mobs = at.tnt.deps.mobs;
            mobs.effects.sound(at.level.world, .{ .x = at.position[0], .y = at.position[1], .z = at.position[2] }, name, .neutral, volume, pitch, @bitCast(mobs.sound_seeds.next()), null);
        }
        fn destroyBlock(at: *const EffectsContext, position: [3]i32) anyerror!void {
            return at.tnt.deps.mobs.deps.block_edits.destroyBlock(at.level.world, position);
        }
        fn lowerCauldron(at: *const EffectsContext, position: [3]i32) anyerror!void {
            return at.tnt.deps.mobs.deps.block_edits.lowerCauldron(at.level.world, position);
        }
    };

    /// Entity.getOnPos: the block it stands on, looked for this far below its bottom.
    fn onPosition(level: *const body.Level, position: [3]f64, primed: *const Primed, depth: f32) ![3]i32 {
        if (primed.supporting) |supporting| {
            if (!(depth > 1.0e-5)) return supporting;
            const entry = level.blocks.get(try level.state(supporting[0], supporting[1], supporting[2]));
            const keeps = (depth <= 0.5 and entry.flags.fence) or entry.flags.wall or entry.flags.fence_gate;
            if (keeps) return supporting;
            return .{ supporting[0], mth.floor(position[1] - depth), supporting[2] };
        }
        return .{ mth.floor(position[0]), mth.floor(position[1] - depth), mth.floor(position[2]) };
    }

    /// Entity.getBlockSpeedFactor: the block it is in, or the one under it, but in water.
    fn blockSpeedFactor(level: *const body.Level, position: [3]f64, primed: *const Primed) !f32 {
        const at: [3]i32 = .{ mth.floor(position[0]), mth.floor(position[1]), mth.floor(position[2]) };
        const state = try level.state(at[0], at[1], at[2]);
        const factor = game_data.physics.get(state).speed;
        const kind = level.blocks.get(state).kind;
        if (kind == .water or kind == .bubble_column) return factor;
        if (factor != 1.0) return factor;
        const under = try onPosition(level, position, primed, 0.500001);
        return game_data.physics.get(try level.state(under[0], under[1], under[2])).speed;
    }

    // What explosions do to TNT, mobs and boats.

    fn lookPrimed(raw: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        if (self.primed.ptr(slot).removed) return null;
        const position = self.deps.entities.body(slot).?.position;
        // ServerExplosion pushes primed TNT from its feet.
        return .{ .position = position, .box = boxAt(position), .eye_y = position[1] };
    }

    /// PrimedTnt.hurtServer takes nothing: the push alone moves it.
    fn hitPrimed(raw: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        const state = self.deps.entities.body(slot).?;
        for (&state.velocity, hit.direction) |*axis, direction| axis.* += direction * hit.strength;
        const primed = self.primed.ptr(slot);
        primed.impulse = true;
        primed.dirty = true;
        self.replicated.insert(slot);
        return null;
    }

    fn lookMob(raw: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        const mobs = self.deps.mobs;
        const mob = try mobs.inSlot(slot);
        if (mob.entity.removed) return null;
        return .{ .position = mob.motion.position, .box = living.box(mobs, mob), .eye_y = living.eyeY(mobs, mob) };
    }

    /// LivingEntity.hurtServer, then the push, less its explosion knockback resistance.
    fn hitMob(raw: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        const mobs = self.deps.mobs;
        const mob = try mobs.inSlot(slot);
        _ = try mobs.hurt(mob, .{ .type = hit.damage.type, .attacker = if (hit.damage.player) |player| @intCast(player) else null, .source = hit.damage.position }, hit.amount);
        const resistance = mob_combat.attribute(mobs, mob, .explosion_knockback_resistance, "minecraft:explosion_knockback_resistance", 1.0);
        const strength = hit.strength * (1.0 - resistance);
        for (&mob.motion.velocity, hit.direction) |*axis, direction| axis.* += direction * strength;
        mob.entity.has_impulse = true;
        try mobs.rouse(slot);
        return null;
    }

    fn lookBoat(raw: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        if (!self.deps.boats.solid(slot)) return null;
        const position = self.deps.entities.body(slot).?.position;
        return .{ .position = position, .box = @import("boat.zig").boxAt(position), .eye_y = position[1] + @as(f64, @import("boat.zig").box_height) };
    }

    /// VehicleEntity.hurtServer, then the push.
    fn hitBoat(raw: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self: *Tnt = @ptrCast(@alignCast(raw));
        const boats = self.deps.boats;
        const attacker: Boats.Attacker = if (hit.damage.player) |player| .{ .player = .{ .slot = player, .creative = self.deps.player_states.of(&self.deps.players.records[player]).gamemode == .creative } } else .world;
        _ = try boats.hurt(slot, hit.amount, attacker);
        if (boats.solid(slot)) boats.knock(slot, .{ hit.direction[0] * hit.strength, hit.direction[1] * hit.strength, hit.direction[2] * hit.strength });
        return null;
    }

    // Storage.

    fn forgetRetired(self: *Tnt) !void {
        for (self.retired[0..self.retired_count]) |entity| {
            const primed = try self.primed.takeById(entity) orelse continue;
            if (primed.stored) |column| try self.table.putBatch(&.{.{ .key = &entities.durable.key(record_prefix, column, entity), .value = null }});
        }
        self.retired_count = 0;
    }

    /// Every primed TNT's state and body, for telling two runs apart.
    pub fn digest(self: *Tnt) !u64 {
        var sum: u64 = 0;
        for (self.ids()) |entity| {
            const primed = (try self.primed.getById(entity)).?;
            var hasher = std.hash.Wyhash.init(entity);
            inline for (.{ "fuse", "owner", "power", "on_ground", "fall_distance", "stuck", "fire_ticks", "was_touching_water", "removed" }) |name| hasher.update(std.mem.asBytes(&@field(primed, name)));
            if (try self.deps.entities.getById(entity)) |state| inline for (@typeInfo(entities.State).@"struct".field_names) |name| hasher.update(std.mem.asBytes(&@field(state, name)));
            sum +%= hasher.final();
        }
        return sum;
    }

    fn unloadColumn(self: *Tnt, column: entities.Column) anyerror!void {
        var batch: entities.durable.Batch(record_bytes) = .{ .table = self.table };
        var leaving_count: usize = 0;
        var walk = self.places.space.entries(column, self.kinds);
        while (walk.next()) |entry| {
            self.scratch[leaving_count] = entry.id;
            leaving_count += 1;
        }
        for (self.scratch[0..leaving_count]) |entity| {
            self.replicated.remove(self.primed.slotOf(entity).?);
            const state = (try self.deps.entities.getById(entity)).?;
            const primed = (try self.primed.takeById(entity)).?;
            if (primed.removed) {
                if (primed.stored) |was| try batch.delete(entities.durable.key(record_prefix, was, entity));
                continue;
            }
            try save(&batch, entity, state, primed);
        }
        try batch.flush();
    }

    fn loadColumns(self: *Tnt, columns: []const entities.Column) anyerror!void {
        try self.column_reads.load(self.table, record_prefix, columns, Tnt, self, loadColumn);
    }

    fn unloadColumns(self: *Tnt, columns: []const entities.Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column);
    }

    fn loadColumn(self: *Tnt, column: entities.Column, reader: *entities.durable.Prefetch(record_bytes).Reader) anyerror!void {
        var rows: [16]entities.durable.ColumnReader(record_bytes).Row = undefined;
        while (true) {
            const found = try reader.next(&rows);
            if (found.len == 0) break;
            for (found) |row| {
                if (self.primed.contains(row.id)) continue;
                if (row.value.len != record_bytes) return error.CorruptTnt;
                const state = try entities.decode(row.value[0..entities.encoded_bytes]);
                if (state.kind != self.kind) return error.CorruptTnt;
                const saved = try Saved.decode(row.value[entities.encoded_bytes..]);
                if (!entities.valid(state)) return error.InvalidEntity;
                const primed: Primed = .{
                    .fuse = saved.fuse,
                    .owner = saved.owner,
                    .power = saved.power,
                    .random = JavaRandom.init(@bitCast(self.seeds.next())),
                    .old_position = state.position,
                    .fall_distance = saved.fall_distance,
                    .fire_ticks = saved.fire_ticks,
                    .ticks_frozen = saved.ticks_frozen,
                    .on_ground = saved.on_ground,
                    .stored = column,
                    .dirty = false,
                };
                try self.primed.add(row.id, state, primed, self.shape());
            }
        }
    }

    fn save(batch: *entities.durable.Batch(record_bytes), entity: entities.Id, state: entities.State, primed: Primed) !void {
        const here = entities.space.columnOf(state.world, state.position);
        if (primed.stored) |was| if (!std.meta.eql(was, here)) try batch.delete(entities.durable.key(record_prefix, was, entity));
        var value: [record_bytes]u8 = undefined;
        entities.encode(state, value[0..entities.encoded_bytes]);
        @memcpy(value[entities.encoded_bytes..], &Saved.of(primed).encode());
        try batch.put(entities.durable.key(record_prefix, here, entity), &value);
    }

    pub fn checkpoint(self: *Tnt, space: storage.Space) !void {
        errdefer space.fail();
        var batch: entities.durable.Batch(record_bytes) = .{ .table = self.table };
        for (self.ids()) |entity| {
            const primed = (try self.primed.ptrById(entity)).?;
            if (primed.removed or !primed.dirty) continue;
            const state = (try self.deps.entities.getById(entity)).?;
            try save(&batch, entity, state, primed.*);
            primed.stored = entities.space.columnOf(state.world, state.position);
            primed.dirty = false;
        }
        try batch.flush();
    }
};

/// Block.updateEntityMovementAfterFallOn for what is not living: slime and beds bounce it less.
fn afterFallOn(level: *const body.Level, state: *entities.State, block: u16) void {
    const entry = level.blocks.get(block);
    if (entry.kind == .slime_block) {
        if (state.velocity[1] < 0) state.velocity[1] = -state.velocity[1] * 0.8;
        return;
    }
    if (entry.flags.bed) {
        if (state.velocity[1] < 0) state.velocity[1] = -state.velocity[1] * @as(f64, @as(f32, 0.66)) * 0.8;
        return;
    }
    state.velocity[1] *= 0;
}

fn lengthSquared(value: [3]f64) f64 {
    return value[0] * value[0] + value[1] * value[1] + value[2] * value[2];
}

test "saved TNT reads back as written" {
    const saved: Saved = .{ .fuse = 37, .owner = 0x1234, .power = 4, .fall_distance = 1.5, .fire_ticks = -1, .ticks_frozen = 3, .on_ground = true };
    try std.testing.expectEqualDeep(saved, try Saved.decode(&saved.encode()));
}

test "only redstone power sources give a weak signal" {
    try std.testing.expectEqual(Signal.all, Tnt.signalOf("minecraft:redstone_block"));
    try std.testing.expectEqual(Signal.not_up, Tnt.signalOf("minecraft:redstone_torch[lit=true]"));
    try std.testing.expectEqual(Signal.none, Tnt.signalOf("minecraft:redstone_torch[lit=false]"));
    try std.testing.expectEqual(Signal.not_west, Tnt.signalOf("minecraft:redstone_wall_torch[facing=west,lit=true]"));
    try std.testing.expectEqual(Signal.all, Tnt.signalOf("minecraft:lever[face=wall,facing=north,powered=true]"));
    try std.testing.expectEqual(Signal.none, Tnt.signalOf("minecraft:lever[face=wall,facing=north,powered=false]"));
    try std.testing.expectEqual(Signal.all, Tnt.signalOf("minecraft:oak_button[face=floor,facing=east,powered=true]"));
    try std.testing.expectEqual(Signal.none, Tnt.signalOf("minecraft:stone"));
}
