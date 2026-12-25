//! Boats and rafts, each a row of its body, vanilla's Entity and its own, kept with its column:
//! they tick in the tick list's order where the domains tick, are found by the area index, and
//! collide with and push what is around them as vanilla's do. Their tick is boat.zig's, and this
//! keeps them, hurts and breaks them, and answers for the world around them.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const Reserved = lightning_rod.system.Reserved;
const game_data = @import("game_data");
const entities = @import("entities");
const records = @import("records");
const storage = @import("storage");
const inventories = @import("inventories");
const Players = @import("players").players.Players;
const Input = @import("players").input.Input;
const sessions = @import("sessions");
const minecraft = @import("minecraft_model");
const wire = @import("wire_1_21_5");
const entity_sync = @import("replication").entity_sync;
const Replication = @import("replication").replication.Replication;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const Containers = @import("vanilla_containers").containers.Containers;
const EntityCollisions = bodies.entity_collisions.EntityCollisions;
const Hits = bodies.hits.Hits;
const explosions_module = @import("vanilla_blocks").explosions;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const canInteractWithEntity = @import("mob_interaction.zig").canInteractWithEntity;
const item_data = @import("vanilla_items").item_data;
const bodies = @import("vanilla_bodies");
const boat_module = @import("boat.zig");
const living = @import("living.zig");
const Mobs = @import("mobs.zig").Mobs;

const body = bodies.body;
const mth = bodies.mth;
const JavaRandom = bodies.java_random.JavaRandom;
const block_effects = bodies.block_effects;
const Boat = boat_module.Boat;
const Box = body.Box;
const assert = std.debug.assert;

pub const Boats = struct {
    pub const id = "minecraft:boats";
    pub const Configuration = struct {
        seed: u64 = 0x626f617473,
    };
    pub const Dependencies = struct {
        entities: *entities.Entities,
        players: *Players,
        player_states: *PlayerStates,
        mobs: *Mobs,
        dropped: *ItemEntities,
        inventories: *inventories.Inventories,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
        input: *Input,
        containers: *Containers,
        attributes: *EquipmentAttributes,
        collisions: *EntityCollisions,
        hits: *Hits,
        explosions: *explosions_module.Explosions,
        syncs: *entity_sync.EntitySyncs,
        replication: *Replication,
        generators: *lightning_rod.Generators,
        digests: *lightning_rod.Digests,
    };

    /// The woods boats are made of, and bamboo, whose boat is a raft.
    pub const Variant = enum(u8) {
        oak,
        spruce,
        birch,
        jungle,
        acacia,
        cherry,
        dark_oak,
        pale_oak,
        mangrove,
        bamboo,
    };
    const variant_count = @typeInfo(Variant).@"enum".field_names.len;

    /// A boat's entity type: its wood, and whether it carries a chest, as AbstractChestBoat does.
    pub const Model = struct {
        variant: Variant,
        chest: bool = false,

        pub const count = variant_count * 2;

        pub fn index(self: Model) usize {
            return @backingInt(self.variant) + variant_count * @as(usize, @intFromBool(self.chest));
        }

        pub fn at(position: usize) Model {
            return .{ .variant = @fromBackingInt(@intCast(position % variant_count)), .chest = position >= variant_count };
        }

        /// The entity type's name, which the boat's item has too.
        pub fn name(self: Model) []const u8 {
            return switch (self.variant) {
                inline else => |tag| if (self.chest) "minecraft:" ++ comptime path(tag, true) else "minecraft:" ++ comptime path(tag, false),
            };
        }

        /// The translation key of its name, as Entity.getDisplayName gives it.
        pub fn title(self: Model) []const u8 {
            return switch (self.variant) {
                inline else => |tag| if (self.chest) "entity.minecraft." ++ comptime path(tag, true) else "entity.minecraft." ++ comptime path(tag, false),
            };
        }

        fn path(comptime variant: Variant, comptime chest: bool) []const u8 {
            const hull = if (variant == .bamboo) "raft" else "boat";
            return @tagName(variant) ++ (if (chest) "_chest_" else "_") ++ hull;
        }

        /// AbstractBoat.getMaxPassengers: a chest takes a seat.
        pub fn capacity(self: Model) u8 {
            return if (self.chest) 1 else Riders.max;
        }
    };

    /// A boat in memory: its body, vanilla's Entity, its tick's own, and what this keeps beside.
    pub const Row = struct { body: entities.Body, entity: bodies.Entity, boat: Boat, vessel: Vessel };

    /// What a boat has beside its tick: its model, who rides it, and how its rider steers it.
    pub const Vessel = struct {
        model: Model,
        /// Who rides it, in AbstractBoat's order: the first steers.
        riders: Riders = .{},
        /// AbstractBoat.DATA_ID_PADDLE_LEFT and DATA_ID_PADDLE_RIGHT, as its rider's client says.
        paddles: [2]bool = .{ false, false },
        steer: Steer = .{},
    };

    /// What rides a boat: a player, as the slot, connection and life it boarded with, or a mob,
    /// as its slot and id.
    pub const Rider = union(enum) {
        player: struct { slot: usize, generation: u32, life: u32 },
        mob: struct { slot: u32, id: u64 },
    };

    pub const Riders = struct {
        /// AbstractBoat.getMaxPassengers of a boat without a chest, the most any boat carries.
        pub const max = 2;
        list: [max]Rider = undefined,
        count: u8 = 0,

        fn remove(self: *Riders, at: usize) void {
            std.mem.copyForwards(Rider, self.list[at .. self.count - 1], self.list[at + 1 .. self.count]);
            self.count -= 1;
        }

        fn indexOf(self: *const Riders, rider: Rider) ?usize {
            for (self.list[0..self.count], 0..) |held, at| if (std.meta.eql(held, rider)) return at;
            return null;
        }
    };

    /// What handleMoveVehicle holds of a boat its rider's client moves: where the tick began, where
    /// the last move left it, and the moves since, which block effects trace.
    pub const Steer = struct {
        first_good: [3]f64 = .{ 0, 0, 0 },
        last_good: [3]f64 = .{ 0, 0, 0 },
        moves: [8]block_effects.Movement = undefined,
        move_count: u8 = 0,

        fn record(self: *Steer, movement: block_effects.Movement) void {
            // Vanilla keeps a hundred, merging the oldest: a tick of moves from a client is few.
            if (self.move_count == self.moves.len) {
                self.moves[1] = .{ .from = self.moves[0].from, .to = self.moves[1].to, .original = null };
                std.mem.copyForwards(block_effects.Movement, self.moves[0 .. self.moves.len - 1], self.moves[1..]);
                self.move_count -= 1;
            }
            self.moves[self.move_count] = movement;
            self.move_count += 1;
        }
    };

    /// What a boat keeps in the store beside its body, which is what vanilla saves of one: how far
    /// it fell, its fire, how frozen it is, and whether it was on the ground. The rest begins anew
    /// when it is read, as vanilla's does. A chest's contents are kept as its owner's slots.
    pub const Saved = struct {
        pub const encoded_size = 10;
        /// What changes every tick it bobs or falls, kept after its motion: its fall.
        pub const tail_bytes = 8;
        fall_distance: f64 = 0,
        fire_ticks: i16 = 0,
        ticks_frozen: i32 = 0,
        on_ground: bool = false,
        model: Model,

        pub fn of(row: Row) Saved {
            const entity = row.entity;
            return .{ .fall_distance = entity.fall_distance, .fire_ticks = @intCast(std.math.clamp(entity.fire_ticks, std.math.minInt(i16), std.math.maxInt(i16))), .ticks_frozen = entity.ticks_frozen, .on_ground = row.body.on_ground, .model = row.vessel.model };
        }

        pub fn encode(self: Saved) [encoded_size]u8 {
            var bytes: [encoded_size]u8 = undefined;
            bytes[0] = 1;
            std.mem.writeInt(i16, bytes[1..3], self.fire_ticks, .little);
            std.mem.writeInt(i32, bytes[3..7], self.ticks_frozen, .little);
            bytes[7] = @intFromBool(self.on_ground);
            bytes[8] = @backingInt(self.model.variant);
            bytes[9] = @intFromBool(self.model.chest);
            return bytes;
        }

        pub fn encodeTail(self: Saved) [tail_bytes]u8 {
            var bytes: [tail_bytes]u8 = undefined;
            std.mem.writeInt(u64, &bytes, @bitCast(self.fall_distance), .little);
            return bytes;
        }

        pub fn decode(bytes: []const u8, tail: *const [tail_bytes]u8) !Saved {
            if (bytes.len != encoded_size or bytes[0] != 1 or bytes[7] > 1 or bytes[8] >= variant_count or bytes[9] > 1) return error.CorruptBoat;
            const fall_distance: f64 = @bitCast(std.mem.readInt(u64, tail, .little));
            if (!std.math.isFinite(fall_distance)) return error.CorruptBoat;
            return .{
                .fall_distance = fall_distance,
                .fire_ticks = std.mem.readInt(i16, bytes[1..3], .little),
                .ticks_frozen = std.mem.readInt(i32, bytes[3..7], .little),
                .on_ground = bytes[7] == 1,
                .model = .{ .variant = @fromBackingInt(@intCast(bytes[8])), .chest = bytes[9] == 1 },
            };
        }
    };

    const record_prefix = 0x42;
    /// Its rows: its motion and fall, and its identity and the rest.
    const Kept = entities.durable.Rows(.{ .prefix = record_prefix, .tail = Saved.tail_bytes, .rest = entities.identity_bytes + Saved.encoded_size });

    deps: Dependencies,
    config: Configuration,
    allocator: std.mem.Allocator,
    /// The entity type of each model, by its index.
    types: [Model.count]u32,
    /// What lookups of boats are after, among every kind in the space.
    kinds: entities.Kinds,
    boats: entities.KindTable(Row),
    places: *entities.Places,
    /// Room to copy ids into, for passes that change what they pass over.
    scratch: []entities.Id,
    /// Seeds for new boats' randoms, as RandomSupport.generateUniqueSeed gives each entity its own.
    seeds: std.Random.DefaultPrng,
    table: records.Table,
    /// Columns read from the store a run at a time, as they come into memory.
    /// Rows of its table, which come with their column.
    rows_here: records.Arriving = undefined,
    /// Boats gone since their records were last let go.
    retired: []entities.Id,
    retired_count: usize = 0,
    /// What clients are sent of boats.
    sync: *Sync = undefined,
    /// Ticks since start, which boarding waits counted against.
    now: u64 = 0,
    /// By player slot, the tick before which it may not board, as Entity.boardingCooldown.
    boarding: []u64,
    /// By slot, the tick before which a mob may not board: known up to the highest slot that
    /// alighted, none past it waits.
    mob_boarding: Reserved(u64),
    /// The boat ticking, for the world's answers to its tick.
    ticking: ?Ticking = null,
    /// How the boat ticking moves: by itself, or by its rider, until an eject frees it.
    steering: boat_module.Steering = .{},
    work: boat_module.Scratch = .{},
    /// What went wrong waking a boat where nothing can fail, given back at the next tick.
    failure: ?anyerror = null,

    const Ticking = struct { slot: u32 };

    /// It reads the store only as columns load, never as it is made.
    pub const allocate = init;

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Boats {
        const self = try allocator.create(Boats);
        const bound = deps.entities.directory.capacity();
        var types: [Model.count]u32 = undefined;
        var kind_list: [Model.count]u32 = undefined;
        for (&types, &kind_list, 0..) |*kind, *listed, index| {
            kind.* = @intCast(game_data.registry.entityId(Model.at(index).name()) orelse return error.UnknownEntityType);
            listed.* = kind.*;
        }
        const kinds: entities.Kinds = .of(&kind_list);
        self.* = .{
            .deps = deps,
            .config = config,
            .allocator = allocator,
            .types = types,
            .kinds = kinds,
            .boats = try .init(allocator, &deps.entities.pool, &deps.entities.directory, kinds),
            .places = &deps.entities.places,
            .scratch = try Reserved(entities.Id).places(allocator, bound),
            .seeds = .init(config.seed),
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .retired = try Reserved(entities.Id).places(allocator, bound),
            .boarding = try allocator.alloc(u64, deps.players.records.len),
            .mob_boarding = try .init(allocator, bound),
        };
        try deps.digests.register(.init(Boats, self, id, Boats.digest));
        try deps.generators.keep(id ++ ".seeds", .xoshiro(&self.seeds));
        @memset(self.boarding, 0);
        // EntityType's clientTrackingRange of 10 chunks.
        try deps.entities.declare(.{ .kinds = kinds, .tracking_range = 10 * 16, .half_width = boat_module.box_width / 2 });
        self.sync = try Sync.register(allocator, deps.syncs, .{
            .kind = self,
            .order = 40,
            .tracking = .{ .kinds = kinds },
            .write_data = writeData,
            .body = syncBody,
            .identity = identity,
            .visit = visit,
            .passengers = passengersOf,
            // A client eases a boat toward what it is sent: InterpolationHandler. EntityType.Builder's
            // default updateInterval, which boats keep.
            .client = .{ .unpredictable = .{ .update_interval = 3 } },
        });
        // A player riding a boat is paired with the boat's passengers.
        try deps.replication.addVehicles(.{ .context = self, .carrying = carrying });
        try deps.entities.addTicker(.init(Boats, self, kinds, 1));
        self.rows_here = try Kept.bring(deps.record_workspaces, self.table);
        try deps.entities.addColumnHolder(.init(Boats, self, loadColumns, unloadColumns));
        try self.boats.register(deps.entities);
        // AbstractBoat: canBeCollidedWith, isPushable and isPickable while it is in the world, and
        // its own push.
        try deps.collisions.registerRule(kinds, .{ .context = self, .solid = boatBox, .pushable = boatBox, .pickable = boatBox, .position = boatPosition, .nudge = boatNudge, .pushes = boatPushes });
        // VehicleEntity: what players' hits, projectiles and explosions do to a boat.
        try deps.hits.registerStruck(kinds, .{ .context = self, .solid = struckSolid, .box = struckBox, .on_ground = struckOnGround, .hurt = struckHurt, .push = struckPush, .ignite = struckIgnite, .animate = struckAnimate, .interact = struckInteract });
        try deps.explosions.registerTarget(kinds, .{ .context = self, .look = explosionLook, .hit = explosionHit });
        // A mob that goes leaves the boat it rode.
        try deps.mobs.onRelease(.{ .context = self, .released = forgetReleased });
        try deps.input.on(.move_vehicle, self, onVehicleMove);
        try deps.input.on(.paddle_boat, self, onSteerBoat);
        deps.players.openVehicleInventories(.{ .context = self, .open = openRidden });
        return self;
    }

    /// The model of a boat's entity type.
    pub fn modelOf(self: *const Boats, kind: u32) ?Model {
        for (self.types, 0..) |known, index| if (known == kind) return Model.at(index);
        return null;
    }

    pub fn count(self: *const Boats) usize {
        return self.boats.standingCount();
    }

    /// The ids of the boats in memory, gone ones not yet forgotten included, by id.
    pub fn ids(self: *Boats) []const entities.Id {
        return self.boats.idsInto(self.scratch);
    }

    pub fn shapeOf(kind: u32) entities.Shape {
        return .{ .kind = kind, .half_width = boat_module.box_width / 2, .height = boat_module.box_height };
    }

    pub const Spawn = struct {
        model: Model,
        world: u32,
        position: [3]f64,
        velocity: [3]f64 = .{ 0, 0, 0 },
        yaw: f32 = 0,
    };

    /// A boat comes into the world where asked, as Level.addFreshEntity adds one.
    pub fn spawn(self: *Boats, request: Spawn) !entities.Id {
        for (request.position) |component| assert(std.math.isFinite(component) and @abs(component) <= 30_000_000);
        if (self.deps.players.deps.worlds.get(request.world) == null) return error.UnknownWorld;
        errdefer self.deps.storage.fail();
        const entity = self.deps.entities.next_id;
        const kind = self.types[request.model.index()];
        const state: entities.Body = .{ .uuid = self.uuidOf(entity), .world = request.world, .position = request.position, .velocity = request.velocity, .yaw = request.yaw };
        if (!entities.valid(state)) return error.InvalidEntity;
        const created = try self.deps.entities.reserveIds(1);
        assert(created == entity);
        const slot = try self.boats.enter(self.deps.entities, entity, shapeOf(kind), .{
            .body = state,
            .entity = .{ .random = JavaRandom.init(@bitCast(self.seeds.next())), .old_position = request.position },
            .boat = .{},
            .vessel = .{ .model = request.model },
        });
        if (request.model.chest) try self.deps.inventories.place(Containers.EntityContainer.ownerOf(state.uuid), entities.space.columnOf(state.world, state.position));
        self.sync.mark(slot);
        // What it now meets is pushed out of it or stands on it.
        try self.deps.collisions.disturb(request.world, boat_module.boxAt(request.position));
        return entity;
    }

    /// A random UUID of the kind Mth.createInsecureUUID makes, from the entity's own seed.
    fn uuidOf(self: *Boats, entity: entities.Id) u128 {
        var random = std.Random.DefaultPrng.init(self.config.seed ^ entity);
        var uuid = random.random().int(u128);
        // Version 4, variant 2, as UUID.randomUUID marks one.
        uuid = (uuid & ~(@as(u128, 0xf) << 76)) | (@as(u128, 4) << 76);
        uuid = (uuid & ~(@as(u128, 0x3) << 62)) | (@as(u128, 2) << 62);
        return uuid;
    }

    /// Who hurt a boat, as VehicleEntity.hurtServer reads the damage source: a player, and whether
    /// in creative, or the world.
    pub const Attacker = bodies.hits.Attacker;

    /// VehicleEntity.hurtServer: the boat wobbles, takes ten times the damage, and breaks past 40,
    /// or at once for a player in creative, who takes nothing from it.
    pub fn hurt(self: *Boats, slot: u32, amount: f32, attacker: Attacker) !bool {
        self.deps.entities.stir(&.{slot});
        const row = self.boats.ref(slot);
        const state = row.field("body");
        if (state.removed) return true;
        const boat = row.field("boat");
        boat.hurt_dir = -boat.hurt_dir;
        boat.hurt_time = 10;
        state.changes.hurt_marked = true;
        boat.damage += amount * 10;
        state.changes.dirty = true;
        self.sync.mark(slot);
        const creative = attacker == .player and attacker.player.creative;
        if (!creative and boat.damage > 40) {
            try self.destroy(slot);
        } else if (creative) {
            try self.discard(slot);
        }
        return true;
    }

    /// VehicleEntity.destroy: the boat goes, and its item drops where it was, as
    /// Entity.spawnAtLocation drops one.
    fn destroy(self: *Boats, slot: u32) !void {
        const state = self.boats.group(slot, "body").*;
        const model = self.boats.group(slot, "vessel").model;
        try self.discard(slot);
        const random = self.deps.mobs.levelRandom();
        const dx = random.nextDouble() * 0.2 - 0.1;
        const dz = random.nextDouble() * 0.2 - 0.1;
        const kind: u32 = @intCast(game_data.registry.itemId(model.name()) orelse return error.UnknownItem);
        const stack: inventories.Stack = .{ .item = try item_data.define(self.deps.inventories, kind, &.{}), .count = 1 };
        _ = try self.deps.dropped.create(state.world, state.position, .{ dx, 0.2, dz }, stack);
    }

    /// Entity.discard: the boat is removed, its body and place at the tick's end, and its riders
    /// get off, as Entity.setRemoved has them stop riding.
    fn discard(self: *Boats, slot: u32) !void {
        const state = self.boats.group(slot, "body");
        if (state.removed) return;
        // AbstractChestBoat.remove drops the chest's contents before the boat goes.
        // What stood on it or beside it loses it.
        try self.deps.collisions.disturb(state.world, boat_module.boxAt(state.position));
        if (self.boats.group(slot, "vessel").model.chest) try self.deps.containers.dropContents(state.world, state.position, Containers.EntityContainer.ownerOf(state.uuid), Containers.chest_slots);
        state.removed = true;
        self.retired[self.retired_count] = self.deps.entities.directory.entry(slot).id;
        self.retired_count += 1;
        try self.eject(slot);
    }

    /// Entity.push(x, y, z) on a boat: its velocity changes, and replication sends it.
    fn nudge(self: *Boats, slot: u32, by: [2]f64) void {
        self.deps.entities.stir(&.{slot});
        const state = self.boats.group(slot, "body");
        state.velocity[0] += by[0];
        state.velocity[2] += by[1];
        state.changes.impulse = true;
        state.changes.dirty = true;
        self.sync.mark(slot);
    }

    fn boatNudge(context: *anyopaque, slot: u32, by: [2]f64) void {
        const self: *Boats = @ptrCast(@alignCast(context));
        self.nudge(slot, by);
    }

    fn boatPosition(context: *anyopaque, slot: u32) [3]f64 {
        const self: *Boats = @ptrCast(@alignCast(context));
        return self.boats.group(slot, "body").position;
    }

    /// AbstractBoat.push(Entity): another boat counts only from below this one's top, anything
    /// else only from no higher than its bottom.
    fn boatPushes(context: *anyopaque, _: u32, own: Box, other: u32, other_box: Box) bool {
        const self: *Boats = @ptrCast(@alignCast(context));
        if (self.isBoat(other)) return other_box.min[1] < own.max[1];
        return other_box.min[1] <= own.min[1];
    }

    /// Entity.push(x, y, z) from a hit: the boat's velocity changes, and replication sends it.
    pub fn knock(self: *Boats, slot: u32, by: [3]f64) void {
        self.deps.entities.stir(&.{slot});
        const state = self.boats.group(slot, "body");
        for (&state.velocity, by) |*component, add| component.* += add;
        state.changes.impulse = true;
        state.changes.dirty = true;
        self.sync.mark(slot);
    }

    /// Entity.igniteForSeconds, from Fire Aspect: it burns for at least that long.
    pub fn ignite(self: *Boats, slot: u32, seconds: f32) void {
        self.deps.entities.stir(&.{slot});
        const entity = self.boats.group(slot, "entity");
        const ticks = mth.floorFloat(seconds * 20.0);
        if (entity.fire_ticks < ticks) entity.fire_ticks = ticks;
        self.boats.group(slot, "body").changes.dirty = true;
        self.sync.mark(slot);
    }

    /// ClientboundAnimatePacket for a boat, as a crit's sparks: held for replication to send.
    pub fn animate(self: *Boats, slot: u32, animation: u8) void {
        self.sync.hold(slot, .{ .animation = animation }) catch |err| {
            self.failure = err;
        };
    }

    fn boatBox(context: *anyopaque, slot: u32) anyerror!?Box {
        const self: *Boats = @ptrCast(@alignCast(context));
        const state = self.boats.group(slot, "body");
        if (state.removed) return null;
        return boat_module.boxAt(state.position);
    }

    /// Whether the boat in the slot is still in the world, as what collides with and pushes others.
    pub fn solid(self: *const Boats, slot: u32) bool {
        return !self.boats.group(slot, "body").removed;
    }

    /// Whether a pickable entity but `except` whose box meets `query` holds the point, as
    /// BoatItem.use asks of Level.getEntities with the player and EntitySelector.CAN_BE_PICKED.
    pub fn pickableHolds(self: *Boats, world: u32, query: Box, point: [3]f64, except: u32) !bool {
        const Find = struct {
            point: [3]f64,
            found: bool = false,
            fn visit(context: *anyopaque, _: entities.space.Entry, box: Box) anyerror!bool {
                const find: *@This() = @ptrCast(@alignCast(context));
                // AABB.contains, the pick radius none.
                for (0..3) |axis| if (!(find.point[axis] >= box.min[axis] and find.point[axis] < box.max[axis])) return false;
                find.found = true;
                return true;
            }
        };
        var find: Find = .{ .point = point };
        try self.deps.collisions.each(world, query, except, .pickable, .{ .context = &find, .visit = Find.visit });
        return find.found;
    }

    /// CollisionGetter.noCollision for a boat with its box there, the one in `slot` or one about to
    /// be placed: no block shape, no entity it would collide with, and not the world border's
    /// outside.
    pub fn clear(self: *Boats, world: u32, box: Box, bottom: f64, slot: u32) !bool {
        const level = self.deps.mobs.level(world);
        return body.noCollision(&level, box, .{ .bottom = bottom, .slot = slot, .vehicle = true });
    }

    /// Before entities tick: boats near players come into memory.
    pub fn prepareTick(self: *Boats) !void {
        errdefer self.deps.storage.fail();
        if (self.failure) |err| return err;
        self.now += 1;
        try self.forgetRetired();
    }

    /// One boat at a time, as a boat's tick pushes others of its kind. A still one, whose last
    /// tick was a fixed point, is passed over: its tick would be that same tick again.
    pub fn tickRun(self: *Boats, stretch: entities.Entities.Stretch) !void {
        errdefer self.deps.storage.fail();
        const rows = entities.KindTable(Row).stretched(stretch);
        for (stretch.slots, 0..) |slot, index| {
            if (rows.still(index)) {
                if (entities.verify and !try self.tickOne(slot)) std.debug.panic("still boat {d} was not at a fixed point", .{slot});
                continue;
            }
            if (try self.tickOne(slot)) rows.setStill(index, true);
        }
        if (self.failure) |err| return err;
    }

    /// After entities tick: the boats that went are let go.
    pub fn finishTick(self: *Boats) !void {
        errdefer self.deps.storage.fail();
        if (self.failure) |err| return err;
        try self.forgetRetired();
    }

    /// One boat's tick, and whether it was a fixed point: a tick that changed nothing of an empty
    /// boat, met nothing to push and drew nothing shared is the same tick from then on, until
    /// something near it changes.
    fn tickOne(self: *Boats, slot: u32) !bool {
        const row = self.boats.ref(slot);
        const state = row.field("body");
        if (state.removed) return false;
        const entity = row.field("entity");
        const boat = row.field("boat");
        const vessel = row.field("vessel");
        // Visited but not ticked: moved this tick where nothing ticks.
        if (!self.places.ticks(entities.space.columnOf(state.world, state.position))) return false;
        const before = state.*;
        const entity_before = entity.*;
        const boat_before = boat.*;
        const level_random = self.deps.mobs.levelRandom().*;
        const sound_seeds = self.deps.mobs.sound_seeds;
        const replicated_before = replicatedOf(entity, boat);
        const level = self.deps.mobs.level(state.world);
        self.ticking = .{ .slot = slot };
        defer self.ticking = null;
        // A boat a player steers is moved by its client: its tick traces the moves since the last.
        self.steering = .{ .steered = self.steeredBy(slot) != null, .movements = vessel.steer.moves[0..vessel.steer.move_count] };
        try boat_module.tick(&level, self.around(state.world, slot), state, entity, boat, &self.work, &self.steering);
        vessel.steer.move_count = 0;
        // AbstractBoat.tick: paddles turn only under a player.
        if (vessel.riders.count == 0 and (vessel.paddles[0] or vessel.paddles[1])) vessel.paddles = .{ false, false };
        if (state.removed and !self.isRetired(slot)) {
            // Gone below the world, as Entity.onBelowWorld discards it.
            state.removed = false;
            try self.discard(slot);
        }
        const pushed = if (!state.removed) try self.pushAround(slot) else false;
        // ServerLevel.tickPassenger: its riders tick after it.
        try self.rideTicks(slot);
        vessel.steer.first_good = state.position;
        vessel.steer.last_good = state.position;
        // Moved or turned, as its record keeps it.
        if (before.world != state.world or !std.meta.eql(before.position, state.position) or !std.meta.eql(before.velocity, state.velocity) or before.yaw != state.yaw or before.pitch != state.pitch) {
            state.changes.dirty = true;
            try self.places.move(slot, state.world, state.position);
            if (!std.meta.eql(before.position, state.position)) {
                // Where it was and where it is: what it left loses it, what it meets is pushed.
                try self.deps.collisions.disturb(before.world, boat_module.boxAt(before.position));
                try self.deps.collisions.disturb(state.world, boat_module.boxAt(state.position));
            }
        }
        if (!std.meta.eql(replicated_before, replicatedOf(entity, boat))) self.sync.mark(slot);
        if (pushed or vessel.riders.count != 0 or state.removed or self.isRetired(slot)) return false;
        if (!same(entities.Body, before, state.*) or !same(bodies.Entity, entity_before, entity.*) or !same(Boat, boat_before, boat.*)) return false;
        if (state.changes.impulse or state.changes.hurt_marked) return false;
        if (!std.meta.eql(level_random, self.deps.mobs.levelRandom().*) or !std.meta.eql(sound_seeds.s, self.deps.mobs.sound_seeds.s)) return false;
        return !nearBorder(&level, state.position);
    }

    /// Whether two values are the same to the bit, as a digest sees them: -0.0 is not 0.0.
    fn same(comptime T: type, a: T, b: T) bool {
        switch (@typeInfo(T)) {
            .float => {
                const Bits = @Int(.unsigned, @bitSizeOf(T));
                return @as(Bits, @bitCast(a)) == @as(Bits, @bitCast(b));
            },
            .@"struct" => |info| {
                if (info.layout == .@"packed") return std.meta.eql(a, b);
                inline for (info.field_names, info.field_types) |name, Field| if (!same(Field, @field(a, name), @field(b, name))) return false;
                return true;
            },
            .array => |info| {
                for (a, b) |x, y| if (!same(info.child, x, y)) return false;
                return true;
            },
            .optional => |info| {
                if (a == null or b == null) return a == null and b == null;
                return same(info.child, a.?, b.?);
            },
            else => return std.meta.eql(a, b),
        }
    }

    /// Whether the world border is near enough a boat to push it as it moves.
    fn nearBorder(level: *const body.Level, position: [3]f64) bool {
        const border = level.border orelse return false;
        const margin = 2.0;
        return position[0] - margin < border.west or position[0] + margin > border.east or position[2] - margin < border.north or position[2] + margin > border.south;
    }

    fn isRetired(self: *const Boats, slot: u32) bool {
        const entity = self.deps.entities.directory.entry(slot).id;
        return std.mem.indexOfScalar(entities.Id, self.retired[0..self.retired_count], entity) != null;
    }

    /// What of a boat replication sends beside its body.
    fn replicatedOf(entity: *const bodies.Entity, boat: *const Boat) [5]i64 {
        return .{ boat.hurt_time, boat.hurt_dir, @as(i32, @bitCast(boat.damage)), boat.bubble_time, @intFromBool(entity.fire_ticks > 0) };
    }

    /// AbstractBoat.tick's end: what is pushable in the box a little wider and a little lower than
    /// the boat's, in the order the level finds them, boards it if it is a small living thing the
    /// boat has room for and no player steers it, and is pushed away otherwise. What rides it is
    /// passed over.
    fn pushAround(self: *Boats, slot: u32) !bool {
        const state = self.boats.group(slot, "body").*;
        const box = boat_module.boxAt(state.position).inflate(@as(f32, 0.2), @as(f32, -0.01), @as(f32, 0.2));
        const Around = struct {
            boats: *Boats,
            slot: u32,
            own: ?Box,
            met: bool = false,

            fn visit(context: *anyopaque, entry: entities.space.Entry, found: Box) anyerror!bool {
                const reach: *@This() = @ptrCast(@alignCast(context));
                reach.met = true;
                const boats = reach.boats;
                const owned = boats.deps.entities;
                const carrier = boats.boats.group(reach.slot, "vessel");
                // A small living thing that rides nothing, not a player, boards a boat no player
                // steers that has room.
                const width = found.max[0] - found.min[0];
                if (boats.deps.mobs.kinds.has(entry.shape.kind) and boats.steeredBy(reach.slot) == null and carrier.riders.count < carrier.model.capacity() and
                    owned.vehicleOf(entry.slot) == null and width < boat_module.box_width)
                {
                    try boats.mountMob(reach.slot, entry.slot);
                    return false;
                }
                try boats.deps.collisions.push(reach.slot, reach.own, entry.slot, found);
                return false;
            }
        };
        var reach: Around = .{ .boats = self, .slot = slot, .own = try boatBox(self, slot) };
        try self.deps.collisions.each(state.world, box, slot, .pushable, .{ .context = &reach, .visit = Around.visit });
        return reach.met;
    }

    fn around(self: *Boats, world: u32, slot: u32) boat_module.Around {
        return .{
            .context = self,
            .slot = slot,
            .hurt = hurtByWorld,
            .sound = sound,
            .destroy_block = destroyBlock,
            .break_block = breakBlock,
            .eject = ejectTicking,
            .level_random = self.deps.mobs.levelRandom(),
            .mob_griefing = self.deps.mobs.mobGriefing(),
            .rain = self.deps.mobs.deps.rain,
            .ultrawarm = self.deps.mobs.ultrawarm(world),
        };
    }

    fn hurtByWorld(context: *anyopaque, amount: f32) anyerror!bool {
        const self: *Boats = @ptrCast(@alignCast(context));
        return self.hurt(self.ticking.?.slot, amount, .world);
    }

    fn sound(context: *anyopaque, name: []const u8, volume: f32, pitch: f32) void {
        const self: *Boats = @ptrCast(@alignCast(context));
        const state = self.boats.group(self.ticking.?.slot, "body");
        const mobs = self.deps.mobs;
        mobs.effects.sound(state.world, .{ .x = state.position[0], .y = state.position[1], .z = state.position[2] }, name, .neutral, volume, pitch, @bitCast(mobs.sound_seeds.next()), null);
    }

    fn destroyBlock(context: *anyopaque, world: u32, position: [3]i32) anyerror!void {
        const self: *Boats = @ptrCast(@alignCast(context));
        return self.deps.mobs.deps.block_edits.destroyBlock(world, position);
    }

    fn breakBlock(context: *anyopaque, world: u32, position: [3]i32) anyerror!void {
        const self: *Boats = @ptrCast(@alignCast(context));
        return self.deps.mobs.breakBlock(world, position);
    }

    /// Entity.ejectPassengers for the boat ticking, which then moves itself.
    fn ejectTicking(context: *anyopaque) anyerror!void {
        const self: *Boats = @ptrCast(@alignCast(context));
        try self.eject(self.ticking.?.slot);
        self.steering.steered = false;
    }

    // Riding.

    /// AbstractBoat.interact: a player not sneaking boards a boat not too long under water. Then
    /// AbstractChestBoat.interact: one that did not board opens the chest, sneaking or with the
    /// boat full.
    pub fn interact(self: *Boats, player_slot: usize, slot: u32) !void {
        self.deps.entities.stir(&.{slot});
        const vessel = self.boats.group(slot, "vessel");
        if (self.boats.group(slot, "body").removed) return;
        const sneaking = self.deps.players.records[player_slot].flags.sneaking;
        if (!sneaking and self.boats.group(slot, "boat").out_of_control < boat_module.out_of_control_limit) if (try self.mount(player_slot, slot)) return;
        if (!vessel.model.chest) return;
        if (self.roomFor(slot) and !sneaking) return;
        try self.openChest(player_slot, slot);
    }

    /// AbstractChestBoat.openCustomInventoryScreen: the inventory key of a chest boat's rider.
    fn openRidden(context: *anyopaque, player_slot: usize) anyerror!void {
        const self: *Boats = @ptrCast(@alignCast(context));
        const slot = self.deps.players.vehicleOf(player_slot) orelse return;
        if (!self.isBoat(slot)) return;
        if (self.boats.group(slot, "vessel").model.chest) try self.openChest(player_slot, slot);
    }

    /// Player.openMenu with the chest boat's ChestMenu.threeRows, titled with its name.
    fn openChest(self: *Boats, player_slot: usize, slot: u32) !void {
        const vessel = self.boats.group(slot, "vessel");
        const state = self.boats.group(slot, "body");
        try self.deps.containers.openEntity(player_slot, .{
            .context = self,
            .entity = self.deps.entities.directory.entry(slot).id,
            .world = state.world,
            .owner = Containers.EntityContainer.ownerOf(state.uuid),
            .title = vessel.model.title(),
            .still_valid = chestStillValid,
        });
    }

    /// ContainerEntity.isChestVehicleStillValid: the boat is there, within the player's
    /// interaction range and four blocks more.
    fn chestStillValid(context: *anyopaque, entity: u64, player_slot: usize) anyerror!bool {
        const self: *Boats = @ptrCast(@alignCast(context));
        const slot = self.boats.slotOf(entity) orelse return false;
        const state = self.boats.group(slot, "body");
        if (state.removed) return false;
        const player = &self.deps.players.records[player_slot];
        if (player.world != state.world) return false;
        return canInteractWithEntity(self.deps.attributes, player, player_slot, boat_module.boxAt(state.position), 4.0);
    }

    /// ServerPlayer.startRiding: Entity.startRiding's rules, then the rider is placed, told where
    /// it is and what it rides.
    fn mount(self: *Boats, player_slot: usize, slot: u32) !bool {
        const player = &self.deps.players.records[player_slot];
        const players = self.deps.players;
        if (players.vehicleOf(player_slot) == slot) return false;
        // Entity.canRide: not sneaking, and not just off a vehicle.
        if (player.flags.sneaking or self.now < self.boarding[player_slot]) return false;
        if (!self.roomFor(slot)) return false;
        if (players.vehicleOf(player_slot)) |was| if (self.isBoat(was)) try self.dismount(was, self.riderIndex(was, .{ .player = .{ .slot = player_slot, .generation = player.handle.?.generation, .life = player.life } }) orelse return false);
        const at = self.board(slot, .{ .player = .{ .slot = player_slot, .generation = player.handle.?.generation, .life = player.life } });
        self.deps.entities.ride(players.entitySlot(player_slot).?, slot);
        // ServerPlayer.startRiding: placed where the boat seats it, its client teleported there and
        // told what it rides.
        try self.deps.players.placeRider(player_slot, toPosition(self.seatOf(slot, at)));
        try self.deps.players.teleport(player, player.world, player.position, player.rotation);
        self.tellRider(player_slot, slot);
        return true;
    }

    /// AbstractBoat.tick taking a small living thing aboard, as Entity.startRiding does for it.
    fn mountMob(self: *Boats, slot: u32, mob: u32) !void {
        // Entity.canRide: not just off a vehicle; mobs never sneak.
        assert(mob < self.deps.entities.directory.high());
        if (mob < self.mob_boarding.high and self.now < self.mob_boarding.at(mob).*) return;
        if (!self.roomFor(slot)) return;
        _ = self.board(slot, .{ .mob = .{ .slot = mob, .id = self.deps.entities.directory.entry(mob).id } });
        self.deps.entities.ride(mob, slot);
    }

    /// AbstractBoat.canAddPassenger: room for one more, its eyes out of the water.
    fn roomFor(self: *Boats, slot: u32) bool {
        const vessel = self.boats.group(slot, "vessel");
        return vessel.riders.count < vessel.model.capacity() and !self.boats.group(slot, "boat").eye_in_water;
    }

    /// Entity.addPassenger: a player goes first, unless one is first already; where it went.
    fn board(self: *Boats, slot: u32, rider: Rider) usize {
        const vessel = self.boats.group(slot, "vessel");
        const first = rider == .player and (vessel.riders.count == 0 or vessel.riders.list[0] != .player);
        const at: usize = if (first) 0 else vessel.riders.count;
        std.mem.copyBackwards(Rider, vessel.riders.list[at + 1 .. vessel.riders.count + 1], vessel.riders.list[at..vessel.riders.count]);
        vessel.riders.list[at] = rider;
        vessel.riders.count += 1;
        self.sync.mark(slot);
        return at;
    }

    fn riderIndex(self: *Boats, slot: u32, rider: Rider) ?usize {
        return self.boats.group(slot, "vessel").riders.indexOf(rider);
    }

    /// A mob whose slot is freed rides nothing, so what next takes the slot does not.
    fn forgetReleased(context: *anyopaque, mob: u32) void {
        const self: *Boats = @ptrCast(@alignCast(context));
        self.forgetMob(mob);
    }

    // What strikes a boat, as Hits asks it.

    fn boatsOf(context: *anyopaque) *Boats {
        return @ptrCast(@alignCast(context));
    }

    fn struckSolid(context: *anyopaque, slot: u32) bool {
        return boatsOf(context).solid(slot);
    }

    fn struckBox(context: *anyopaque, slot: u32) Box {
        return boat_module.boxAt(boatsOf(context).boats.group(slot, "body").position);
    }

    fn struckOnGround(context: *anyopaque, slot: u32) bool {
        return boatsOf(context).boats.group(slot, "body").on_ground;
    }

    fn struckHurt(context: *anyopaque, slot: u32, amount: f32, attacker: Attacker) anyerror!bool {
        return boatsOf(context).hurt(slot, amount, attacker);
    }

    fn struckPush(context: *anyopaque, slot: u32, by: [3]f64) void {
        boatsOf(context).knock(slot, by);
    }

    fn struckIgnite(context: *anyopaque, slot: u32, seconds: f32) void {
        boatsOf(context).ignite(slot, seconds);
    }

    fn struckAnimate(context: *anyopaque, slot: u32, animation: u8) void {
        boatsOf(context).animate(slot, animation);
    }

    fn struckInteract(context: *anyopaque, player: usize, slot: u32) anyerror!void {
        try boatsOf(context).interact(player, slot);
    }

    fn explosionLook(context: *anyopaque, slot: u32) anyerror!?explosions_module.Look {
        const self = boatsOf(context);
        if (!self.solid(slot)) return null;
        const position = self.boats.group(slot, "body").position;
        return .{ .position = position, .box = boat_module.boxAt(position), .eye_y = position[1] + @as(f64, boat_module.box_height) };
    }

    /// VehicleEntity.hurtServer from an explosion, then the push.
    fn explosionHit(context: *anyopaque, slot: u32, hit: explosions_module.Hit) anyerror!?[3]f64 {
        const self = boatsOf(context);
        const attacker: Attacker = if (hit.damage.player) |player| .{ .player = .{ .slot = player, .creative = self.deps.player_states.of(&self.deps.players.records[player]).gamemode == .creative } } else .world;
        _ = try self.hurt(slot, hit.amount, attacker);
        if (self.solid(slot)) self.knock(slot, .{ hit.direction[0] * hit.strength, hit.direction[1] * hit.strength, hit.direction[2] * hit.strength });
        return null;
    }

    pub fn forgetMob(self: *Boats, mob: u32) void {
        const slot = self.deps.entities.vehicleOf(mob) orelse return;
        if (!self.isBoat(slot)) return;
        const vessel = self.boats.group(slot, "vessel");
        for (vessel.riders.list[0..vessel.riders.count], 0..) |rider, at| if (rider == .mob and rider.mob.slot == mob) {
            self.letGo(slot, at);
            return;
        };
        self.deps.entities.alight(mob);
    }

    /// Whether the entity in a slot is a boat.
    fn isBoat(self: *const Boats, slot: u32) bool {
        return self.kinds.has(self.deps.entities.directory.entry(slot).kind);
    }

    /// Entity.positionRider with AbstractBoat.getPassengerAttachmentPoint: where the boat seats its
    /// rider at `index`, the rider's vehicle attachment under it, a player's 0.6 up, an animal's
    /// none and a fifth of a block forward when it has company; one alone in a chest boat sits
    /// before the chest.
    fn seatOf(self: *Boats, slot: u32, index: usize) [3]f64 {
        const vessel = self.boats.group(slot, "vessel");
        const state = self.boats.group(slot, "body");
        const rider = vessel.riders.list[index];
        // Boat.rideHeight and Raft.rideHeight, in floats.
        const ride_height: f64 = if (vessel.model.variant == .bamboo) boat_module.box_height * @as(f32, 0.8888889) else boat_module.box_height / 3.0;
        // AbstractChestBoat.getSinglePassengerXOffset: forward of the chest.
        var offset: f32 = if (vessel.model.chest) 0.15 else 0;
        if (vessel.riders.count > 1) {
            offset = if (index == 0) 0.2 else -0.6;
            if (rider == .mob) offset += 0.2;
        }
        const attachment: f64 = if (rider == .player) 0.6 else 0;
        // Vec3.yRot of (0, rideHeight, offset) by the boat's turn.
        const angle = -state.yaw * 0.017453292;
        const cosine: f64 = mth.cos(angle);
        const sine: f64 = mth.sin(angle);
        const along: f64 = offset;
        return .{ state.position[0] + along * sine, state.position[1] + ride_height - attachment, state.position[2] + along * cosine };
    }

    /// After the boat's tick, its riders' ride ticks, in their order: one gone is let go, a player
    /// sneaking gets off, and the rest tick and are seated.
    fn rideTicks(self: *Boats, slot: u32) !void {
        const vessel = self.boats.group(slot, "vessel");
        const held = vessel.riders;
        for (held.list[0..held.count]) |rider| {
            if (vessel.riders.indexOf(rider) == null) continue;
            if (!try self.present(rider, slot)) {
                self.letGo(slot, vessel.riders.indexOf(rider).?);
                continue;
            }
            switch (rider) {
                .player => |who| {
                    const player = &self.deps.players.records[who.slot];
                    // Player.rideTick: one sneaking gets off, and stops sneaking.
                    if (player.flags.sneaking) {
                        try self.dismount(slot, vessel.riders.indexOf(rider).?);
                        player.flags.sneaking = false;
                        continue;
                    }
                    try self.deps.players.placeRider(who.slot, toPosition(self.seatOf(slot, vessel.riders.indexOf(rider).?)));
                    // AbstractBoat.clampRotation.
                    const yaw = self.boats.group(slot, "body").yaw;
                    const off = mth.wrapDegrees(player.rotation.yaw - yaw);
                    const kept = mth.clamp(off, -105.0, 105.0);
                    player.rotation.yaw += kept - off;
                },
                .mob => |carried| {
                    try self.deps.mobs.rideTick(carried.slot);
                    // Its tick may have ended it.
                    if (!try self.present(rider, slot)) {
                        if (vessel.riders.indexOf(rider)) |at| self.letGo(slot, at);
                        continue;
                    }
                    const at = vessel.riders.indexOf(rider).?;
                    const state = self.boats.group(slot, "body");
                    try self.deps.mobs.seatRider(carried.slot, self.seatOf(slot, at), state.yaw, vessel.riders.count == vessel.model.capacity());
                },
            }
        }
    }

    /// Whether a rider is still what boarded, in the boat's world: a player of the same connection
    /// and life, alive, riding it; a mob of the same id, alive.
    fn present(self: *Boats, rider: Rider, slot: u32) !bool {
        switch (rider) {
            .player => |who| {
                const player = &self.deps.players.records[who.slot];
                const handle = player.handle orelse return false;
                return handle.generation == who.generation and player.life == who.life and player.inWorld() and self.deps.players.vehicleOf(who.slot) == slot and
                    player.world == self.boats.group(slot, "body").world and self.deps.player_states.of(player).health > 0;
            },
            .mob => |carried| {
                const mobs = self.deps.mobs;
                if (mobs.slotOf(carried.id) != carried.slot) return false;
                const mob = try mobs.inSlot(carried.slot);
                return !mob.entity.removed and mob.alive();
            },
        }
    }

    /// A rider gone from the world, or riding no more, is let go without being moved.
    fn letGo(self: *Boats, slot: u32, at: usize) void {
        const vessel = self.boats.group(slot, "vessel");
        const rider = vessel.riders.list[at];
        vessel.riders.remove(at);
        self.sync.mark(slot);
        switch (rider) {
            .player => |who| {
                const player = &self.deps.players.records[who.slot];
                if (player.handle != null and player.handle.?.generation == who.generation and self.deps.players.vehicleOf(who.slot) == slot) self.deps.entities.alight(self.deps.players.entitySlot(who.slot).?);
            },
            // The slot may be another's by now, which rides what it rides.
            .mob => |carried| if (self.deps.entities.vehicleOf(carried.slot) == slot) self.deps.entities.alight(carried.slot),
        }
    }

    /// Entity.stopRiding for the rider at `at`: off the boat, kept from boarding for 60 ticks, and
    /// set down where LivingEntity.dismountVehicle puts it; a player is told it rides nothing.
    fn dismount(self: *Boats, slot: u32, at: usize) !void {
        const vessel = self.boats.group(slot, "vessel");
        const rider = vessel.riders.list[at];
        // Where it goes is found with the rider off the boat, as removeVehicle comes first.
        vessel.riders.remove(at);
        self.sync.mark(slot);
        switch (rider) {
            .player => |who| {
                const player = &self.deps.players.records[who.slot];
                self.deps.entities.alight(self.deps.players.entitySlot(who.slot).?);
                self.boarding[who.slot] = self.now + 60;
                self.tellRider(who.slot, slot);
                const position = try self.dismountLocation(slot, .{ player.position.x, player.position.y, player.position.z }, player.rotation.yaw, 0.6, &.{ 1.8, 1.5, 0.6 });
                try self.deps.players.teleport(player, player.world, toPosition(position), player.rotation);
            },
            .mob => |carried| {
                self.deps.entities.alight(carried.slot);
                self.mob_boarding.fillTo(carried.slot + 1, 0) catch unreachable;
                self.mob_boarding.at(carried.slot).* = self.now + 60;
                const mob = try self.deps.mobs.inSlot(carried.slot);
                const width = living.width(self.deps.mobs, mob);
                const position = try self.dismountLocation(slot, mob.motion.position, mob.motion.yaw, width, &.{living.height(self.deps.mobs, mob)});
                try self.deps.mobs.dismountTo(carried.slot, position);
            },
        }
    }

    /// Entity.ejectPassengers: the last first.
    fn eject(self: *Boats, slot: u32) !void {
        const vessel = self.boats.group(slot, "vessel");
        while (vessel.riders.count > 0) {
            const at = vessel.riders.count - 1;
            if (try self.present(vessel.riders.list[at], slot)) {
                try self.dismount(slot, at);
            } else self.letGo(slot, at);
        }
    }

    /// LivingEntity.dismountVehicle: beside a boat still there, as AbstractBoat finds room for a
    /// rider of the width and the heights of its poses, else where the rider is, no lower than
    /// the boat.
    fn dismountLocation(self: *Boats, slot: u32, at: [3]f64, yaw: f32, width: f32, heights: []const f32) ![3]f64 {
        const state = self.boats.group(slot, "body");
        if (state.removed) return .{ at[0], @max(at[1], state.position[1]), at[2] };
        // AbstractBoat.getDismountLocationForPassenger, from Entity.getCollisionHorizontalEscapeVector.
        const reach = (@as(f64, boat_module.box_width * std.math.sqrt2) + @as(f64, width) + @as(f64, @as(f32, 1.0e-5))) / 2.0;
        const turn = yaw * 0.017453292;
        const f = -mth.sin(turn);
        const g = mth.cos(turn);
        const h = @max(@abs(f), @abs(g));
        const x = state.position[0] + @as(f64, f) * reach / @as(f64, h);
        const z = state.position[2] + @as(f64, g) * reach / @as(f64, h);
        const top = boat_module.boxAt(state.position).max[1];
        const above: [3]i32 = .{ mth.floor(x), mth.floor(top), mth.floor(z) };
        const level = self.deps.mobs.level(state.world);
        if ((try level.fluid(above[0], above[1] - 1, above[2])).fluid != .water) {
            var floors: [2]f64 = undefined;
            var found: usize = 0;
            for ([2]i32{ above[1], above[1] - 1 }) |y| {
                const floor = try blockFloorHeight(&level, .{ above[0], y, above[2] });
                if (std.math.isInf(floor) or !(floor < 1.0)) continue;
                floors[found] = @as(f64, @floatFromInt(y)) + floor;
                found += 1;
            }
            // Its dismount poses, each tried on every floor.
            for (heights) |tall| for (floors[0..found]) |y| {
                const room = body.makeBox(.{ x, y, z }, width, tall);
                if (try body.canDismountTo(&level, room, .{ .bottom = y })) return .{ x, y, z };
            };
        }
        return .{ state.position[0], top, state.position[2] };
    }

    /// BlockGetter.getBlockFloorHeight: how high the floor stands in a block, from the block below
    /// when it has none of its own.
    fn blockFloorHeight(level: *const body.Level, at: [3]i32) !f64 {
        const own = body.contextFreeBoxes(try level.state(at[0], at[1], at[2]), at[0], at[2]);
        if (own.count > 0) return topOf(own);
        const below = body.contextFreeBoxes(try level.state(at[0], at[1] - 1, at[2]), at[0], at[2]);
        if (below.count == 0) return -std.math.inf(f64);
        const reach = topOf(below);
        return if (reach >= 1.0) reach - 1.0 else -std.math.inf(f64);
    }

    fn topOf(boxes: game_data.physics.Boxes) f64 {
        var top: f64 = -std.math.inf(f64);
        for (0..boxes.count) |index| top = @max(top, boxes.get(index)[4]);
        return top;
    }

    fn toPosition(at: [3]f64) minecraft.Position {
        return .{ .x = at[0], .y = at[1], .z = at[2] };
    }

    /// ClientboundSetPassengersPacket of a boat, to a rider that boarded or left it.
    fn tellRider(self: *Boats, player_slot: usize, slot: u32) void {
        const player = &self.deps.players.records[player_slot];
        const handle = player.handle orelse return;
        self.deps.players.sendPacket(writePassengers, player.protocol, handle, .{ entities.Entities.networkOfSlot(slot), self.passengersOf(slot) });
    }

    /// What a boat carries, by network id, in its order: players' ids are their slots plus one.
    pub fn passengersOf(self: *Boats, slot: u32) entity_sync.Passengers {
        const vessel = self.boats.group(slot, "vessel");
        var carried: entity_sync.Passengers = .{};
        for (vessel.riders.list[0..vessel.riders.count]) |rider| {
            carried.ids[carried.count] = switch (rider) {
                .player => |who| @intCast(who.slot + 1),
                .mob => |mob| entities.Entities.networkOfSlot(mob.slot),
            };
            carried.count += 1;
        }
        return carried;
    }

    /// The player that steers the boat, if its first rider is one: AbstractBoat.getControllingPassenger.
    fn steeredBy(self: *Boats, slot: u32) ?usize {
        const vessel = self.boats.group(slot, "vessel");
        if (vessel.riders.count == 0) return null;
        return switch (vessel.riders.list[0]) {
            .player => |who| who.slot,
            .mob => null,
        };
    }

    /// ServerGamePacketListenerImpl.handlePaddleBoat: the paddles of the boat the player steers.
    fn onSteerBoat(self: *Boats, handle: sessions.Handle, packet: wire.play.toServer.packet_paddle_boat.Reader) !void {
        const left, const a = try packet.left();
        const right, const done = try a.right();
        try done.finish();
        const slot = self.steered(handle) orelse return;
        const vessel = self.boats.group(slot, "vessel");
        if (vessel.paddles[0] == left and vessel.paddles[1] == right) return;
        vessel.paddles = .{ left, right };
        self.sync.mark(slot);
    }

    /// The boat a player steers, as its connection: Player.getControlledVehicle.
    fn steered(self: *Boats, handle: sessions.Handle) ?u32 {
        const player = &self.deps.players.records[handle.index];
        if (player.stage != .ready) return null;
        const slot = self.deps.players.vehicleOf(handle.index) orelse return null;
        if (!self.isBoat(slot)) return null;
        if (self.steeredBy(slot) != handle.index) return null;
        return slot;
    }

    /// ServerGamePacketListenerImpl.handleMoveVehicle: where the rider's client moved the boat it
    /// steers, taken unless too fast, or wrong where blocks or entities stand.
    fn onVehicleMove(self: *Boats, handle: sessions.Handle, packet: wire.play.toServer.packet_move_vehicle.Reader) !void {
        const x, const a = try packet.x();
        const y, const b = try a.y();
        const z, const c = try b.z();
        const yaw, const d = try c.yRot();
        const pitch, const e = try d.xRot();
        const on_ground, const done = try e.onGround();
        try done.finish();
        const player = &self.deps.players.records[handle.index];
        if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(z) or !std.math.isFinite(yaw) or !std.math.isFinite(pitch)) return self.deps.players.refuse(player, "multiplayer.disconnect.invalid_vehicle_movement");
        if (!player.loaded) return;
        const slot = self.steered(handle) orelse return;
        const row = self.boats.ref(slot);
        const vessel = row.field("vessel");
        const state = row.field("body");
        const was = state.position;
        const to: [3]f64 = .{ std.math.clamp(x, -3.0e7, 3.0e7), std.math.clamp(y, -2.0e7, 2.0e7), std.math.clamp(z, -3.0e7, 3.0e7) };
        const turned: [2]f32 = .{ mth.wrapDegrees(yaw), mth.wrapDegrees(pitch) };
        // Moved too quickly: farther from where the tick began than its speed explains.
        const v = state.velocity;
        var travelled: f64 = 0;
        for (to, vessel.steer.first_good) |now, first| travelled += (now - first) * (now - first);
        if (travelled - (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]) > 100.0) return self.correctVehicle(handle, slot);
        const old_box = boat_module.boxAt(was);
        const level = self.deps.mobs.level(state.world);
        self.ticking = .{ .slot = slot };
        defer self.ticking = null;
        const step: [3]f64 = .{ to[0] - vessel.steer.last_good[0], to[1] - vessel.steer.last_good[1], to[2] - vessel.steer.last_good[2] };
        const kept = try boat_module.move(&level, self.around(state.world, slot), state, row.field("entity"), row.field("boat"), step);
        // Moved wrongly: the move fell short of where the client says by more than a quarter
        // block across. Up and down never count.
        const off_x = to[0] - state.position[0];
        const off_z = to[2] - state.position[2];
        const wrongly = off_x * off_x + off_z * off_z > 0.0625;
        if ((wrongly and try self.clear(state.world, old_box, was[1], slot)) or try self.newlyColliding(slot, old_box, to)) {
            state.position = was;
            state.yaw = turned[0];
            state.pitch = std.math.clamp(turned[1], -90.0, 90.0);
            return self.correctVehicle(handle, slot);
        }
        state.position = to;
        state.yaw = @rem(turned[0], 360.0);
        state.pitch = @rem(std.math.clamp(turned[1], -90.0, 90.0), 360.0);
        if (kept) |movement| vessel.steer.record(movement);
        try self.places.move(slot, state.world, state.position);
        if (!std.meta.eql(was, state.position)) {
            try self.deps.collisions.disturb(state.world, boat_module.boxAt(was));
            try self.deps.collisions.disturb(state.world, boat_module.boxAt(state.position));
        }
        state.changes.dirty = true;
        self.sync.mark(slot);
        const moved: [3]f64 = .{ to[0] - was[0], to[1] - was[1], to[2] - was[2] };
        // ServerPlayer.handlePlayerKnownMovement: what its vehicle moved, it moved.
        player.known_movement = moved;
        player.moved = true;
        try boat_module.landBy(&level, self.around(state.world, slot), state, row.field("entity"), row.field("boat"), moved, on_ground);
        vessel.steer.last_good = state.position;
    }

    /// ClientboundMoveVehiclePacket: the boat where the server has it, which the client takes.
    fn correctVehicle(self: *Boats, handle: sessions.Handle, slot: u32) void {
        const state = self.boats.group(slot, "body");
        const player = &self.deps.players.records[handle.index];
        self.deps.players.sendPacket(writeVehicleMove, player.protocol, handle, .{ state.position, state.yaw, state.pitch });
    }

    /// isEntityCollidingWithAnythingNew: a shape the boat's box meets where the client put it that
    /// it did not meet where it was.
    fn newlyColliding(self: *Boats, slot: u32, old_box: Box, to: [3]f64) !bool {
        const state = self.boats.group(slot, "body");
        const level = self.deps.mobs.level(state.world);
        const deflate = @as(f64, @as(f32, 1.0e-5));
        const was = old_box.inflate(-deflate, -deflate, -deflate);
        const now = boat_module.boxAt(to).inflate(-deflate, -deflate, -deflate);
        var shapes: body.Shapes = try .init(&level, now, .{ .bottom = old_box.min[1], .fall_distance = self.boats.group(slot, "entity").fall_distance });
        while (try shapes.next()) |shape| for (0..shape.boxes.count) |index| {
            const piece = shape.get(index);
            if (piece.intersects(now) and !piece.intersects(was)) return true;
        };
        const context: body.Context = .{ .bottom = old_box.min[1], .slot = slot, .vehicle = true };
        const others = &level.colliders.?.entity_boxes;
        var found: body.Found = .{ .list = others };
        try body.entityCollisions(&level, now, context, &found);
        for (0..others.len) |at| if (!others.at(at).intersects(was)) return true;
        if (body.borderFor(&level, now, now)) |border| for (border) |side| if (side.intersects(now) and !side.intersects(was)) return true;
        return false;
    }

    /// The records of boats that went go too, and their bodies and places with them.
    fn forgetRetired(self: *Boats) !void {
        var writer: Kept.Writer = .init(self.table);
        for (self.retired[0..self.retired_count]) |entity| {
            const slot = self.boats.slotOf(entity) orelse continue;
            try writer.forget(entity, self.deps.entities.stored(slot));
            try self.leave(slot);
        }
        try writer.flush();
        self.retired_count = 0;
    }

    // Replication: ServerEntity on the default interval of three ticks with deltas, as clients
    // ease a boat toward what they are sent, and its data as it changes.

    fn visit(self: *Boats, slots: []const u32) !void {
        for (slots) |slot| {
            if (self.boats.slotOf(self.deps.entities.directory.entry(slot).id) != slot) continue;
            const row = self.boats.ref(slot);
            const state = row.field("body");
            if (state.removed) continue;
            const entity = row.field("entity");
            const boat = row.field("boat");
            const vessel = row.field("vessel");
            try self.sync.update(slot, .{
                .impulse = state.changes.impulse,
                .hurt_marked = state.changes.hurt_marked,
                .data = .{
                    .burning = entity.fire_ticks > 0,
                    .ticks_frozen = entity.ticks_frozen,
                    .hurt_time = boat.hurt_time,
                    .hurt_dir = boat.hurt_dir,
                    .damage = boat.damage,
                    .bubble_time = boat.bubble_time,
                    .paddle_left = vessel.paddles[0],
                    .paddle_right = vessel.paddles[1],
                },
            });
            state.changes.impulse = false;
            state.changes.hurt_marked = false;
        }
    }

    /// The entity data packet's entries for a boat, the same in every release.
    fn writeData(_: *Boats, entries: *entity_sync.Entries, data: Data, changes: Sync.DataChanges) !void {
        if (changes.contains(.burning)) try entries.putByte(0, if (data.burning) 1 else 0);
        if (changes.contains(.ticks_frozen)) try entries.putInt(7, data.ticks_frozen);
        if (changes.contains(.hurt_time)) try entries.putInt(8, data.hurt_time);
        if (changes.contains(.hurt_dir)) try entries.putInt(9, data.hurt_dir);
        if (changes.contains(.damage)) try entries.putFloat(10, data.damage);
        if (changes.contains(.paddle_left)) try entries.putBoolean(11, data.paddle_left);
        if (changes.contains(.paddle_right)) try entries.putBoolean(12, data.paddle_right);
        if (changes.contains(.bubble_time)) try entries.putInt(13, data.bubble_time);
    }

    fn carrying(context: *anyopaque, vehicle: u32) ?Replication.Carrying {
        const self: *Boats = @ptrCast(@alignCast(context));
        if (!self.kinds.has(self.deps.entities.directory.entry(vehicle).kind)) return null;
        return .{ .id = entities.Entities.networkOfSlot(vehicle), .passengers = self.passengersOf(vehicle) };
    }

    fn identity(self: *Boats, slot: u32) Sync.Identity {
        const state = self.boats.group(slot, "body");
        return .{ .uuid = state.uuid, .entity_type = self.deps.entities.directory.entry(slot).kind };
    }

    fn syncBody(self: *Boats, slot: u32) Sync.Body {
        const state = self.boats.group(slot, "body");
        return .{ .position = state.position, .velocity = state.velocity, .yaw = state.yaw, .pitch = state.pitch, .on_ground = state.on_ground };
    }

    /// What vanilla synchronizes for a boat, in its entries' order: Entity's flags and frost,
    /// VehicleEntity's wobble, AbstractBoat's paddles and bubble time.
    const Data = struct {
        burning: bool = false,
        ticks_frozen: i32 = 0,
        hurt_time: i32 = 0,
        hurt_dir: i32 = 1,
        damage: f32 = 0,
        paddle_left: bool = false,
        paddle_right: bool = false,
        bubble_time: i32 = 0,
    };
    const Sync = entity_sync.Sync(Data, Boats);

    /// Every boat's state and body, for telling two runs apart.
    pub fn digest(self: *Boats) !u64 {
        var sum: u64 = 0;
        for (self.ids()) |entity| {
            const slot = self.boats.slotOf(entity).?;
            const row = self.boats.ref(slot).get();
            var hasher = std.hash.Wyhash.init(entity);
            inline for (.{ "hurt_time", "hurt_dir", "damage", "bubble_time", "out_of_control", "water_level", "land_friction", "last_yd" }) |name| hasher.update(std.mem.asBytes(&@field(row.boat, name)));
            inline for (.{ "fall_distance", "fire_ticks", "ticks_frozen" }) |name| hasher.update(std.mem.asBytes(&@field(row.entity, name)));
            inline for (.{ "on_ground", "removed" }) |name| hasher.update(std.mem.asBytes(&@field(row.body, name)));
            hasher.update(std.mem.asBytes(&row.entity.random.seed));
            entities.hashBody(&hasher, self.deps.entities.directory.entry(slot).kind, row.body);
            sum +%= hasher.final();
        }
        return sum;
    }

    fn unloadColumn(self: *Boats, column: entities.Column) anyerror!void {
        var writer: Kept.Writer = .init(self.table);
        var leaving_count: usize = 0;
        var walk = self.places.space.entries(column, self.kinds);
        while (walk.next()) |entry| {
            self.scratch[leaving_count] = entry.id;
            leaving_count += 1;
        }
        for (self.scratch[0..leaving_count]) |entity| {
            // Its riders stay behind, each kept on its own: vanilla would keep them in its record.
            const slot = self.boats.slotOf(entity).?;
            const riders = &self.boats.group(slot, "vessel").riders;
            const kind = self.deps.entities.directory.entry(slot).kind;
            while (riders.count > 0) self.letGo(slot, riders.count - 1);
            const row = self.boats.ref(slot).get();
            if (row.body.removed) try writer.forget(entity, self.deps.entities.stored(slot)) else try self.save(&writer, slot, kind, row);
            try self.leave(slot);
        }
        try writer.flush();
    }

    fn loadColumns(self: *Boats, columns: []const entities.Column) anyerror!void {
        try Kept.load(self.rows_here, columns, Boats, self, loadColumn);
    }

    fn unloadColumns(self: *Boats, columns: []const entities.Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column);
    }

    fn loadColumn(self: *Boats, column: entities.Column, reader: *Kept.Reader) anyerror!void {
        while (try reader.next()) |found| {
            // Still in memory, moved to another column since it was saved: its rows were left behind.
            if (self.boats.contains(found.id)) continue;
            const decoded = try entities.decode(found.record.rest[0..entities.identity_bytes], found.record.motion[0..entities.durable.Motion.bytes]);
            const saved = try Saved.decode(found.record.rest[entities.identity_bytes..], found.record.motion[entities.durable.Motion.bytes..]);
            if (!std.meta.eql(self.modelOf(decoded.kind), saved.model)) return error.CorruptBoat;
            var state = decoded.body;
            state.on_ground = saved.on_ground;
            state.changes.dirty = false;
            const slot = try self.boats.enter(self.deps.entities, found.id, shapeOf(decoded.kind), .{
                .body = state,
                .entity = .{
                    .random = JavaRandom.init(@bitCast(self.seeds.next())),
                    .old_position = state.position,
                    .fall_distance = saved.fall_distance,
                    .fire_ticks = saved.fire_ticks,
                    .ticks_frozen = saved.ticks_frozen,
                },
                .boat = .{},
                .vessel = .{ .model = saved.model },
            });
            self.deps.entities.stored(slot).* = Kept.said(found.record, column);
            if (saved.model.chest) try self.deps.inventories.place(Containers.EntityContainer.ownerOf(state.uuid), column);
        }
    }

    /// A boat goes from memory, and with it what its chest holds.
    fn leave(self: *Boats, slot: u32) !void {
        if (self.boats.group(slot, "vessel").model.chest) try self.deps.inventories.leave(Containers.EntityContainer.ownerOf(self.boats.group(slot, "body").uuid));
        self.boats.leave(self.deps.entities, slot);
    }

    /// Its rows under the column it is in, and what its chest holds along with them.
    fn save(self: *Boats, writer: *Kept.Writer, slot: u32, kind: u32, row: Row) !void {
        const stored = self.deps.entities.stored(slot);
        const here = entities.space.columnOf(row.body.world, row.body.position);
        if (row.vessel.model.chest and stored.movedTo(here)) try self.deps.inventories.place(Containers.EntityContainer.ownerOf(row.body.uuid), here);
        try writer.save(self.deps.entities.directory.entry(slot).id, stored, here, &record(kind, row));
    }

    /// Its rows as they would be written now.
    fn record(kind: u32, row: Row) Kept.Record {
        var out: Kept.Record = undefined;
        const saved = Saved.of(row);
        entities.encode(kind, row.body, out.rest[0..entities.identity_bytes], out.motion[0..entities.durable.Motion.bytes]);
        out.motion[entities.durable.Motion.bytes..].* = saved.encodeTail();
        out.rest[entities.identity_bytes..].* = saved.encode();
        return out;
    }

    pub fn checkpoint(self: *Boats, space: storage.Space) !void {
        errdefer space.fail();
        var writer: Kept.Writer = .init(self.table);
        for (self.ids()) |entity| {
            const slot = self.boats.slotOf(entity).?;
            const row = self.boats.ref(slot);
            const state = row.field("body");
            if (state.removed or !state.changes.dirty) continue;
            try self.save(&writer, slot, self.deps.entities.directory.entry(slot).kind, row.get());
            state.changes.dirty = false;
        }
        try writer.flush();
    }
};

/// ClientboundSetPassengersPacket.
const writePassengers = entity_sync.writePassengers;

/// ClientboundMoveVehiclePacket: where the server has the boat its rider steers.
fn writeVehicleMove(packet: wire.play.toClient.packet_move_vehicle.Writer, position: [3]f64, yaw: f32, pitch: f32) ![]u8 {
    return (try (try (try (try (try packet.x(position[0])).y(position[1])).z(position[2])).yRot(yaw)).xRot(pitch)).finish();
}
