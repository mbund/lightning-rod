const std = @import("std");
const lightning_rod = @import("lightning_rod");
const records = @import("records");
const inventories = @import("inventories");
const storage = @import("storage");
const entities = @import("entities");

const testing = std.testing;
const DeterministicIo = storage.system.DeterministicIo;
const Inventories = inventories.Inventories;
const Column = entities.Column;
const Slot = inventories.Slot;

/// Plain items are "plain" and a digit.
const format: inventories.Format = .{ .definition = plainDefinition, .kindOf = plainKind };

fn plainDefinition(kind: u32, output: *[inventories.plain_bytes]u8) []const u8 {
    return std.fmt.bufPrint(output, "plain{d}", .{kind}) catch unreachable;
}

fn plainKind(definition: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, definition, "plain")) return null;
    return std.fmt.parseInt(u32, definition["plain".len..], 10) catch null;
}

/// A store whose keeper the test steps, and the inventories on it.
const World = struct {
    arena: std.heap.ArenaAllocator,
    store: storage.Store,
    keeper: *records.Keeper,
    workspaces: *records.Workspaces,
    digests: lightning_rod.Digests,
    inventory: *Inventories,

    fn open(self: *World, io: std.Io) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        self.store = try .init(allocator, io, .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = 4096 });
        errdefer self.store.deinit();
        self.keeper = try .open(allocator, io, &self.store, .{ .ring_bytes = 1024 * 1024 });
        self.workspaces = try .init(allocator, io, .{});
        self.digests = .{};
        self.inventory = try .init(allocator, io, .{ .format = format }, .{ .storage = try self.store.openSpace(Inventories.id), .record_workspaces = self.workspaces, .digests = &self.digests });
    }

    fn start(self: *World) !void {
        try self.keeper.start();
    }

    /// Its files are left as a crash would find them, or as a clean stop leaves them.
    fn close(self: *World, how: enum { crash, stop }) !void {
        if (how == .crash) self.keeper.abandon() else self.keeper.stop();
        if (how == .stop) try self.keeper.check();
        self.workspaces.closeArrivals();
        self.inventory.pool.leave();
        self.keeper.close();
        self.workspaces.resources.deinit();
        self.store.deinit();
        self.arena.deinit();
    }

    fn commit(self: *World, tick: u64) !void {
        try self.inventory.checkpoint();
        _ = try self.store.commit(tick);
    }
};

const Kind = enum { player, block, entity };

/// What may be in a slot, by what it is, not by its number.
const texts = [_][]const u8{ "plain1", "plain2", "a sword named Sting", &@as([3000]u8, @splat('w')), &@as([54000]u8, @splat('s')) };

const Held = struct { text: u8, damage: inventories.Damage, count: u16 };

/// The test's own list: what each holder has, with nothing asked of the inventories.
const List = struct {
    const holders_max = 24;
    const slots_max = 40;

    const Holder = struct {
        owner: u128 = 0,
        kind: Kind = .player,
        /// Where a block is and where an entity is now.
        column: u8 = 0,
        alive: bool = false,
        slots: [slots_max]?Held = @splat(null),
    };

    holders: [holders_max]Holder = @splat(.{}),

    fn count(self: *const List, text: usize) u64 {
        var sum: u64 = 0;
        for (&self.holders) |*holder| for (holder.slots) |slot| if (slot) |held| {
            if (held.text == text) sum += held.count;
        };
        return sum;
    }
};

const columns = [_]Column{ .{ .world = 0, .x = 0, .z = 0 }, .{ .world = 0, .x = -1, .z = 5 }, .{ .world = 1, .x = 0, .z = -7 }, .{ .world = 1, .x = 1 << 20, .z = -(1 << 20) } };

const player_count = 4;
const block_count = 8;

/// Slot numbers next to each other and far apart, on both sides of a block's end.
fn numberOf(at: usize) u16 {
    return @intCast(if (at < 36) at else 65535 - (at - 36) * 16);
}

/// Every row of the store as a list of what each holder has: each holder once and in one place,
/// each definition beside the slot it is of, and nothing left over.
fn expectStored(world: *World, list: *const List) !void {
    const table = world.inventory.writes.table;
    var after: [64]u8 = undefined;
    var cursor: records.ScanCursor = .{ .after = &after };
    const value = try testing.allocator.alloc(u8, 65536);
    defer testing.allocator.free(value);
    var key: [64]u8 = undefined;
    var found: [texts.len]u64 = @splat(0);
    var rows: std.AutoHashMapUnmanaged(struct { u128, u16 }, void) = .empty;
    defer rows.deinit(testing.allocator);
    var customs: usize = 0;
    var definitions: usize = 0;
    var more = true;
    while (more) {
        var entries = [_]records.ScanEntry{.{ .key = &key, .value = value }};
        const result = try table.scan(&cursor, &entries);
        more = result.more;
        if (result.count == 0) break;
        const row = entries[0];
        const begin = row.key_len - 18;
        const owner = std.mem.readInt(u128, key[begin..][0..16], .big);
        const number = std.mem.readInt(u16, key[begin + 16 ..][0..2], .big);
        const holder = for (&list.holders) |*holder| {
            if (holder.alive and holder.owner == owner) break holder;
        } else return error.RowOfNobody;
        if (holder.kind == .player) try testing.expectEqual(1, begin) else {
            const column = columns[holder.column];
            const at = records.Arrivals.column(column.world, column.x, column.z);
            try testing.expectEqual(at, std.mem.readInt(u96, key[1..13], .big));
        }
        const slotOf = struct {
            fn find(of: *const List.Holder, index: u16) ?Held {
                return for (of.slots, 0..) |held, at| {
                    if (numberOf(at) == index) break held;
                } else null;
            }
        }.find;
        if (key[0] % 2 == 0) {
            definitions += 1;
            const held = slotOf(holder, number) orelse return error.DefinitionOfNothing;
            try testing.expectEqualStrings(texts[held.text], value[0..row.value_len]);
            continue;
        }
        // One holder's slots under two columns would be its items twice.
        try testing.expect(!(try rows.getOrPut(testing.allocator, .{ owner, number })).found_existing);
        const mask = std.mem.readInt(u16, value[0..2], .little);
        var at: usize = 2;
        for (0..16) |index| {
            const held = slotOf(holder, number * 16 + @as(u16, @intCast(index)));
            try testing.expectEqual(held != null, mask >> @intCast(index) & 1 != 0);
            const wanted = held orelse continue;
            const kind = plainKind(texts[wanted.text]);
            customs += @intFromBool(kind == null);
            try testing.expectEqual(kind orelse inventories.custom_base, std.mem.readInt(u32, value[at..][0..4], .little));
            try testing.expectEqual(@backingInt(wanted.damage), std.mem.readInt(u32, value[at + 4 ..][0..4], .little));
            try testing.expectEqual(wanted.count, std.mem.readInt(u16, value[at + 8 ..][0..2], .little));
            found[wanted.text] += wanted.count;
            at += 10;
        }
        try testing.expectEqual(at, row.value_len);
    }
    try testing.expectEqual(customs, definitions);
    for (found, 0..) |sum, text| try testing.expectEqual(list.count(text), sum);
}

/// Players, blocks and entities holding items, moved between them as they come, go, move from
/// column to column and end, through ticks a keeper takes at its own pace.
const Run = struct {
    const Presence = union(enum) { away, coming: u64, here };

    random: std.Random,
    list: List = .{},
    /// What the list was as each tick ended, for a crash to be held to.
    lists: std.ArrayList(List) = .empty,
    players: [player_count]Presence = @splat(.away),
    columns: [columns.len]Presence = @splat(.away),
    next_entity: u64 = 1,

    fn init(random: std.Random) !Run {
        var self: Run = .{ .random = random };
        for (self.list.holders[0..player_count], 0..) |*holder, at| holder.* = .{ .owner = @as(u128, 0x4000_8000_0000_0000_0000) | at, .alive = true };
        for (self.list.holders[player_count..][0..block_count], 0..) |*holder, at| {
            const column: u8 = @intCast(at % columns.len);
            const place = columns[column];
            holder.* = .{ .kind = .block, .column = column, .alive = true, .owner = inventories.blockOwner(place.world, place.x * 16 + 15, @as(i32, @intCast(at)) * 40 - 64, place.z * 16 + @as(i32, @intCast(at))) };
        }
        try self.lists.append(testing.allocator, self.list);
        return self;
    }

    fn deinit(self: *Run) void {
        self.lists.deinit(testing.allocator);
    }

    fn below(self: *Run, limit: usize) usize {
        return self.random.uintLessThan(usize, limit);
    }

    fn present(self: *const Run, at: usize) bool {
        const holder = &self.list.holders[at];
        if (!holder.alive) return false;
        return if (holder.kind == .player) self.players[at] == .here else self.columns[holder.column] == .here;
    }

    /// Anyone here.
    fn any(self: *Run) ?usize {
        for (0..16) |_| {
            const at = self.below(List.holders_max);
            if (self.present(at)) return at;
        }
        return null;
    }

    fn slotOf(self: *const Run, at: usize, index: usize) Slot {
        return .{ .owner = self.list.holders[at].owner, .index = numberOf(index) };
    }

    fn stackOf(world: *World, held: ?Held) !?inventories.Stack {
        const wanted = held orelse return null;
        const text = texts[wanted.text];
        const middle = text.len / 2;
        return .{ .item = .{ .definition = try world.inventory.defineItem(&.{ text[0..middle], text[middle..] }), .damage = wanted.damage }, .count = wanted.count };
    }

    /// What someone here has is what the list says, by what each item is.
    fn expectHolds(self: *Run, world: *World, at: usize) !void {
        for (self.list.holders[at].slots, 0..) |held, index| {
            const contents = try world.inventory.get(self.slotOf(at, index));
            try testing.expectEqual(held != null, contents.stack != null);
            const wanted = held orelse continue;
            try testing.expectEqual(wanted.count, contents.stack.?.count);
            try testing.expectEqual(wanted.damage, contents.stack.?.item.damage);
            const view = try world.inventory.itemView(contents.stack.?.item.definition);
            try testing.expectEqualStrings(texts[wanted.text], view.read());
        }
    }

    fn arrive(self: *Run, world: *World) !void {
        world.workspaces.players.take();
        world.workspaces.columns.take();
        for (&self.players, 0..) |*presence, at| switch (presence.*) {
            .coming => |number| if (world.workspaces.players.arrived(number)) {
                try world.inventory.arrived(self.list.holders[at].owner);
                presence.* = .here;
                try self.expectHolds(world, at);
            },
            else => {},
        };
        for (&self.columns, 0..) |*presence, column| switch (presence.*) {
            .coming => |number| if (world.workspaces.columns.arrived(number)) {
                try world.inventory.columnsCame(&.{columns[column]});
                presence.* = .here;
                for (&self.list.holders, 0..) |*holder, at| {
                    if (!holder.alive or holder.kind == .player or holder.column != column) continue;
                    if (holder.kind == .entity) try world.inventory.place(holder.owner, columns[column]);
                    try self.expectHolds(world, at);
                }
            },
            else => {},
        };
    }

    fn ask(self: *Run, world: *World, everyone: bool) !void {
        for (&self.players, 0..) |*presence, at| if (presence.* == .away and (everyone or self.below(4) == 0)) {
            presence.* = .{ .coming = world.workspaces.players.ask(self.list.holders[at].owner).? };
        };
        for (&self.columns, columns) |*presence, column| if (presence.* == .away and (everyone or self.below(4) == 0)) {
            presence.* = .{ .coming = world.workspaces.columns.ask(records.Arrivals.column(column.world, column.x, column.z)).? };
        };
        try world.workspaces.players.send();
        try world.workspaces.columns.send();
    }

    fn act(self: *Run, world: *World) !void {
        const inventory = world.inventory;
        switch (self.below(100)) {
            // Something made, used up or worn, whatever was there.
            0...24 => {
                const at = self.any() orelse return;
                const index = self.below(List.slots_max);
                const held: ?Held = if (self.below(4) == 0) null else .{ .text = @intCast(self.below(texts.len)), .damage = if (self.below(2) == 0) .none else .of(@intCast(self.below(100))), .count = @intCast(1 + self.below(64)) };
                const slot = self.slotOf(at, index);
                try testing.expect(try inventory.set(slot, (try inventory.get(slot)).revision, try stackOf(world, held)));
                self.list.holders[at].slots[index] = held;
            },
            // Two slots of anyone changed for each other.
            25...59 => {
                const a = self.any() orelse return;
                const b = self.any() orelse return;
                const at = self.below(List.slots_max);
                const to = self.below(List.slots_max);
                if (a == b and at == to) return;
                const slots = [_]Slot{ self.slotOf(a, at), self.slotOf(b, to) };
                var contents: [2]inventories.Contents = undefined;
                try inventory.getMany(&slots, &contents);
                try testing.expect(try inventory.editMany(&.{
                    .{ .slot = slots[0], .revision = contents[0].revision, .stack = contents[1].stack },
                    .{ .slot = slots[1], .revision = contents[1].revision, .stack = contents[0].stack },
                }));
                std.mem.swap(?Held, &self.list.holders[a].slots[at], &self.list.holders[b].slots[to]);
            },
            // Some of a stack moved onto another or into an empty slot, where they go together.
            60...84 => {
                const a = self.any() orelse return;
                const b = self.any() orelse return;
                const at = self.below(List.slots_max);
                const to = self.below(List.slots_max);
                const from = &self.list.holders[a].slots[at];
                const onto = &self.list.holders[b].slots[to];
                if (from == onto) return;
                const held = from.* orelse return;
                const count: u16 = @intCast(1 + self.below(held.count));
                const there: u16 = if (onto.*) |other| other.count else 0;
                const wanted: inventories.MoveResult = if (onto.* != null and (onto.*.?.text != held.text or onto.*.?.damage != held.damage)) .incompatible else if (there + count > 64) .full else .moved;
                const result = try inventory.move(.{ .from = self.slotOf(a, at), .to = self.slotOf(b, to), .count = count, .from_revision = (try inventory.get(self.slotOf(a, at))).revision, .to_revision = (try inventory.get(self.slotOf(b, to))).revision, .maximum_stack = 64 });
                try testing.expectEqual(wanted, result);
                if (result != .moved) return;
                from.* = if (count == held.count) null else .{ .text = held.text, .damage = held.damage, .count = held.count - count };
                onto.* = .{ .text = held.text, .damage = held.damage, .count = there + count };
            },
            // An entity made, moved to another column, or gone with all it holds.
            85...89 => for (&self.list.holders) |*holder| {
                const column = self.below(columns.len);
                if (holder.alive or self.columns[column] != .here) continue;
                holder.* = .{ .kind = .entity, .column = @intCast(column), .alive = true, .owner = @as(u128, 0x4000_9000_0000_0000_0000) | self.next_entity };
                self.next_entity += 1;
                try inventory.place(holder.owner, columns[column]);
                break;
            },
            90...94 => {
                const at = self.any() orelse return;
                const column = self.below(columns.len);
                const holder = &self.list.holders[at];
                if (holder.kind != .entity or self.columns[column] != .here) return;
                try inventory.place(holder.owner, columns[column]);
                holder.column = @intCast(column);
            },
            95...96 => {
                const at = self.any() orelse return;
                const holder = &self.list.holders[at];
                if (holder.kind != .entity) return;
                for (&holder.slots, 0..) |*held, index| if (held.* != null) {
                    const slot = self.slotOf(at, index);
                    try testing.expect(try inventory.set(slot, (try inventory.get(slot)).revision, null));
                    held.* = null;
                };
                try inventory.retire(self.slotOf(at, 0));
                holder.alive = false;
            },
            // A player leaves, or a column with all in it.
            97...98 => {
                const at = self.below(player_count);
                if (self.players[at] != .here) return;
                try inventory.leave(self.list.holders[at].owner);
                self.players[at] = .away;
            },
            else => {
                const column = self.below(columns.len);
                if (self.columns[column] != .here) return;
                try inventory.columnLeft(columns[column]);
                for (&self.list.holders) |*holder| if (holder.alive and holder.kind == .entity and holder.column == column) try inventory.leave(holder.owner);
                self.columns[column] = .away;
            },
        }
    }

    fn tick(self: *Run, world: *World) !void {
        try self.arrive(world);
        for (0..self.below(12)) |_| try self.act(world);
        if (self.any()) |at| try self.expectHolds(world, at);
        const number = self.lists.items.len;
        try world.commit(number);
        try self.lists.append(testing.allocator, self.list);
        try self.ask(world, false);
        world.workspaces.release();
        // The keeper is behind as often as not.
        for (0..self.below(20)) |_| if (!world.keeper.step(1)) break;
        try world.keeper.check();
    }

    /// Another process begins: nobody is here, and what the store holds is what the list was at
    /// the tick it was left at.
    fn restarted(self: *Run, world: *World) !void {
        const held: usize = @intCast(world.store.lastTick());
        self.list = self.lists.items[held];
        self.lists.shrinkRetainingCapacity(held + 1);
        self.players = @splat(.away);
        self.columns = @splat(.away);
        try expectStored(world, &self.list);
        try world.start();
        // Everyone comes back, and has what they had.
        try self.ask(world, true);
        while (world.keeper.step(1)) {}
        try world.keeper.check();
        try self.arrive(world);
        for (self.players) |presence| try testing.expect(presence == .here);
        for (self.columns) |presence| try testing.expect(presence == .here);
        world.workspaces.release();
    }
};

test "no item is lost or doubled as its holders come, go, restart and crash" {
    // LR_RUNS, as first-last, asks for more than the suite has time for, in as many processes as wanted.
    const asked = testing.environ.getPosix("LR_RUNS");
    var seeds: [2]usize = .{ 0, 11 };
    if (asked) |text| {
        const dash = std.mem.indexOfScalar(u8, text, '-') orelse return error.InvalidRuns;
        seeds = .{ try std.fmt.parseInt(usize, text[0..dash], 10), try std.fmt.parseInt(usize, text[dash + 1 ..], 10) };
    }
    for (seeds[0]..seeds[1] + 1) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        if (asked != null) std.debug.print("sequence {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var run: Run = try .init(random);
        defer run.deinit();
        // Every disk after is an image of this one.
        var first: DeterministicIo = try .init(testing.allocator, .{ .bounds = .{ .disks_max = 8 } });
        defer first.deinit();
        var disk = first.disk.image(.{ .mode = .persist, .power = false });
        defer disk.release();
        for (0..8) |round| {
            var deterministic: DeterministicIo = try .init(testing.allocator, .{ .seed = seed * 100 + round, .disk = disk.image(.{ .mode = .persist, .power = false }) });
            defer deterministic.deinit();
            var world: World = undefined;
            try world.open(deterministic.io());
            try run.restarted(&world);
            for (0..60) |_| try run.tick(&world);
            if (random.boolean()) {
                const last = run.lists.items.len - 1;
                try world.close(.stop);
                disk.release();
                disk = deterministic.disk.image(.{ .mode = .persist, .power = false });
                try testing.expectEqual(last, try reopened(&run, disk, last));
            } else {
                const durable = world.store.durableTick();
                const modes = std.enums.values(storage.system.SimulatedDisk.Mode);
                disk.release();
                disk = deterministic.disk.image(.{ .mode = modes[random.uintLessThan(usize, modes.len)], .seed = random.int(u64) });
                try world.close(.crash);
                _ = try reopened(&run, disk, durable);
            }
        }
    }
}

/// The tick a server that opens these files goes on from. It may be before the one called durable,
/// as ticks without rows are never synced, but holds every item that one did.
fn reopened(run: *const Run, disk: *storage.system.SimulatedDisk, durable: usize) !usize {
    var looked: DeterministicIo = try .init(testing.allocator, .{ .disk = disk.image(.{ .mode = .persist, .power = false }) });
    defer looked.deinit();
    var world: World = undefined;
    try world.open(looked.io());
    const tick: usize = @intCast(world.store.lastTick());
    try expectStored(&world, &run.lists.items[@max(tick, durable)]);
    world.keeper.close();
    world.inventory.pool.leave();
    world.workspaces.resources.deinit();
    world.store.deinit();
    world.arena.deinit();
    return tick;
}

test "an equal item is one number while held, and one more once nothing holds it as a tick ends" {
    var deterministic: DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    var world: World = undefined;
    try world.open(deterministic.io());
    try world.start();
    const inventory = world.inventory;
    const first = try inventory.defineItem(&.{ "a na", "", "med axe" });
    try testing.expectEqual(first, try inventory.defineItem(&.{"a named axe"}));
    try testing.expect(inventories.isCustom(first));
    try testing.expectEqual(7, try inventory.defineItem(&.{"plain7"}));
    const slot: Slot = .{ .owner = 1, .index = 3 };
    try testing.expect(try inventory.set(slot, 0, .{ .item = .{ .definition = first }, .count = 1 }));
    try world.commit(1);
    try testing.expectEqual(first, try inventory.defineItem(&.{"a named axe"}));
    // Put down and taken up in one tick, it is the same still.
    try testing.expect(try inventory.set(slot, 1, null));
    try testing.expect(try inventory.set(slot, 2, .{ .item = .{ .definition = first }, .count = 1 }));
    try world.commit(2);
    try testing.expect(try inventory.set(slot, 3, null));
    try testing.expectEqualStrings("a named axe", (try inventory.itemView(first)).read());
    try world.commit(3);
    try testing.expectError(error.UnknownItem, inventory.itemView(first));
    try testing.expect(first != try inventory.defineItem(&.{"a named axe"}));
    // A stale revision changes nothing, nor does an edit one of whose slots is stale.
    try testing.expect(!try inventory.editMany(&.{ .{ .slot = .{ .owner = 1, .index = 4 }, .revision = 0, .stack = .{ .item = .plain(1), .count = 1 } }, .{ .slot = slot, .revision = 0, .stack = null } }));
    try testing.expectEqual(null, (try inventory.get(.{ .owner = 1, .index = 4 })).stack);
    try testing.expectError(error.ItemTooLarge, inventory.defineItem(&.{&@as([65537]u8, @splat(1))}));
    try world.close(.stop);
}
