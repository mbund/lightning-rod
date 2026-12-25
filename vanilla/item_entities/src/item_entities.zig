//! Dropped items: each one's state beside its body, in memory for the columns near players,
//! and in the store, under its column, for the rest. Reads go by id and give copies, so what
//! one item's tick does to others never leaves it holding a stale pointer.

const game_data = @import("game_data");
const metrics = @import("metrics");
const std = @import("std");
const worlds = @import("worlds");
const lightning_rod = @import("lightning_rod");
const Reserved = lightning_rod.system.Reserved;
const entities = @import("entities");
const inventories = @import("inventories");
const records = @import("records");
const Items = @import("vanilla_items").items.Items;
const item_physics = @import("item_physics.zig");
const Ground = item_physics.ItemPhysics.Ground;

const assert = std.debug.assert;

pub const ItemEntities = struct {
    pub const id = "minecraft:item_entities";

    pub const Configuration = struct {};

    pub const Column = entities.Column;
    pub const kind = game_data.registry.entityId("minecraft:item").?;
    /// ItemEntity's size, 0.25 by 0.25.
    pub const shape: entities.Shape = .{ .kind = kind, .half_width = 0.125, .height = 0.25 };
    /// What lookups of items are after, among every kind in the space.
    pub const kinds: entities.Kinds = .of(&.{kind});

    pub fn columnOf(body: entities.Body) Column {
        return entities.space.columnOf(body.world, body.position);
    }

    fn sectionOf(body: entities.Body) i32 {
        return entities.space.coordinate(body.position[1]);
    }

    pub const Dependencies = struct {
        record_workspaces: *records.Workspaces,
        metrics: *metrics.Registry,
        entities: *entities.Entities,
        inventories: *inventories.Inventories,
        items: *Items,
        worlds: *worlds.Worlds,
        storage: lightning_rod.storage.Space,
        digests: *lightning_rod.Digests,
    };

    pub const Metadata = struct {
        pub const encoded_size = 74;
        pub fn encode(value: Metadata, output: []u8) void {
            assert(output.len == encoded_size);
            assert(value.pickup_delay <= 32767);
            var writer = std.Io.Writer.fixed(output);
            writer.writeByte(4) catch unreachable;
            writer.writeInt(u32, value.ticks, .little) catch unreachable;
            writer.writeInt(i32, value.age, .little) catch unreachable;
            writer.writeInt(u16, value.pickup_delay, .little) catch unreachable;
            writer.writeInt(i16, value.health, .little) catch unreachable;
            // Whether it is on the ground, and on no block there.
            writer.writeByte(@as(u8, @intFromBool(value.on_ground)) | @as(u8, @intFromBool(value.on_ground_no_blocks)) << 1) catch unreachable;
            writer.writeByte(@intFromBool(value.owner != null)) catch unreachable;
            writer.writeInt(u128, value.owner orelse 0, .little) catch unreachable;
            writer.writeInt(u64, value.revision, .little) catch unreachable;
            writer.writeByte(@intFromBool(value.alive)) catch unreachable;
            writer.writeInt(i32, value.collector, .little) catch unreachable;
            writer.writeInt(u16, value.collected, .little) catch unreachable;
            writer.writeInt(u64, value.collection, .little) catch unreachable;
            writer.writeInt(i32, value.fire_ticks, .little) catch unreachable;
            writer.writeInt(i16, value.ticks_frozen, .little) catch unreachable;
            writer.writeByte(@backingInt(value.stuck)) catch unreachable;
            writer.writeByte(@intFromBool(value.supporting != null)) catch unreachable;
            for (value.supporting orelse .{ 0, 0, 0 }) |axis| writer.writeInt(i32, axis, .little) catch unreachable;
            assert(writer.end == output.len);
        }

        /// Where it stands, as its next move goes by it.
        pub fn ground(self: Metadata) Ground {
            return .{ .on = self.on_ground, .no_blocks = self.on_ground_no_blocks, .supporting = self.supporting };
        }

        pub fn stand(self: *Metadata, where: Ground) void {
            self.on_ground = where.on;
            self.on_ground_no_blocks = where.no_blocks;
            self.supporting = where.supporting;
        }

        ticks: u32 = 0,
        age: i32 = 0,
        pickup_delay: u16 = 10,
        health: i16 = 5,
        on_ground: bool = false,
        /// Entity.onGroundNoBlocks: on the ground with nothing but an entity under it.
        on_ground_no_blocks: bool = false,
        /// Entity.mainSupportingBlockPos: the block it stands on, as its last move found it.
        supporting: ?[3]i32 = null,
        owner: ?u128 = null,
        revision: u64 = 1,
        alive: bool = true,
        collector: i32 = 0,
        collected: u16 = 0,
        collection: u64 = 0,
        /// Entity.remainingFireTicks: burning while above zero.
        fire_ticks: i32 = 0,
        /// Entity.ticksFrozen, which only powder snow raises for an item and nothing lowers.
        ticks_frozen: i16 = 0,
        /// Entity.stuckSpeedMultiplier, which the next move takes and clears.
        stuck: Stuck = .none,
    };

    /// What can hold back an item's next move: the blocks whose makeStuckInBlock reaches what
    /// is not living.
    pub const Stuck = @import("vanilla_bodies").block_effects.Stuck;

    /// An item in memory: its state, and whether its rows no longer hold it.
    pub const Item = struct {
        metadata: Metadata,
        dirty: bool = true,
        /// While it is still: what the block it rests on takes from its move ticks.
        rest: Rest = .{ .speed = 1, .friction = 1 },
        /// While it is still, the revision of the items around it as of its last merge check,
        /// which found nothing to merge, and 0 before any. The same again, nothing came, went,
        /// moved or restacked near it, and the check would find nothing again.
        quiet: u64 = 0,
    };

    pub const Rest = item_physics.ItemPhysics.Rest;

    /// Items' rows: each its body and the rest of it.
    pub const Table = entities.KindTable(struct { body: entities.Body, item: Item });

    /// An item as it is: its body and its state, both copies.
    pub const View = struct { body: entities.Body, metadata: Metadata };

    deps: Dependencies,
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Every item near players, gone ones not yet forgotten included.
    items: Table,
    /// The slots of items replication must look at in full, and of those whose only change is
    /// their revision, as a resting item's motion changes every tick: replication need only
    /// note them until they are due to send. Room for every slot, so none goes unnoted.
    changes: lightning_rod.system.IndexSet,
    moved: lightning_rod.system.IndexSet,
    /// The slots of items whose records no longer hold them, for the checkpoint to write and no other.
    dirty_slots: lightning_rod.system.IndexSet,
    /// Where asked, the slots of items ItemEntity.tick marked needing sync this tick, in fluid or
    /// with their motion much changed: for a replication that sends them as vanilla does.
    needs_sync: lightning_rod.system.IndexSet,
    track_sync: bool = false,
    /// Where every entity in memory is, the order they tick in, and the columns that tick,
    /// shared by every kind.
    places: *entities.Places,
    /// Room to copy ids into, for passes that change what they pass over.
    scratch: []entities.Id,
    limits: [limit_slots]Limit = @splat(.{}),
    /// The store: each item kept under its column.
    table: records.Table,
    /// Columns read from the store a run at a time, as they come into memory.
    /// Rows of its table, which come with their column.
    rows_here: records.Arriving = undefined,
    /// Items read, for measuring what each system looks at.
    reads: u64 = 0,
    /// Room for the columns holding any, for a restart to load again.
    restart_columns: entities.Array(Column),
    /// A run of the columns restart reads back.
    restart_run: [256]Column = undefined,

    const record_prefix = 0x30;
    /// ItemEntity.LIFETIME: the age an item goes at, and so the most ticks one lies still through.
    /// One that never goes has its rows written again as often.
    pub const lifetime = 6000;
    /// Its rows: its motion, then its ticks and age and its revision, and its identity and the
    /// rest of its state, then what its still ticks go by. Lying still, its rows stand for its
    /// ticks there, so its fall and counts going on write nothing.
    pub const Kept = entities.durable.Rows(.{ .prefix = record_prefix, .tail = 16, .rest = entities.identity_bytes + Metadata.encoded_size - 16 + Stillness.bytes, .still = lifetime });

    /// What a still item's ticks go by besides its state: the id clients know it by, whose phase
    /// says which of them move it, and what the block it rests on takes from those.
    pub const Stillness = struct {
        given: u32,
        rest: Rest,

        const bytes = 4 + 8 + 8;
    };

    /// An item's rows as they would be written now, standing for the still ticks after `running`
    /// where it takes its turns. Its state's encoding is split: its ticks and age at 1 and its
    /// revision at 31 follow the motion, the rest goes in the rest row.
    pub fn record(body: entities.Body, metadata: Metadata, stillness: Stillness, running: ?u64) Kept.Record {
        var encoded: [Metadata.encoded_size]u8 = undefined;
        metadata.encode(&encoded);
        var out: Kept.Record = undefined;
        entities.encode(kind, body, out.rest[0..entities.identity_bytes], out.motion[0..entities.durable.Motion.bytes]);
        const tail = out.motion[entities.durable.Motion.bytes..][0..16];
        tail[0..8].* = encoded[1..9].*;
        tail[8..16].* = encoded[31..39].*;
        const state = out.rest[entities.identity_bytes..];
        state[0] = encoded[0];
        state[1..23].* = encoded[9..31].*;
        state[23..][0 .. encoded.len - 39].* = encoded[39..].*;
        // What still ticks go by, only where its rows stand for any: its id changes as it comes
        // into memory again.
        const kept = state[23 + encoded.len - 39 ..][0..Stillness.bytes];
        @memset(kept, 0);
        if (running != null) {
            std.mem.writeInt(u32, kept[0..4], stillness.given, .little);
            std.mem.writeInt(u64, kept[4..12], @bitCast(stillness.rest.speed), .little);
            std.mem.writeInt(u64, kept[12..20], @bitCast(stillness.rest.friction), .little);
        }
        Kept.anchor(&out, running);
        return out;
    }

    fn metadataOf(from: *const Kept.Record) !Metadata {
        var encoded: [Metadata.encoded_size]u8 = undefined;
        const tail = from.motion[entities.durable.Motion.bytes..][0..16];
        const state = from.rest[entities.identity_bytes..];
        encoded[0] = state[0];
        encoded[1..9].* = tail[0..8].*;
        encoded[9..31].* = state[1..23].*;
        encoded[31..39].* = tail[8..16].*;
        encoded[39..].* = state[23..][0 .. encoded.len - 39].*;
        return decode(&encoded);
    }

    fn stillnessOf(from: *const Kept.Record) !Stillness {
        const kept = from.rest[from.rest.len - Stillness.bytes ..][0..Stillness.bytes];
        const stillness: Stillness = .{
            .given = std.mem.readInt(u32, kept[0..4], .little),
            .rest = .{ .speed = @bitCast(std.mem.readInt(u64, kept[4..12], .little)), .friction = @bitCast(std.mem.readInt(u64, kept[12..20], .little)) },
        };
        if (!std.math.isFinite(stillness.rest.speed) or !std.math.isFinite(stillness.rest.friction)) return error.Corrupt;
        return stillness;
    }

    /// A still item's tick, as far as its rows go: ItemTick's closed form for one at rest, but
    /// for the merge check, which found nothing or its rows would have been written.
    pub fn still(body: *entities.Body, metadata: *Metadata, stillness: Stillness) void {
        rest(body, metadata, stillness.given, stillness.rest.speed, stillness.rest.friction);
        if (metadata.age != -32768) metadata.age += 1;
    }

    /// `ticks` still ticks, as `still` takes them one by one. Its velocity shrinks on every
    /// fourth tick until it sits on a fixed point, often a denormal that costs a slow multiply
    /// each time, and a cycle of four that leaves the velocity's bits as it found them leaves
    /// them so for every cycle after, as the phase comes round with them: from there only
    /// counters move, each cycle as the last.
    pub fn stillFor(body: *entities.Body, metadata: *Metadata, stillness: Stillness, ticks: u64) void {
        var left = ticks;
        while (left >= 4) {
            const velocity: [3]u64 = @bitCast(body.velocity);
            const revision = metadata.revision;
            for (0..4) |_| still(body, metadata, stillness);
            left -= 4;
            if (!std.mem.eql(u64, &velocity, &@as([3]u64, @bitCast(body.velocity)))) continue;
            const cycles = left / 4;
            const skipped = cycles * 4;
            metadata.revision += (metadata.revision - revision) * cycles;
            metadata.ticks +%= @truncate(skipped);
            if (metadata.pickup_delay != 32767) metadata.pickup_delay -= @intCast(@min(metadata.pickup_delay, skipped));
            if (metadata.age != -32768) metadata.age += @intCast(skipped);
            left -= skipped;
            break;
        }
        for (0..left) |_| still(body, metadata, stillness);
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*ItemEntities {
        return allocate(allocator, io, config, deps);
    }

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, _: Configuration, deps: Dependencies) !*ItemEntities {
        const self = try allocator.create(ItemEntities);
        const bound = deps.entities.directory.capacity();
        self.* = .{
            .deps = deps,
            .allocator = allocator,
            .io = io,
            .changes = try .init(allocator, bound),
            .moved = try .init(allocator, bound),
            .dirty_slots = try .init(allocator, bound),
            .needs_sync = try .init(allocator, bound),
            .items = try .init(allocator, &deps.entities.pool, &deps.entities.directory, kinds),
            .scratch = try Reserved(entities.Id).places(allocator, bound),
            .restart_columns = try .init(allocator, &deps.entities.pool),
            .places = &deps.entities.places,
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
        };
        try deps.digests.register(.init(ItemEntities, self, id, ItemEntities.digest));
        try deps.entities.declare(.{ .kinds = kinds, .tracking_range = 6 * 16, .half_width = shape.half_width });
        self.rows_here = try Kept.bring(deps.record_workspaces, self.table);
        try deps.entities.addColumnHolder(.init(ItemEntities, self, loadColumns, unloadColumns));
        try self.items.register(self.deps.entities);
        // An item stirred, or starting or stopping its turns, has its rows written again.
        self.items.core.owing = .init(ItemEntities, self, markDirty);
        return self;
    }

    pub const Spawn = struct {
        world: u32,
        position: [3]f64,
        velocity: [3]f64 = @splat(0),
        stack: inventories.Stack,
        metadata: Metadata = .{},
    };

    pub fn create(self: *ItemEntities, world: u32, position: [3]f64, velocity: [3]f64, stack: inventories.Stack) !entities.Id {
        var output: [1]entities.Id = undefined;
        try self.createMany(&.{.{ .world = world, .position = position, .velocity = velocity, .stack = stack }}, &output);
        return output[0];
    }

    pub fn createMany(self: *ItemEntities, requests: []const Spawn, output: []entities.Id) !void {
        if (requests.len != output.len or requests.len > 128) return error.WorkingSetTooLarge;
        var stacks: [128]inventories.Stack = undefined;
        var limits: [128]u16 = undefined;
        for (requests, stacks[0..requests.len]) |request, *stack| {
            if (self.deps.worlds.get(request.world) == null) return error.UnknownWorld;
            if (!request.metadata.alive or request.metadata.revision == 0 or request.metadata.pickup_delay > 32767) return error.InvalidArgument;
            for (request.position) |value| if (!std.math.isFinite(value) or @abs(value) > 30_000_000) return error.InvalidEntity;
            for (request.velocity) |value| if (!std.math.isFinite(value)) return error.InvalidEntity;
            stack.* = request.stack;
        }
        try self.deps.items.stackLimits(stacks[0..requests.len], limits[0..requests.len]);
        for (stacks[0..requests.len], limits[0..requests.len]) |stack, limit| if (stack.count == 0 or stack.count > limit) return error.InvalidStack;
        for (stacks[0..requests.len], limits[0..requests.len]) |stack, limit| self.limits[std.hash.Wyhash.hash(0, std.mem.asBytes(&stack.item)) % limit_slots] = .{ .item = stack.item, .maximum = limit };
        errdefer self.deps.storage.fail();
        var edits: [128]inventories.Edit = undefined;
        const first = try self.deps.entities.reserveIds(requests.len);
        for (requests, 0..) |request, index| {
            const entity = first + index;
            const body: entities.Body = .{ .uuid = @as(u128, 0x4c524954454d40008000000000000000) | entity, .world = request.world, .position = request.position, .velocity = request.velocity };
            try self.deps.inventories.place(body.uuid, columnOf(body));
            edits[index] = .{ .slot = slot(body), .revision = 0, .stack = request.stack };
        }
        const stored = try self.deps.inventories.editMany(edits[0..requests.len]);
        if (!stored) return error.Corrupt;
        for (requests, output, 0..) |request, *entity, index| {
            const body: entities.Body = .{ .uuid = @as(u128, 0x4c524954454d40008000000000000000) | (first + index), .world = request.world, .position = request.position, .velocity = request.velocity };
            if (!entities.valid(body)) return error.InvalidEntity;
            entity.* = first + index;
            // Made in a ticking chunk, it ticks from the next tick on.
            _ = try self.items.enter(self.deps.entities, entity.*, shape, .{ .body = body, .item = .{ .metadata = request.metadata } });
            self.markDirty(self.items.slotOf(entity.*).?);
            self.changes.insert(self.items.slotOf(entity.*).?);
        }
    }

    /// Stack limits by item, as merging asks again and again: a limit follows from the item's
    /// definition alone, so a remembered one is never wrong, and one forgotten is read again.
    const Limit = struct { item: inventories.Item = .{ .definition = 0 }, maximum: u16 = 0 };
    const limit_slots = 256;

    pub fn stackLimit(self: *ItemEntities, stack: inventories.Stack) !u16 {
        const slot_index = std.hash.Wyhash.hash(0, std.mem.asBytes(&stack.item)) % limit_slots;
        const known = &self.limits[slot_index];
        if (known.maximum != 0 and known.item == stack.item) return known.maximum;
        const maximum = try self.deps.items.stackLimit(stack);
        assert(maximum > 0);
        known.* = .{ .item = stack.item, .maximum = maximum };
        return maximum;
    }

    /// Whether an item's stack is full, as merging passes over one that is.
    pub fn fullStack(self: *ItemEntities, body: entities.Body) !bool {
        const held = (try self.deps.inventories.get(slot(body))).stack orelse return error.Corrupt;
        return held.count >= try self.stackLimit(held);
    }

    pub fn count(self: *const ItemEntities) usize {
        return self.items.standingCount();
    }

    pub const Row = struct { id: entities.Id, metadata: Metadata };

    /// Every item near players and its state as last written, gone ones not yet forgotten
    /// included, in id order, for tests and tools to look over. Good until an item comes or
    /// goes.
    pub fn rows(self: *ItemEntities) Rows {
        return .{ .owner = self, .ids = self.items.idsInto(self.scratch) };
    }

    pub const Rows = struct {
        owner: *ItemEntities,
        ids: []const entities.Id,
        at: usize = 0,

        pub fn next(self: *Rows) !?Row {
            if (self.at == self.ids.len) return null;
            defer self.at += 1;
            const entity = self.ids[self.at];
            return .{ .id = entity, .metadata = self.owner.items.group(self.owner.items.slotOf(entity).?, "item").*.metadata };
        }
    };

    /// An item near players as it is now.
    pub fn read(self: *ItemEntities, entity: entities.Id) !?View {
        // Found by its id once: the rest by its slot.
        return try self.readAt(self.items.slotOf(entity) orelse return null);
    }

    /// As `read`, for an item whose slot is known, as an entry of the space gives it.
    pub fn readAt(self: *ItemEntities, at: u32) !View {
        self.reads += 1;
        const item = self.items.group(at, "item").*;
        const body = self.deps.entities.body(at) orelse return .{ .body = undefined, .metadata = item.metadata };
        return .{ .body = body.*, .metadata = item.metadata };
    }

    pub fn get(self: *ItemEntities, entity: entities.Id) !Metadata {
        const view = (try self.read(entity)) orelse return error.UnknownItemEntity;
        return view.metadata;
    }

    /// Writes an item's state from outside its own tick: it is still no longer. What changed
    /// decides what replication hears.
    pub fn put(self: *ItemEntities, entity: entities.Id, metadata: Metadata) !void {
        return self.putAt(entity, self.items.slotOf(entity) orelse return error.UnknownItemEntity, metadata);
    }

    /// As `put`, for an item whose slot is known.
    pub fn putAt(self: *ItemEntities, _: entities.Id, at: u32, metadata: Metadata) !void {
        self.deps.entities.stir(&.{at});
        self.writeAt(at, metadata);
    }

    fn writeQuietly(self: *ItemEntities, entity: entities.Id, metadata: Metadata) !void {
        self.writeAt(self.items.slotOf(entity) orelse return error.UnknownItemEntity, metadata);
    }

    /// An item's record no longer holds it: the next checkpoint writes it.
    fn markDirty(self: *ItemEntities, at: u32) void {
        self.items.group(at, "item").dirty = true;
        self.dirty_slots.insert(at);
    }

    /// A still item's state after its tick: its counts and its motion, which its clients step
    /// alike, are nothing new to replication, and its rows stand for them (`still`).
    pub fn restAt(self: *ItemEntities, at: u32, metadata: Metadata) void {
        const item = self.items.group(at, "item");
        assert(item.metadata.on_ground == metadata.on_ground and item.metadata.fire_ticks == metadata.fire_ticks and item.metadata.collection == metadata.collection);
        item.metadata = metadata;
        // Its rows stand for its still ticks, but for at most a lifetime of them.
        if (metadata.ticks % lifetime == 0) self.markDirty(at);
    }

    /// Its state written where it is kept.
    fn writeAt(self: *ItemEntities, at: u32, metadata: Metadata) void {
        const item = self.items.group(at, "item");
        const previous = item.metadata;
        const Change = enum { none, revision, other };
        const change: Change = if (previous.on_ground != metadata.on_ground or previous.alive != metadata.alive or
            previous.collector != metadata.collector or previous.collected != metadata.collected or previous.collection != metadata.collection or
            // Replication sends the stack again with the flags when a fire is lit or goes out.
            (previous.fire_ticks > 0) != (metadata.fire_ticks > 0)) .other else if (previous.revision != metadata.revision) .revision else .none;
        switch (change) {
            .none => {},
            .revision => self.moved.insert(at),
            .other => self.changes.insert(at),
        }
        // Made mergeable where it lies, it is new to the merge checks of those near it.
        if (!canMerge(previous) and canMerge(metadata)) self.places.space.touch(at);
        item.metadata = metadata;
        self.markDirty(at);
    }

    /// One tick of a resting item, as ItemTick and ItemPhysics.advance go with nothing to move
    /// it: its fall builds and stops, and its slide wears off on its move ticks. Its merge check
    /// and its ageing come after, the caller's.
    pub fn rest(body: *entities.Body, metadata: *Metadata, given: u32, speed: f64, friction: f64) void {
        metadata.ticks +%= 1;
        if (metadata.pickup_delay > 0 and metadata.pickup_delay != 32767) metadata.pickup_delay -= 1;
        var next = body.*;
        next.velocity[1] -= 0.04;
        if (item_physics.movesOnPhase(metadata.ticks, given)) {
            // Its fall stops on the block: Block.onEntityLand.
            next.velocity[1] *= 0;
            next.velocity[0] *= speed;
            next.velocity[2] *= speed;
            next.velocity[0] *= friction;
            next.velocity[1] *= 0.98;
            next.velocity[2] *= friction;
        }
        // As ItemTick, a body that compares equal, -0.0 and 0.0 alike, keeps its bits and its
        // revision.
        if (!std.meta.eql(body.*, next)) {
            body.* = next;
            metadata.revision += 1;
        }
    }

    /// Whether merge checks can take an item, as far as its state says: ItemEntity.isMergable but
    /// for its stack being full.
    fn canMerge(metadata: Metadata) bool {
        return metadata.alive and metadata.pickup_delay != 32767 and metadata.age != -32768;
    }

    pub fn isStill(self: *const ItemEntities, at: u32) bool {
        return self.items.isStill(at);
    }

    /// Every item in memory as it stands, read without writing anything, for tests and benches.
    /// In id order, each with the state's encoding as it was kept before, so digests compare
    /// across that change.
    pub fn digest(self: *ItemEntities) !u64 {
        const listed = self.rows();
        var hasher = std.hash.Wyhash.init(0);
        for (listed.ids) |entity| {
            const at = self.items.slotOf(entity).?;
            const metadata = self.items.group(at, "item").*.metadata;
            // The kind's slot is the entities' own, so the body is found without the id again.
            const body = (self.deps.entities.body(at) orelse continue).*;
            // The id and the encoding hashed in one update, the same bytes as one update each.
            var encoded: [@sizeOf(entities.Id) + Metadata.encoded_size]u8 = undefined;
            encoded[0..@sizeOf(entities.Id)].* = std.mem.toBytes(entity);
            metadata.encode(encoded[@sizeOf(entities.Id)..]);
            encoded[@sizeOf(entities.Id)] = 2;
            hasher.update(&encoded);
            entities.hashBody(&hasher, kind, body);
        }
        return hasher.final();
    }

    /// The change counts of the items of the columns within `reach` of a place, summed: counts
    /// only grow, so the same sum is the same items there. What other kinds do leaves it.
    pub fn revisionAround(self: *const ItemEntities, world: u32, position: [3]f64, reach: f64) u64 {
        return self.places.space.revisionAround(world, position, reach, kinds);
    }

    /// An item's stack changed where it lies, as a merge or a pickup leaving some changes it:
    /// pickups near it look again.
    pub fn restacked(self: *ItemEntities, entity: entities.Id) void {
        const at = self.deps.entities.directory.slotOf(entity) orelse return;
        self.places.space.touch(at);
    }

    /// Moves an item's body: its place follows, and replication hears of a new place.
    pub fn move(self: *ItemEntities, entity: entities.Id, before: entities.Body, after: entities.Body) !void {
        // Found once: the rest goes by its slot.
        return self.moveAt(entity, self.items.slotOf(entity) orelse return error.UnknownItemEntity, before, after);
    }

    /// As `move`, for an item whose slot is known.
    pub fn moveAt(self: *ItemEntities, _: entities.Id, at: u32, before: entities.Body, after: entities.Body) !void {
        if (self.deps.worlds.get(after.world) == null) return error.UnknownWorld;
        self.deps.entities.stir(&.{at});
        (self.deps.entities.body(at) orelse return error.UnknownItemEntity).* = after;
        self.markDirty(at);
        if (before.world == after.world and std.meta.eql(before.position, after.position)) return;
        // Motion alone, as a resting item's every tick, comes to replication as a new revision.
        self.changes.insert(at);
        try self.places.move(at, after.world, after.position);
    }

    pub fn retire(self: *ItemEntities, entity: entities.Id, body: entities.Body, metadata: *Metadata) !void {
        assert(metadata.alive);
        errdefer self.deps.storage.fail();
        try self.deps.inventories.retire(slot(body));
        if (self.items.slotOf(entity)) |gone| self.deps.entities.stir(&.{gone});
        // It leaves its section at once, as vanilla's does: no lookup finds it.
        self.places.remove(entity);
        if (self.items.slotOf(entity)) |gone| self.items.ref(gone).field("body").removed = true;
        metadata.alive = false;
        metadata.revision += 1;
        try self.writeQuietly(entity, metadata.*);
    }

    /// Lets go of a gone item, once no client knows of it.
    pub fn forget(self: *ItemEntities, entity: entities.Id) !void {
        const at = self.items.slotOf(entity) orelse return error.UnknownItemEntity;
        self.changes.remove(at);
        self.moved.remove(at);
        self.dirty_slots.remove(at);
        assert(!self.items.group(at, "item").metadata.alive);
        var writer: Kept.Writer = .init(self.table);
        try writer.forget(entity, self.deps.entities.stored(at));
        try writer.flush();
        self.items.leave(self.deps.entities, at);
    }

    /// A column's items go from memory, written to the store first, standing for no still ticks:
    /// nothing ticks them out of memory.
    fn unloadColumn(self: *ItemEntities, column: Column, stacks: enum { leave, stay }) !void {
        var writer: Kept.Writer = .init(self.table);
        // Copied, as each leaving changes the column.
        var leaving_count: usize = 0;
        var walk = self.places.space.entries(column, kinds);
        while (walk.next()) |entry| {
            self.scratch[leaving_count] = entry.id;
            leaving_count += 1;
        }
        for (self.scratch[0..leaving_count]) |entity| {
            const body = (try self.deps.entities.getById(entity)).?;
            const at = self.items.slotOf(entity).?;
            self.changes.remove(at);
            self.moved.remove(at);
            if (entities.verify) try self.verifyStood(entity, at, body);
            self.dirty_slots.remove(at);
            try self.save(&writer, at, body, false);
            if (stacks == .leave) try self.deps.inventories.leave(body.uuid);
            self.items.leave(self.deps.entities, at);
            self.places.remove(entity);
        }
        try writer.flush();
    }

    /// As on a restart, for benches to hold the records to: checkpointed, every item of the columns
    /// held written as it leaves memory and let go, and the columns loaded again from the store.
    pub fn restart(self: *ItemEntities) !void {
        try self.checkpoint();
        self.restart_columns.reset();
        for (0..self.places.space.columnCount()) |at| _ = try self.restart_columns.append(self.places.space.columnAt(at).column);
        const held = self.restart_columns.len;
        // By column, as a run brings them in, however the columns came to be held: an item's id,
        // and with it its tick of four, goes by the order it is read back in.
        const Sort = struct {
            values: *entities.Array(Column),
            pub fn lessThan(sort: @This(), a: usize, b: usize) bool {
                const left = sort.values.at(a).*;
                const right = sort.values.at(b).*;
                if (left.world != right.world) return left.world < right.world;
                if (left.x != right.x) return left.x < right.x;
                return left.z < right.z;
            }
            pub fn swap(sort: @This(), a: usize, b: usize) void {
                std.mem.swap(Column, sort.values.at(a), sort.values.at(b));
            }
        };
        std.sort.pdqContext(0, held, Sort{ .values = &self.restart_columns });
        for (0..held) |at| try self.unloadColumn(self.restart_columns.at(at).*, .stay);
        // Read back a run at a time, as columns coming into memory are.
        const run = &self.restart_run;
        var start: usize = 0;
        while (start < held) {
            const taken = @min(run.len, held - start);
            for (run[0..taken], start..) |*column, at| column.* = self.restart_columns.at(at).*;
            try Kept.loadAgain(self.table, run[0..taken], ItemEntities, self, loadColumn);
            start += taken;
        }
    }

    fn loadColumns(self: *ItemEntities, columns: []const Column) anyerror!void {
        try Kept.load(self.rows_here, columns, ItemEntities, self, loadColumn);
    }

    fn unloadColumns(self: *ItemEntities, columns: []const Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column, .leave);
    }

    fn loadColumn(self: *ItemEntities, column: Column, reader: *Kept.Reader) anyerror!void {
        while (try reader.next()) |found| {
            // Still in memory, moved to another column since it was saved: its rows were left behind.
            if (self.items.contains(found.id)) continue;
            const decoded = try entities.decode(found.record.rest[0..entities.identity_bytes], found.record.motion[0..entities.durable.Motion.bytes]);
            if (decoded.kind != kind) return error.Corrupt;
            var body = decoded.body;
            var metadata = try metadataOf(found.record);
            const stillness = try stillnessOf(found.record);
            // Its rows stood for the still ticks it lay through since they were written.
            stillFor(&body, &metadata, stillness, try Kept.stillTicks(found.record, &self.deps.entities.store_runs, self.deps.entities.now()));
            const at = try self.items.enter(self.deps.entities, found.id, shape, .{ .body = body, .item = .{ .metadata = metadata, .dirty = false, .rest = stillness.rest } });
            self.deps.entities.stored(at).* = Kept.said(found.record, column);
            self.changes.insert(at);
        }
    }

    /// Its rows as last written, taken through the still ticks they stand for as a fresh start
    /// takes them, held to the item as it is: nothing changed it since they were written but
    /// its still ticks, or they would have been written again.
    fn verifyStood(self: *ItemEntities, entity: entities.Id, at: u32, body: entities.Body) !void {
        const item = self.items.group(at, "item");
        if (item.dirty) return;
        var kept: Kept.Record = undefined;
        if (!try Kept.fetch(self.table, entity, self.deps.entities.stored(at).*, &kept)) return;
        var stood = (try entities.decode(kept.rest[0..entities.identity_bytes], kept.motion[0..entities.durable.Motion.bytes])).body;
        var metadata = try metadataOf(&kept);
        const stillness = try stillnessOf(&kept);
        stillFor(&stood, &metadata, stillness, try Kept.stillTicks(&kept, &self.deps.entities.store_runs, self.deps.entities.now()));
        const expected = record(stood, metadata, stillness, null);
        const actual = record(body, item.metadata, stillness, null);
        if (!std.mem.eql(u8, &expected.motion, &actual.motion) or !std.mem.eql(u8, &expected.rest, &actual.rest))
            std.debug.panic("item {d}'s rows taken through their still ticks part from it: {any} {any}, it is {any} {any}", .{ entity, stood, metadata, body, item.metadata });
    }

    /// An item's rows under the column it is in, and its stack along with them.
    fn save(self: *ItemEntities, writer: *Kept.Writer, at: u32, body: entities.Body, running: bool) !void {
        const stored = self.deps.entities.stored(at);
        if (stored.movedTo(columnOf(body))) try self.deps.inventories.place(body.uuid, columnOf(body));
        try writer.save(self.deps.entities.directory.entry(at).id, stored, columnOf(body), &self.recordAt(at, body, running));
    }

    /// The rows of the item in a slot as they would be written now: standing for its still
    /// ticks from now on where it takes its turns, for none where it does not.
    fn recordAt(self: *const ItemEntities, at: u32, body: entities.Body, running: bool) Kept.Record {
        const item = self.items.group(at, "item");
        return record(body, item.metadata, .{ .given = self.givenIdAt(at), .rest = item.rest }, if (running) self.deps.entities.now() else null);
    }

    /// Writes the items changed since the last checkpoint, and only those: the rest are not looked
    /// at.
    pub fn checkpoint(self: *ItemEntities) !void {
        var writer: Kept.Writer = .init(self.table);
        for (self.dirty_slots.values()) |index| {
            const at: u32 = @intCast(index);
            const entity = self.deps.entities.directory.entry(at).id;
            const item = self.items.group(at, "item");
            if (!item.metadata.alive) {
                // Gone but not yet forgotten: its rows go now, and nothing comes back.
                try writer.forget(entity, self.deps.entities.stored(at));
                continue;
            }
            if (!item.dirty) continue;
            const body = (self.deps.entities.body(at) orelse return error.Corrupt).*;
            try self.save(&writer, at, body, self.deps.entities.runs(at));
            item.dirty = false;
        }
        try writer.flush();
        // Written: none is changed since. A failed write leaves them for the next.
        self.dirty_slots.clear();
    }

    pub fn slot(body: entities.Body) inventories.Slot {
        return .{ .owner = body.uuid, .index = 0 };
    }

    /// The item an inventory owner is, when it is one: items own their slot by their uuid.
    pub fn entityOf(owner: u128) ?entities.Id {
        const prefix: u128 = 0x4c524954454d40008000000000000000;
        if (owner & ~@as(u128, std.math.maxInt(u63)) != prefix) return null;
        const entity: entities.Id = @truncate(owner & std.math.maxInt(u63));
        return if (entity == 0) null else entity;
    }

    /// The id clients know an item in memory by.
    pub fn networkId(self: *const ItemEntities, entity: entities.Id) i32 {
        return self.deps.entities.networkOf(entity).?;
    }

    /// The id it was given, the wire's: what vanilla's getId gives.
    pub fn givenId(self: *const ItemEntities, entity: entities.Id) u32 {
        return @intCast(self.networkId(entity));
    }

    /// As `givenId`, for the item in a slot: the slot decides it.
    pub fn givenIdAt(_: *const ItemEntities, at: u32) u32 {
        return @intCast(entities.Entities.networkOfSlot(at));
    }
};

fn decode(bytes: []const u8) !ItemEntities.Metadata {
    if (bytes.len != ItemEntities.Metadata.encoded_size or bytes[0] != 4) return error.Corrupt;
    // No block under it is only for one on the ground.
    if (bytes[13] > 3 or bytes[13] == 2 or bytes[14] > 1 or bytes[39] > 1) return error.Corrupt;
    if (bytes[60] > @backingInt(ItemEntities.Stuck.powder_snow)) return error.Corrupt;
    var value: ItemEntities.Metadata = .{
        .ticks = std.mem.readInt(u32, bytes[1..5], .little),
        .age = std.mem.readInt(i32, bytes[5..9], .little),
        .pickup_delay = std.mem.readInt(u16, bytes[9..11], .little),
        .health = std.mem.readInt(i16, bytes[11..13], .little),
        .on_ground = bytes[13] & 1 != 0,
        .on_ground_no_blocks = bytes[13] & 2 != 0,
        .owner = if (bytes[14] == 0) null else std.mem.readInt(u128, bytes[15..31], .little),
        .revision = std.mem.readInt(u64, bytes[31..39], .little),
        .alive = bytes[39] == 1,
        .collector = std.mem.readInt(i32, bytes[40..44], .little),
        .collected = std.mem.readInt(u16, bytes[44..46], .little),
        .collection = std.mem.readInt(u64, bytes[46..54], .little),
        .fire_ticks = std.mem.readInt(i32, bytes[54..58], .little),
        .ticks_frozen = std.mem.readInt(i16, bytes[58..60], .little),
        .stuck = @fromBackingInt(@intCast(bytes[60])),
    };
    if (bytes[61] > 1) return error.Corrupt;
    if (bytes[61] == 1) value.supporting = .{ std.mem.readInt(i32, bytes[62..66], .little), std.mem.readInt(i32, bytes[66..70], .little), std.mem.readInt(i32, bytes[70..74], .little) };
    if (value.pickup_delay > 32767 or value.revision == 0) return error.Corrupt;
    return value;
}

test "an item standing still for many ticks at once is where its ticks one by one take it" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for (0..200) |trial| {
        const scale = std.math.pow(f64, 10, -@as(f64, @floatFromInt(random.uintLessThan(u32, 320))));
        var body: entities.Body = .{ .uuid = 1, .world = 0, .position = .{ 0.5, 65, 0.5 }, .velocity = .{ (random.float(f64) - 0.5) * scale, if (trial % 3 == 0) -0.04 else 0, (random.float(f64) - 0.5) * scale } };
        if (trial % 7 == 0) body.velocity = .{ 0, -0.0, 0 };
        const delays = [_]u16{ 0, 1, 3, 10, 40, 32767 };
        var metadata: ItemEntities.Metadata = .{ .ticks = random.int(u32), .age = if (trial % 11 == 0) -32768 else @intCast(random.uintLessThan(u32, 100)), .pickup_delay = delays[trial % delays.len] };
        const stillness: ItemEntities.Stillness = .{ .given = 1 + random.uintLessThan(u32, 1000), .rest = .{ .speed = 0.6, .friction = if (trial % 2 == 0) 0.98 else 0.989 } };
        const ticks = random.uintLessThan(u64, ItemEntities.lifetime + 1);
        var stepped = body;
        var stepped_metadata = metadata;
        for (0..ticks) |_| ItemEntities.still(&stepped, &stepped_metadata, stillness);
        ItemEntities.stillFor(&body, &metadata, stillness, ticks);
        try std.testing.expectEqual(@as([3]u64, @bitCast(stepped.velocity)), @as([3]u64, @bitCast(body.velocity)));
        try std.testing.expectEqualDeep(stepped_metadata, metadata);
        try std.testing.expectEqualDeep(stepped, body);
    }
}
