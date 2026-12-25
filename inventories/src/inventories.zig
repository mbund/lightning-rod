//! What every slot holds, in memory while its owner is here, so that no read of one waits.
//!
//! An owner is a player, a block or an entity, each with slots of its own numbers. A player's come
//! with the player and go with them. A block's and an entity's are kept under the column it is in:
//! they come with the column, a block's go with it, and an entity's go as the entity leaves memory.
//! One that holds nothing is not kept, and a slot the store says nothing of is empty.
//!
//! An item that is more than its kind is a number here, given as it is first defined and gone once
//! nothing holds it. The store never sees one: each slot's definition is kept beside it, so what a
//! holder has is whole wherever it goes.

const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const lightning_rod = @import("lightning_rod");
const entities = @import("entities");
const domains = @import("domains");
const players = @import("players");
const sessions = @import("sessions");

const Arrivals = records.Arrivals;
const Column = entities.Column;
const Columns = domains.columns.Columns;
const Pages = storage.system.Pages(64 * 1024);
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
        return @fromBackingInt(@intCast(amount));
    }

    pub fn value(self: Damage) ?u32 {
        return if (self == .none) null else @backingInt(self);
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

/// How whoever defines items makes plain items' definitions, which are made, not kept.
pub const Format = struct {
    /// A plain item's definition, written into `output`.
    definition: *const fn (kind: u32, output: *[plain_bytes]u8) []const u8,
    /// The kind a definition is, if it is a plain item's.
    kindOf: *const fn (definition: []const u8) ?u32,
};

/// A definition read, good until the tick ends: a custom one's where it is kept, a plain one made
/// here.
pub const ItemView = struct {
    custom: ?[]const u8 = null,
    plain: [plain_bytes]u8 = undefined,
    plain_len: u8 = 0,

    pub fn read(self: *const ItemView) []const u8 {
        return self.custom orelse self.plain[0..self.plain_len];
    }
};

/// Not under a column: a player's.
const own = std.math.maxInt(u128);
const none = std.math.maxInt(u32);

const Owner = struct {
    /// The column it is kept under, as a subject of `Arrivals`, or `own`.
    home: u128,
    /// The first of its blocks.
    first: u32,
};

const block_slots = 16;

/// Sixteen slots of an owner side by side, as a row keeps them.
const Block = struct {
    owner: u128,
    /// The next block of the same owner.
    next: u32,
    /// Its place among the owner's: its first slot by sixteen.
    number: u16,
    /// The slots that hold something.
    held: u16 = 0,
    /// Those whose definition may be another than the store keeps, and those it keeps one of.
    defined: u16 = 0,
    kept_definitions: u16 = 0,
    /// Whether the store keeps a row of it, and whether that is to be written.
    kept: bool = false,
    dirty: bool = false,
    items: [block_slots]Item = undefined,
    counts: [block_slots]u16 = undefined,
    /// How often each slot changed since it came into memory.
    revisions: [block_slots]u32 = @splat(0),

    fn stack(self: *const Block, at: u4) ?Stack {
        if (self.held & bit(at) == 0) return null;
        return .{ .item = self.items[at], .count = self.counts[at] };
    }
};

fn bit(at: u4) u16 {
    return @as(u16, 1) << at;
}

/// A custom item's definition: how many slots hold it, and where its bytes lie.
const Definition = struct {
    hash: u128,
    uses: u32 = 0,
    /// Whether it is among those looked at as the tick ends.
    loose: bool = false,
    bytes: Texts.Piece,
};

/// Byte strings each in one piece, in pieces of powers of two cut from pages.
const Texts = struct {
    const Page = [Pages.page_bytes]u8;
    const unit = 64;
    const units = Pages.page_bytes / unit;
    const classes = std.math.log2_int(usize, units) + 1;

    const Piece = struct { at: u32, len: u32 };

    pages: Pages.Array(Page),
    /// The first free piece of each size, which begins with the next.
    free: [classes]u32 = @splat(none),

    fn class(len: usize) usize {
        return std.math.log2_int_ceil(usize, @max(1, (len + unit - 1) / unit));
    }

    fn start(self: *const Texts, at: u32) [*]u8 {
        return self.pages.at(at / units)[at % units * unit ..].ptr;
    }

    fn take(self: *Texts, len: usize) !Piece {
        assert(len <= Pages.page_bytes);
        const size = class(len);
        if (self.free[size] == none) {
            const page: u32 = @intCast(try self.pages.grow());
            var at: u32 = units;
            while (at > 0) {
                at -= @as(u32, 1) << @intCast(size);
                self.put(@intCast(page * units + at), size);
            }
        }
        const at = self.free[size];
        self.free[size] = std.mem.readInt(u32, self.start(at)[0..4], .little);
        return .{ .at = at, .len = @intCast(len) };
    }

    fn put(self: *Texts, at: u32, size: usize) void {
        std.mem.writeInt(u32, self.start(at)[0..4], self.free[size], .little);
        self.free[size] = at;
    }

    fn give(self: *Texts, piece: Piece) void {
        self.put(piece.at, class(piece.len));
    }

    fn read(self: *const Texts, piece: Piece) []u8 {
        return self.start(piece.at)[0..piece.len];
    }
};

/// Rows gathered and put in batches. A definition's value is where it lies in memory, which stays
/// until the tick ends.
const Writes = struct {
    const key_bytes = 1 + 12 + 16 + 2;
    /// Which of a block's slots hold something, then each of those: its definition, or `custom_base`
    /// for one in a row of its own, its damage and its count.
    const slot_bytes = 4 + 4 + 2;
    const value_bytes = 2 + block_slots * slot_bytes;
    /// The tables of rows by how their keys begin: blocks and definitions, under a column or an
    /// owner's own.
    const Lead = enum(u8) { column_blocks = 1, column_definitions = 2, own_blocks = 3, own_definitions = 4 };

    table: records.Table,
    keys: [records.Table.write_batch_size][key_bytes]u8 = undefined,
    values: [records.Table.write_batch_size][value_bytes]u8 = undefined,
    writes: [records.Table.write_batch_size]records.Write = undefined,
    count: usize = 0,

    /// A row of an owner by its block or slot: null takes it out.
    fn put(self: *Writes, home: u128, owner: u128, kind: enum { block, definition }, number: u16, value: ?[]const u8) !void {
        if (self.count == self.writes.len) try self.flush();
        const key = &self.keys[self.count];
        const lead: Lead = if (home == own) (if (kind == .block) .own_blocks else .own_definitions) else if (kind == .block) .column_blocks else .column_definitions;
        key[0] = @backingInt(lead);
        var at: usize = 1;
        if (home != own) {
            std.mem.writeInt(u96, key[1..13], @intCast(home), .big);
            at = 13;
        }
        std.mem.writeInt(u128, key[at..][0..16], owner, .big);
        std.mem.writeInt(u16, key[at + 16 ..][0..2], number, .big);
        self.writes[self.count] = .{ .key = key[0 .. at + 18], .value = value };
        self.count += 1;
    }

    /// Where the next row put may keep its value.
    fn room(self: *Writes) !*[value_bytes]u8 {
        if (self.count == self.writes.len) try self.flush();
        return &self.values[self.count];
    }

    fn flush(self: *Writes) !void {
        if (self.count > 0) try self.table.putBatch(self.writes[0..self.count]);
        self.count = 0;
    }
};

/// A block as an owner: its place, in a form no uuid has, so that what owns by either never meets.
pub fn blockOwner(world: u32, x: i32, y: i32, z: i32) u128 {
    const height: u24 = @bitCast(@as(i24, @intCast(y)));
    const row: u30 = @bitCast(@as(i30, @intCast(z >> 4)));
    return @as(u128, world) << 96 | @as(u128, @as(u32, @bitCast(x >> 4))) << 64 | @as(u64, 0b11) << 62 | @as(u64, row) << 32 | @as(u32, height) << 8 | @as(u8, @intCast((z & 15) << 4 | (x & 15)));
}

/// The column a block that owns is in, null for any other owner.
fn blockColumn(owner: u128) ?Column {
    if (@as(u2, @truncate(owner >> 62)) != 0b11) return null;
    return .{ .world = @intCast(owner >> 96), .x = @bitCast(@as(u32, @truncate(owner >> 64))), .z = @as(i30, @bitCast(@as(u30, @truncate(owner >> 32)))) };
}

fn subject(column: Column) u128 {
    return Arrivals.column(column.world, column.x, column.z);
}

pub const Inventories = struct {
    pub const id = "lightning_rod:inventories";

    pub const Configuration = struct {
        max_item_bytes: usize = Pages.page_bytes,
        /// Without it every item is custom.
        format: ?Format = null,
        /// Null for a share of the pages of the process, with `guaranteed` always kept for it.
        memory: ?usize = null,

        const guaranteed = 4 * 1024 * 1024;
    };

    pub const Dependencies = struct {
        record_workspaces: *records.Workspaces,
        storage: storage.Space,
        digests: *lightning_rod.Digests,
        memory: ?*lightning_rod.Memory = null,
        /// Whose items come and go with them. Without them any owner is here from its first item on.
        players: ?*players.players.Players = null,
        columns: ?*Columns = null,
    };

    deps: Dependencies,
    config: Configuration,
    pool: Pages.Pool,
    owners: storage.system.HashIndex(Pages, u128, Owner),
    /// The blocks that own something, those of a column together.
    placed: storage.system.Sorted(Pages, u128, void),
    blocks: entities.extras.Records(Block),
    /// Blocks to be written as the tick ends, and owners that then go from memory.
    dirty: Pages.Array(u32),
    leaving: Pages.Array(u128),
    /// The block last looked at, as slots are asked for side by side.
    last: u32 = none,

    /// Custom items' definitions by number, and numbers by the hash of their definition, so one
    /// defined again is the same.
    definitions: storage.system.HashIndex(Pages, u32, Definition),
    hashes: storage.system.HashIndex(Pages, u128, ItemId),
    texts: Texts,
    /// Those that may be held by nothing.
    loose: Pages.Array(ItemId),
    next_custom: ItemId = custom_base,

    writes: Writes,
    column_rows: records.Arriving,
    player_rows: records.Arriving,
    /// The blocks of the edits made together, in `editMany`.
    edited: [128]u32 = undefined,
    /// Who is in each player's slot.
    joined: []u128,
    /// Every slot written, in order, hashed one after another: two runs that move the same items
    /// the same way agree on it.
    writes_hash: u64 = 0,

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
        const Entry = struct { owner: u128, slots: []const u16, target: Target };
        next: ?*Observer = null,
        revision: u64 = 0,
        /// Those watched, sorted by owner, in room for as many as it was made for.
        owners: []Entry = &.{},
        count: usize = 0,

        fn place(self: *const Observer, owner: u128) usize {
            return std.sort.lowerBound(Entry, self.owners[0..self.count], owner, struct {
                fn order(key: u128, entry: Entry) std.math.Order {
                    return std.math.order(key, entry.owner);
                }
            }.order);
        }

        pub fn find(self: *const Observer, owner: u128) ?*Entry {
            const at = self.place(owner);
            return if (at < self.count and self.owners[at].owner == owner) &self.owners[at] else null;
        }

        /// Slots and target storage stay borrowed until unwatch or removal. Mark a bit when changing its slot number.
        pub fn watch(self: *Observer, owner: u128, slots: []const u16, target: Target) void {
            assert(slots.len > 0 and slots.len <= 64 and self.find(owner) == null and self.count < self.owners.len);
            for (slots, 0..) |slot, index| for (slots[0..index]) |previous| assert(slot != previous);
            self.revision += 1;
            const at = self.place(owner);
            std.mem.copyBackwards(Entry, self.owners[at + 1 .. self.count + 1], self.owners[at..self.count]);
            self.owners[at] = .{ .owner = owner, .slots = slots, .target = target };
            self.count += 1;
            target.dirty.* |= @as(u64, std.math.maxInt(u64)) >> @intCast(64 - slots.len);
            if (target.changed) |signal| signal.notify();
        }

        pub fn unwatch(self: *Observer, owner: u128) void {
            self.revision += 1;
            const at = self.place(owner);
            assert(at < self.count and self.owners[at].owner == owner);
            std.mem.copyForwards(Entry, self.owners[at .. self.count - 1], self.owners[at + 1 .. self.count]);
            self.count -= 1;
        }
    };

    pub fn observe(self: *Inventories, allocator: std.mem.Allocator, capacity: usize) !*Observer {
        const observer = try allocator.create(Observer);
        errdefer allocator.destroy(observer);
        observer.* = .{ .next = self.observers };
        observer.owners = try allocator.alloc(Observer.Entry, capacity);
        self.observers = observer;
        return observer;
    }

    /// The slot as it was written, which the slot hash takes in, an item by what it is and not by
    /// its number: null for one retired.
    fn changed(self: *Inventories, slot: Slot, contents: ?Contents) void {
        var hash: std.hash.Wyhash = .init(self.writes_hash);
        hash.update(std.mem.asBytes(&slot.owner));
        hash.update(std.mem.asBytes(&slot.index));
        if (contents) |value| {
            hash.update(std.mem.asBytes(&value.revision));
            if (value.stack) |stack| {
                const definition: u128 = if (isCustom(stack.item.definition)) self.definitions.get(stack.item.definition).?.hash else stack.item.definition;
                hash.update(std.mem.asBytes(&definition));
                hash.update(std.mem.asBytes(&stack.item.damage));
                hash.update(std.mem.asBytes(&stack.count));
            }
        }
        self.writes_hash = hash.final();
        var listener = self.listeners;
        while (listener) |current| : (listener = current.next) current.function(current.context, slot);
        var next = self.observers;
        while (next) |observer| : (next = observer.next) {
            if (observer.find(slot.owner)) |entry| {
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

    pub fn init(allocator: std.mem.Allocator, _: std.Io, config: Configuration, deps: Dependencies) !*Inventories {
        if (config.max_item_bytes == 0 or config.max_item_bytes > Pages.page_bytes) return error.InvalidArgument;
        const self = try allocator.create(Inventories);
        const table: records.Table = .init(deps.storage, deps.record_workspaces.resources);
        self.* = .{
            .deps = deps,
            .config = config,
            .pool = undefined,
            .owners = undefined,
            .placed = undefined,
            .blocks = undefined,
            .dirty = undefined,
            .leaving = undefined,
            .definitions = undefined,
            .hashes = undefined,
            .texts = undefined,
            .loose = undefined,
            .writes = .{ .table = table },
            .column_rows = try deps.record_workspaces.columns.bring(table, .column, &.{ @backingInt(Writes.Lead.column_blocks), @backingInt(Writes.Lead.column_definitions) }),
            .player_rows = try deps.record_workspaces.players.bring(table, .uuid_big, &.{ @backingInt(Writes.Lead.own_blocks), @backingInt(Writes.Lead.own_definitions) }),
            .joined = try allocator.alloc(u128, if (deps.players) |held| held.records.len else 0),
        };
        try self.pool.begin(allocator, .{ .name = "inventories", .fixed = config.memory, .shared = if (deps.memory) |memory| try memory.pages() else null, .guaranteed = Configuration.guaranteed });
        errdefer self.pool.leave();
        self.owners = try .init(allocator, &self.pool);
        self.placed = try .init(allocator, &self.pool);
        self.blocks = try .init(allocator, &self.pool);
        self.dirty = try .init(allocator, &self.pool);
        self.leaving = try .init(allocator, &self.pool);
        self.definitions = try .init(allocator, &self.pool);
        self.hashes = try .init(allocator, &self.pool);
        self.texts = .{ .pages = try .init(allocator, &self.pool) };
        self.loose = try .init(allocator, &self.pool);
        try deps.digests.register(.init(Inventories, self, id, digest));
        if (deps.players) |held| try held.observePresence(Inventories, self, presence);
        if (deps.columns) |columns| try columns.follow(.init(Inventories, self, columnsLeft, columnsCame));
        return self;
    }

    pub fn close(self: *Inventories, _: *lightning_rod.Closing) void {
        self.pool.leave();
    }

    /// Every slot as written.
    pub fn digest(self: *Inventories) !u64 {
        return self.writes_hash;
    }

    // Who is here.

    fn presence(self: *Inventories, events: []const sessions.Event) !void {
        for (events) |event| switch (event) {
            .joined => |joined| {
                self.joined[joined.handle.index] = joined.uuid;
                try self.arrived(joined.uuid);
            },
            .left => |handle| try self.leave(self.joined[handle.index]),
            else => {},
        };
    }

    /// A player is here, whose rows came.
    pub fn arrived(self: *Inventories, uuid: u128) !void {
        assert((try self.settle(uuid, own)).first == none);
        try self.load(own, self.player_rows.rows(uuid, 0), self.player_rows.rows(uuid, 1));
    }

    pub fn columnsCame(self: *Inventories, columns: []const Column) !void {
        for (columns) |column| {
            const home = subject(column);
            try self.load(home, self.column_rows.rows(home, 0), self.column_rows.rows(home, 1));
        }
    }

    fn columnsLeft(self: *Inventories, changes: []const domains.domains.Domains.View.Change) !void {
        for (changes) |change| try self.columnLeft(change.column);
    }

    /// The blocks of a column that own something go with it.
    pub fn columnLeft(self: *Inventories, column: Column) !void {
        const from = blockOwner(column.world, column.x * 16, 0, column.z * 16) >> 32;
        while (self.placed.first(from << 32)) |held| {
            if (held.key >> 32 != from) break;
            _ = self.placed.remove(held.key);
            try self.leave(held.key);
        }
    }

    /// An owner here from now on, one that was not being empty.
    fn settle(self: *Inventories, owner: u128, home: u128) !*Owner {
        const found = try self.owners.getOrAdd(owner);
        if (!found.existing) {
            found.value.* = .{ .home = home, .first = none };
            errdefer _ = self.owners.remove(owner);
            if (blockColumn(owner) != null) _ = try self.placed.add(owner, {});
        }
        return found.value;
    }

    /// An entity's items are kept under the column it is in, from where it is made and wherever it
    /// moves. It holds nothing before.
    pub fn place(self: *Inventories, owner: u128, column: Column) !void {
        const home = subject(column);
        const held = try self.settle(owner, home);
        if (held.home == home) return;
        const old = held.home;
        held.home = home;
        var at = held.first;
        while (at != none) {
            const block = self.blocks.at(at);
            if (block.kept) try self.writes.put(old, owner, .block, block.number, null);
            var kept = block.kept_definitions;
            while (kept != 0) : (kept &= kept - 1) try self.writes.put(old, owner, .definition, block.number * block_slots + @ctz(kept), null);
            block.kept = false;
            block.kept_definitions = 0;
            block.defined = block.held;
            // One changed since is written as the tick ends.
            if (!block.dirty) try self.write(home, block);
            at = block.next;
        }
        try self.writes.flush();
    }

    /// An owner goes from memory as the tick ends, once what it holds is written.
    pub fn leave(self: *Inventories, owner: u128) !void {
        _ = try self.leaving.append(owner);
    }

    /// The owner of an empty slot is gone for good.
    pub fn retire(self: *Inventories, slot: Slot) !void {
        assert((try self.get(slot)).stack == null);
        self.changed(slot, null);
        try self.leave(slot.owner);
    }

    /// Rows that came. An owner here already moved since, its rows on their way as it did, and
    /// stays as it is.
    fn load(self: *Inventories, home: u128, blocks: Arrivals.Rows, definitions: Arrivals.Rows) !void {
        const begin: usize = if (home == own) 1 else 13;
        var rows = blocks;
        var defined = definitions;
        var ahead = defined.next();
        var owner: ?u128 = null;
        var skipped = false;
        while (rows.next()) |row| {
            if (row.key.len != begin + 18 or row.value.len < 2) return error.CorruptInventory;
            const of = std.mem.readInt(u128, row.key[begin..][0..16], .big);
            const number = std.mem.readInt(u16, row.key[begin + 16 ..][0..2], .big);
            if (owner != of) {
                skipped = if (self.owners.get(of)) |held| held.first != none else false;
                owner = of;
            }
            if (skipped) continue;
            const held = std.mem.readInt(u16, row.value[0..2], .little);
            if (held == 0 or number > std.math.maxInt(u16) / block_slots or row.value.len != 2 + @as(usize, @popCount(held)) * Writes.slot_bytes) return error.CorruptInventory;
            const block = self.blocks.at(try self.addBlock(try self.settle(of, home), of, number));
            block.kept = true;
            var rest = row.value[2..];
            var left = held;
            while (left != 0) : (left &= left - 1) {
                const at: u4 = @intCast(@ctz(left));
                var definition = std.mem.readInt(u32, rest[0..4], .little);
                const damage: Damage = @fromBackingInt(@intCast(std.mem.readInt(u32, rest[4..8], .little)));
                const count = std.mem.readInt(u16, rest[8..10], .little);
                rest = rest[Writes.slot_bytes..];
                if (count == 0 or damage != .none and @backingInt(damage) > std.math.maxInt(i32)) return error.CorruptInventory;
                if (isCustom(definition)) {
                    var key: [18]u8 = row.key[begin..][0..18].*;
                    std.mem.writeInt(u16, key[16..18], number * block_slots + at, .big);
                    while (ahead) |found| : (ahead = defined.next()) {
                        if (found.key.len != row.key.len) return error.CorruptInventory;
                        if (std.mem.order(u8, found.key[begin..], &key) != .lt) break;
                    }
                    const found = ahead orelse return error.CorruptInventory;
                    if (!std.mem.eql(u8, found.key[begin..], &key)) return error.CorruptInventory;
                    definition = try self.defineItem(&.{found.value});
                    block.kept_definitions |= bit(at);
                }
                block.items[at] = .{ .definition = definition, .damage = damage };
                block.counts[at] = count;
                block.held |= bit(at);
                self.use(definition, 1);
            }
        }
    }

    // Items.

    /// A plain item's kind, if the definition is one's.
    fn plainKind(self: *const Inventories, definition: []const u8) ?u32 {
        const format = self.config.format orelse return null;
        if (definition.len > plain_bytes) return null;
        return format.kindOf(definition);
    }

    /// Definitions are immutable canonical bytes. A plain one is its kind; a custom one is the same
    /// id as often as it is defined while anything holds it, and until the tick ends.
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
        var hashed: [16]u8 = undefined;
        hash.final(&hashed);
        const key = std.mem.readInt(u128, &hashed, .little);
        const known = try self.hashes.getOrAdd(key);
        if (known.existing) return known.value.*;
        errdefer _ = self.hashes.remove(key);
        if (self.next_custom == std.math.maxInt(ItemId)) return error.ItemIdsExhausted;
        const item = self.next_custom;
        const bytes = try self.texts.take(length);
        errdefer self.texts.give(bytes);
        var rest = self.texts.read(bytes);
        for (parts) |part| {
            @memcpy(rest[0..part.len], part);
            rest = rest[part.len..];
        }
        // Held by nothing yet: it goes as the tick ends unless something takes it.
        _ = try self.loose.append(item);
        errdefer self.loose.pop();
        (try self.definitions.getOrAdd(item)).value.* = .{ .hash = key, .loose = true, .bytes = bytes };
        known.value.* = item;
        self.next_custom += 1;
        return item;
    }

    pub fn itemView(self: *Inventories, item: ItemId) !ItemView {
        if (isCustom(item)) return .{ .custom = self.texts.read((self.definitions.get(item) orelse return error.UnknownItem).bytes) };
        const format = self.config.format orelse return error.UnknownItem;
        var view: ItemView = .{};
        view.plain_len = @intCast(format.definition(item, &view.plain).len);
        return view;
    }

    /// Slots began or stopped to hold an item.
    fn use(self: *Inventories, item: ItemId, change: i32) void {
        if (!isCustom(item)) return;
        const definition = self.definitions.get(item).?;
        definition.uses = @intCast(@as(i64, definition.uses) + change);
    }

    // Slots.

    fn blockOf(self: *Inventories, slot: Slot) !?*Block {
        const number = slot.index / block_slots;
        if (self.last != none) {
            const block = self.blocks.at(self.last);
            if (block.owner == slot.owner and block.number == number) return block;
        }
        const owner = self.owners.get(slot.owner) orelse {
            if (blockColumn(slot.owner)) |column| if (self.deps.columns) |columns| if (!columns.loaded(column)) return error.InventoryAway;
            return null;
        };
        var at = owner.first;
        while (at != none) {
            const block = self.blocks.at(at);
            if (block.number == number) {
                self.last = at;
                return block;
            }
            at = block.next;
        }
        return null;
    }

    /// As `blockOf`, for one about to be written. Whoever holds an item is here: a block's column is
    /// loaded, a player joined, and an entity was placed.
    fn blockFor(self: *Inventories, slot: Slot) !u32 {
        if (try self.blockOf(slot)) |_| return self.last;
        const owner = self.owners.get(slot.owner) orelse owner: {
            const home = if (blockColumn(slot.owner)) |column| subject(column) else if (self.deps.players == null) own else return error.InventoryAway;
            break :owner try self.settle(slot.owner, home);
        };
        return self.addBlock(owner, slot.owner, slot.index / block_slots);
    }

    fn addBlock(self: *Inventories, owner: *Owner, of: u128, number: u16) !u32 {
        const at = try self.blocks.add(.{ .owner = of, .number = number, .next = owner.first });
        owner.first = at;
        self.last = at;
        return at;
    }

    pub fn get(self: *Inventories, slot: Slot) !Contents {
        const block = try self.blockOf(slot) orelse return .{};
        const at: u4 = @intCast(slot.index % block_slots);
        return .{ .stack = block.stack(at), .revision = block.revisions[at] };
    }

    pub fn getMany(self: *Inventories, slots: []const Slot, contents: []Contents) !void {
        for (slots, contents) |slot, *value| value.* = try self.get(slot);
    }

    /// Validates every revision before changing any slot. Slots must be distinct.
    pub fn editMany(self: *Inventories, edits: []const Edit) !bool {
        if (edits.len > self.edited.len) return error.WorkingSetTooLarge;
        const blocks = self.edited[0..edits.len];
        for (edits, blocks, 0..) |edit, *block, index| {
            for (edits[0..index]) |previous| assert(!std.meta.eql(previous.slot, edit.slot));
            if (edit.stack) |stack| {
                if (stack.count == 0) return error.InvalidArgument;
                if (isCustom(stack.item.definition) and self.definitions.get(stack.item.definition) == null) return error.UnknownItem;
            }
            if ((try self.get(edit.slot)).revision != edit.revision) return false;
            if (edit.revision == std.math.maxInt(u32)) return error.RevisionExhausted;
            block.* = try self.blockFor(edit.slot);
        }
        for (edits, blocks) |edit, index| try self.put(self.blocks.at(index), index, edit);
        return true;
    }

    fn put(self: *Inventories, block: *Block, index: u32, edit: Edit) !void {
        const at: u4 = @intCast(edit.slot.index % block_slots);
        const old = block.stack(at);
        if (!block.dirty) {
            _ = try self.dirty.append(index);
            block.dirty = true;
        }
        const before = if (old) |stack| stack.item.definition else null;
        const after = if (edit.stack) |stack| stack.item.definition else null;
        if (before != after) {
            if (after) |item| self.use(item, 1);
            if (before) |item| try self.unuse(item);
            block.defined |= bit(at);
        }
        if (edit.stack) |stack| {
            block.items[at] = stack.item;
            block.counts[at] = stack.count;
            block.held |= bit(at);
        } else block.held &= ~bit(at);
        block.revisions[at] += 1;
        self.changed(edit.slot, .{ .stack = edit.stack, .revision = block.revisions[at] });
    }

    /// A slot no longer holds an item: once none does it goes as the tick ends.
    fn unuse(self: *Inventories, item: ItemId) !void {
        self.use(item, -1);
        if (!isCustom(item)) return;
        const definition = self.definitions.get(item).?;
        if (definition.uses != 0 or definition.loose) return;
        _ = try self.loose.append(item);
        definition.loose = true;
    }

    pub fn set(self: *Inventories, slot: Slot, expected_revision: u64, stack: ?Stack) !bool {
        return self.editMany(&.{.{ .slot = slot, .revision = expected_revision, .stack = stack }});
    }

    pub fn move(self: *Inventories, request: Move) !MoveResult {
        if (std.meta.eql(request.from, request.to) or request.count == 0 or request.maximum_stack == 0) return error.InvalidArgument;
        const source = try self.get(request.from);
        const destination = try self.get(request.to);
        if (source.revision != request.from_revision or destination.revision != request.to_revision) return .stale;
        const existing = source.stack orelse return .empty;
        if (existing.count < request.count) return .empty;
        const there = if (destination.stack) |stack| there: {
            if (!Stack.sameItem(existing, stack)) return .incompatible;
            break :there stack.count;
        } else 0;
        if (there > request.maximum_stack or request.count > request.maximum_stack - there) return .full;
        const moved = try self.editMany(&.{
            .{ .slot = request.from, .revision = source.revision, .stack = if (existing.count == request.count) null else .{ .item = existing.item, .count = existing.count - request.count } },
            .{ .slot = request.to, .revision = destination.revision, .stack = .{ .item = existing.item, .count = there + request.count } },
        });
        assert(moved);
        return .moved;
    }

    // The store.

    fn write(self: *Inventories, home: u128, block: *Block) !void {
        if (block.held != 0) {
            const value = try self.writes.room();
            std.mem.writeInt(u16, value[0..2], block.held, .little);
            var length: usize = 2;
            var left = block.held;
            while (left != 0) : (left &= left - 1) {
                const at: u4 = @intCast(@ctz(left));
                std.mem.writeInt(u32, value[length..][0..4], @min(block.items[at].definition, custom_base), .little);
                std.mem.writeInt(u32, value[length + 4 ..][0..4], @backingInt(block.items[at].damage), .little);
                std.mem.writeInt(u16, value[length + 8 ..][0..2], block.counts[at], .little);
                length += Writes.slot_bytes;
            }
            try self.writes.put(home, block.owner, .block, block.number, value[0..length]);
        } else if (block.kept) try self.writes.put(home, block.owner, .block, block.number, null);
        block.kept = block.held != 0;
        while (block.defined != 0) : (block.defined &= block.defined - 1) {
            const at: u4 = @intCast(@ctz(block.defined));
            const number = block.number * block_slots + at;
            if (block.held & bit(at) != 0 and isCustom(block.items[at].definition)) {
                try self.writes.put(home, block.owner, .definition, number, self.texts.read(self.definitions.get(block.items[at].definition).?.bytes));
                block.kept_definitions |= bit(at);
            } else if (block.kept_definitions & bit(at) != 0) {
                try self.writes.put(home, block.owner, .definition, number, null);
                block.kept_definitions &= ~bit(at);
            }
        }
        block.dirty = false;
    }

    /// What changed is written, owners that left go from memory, and with them the items nothing
    /// holds: one defined again later is given a new number.
    pub fn checkpoint(self: *Inventories) !void {
        errdefer self.deps.storage.fail();
        for (0..self.dirty.len) |at| {
            const block = self.blocks.at(self.dirty.at(at).*);
            try self.write(self.owners.get(block.owner).?.home, block);
        }
        try self.writes.flush();
        self.dirty.reset();
        for (0..self.leaving.len) |index| {
            const owner = self.owners.remove(self.leaving.at(index).*) orelse continue;
            if (blockColumn(self.leaving.at(index).*) != null) _ = self.placed.remove(self.leaving.at(index).*);
            var at = owner.first;
            while (at != none) {
                const block = self.blocks.at(at);
                const next = block.next;
                var left = block.held;
                while (left != 0) : (left &= left - 1) try self.unuse(block.items[@ctz(left)].definition);
                self.blocks.remove(at);
                at = next;
            }
        }
        self.leaving.reset();
        self.last = none;
        for (0..self.loose.len) |at| {
            const item = self.loose.at(at).*;
            const definition = self.definitions.get(item).?;
            definition.loose = false;
            if (definition.uses != 0) continue;
            _ = self.hashes.remove(definition.hash);
            self.texts.give(definition.bytes);
            _ = self.definitions.remove(item);
        }
        self.loose.reset();
    }
};
