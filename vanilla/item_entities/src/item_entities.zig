//! Dropped items: each one's state beside its body, in memory for the columns near players,
//! and in the store, under its column, for the rest. Reads go by id and give copies, so what
//! one item's tick does to others never leaves it holding a stale pointer.

const game_data = @import("game_data");
const metrics = @import("metrics");
const std = @import("std");
const worlds = @import("worlds");
const lightning_rod = @import("lightning_rod");
const entities = @import("entities");
const inventories = @import("inventories");
const records = @import("records");
const chunks = @import("chunks");
const Items = @import("vanilla_items").items.Items;
const item_physics = @import("item_physics.zig");
const item_state = @import("item.zig");
const item_merging = @import("item_merging.zig");
const Ground = item_physics.ItemPhysics.Ground;

const assert = std.debug.assert;

pub const ItemEntities = struct {
    pub const id = "minecraft:item_entities";

    pub const Configuration = struct {
        /// Whether resting items sleep. Off, every one ticks every tick, which sleeping must
        /// match.
        sleep: bool = true,
        /// Columns holding items beyond those the loaded domain brings in, as for items made where no
        /// player loads the world. The loaded domain's own come from the players' configuration.
        held_columns: usize = 1024,
    };

    pub const Column = entities.Column;
    pub const kind = game_data.registry.entityId("minecraft:item").?;
    /// ItemEntity's size, 0.25 by 0.25.
    pub const shape: entities.Shape = .{ .kind = kind, .half_width = 0.125, .height = 0.25 };
    /// What lookups of items are after, among every kind in the space.
    pub const kinds: entities.Kinds = .of(&.{kind});

    pub fn columnOf(body: entities.State) Column {
        return entities.space.columnOf(body.world, body.position);
    }

    fn sectionOf(body: entities.State) i32 {
        return entities.space.coordinate(body.position[1]);
    }

    /// What the ticks of a sleeping item do to it, from how it was when it fell asleep: on the
    /// ground, still, with nothing around to change it. Its state stays as it was until someone
    /// reads it, which first brings it up to date.
    pub const Sleep = struct {
        /// Whether it sleeps; awake, it is only behind until next read.
        asleep: bool = true,
        /// A block edit near it asked it to wake on the next tick.
        asked: bool = false,
        /// The last tick its state is as of.
        since: u64 = 0,
        /// The last tick it ticks through: past it, it stopped ticking, as an item no player
        /// is near does.
        until: u64 = std.math.maxInt(u64),
        /// Its tick count and age when its state was last brought up to date, for knowing when
        /// it must wake without reading it.
        ticks: u32 = 0,
        age: i32 = 0,
        /// Whether its merge checks could merge it with anything: not while its stack is full, it
        /// cannot be picked up, or its age stands. None of that changes while it sleeps, as
        /// whatever changes its stack or its state wakes it. A mergeable sleeper looks once as it
        /// falls asleep, and again only when an item comes into its merge box: see `arrived`.
        mergeable: bool = true,
        /// The block it rests on slows and steadies it: Entity.getBlockSpeedFactor and the
        /// friction ItemEntity.tick applies, both as the doubles they become.
        speed: f64 = 1,
        friction: f64 = 1,
        /// Its place in the tick order, which says whether the tick under way has reached it.
        sequence: u64 = 0,
        /// The section it rests in, for block edits to find it by.
        section: chunks.Section,
        /// Where it rests, for its merge checks to look around without waking it.
        position: [3]f64,
        /// The tick it is next met at its turn, to look again, or none.
        due: u64 = 0,
    };

    /// How far the item tick has gone, as it goes over the tick order.
    pub const Clock = struct {
        /// The tick under way, or done when not running.
        tick: u64 = 0,
        running: bool = false,
        /// The place of the last item ticked this tick, none yet at zero.
        last: u64 = 0,

        /// The last tick the item at a place in the tick order has had.
        pub fn through(self: Clock, sequence: u64) u64 {
            if (!self.running) return self.tick;
            if (sequence <= self.last) return self.tick;
            return self.tick - 1;
        }
    };

    pub const Dependencies = struct {
        record_workspaces: *records.Workspaces,
        metrics: *metrics.Registry,
        entities: *entities.Entities,
        inventories: *inventories.Inventories,
        items: *Items,
        worlds: *worlds.Worlds,
        storage: lightning_rod.storage.Space,
    };

    pub const Metadata = struct {
        pub const encoded_size = 74;
        /// Before items kept the block they stand on.
        const encoded_size_3 = 61;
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

    /// An item in memory: its state, and where its record in the store lies, which a move to
    /// another column leaves behind until the next save.
    pub const Item = struct {
        metadata: Metadata,
        stored: ?Column = null,
        dirty: bool = true,
        /// While its state is behind its ticks: how to bring it up to date. Its schedule is the
        /// space's rest; this is only what its replay needs.
        sleep: ?Sleep = null,
    };

    /// An item as it is: its body and its state, both copies.
    pub const View = struct { body: entities.State, metadata: Metadata };

    /// Told as an item leaves memory, for those who keep anything of it.
    pub const Leaving = struct {
        context: *anyopaque,
        function: *const fn (*anyopaque, entities.Id) void,
    };

    deps: Dependencies,
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Every item near players, gone ones not yet forgotten included.
    items: entities.BodyTable(Item),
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
    residency: entities.Residency,
    /// The items asleep, their ids side by side: what walks over sleepers each tick reads.
    asleep_ids: entities.IdSet,
    /// Room for the slots of sleepers due at once, which the space's wheel gives.
    due_slots: []u32,
    /// Room to copy ids into, for passes that change what they pass over.
    scratch: []entities.Id,
    /// The items a sleeper's merge check meets.
    merge_nearby: []entities.space.Entry,
    clock: Clock = .{},
    sleep: bool,
    limits: [limit_slots]Limit = @splat(.{}),
    /// The store: each item kept under its column.
    table: records.Table,
    /// Items read, for measuring what each system looks at.
    reads: u64 = 0,
    leaving: ?Leaving = null,
    /// The runs before this one, oldest first, and the tick this one began at.
    sessions: std.ArrayListUnmanaged(Session) = .empty,
    session_start: u64 = 0,
    /// Room for the columns held, for a restart to load again.
    restart_columns: []Column,

    const record_prefix = 0x30;
    /// Each run of the server's span of the items' clock, kept under the tick it began at with the tick of
    /// its last checkpoint: how far a sleeper saved in it slept.
    const session_prefix = 0x31;
    pub const record_bytes = entities.encoded_bytes + Metadata.encoded_size;
    /// A sleeper's record is longer: its state as of falling asleep, then how it replays.
    const stored_bytes = record_bytes + Tail.encoded_size;

    /// How a sleeper's record comes to the state it was saved in: rested from `since` to `until`,
    /// or to the end of the run it slept in, on its block, with the id it had then. A sleeper
    /// sleeping on is not written again: only its base or its bound changing makes it dirty.
    const Tail = struct {
        since: u64,
        until: u64,
        speed: f64,
        friction: f64,
        given: u32,

        const encoded_size = 36;

        fn encode(self: Tail, output: *[encoded_size]u8) void {
            std.mem.writeInt(u64, output[0..8], self.since, .little);
            std.mem.writeInt(u64, output[8..16], self.until, .little);
            std.mem.writeInt(u64, output[16..24], @bitCast(self.speed), .little);
            std.mem.writeInt(u64, output[24..32], @bitCast(self.friction), .little);
            std.mem.writeInt(u32, output[32..36], self.given, .little);
        }

        fn decode(bytes: *const [encoded_size]u8) Tail {
            return .{
                .since = std.mem.readInt(u64, bytes[0..8], .little),
                .until = std.mem.readInt(u64, bytes[8..16], .little),
                .speed = @bitCast(std.mem.readInt(u64, bytes[16..24], .little)),
                .friction = @bitCast(std.mem.readInt(u64, bytes[24..32], .little)),
                .given = std.mem.readInt(u32, bytes[32..36], .little),
            };
        }
    };

    /// A run's span of the clock: the ticks after `start` through `end`, its last checkpoint's.
    const Session = struct { start: u64, end: u64 };

    /// An item as the store keeps it, for tools that write worlds: its key under its column,
    /// and its body and state.
    pub fn storeRecord(entity: entities.Id, body: entities.State, metadata: Metadata, value: *[record_bytes]u8) entities.durable.Key {
        entities.encode(body, value[0..entities.encoded_bytes]);
        metadata.encode(value[entities.encoded_bytes..]);
        return entities.durable.key(record_prefix, columnOf(body), entity);
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*ItemEntities {
        const self = try allocate(allocator, io, config, deps);
        try self.refuseOldRecords();
        try self.recover(true);
        return self;
    }

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*ItemEntities {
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
            .items = try .init(allocator, deps.entities, kinds),
            .asleep_ids = try .init(allocator, &deps.entities.pool, bound),
            .due_slots = try allocator.alloc(u32, bound),
            .scratch = try allocator.alloc(entities.Id, bound),
            .merge_nearby = try allocator.alloc(entities.space.Entry, 1024),
            .restart_columns = try allocator.alloc(Column, deps.entities.resident_columns + config.held_columns),
            .places = &deps.entities.places,
            .residency = try .init(allocator, "items", deps.entities.resident_columns + config.held_columns),
            .sleep = config.sleep,
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
        };
        try deps.entities.declare(.{ .kinds = kinds, .sleeps = true, .tracking_range = 6 * 16 });
        try self.places.watchStopping(kinds, .{ .context = self, .function = stoppedTicking });
        try deps.entities.addColumnHolder(.init(ItemEntities, self, columnLoaded, columnUnloaded));
        try self.items.register();
        return self;
    }

    /// Items kept before they were kept by column are refused, not converted: a world from
    /// before must lose its items to start.
    fn refuseOldRecords(self: *ItemEntities) !void {
        var after: [1]u8 = .{0};
        var cursor: records.ScanCursor = .{ .after = &after, .after_len = 0, .before = &.{record_prefix} };
        var key: [32]u8 = undefined;
        var found: [1]records.ScanKey = .{.{ .key = &key }};
        const result = try self.table.scanKeys(&cursor, &found);
        if (result.count > 0) return error.OldItemRecords;
    }

    /// An item stopped ticking: a sleeper stops where its last tick left it.
    fn stoppedTicking(context: *anyopaque, entity: entities.Id) void {
        const self: *ItemEntities = @ptrCast(@alignCast(context));
        if (self.sleepOf(entity)) |sleep| {
            if (sleep.asleep) {
                _ = self.places.space.unrest(self.deps.entities.directory.slotOf(entity).?);
                self.asleep_ids.remove(entity);
            }
            sleep.asleep = false;
            sleep.until = @min(sleep.until, self.clock.tick);
            // Its record must say where it stopped.
            self.markDirty(self.deps.entities.directory.slotOf(entity).?);
        }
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
        for (stacks[0..requests.len], limits[0..requests.len]) |stack, limit| self.limits[std.hash.Wyhash.hash(0, &stack.item) % limit_slots] = .{ .item = stack.item, .maximum = limit };
        errdefer self.deps.storage.fail();
        var edits: [128]inventories.Edit = undefined;
        const first = self.deps.entities.next_id;
        for (requests, 0..) |request, index| {
            const entity = first + index;
            const body: entities.State = .{ .uuid = @as(u128, 0x4c524954454d40008000000000000000) | entity, .kind = kind, .world = request.world, .position = request.position, .velocity = request.velocity };
            edits[index] = .{ .slot = slot(body), .revision = 0, .stack = request.stack };
        }
        const stored = try self.deps.inventories.editMany(edits[0..requests.len]);
        if (!stored) return error.Corrupt;
        for (requests, output, 0..) |request, *entity, index| {
            const body: entities.State = .{ .uuid = @as(u128, 0x4c524954454d40008000000000000000) | (first + index), .kind = kind, .world = request.world, .position = request.position, .velocity = request.velocity };
            if (!entities.valid(body)) return error.InvalidEntity;
            entity.* = try self.deps.entities.reserveIds(1);
            assert(entity.* == first + index);
            // Made in a ticking chunk, it ticks from the next tick on.
            try self.items.add(entity.*, body, .{ .metadata = request.metadata }, shape);
            self.markDirty(self.items.slotOf(entity.*).?);
            try self.residency.hold(entities.space.columnOf(request.world, request.position));
            self.changes.insert(self.items.slotOf(entity.*).?);
            try self.arrived(entity.*, request.world, request.position, request.metadata);
        }
    }

    /// Stack limits by item, as merging asks again and again: a limit follows from the item's
    /// definition alone, so a remembered one is never wrong, and one forgotten is read again.
    const Limit = struct { item: inventories.ItemId = @splat(0), maximum: u16 = 0 };
    const limit_slots = 256;

    pub fn stackLimit(self: *ItemEntities, stack: inventories.Stack) !u16 {
        const slot_index = std.hash.Wyhash.hash(0, &stack.item) % limit_slots;
        const known = &self.limits[slot_index];
        if (known.maximum != 0 and std.mem.eql(u8, &known.item, &stack.item)) return known.maximum;
        const maximum = try self.deps.items.stackLimit(stack);
        assert(maximum > 0);
        known.* = .{ .item = stack.item, .maximum = maximum };
        return maximum;
    }

    /// Whether an item's stack is full, as merging passes over one that is.
    pub fn fullStack(self: *ItemEntities, body: entities.State) !bool {
        const held = (try self.deps.inventories.get(slot(body))).stack orelse return error.Corrupt;
        return held.count >= try self.stackLimit(held);
    }

    pub fn count(self: *const ItemEntities) usize {
        return self.items.count();
    }

    pub const Row = struct { id: entities.Id, metadata: Metadata };

    /// Every item near players and its state as last written, gone ones not yet forgotten
    /// included, in id order, for tests and tools to look over. Good until an item comes or
    /// goes.
    pub fn rows(self: *ItemEntities) Rows {
        return .{ .owner = self, .ids = self.items.ids(self.scratch) };
    }

    pub const Rows = struct {
        owner: *ItemEntities,
        ids: []const entities.Id,
        at: usize = 0,

        pub fn next(self: *Rows) !?Row {
            if (self.at == self.ids.len) return null;
            defer self.at += 1;
            const entity = self.ids[self.at];
            return .{ .id = entity, .metadata = (try self.owner.items.getById(entity)).?.metadata };
        }
    };

    /// An item near players as it is now, a sleeper first brought up to the tick it has had.
    pub fn read(self: *ItemEntities, entity: entities.Id) !?View {
        // Found by its id once: the rest by its slot.
        return try self.readAt(self.items.slotOf(entity) orelse return null);
    }

    /// As `read`, for an item whose slot is known, as an entry of the space gives it.
    pub fn readAt(self: *ItemEntities, at: u32) !View {
        self.reads += 1;
        try self.catchUpAt(at);
        const item = self.items.ptr(at).*;
        const body = self.deps.entities.body(at) orelse return .{ .body = undefined, .metadata = item.metadata };
        return .{ .body = body.*, .metadata = item.metadata };
    }

    pub fn get(self: *ItemEntities, entity: entities.Id) !Metadata {
        const view = (try self.read(entity)) orelse return error.UnknownItemEntity;
        return view.metadata;
    }

    /// Writes an item's state. A write by anyone but catching up changes a sleeping item: it
    /// wakes. What changed decides what replication hears.
    pub fn put(self: *ItemEntities, entity: entities.Id, metadata: Metadata) !void {
        return self.putAt(entity, self.items.slotOf(entity) orelse return error.UnknownItemEntity, metadata);
    }

    /// As `put`, for an item whose slot is known.
    pub fn putAt(self: *ItemEntities, entity: entities.Id, at: u32, metadata: Metadata) !void {
        try self.catchUpAt(at);
        const before = self.items.ptr(at).metadata;
        if (self.sleepAt(at)) |sleep| if (sleep.asleep) try self.wake(entity, std.math.maxInt(u64));
        self.writeAt(at, metadata);
        // Made mergeable where it lies, it is new to the merge checks near it, as one come there.
        if (!canMerge(before) and canMerge(metadata)) if (self.deps.entities.body(at)) |body| try self.arrived(entity, body.world, body.position, metadata);
    }

    fn writeQuietly(self: *ItemEntities, entity: entities.Id, metadata: Metadata) !void {
        self.writeAt(self.items.slotOf(entity) orelse return error.UnknownItemEntity, metadata);
    }

    /// An item's record no longer holds it: the next checkpoint writes it.
    fn markDirty(self: *ItemEntities, at: u32) void {
        self.items.ptr(at).dirty = true;
        self.dirty_slots.insert(at);
    }

    /// Its state written where it is kept.
    fn writeAt(self: *ItemEntities, at: u32, metadata: Metadata) void {
        const item = self.items.ptr(at);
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
        item.metadata = metadata;
        self.markDirty(at);
    }

    /// Brings an item's state up to the tick it has had, if it slept behind.
    fn catchUp(self: *ItemEntities, entity: entities.Id) !void {
        return self.catchUpAt(self.items.slotOf(entity) orelse return);
    }

    /// As `catchUp`, for an item whose slot is known.
    fn catchUpAt(self: *ItemEntities, at: u32) !void {
        const sleep = self.sleepAt(at) orelse return;
        const target = @min(self.clock.through(sleep.sequence), sleep.until);
        if (target != sleep.since) {
            const item = self.items.ptr(at);
            const body = self.deps.entities.body(at) orelse return error.Corrupt;
            restFor(body, &item.metadata, self.givenIdAt(at), sleep.speed, sleep.friction, target - sleep.since);
            self.markDirty(at);
            sleep.since = target;
            sleep.ticks = item.metadata.ticks;
            sleep.age = item.metadata.age;
        }
        // Up to date and awake, it ticks for itself from here.
        if (!sleep.asleep) self.forgetSleep(at);
    }

    /// `ticks` ticks of a resting item, as `rest` goes each. Only its velocity changes, by its
    /// tick count's phase of four, so once its slide is gone it comes back to the same bits every
    /// four ticks: whole rounds of four past that are counted, not gone through.
    pub fn restFor(body: *entities.State, metadata: *Metadata, given: u32, speed: f64, friction: f64, ticks: u64) void {
        var left = ticks;
        while (left >= 8) {
            const start = body.velocity;
            const revision = metadata.revision;
            for (0..4) |_| rest(body, metadata, given, speed, friction);
            left -= 4;
            if (!std.mem.eql(u8, std.mem.asBytes(&start), std.mem.asBytes(&body.velocity))) continue;
            const rounds = left / 4;
            const skipped = rounds * 4;
            metadata.ticks +%= @truncate(skipped);
            if (metadata.pickup_delay != 32767) metadata.pickup_delay -|= @intCast(@min(skipped, metadata.pickup_delay));
            metadata.revision += (metadata.revision - revision) * rounds;
            if (metadata.alive and metadata.age != -32768) metadata.age += @intCast(skipped);
            left -= skipped;
        }
        for (0..left) |_| rest(body, metadata, given, speed, friction);
    }

    /// One tick of a resting item, as ItemTick and ItemPhysics.advance go with nothing to move
    /// it: its fall builds and stops, its slide wears off on its move ticks, and it ages.
    pub fn rest(body: *entities.State, metadata: *Metadata, given: u32, speed: f64, friction: f64) void {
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
        if (metadata.alive and metadata.age != -32768) metadata.age += 1;
    }

    /// Every item in memory as it stands, sleepers as their ticks would have left them, read
    /// without writing anything, for a test to hold sleeping to nothing.
    /// In id order, each with the state's encoding as it was kept before, so digests compare
    /// across that change.
    pub fn digest(self: *ItemEntities) !u64 {
        const listed = self.rows();
        var hasher = std.hash.Wyhash.init(0);
        for (listed.ids) |entity| {
            var metadata = (try self.items.getById(entity)).?.metadata;
            var body = try self.deps.entities.getById(entity) orelse continue;
            if (self.sleepOf(entity)) |sleep| {
                restFor(&body, &metadata, self.givenId(entity), sleep.speed, sleep.friction, @min(self.clock.through(sleep.sequence), sleep.until) - sleep.since);
            }
            var encoded: [Metadata.encoded_size]u8 = undefined;
            metadata.encode(&encoded);
            encoded[0] = 2;
            hasher.update(std.mem.asBytes(&entity));
            hasher.update(&encoded);
            inline for (@typeInfo(entities.State).@"struct".field_names) |name| hasher.update(std.mem.asBytes(&@field(body, name)));
        }
        return hasher.final();
    }

    /// How many items sleep.
    pub fn asleepCount(self: *const ItemEntities) usize {
        return self.asleep_ids.count();
    }

    /// The sleep of the item in a slot, while its state is behind.
    fn sleepAt(self: *const ItemEntities, at: u32) ?*Sleep {
        const item = self.items.ptr(at);
        return if (item.sleep) |*sleep| sleep else null;
    }

    fn sleepOf(self: *const ItemEntities, entity: entities.Id) ?*Sleep {
        return self.sleepAt(self.items.slotOf(entity) orelse return null);
    }

    /// Up to date, or gone: nothing of a sleep is left.
    fn forgetSleep(self: *ItemEntities, at: u32) void {
        // A record kept of it asleep replays a sleep it no longer has.
        self.markDirty(at);
        self.items.ptr(at).sleep = null;
        self.asleep_ids.remove(self.deps.entities.directory.entry(at).id);
    }

    pub fn asleep(self: *const ItemEntities, entity: entities.Id) ?Sleep {
        const sleep = self.sleepOf(entity) orelse return null;
        return if (sleep.asleep) sleep.* else null;
    }

    /// As `asleep`, for the item in a slot.
    pub fn asleepAt(self: *const ItemEntities, at: u32) ?Sleep {
        const sleep = self.sleepAt(at) orelse return null;
        return if (sleep.asleep) sleep.* else null;
    }

    /// Lets an item sleep from the end of the tick it just had: it leaves the awake order and
    /// looks again when due to merge or to despawn.
    pub fn lull(self: *ItemEntities, entity: entities.Id, sequence: u64, body: entities.State, metadata: Metadata, speed: f64, friction: f64) !void {
        const at = self.items.slotOf(entity).?;
        assert(self.sleepAt(at) == null);
        const section: chunks.Section = .{ .world = body.world, .x = columnOf(body).x, .y = sectionOf(body), .z = columnOf(body).z };
        const held = (try self.deps.inventories.get(slot(body))).stack orelse return error.Corrupt;
        const mergeable = metadata.pickup_delay != 32767 and metadata.age != -32768 and held.count < try self.stackLimit(held);
        self.items.ptr(at).sleep = .{ .since = self.clock.tick, .ticks = metadata.ticks, .age = metadata.age, .mergeable = mergeable, .speed = speed, .friction = friction, .sequence = sequence, .section = section, .position = body.position };
        self.markDirty(at);
        self.asleep_ids.insert(entity);
        self.places.order.sleep(entity);
        // Awake, it heard of no arrivals: it looks once more, at its next merge check.
        try self.schedule(entity, metadata.ticks, metadata.age, true);
    }

    /// The next tick a sleeper must be met at its turn: its despawn, or before it its next merge
    /// check when it is to `look`.
    fn schedule(self: *ItemEntities, entity: entities.Id, ticks: u32, age: i32, look: bool) !void {
        const to_merge: u64 = if (look and self.sleepOf(entity).?.mergeable) 40 - @as(u64, ticks % 40) else std.math.maxInt(u64);
        // An age of -32768 stands, and never despawns.
        const to_despawn: u64 = if (age == -32768) std.math.maxInt(u64) else @intCast(@max(1, 6000 - @as(i64, age)));
        const slot_of = self.deps.entities.directory.slotOf(entity).?;
        // Nothing to look again for rests for good: only what wakes it ends that, and finds it
        // resting.
        const due_tick = if (@min(to_merge, to_despawn) == std.math.maxInt(u64)) std.math.maxInt(u64) else self.clock.tick + @min(to_merge, to_despawn);
        self.sleepOf(entity).?.due = due_tick;
        // The space's wheel meets it then, as every kind's sleepers are met.
        try self.places.space.rest(slot_of, self.clock.tick, due_tick);
    }

    /// Before a tick's pass: sleepers due this tick are met at their turn, to look again. What
    /// they find near is what earlier turns this tick left there, so they look at their turn.
    pub fn wakeDue(self: *ItemEntities, tick: u64) !void {
        var found: usize = 0;
        try self.places.space.takeDue(tick, kinds, self.due_slots, &found);
        for (self.due_slots[0..found]) |due| try self.places.order.wakeSlot(due);
    }

    /// A sleeper met at its turn with nothing to do but what its replay does: back to sleep,
    /// due again only to despawn, unless something arrives near it.
    pub fn sleepOn(self: *ItemEntities, entity: entities.Id, tick: u64) !void {
        const sleep = self.sleepOf(entity).?;
        const elapsed: u32 = @intCast(tick - sleep.since);
        self.places.order.sleep(entity);
        try self.schedule(entity, sleep.ticks +% elapsed, if (sleep.age == -32768) sleep.age else sleep.age +% @as(i32, @intCast(elapsed)), false);
    }

    /// The change counts of the items of the columns within `reach` of a place, summed: counts
    /// only grow, so the same sum is the same items there. What other kinds do leaves it.
    pub fn revisionAround(self: *const ItemEntities, world: u32, position: [3]f64, reach: f64) u64 {
        return self.places.space.revisionAround(world, position, reach, kinds);
    }

    /// An item's stack changed where it lies, as a merge or a pickup leaving some changes it:
    /// pickups near it look again, and so do the merge checks of sleepers near it.
    pub fn restacked(self: *ItemEntities, entity: entities.Id) !void {
        const at = self.deps.entities.directory.slotOf(entity) orelse return;
        self.places.space.touch(at);
        const body = self.deps.entities.body(at) orelse return;
        try self.arrived(entity, body.world, body.position, self.items.ptr(at).metadata);
    }

    /// Whether a sleeper's merge check would merge it with anything: an item in its merge box,
    /// ItemEntity.mergeWithNeighbours' own grown by 0.5 sideways, that tryToMerge would take. A
    /// check finding none changes nothing, so the sleeper sleeps on. What decides it of the
    /// sleeper itself, its stack, its owner and whether it may merge at all, stands while it
    /// sleeps.
    pub fn sleeperCouldMerge(self: *ItemEntities, entity: entities.Id) !bool {
        const sleep = self.sleepOf(entity).?;
        return self.anyMergeable(entity, sleep.section.world, sleep.position);
    }

    /// An item came to a place, made, loaded, moved or restacked there. Only then can a
    /// sleeper's merge check find something new, so the mergeable sleepers in its merge box,
    /// which is theirs too as the boxes are alike, look again at their next merge check. Every
    /// other sleeper looked last at a check that found nothing, and would find nothing still.
    /// Whether merge checks can take an item, as far as its state says: ItemEntity.isMergable but
    /// for its stack being full.
    fn canMerge(metadata: Metadata) bool {
        return metadata.alive and metadata.pickup_delay != 32767 and metadata.age != -32768;
    }

    /// One that cannot merge, as ItemEntity.isMergable has it of one that cannot be picked up or
    /// whose age stands, is passed over by every merge check: it wakes none.
    fn arrived(self: *ItemEntities, entity: entities.Id, world: u32, position: [3]f64, metadata: Metadata) !void {
        if (!canMerge(metadata)) return;
        const Search = struct {
            items: *ItemEntities,
            entity: entities.Id,
            position: [3]f64,
            fn visit(search: *@This(), candidate: entities.space.Entry) anyerror!void {
                if (candidate.id == search.entity) return;
                const near = candidate.position;
                if (@abs(search.position[0] - near[0]) >= 0.75 or @abs(search.position[1] - near[1]) >= 0.25 or @abs(search.position[2] - near[2]) >= 0.75) return;
                const sleep = search.items.sleepAt(candidate.slot) orelse return;
                if (sleep.asleep and sleep.mergeable) try search.items.lookAtCheck(sleep, candidate.slot);
            }
        };
        var search: Search = .{ .items = self, .entity = entity, .position = position };
        // Each sleeper met is only due to look sooner, whichever is met first: no order is kept.
        try self.places.space.eachWithinAnyOrder(world, mergeBox(position), kinds, &search, Search.visit);
    }

    /// Has a sleeper met at its next merge check, where its tick count is a multiple of 40 at its
    /// turn: this tick if its turn is still to come, as the tick order's rewind meets it.
    fn lookAtCheck(self: *ItemEntities, sleep: *Sleep, at: u32) !void {
        const next = self.clock.through(sleep.sequence) + 1;
        const ticks = sleep.ticks +% @as(u32, @intCast(next - sleep.since));
        const check = next + (40 - ticks % 40) % 40;
        if (sleep.due <= check) return;
        sleep.due = check;
        if (self.clock.running and check == self.clock.tick) try self.places.order.wakeSlot(at) else try self.places.space.rest(at, self.clock.tick, check);
    }

    /// ItemEntity.mergeWithNeighbours' box about an item's feet, grown by 0.5 sideways: alike for
    /// any two items, so each is in the other's.
    fn mergeBox(position: [3]f64) entities.Feet {
        const reach: [3]f64 = .{ 0.75, 0.25, 0.75 };
        return .{ .low = .{ position[0] - reach[0], position[1] - reach[1], position[2] - reach[2] }, .high = .{ position[0] + reach[0], position[1] + reach[1], position[2] + reach[2] } };
    }

    fn anyMergeable(self: *ItemEntities, entity: entities.Id, world: u32, position: [3]f64) !bool {
        const at = self.items.slotOf(entity).?;
        const own = self.items.ptr(at).metadata;
        if (!own.alive) return false;
        const body = self.deps.entities.body(at) orelse return error.Corrupt;
        const stack = (try self.deps.inventories.get(slot(body.*))).stack orelse return error.Corrupt;
        const maximum = try self.stackLimit(stack);
        const Search = struct {
            items: *ItemEntities,
            entity: entities.Id,
            position: [3]f64,
            own: item_state.State,
            found: bool = false,
            fn visit(search: *@This(), candidate: entities.space.Entry) anyerror!bool {
                if (candidate.id == search.entity) return false;
                const near = candidate.position;
                if (@abs(search.position[0] - near[0]) >= 0.75 or @abs(search.position[1] - near[1]) >= 0.25 or @abs(search.position[2] - near[2]) >= 0.75) return false;
                const view = try search.items.readAt(candidate.slot);
                if (!view.metadata.alive) return false;
                const other = (try search.items.deps.inventories.get(slot(view.body))).stack orelse return error.Corrupt;
                // Another item takes another stack limit: it does not merge either way.
                if (!inventories.Stack.sameItem(search.own.stack, other)) return false;
                const state: item_state.State = .{ .stack = other, .maximum_stack = search.own.maximum_stack, .age = view.metadata.age, .pickup_delay = view.metadata.pickup_delay, .owner = view.metadata.owner };
                search.found = item_merging.wouldMerge(search.own, state);
                return search.found;
            }
        };
        var search: Search = .{ .items = self, .entity = entity, .position = position, .own = .{ .stack = stack, .maximum_stack = maximum, .age = own.age, .pickup_delay = own.pickup_delay, .owner = own.owner } };
        try self.places.space.eachWithin(world, mergeBox(position), kinds, self.merge_nearby, &search, Search.visit);
        return search.found;
    }

    /// Wakes a sleeping item, to tick from now on; its state comes up to date when next read.
    /// One that stops ticking stops at `until`.
    pub fn wake(self: *ItemEntities, entity: entities.Id, until: u64) !void {
        const sleep = self.sleepOf(entity).?;
        assert(sleep.asleep);
        _ = self.places.space.unrest(self.deps.entities.directory.slotOf(entity).?);
        sleep.asleep = false;
        sleep.asked = false;
        self.asleep_ids.remove(entity);
        sleep.until = until;
        self.markDirty(self.deps.entities.directory.slotOf(entity).?);
        try self.places.order.wake(entity);
    }

    /// Asks a sleeper to wake at its next turn, as a block edit near it does.
    pub fn ask(self: *ItemEntities, entity: entities.Id) !void {
        const sleep = self.sleepOf(entity) orelse return;
        if (!sleep.asleep) return;
        sleep.asked = true;
        try self.places.order.wake(entity);
    }

    /// Moves an item's body: its place follows, and replication hears of a new place.
    pub fn move(self: *ItemEntities, entity: entities.Id, before: entities.State, after: entities.State) !void {
        // Found once: the rest goes by its slot.
        return self.moveAt(entity, self.items.slotOf(entity) orelse return error.UnknownItemEntity, before, after);
    }

    /// As `move`, for an item whose slot is known.
    pub fn moveAt(self: *ItemEntities, entity: entities.Id, at: u32, before: entities.State, after: entities.State) !void {
        if (self.deps.worlds.get(after.world) == null) return error.UnknownWorld;
        (self.deps.entities.body(at) orelse return error.UnknownItemEntity).* = after;
        self.markDirty(at);
        if (before.world == after.world and std.meta.eql(before.position, after.position)) return;
        // Motion alone, as a resting item's every tick, comes to replication as a new revision.
        self.changes.insert(at);
        try self.places.move(at, after.world, after.position);
        try self.arrived(entity, after.world, after.position, self.items.ptr(at).metadata);
    }

    pub fn retire(self: *ItemEntities, entity: entities.Id, body: entities.State, metadata: *Metadata) !void {
        assert(metadata.alive);
        errdefer self.deps.storage.fail();
        try self.deps.inventories.retire(slot(body));
        // Gone, it neither sleeps nor needs catching up: whoever retired it read it first.
        if (self.items.slotOf(entity)) |at| self.forgetSleep(at);
        // Removed, it leaves its section at once, as vanilla's does: no lookup finds it.
        self.places.remove(entity);
        self.items.dropBodyById(entity);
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
        const item = try self.items.takeById(entity) orelse return error.UnknownItemEntity;
        assert(!item.metadata.alive);
        if (item.stored) |column| try self.table.putBatch(&.{.{ .key = &entities.durable.key(record_prefix, column, entity), .value = null }});
    }

    /// Keeps in memory the items of the columns near the centers, out to `radius`, and of the
    /// others named; the rest go to the store, and come back as they come near.
    pub fn refresh(self: *ItemEntities, centers: []const entities.residency.Center, radius: i32, also: anytype) !void {
        try self.residency.refresh(centers, radius, also, self, unloadColumn, loadColumn);
    }

    /// The loaded domain brought a column in: its items come back from the store.
    fn columnLoaded(self: *ItemEntities, column: entities.Column) anyerror!void {
        if (try self.residency.enter(column)) try self.loadColumn(column);
    }

    /// The loaded domain let a column go: its items go to the store.
    fn columnUnloaded(self: *ItemEntities, column: entities.Column) anyerror!void {
        if (!self.residency.holds(column)) return;
        try self.unloadColumn(column);
        _ = self.residency.leave(column);
    }

    fn unloadColumn(self: *ItemEntities, column: Column) anyerror!void {
        return self.dropColumn(column, true);
    }

    /// A column's items go from memory, written to the store first when `kept`.
    fn dropColumn(self: *ItemEntities, column: Column, kept: bool) !void {
        var batch: entities.durable.Batch(stored_bytes) = .{ .table = self.table };
        // Copied, as each leaving changes the column.
        var leaving_count: usize = 0;
        var walk = self.places.space.entries(column, kinds);
        while (walk.next()) |entry| {
            self.scratch[leaving_count] = entry.id;
            leaving_count += 1;
        }
        for (self.scratch[0..leaving_count]) |entity| {
            try self.catchUp(entity);
            if (self.leaving) |hook| hook.function(hook.context, entity);
            const body = (try self.deps.entities.getById(entity)).?;
            const at = self.items.slotOf(entity).?;
            self.forgetSleep(at);
            self.changes.remove(at);
            self.moved.remove(at);
            self.dirty_slots.remove(at);
            const item = (try self.items.takeById(entity)).?;
            // Caught up and its sleep forgotten, it is kept as it is now.
            if (kept) try save(&batch, entity, body, item, 0);
            self.places.remove(entity);
        }
        try batch.flush();
    }

    /// As on a restart, for benches to hold the records to: checkpointed, every item of the columns
    /// held let go unwritten, the clock read back, and the columns loaded again from the store.
    pub fn restart(self: *ItemEntities) !void {
        try self.checkpoint(self.deps.storage);
        var held_count: usize = 0;
        var held = self.residency.loaded.keyIterator();
        while (held.next()) |column| {
            self.restart_columns[held_count] = column.*;
            held_count += 1;
        }
        const columns = self.restart_columns[0..held_count];
        std.sort.pdq(Column, columns, {}, columnBefore);
        for (columns) |column| try self.dropColumn(column, false);
        try self.recover(false);
        for (columns) |column| try self.loadColumn(column);
    }

    fn columnBefore(_: void, a: Column, b: Column) bool {
        if (a.world != b.world) return a.world < b.world;
        if (a.x != b.x) return a.x < b.x;
        return a.z < b.z;
    }

    fn loadColumn(self: *ItemEntities, column: Column) anyerror!void {
        var reader = entities.durable.ColumnReader(stored_bytes).init(self.table, record_prefix, column);
        var found_rows: [16]entities.durable.ColumnReader(stored_bytes).Row = undefined;
        while (true) {
            const found = try reader.next(&found_rows);
            if (found.len == 0) break;
            for (found) |row| {
                const slept = row.value.len == stored_bytes;
                if (!slept and row.value.len != record_bytes and row.value.len != entities.encoded_bytes + Metadata.encoded_size_3) return error.Corrupt;
                var body = try entities.decode(row.value[0..entities.encoded_bytes]);
                var metadata = try decode(row.value[entities.encoded_bytes..if (slept) record_bytes else row.value.len]);
                if (slept) {
                    // Kept asleep: it slept on to where its run last checkpointed, or stopped.
                    const tail = Tail.decode(row.value[record_bytes..stored_bytes]);
                    const through = @min(tail.until, try self.sessionEnd(tail.since));
                    if (through < tail.since) return error.Corrupt;
                    restFor(&body, &metadata, tail.given, tail.speed, tail.friction, through - tail.since);
                }
                if (self.items.contains(row.id)) return error.Corrupt;
                if (!entities.valid(body)) return error.InvalidEntity;
                try self.items.add(row.id, body, .{ .metadata = metadata, .stored = column, .dirty = false }, shape);
                self.changes.insert(self.items.slotOf(row.id).?);
                try self.arrived(row.id, body.world, body.position, metadata);
            }
        }
    }

    /// An item's record put where it is now, and the one it left behind removed. A sleeper's is
    /// its state as of falling asleep, with how it replays: `given` is the id it rests by.
    fn save(batch: *entities.durable.Batch(stored_bytes), entity: entities.Id, body: entities.State, item: Item, given: u32) !void {
        const here = columnOf(body);
        if (item.stored) |was| if (!std.meta.eql(was, here)) try batch.delete(entities.durable.key(record_prefix, was, entity));
        var value: [stored_bytes]u8 = undefined;
        entities.encode(body, value[0..entities.encoded_bytes]);
        item.metadata.encode(value[entities.encoded_bytes..record_bytes]);
        const sleep = item.sleep orelse return batch.put(entities.durable.key(record_prefix, here, entity), value[0..record_bytes]);
        const tail: Tail = .{ .since = sleep.since, .until = sleep.until, .speed = sleep.speed, .friction = sleep.friction, .given = given };
        tail.encode(value[record_bytes..]);
        try batch.put(entities.durable.key(record_prefix, here, entity), &value);
    }

    /// Writes the items changed since the last checkpoint, and only those: the rest are not looked
    /// at. A sleeper is not caught up: its record replays its sleep, so one sleeping on since its
    /// last record is not among them.
    pub fn checkpoint(self: *ItemEntities, _: lightning_rod.storage.Space) !void {
        var batch: entities.durable.Batch(stored_bytes) = .{ .table = self.table };
        for (self.dirty_slots.values()) |index| {
            const at: u32 = @intCast(index);
            const entity = self.deps.entities.directory.entry(at).id;
            const item = self.items.ptr(at);
            if (!item.metadata.alive) {
                // Gone but not yet forgotten: its record goes now, and nothing comes back.
                if (item.stored) |column| try batch.delete(entities.durable.key(record_prefix, column, entity));
                item.stored = null;
                continue;
            }
            if (!item.dirty) continue;
            const body = (self.deps.entities.body(at) orelse return error.Corrupt).*;
            try save(&batch, entity, body, item.*, self.givenIdAt(at));
            item.stored = columnOf(body);
            item.dirty = false;
        }
        // This run's span reaches the tick checkpointed, in the same commit as the records.
        var end: [8]u8 = undefined;
        std.mem.writeInt(u64, &end, self.clock.tick, .little);
        try batch.put(entities.durable.key(session_prefix, session_column, self.session_start), &end);
        try batch.flush();
        // Written: none is changed since. A failed write leaves them for the next.
        self.dirty_slots.clear();
    }

    const session_column: Column = .{ .world = 0, .x = 0, .z = 0 };

    /// The clock goes on from the last run's, and each run's span is known again, for sleepers'
    /// records to replay only the ticks of their own run.
    /// Room is made as the server starts, `starting`, with some to spare for restarts in place.
    fn recover(self: *ItemEntities, starting: bool) !void {
        self.sessions.clearRetainingCapacity();
        var reader: entities.durable.ColumnReader(8) = .all(self.table, session_prefix);
        var found_rows: [16]entities.durable.ColumnReader(8).Row = undefined;
        while (true) {
            const found = try reader.next(&found_rows);
            if (found.len == 0) break;
            for (found) |row| {
                if (row.value.len != 8) return error.Corrupt;
                const end = std.mem.readInt(u64, row.value[0..8], .little);
                const last = if (self.sessions.items.len == 0) 0 else self.sessions.items[self.sessions.items.len - 1].end;
                // Each run begins where the one before it ended.
                if (row.id != last or end < row.id) return error.Corrupt;
                const session: Session = .{ .start = row.id, .end = end };
                if (starting) {
                    try self.sessions.append(self.allocator, session);
                } else {
                    if (self.sessions.items.len == self.sessions.capacity) return error.TooManyRestarts;
                    self.sessions.appendAssumeCapacity(session);
                }
            }
        }
        if (starting) try self.sessions.ensureUnusedCapacity(self.allocator, 8);
        const last = if (self.sessions.items.len == 0) 0 else self.sessions.items[self.sessions.items.len - 1].end;
        self.clock = .{ .tick = last };
        self.session_start = last;
    }

    /// The last tick a sleeper saved asleep since `since` had: its run's last checkpoint's.
    fn sessionEnd(self: *const ItemEntities, since: u64) !u64 {
        for (self.sessions.items) |session| if (since <= session.end) return session.end;
        return error.Corrupt;
    }

    pub fn slot(body: entities.State) inventories.Slot {
        assert(body.kind == kind);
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
    const version: u8 = if (bytes.len == ItemEntities.Metadata.encoded_size) 4 else if (bytes.len == ItemEntities.Metadata.encoded_size_3) 3 else return error.Corrupt;
    if (bytes[0] != version) return error.Corrupt;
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
    if (version == 4) {
        if (bytes[61] > 1) return error.Corrupt;
        if (bytes[61] == 1) value.supporting = .{ std.mem.readInt(i32, bytes[62..66], .little), std.mem.readInt(i32, bytes[66..70], .little), std.mem.readInt(i32, bytes[70..74], .little) };
    }
    if (value.pickup_delay > 32767 or value.revision == 0) return error.Corrupt;
    return value;
}

test "item records round trip" {
    const value: ItemEntities.Metadata = .{ .ticks = 7, .age = 40, .health = 3, .on_ground = true, .supporting = .{ 1, -2, 3 }, .owner = 9, .revision = 5, .fire_ticks = 298, .ticks_frozen = 2, .stuck = .cobweb };
    var bytes: [ItemEntities.Metadata.encoded_size]u8 = undefined;
    ItemEntities.Metadata.encode(value, &bytes);
    try std.testing.expectEqual(value, try decode(&bytes));
    try std.testing.expectError(error.Corrupt, decode(bytes[0 .. bytes.len - 1]));
}

test "a sleeper's record tail round trips, its doubles bit for bit" {
    const tail: ItemEntities.Tail = .{ .since = 1 << 40, .until = std.math.maxInt(u64), .speed = 0.4, .friction = -0.0, .given = 77 };
    var bytes: [ItemEntities.Tail.encoded_size]u8 = undefined;
    tail.encode(&bytes);
    const back = ItemEntities.Tail.decode(&bytes);
    try std.testing.expectEqual(tail.since, back.since);
    try std.testing.expectEqual(tail.until, back.until);
    try std.testing.expectEqual(tail.given, back.given);
    try std.testing.expectEqual(@as(u64, @bitCast(tail.speed)), @as(u64, @bitCast(back.speed)));
    try std.testing.expectEqual(@as(u64, @bitCast(tail.friction)), @as(u64, @bitCast(back.friction)));
}

test "a resting item's rounds of four counted come out as each tick gone through" {
    const starts = [_][3]f64{ @splat(0), .{ 0.1, -0.04, -0.07 }, .{ -0.0, -0.12, 0.0 }, .{ 1e-300, 0, -3e-310 } };
    for (starts) |velocity| for ([_]u32{ 1, 2, 3, 4 }) |given| for ([_]u64{ 0, 5, 8, 9, 63, 1000, 7001 }) |count| {
        for ([_]ItemEntities.Metadata{ .{ .ticks = 3, .age = -32767, .pickup_delay = 40 }, .{ .ticks = std.math.maxInt(u32) - 2, .age = -32768, .pickup_delay = 32767 } }) |metadata| {
            var slow_body: entities.State = .{ .uuid = 1, .kind = 0, .world = 0, .position = .{ 0.5, 64, 0.5 }, .velocity = velocity };
            var fast_body = slow_body;
            var slow = metadata;
            var fast = metadata;
            for (0..count) |_| ItemEntities.rest(&slow_body, &slow, given, 1, 0.588);
            ItemEntities.restFor(&fast_body, &fast, given, 1, 0.588, count);
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&slow_body), std.mem.asBytes(&fast_body));
            try std.testing.expectEqual(slow, fast);
        }
    };
}
