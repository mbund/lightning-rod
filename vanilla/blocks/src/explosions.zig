//! Explosions, as ServerExplosion.explode has them: rays from the centre find the blocks it
//! breaks, the entities about it are hurt and pushed by how much of them it sees, the blocks go
//! in a shuffled order with their drops gathered and thrown out once all are gone, and the
//! players near are told, each with the push it took. Every step is vanilla's, to the bit and in
//! its order. What differs is how often the world is read: the rays read a cube of the cells they
//! can reach, each cell once, as a ray first meets it, and how much of an entity a centre sees is
//! kept while no block changes, as the charges of a cannon see one centre from one place, all of
//! them, over and over.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const entities = @import("entities");
const inventories = @import("inventories");
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Place = @import("world_blocks").world_blocks.Place;
const bodies = @import("vanilla_bodies");
const loot = @import("vanilla_items").loot;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const ItemTick = @import("vanilla_inventory").item_tick.ItemTick;
const Experience = @import("vanilla_survival").experience.Experience;
const PlayerDamage = @import("vanilla_survival").player_damage.PlayerDamage;
const DamageType = @import("vanilla_bodies").damage_types.DamageType;
const world_effects = @import("vanilla_world").world_effects;
const entity_effects = @import("vanilla_world").entity_effects;
const BlockLoot = @import("block_loot.zig").BlockLoot;
const fluids = @import("fluids.zig");
const state_names = @import("vanilla_content").state_names;
const HashSetOrder = @import("vanilla_content").java_hash_set.HashSetOrder;

const body = bodies.body;
const clip = bodies.clip;
const mth = bodies.mth;
const Levels = bodies.levels.Levels;
const Box = body.Box;
const registry = game_data.registry;
const assert = std.debug.assert;

/// Explosion.BlockInteraction, as far as what this server sets off: TRIGGER_BLOCK is a wind
/// charge's.
pub const Interaction = enum { keep, destroy, destroy_with_decay };

/// What sets an explosion off, as Level.explode is asked.
pub const Request = struct {
    world: u32,
    center: [3]f64,
    radius: f32,
    interaction: Interaction,
    /// The entity that exploded, gone by now, Explosion.getDirectSourceEntity: its slot, which
    /// its damage names, and where it was, which knockback pushes away from. None for a block.
    direct: ?struct { slot: u32, position: [3]f64 } = null,
    /// The living entity behind it, Explosion.getIndirectSourceEntity, by uuid: one makes it a
    /// player's explosion, as DamageSources.explosion names it.
    owner: ?u128 = null,
};

/// What an explosion's damage says of where it came from, for whoever it hurts.
pub const Damage = struct {
    type: DamageType,
    /// The player behind it, by slot, if a player in the world is.
    player: ?usize = null,
    /// The living entity behind it, by uuid.
    owner: ?u128 = null,
    /// Network ids plus one of what caused it and what dealt it, zero for none.
    cause_id: i32 = 0,
    direct_id: i32 = 0,
    /// DamageSource.getSourcePosition: the entity that exploded, where it was.
    position: ?[3]f64 = null,
};

/// What hurtEntities does to one entity it reaches.
pub const Hit = struct {
    /// ExplosionDamageCalculator.getEntityDamageAmount.
    amount: f32,
    /// From the centre toward the entity's eyes, or its feet for primed TNT, of length one.
    direction: [3]f64,
    /// How hard it pushes, (1 - distance) * exposure: a living entity takes away its
    /// explosion_knockback_resistance, and the push is the direction by what is left.
    strength: f64,
    damage: Damage,
};

/// Where an entity is, as hurtEntities reads it.
pub const Look = struct {
    position: [3]f64,
    box: Box,
    /// Entity.getEyeY, or getY for primed TNT: what the push points at.
    eye_y: f64,
};

/// What an explosion asks of a kind of entity, which each kind says once.
pub const Target = struct {
    context: *anyopaque,
    /// The entity in a slot as it is, or none for one an explosion passes by: gone, a spectator,
    /// or one whose Entity.ignoreExplosion holds.
    look: *const fn (context: *anyopaque, slot: u32) anyerror!?Look,
    /// Entity.hurtServer, Entity.push and Entity.onExplosionHit, in that order: the push its client
    /// is told of, for a player the explosion knocks.
    hit: *const fn (context: *anyopaque, slot: u32, hit: Hit) anyerror!?[3]f64,
};

/// What a kind whose places may stand behind where its entities are does before an explosion
/// lists those it reaches: those that may be within `box` are brought to where they are.
pub const Settle = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, world: u32, box: Box) anyerror!void,
};

/// Block.wasExploded for a block, told once the block is gone: it may set off what it was.
pub const Exploded = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, world: u32, position: chunks.Position, state: u16, owner: ?u128) anyerror!void,
};

pub const Explosions = struct {
    pub const id = "minecraft:explosions";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *PlayerStates,
        entities: *entities.Entities,
        world_blocks: *WorldBlocks,
        levels: *Levels,
        loot: *BlockLoot,
        dropped: *ItemEntities,
        item_tick: *ItemTick,
        experience: *Experience,
        damage: *PlayerDamage,
        attributes: *EquipmentAttributes,
    };

    /// The largest explosion this server sets off: TNT's is 4, and vanilla's largest of its own
    /// making, a wither's birth, is 7. Its rays reach no further than its cube holds.
    pub const max_radius = 8;
    /// How many cells out from the centre's own a ray of an explosion as large as this can reach:
    /// it starts at most 1.3 times the radius strong, loses 0.22500001 a step at the least, and
    /// steps 0.3 along.
    pub fn reachOf(radius: f32) i32 {
        const steps = @ceil(@as(f64, radius) * 1.3 / 0.22500001) + 1;
        return @intFromFloat(@ceil(steps * 0.30000001192092896) + 1);
    }
    const max_reach = reachOf(max_radius);
    const max_width: usize = 2 * max_reach + 1;
    const cube_cells = max_width * max_width * max_width;

    /// A cell of the cube the rays read: what passing it costs a ray, read as a ray first meets it
    /// in an explosion, and whether a ray added it to the blocks the explosion reached.
    const Cell = struct { read: u32 = 0, added: u32 = 0, cost: f32 = 0 };
    /// A cell's cost where the world ends: the ray stops there, as isInWorldBounds stops it.
    const outside = std.math.inf(f32);

    /// One of the 1352 rays from the surface of a 16 cube, as the step it takes each time.
    const ray_count = 16 * 16 * 16 - 14 * 14 * 14;

    /// An entity's exposure to a centre, and the sections its paths read by their stamps then,
    /// none where a section was not in memory. Stamps are never given twice, so the same stamps
    /// now mean the same blocks, however many ticks later.
    const Seen = struct {
        used: bool = false,
        world: u32 = 0,
        center: [3]f64 = @splat(0),
        box: Box = .{ .min = @splat(0), .max = @splat(0) },
        seen: f32 = 0,
        /// The first section the paths read, and how many along each axis: two at most.
        base: [3]i32 = @splat(0),
        spans: [3]u2 = @splat(0),
        stamps: [8]u64 = @splat(0),
        places: [8]Place = undefined,
    };
    const seen_slots = 1024;

    const Reached = struct { kind: u32, slot: u32 };

    deps: Dependencies,
    rays: [ray_count][3]f64,
    /// By state, what passing it costs a ray: (resistance + 0.3) * 0.3, the larger of the block's and
    /// its fluid's resistance, nothing for air with no fluid.
    costs: []f32,
    /// By state, whether it is air, which the blocks phase passes over.
    air: []bool,
    air_state: u16,
    cells: []Cell,
    /// Which explosion the cube was last read for.
    generation: u32 = 0,
    /// The blocks the rays reached, air among them, in the order they were reached.
    positions: []chunks.Position,
    /// The order calculateExplodedPositions' HashSet lists them in, and the blocks in that order,
    /// as ServerExplosion's list holds them.
    reached: HashSetOrder,
    order: []u32,
    listed: []chunks.Position,
    /// The stacks the blocks dropped, each gathered with those it merges with, and the block it pops from.
    collected: []BlockLoot.Pop,
    seen: []Seen,
    /// What hurtEntities found, as Level.getEntities lists them before any is hit.
    found: []Reached,
    /// The sections an explosion's exposure clips read.
    grid: body.Grid = .{},
    targets: [entities.Kinds.max_kinds]?Target = @splat(null),
    settles: [4]Settle = undefined,
    settle_count: usize = 0,
    kinds: entities.Kinds = .{},
    exploded: []?Exploded,
    /// By state, whether its block drops nothing when an explosion breaks it, Block.dropFromExplosion.
    keeps_drops: []bool,
    knocks: []world_effects.Effects.Knock,
    knock_count: usize = 0,
    effects: world_effects.Effects,
    /// The section the rays last read, so a run of cells in one finds it once.
    section_key: ?[4]i32 = null,
    section: ?chunks.section_tables.Cells = null,
    player_kind: u32,
    item_kind: u32,
    orb_kind: u32,
    /// Explosions set off since start.
    explosions: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*Explosions {
        const self = try allocator.create(Explosions);
        const states = registry.block_state_names.len;
        self.* = .{
            .deps = deps,
            .rays = undefined,
            .costs = try allocator.alloc(f32, states),
            .air = try allocator.alloc(bool, states),
            .air_state = state_names.id("minecraft:air") orelse return error.UnknownBlockState,
            .cells = try allocator.alloc(Cell, cube_cells),
            .positions = try allocator.alloc(chunks.Position, cube_cells),
            .reached = try .init(allocator, @intCast(cube_cells)),
            .order = try allocator.alloc(u32, cube_cells),
            .listed = try allocator.alloc(chunks.Position, cube_cells),
            // Each block drops one stack or two as a rule: twice the blocks is the most kept
            // apart before the explosion is refused.
            .collected = try allocator.alloc(BlockLoot.Pop, cube_cells * 2),
            .seen = try allocator.alloc(Seen, seen_slots),
            .found = try allocator.alloc(Reached, deps.entities.directory.capacity()),
            .exploded = try allocator.alloc(?Exploded, states),
            .keeps_drops = try allocator.alloc(bool, states),
            .knocks = try allocator.alloc(world_effects.Effects.Knock, deps.players.records.len),
            .effects = try .init(allocator, deps.players),
            .player_kind = @intCast(registry.entityId("minecraft:player") orelse return error.UnknownEntityType),
            .item_kind = @intCast(registry.entityId("minecraft:item") orelse return error.UnknownEntityType),
            .orb_kind = @intCast(registry.entityId("minecraft:experience_orb") orelse return error.UnknownEntityType),
        };
        @memset(self.cells, .{});
        @memset(self.seen, .{});
        @memset(self.exploded, null);
        @memset(self.keeps_drops, false);
        fillRays(&self.rays);
        for (self.costs, self.air, 0..) |*cost, *air, state| {
            air.* = fluids.isAir(@intCast(state));
            cost.* = costOf(@intCast(state), air.*);
        }
        try self.registerTarget(.of(&.{self.player_kind}), .{ .context = self, .look = lookPlayer, .hit = hitPlayer });
        try self.registerTarget(.of(&.{self.item_kind}), .{ .context = self, .look = lookItem, .hit = hitItem });
        try self.registerTarget(.of(&.{self.orb_kind}), .{ .context = self, .look = lookOrb, .hit = hitOrb });
        return self;
    }

    /// The rays' steps, in vanilla's order: x, then y, then z, over the cube's surface. Each is
    /// the direction made of floats, normalized as doubles, by vanilla's step.
    fn fillRays(rays: *[ray_count][3]f64) void {
        var count: usize = 0;
        for (0..16) |x| for (0..16) |y| for (0..16) |z| {
            if (x != 0 and x != 15 and y != 0 and y != 15 and z != 0 and z != 15) continue;
            var direction: [3]f64 = .{ component(x), component(y), component(z) };
            const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2]);
            for (&direction) |*axis| axis.* /= length;
            rays[count] = .{ direction[0] * 0.30000001192092896, direction[1] * 0.30000001192092896, direction[2] * 0.30000001192092896 };
            count += 1;
        };
        assert(count == ray_count);
    }

    fn component(index: usize) f64 {
        const value: f32 = @floatFromInt(index);
        return value / 15.0 * 2.0 - 1.0;
    }

    /// ExplosionDamageCalculator.getBlockExplosionResistance, as a ray pays it.
    fn costOf(state: u16, air: bool) f32 {
        const physics = game_data.physics.get(state);
        if (air and physics.fluid == .none) return 0;
        const block = registry.blocks[registry.block_state_to_block[state]].resistance;
        // FlowingFluid.getExplosionResistance: water and lava alike.
        const fluid: f32 = if (physics.fluid == .none) 0 else 100;
        return (@max(block, fluid) + 0.3) * 0.3;
    }

    /// The kinds of entity an explosion reaches, each said once: how it finds and hits them.
    pub fn registerTarget(self: *Explosions, kinds: entities.Kinds, target: Target) !void {
        var each = kinds.bits.iterator(.{});
        while (each.next()) |kind| {
            if (self.targets[kind] != null) return error.ExplosionTargetTaken;
            self.targets[kind] = target;
        }
        self.kinds = self.kinds.with(kinds);
    }

    /// Before each explosion lists those it reaches, `settle` brings a kind's up to date.
    pub fn registerSettle(self: *Explosions, settle: Settle) !void {
        if (self.settle_count == self.settles.len) return error.ExplosionSettleCapacity;
        self.settles[self.settle_count] = settle;
        self.settle_count += 1;
    }

    /// Startup only: Block.wasExploded for blocks, by name, and whether they drop as an explosion
    /// breaks them.
    pub fn registerExploded(self: *Explosions, names: []const []const u8, exploded: Exploded, drops: bool) !void {
        for (names) |name| for (state_names.statesOf(name) orelse return error.UnknownBlock) |state| {
            if (self.exploded[state] != null) return error.ExplodedTaken;
            self.exploded[state] = exploded;
            self.keeps_drops[state] = !drops;
        };
    }

    /// ServerLevel.explode: ServerExplosion.explode, then its packets.
    pub fn explode(self: *Explosions, request: Request) !void {
        assert(request.radius > 0);
        if (request.radius > max_radius) return error.ExplosionTooLarge;
        // Finite and far within an i32, so every cell a ray reaches floors as mth.floor does.
        for (request.center) |axis| if (!std.math.isFinite(axis) or @abs(axis) > cell_limit) return error.InvalidExplosion;
        self.explosions += 1;
        const level = self.deps.levels.level(request.world);
        // The game event it makes is heard by nothing here.
        const listed = try self.reach(&level, request);
        self.knock_count = 0;
        try self.hurtEntities(&level, request);
        if (request.interaction != .keep) try self.interact(request, listed);
        // ServerExplosion.createFire: no explosion here sets fires.
        self.effects.explosion(request.world, .{
            .center = request.center,
            .radius = request.radius,
            .block_count = @intCast(listed.len),
            // ServerExplosion.isSmall.
            .large = !(request.radius < 2.0 or request.interaction == .keep),
        }, self.knocks[0..self.knock_count]);
    }

    /// ServerExplosion.calculateExplodedPositions: the cells the rays reach with strength left,
    /// air among them, each once, as its HashSet lists them.
    fn reach(self: *Explosions, level: *const body.Level, request: Request) ![]chunks.Position {
        const reach_cells = reachOf(request.radius);
        const width: i32 = 2 * reach_cells + 1;
        const origin: [3]i32 = .{ mth.floor(request.center[0]) - reach_cells, mth.floor(request.center[1]) - reach_cells, mth.floor(request.center[2]) - reach_cells };
        self.generation +%= 1;
        if (self.generation == 0) {
            @memset(self.cells, .{});
            self.generation = 1;
        }
        const generation = self.generation;
        self.section_key = null;
        var count: usize = 0;
        self.reached.reset();
        for (self.rays) |step| {
            var strength: f32 = request.radius * (0.7 + self.deps.levels.random.nextFloat() * 0.6);
            var x = request.center[0];
            var y = request.center[1];
            var z = request.center[2];
            while (strength > 0) {
                const cell: [3]i32 = .{ cellOf(x), cellOf(y), cellOf(z) };
                const local: [3]i32 = .{ cell[0] - origin[0], cell[1] - origin[1], cell[2] - origin[2] };
                for (local) |axis| assert(axis >= 0 and axis < width);
                const index: usize = @intCast((local[1] * width + local[2]) * width + local[0]);
                const held = &self.cells[index];
                if (held.read != generation) {
                    held.* = .{ .read = generation, .cost = try self.costAt(level, cell) };
                }
                if (held.cost == outside) break;
                strength -= held.cost;
                if (strength > 0 and held.added != generation) {
                    held.added = generation;
                    self.positions[count] = .{ .x = cell[0], .y = cell[1], .z = cell[2] };
                    // BlockPos.hashCode. A ray spends at least 0.315 a step of 0.3 out of at
                    // most 1.3 times the radius, so cells span under 31 a side and no two share
                    // a hash.
                    self.reached.add((cell[1] +% cell[2] *% 31) *% 31 +% cell[0]);
                    count += 1;
                }
                x += step[0];
                y += step[1];
                z += step[2];
                strength -= 0.22500001;
            }
        }
        for (self.reached.order(self.order), self.listed[0..count]) |index, *listed| listed.* = self.positions[index];
        return self.listed[0..count];
    }

    /// What a ray pays to pass a cell, read from the section it lies in.
    fn costAt(self: *Explosions, level: *const body.Level, cell: [3]i32) !f32 {
        // Level.isInWorldBounds.
        if (cell[1] < level.minimum_y or cell[1] >= level.minimum_y + level.height) return outside;
        for ([_]i32{ cell[0], cell[2] }) |axis| if (axis < -30_000_000 or axis >= 30_000_000) return outside;
        const key: [4]i32 = .{ @bitCast(level.world), cell[0] >> 4, cell[1] >> 4, cell[2] >> 4 };
        const position: chunks.Position = .{ .x = cell[0], .y = cell[1], .z = cell[2] };
        if (self.section_key == null or !std.mem.eql(i32, &self.section_key.?, &key)) {
            self.section_key = key;
            const blocks = self.deps.world_blocks;
            self.section = if (blocks.place(level.world, key[1], key[2], key[3])) |place| blocks.view(place).blocks else null;
        }
        // A section not in memory is read as vanilla reads it, loading its chunk.
        const state = if (self.section) |cells| cells.get(chunks.localIndex(position)) else (try self.deps.world_blocks.read(1, level.world, .{position}))[0];
        return self.costs[state];
    }

    /// ServerExplosion.hurtEntities: those whose boxes meet the box twice the radius out, in the
    /// level's order.
    fn hurtEntities(self: *Explosions, level: *const body.Level, request: Request) !void {
        const reach_f: f32 = request.radius * 2.0;
        const r: f64 = reach_f;
        const c = request.center;
        const query: Box = .{
            .min = .{ @floatFromInt(mth.floor(c[0] - r - 1.0)), @floatFromInt(mth.floor(c[1] - r - 1.0)), @floatFromInt(mth.floor(c[2] - r - 1.0)) },
            .max = .{ @floatFromInt(mth.floor(c[0] + r + 1.0)), @floatFromInt(mth.floor(c[1] + r + 1.0)), @floatFromInt(mth.floor(c[2] + r + 1.0)) },
        };
        // Listed first, as Level.getEntities lists them: what a hit moves is not found again.
        const Walk = struct {
            found: []Reached,
            count: usize = 0,

            fn visit(walk: *@This(), entry: entities.space.Entry) anyerror!bool {
                assert(walk.count < walk.found.len);
                walk.found[walk.count] = .{ .kind = entry.shape.kind, .slot = entry.slot };
                walk.count += 1;
                return false;
            }
        };
        for (self.settles[0..self.settle_count]) |settle| try settle.run(settle.context, request.world, query);
        var walk: Walk = .{ .found = self.found };
        try self.deps.entities.places.space.each(request.world, .{ .min = query.min, .max = query.max }, self.kinds, &walk, Walk.visit);
        const damage = self.damageOf(request);
        if (walk.count == 0) return;
        // The exposure clips read the sections around once, as no block changes until all are hit.
        var near = level.*;
        const first: [3]i32 = .{ mth.floor(query.min[0]) - 2, mth.floor(query.min[1]) - 2, mth.floor(query.min[2]) - 2 };
        const last: [3]i32 = .{ mth.floor(query.max[0]) + 2, mth.floor(query.max[1]) + 2, mth.floor(query.max[2]) + 2 };
        if (self.grid.fill(self.deps.world_blocks, request.world, first, last)) near.grid = &self.grid;
        defer self.grid.filled = false;
        for (self.found[0..walk.count]) |reached| try self.hurtOne(&near, request, reach_f, damage, reached.kind, reached.slot);
    }

    /// Explosion.getDefaultDamageSource: a player's explosion if a living entity is behind it.
    fn damageOf(self: *Explosions, request: Request) Damage {
        var damage: Damage = .{ .type = if (request.owner != null and request.direct != null) .player_explosion else .explosion, .owner = request.owner };
        if (request.direct) |direct| {
            damage.direct_id = entities.Entities.networkOfSlot(direct.slot) + 1;
            damage.position = direct.position;
        }
        if (request.owner) |owner| if (self.deps.players.find(owner)) |player| {
            const slot = player.handle.?.index;
            damage.player = slot;
            damage.cause_id = entity_effects.playerId(slot) + 1;
        };
        return damage;
    }

    fn hurtOne(self: *Explosions, level: *const body.Level, request: Request, reach_f: f32, damage: Damage, kind: u32, slot: u32) !void {
        const target = self.targets[kind] orelse return;
        const look = try target.look(target.context, slot) orelse return;
        const c = request.center;
        const offset: [3]f64 = .{ look.position[0] - c[0], look.position[1] - c[1], look.position[2] - c[2] };
        const distance = @sqrt(offset[0] * offset[0] + offset[1] * offset[1] + offset[2] * offset[2]) / @as(f64, reach_f);
        if (!(distance <= 1.0)) return;
        var direction: [3]f64 = .{ look.position[0] - c[0], look.eye_y - c[1], look.position[2] - c[2] };
        const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2]);
        if (length == 0) return;
        for (&direction) |*axis| axis.* /= length;
        const seen = try self.exposure(level, c, look.box, slot);
        const amount = damageAmount(distance, seen, reach_f);
        const strength = (1.0 - distance) * @as(f64, seen) * @as(f64, @as(f32, 1.0));
        const pushed = try target.hit(target.context, slot, .{ .amount = amount, .direction = direction, .strength = strength, .damage = damage }) orelse return;
        const player = Players.playerOfEntity(self.deps.entities.directory.entry(slot).id);
        self.knocks[self.knock_count] = .{ .player = player, .push = pushed };
        self.knock_count += 1;
    }

    /// ExplosionDamageCalculator.getEntityDamageAmount.
    fn damageAmount(distance: f64, seen: f32, reach_f: f32) f32 {
        const exposed = (1.0 - distance) * @as(f64, seen);
        return @floatCast((exposed * exposed + exposed) / 2.0 * 7.0 * @as(f64, reach_f) + 1.0);
    }

    /// ServerExplosion.getSeenPercent of an entity's box, kept while the sections its paths read
    /// are as they were.
    fn exposure(self: *Explosions, level: *const body.Level, center: [3]f64, box: Box, slot: u32) !f32 {
        const sampling = Sampling.of(box) orelse return 0;
        var hasher = std.hash.Wyhash.init(level.world);
        hasher.update(std.mem.asBytes(&center));
        hasher.update(std.mem.asBytes(&box.min));
        hasher.update(std.mem.asBytes(&box.max));
        const kept = &self.seen[hasher.final() % seen_slots];
        if (kept.used and kept.world == level.world and std.mem.eql(f64, &kept.center, &center) and std.mem.eql(f64, &kept.box.min, &box.min) and std.mem.eql(f64, &kept.box.max, &box.max) and self.unchanged(kept)) return kept.seen;
        const cells = sampling.reads(center) orelse return sampling.seen(level, center, null, slot);
        const seen = try sampling.seen(level, center, cells, slot);
        self.keep(kept, level.world, center, box, cells, seen);
        return seen;
    }

    /// Whether every section a kept exposure's paths read has the stamp it had.
    fn unchanged(self: *const Explosions, kept: *const Seen) bool {
        const blocks = self.deps.world_blocks;
        var which: usize = 0;
        for (0..kept.spans[1]) |y| for (0..kept.spans[2]) |z| for (0..kept.spans[0]) |x| {
            defer which += 1;
            const stamp = kept.stamps[which];
            if (stamp == 0) {
                const key: [3]i32 = .{ kept.base[0] + @as(i32, @intCast(x)), kept.base[1] + @as(i32, @intCast(y)), kept.base[2] + @as(i32, @intCast(z)) };
                const place = blocks.place(kept.world, key[0], key[1], key[2]) orelse continue;
                if (blocks.sections.stampOf(place.row, place.section) != 0) return false;
                continue;
            }
            // A column gone takes its stamps with it.
            const place = kept.places[which];
            if (!blocks.thereRow(place.row) or blocks.sections.stampOf(place.row, place.section) != stamp) return false;
        };
        return true;
    }

    /// Keeps an exposure with the stamps of the sections its paths read, where they span two
    /// sections at most along each axis and none may hold scaffolding or powder snow, whose
    /// shapes are the entity's, which the key leaves out.
    fn keep(self: *const Explosions, kept: *Seen, world: u32, center: [3]f64, box: Box, cells: [2][3]i32, seen: f32) void {
        kept.used = false;
        const blocks = self.deps.world_blocks;
        var entry: Seen = .{ .used = true, .world = world, .center = center, .box = box, .seen = seen };
        for (0..3) |axis| {
            entry.base[axis] = cells[0][axis] >> 4;
            const spanned = (cells[1][axis] >> 4) - entry.base[axis] + 1;
            if (spanned > 2) return;
            entry.spans[axis] = @intCast(spanned);
        }
        var which: usize = 0;
        for (0..entry.spans[1]) |y| for (0..entry.spans[2]) |z| for (0..entry.spans[0]) |x| {
            defer which += 1;
            const key: [3]i32 = .{ entry.base[0] + @as(i32, @intCast(x)), entry.base[1] + @as(i32, @intCast(y)), entry.base[2] + @as(i32, @intCast(z)) };
            const place = blocks.place(world, key[0], key[1], key[2]) orelse {
                entry.stamps[which] = 0;
                continue;
            };
            if (blocks.sections.marksOf(place.row, place.section) & bodies.mob_blocks.mark_contextual != 0) return;
            entry.stamps[which] = blocks.sections.stampOf(place.row, place.section);
            entry.places[which] = place;
        };
        kept.* = entry;
    }

    /// Explosion.getSeenPercent's points over an entity's box: a lattice from 0 to 1 a step apart
    /// along each axis, x and z shifted to centre it.
    const Sampling = struct {
        box: Box,
        step: [3]f64,
        shift_x: f64,
        shift_z: f64,

        /// None for a box no points are taken over, which vanilla sees none of.
        fn of(box: Box) ?Sampling {
            const step: [3]f64 = .{
                1.0 / ((box.max[0] - box.min[0]) * 2.0 + 1.0),
                1.0 / ((box.max[1] - box.min[1]) * 2.0 + 1.0),
                1.0 / ((box.max[2] - box.min[2]) * 2.0 + 1.0),
            };
            if (step[0] < 0 or step[1] < 0 or step[2] < 0) return null;
            return .{
                .box = box,
                .step = step,
                .shift_x = (1.0 - @floor(1.0 / step[0]) * step[0]) / 2.0,
                .shift_z = (1.0 - @floor(1.0 / step[2]) * step[2]) / 2.0,
            };
        }

        /// A point's coordinate along an axis, at `delta` of the way across the box.
        fn point(self: Sampling, axis: usize, delta: f64) f64 {
            const shift: f64 = switch (axis) {
                0 => self.shift_x,
                2 => self.shift_z,
                else => 0,
            };
            return lerp(delta, self.box.min[axis], self.box.max[axis]) + shift;
        }

        /// The lowest and highest cells along each axis that any path from a point to the centre
        /// passes, none where an axis has no points.
        fn reads(self: Sampling, center: [3]f64) ?[2][3]i32 {
            var low: [3]i32 = @splat(std.math.maxInt(i32));
            var high: [3]i32 = @splat(std.math.minInt(i32));
            for (0..3) |axis| {
                var delta: f64 = 0;
                while (delta <= 1.0) : (delta += self.step[axis]) {
                    const range = clip.axisCells(self.point(axis, delta), center[axis]);
                    low[axis] = @min(low[axis], range[0]);
                    high[axis] = @max(high[axis], range[1]);
                }
                if (low[axis] > high[axis]) return null;
            }
            return .{ low, high };
        }

        /// Of the points, how many see the centre unblocked by any block's collision shape. The
        /// points at one height go together where the grid shows every cell their paths pass to
        /// be clear, counted clear without a clip: the count is all vanilla keeps.
        fn seen(self: Sampling, level: *const body.Level, center: [3]f64, cells: ?[2][3]i32, slot: u32) !f32 {
            const context: body.Context = .{ .bottom = self.box.min[1], .slot = slot };
            const grid = if (cells) |all| level.gridHolding(all[0], all[1]) else null;
            var across: i32 = 0;
            if (grid != null) {
                var a: f64 = 0;
                while (a <= 1.0) : (a += self.step[0]) {
                    var d: f64 = 0;
                    while (d <= 1.0) : (d += self.step[2]) across += 1;
                }
            }
            var clear: i32 = 0;
            var total: i32 = 0;
            var b: f64 = 0;
            while (b <= 1.0) : (b += self.step[1]) {
                const y = self.point(1, b);
                if (grid) |held| {
                    const rows = clip.axisCells(y, center[1]);
                    const all = cells.?;
                    if (held.boxClear(.{ all[0][0], rows[0], all[0][2] }, .{ all[1][0], rows[1], all[1][2] }, level.blocks)) {
                        clear += across;
                        total += across;
                        continue;
                    }
                }
                var a: f64 = 0;
                while (a <= 1.0) : (a += self.step[0]) {
                    var d: f64 = 0;
                    while (d <= 1.0) : (d += self.step[2]) {
                        const from: [3]f64 = .{ self.point(0, a), y, self.point(2, d) };
                        if (try clip.clip(level, from, center, .collider, .none, context) == null) clear += 1;
                        total += 1;
                    }
                }
            }
            return @as(f32, @floatFromInt(clear)) / @as(f32, @floatFromInt(total));
        }
    };

    fn lerp(delta: f64, start: f64, end: f64) f64 {
        return start + delta * (end - start);
    }

    /// ServerExplosion.interactWithBlocks: the blocks in a shuffled order, each as
    /// BlockBehaviour.onExplosionHit has it go, then what they dropped, gathered.
    fn interact(self: *Explosions, request: Request, positions: []chunks.Position) !void {
        // Util.shuffle.
        var left = positions.len;
        while (left > 1) : (left -= 1) {
            const other: usize = @intCast(self.deps.levels.random.nextIntBounded(@intCast(left)));
            std.mem.swap(chunks.Position, &positions[left - 1], &positions[other]);
        }
        var collected: usize = 0;
        const by_player = if (request.owner) |owner| self.deps.players.find(owner) != null else false;
        const blocks = self.deps.world_blocks;
        // Each block goes with all its reactions before the next: those who follow the world's
        // blocks hear of them together.
        blocks.hold();
        errdefer blocks.release() catch {};
        for (positions) |position| {
            const state = (try blocks.read(1, request.world, .{position}))[0];
            if (self.air[state]) continue;
            if (!self.keeps_drops[state]) collected = try self.drop(request, position, state, by_player, collected);
            try blocks.set(request.world, &.{.{ .position = position, .state = self.air_state }}, .{});
            if (self.exploded[state]) |exploded| try exploded.run(exploded.context, request.world, position, state, request.owner);
        }
        try blocks.release();
        try self.deps.loot.pop(request.world, self.collected[0..collected]);
    }

    /// BlockState.spawnAfterBreak, then its loot, gathered: what a block an explosion breaks
    /// drops. Returns how many stacks are gathered now.
    fn drop(self: *Explosions, request: Request, position: chunks.Position, state: u16, by_player: bool, gathered: usize) !usize {
        // DropExperienceBlock.spawnAfterBreak: experience only for an explosion a player is behind.
        if (by_player) try self.deps.loot.award(request.world, position, self.deps.loot.experience(state));
        var stacks: [loot.maximum_drops]inventories.Stack = undefined;
        const found = try self.deps.loot.drops(.{
            .world = request.world,
            .position = position,
            .state = state,
            .entity = request.direct != null,
            .explosion_radius = if (request.interaction == .destroy_with_decay) request.radius else null,
        }, &stacks);
        var count = gathered;
        for (found) |dropped| {
            var stack = dropped;
            // ServerExplosion.addOrAppendStack: into each gathered stack it merges with, sixteen at
            // most a stack, then a stack of its own for what is left.
            for (self.collected[0..count]) |*held| {
                const limit = try self.deps.dropped.stackLimit(stack);
                if (held.stack.item != stack.item or @as(u32, held.stack.count) + stack.count > limit) continue;
                const room = @min(@min(try self.deps.dropped.stackLimit(held.stack), 16) -| held.stack.count, stack.count);
                held.stack.count += room;
                stack.count -= room;
                if (stack.count == 0) break;
            }
            if (stack.count == 0) continue;
            if (count == self.collected.len) return error.ExplosionDropCapacity;
            self.collected[count] = .{ .position = position, .stack = stack };
            count += 1;
        }
        return count;
    }

    // The kinds an explosion reaches that this keeps: players, dropped items and experience orbs.

    fn lookPlayer(context: *anyopaque, slot: u32) anyerror!?Look {
        const self: *Explosions = @ptrCast(@alignCast(context));
        const player = &self.deps.players.records[Players.playerOfEntity(self.deps.entities.directory.entry(slot).id)];
        // Level.getEntities passes spectators by, EntitySelector.NO_SPECTATORS.
        if (!player.inWorld() or self.deps.player_states.of(player).gamemode == .spectator) return null;
        const position: [3]f64 = .{ player.position.x, player.position.y, player.position.z };
        const eye: f32 = if (player.flags.sneaking) 1.27 else 1.62;
        return .{ .position = position, .box = body.makeBox(position, 0.6, if (player.flags.sneaking) 1.5 else 1.8), .eye_y = position[1] + @as(f64, eye) };
    }

    /// LivingEntity.hurtServer, Entity.push and the knockback ServerExplosion keeps for each player
    /// neither a spectator nor flying in creative.
    fn hitPlayer(context: *anyopaque, slot: u32, hit: Hit) anyerror!?[3]f64 {
        const self: *Explosions = @ptrCast(@alignCast(context));
        const index = Players.playerOfEntity(self.deps.entities.directory.entry(slot).id);
        const player = &self.deps.players.records[index];
        _ = try self.deps.damage.hurt(index, .{
            .type = hit.damage.type,
            .attacker = hit.damage.player,
            .cause_id = hit.damage.cause_id,
            .direct_id = hit.damage.direct_id,
            .position = hit.damage.position,
        }, hit.amount);
        const resistance = try self.deps.attributes.value(index, "minecraft:explosion_knockback_resistance");
        const strength = hit.strength * (1.0 - resistance);
        const push: [3]f64 = .{ hit.direction[0] * strength, hit.direction[1] * strength, hit.direction[2] * strength };
        try self.deps.damage.impulse(index, push);
        const state = self.deps.player_states.of(player);
        if (state.gamemode == .spectator or (state.gamemode == .creative and state.flying)) return null;
        return push;
    }

    /// ItemEntity.ignoreExplosion: an explosion that does not touch blocks or comes from a wind
    /// charge passes items by, which none here does.
    fn lookItem(context: *anyopaque, slot: u32) anyerror!?Look {
        const self: *Explosions = @ptrCast(@alignCast(context));
        const view = try self.deps.dropped.readAt(slot);
        if (!view.metadata.alive) return null;
        const position = view.body.position;
        // EntityType.ITEM: 0.25 by 0.25, its eyes at 0.2125.
        return .{ .position = position, .box = body.makeBox(position, 0.25, 0.25), .eye_y = position[1] + @as(f64, @as(f32, 0.2125)) };
    }

    fn hitItem(context: *anyopaque, slot: u32, hit: Hit) anyerror!?[3]f64 {
        const self: *Explosions = @ptrCast(@alignCast(context));
        const damage: @import("vanilla_bodies").damage_types.DamageType = if (hit.damage.type == .player_explosion) .player_explosion else .explosion;
        const push: [3]f64 = .{ hit.direction[0] * hit.strength, hit.direction[1] * hit.strength, hit.direction[2] * hit.strength };
        try self.deps.item_tick.explode(slot, damage, hit.amount, push);
        return null;
    }

    fn lookOrb(context: *anyopaque, slot: u32) anyerror!?Look {
        const self: *Explosions = @ptrCast(@alignCast(context));
        if (!self.deps.experience.present(slot)) return null;
        const position = (self.deps.entities.body(slot) orelse return null).position;
        // EntityType.EXPERIENCE_ORB: 0.5 by 0.5, its eyes at 0.425.
        return .{ .position = position, .box = body.makeBox(position, 0.5, 0.5), .eye_y = position[1] + @as(f64, @as(f32, 0.425)) };
    }

    fn hitOrb(context: *anyopaque, slot: u32, hit: Hit) anyerror!?[3]f64 {
        const self: *Explosions = @ptrCast(@alignCast(context));
        const push: [3]f64 = .{ hit.direction[0] * hit.strength, hit.direction[1] * hit.strength, hit.direction[2] * hit.strength };
        try self.deps.experience.explode(slot, hit.amount, push);
        return null;
    }
};

test "the rays are vanilla's: 1352 of them, each a step of 0.3 along" {
    var rays: [Explosions.ray_count][3]f64 = undefined;
    Explosions.fillRays(&rays);
    try std.testing.expectEqual(@as(usize, 1352), rays.len);
    for (rays) |ray| {
        const length = @sqrt(ray[0] * ray[0] + ray[1] * ray[1] + ray[2] * ray[2]);
        try std.testing.expectApproxEqAbs(@as(f64, 0.30000001192092896), length, 1.0e-12);
    }
    // The first is from the cube's corner, (-1, -1, -1) normalized.
    const corner = -1.0 / @sqrt(3.0) * 0.30000001192092896;
    try std.testing.expectEqual(corner, rays[0][0]);
}

/// How far from zero an explosion's centre may lie: past the world border's 30 million and a
/// ray's reach, and so far within an i32 that a cell needs no clamp.
const cell_limit: f64 = 1 << 30;

/// Mth.floor of a coordinate a ray reaches, within the limit, without the clamps Java's cast needs.
fn cellOf(value: f64) i32 {
    assert(@abs(value) < 2 * cell_limit);
    return @intFromFloat(@floor(value));
}

test "a ray's cells floor as Mth.floor does" {
    for ([_]f64{ 0, -0.0, 0.5, -0.5, -1, 1, -1.0e-9, 29_999_999.7, -29_999_999.7, 1.0e9, -1.0e9 - 0.25 }) |value| {
        try std.testing.expectEqual(mth.floor(value), cellOf(value));
    }
}

test "a ray reaches no further than the cube" {
    try std.testing.expect(Explosions.reachOf(4) >= 8);
    try std.testing.expect(Explosions.reachOf(Explosions.max_radius) <= 20);
}

test "the costs a ray pays are vanilla's resistances" {
    const air = state_names.id("minecraft:air").?;
    const stone = state_names.id("minecraft:stone").?;
    const water = state_names.id("minecraft:water[level=0]").?;
    try std.testing.expectEqual(@as(f32, 0), Explosions.costOf(@intCast(air), true));
    try std.testing.expectEqual((@as(f32, 6.0) + 0.3) * 0.3, Explosions.costOf(@intCast(stone), false));
    try std.testing.expectEqual((@as(f32, 100.0) + 0.3) * 0.3, Explosions.costOf(@intCast(water), false));
}

test "the damage is vanilla's at the centre and the edge" {
    // At the centre, seen whole: (1 + 1) / 2 * 7 * 8 + 1 for TNT's radius of 4.
    try std.testing.expectEqual(@as(f32, 57), Explosions.damageAmount(0, 1, 8));
    try std.testing.expectEqual(@as(f32, 1), Explosions.damageAmount(1, 1, 8));
}

test "an explosion's whole path compiles" {
    _ = &Explosions.init;
    _ = &Explosions.explode;
}
