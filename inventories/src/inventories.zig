const References = @import("references.zig").References;
const slots_module = @import("slots.zig");
const Slots = slots_module.Slots;
const metrics = @import("metrics");
const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const ReferenceCache = records.CacheFor(References);
const SlotCache = records.CacheFor(Slots);

const assert = std.debug.assert;

/// An item. A plain one is its kind, as the game numbers kinds: its definition is made, not kept.
/// A custom one is an id from `custom_base` on, given as it is first defined and kept with its
/// definition while anything holds it. Kinds a new release adds never meet a custom id.
pub const ItemId = u32;
pub const custom_base: ItemId = 1 << 31;

pub fn isCustom(item: ItemId) bool {
    return item >= custom_base;
}

/// Damage as a stack holds it, out of its definition, so wearing an item defines nothing: none,
/// or the value of minecraft:damage, which vanilla keeps a non-negative int.
pub const Damage = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn of(amount: u32) Damage {
        assert(amount <= std.math.maxInt(i32));
        return @enumFromInt(amount);
    }

    pub fn value(self: Damage) ?u32 {
        return if (self == .none) null else @intFromEnum(self);
    }
};

/// What a stack holds: a definition and the damage it leaves out. Items are equal when both are,
/// as ItemStack.isSameItemSameComponents.
pub const Item = packed struct(u64) {
    definition: ItemId,
    damage: Damage = .none,

    pub fn plain(kind: u32) Item {
        assert(!isCustom(kind));
        return .{ .definition = kind };
    }
};

pub const SlotCapacity = struct { slots: usize };

pub const Slot = struct {
    owner: u128,
    index: u16,
};

pub const Stack = struct {
    item: Item,
    count: u16,

    pub fn sameItem(a: Stack, b: Stack) bool {
        return a.item == b.item;
    }
};

pub const Contents = struct {
    stack: ?Stack = null,
    revision: u64 = 0,
};

pub const Move = struct {
    from: Slot,
    to: Slot,
    count: u16,
    from_revision: u64,
    to_revision: u64,
    maximum_stack: u16,
};

pub const MoveResult = enum {
    moved,
    stale,
    empty,
    incompatible,
    full,
};

pub const Edit = struct {
    slot: Slot,
    revision: u64,
    stack: ?Stack,
};

/// The longest definition of a plain item.
pub const plain_bytes = 64;

/// How whoever defines items makes definitions: plain items', which are made, not kept, and
/// damage, which a stack holds.
pub const Format = struct {
    /// A plain item's definition, written into `output`.
    definition: *const fn (kind: u32, output: *[plain_bytes]u8) []const u8,
    /// The kind a definition is, if it is a plain item's.
    kindOf: *const fn (definition: []const u8) ?u32,
    /// The definition without the damage it holds a value of, written into `output`, and that
    /// value: as definitions from before damage left them are converted.
    split: *const fn (definition: []const u8, output: []u8) ?Split,
};

pub const Split = struct { definition: []const u8, damage: u32 };

/// A definition read: a kept one leased until released, a plain one made here.
pub const ItemView = struct {
    lease: ?records.Cache.Lease = null,
    plain: [plain_bytes]u8 = undefined,
    plain_len: u8 = 0,

    pub fn read(self: *const ItemView) []const u8 {
        if (self.lease) |lease| return lease.read().?;
        return self.plain[0..self.plain_len];
    }

    pub fn release(self: ItemView) void {
        if (self.lease) |lease| lease.release();
    }
};

fn idKey(item: ItemId) [4]u8 {
    var key: [4]u8 = undefined;
    std.mem.writeInt(u32, &key, item, .big);
    return key;
}

/// The row in the hashes table that holds the next custom id: its key is no hash's length.
const next_key = "next";

pub const Inventories = struct {
    pub const id = "lightning_rod:inventories";

    pub const Configuration = struct {
        cache_slots: ?usize = null,
        cache_items: usize = 8,
        max_item_bytes: usize = 64 * 1024,
        /// Without it every item is custom, and damage is never split out.
        format: ?Format = null,
    };

    pub const Dependencies = struct {
        capacity: ?SlotCapacity = null,
        record_workspaces: *records.Workspaces,
        metrics: *metrics.Registry,
        storage: storage.Space,
    };

    deps: Dependencies,
    config: Configuration,
    cache: SlotCache,
    /// Custom items' definitions, by id.
    items: records.Cache,
    /// Custom items' ids, by the hash of their definition, so one defined again is the same.
    hashes: records.Cache,
    references: ReferenceCache,
    next_custom: ItemId = custom_base,
    /// A definition read whole and what is split from it, as the format before ids is converted.
    definition_scratch: []u8,
    /// Scratch for reference counts: changes gathered, and what adjusting them reads and
    /// writes. Kept here, as safety fills fresh ones every time.
    reference_changes: ReferenceChanges = .{},
    reference_scratch: ReferenceScratch = undefined,

    observers: ?*Observer = null,
    listeners: ?*Listener = null,

    /// Hears of every slot that changes, whoever owns it: for those who keep state about many
    /// owners, more than any watch has room for.
    pub const Listener = struct {
        context: *anyopaque,
        function: *const fn (*anyopaque, Slot) void,
        next: ?*Listener = null,
    };

    /// The listener stays borrowed for as long as the inventories live.
    pub fn listen(self: *Inventories, listener: *Listener) void {
        listener.next = self.listeners;
        self.listeners = listener;
    }

    pub const Observer = struct {
        pub const Target = struct { dirty: *u64, changed: ?storage.system.IndexSet.Signal = null };
        const Entry = struct { slots: []const u16, target: Target };
        next: ?*Observer = null,
        revision: u64 = 0,
        owners: std.AutoHashMapUnmanaged(u128, Entry) = .empty,

        /// Slots and target storage stay borrowed until unwatch or removal. Mark a bit when changing its slot number.
        pub fn watch(self: *Observer, owner: u128, slots: []const u16, target: Target) void {
            assert(slots.len > 0 and slots.len <= 64 and !self.owners.contains(owner));
            for (slots, 0..) |slot, index| for (slots[0..index]) |previous| assert(slot != previous);
            self.revision += 1;
            self.owners.putAssumeCapacityNoClobber(owner, .{ .slots = slots, .target = target });
            target.dirty.* |= @as(u64, std.math.maxInt(u64)) >> @intCast(64 - slots.len);
            if (target.changed) |signal| signal.notify();
        }

        pub fn unwatch(self: *Observer, owner: u128) void {
            self.revision += 1;
            const removed = self.owners.remove(owner);
            assert(removed);
        }
    };

    pub fn observe(self: *Inventories, allocator: std.mem.Allocator, capacity: usize) !*Observer {
        const observer = try allocator.create(Observer);
        errdefer allocator.destroy(observer);
        observer.* = .{ .next = self.observers };
        try observer.owners.ensureTotalCapacity(allocator, @intCast(capacity));
        self.observers = observer;
        return observer;
    }

    pub fn unobserve(self: *Inventories, allocator: std.mem.Allocator, observer: *Observer) void {
        var entry = &self.observers;
        while (entry.* != observer) entry = &entry.*.?.next;
        entry.* = observer.next;
        observer.owners.deinit(allocator);
        allocator.destroy(observer);
    }

    fn changed(self: *Inventories, slot: Slot) void {
        var listener = self.listeners;
        while (listener) |current| : (listener = current.next) current.function(current.context, slot);
        var next = self.observers;
        while (next) |observer| : (next = observer.next) {
            if (observer.owners.get(slot.owner)) |entry| {
                for (entry.slots, 0..) |number, index| {
                    if (slot.index == number) {
                        entry.target.dirty.* |= @as(u64, 1) << @intCast(index);
                        observer.revision += 1;
                        if (entry.target.changed) |signal| signal.notify();
                        break;
                    }
                }
            }
        }
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*Inventories {
        const self = try allocate(allocator, io, config, deps);
        const root = try deps.storage.getRoot() orelse blk: {
            var allocated: [1]storage.PageId = undefined;
            try deps.storage.allocatePages(&allocated);
            var page: storage.Page = @splat(0);
            @memcpy(page[0..8], "LRINVEN2");
            try deps.storage.writePages(&.{.{ .id = allocated[0], .source = &page }});
            try deps.storage.setRoot(allocated[0]);
            break :blk allocated[0];
        };
        var header: storage.Page = undefined;
        try deps.storage.readPages(&.{.{ .id = root, .destination = &header }});
        self.cache.backend.index.directory = root;
        self.references.backend.counts.directory = root;
        self.references.backend.retired.directory = root;
        self.items.backend.directory = root;
        self.hashes.backend.directory = root;
        if (std.mem.eql(u8, header[0..8], "LRINVEN1")) {
            try self.convert();
            // The header goes last, so a conversion cut short is done again from the start.
            try deps.storage.readPages(&.{.{ .id = root, .destination = &header }});
            @memcpy(header[0..8], "LRINVEN2");
            try deps.storage.writePages(&.{.{ .id = root, .source = &header }});
        } else if (!std.mem.eql(u8, header[0..8], "LRINVEN2")) return error.Corrupt;
        var next: [4]u8 = undefined;
        if (try self.hashes.backend.get(next_key, &next)) |length| {
            if (length != 4) return error.Corrupt;
            self.next_custom = std.mem.readInt(u32, &next, .little);
            if (self.next_custom < custom_base) return error.Corrupt;
        }
        return self;
    }

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*Inventories {
        const table_resources = deps.record_workspaces.resources;
        const slot_capacity = config.cache_slots orelse if (deps.capacity) |capacity| capacity.slots else 256;
        if (slot_capacity < 2 or config.cache_items == 0 or config.max_item_bytes == 0) return error.InvalidArgument;
        var slots = try Slots.init(allocator, .{ .space = deps.storage, .root_offset = 8, .resources = table_resources }, @min(slot_capacity, Slots.write_batch_size));
        errdefer slots.deinit(allocator);
        const self = try allocator.create(Inventories);
        self.* = .{
            .deps = deps,
            .config = config,
            .definition_scratch = try allocator.alloc(u8, 2 * config.max_item_bytes),
            .cache = try SlotCache.init(allocator, io, slots, .{
                .metrics = deps.metrics,
                .metrics_namespace = "inventories.slots",
                .slots = slot_capacity,
                .key_bytes = 18,
                .value_bytes = encoded_bytes,
            }),
            .references = try ReferenceCache.init(allocator, io, .{ .counts = .{ .space = deps.storage, .root_offset = 24, .resources = table_resources }, .retired = .{ .space = deps.storage, .root_offset = 32, .resources = table_resources } }, .{
                .metrics = deps.metrics,
                .metrics_namespace = "inventories.references",
                .slots = @max(128, config.cache_items),
                .key_bytes = 4,
                .value_bytes = 8,
            }),
            .items = try records.Cache.init(allocator, io, .{ .space = deps.storage, .root_offset = 16, .resources = table_resources }, .{
                .metrics = deps.metrics,
                .metrics_namespace = "inventories.items",
                .slots = config.cache_items,
                .key_bytes = 4,
                .value_bytes = config.max_item_bytes,
            }),
            .hashes = try records.Cache.init(allocator, io, .{ .space = deps.storage, .root_offset = 40, .resources = table_resources }, .{
                .metrics = deps.metrics,
                .metrics_namespace = "inventories.hashes",
                .slots = @max(128, config.cache_items),
                .key_bytes = 32,
                .value_bytes = 4,
            }),
        };
        return self;
    }

    /// A plain item's kind, if the definition is one's.
    fn plainKind(self: *const Inventories, definition: []const u8) ?u32 {
        const format = self.config.format orelse return null;
        if (definition.len > plain_bytes) return null;
        return format.kindOf(definition);
    }

    /// Definitions are immutable canonical bytes. A plain one is its kind; a custom one is the same
    /// id as often as it is defined while anything holds it. Moving a stack changes ownership
    /// records, never copies its item payload.
    pub fn defineItem(self: *Inventories, parts: []const []const u8) !ItemId {
        var length: usize = 0;
        var hash = std.crypto.hash.Blake3.init(.{});
        var short: [plain_bytes]u8 = undefined;
        for (parts) |part| {
            if (part.len > self.config.max_item_bytes - length) return error.ItemTooLarge;
            if (length + part.len <= plain_bytes) @memcpy(short[length..][0..part.len], part);
            length += part.len;
            hash.update(part);
        }
        if (length == 0) return error.ItemTooLarge;
        if (length <= plain_bytes) if (self.plainKind(short[0..length])) |kind| return kind;
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        const known = try self.hashes.acquire(&digest);
        defer known.release();
        if (known.read()) |value| {
            if (value.len != 4) return error.Corrupt;
            return std.mem.readInt(u32, value[0..4], .little);
        }
        if (self.next_custom == std.math.maxInt(ItemId)) return error.ItemIdsExhausted;
        const item = self.next_custom;
        self.next_custom += 1;
        {
            const next = try self.hashes.acquire(next_key);
            defer next.release();
            std.mem.writeInt(u32, next.edit()[0..4], self.next_custom, .little);
            next.commit(4);
        }
        const key = idKey(item);
        const lease = try self.items.acquire(&key);
        defer lease.release();
        assert(lease.read() == null);
        const destination = lease.edit();
        var offset: usize = 0;
        for (parts) |part| {
            @memcpy(destination[offset..][0..part.len], part);
            offset += part.len;
        }
        lease.commit(length);
        // Held by nothing yet: it goes at the next commit unless something takes it.
        const reference = try self.references.acquire(&key);
        defer reference.release();
        @memset(reference.edit()[0..8], 0);
        reference.commit(8);
        std.mem.writeInt(u32, known.edit()[0..4], item, .little);
        known.commit(4);
        return item;
    }

    pub fn acquireItems(self: *Inventories, ids: []const ItemId, output: []ItemView) !void {
        if (ids.len != output.len or ids.len > 128) return error.WorkingSetTooLarge;
        var keys: [128][4]u8 = undefined;
        var slices: [128][]const u8 = undefined;
        var leases: [128]records.Cache.Lease = undefined;
        var count: usize = 0;
        for (ids, output) |item, *view| {
            view.* = .{};
            if (isCustom(item)) {
                keys[count] = idKey(item);
                slices[count] = &keys[count];
                count += 1;
                continue;
            }
            const format = self.config.format orelse return error.UnknownItem;
            view.plain_len = @intCast(format.definition(item, &view.plain).len);
        }
        try self.items.acquireMany(slices[0..count], leases[0..count]);
        var taken: usize = 0;
        for (ids, output) |item, *view| {
            if (!isCustom(item)) continue;
            view.lease = leases[taken];
            taken += 1;
        }
        for (output) |view| if (view.lease) |lease| {
            const bytes = lease.read() orelse {
                for (output) |made| made.release();
                return error.UnknownItem;
            };
            if (bytes.len == 0 or bytes.len > self.config.max_item_bytes) {
                for (output) |made| made.release();
                return error.Corrupt;
            }
        };
    }

    pub fn acquireItem(self: *Inventories, item: ItemId) !ItemView {
        var views: [1]ItemView = undefined;
        try self.acquireItems(&.{item}, &views);
        return views[0];
    }

    pub fn get(self: *Inventories, slot: Slot) !Contents {
        const key = encodeKey(slot);
        const lease = try self.cache.acquire(&key);
        defer lease.release();
        return decode(lease.read());
    }

    /// The owner has been retired and must never reuse this slot identity.
    pub fn retire(self: *Inventories, slot: Slot) !void {
        const key = encodeKey(slot);
        const lease = try self.cache.acquire(&key);
        defer lease.release();
        const contents = try decode(lease.read());
        assert(contents.stack == null);
        lease.remove();
        self.changed(slot);
    }

    pub fn getMany(self: *Inventories, slots: []const Slot, contents: []Contents) !void {
        if (slots.len > 128 or slots.len != contents.len)
            return error.WorkingSetTooLarge;

        var keys: [128][18]u8 = undefined;
        var slices: [128][]const u8 = undefined;
        var leases: [128]SlotCache.Lease = undefined;

        for (slots, 0..) |slot, index| {
            keys[index] = encodeKey(slot);
            slices[index] = &keys[index];
        }

        try self.cache.acquireMany(slices[0..slots.len], leases[0..slots.len]);
        defer for (leases[0..slots.len]) |lease| lease.release();

        for (contents, leases[0..slots.len]) |*value, lease|
            value.* = try decode(lease.read());
    }

    /// Validates every revision before changing any slot. Slots must be distinct.
    pub fn editMany(self: *Inventories, edits: []const Edit) !bool {
        if (edits.len > 128)
            return error.WorkingSetTooLarge;

        var keys: [128][18]u8 = undefined;
        var slices: [128][]const u8 = undefined;
        var leases: [128]SlotCache.Lease = undefined;

        for (edits, 0..) |edit, index| {
            for (edits[0..index]) |previous|
                assert(!std.meta.eql(previous.slot, edit.slot));

            if (edit.stack) |stack|
                if (stack.count == 0)
                    return error.InvalidArgument;

            keys[index] = encodeKey(edit.slot);
            slices[index] = &keys[index];
        }

        try self.cache.acquireMany(slices[0..edits.len], leases[0..edits.len]);
        defer for (leases[0..edits.len]) |lease| lease.release();

        for (edits, leases[0..edits.len]) |edit, lease| {
            if ((try decode(lease.read())).revision != edit.revision)
                return false;

            if (edit.revision == std.math.maxInt(u64))
                return error.RevisionExhausted;
        }

        const references = self.freshChanges();
        for (edits, leases[0..edits.len]) |edit, lease| {
            references.change((try decode(lease.read())).stack, edit.stack);
        }
        try self.adjustReferences(references);
        for (edits, leases[0..edits.len]) |edit, lease| {
            encode(.{ .stack = edit.stack, .revision = edit.revision + 1 }, lease.edit());
            lease.commit(encoded_bytes);
            self.changed(edit.slot);
        }

        return true;
    }

    pub fn set(self: *Inventories, slot: Slot, expected_revision: u64, stack: ?Stack) !bool {
        if (stack) |value|
            if (value.count == 0)
                return error.InvalidArgument;

        const key = encodeKey(slot);
        const lease = try self.cache.acquire(&key);
        defer lease.release();

        const old = try decode(lease.read());
        if (old.revision != expected_revision)
            return false;

        if (old.revision == std.math.maxInt(u64))
            return error.RevisionExhausted;

        try self.changeReferences(old.stack, stack);
        encode(.{ .stack = stack, .revision = old.revision + 1 }, lease.edit());
        lease.commit(encoded_bytes);
        self.changed(slot);
        return true;
    }

    pub fn move(self: *Inventories, request: Move) !MoveResult {
        if (std.meta.eql(request.from, request.to) or request.count == 0 or request.maximum_stack == 0)
            return error.InvalidArgument;

        const source_key = encodeKey(request.from);
        const destination_key = encodeKey(request.to);
        var leases: [2]SlotCache.Lease = undefined;
        try self.cache.acquireMany(&.{ &source_key, &destination_key }, &leases);
        defer for (leases) |lease| lease.release();
        var source = try decode(leases[0].read());
        var destination = try decode(leases[1].read());
        if (source.revision != request.from_revision or destination.revision != request.to_revision)
            return .stale;

        const existing = source.stack orelse return .empty;
        if (existing.count < request.count)
            return .empty;

        if (destination.stack) |stack| {
            if (!Stack.sameItem(existing, stack))
                return .incompatible;

            if (stack.count > request.maximum_stack or request.count > request.maximum_stack - stack.count)
                return .full;
        } else if (request.count > request.maximum_stack) return .full;
        if (source.revision == std.math.maxInt(u64) or destination.revision == std.math.maxInt(u64))
            return error.RevisionExhausted;

        const old_source = source.stack;
        const old_destination = destination.stack;
        const destination_count = if (destination.stack) |stack| stack.count else @as(u16, 0);
        destination.stack = .{ .item = existing.item, .count = destination_count + request.count };
        source.stack = if (existing.count == request.count) null else .{ .item = existing.item, .count = existing.count - request.count };
        source.revision += 1;
        destination.revision += 1;
        const references = self.freshChanges();
        references.change(old_source, source.stack);
        references.change(old_destination, destination.stack);
        try self.adjustReferences(references);
        encode(source, leases[0].edit());
        encode(destination, leases[1].edit());
        leases[0].commit(encoded_bytes);
        leases[1].commit(encoded_bytes);
        self.changed(request.from);
        self.changed(request.to);
        assert((if (source.stack) |stack| stack.count else @as(u16, 0)) + @as(u32, request.count) == existing.count);
        return .moved;
    }

    /// Only custom items are counted: plain ones are kept by nobody.
    const ReferenceChanges = struct {
        const Change = struct {
            item: ItemId,
            delta: i64,
            fn lessThan(_: void, a: Change, b: Change) bool {
                return a.item < b.item;
            }
        };
        entries: [256]Change = undefined,
        count: usize = 0,

        fn add(self: *ReferenceChanges, item: ItemId, delta: i64) void {
            if (!isCustom(item)) return;
            assert(self.count < self.entries.len);
            self.entries[self.count] = .{ .item = item, .delta = delta };
            self.count += 1;
        }

        fn coalesce(self: *ReferenceChanges) void {
            std.sort.pdq(Change, self.entries[0..self.count], {}, Change.lessThan);
            var count: usize = 0;
            for (self.entries[0..self.count]) |entry| {
                if (count != 0 and self.entries[count - 1].item == entry.item) {
                    self.entries[count - 1].delta += entry.delta;
                } else {
                    self.entries[count] = entry;
                    count += 1;
                }
            }
            self.count = count;
        }

        fn change(self: *ReferenceChanges, previous: ?Stack, next: ?Stack) void {
            if (previous) |stack| self.add(stack.item.definition, -1);
            if (next) |stack| self.add(stack.item.definition, 1);
        }
    };

    fn changeReferences(self: *Inventories, previous: ?Stack, next: ?Stack) !void {
        const changes = self.freshChanges();
        changes.change(previous, next);
        try self.adjustReferences(changes);
    }

    /// The changes scratch emptied, for one adjustment at a time.
    fn freshChanges(self: *Inventories) *ReferenceChanges {
        self.reference_changes.count = 0;
        return &self.reference_changes;
    }

    const ReferenceScratch = struct {
        key_bytes: [128][4]u8,
        keys: [128][]const u8,
        deltas: [128]i64,
        leases: [128]ReferenceCache.Lease,
        updated: [128]u64,
    };

    fn adjustReferences(self: *Inventories, changes: *ReferenceChanges) !void {
        errdefer self.deps.storage.fail();
        changes.coalesce();
        const keys = &self.reference_scratch.keys;
        const key_bytes = &self.reference_scratch.key_bytes;
        const deltas = &self.reference_scratch.deltas;
        const leases = &self.reference_scratch.leases;
        var cursor: usize = 0;
        while (cursor < changes.count) {
            var count: usize = 0;
            while (cursor < changes.count and count < keys.len) : (cursor += 1) {
                if (changes.entries[cursor].delta == 0) continue;
                key_bytes[count] = idKey(changes.entries[cursor].item);
                keys[count] = &key_bytes[count];
                deltas[count] = changes.entries[cursor].delta;
                count += 1;
            }
            if (count == 0) continue;
            try self.references.acquireMany(keys[0..count], leases[0..count]);
            defer for (leases[0..count]) |lease| lease.release();
            const updated = &self.reference_scratch.updated;
            for (leases[0..count], deltas[0..count], updated[0..count]) |lease, delta, *value| {
                const bytes = lease.read() orelse return error.UnknownItem;
                if (bytes.len != 8) return error.Corrupt;
                const previous = std.mem.readInt(u64, bytes[0..8], .little);
                const result = @as(i128, previous) + delta;
                if (result < 0 or result > std.math.maxInt(u64)) return error.InvalidItemReference;
                value.* = @intCast(result);
            }
            for (leases[0..count], updated[0..count]) |lease, value| {
                std.mem.writeInt(u64, lease.edit()[0..8], value, .little);
                lease.commit(8);
            }
        }
    }

    /// Retain when assigning persistent state outside slots. Checkpoint hooks only serialize that state.
    pub fn retainItems(self: *Inventories, items: []const ItemId) !void {
        try self.changeItems(items, 1);
    }

    pub fn releaseItems(self: *Inventories, items: []const ItemId) !void {
        try self.changeItems(items, -1);
    }

    fn changeItems(self: *Inventories, items: []const ItemId, delta: i64) !void {
        var cursor: usize = 0;
        while (cursor < items.len) {
            const count = @min(items.len - cursor, 128);
            const changes = self.freshChanges();
            for (items[cursor..][0..count]) |item| changes.add(item, delta);
            try self.adjustReferences(changes);
            cursor += count;
        }
    }

    /// Custom items nothing holds go, with their ids: one defined again later is given a new one.
    pub fn checkpoint(self: *Inventories, _: storage.Space) !void {
        errdefer self.deps.storage.fail();
        try self.items.flush();
        try self.hashes.flush();
        try self.cache.flush();
        try self.references.flush();
        var after: [4]u8 = undefined;
        var cursor: records.ScanCursor = .{ .after = &after };
        var keys: [records.Table.write_batch_size][4]u8 = undefined;
        var values: [records.Table.write_batch_size][1]u8 = undefined;
        var entries: [records.Table.write_batch_size]records.ScanEntry = undefined;
        for (&entries, &keys, &values) |*entry, *key, *value| entry.* = .{ .key = key, .value = value };
        while (true) {
            const batch = try self.references.backend.retired.scan(&cursor, &entries);
            var cursor_in_batch: usize = 0;
            while (cursor_in_batch < batch.count) {
                const count = @min(batch.count - cursor_in_batch, self.items.entries.len);
                var slices: [records.Table.write_batch_size][]const u8 = undefined;
                var counts: [records.Table.write_batch_size]ReferenceCache.Lease = undefined;
                var definitions: [records.Table.write_batch_size]records.Cache.Lease = undefined;
                for (entries[cursor_in_batch..][0..count], slices[0..count]) |entry, *key| {
                    if (entry.key_len != 4) return error.Corrupt;
                    key.* = entry.key[0..entry.key_len];
                }
                try self.references.acquireMany(slices[0..count], counts[0..count]);
                defer for (counts[0..count]) |lease| lease.release();
                try self.items.acquireMany(slices[0..count], definitions[0..count]);
                defer for (definitions[0..count]) |lease| lease.release();
                var digests: [records.Table.write_batch_size][32]u8 = undefined;
                for (counts[0..count], definitions[0..count], digests[0..count]) |reference, definition, *digest| {
                    const bytes = reference.read() orelse return error.Corrupt;
                    if (bytes.len != 8 or std.mem.readInt(u64, bytes[0..8], .little) != 0) return error.Corrupt;
                    std.crypto.hash.Blake3.hash(definition.read() orelse return error.Corrupt, digest, .{});
                }
                for (counts[0..count], definitions[0..count], digests[0..count]) |reference, definition, *digest| {
                    const known = try self.hashes.acquire(digest);
                    defer known.release();
                    known.remove();
                    definition.remove();
                    reference.remove();
                }
                cursor_in_batch += count;
            }
            try self.items.flush();
            try self.hashes.flush();
            try self.references.flush();
            if (!batch.more) break;
        }
    }

    /// The format before ids: items, counts and slots by the hash of the definition, damage within
    /// it. Each definition gives its damage to the slots that hold it, the rest is given its id (a
    /// plain one its kind, one id for definitions apart only by damage), counts are summed by id,
    /// and every slot holds the id and damage, in place.
    fn convert(self: *Inventories) !void {
        const items = self.items.backend;
        const hashes = self.hashes.backend;
        const counts = self.references.backend.counts;
        const retired = self.references.backend.retired;
        const definition = self.definition_scratch[0..self.config.max_item_bytes];
        const split_output = self.definition_scratch[self.config.max_item_bytes..];
        // Definitions, by hash to by id. Each old hash keeps the id and damage its slots are to
        // hold: 4 bytes when nothing was split from it, 8 with the damage that was.
        {
            var after: [32]u8 = undefined;
            var cursor: records.ScanCursor = .{ .after = &after };
            var keys: [64][32]u8 = undefined;
            var scanned: [64]records.ScanKey = undefined;
            for (&scanned, &keys) |*entry, *key| entry.* = .{ .key = key };
            while (true) {
                const batch = try items.scanKeys(&cursor, &scanned);
                for (scanned[0..batch.count]) |entry| {
                    // Ids written so far lie among the hashes: passed over.
                    if (entry.key_len != 32) continue;
                    const hash = entry.key[0..32];
                    const length = (try items.get(hash, definition)) orelse return error.Corrupt;
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.Blake3.hash(definition[0..length], &digest, .{});
                    if (!std.mem.eql(u8, &digest, hash)) return error.Corrupt;
                    var count_bytes: [8]u8 = undefined;
                    const count: u64 = if (try counts.get(hash, &count_bytes)) |count_length| counted: {
                        if (count_length != 8) return error.Corrupt;
                        break :counted std.mem.readInt(u64, &count_bytes, .little);
                    } else 0;
                    try items.put(hash, null);
                    try counts.put(hash, null);
                    try retired.put(hash, null);
                    var base = definition[0..length];
                    var damage: Damage = .none;
                    if (self.config.format) |format| if (format.split(base, split_output)) |split| {
                        if (split.damage > std.math.maxInt(i32) or split.definition.len == 0) return error.Corrupt;
                        base = @constCast(split.definition);
                        damage = .of(split.damage);
                    };
                    const item = try self.convertDefinition(base, count);
                    var value: [8]u8 = undefined;
                    std.mem.writeInt(u32, value[0..4], item, .little);
                    std.mem.writeInt(u32, value[4..8], @intFromEnum(damage), .little);
                    try hashes.put(hash, if (damage == .none) value[0..4] else &value);
                }
                if (!batch.more) break;
            }
            var next: [4]u8 = undefined;
            std.mem.writeInt(u32, &next, self.next_custom, .little);
            try hashes.put(next_key, &next);
        }
        // Slots, a block of them a row: each one's hash for the id and damage it has now.
        {
            const index = self.cache.backend.index;
            var after: [18]u8 = undefined;
            var cursor: records.ScanCursor = .{ .after = &after };
            var keys: [16][18]u8 = undefined;
            var values: [16][old_block_bytes]u8 = undefined;
            var scanned: [16]records.ScanEntry = undefined;
            for (&scanned, &keys, &values) |*entry, *key, *value| entry.* = .{ .key = key, .value = value };
            var block: [slots_module.maximum_block_bytes]u8 = undefined;
            while (true) {
                const batch = try index.scan(&cursor, &scanned);
                for (scanned[0..batch.count]) |entry| {
                    if (entry.key_len != 18 or entry.value_len < 2) return error.Corrupt;
                    const old = entry.value[0..entry.value_len];
                    const mask = std.mem.readInt(u16, old[0..2], .little);
                    const slots: usize = @popCount(mask);
                    if (old.len != 2 + slots * old_slot_bytes) return error.Corrupt;
                    @memcpy(block[0..2], old[0..2]);
                    for (0..slots) |at| {
                        const slot = old[2 + at * old_slot_bytes ..][0..old_slot_bytes];
                        const count = std.mem.readInt(u16, slot[32..34], .little);
                        const revision = std.mem.readInt(u64, slot[34..42], .little);
                        var stack: ?Stack = null;
                        if (count != 0) {
                            var value: [8]u8 = undefined;
                            const length = (try hashes.get(slot[0..32], &value)) orelse return error.Corrupt;
                            if (length != 4 and length != 8) return error.Corrupt;
                            const damage: Damage = if (length == 8) .of(std.mem.readInt(u32, value[4..8], .little)) else .none;
                            stack = .{ .item = .{ .definition = std.mem.readInt(u32, value[0..4], .little), .damage = damage }, .count = count };
                        }
                        encode(.{ .stack = stack, .revision = revision }, block[2 + at * encoded_bytes ..][0..encoded_bytes]);
                    }
                    try index.put(entry.key[0..18], block[0 .. 2 + slots * encoded_bytes]);
                }
                if (!batch.more) break;
            }
        }
        // The old hashes nothing defines again go: those damage was split from and plain ones.
        {
            var after: [32]u8 = undefined;
            var cursor: records.ScanCursor = .{ .after = &after };
            var keys: [64][32]u8 = undefined;
            var values: [64][8]u8 = undefined;
            var scanned: [64]records.ScanEntry = undefined;
            for (&scanned, &keys, &values) |*entry, *key, *value| entry.* = .{ .key = key, .value = value };
            while (true) {
                const batch = try hashes.scan(&cursor, &scanned);
                for (scanned[0..batch.count]) |entry| {
                    if (entry.key_len != 32) continue;
                    const custom = entry.value_len == 4 and isCustom(std.mem.readInt(u32, entry.value[0..4], .little));
                    if (!custom) try hashes.put(entry.key[0..32], null);
                }
                if (!batch.more) break;
            }
        }
    }

    /// The id a converted definition without damage is given, with `count` added to its count.
    fn convertDefinition(self: *Inventories, base: []const u8, count: u64) !ItemId {
        if (self.plainKind(base)) |kind| return kind;
        const hashes = self.hashes.backend;
        const counts = self.references.backend.counts;
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(base, &digest, .{});
        var value: [4]u8 = undefined;
        var total = count;
        const item: ItemId = if (try hashes.get(&digest, &value)) |length| found: {
            if (length != 4) return error.Corrupt;
            const item = std.mem.readInt(u32, &value, .little);
            if (!isCustom(item)) return error.Corrupt;
            const key = idKey(item);
            var bytes: [8]u8 = undefined;
            if ((try counts.get(&key, &bytes)) != 8) return error.Corrupt;
            total = try std.math.add(u64, total, std.mem.readInt(u64, &bytes, .little));
            break :found item;
        } else made: {
            if (self.next_custom == std.math.maxInt(ItemId)) return error.ItemIdsExhausted;
            const item = self.next_custom;
            self.next_custom += 1;
            const key = idKey(item);
            try self.items.backend.put(&key, base);
            std.mem.writeInt(u32, &value, item, .little);
            try hashes.put(&digest, &value);
            break :made item;
        };
        const key = idKey(item);
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, total, .little);
        try counts.put(&key, &bytes);
        // Held by nothing: it goes at the next commit, as any item nothing holds.
        try self.references.backend.retired.put(&key, if (total == 0) "" else null);
        return item;
    }
};

const encoded_bytes = slots_module.slot_bytes;
/// A slot as the format before ids held it: the item's hash, its count and the revision.
const old_slot_bytes = 42;
const old_block_bytes = 2 + 16 * old_slot_bytes;

comptime {
    assert(encoded_bytes == 18);
}

fn encodeKey(slot: Slot) [18]u8 {
    var bytes: [18]u8 = undefined;
    std.mem.writeInt(u128, bytes[0..16], slot.owner, .big);
    std.mem.writeInt(u16, bytes[16..18], slot.index, .big);
    return bytes;
}

fn encode(contents: Contents, bytes: []u8) void {
    assert(bytes.len == encoded_bytes);
    const item: Item = if (contents.stack) |stack| stack.item else .{ .definition = 0 };
    std.mem.writeInt(u32, bytes[0..4], item.definition, .little);
    std.mem.writeInt(u32, bytes[4..8], @intFromEnum(item.damage), .little);
    std.mem.writeInt(u16, bytes[8..10], if (contents.stack) |stack| stack.count else 0, .little);
    std.mem.writeInt(u64, bytes[10..18], contents.revision, .little);
}

fn decode(value: ?[]const u8) !Contents {
    const bytes = value orelse return .{};
    if (bytes.len != encoded_bytes) return error.Corrupt;
    const count = std.mem.readInt(u16, bytes[8..10], .little);
    const damage: Damage = @enumFromInt(std.mem.readInt(u32, bytes[4..8], .little));
    if (damage != .none and @intFromEnum(damage) > std.math.maxInt(i32)) return error.Corrupt;
    return .{
        .stack = if (count == 0) null else .{ .item = .{ .definition = std.mem.readInt(u32, bytes[0..4], .little), .damage = damage }, .count = count },
        .revision = std.mem.readInt(u64, bytes[10..18], .little),
    };
}
