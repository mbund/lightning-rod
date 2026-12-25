//! Containers: what block entities and entities hold, the menus players open on them, and the
//! block entities that tick. It knows no kind. Each kind registers itself (chests, furnaces,
//! crafting tables, campfires): the menu it opens, which follows its rules, and how it ticks. The
//! kind places its blocks, opens its menus and reacts as its blocks go.
const std = @import("std");
const recipes = @import("vanilla_crafting").recipes;
const recipe_placement = @import("vanilla_crafting").recipe_placement;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const lightning_rod = @import("lightning_rod");
const chunks = @import("chunks");
const inventories = @import("inventories");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const minecraft = @import("minecraft_model");
const wire = @import("wire_1_21_5");
const Domains = @import("domains").domains.Domains;
const Column = @import("domains").domains.Column;
const Columns = @import("domains").columns.Columns;
const records = @import("records");
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const menu_click = @import("vanilla_inventory").menu_click;
const Levels = @import("vanilla_bodies").levels.Levels;

const assert = std.debug.assert;

pub const Key = struct {
    world: u32,
    position: chunks.Position,

    /// Its column first, so that a column's rows come with it.
    pub fn encode(self: Key) [16]u8 {
        return records.Arrivals.placeKey(self.world, self.position.x, self.position.y, self.position.z);
    }

    /// The key as one number, those of a column together.
    pub fn place(self: Key) u128 {
        return records.Arrivals.place(self.world, self.position.x, self.position.y, self.position.z);
    }

    pub fn decode(bytes: []const u8) !Key {
        if (bytes.len != 16) return error.CorruptContainer;
        const at = records.Arrivals.placeOf(std.mem.readInt(u128, bytes[0..16], .big));
        return .{ .world = at.world, .position = .{ .x = at.x, .y = at.y, .z = at.z } };
    }

    pub fn owner(self: Key) u128 {
        var hash = std.crypto.hash.Blake3.init(.{});
        hash.update("lightning-rod:block-container");
        hash.update(&self.encode());
        var uuid: [16]u8 = undefined;
        hash.final(&uuid);
        uuid[6] = (uuid[6] & 15) | 0x80;
        uuid[8] = (uuid[8] & 63) | 0x80;
        return std.mem.readInt(u128, &uuid, .big);
    }

    /// The block's lower corner.
    pub fn corner(self: Key) [3]f64 {
        return .{ @floatFromInt(self.position.x), @floatFromInt(self.position.y), @floatFromInt(self.position.z) };
    }
};

pub const Containers = struct {
    pub const id = "minecraft:containers";
    pub const minimum_inventory_cache_slots = menu_click.maximum_slots;
    /// Slots a chest holds, the most one owner's part of a menu shows.
    pub const chest_slots = 27;
    /// The most a ticking block entity keeps between ticks: a lit furnace's counters, recipe and
    /// source. A kind's state is checked against it where the kind reads it.
    pub const state_bytes = 64;
    /// ContainerData values a menu shows: a furnace's four, the most of the kinds here.
    pub const property_slots = 4;
    /// Block entities ticked together, their slots read and written at once.
    const batch_size = 32;
    pub const Configuration = struct {
        /// Memory ticking block entities live in (about 600 a page of 64 KB): past it one that
        /// would begin ticking waits, its menu refusing the move, until another stops. Null for a
        /// share of the pages of the process, as many as the machine has, with `guaranteed` always
        /// kept for them whatever else takes: a test or embedder gives its own, so runs are alike
        /// on any machine.
        ticking_memory: ?usize = null,

        /// What a share keeps for ticking block entities: what servers had to themselves when that
        /// was all they had.
        pub const guaranteed = 4 * 1024 * 1024;
    };
    pub const Pages = lightning_rod.system.Pages(64 * 1024);
    pub const Dependencies = struct {
        players: *Players,
        domains: *Domains,
        /// Block entities that tick come and go with their column.
        columns: *Columns,
        player_states: *PlayerStates,
        inventory: *PlayerInventory,
        inventories: *inventories.Inventories,
        world_blocks: *WorldBlocks,
        dropped: *ItemEntities,
        levels: *Levels,
        sessions: *sessions.Service,
        packets: *packets.Packets,
        digests: *lightning_rod.Digests,
        /// The pages of the process, shared with whatever else draws on them.
        memory: ?*lightning_rod.Memory = null,
    };

    /// A registered kind, by the order kinds registered.
    pub const KindId = u8;

    /// A kind of container: the menu it opens, how it ticks, or both.
    pub const Kind = struct {
        name: []const u8,
        context: *anyopaque,
        menu: ?Menu = null,
        ticker: ?Ticker = null,
    };

    /// An AbstractContainerMenu subclass: what its slots do and what a change to them sets off.
    pub const Menu = struct {
        rules: menu_click.Rules,
        /// Where a container slot is in the store, null for the view's owners, 27 slots each.
        slot: ?*const fn (context: *anyopaque, view: *const View, player: u128, at: usize) inventories.Slot = null,
        /// ContainerData: what the screen shows besides its slots, as each value changes.
        properties: ?*const fn (context: *anyopaque, key: Key) [property_slots]u32 = null,
        /// A click's or a placed recipe's result, before it is kept: false refuses it, and it may
        /// change what goes in.
        prepare: ?*const fn (context: *anyopaque, change: *Change) anyerror!bool = null,
        /// What follows a change that was kept.
        commit: ?*const fn (context: *anyopaque, change: *const Change) anyerror!void = null,
        opened: ?*const fn (context: *anyopaque, view: *const View) anyerror!void = null,
        closed: ?*const fn (context: *anyopaque, view: *const View) anyerror!void = null,
        /// What the recipe book places in it.
        book: ?Book = null,
    };

    /// The recipes of a station, placed in the slots of its grid.
    pub const Book = struct { station: u32, grid: []const usize, width: u8 };

    /// A menu's slots as a click or a placed recipe leaves them.
    pub const Change = struct {
        view: *const View,
        player: u128,
        position: [3]f64,
        before: []const inventories.Contents,
        next: []?inventories.Stack,
    };

    /// A block entity that ticks: TickingBlockEntity.
    pub const Ticker = struct {
        /// The slots of its block's inventory a tick reads.
        slots: u8,
        /// Whether a state is still its block, else it stops.
        accepts: *const fn (context: *anyopaque, state: u16) bool,
        /// One tick: false once it has nothing left to do.
        tick: *const fn (context: *anyopaque, tick: *Tick) anyerror!bool,
        /// After its tick's slots are written, those of one whose slots changed.
        changed: ?*const fn (context: *anyopaque, key: Key, stacks: []const ?inventories.Stack) anyerror!void = null,
    };

    /// Where a ticking kind's block entities are kept, a row each by its key.
    const Kept = struct {
        table: records.Table,
        rows: records.Arriving,
        encode: *const fn (state: *align(8) [state_bytes]u8, out: *[state_bytes]u8) []const u8,
        decode: *const fn (row: []const u8, state: *align(8) [state_bytes]u8) anyerror!void,
    };

    /// One block entity's tick.
    pub const Tick = struct {
        key: Key,
        block: u16,
        state: *align(8) [state_bytes]u8,
        contents: []const inventories.Contents,
        next: []?inventories.Stack,
        /// The state its block takes once the tick's slots are written.
        block_after: ?u16 = null,
    };

    /// A ticking kind's state, as it keeps it.
    pub fn stateOf(comptime State: type, bytes: *align(8) [state_bytes]u8) *State {
        comptime assert(@sizeOf(State) <= state_bytes and @alignOf(State) <= 8);
        return @ptrCast(bytes);
    }

    /// A container an entity carries, as a chest boat's chest: whose slots it holds, what the
    /// menu is called, and whether a player may still use it, as ContainerEntity asks the entity.
    pub const EntityContainer = struct {
        context: *anyopaque,
        entity: u64,
        world: u32,
        owner: u128,
        /// The translation key of the entity's name, which titles the menu.
        title: []const u8,
        still_valid: *const fn (context: *anyopaque, entity: u64, player: usize) anyerror!bool,

        /// The owner of the slots of an entity's container, by its uuid.
        pub fn ownerOf(uuid: u128) u128 {
            var hash = std.crypto.hash.Blake3.init(.{});
            hash.update("lightning-rod:entity-container");
            var bytes: [16]u8 = undefined;
            std.mem.writeInt(u128, &bytes, uuid, .big);
            hash.update(&bytes);
            var owner: [16]u8 = undefined;
            hash.final(&owner);
            owner[6] = (owner[6] & 15) | 0x80;
            owner[8] = (owner[8] & 63) | 0x80;
            return std.mem.readInt(u128, &owner, .big);
        }
    };

    /// A menu a kind opens for a player.
    pub const Opening = struct {
        kind: KindId,
        key: Key,
        /// The minecraft:menu entry the client draws.
        screen: []const u8,
        /// The translation key that titles it.
        title: []const u8,
        container_slots: u8,
        /// Whose slots it shows, 27 each in order, none for slots of the player's own.
        owners: []const u128 = &.{},
        partner: ?chunks.Position = null,
        entity: ?EntityContainer = null,
    };

    pub const View = struct {
        generation: u32 = 0,
        life: u32 = 0,
        window: i32 = 0,
        revision: i32 = 0,
        kind: KindId = 0,
        key: Key = undefined,
        screen: []const u8 = "",
        title: []const u8 = "",
        /// The entity whose container is open, when it is not a block's.
        entity: ?EntityContainer = null,
        partner: ?chunks.Position = null,
        owners: [2]u128 = @splat(0),
        container_slots: usize = 0,
        watches: [3]usize = undefined,
        watch_count: usize = 0,
        drag: menu_click.Drag = .{},
        opened: bool = false,
        initial: bool = true,
        dirty: bool = true,
        presentation: u64 = 0,
        preview: ?inventories.Stack = null,
        revisions: [menu_click.maximum_slots]u64 = @splat(std.math.maxInt(u64)),
        properties: [property_slots]i32 = @splat(-1),
    };
    const Watch = struct { owner: u128 = 0, slots: [54]u16 = undefined, dirty: u64 = 0, users: usize = 0 };

    /// A block entity with work to do, in the order they began, as vanilla's block entity tickers
    /// are, those of a column as it comes. One done stays where it is until the tick's end closes the
    /// gap. Its state, and the state its row holds, if it has one.
    pub const Resident = struct { key: Key, kind: KindId, gone: bool = false, stored: bool, state: [state_bytes]u8 align(8), saved: [state_bytes]u8 align(8) };

    /// Whether a ticking block entity changed since its row was written, which is written now if it
    /// did: a row is written once for each change, never because a commit came.
    fn unsaved(resident: *Resident) bool {
        if (resident.stored and std.mem.eql(u8, &resident.state, &resident.saved)) return false;
        resident.saved = resident.state;
        resident.stored = true;
        return true;
    }

    allocator: std.mem.Allocator,
    deps: Dependencies,
    kinds: std.ArrayList(Kind) = .empty,
    /// By kind, where it is kept, if it is.
    kept: std.ArrayList(?Kept) = .empty,
    /// ChestMenu for what entities carry, a chest of 27 slots without a lid.
    rows: KindId = undefined,
    ticking_pool: Pages.Pool,
    active: Pages.Array(Resident),
    /// Ticking block entities, not counting those stopped this tick.
    active_count: usize = 0,
    /// Where each ticking block entity is in `active`, by its place.
    active_index: lightning_rod.system.Sorted(Pages, u128, u32),
    /// The most slots a ticking kind reads, and room for a batch of them.
    tick_stride: usize = 0,
    tick_slots: []inventories.Slot = &.{},
    tick_contents: []inventories.Contents = &.{},
    tick_next: []?inventories.Stack = &.{},
    tick_edits: []inventories.Edit = &.{},
    views: []View,
    opened: lightning_rod.system.IndexSet,
    watches: []Watch,
    observer: *inventories.Inventories.Observer,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Containers {
        assert(deps.inventories.cache.entries.len >= minimum_inventory_cache_slots);
        if (deps.inventories.cache.entries.len < minimum_inventory_cache_slots) return error.InventoryCacheTooSmall;
        const self = try allocator.create(Containers);
        self.* = .{
            .allocator = allocator,
            .deps = deps,
            .ticking_pool = undefined,
            .active = undefined,
            .active_index = undefined,
            .views = try allocator.alloc(View, deps.players.records.len),
            .opened = try lightning_rod.system.IndexSet.init(allocator, deps.players.records.len),
            .watches = try allocator.alloc(Watch, try std.math.mul(usize, deps.players.records.len, 3)),
            .observer = try deps.inventories.observe(allocator, try std.math.mul(usize, deps.players.records.len, 3)),
        };
        @memset(self.views, .{});
        @memset(self.watches, .{});
        try self.ticking_pool.begin(allocator, .{ .name = "containers", .fixed = config.ticking_memory, .shared = if (deps.memory) |memory| try memory.pages() else null, .guaranteed = Configuration.guaranteed });
        errdefer self.ticking_pool.leave();
        if (self.ticking_pool.pageCount() < page_reserve) return error.InvalidConfiguration;
        self.active = try .init(allocator, &self.ticking_pool);
        self.active_index = try .init(allocator, &self.ticking_pool);
        self.rows = try self.register(.{ .name = "lightning-rod:entity_container", .context = self, .menu = .{ .rules = menu_click.container_rules } });
        try deps.columns.follow(.init(Containers, self, left, came));
        try deps.digests.register(.init(Containers, self, id, digest));
        return self;
    }

    /// Every ticking block entity, a lit furnace or a campfire with food, in the order they tick.
    pub fn digest(self: *Containers) !u64 {
        var hasher: std.hash.Wyhash = .init(0);
        for (0..self.active.len) |index| {
            const resident = self.active.at(index);
            if (resident.gone) continue;
            hasher.update(std.mem.asBytes(&resident.key.place()));
            hasher.update(&.{resident.kind});
            hasher.update(&resident.state);
        }
        return hasher.final();
    }

    /// A kind's menu and ticker, from now on. Its id names it in what it opens and starts.
    pub fn register(self: *Containers, kind: Kind) !KindId {
        if (self.kinds.items.len > std.math.maxInt(KindId)) return error.TooManyContainerKinds;
        for (self.kinds.items) |existing| if (std.mem.eql(u8, existing.name, kind.name)) return error.DuplicateContainerKind;
        if (kind.ticker) |ticker| {
            if (ticker.slots == 0 or ticker.slots > chest_slots) return error.InvalidContainerKind;
            if (self.deps.inventories.cache.entries.len < ticker.slots) return error.InventoryCacheTooSmall;
            if (ticker.slots > self.tick_stride) {
                const length = batch_size * @as(usize, ticker.slots);
                self.tick_slots = try self.allocator.realloc(self.tick_slots, length);
                self.tick_contents = try self.allocator.realloc(self.tick_contents, length);
                self.tick_next = try self.allocator.realloc(self.tick_next, length);
                self.tick_edits = try self.allocator.realloc(self.tick_edits, length);
                self.tick_stride = ticker.slots;
            }
        }
        try self.kinds.append(self.allocator, kind);
        try self.kept.append(self.allocator, null);
        return @intCast(self.kinds.items.len - 1);
    }

    /// Keeps a ticking kind's block entities in a table from now on, their `State` in its own
    /// `encode` and `decode`. As the server starts.
    pub fn keep(self: *Containers, comptime State: type, kind: KindId, table: records.Table) !void {
        assert(self.kinds.items[kind].ticker != null and self.kept.items[kind] == null);
        const Adapter = struct {
            fn encode(state: *align(8) [state_bytes]u8, out: *[state_bytes]u8) []const u8 {
                return stateOf(State, state).encode(out);
            }
            fn decode(row: []const u8, state: *align(8) [state_bytes]u8) anyerror!void {
                stateOf(State, state).* = try State.decode(row);
            }
        };
        self.kept.items[kind] = .{ .table = table, .rows = try self.deps.columns.arrivals.bring(table, .column, &.{null}), .encode = Adapter.encode, .decode = Adapter.decode };
    }

    /// Those of columns that came tick where they were, in the order the columns came.
    fn came(self: *Containers, columns: []const Column) !void {
        for (columns) |column| for (self.kept.items, 0..) |maybe, kind| {
            const kept = maybe orelse continue;
            var rows = kept.rows.rows(Columns.subject(column), 0);
            while (rows.next()) |row| {
                var state: [state_bytes]u8 align(8) = @splat(0);
                try kept.decode(row.value, &state);
                _ = try self.start(@intCast(kind), try Key.decode(row.key), &state, true) orelse return error.ContainerMemory;
            }
        };
    }

    /// Those of columns that left are kept as they are, and tick no more.
    fn left(self: *Containers, changes: []const Domains.View.Change) !void {
        var saved = false;
        for (changes) |change| {
            const from = Columns.subject(change.column) << 32;
            while (self.active_index.first(from)) |held| {
                if (held.key >> 32 != from >> 32) break;
                if (!saved) try self.save();
                saved = true;
                self.drop(held.key);
            }
        }
    }

    pub fn checkpoint(self: *Containers, _: lightning_rod.storage.Space) !void {
        try self.save();
    }

    /// Writes the rows of those that changed, a kind's together.
    fn save(self: *Containers) !void {
        const room_ = records.Table.write_batch_size;
        for (self.kept.items, 0..) |maybe, kind| {
            const kept = maybe orelse continue;
            errdefer kept.table.fail();
            var keys: [room_][16]u8 = undefined;
            var values: [room_][state_bytes]u8 = undefined;
            var writes: [room_]records.Write = undefined;
            var count: usize = 0;
            for (0..self.active.len) |index| {
                const resident = self.active.at(index);
                if (resident.gone or resident.kind != kind or !unsaved(resident)) continue;
                keys[count] = resident.key.encode();
                writes[count] = .{ .key = &keys[count], .value = kept.encode(&resident.state, &values[count]) };
                count += 1;
                if (count < room_) continue;
                try kept.table.putBatch(&writes);
                count = 0;
            }
            if (count != 0) try kept.table.putBatch(writes[0..count]);
        }
    }

    pub fn slot(world: u32, position: chunks.Position, index: u16) inventories.Slot {
        assert(index < chest_slots);
        return .{ .owner = (Key{ .world = world, .position = position }).owner(), .index = index };
    }

    /// As its world closes: every page it holds of the pages of the process goes back.
    pub fn close(self: *Containers, _: *lightning_rod.Closing) void {
        self.ticking_pool.leave();
    }

    /// What one more ticking block entity may take: its place, its entry in the index, and what its
    /// kind keeps beside it.
    const page_reserve = 4;

    /// Whether memory holds one more ticking block entity.
    pub fn room(self: *const Containers) bool {
        return self.ticking_pool.freeCount() >= page_reserve;
    }

    /// A block entity's state, as its kind keeps it, if it ticks.
    pub fn ticking(self: *Containers, key: Key) ?*Resident {
        const index = self.active_index.get(key.place()) orelse return null;
        return self.active.at(index.*);
    }

    /// A block entity ticks from now on, at the end of the list, with `state`, which its row holds
    /// if `stored`, unless it already does. Null when memory holds no more.
    pub fn start(self: *Containers, kind: KindId, key: Key, state: []const u8, stored: bool) !?*Resident {
        assert(self.kinds.items[kind].ticker != null and state.len <= state_bytes);
        if (self.ticking(key)) |resident| {
            assert(resident.kind == kind);
            return resident;
        }
        if (!self.room()) return null;
        var resident: Resident = .{ .key = key, .kind = kind, .stored = stored, .state = @splat(0), .saved = undefined };
        @memcpy(resident.state[0..state.len], state);
        resident.saved = resident.state;
        const index = try self.active.append(resident);
        assert(try self.active_index.add(key.place(), @intCast(index)));
        self.active_count += 1;
        return self.active.at(index);
    }

    /// A block entity stops ticking: its row goes, and its place in the list once the tick ends.
    pub fn stop(self: *Containers, key: Key) !void {
        const resident = self.ticking(key) orelse return;
        const kept = self.kept.items[resident.kind];
        if (resident.stored) if (kept) |of| try of.table.put(&key.encode(), null);
        self.drop(key.place());
    }

    fn drop(self: *Containers, place: u128) void {
        const resident = self.active.at(self.active_index.remove(place).?);
        resident.gone = true;
        self.active_count -= 1;
    }

    /// Closes the gaps those stopped left, the rest keeping their order.
    pub fn compact(self: *Containers) void {
        if (self.active_count == self.active.len) return;
        var kept: usize = 0;
        for (0..self.active.len) |index| {
            const resident = self.active.at(index).*;
            if (resident.gone) continue;
            if (kept != index) {
                self.active.at(kept).* = resident;
                self.active_index.get(resident.key.place()).?.* = @intCast(kept);
            }
            kept += 1;
        }
        assert(kept == self.active_count);
        self.active.shrink(kept);
    }

    /// Those ticking, in order, each its kind's tick. Those begun as this runs wait for the next
    /// tick, as vanilla's pending tickers do. Slots are read and written a batch at a time, and
    /// a block a tick changes is set once the batch's slots are written.
    pub fn tickBlockEntities(self: *Containers) !void {
        if (self.tick_stride == 0) return;
        const end = self.active.len;
        var next_index: usize = 0;
        while (next_index < end) {
            var residents: [batch_size]usize = undefined;
            var offsets: [batch_size + 1]usize = undefined;
            var count: usize = 0;
            offsets[0] = 0;
            while (count < batch_size and next_index < end) : (next_index += 1) {
                const resident = self.active.at(next_index);
                if (resident.gone) continue;
                const key = resident.key;
                if (!self.deps.domains.ticksBlocks(.{ .world = key.world, .x = key.position.x >> 4, .z = key.position.z >> 4 })) continue;
                const slots = self.kinds.items[resident.kind].ticker.?.slots;
                residents[count] = next_index;
                for (self.tick_slots[offsets[count]..][0..slots], 0..) |*at, index| at.* = .{ .owner = key.owner(), .index = @intCast(index) };
                offsets[count + 1] = offsets[count] + slots;
                count += 1;
                if (offsets[count] + self.tick_stride > @min(self.tick_slots.len, self.deps.inventories.cache.entries.len)) {
                    next_index += 1;
                    break;
                }
            }
            if (count == 0) continue;
            const read = offsets[count];
            try self.deps.inventories.getMany(self.tick_slots[0..read], self.tick_contents[0..read]);
            for (self.tick_contents[0..read], self.tick_next[0..read]) |value, *stack| stack.* = value.stack;
            var blocks_after: [batch_size]?u16 = @splat(null);
            var changed: [batch_size]bool = @splat(false);
            // What a tick began is in the store whole or the store fails, as the slots it wrote are.
            errdefer self.deps.inventories.deps.storage.fail();
            var edited: usize = 0;
            for (residents[0..count], 0..) |at_index, index| {
                const resident = self.active.at(at_index);
                const key = resident.key;
                const kind = self.kinds.items[resident.kind];
                const ticker = kind.ticker.?;
                const block = (try self.deps.world_blocks.read(1, key.world, .{key.position}))[0];
                if (!ticker.accepts(kind.context, block)) {
                    try self.stop(key);
                    continue;
                }
                const range = self.tick_slots[offsets[index]..offsets[index + 1]];
                const contents = self.tick_contents[offsets[index]..offsets[index + 1]];
                const next = self.tick_next[offsets[index]..offsets[index + 1]];
                var ticked: Tick = .{ .key = key, .block = block, .state = &resident.state, .contents = contents, .next = next };
                const going = try ticker.tick(kind.context, &ticked);
                blocks_after[index] = ticked.block_after;
                for (range, contents, next) |at, previous, stack| {
                    if (std.meta.eql(previous.stack, stack)) continue;
                    self.tick_edits[edited] = .{ .slot = at, .revision = previous.revision, .stack = stack };
                    edited += 1;
                    changed[index] = true;
                }
                if (!going) try self.stop(key);
            }
            if (edited != 0) {
                const committed = try self.deps.inventories.editMany(self.tick_edits[0..edited]);
                assert(committed);
            }
            for (residents[0..count], blocks_after[0..count]) |at_index, after| if (after) |state| {
                const key = self.active.at(at_index).key;
                try self.deps.world_blocks.set(key.world, &.{.{ .position = key.position, .state = state }}, .{});
            };
            for (residents[0..count], 0..) |at_index, index| {
                const resident = self.active.at(at_index);
                if (!changed[index]) continue;
                const kind = self.kinds.items[resident.kind];
                if (kind.ticker.?.changed) |hook| try hook(kind.context, resident.key, self.tick_next[offsets[index]..offsets[index + 1]]);
            }
        }
        self.compact();
    }

    /// Containers.dropContents: the first `count` slots of `owner` dropped as Containers
    /// .dropItemStack drops each from the level's random, near the block `at` is in, then
    /// emptied. An empty slot draws where it would drop too.
    pub fn dropContents(self: *Containers, world: u32, at: [3]f64, owner: u128, count: usize) !void {
        assert(count <= chest_slots);
        var contents: [chest_slots]inventories.Contents = undefined;
        try self.empty(owner, contents[0..count]);
        var stacks: [chest_slots]?inventories.Stack = undefined;
        for (contents[0..count], stacks[0..count]) |value, *stack| stack.* = value.stack;
        try self.dropStacks(world, at, stacks[0..count]);
    }

    /// Containers.dropItemStack of each stack, in order, near the block `at` is in.
    pub fn dropStacks(self: *Containers, world: u32, at: [3]f64, stacks: []const ?inventories.Stack) !void {
        const random = self.deps.levels.random;
        // EntityType.ITEM's width.
        const width: f64 = @as(f32, 0.25);
        var spawns: [64]ItemEntities.Spawn = undefined;
        var made: [64]u64 = undefined;
        var pieces: usize = 0;
        for (stacks) |held| {
            const x = @floor(at[0]) + random.nextDouble() * (1.0 - width) + width / 2.0;
            const y = @floor(at[1]) + random.nextDouble() * (1.0 - width);
            const z = @floor(at[2]) + random.nextDouble() * (1.0 - width) + width / 2.0;
            var stack = held orelse continue;
            while (stack.count > 0) {
                const piece: u16 = @intCast(@min(stack.count, random.nextIntBounded(21) + 10));
                stack.count -= piece;
                // ItemEntity's own push, which the throw below replaces.
                _ = random.nextDouble();
                _ = random.nextDouble();
                const velocity: [3]f64 = .{ random.triangle(0, 0.11485000171139836), random.triangle(0.2, 0.11485000171139836), random.triangle(0, 0.11485000171139836) };
                spawns[pieces] = .{ .world = world, .position = .{ x, y, z }, .velocity = velocity, .stack = .{ .item = stack.item, .count = piece } };
                pieces += 1;
                if (pieces == spawns.len) {
                    try self.deps.dropped.createMany(&spawns, &made);
                    pieces = 0;
                }
            }
        }
        if (pieces != 0) try self.deps.dropped.createMany(spawns[0..pieces], made[0..pieces]);
    }

    /// The first `contents.len` slots of `owner`, read into `contents`, then emptied.
    pub fn empty(self: *Containers, owner: u128, contents: []inventories.Contents) !void {
        assert(contents.len <= chest_slots);
        var slots: [chest_slots]inventories.Slot = undefined;
        var edits: [chest_slots]inventories.Edit = undefined;
        for (slots[0..contents.len], 0..) |*slot_at, index| slot_at.* = .{ .owner = owner, .index = @intCast(index) };
        try self.deps.inventories.getMany(slots[0..contents.len], contents);
        var emptied: usize = 0;
        for (slots[0..contents.len], contents) |slot_at, value| if (value.stack != null) {
            edits[emptied] = .{ .slot = slot_at, .revision = value.revision, .stack = null };
            emptied += 1;
        };
        if (emptied == 0) return;
        const committed = try self.deps.inventories.editMany(edits[0..emptied]);
        assert(committed);
    }

    /// The watch of an owner, if one is used: the few there are, each looked at.
    pub fn watchOf(self: *const Containers, owner: u128) ?usize {
        for (self.watches, 0..) |entry, index| if (entry.users != 0 and entry.owner == owner) return index;
        return null;
    }

    /// How many menus show an owner's slots: ContainerOpenersCounter's count.
    pub fn viewers(self: *const Containers, owner: u128) usize {
        return if (self.watchOf(owner)) |watched| self.watches[watched].users else 0;
    }

    fn watch(self: *Containers, owner: u128, player: bool, count: usize) usize {
        if (self.watchOf(owner)) |index| {
            self.watches[index].users += 1;
            return index;
        }
        for (self.watches, 0..) |*entry, index| {
            if (entry.users != 0) continue;
            entry.* = .{ .owner = owner, .users = 1 };
            const length: usize = if (player) 47 else count;
            for (entry.slots[0..length], 0..) |*destination, at| destination.* = if (!player) @intCast(at) else if (at < 36) @intCast(at + 9) else if (at == 36) 45 else if (at == 37) std.math.maxInt(u16) else @intCast(PlayerInventory.table_grid_first + at - 38);
            self.observer.watch(owner, entry.slots[0..length], .{ .dirty = &entry.dirty });
            return index;
        }
        unreachable;
    }

    fn unwatch(self: *Containers, index: usize) void {
        const entry = &self.watches[index];
        assert(entry.users > 0);
        entry.users -= 1;
        if (entry.users != 0) return;
        self.observer.unwatch(entry.owner);
    }

    /// Player.openMenu: the player's menu closes and this one opens in its place.
    pub fn open(self: *Containers, index: usize, opening: Opening) !void {
        const kind = self.kinds.items[opening.kind];
        assert(opening.owners.len <= 2 and (opening.owners.len == 0 or opening.container_slots <= opening.owners.len * chest_slots));
        if (self.opened.contains(index) and !try self.closeView(index, true)) return;
        try self.deps.inventory.closeMenu(index);
        if (self.deps.inventory.states[index].close) return;
        const player = self.deps.players.records[index];
        const view = &self.views[index];
        const window = @mod(view.window, 100) + 1;
        view.* = .{
            .generation = player.handle.?.generation,
            .life = player.life,
            .window = window,
            .kind = opening.kind,
            .key = opening.key,
            .screen = opening.screen,
            .title = opening.title,
            .entity = opening.entity,
            .partner = opening.partner,
            .container_slots = opening.container_slots,
        };
        for (opening.owners, 0..) |owner, at| view.owners[at] = owner;
        view.watches[0] = self.watch(player.uuid, true, 0);
        view.watch_count = 1;
        for (opening.owners, 0..) |owner, at| {
            view.watches[view.watch_count] = self.watch(owner, false, @min(chest_slots, opening.container_slots - at * chest_slots));
            view.watch_count += 1;
        }
        self.deps.inventory.states[index].external = true;
        self.opened.insert(index);
        if (kind.menu.?.opened) |hook| try hook(kind.context, view);
    }

    /// Player.openMenu for a container an entity carries, a chest of 27 slots without a lid.
    pub fn openEntity(self: *Containers, index: usize, container: EntityContainer) !void {
        try self.open(index, .{
            .kind = self.rows,
            .key = .{ .world = container.world, .position = .{ .x = 0, .y = 0, .z = 0 } },
            .screen = "minecraft:generic_9x3",
            .title = container.title,
            .container_slots = chest_slots,
            .owners = &.{container.owner},
            .entity = container,
        });
    }

    /// Menus at a block close, as their stillValid finds it gone.
    pub fn closeAt(self: *Containers, key: Key) !void {
        var offset: usize = 0;
        while (offset < self.opened.values().len) {
            const index = self.opened.values()[offset];
            const view = self.views[index];
            if ((view.entity == null and std.meta.eql(view.key, key)) or view.owners[0] == key.owner() or view.owners[1] == key.owner()) {
                if (!try self.closeView(index, true)) offset += 1;
            } else offset += 1;
        }
    }

    fn closeView(self: *Containers, index: usize, notify: bool) !bool {
        const view = &self.views[index];
        if (notify and self.deps.players.records[index].handle != null and self.deps.players.records[index].handle.?.generation == view.generation) if (self.deps.players.records[index].handle) |handle| {
            self.deps.packets.sendPacket(writeClose, self.deps.players.records[index].protocol, handle, .{view.window}, 16) catch |err| switch (err) {
                error.Closed => {},
                else => return err,
            };
        };
        for (view.watches[0..view.watch_count]) |watched| self.unwatch(watched);
        view.watch_count = 0;
        self.opened.remove(index);
        const kind = self.kinds.items[view.kind];
        if (kind.menu.?.closed) |hook| try hook(kind.context, view);
        const state = &self.deps.inventory.states[index];
        if (state.generation == view.generation and state.life == view.life) {
            // Return cursor and crafting inputs after block drops have been allocated.
            state.external = false;
            state.close = true;
            state.drag = .{};
        }
        return true;
    }

    fn rulesOf(self: *const Containers, view: *const View) menu_click.Rules {
        return self.kinds.items[view.kind].menu.?.rules;
    }

    fn menuOf(self: *Containers, index: usize, stacks: []?inventories.Stack, drag: *menu_click.Drag) menu_click.Menu {
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        return .{
            .inventory = self.deps.inventory,
            .player = player.uuid,
            .location = .{ .block = .{ .world = view.key.world, .position = .{ .x = view.key.position.x, .y = view.key.position.y, .z = view.key.position.z } } },
            .rules = self.rulesOf(view),
            .container_slots = view.container_slots,
            .stacks = stacks,
            .drag = drag,
            .creative = self.deps.player_states.of(&player).gamemode == .creative,
        };
    }

    fn load(self: *Containers, index: usize, slots: []inventories.Slot, contents: []inventories.Contents) !void {
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        const kind = self.kinds.items[view.kind];
        assert(slots.len == view.container_slots + 38 and contents.len == slots.len);
        for (slots, 0..) |*destination, at| {
            destination.* = if (at < view.container_slots)
                if (kind.menu.?.slot) |place| place(kind.context, view, player.uuid, at) else .{ .owner = view.owners[at / chest_slots], .index = @intCast(at % chest_slots) }
            else
                .{ .owner = player.uuid, .index = if (at == view.container_slots + 36) std.math.maxInt(u16) else if (at == view.container_slots + 37) 45 else @intCast(9 + at - view.container_slots) };
        }
        try self.deps.inventories.getMany(slots, contents);
        // A crafting grid's result is not kept: it is what the grid makes.
        if (self.rulesOf(view).grid != 0) {
            assert(contents[0].stack == null);
            var next: [menu_click.maximum_slots]?inventories.Stack = undefined;
            for (contents, next[0..contents.len]) |value, *stack| stack.* = value.stack;
            var drag: menu_click.Drag = .{};
            try self.menuOf(index, next[0..contents.len], &drag).refresh();
            contents[0].stack = next[0];
        }
    }

    pub fn closeWindow(self: *Containers, handle: sessions.Handle, window: i32) !void {
        if (self.opened.contains(handle.index) and self.views[handle.index].generation == handle.generation and self.views[handle.index].window == window) _ = try self.closeView(handle.index, false);
    }

    pub fn click(self: *Containers, handle: sessions.Handle, action: minecraft.InventoryClick) !void {
        const window = action.window_id;
        if (!self.opened.contains(handle.index)) return;
        const index = handle.index;
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        if (window != view.window or view.generation != handle.generation or !view.opened or !try self.valid(index)) return;
        view.dirty = true;
        const status = self.deps.player_states.of(&player);
        if (status.gamemode == .spectator or status.health <= 0) return;
        const count = view.container_slots + 38;
        var slots: [menu_click.maximum_slots]inventories.Slot = undefined;
        var contents: [menu_click.maximum_slots]inventories.Contents = undefined;
        var next: [menu_click.maximum_slots]?inventories.Stack = undefined;
        try self.load(index, slots[0..count], contents[0..count]);
        for (contents[0..count], next[0..count]) |value, *stack| stack.* = value.stack;
        const previous = view.drag;
        const menu = self.menuOf(index, next[0..count], &view.drag);
        const result = try menu.apply(action);
        try menu.refresh();
        if (result.craft_batch) |batch| if (!self.deps.inventory.validateCraft(batch)) {
            view.drag = previous;
            return;
        };
        const kind = self.kinds.items[view.kind];
        var change: Change = .{ .view = view, .player = player.uuid, .position = .{ player.position.x, player.position.y, player.position.z }, .before = contents[0..count], .next = next[0..count] };
        if (kind.menu.?.prepare) |hook| if (!try hook(kind.context, &change)) {
            view.drag = previous;
            return;
        };
        errdefer self.deps.inventories.deps.storage.fail();
        const dropped = try self.deps.inventory.dropMany(player, result.drops[0..result.count]);
        assert(dropped);
        const grid = menu.rules.grid != 0;
        var edits: [menu_click.maximum_slots]inventories.Edit = undefined;
        var edited: usize = 0;
        for (slots[0..count], contents[0..count], next[0..count], 0..) |destination, value, stack, at| {
            if ((grid and at == 0) or std.meta.eql(value.stack, stack)) continue;
            edits[edited] = .{ .slot = destination, .revision = value.revision, .stack = stack };
            edited += 1;
        }
        const committed = try self.deps.inventories.editMany(edits[0..edited]);
        assert(committed);
        if (result.craft_batch) |batch| self.deps.inventory.completeCraft(batch);
        self.deps.inventory.changed(index);
        if (kind.menu.?.commit) |hook| try hook(kind.context, &change);
    }

    pub fn placeRecipe(self: *Containers, handle: sessions.Handle, window: i32, table: *const recipes.BookTable, recipe: *const recipes.BookEntry, all: bool) !recipe_placement.Result {
        const index = handle.index;
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        if (!view.opened or view.window != window or !try self.valid(index) or self.deps.player_states.of(&player).gamemode == .spectator) return .blocked;
        const kind = self.kinds.items[view.kind];
        const book = kind.menu.?.book orelse return .blocked;
        if (recipe.station != book.station) return .blocked;
        const count = view.container_slots + 38;
        var slots: [menu_click.maximum_slots]inventories.Slot = undefined;
        var contents: [menu_click.maximum_slots]inventories.Contents = undefined;
        var next: [menu_click.maximum_slots]?inventories.Stack = undefined;
        try self.load(index, slots[0..count], contents[0..count]);
        for (contents[0..count], next[0..count]) |value, *stack| stack.* = value.stack;
        const result = try recipe_placement.place(self.deps.inventory.deps.items, table, recipe, next[0..count], book.grid, book.width, view.container_slots, all);
        if (result == .blocked) return result;
        var change: Change = .{ .view = view, .player = player.uuid, .position = .{ player.position.x, player.position.y, player.position.z }, .before = contents[0..count], .next = next[0..count] };
        if (kind.menu.?.prepare) |hook| if (!try hook(kind.context, &change)) return .blocked;
        const grid = self.rulesOf(view).grid != 0;
        var edits: [menu_click.maximum_slots]inventories.Edit = undefined;
        var changed: usize = 0;
        for (slots[0..count], contents[0..count], next[0..count], 0..) |destination, value, stack, at| {
            if ((grid and at == 0) or std.meta.eql(value.stack, stack)) continue;
            edits[changed] = .{ .slot = destination, .revision = value.revision, .stack = stack };
            changed += 1;
        }
        if (!try self.deps.inventories.editMany(edits[0..changed])) return .blocked;
        if (kind.menu.?.commit) |hook| try hook(kind.context, &change);
        view.dirty = true;
        self.deps.inventory.changed(index);
        return result;
    }

    fn valid(self: *Containers, index: usize) !bool {
        const player = self.deps.players.records[index];
        const view = self.views[index];
        // A teleport within the world keeps a menu open, as vanilla's does. Respawning closes it.
        if (player.handle == null or player.handle.?.generation != view.generation or player.life != view.life or player.world != view.key.world or !player.inPlay() or player.stage == .respawn) return false;
        if (view.entity) |held| return try held.still_valid(held.context, held.entity, index);
        const dx = player.position.x - (@as(f64, @floatFromInt(view.key.position.x)) + 0.5);
        const dy = player.position.y - (@as(f64, @floatFromInt(view.key.position.y)) + 0.5);
        const dz = player.position.z - (@as(f64, @floatFromInt(view.key.position.z)) + 0.5);
        return dx * dx + dy * dy + dz * dz <= 64;
    }

    /// Menus, as each player's turn has them. Block entities tick in `BlockEntityTicks`, after
    /// entities.
    pub fn tick(self: *Containers) !void {
        var offset: usize = 0;
        while (offset < self.opened.values().len) {
            const index = self.opened.values()[offset];
            if (!try self.valid(index)) {
                if (!try self.closeView(index, true)) offset += 1;
                continue;
            }
            try self.synchronize(index);
            offset += 1;
        }
        for (self.watches) |*watched| if (watched.users != 0) {
            watched.dirty = 0;
        };
    }

    fn synchronize(self: *Containers, index: usize) !void {
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        const handle = player.handle.?;
        if (!view.opened) {
            const definition = try self.deps.packets.definition(player.protocol);
            self.deps.packets.sendPacket(writeOpen, player.protocol, handle, .{ view.window, try definition.registryId("minecraft:menu", view.screen), view.title }, 128) catch |err| switch (err) {
                error.Closed => {
                    view.dirty = true;
                    return;
                },
                else => return err,
            };
            view.opened = true;
        }
        var dirty = view.dirty or view.initial or view.presentation != self.deps.inventory.deps.items.components.revision;
        for (view.watches[0..view.watch_count]) |watched| dirty = dirty or self.watches[watched].dirty != 0;
        const grid = self.rulesOf(view).grid != 0;
        if (dirty) {
            errdefer view.dirty = true;
            const count = view.container_slots + 38;
            const visible = count - 2;
            var slots: [menu_click.maximum_slots]inventories.Slot = undefined;
            var contents: [menu_click.maximum_slots]inventories.Contents = undefined;
            try self.load(index, slots[0..count], contents[0..count]);
            const revision = (view.revision + 1) & 32767;
            if (view.initial or view.dirty or view.presentation != self.deps.inventory.deps.items.components.revision) {
                self.deps.packets.sendPacket(PlayerInventory.writeContents, player.protocol, handle, .{ self.deps.inventory.deps.items, view.window, revision, contents[0..visible], contents[visible], player.uuid }, self.deps.sessions.config.page_bytes) catch |err| switch (err) {
                    error.Closed => {
                        view.dirty = true;
                        return;
                    },
                    else => return err,
                };
                for (contents[0 .. visible + 1], view.revisions[0 .. visible + 1]) |value, *seen| seen.* = value.revision;
            } else {
                for (contents[0 .. visible + 1], 0..) |value, at| {
                    const virtual = grid and at == 0;
                    if (virtual) {
                        if (std.meta.eql(view.preview, value.stack)) continue;
                    } else if (view.revisions[at] == value.revision) continue;
                    const prepared = if (value.stack) |stack| try self.deps.inventory.deps.items.acquire(stack) else null;
                    defer if (prepared) |held| held.release();
                    const item_view = if (prepared) |held| held.view else null;
                    if (at == visible) {
                        self.deps.packets.sendPacket(PlayerInventory.writeCursor, player.protocol, handle, .{ self.deps.inventory.deps.items, value.stack, player.uuid, item_view }, self.deps.sessions.config.page_bytes) catch |err| switch (err) {
                            error.Closed => {
                                view.dirty = true;
                                return;
                            },
                            else => return err,
                        };
                    } else {
                        self.deps.packets.sendPacket(PlayerInventory.writeWindowSlot, player.protocol, handle, .{ self.deps.inventory.deps.items, view.window, revision, @as(i16, @intCast(at)), value.stack, player.uuid, item_view }, self.deps.sessions.config.page_bytes) catch |err| switch (err) {
                            error.Closed => {
                                view.dirty = true;
                                return;
                            },
                            else => return err,
                        };
                    }
                    view.revisions[at] = value.revision;
                }
            }
            view.preview = contents[0].stack;
            view.revision = revision;
            view.dirty = false;
            view.initial = false;
            view.presentation = self.deps.inventory.deps.items.components.revision;
        }
        const kind = self.kinds.items[view.kind];
        if (kind.menu.?.properties) |properties| {
            for (properties(kind.context, view.key), 0..) |property, at| {
                const number: i32 = @intCast(@min(property, std.math.maxInt(i16)));
                if (number == view.properties[at]) continue;
                self.deps.packets.sendPacket(writeProperty, player.protocol, handle, .{ view.window, @as(i16, @intCast(at)), @as(i16, @intCast(number)) }, 32) catch |err| switch (err) {
                    error.Closed => {
                        view.dirty = true;
                        return;
                    },
                    else => return err,
                };
                view.properties[at] = number;
            }
        }
    }
};

fn writeOpen(packet: wire.play.toClient.packet_open_screen.Writer, window: i32, kind: i32, title: []const u8) ![]u8 {
    var bytes: [96]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writer.writeAll(&.{ 10, 8, 0, 9 });
    try writer.writeAll("translate");
    try writer.writeInt(u16, @intCast(title.len), .big);
    try writer.writeAll(title);
    try writer.writeByte(0);
    return (try (try (try packet.containerId(window)).type(kind)).title(writer.buffered())).finish();
}

fn writeClose(packet: wire.play.toClient.packet_container_close.Writer, window: i32) ![]u8 {
    return (try packet.containerId(window)).finish();
}

fn writeProperty(packet: wire.play.toClient.packet_container_set_data.Writer, window: i32, property: i16, value: i16) ![]u8 {
    return (try (try (try packet.containerId(window)).id(property)).value(value)).finish();
}

/// Ticking block entities, as vanilla ticks them: after entities, in the order they began.
pub const BlockEntityTicks = struct {
    pub const id = "minecraft:block_entity_ticks";
    pub const Configuration = struct {};
    pub const Dependencies = struct { containers: *Containers };

    containers: *Containers,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*BlockEntityTicks {
        const self = try allocator.create(BlockEntityTicks);
        self.* = .{ .containers = deps.containers };
        return self;
    }

    pub fn tick(self: *BlockEntityTicks) !void {
        try self.containers.tickBlockEntities();
    }
};

test "ticking block entities share the pages of the process past what they once had, and at the end of them wait" {
    for ([_]usize{ 32 * 1024 * 1024, Containers.Configuration.guaranteed }) |budget| {
        var memory: lightning_rod.Memory = .init(std.heap.page_allocator, std.testing.io);
        defer memory.deinit();
        memory.budget = budget;
        var containers: Containers = undefined;
        try containers.ticking_pool.begin(std.testing.allocator, .{ .name = "containers", .fixed = null, .shared = try memory.pages(), .guaranteed = Containers.Configuration.guaranteed });
        defer containers.ticking_pool.deinit(std.testing.allocator);
        var taken: usize = 0;
        while (containers.room()) : (taken += 1) _ = try containers.ticking_pool.take();
        // What is left past the last is less than one more may take.
        const left = Containers.page_reserve - 1;
        try std.testing.expectEqual(budget / Containers.Pages.page_bytes - left, taken);
        for (0..left) |_| _ = try containers.ticking_pool.take();
        try std.testing.expectError(error.MemoryExhausted, containers.ticking_pool.take());
        try std.testing.expect(containers.ticking_pool.exhausted);
    }
}
