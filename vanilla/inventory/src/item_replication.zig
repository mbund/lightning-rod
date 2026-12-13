//! What clients know of dropped items, through the shared entity sync: tracking says who is to
//! have each item, and the sync sends its spawns and removals, corrects what its clients step of
//! it where they would look apart from it, sends its stack and flags as they change, and its
//! pickups before it goes. Stacks are read in batches,
//! only for the items whose stack something is to be sent of.

const std = @import("std");
const Items = @import("vanilla_items").items.Items;
const inventories = @import("inventories");
const entities = @import("entities");
const lightning_rod = @import("lightning_rod");
const game_data = @import("game_data");
const item_packets = @import("vanilla_items").item_packets;
const packets = @import("minecraft_packets");
const wire = @import("wire_1_21_5");
const replication = @import("replication");
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const ItemPhysics = @import("vanilla_item_entities").item_physics.ItemPhysics;
const IndexSet = lightning_rod.system.IndexSet;

const entity_sync = replication.entity_sync;

/// What an item synchronizes: its flags, of which only burning changes, and its stack, which is
/// resent when it changes or every stack shows differently.
const StackData = struct {
    burning: bool = false,
    /// The stack's revision, one more than the inventories', and how stacks show.
    stack: [2]u64 = .{ 0, 0 },
};

pub const Sync = entity_sync.Sync(StackData, ItemReplication);

/// The items' ServerEntity, made by the item tick, which steps its clients' models beside them.
pub const ItemReplication = struct {
    pub const Dependencies = struct {
        dropped: *ItemEntities,
        entities: *entities.Entities,
        inventories: *inventories.Inventories,
        items: *Items,
        syncs: *entity_sync.EntitySyncs,
    };

    /// A stack read this tick, for the item in a slot, while its definition is held.
    const Read = struct { slot: u32, stack: ?inventories.Stack, revision: u64, view: ?Items.View, length: usize };
    const batch_max = entity_sync.max_batch;

    deps: Dependencies,
    /// The item being sent, as its body and identity are read, and the one whose stack is written.
    reading: ItemEntities.View = undefined,
    writing: u32 = 0,
    sync: *Sync,
    /// Items whose stack changed since it was sent.
    stacks_changed: IndexSet,
    /// By slot, the pickup count an item was last seen at, so each pickup is told once.
    collections: entities.Array(u64),
    presentation: u64 = 0,
    /// How every stack shows changed this tick: each item visited sends its stack again.
    restyled: bool = false,
    listener: inventories.Inventories.Listener,
    vanilla_sync: bool = false,
    /// The batch of items in hand: their stacks, read for those that send one.
    reads: [batch_max]Read = undefined,
    read_count: usize = 0,

    /// Items sent as vanilla's ServerEntity sends them with `vanilla_sync`, for measuring against: on
    /// their interval of 20, their motion as it changes, and at once when ItemEntity.tick marks one
    /// needing sync.
    pub fn init(allocator: std.mem.Allocator, vanilla_sync: bool, deps: Dependencies) !*ItemReplication {
        const self = try allocator.create(ItemReplication);
        self.* = .{
            .deps = deps,
            .sync = undefined,
            .stacks_changed = try .init(allocator, deps.entities.directory.capacity()),
            .collections = try .init(allocator, &deps.entities.pool),
            .listener = .{ .context = self, .function = slotChanged },
        };
        self.sync = try Sync.register(allocator, deps.syncs, .{
            .kind = self,
            .order = 80,
            .tracking = .{ .kinds = ItemEntities.kinds },
            .visit = visit,
            // As many as the inventories hold at once, taken as the sends before them leave room.
            .batch = @min(entity_sync.max_batch, deps.inventories.cache.entries.len, deps.inventories.items.entries.len),
            .prepare = prepare,
            .gone = gone,
            .finish = finish,
            .write_data = writeData,
            .body = body,
            .identity = identity,
            // A client steps an item itself: otherwise than the server where it lands, by its
            // release's drag and stops, and at rest on its own tick count.
            .client = if (vanilla_sync) .{ .unpredictable = .{ .update_interval = 20, .track_deltas = true } } else .{ .simulates = .{ .models = .{ .phases = 4, .rule_sets = ItemPhysics.rule_sets, .rules = ItemPhysics.rulesOf } } },
            .data_bytes = dataBytes,
            .personalized = personalized,
        });
        self.vanilla_sync = vanilla_sync;
        deps.dropped.track_sync = vanilla_sync;
        deps.inventories.listen(&self.listener);
        return self;
    }

    /// The items' models, which their clients step: null where items go as vanilla sends them.
    pub fn models(self: *ItemReplication) ?*replication.models.Models {
        return if (self.sync.models) |*kept| kept else null;
    }

    /// An item's stack changed: its viewers are owed it.
    fn slotChanged(context: *anyopaque, slot: inventories.Slot) void {
        const self: *ItemReplication = @ptrCast(@alignCast(context));
        const entity = ItemEntities.entityOf(slot.owner) orelse return;
        const at = self.deps.dropped.items.slotOf(entity) orelse return;
        self.stacks_changed.insert(at);
        self.sync.mark(at);
    }

    /// The stack read this tick for the item in a slot.
    fn readOf(self: *const ItemReplication, slot: u32) ?Read {
        for (self.reads[0..self.read_count]) |read| if (read.slot == slot) return read;
        return null;
    }

    /// Before the items go: pickups since last tick, held for those who have the item before it
    /// goes for them, then the items that moved, then how stacks show.
    fn prepare(self: *ItemReplication) !void {
        const dropped = self.deps.dropped;
        for (dropped.changes.values()) |at| {
            const slot: u32 = @intCast(at);
            self.sync.mark(slot);
            const item = dropped.items.group(slot, "item");
            try self.collections.ensureFilled(@as(usize, slot) + 1, 0);
            const seen = self.collections.at(slot);
            if (item.metadata.collection != seen.*) {
                seen.* = item.metadata.collection;
                if (item.metadata.collected > 0) try self.sync.hold(slot, .{ .collect = .{ .collector = item.metadata.collector, .count = item.metadata.collected } });
            }
        }
        dropped.changes.clear();
        // Items that moved, a sleeper woken among them, are visited on their interval again.
        for (dropped.moved.values()) |slot| self.sync.stir(@intCast(slot));
        dropped.moved.clear();
        // Every stack shows differently: each viewer is owed each again.
        self.restyled = self.presentation != self.deps.items.components.revision;
        if (self.restyled) {
            self.presentation = self.deps.items.components.revision;
            self.sync.markAll();
        }
    }

    /// Items gone from memory: gone items no client has any more were let go as they were visited.
    fn gone(self: *ItemReplication, slot: u32) !void {
        if (self.deps.entities.directory.entry(slot).retired) try self.sync.gone(slot);
    }

    fn finish(self: *ItemReplication) !void {
        self.deps.dropped.needs_sync.clear();
    }

    /// Up to a batch of items: the stacks of those that send one read at once, then each sent.
    fn visit(self: *ItemReplication, slots: []const u32) !void {
        const dropped = self.deps.dropped;
        const tracking = self.sync.tracking;
        var stack_slots: [batch_max]inventories.Slot = undefined;
        var contents: [batch_max]inventories.Contents = undefined;
        var reading: [batch_max]u32 = undefined;
        var count: usize = 0;
        var views: [batch_max]?ItemEntities.View = @splat(null);
        for (slots, 0..) |slot, index| {
            const entry = self.deps.entities.directory.entry(slot);
            if (entry.id == 0 or entry.retired or dropped.items.slotOf(entry.id) != slot) continue;
            const view = try dropped.readAt(slot);
            views[index] = view;
            if (!view.metadata.alive) continue;
            // A stack is read only for an item that may send one: changed, newly seen or owed.
            if (!self.restyled and !self.stacks_changed.contains(slot) and tracking.changed(slot) == null and !tracking.stale(slot).any()) continue;
            stack_slots[count] = ItemEntities.slot(view.body);
            reading[count] = slot;
            count += 1;
        }
        try self.deps.inventories.getMany(stack_slots[0..count], contents[0..count]);
        var definition_stacks: [batch_max]inventories.Stack = undefined;
        var definition_of: [batch_max]?usize = @splat(null);
        var definitions: [batch_max]Items.Prepared = undefined;
        var definition_count: usize = 0;
        for (contents[0..count], 0..) |held, index| {
            const stack = held.stack orelse continue;
            definition_stacks[definition_count] = stack;
            definition_of[index] = definition_count;
            definition_count += 1;
        }
        try self.deps.items.acquireMany(definition_stacks[0..definition_count], definitions[0..definition_count]);
        defer for (definitions[0..definition_count]) |definition| definition.release();
        defer self.read_count = 0;
        for (reading[0..count], contents[0..count], definition_of[0..count]) |slot, held, maybe| {
            const definition = if (maybe) |index| definitions[index] else null;
            self.reads[self.read_count] = .{ .slot = slot, .stack = held.stack, .revision = held.revision, .view = if (definition) |prepared| prepared.view else null, .length = if (definition) |prepared| prepared.view.bytes.len else 0 };
            self.read_count += 1;
        }
        for (slots, views[0..slots.len]) |slot, maybe_view| {
            const view = maybe_view orelse continue;
            if (!view.metadata.alive) {
                // Taken or gone: only its removal is left, then it is let go once no one has it.
                try self.sync.gone(slot);
                if (!tracking.known(slot).any()) {
                    try self.sync.forget(slot);
                    try self.deps.dropped.forget(self.deps.entities.directory.entry(slot).id);
                }
                continue;
            }
            // Its flags as they are, and its stack as read, or as last sent when unread.
            const data: StackData = .{
                .burning = view.metadata.fire_ticks > 0,
                .stack = if (self.readOf(slot)) |found| .{ found.revision +% 1, self.presentation } else self.sync.sentData(slot).stack,
            };
            self.stacks_changed.remove(slot);
            self.reading = view;
            try self.sync.update(slot, .{
                .data = data,
                .impulse = self.vanilla_sync and dropped.needs_sync.contains(slot),
                // A sleeper moves only when it wakes, which stirs it. Vanilla's sends its moves of
                // nothing all the same.
                .resting = !self.vanilla_sync and dropped.deps.entities.sleeping.asleep(slot),
            });
        }
    }

    fn identity(self: *ItemReplication, _: u32) Sync.Identity {
        return .{ .uuid = self.reading.body.uuid, .entity_type = game_data.entities.item };
    }

    fn body(self: *ItemReplication, _: u32) Sync.Body {
        return .{
            .position = self.reading.body.position,
            .velocity = self.reading.body.velocity,
            .yaw = 0,
            .pitch = 0,
            .on_ground = self.reading.metadata.on_ground,
        };
    }

    fn writeData(self: *ItemReplication, entries: *entity_sync.Entries, data: StackData, changes: Sync.DataChanges) !void {
        if (changes.contains(.burning)) try entries.putByte(0, if (data.burning) 1 else 0);
        if (changes.contains(.stack)) {
            self.writing = entries.slot;
            try entries.putItemStack(8, .{ .context = self, .write = writeStack });
        }
    }

    /// The stack read this tick for the item being written. One not read with its batch is read
    /// now: an item a client with no room missed as it was sent is behind, and caught up at once.
    fn writeStack(context: *anyopaque, destination: wire.OptionalItemStack.Destination, registry: packets.Registry, recipient: ?u128) anyerror!wire.OptionalItemStack.Completion {
        const self: *ItemReplication = @ptrCast(@alignCast(context));
        if (self.readOf(self.writing)) |read| return item_packets.writeSlot(destination, .{ .registry = registry, .items = self.deps.items, .stack = read.stack, .recipient = recipient orelse 0, .view = read.view });
        const stack = try self.unreadStack(self.writing);
        const prepared = if (stack) |held| try self.deps.items.acquire(held) else null;
        defer if (prepared) |held| held.release();
        return item_packets.writeSlot(destination, .{ .registry = registry, .items = self.deps.items, .stack = stack, .recipient = recipient orelse 0, .view = if (prepared) |held| held.view else null });
    }

    /// The stack of an item its batch did not read.
    fn unreadStack(self: *ItemReplication, slot: u32) !?inventories.Stack {
        const held = self.deps.entities.body(slot) orelse return error.Corrupt;
        return (try self.deps.inventories.get(ItemEntities.slot(held.*))).stack;
    }

    /// Room for an item's data: its stack's definition and what components add.
    fn dataBytes(self: *ItemReplication, slot: u32) usize {
        const length = if (self.readOf(slot)) |read| read.length else unread: {
            // Read now, as `writeStack` will: a failed read fails the write itself.
            const stack = (self.unreadStack(slot) catch break :unread 0) orelse break :unread 0;
            const prepared = self.deps.items.acquire(stack) catch break :unread 0;
            defer prepared.release();
            break :unread prepared.view.bytes.len;
        };
        return @max(128, length + 16 + self.deps.items.components.extra_bytes);
    }

    /// Components written for each player show each their own stack.
    fn personalized(self: *const ItemReplication) bool {
        return self.deps.items.components.personalized;
    }
};
