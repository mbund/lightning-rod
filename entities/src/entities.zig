//! Entities of every kind: their ids, and the bodies they all have, in memory. What each kind
//! keeps besides lives with the kind, in tables of its own; where entities are and the order
//! they tick in are in places; what is kept for good goes to the store at checkpoints, each
//! entity under its column (see durable.zig).

const metrics = @import("metrics");
const std = @import("std");
const storage = @import("storage");
const records = @import("records");

const assert = std.debug.assert;

pub const order = @import("order.zig");
pub const Order = order.Order;
pub const space = @import("space.zig");
pub const Space = space.Space;
pub const Shape = space.Shape;
pub const Kinds = space.Kinds;
pub const Column = space.Column;
pub const Box = space.Box;
pub const Feet = space.Feet;
pub const Boxed = space.Boxed;
pub const places = @import("places.zig");
pub const Places = places.Places;
pub const Reach = places.Reach;
pub const sleep = @import("sleep.zig");
pub const Sleep = sleep.Sleep;
pub const durable = @import("durable.zig");
pub const extras = @import("extras.zig");
pub const pool = @import("pool.zig");
pub const Pool = pool.Pool;
pub const Array = pool.Array;
pub const directory = @import("directory.zig");
pub const Directory = directory.Directory;
pub const Handle = directory.Handle;
pub const kind_table = @import("kind_table.zig");
pub const KindTable = kind_table.Table;

pub const Id = u64;

/// What every entity has, the first group of its row in its kind's table: who it is, and where
/// it is and goes. Its kind is its directory entry's.
pub const Body = struct {
    uuid: u128,
    world: u32,
    position: [3]f64,
    velocity: [3]f64 = @splat(0),
    yaw: f32 = 0,
    pitch: f32 = 0,
    on_ground: bool = false,
    /// Entity.isRemoved: it left the world, its row kept until no client knows it.
    removed: bool = false,
    /// What replication and persistence read of it, set by its kind.
    changes: Changes = .{},
    /// The column its record lies under in the store, if it has one there.
    stored: ?Column = null,

    pub const Changes = packed struct(u8) {
        data: bool = false,
        impulse: bool = false,
        hurt_marked: bool = false,
        uncertain: bool = false,
        /// Its record no longer holds it.
        dirty: bool = true,
        _: u3 = 0,
    };
};

pub const Entities = struct {
    pub const id = "lightning_rod:entities";

    /// What the substrate keeps of a kind: declared once, by the plugin that owns it, as it starts.
    pub const KindSpec = struct {
        kinds: Kinds,
        /// How its entities tick: as the columns they are in tick, as vanilla's chunks tick
        /// theirs, or in turns the kind keeps itself.
        turns: enum { columns, own } = .columns,
        /// Whether a move within its column goes in the space's log. A kind whose moves its own
        /// owner tells of says no.
        log_moves: bool = true,
        /// Whether its entities are stored with their columns.
        stored: bool = true,
        /// Whether queries far around a point ask for it among more numerous kinds, as of players:
        /// then every tile keeps exactly the columns holding it.
        near_index: bool = false,
        /// Whether its entities sleep, and if so how its owner answers: its kinds share a wheel.
        /// Every kind says, as sleeping is how a kind spares its work.
        sleeps: sleep.Sleeping,
        /// Its tracking range in blocks, EntityType clientTrackingRange times 16, and the most any of
        /// its entities' own ranges reach; null for one nobody is shown.
        tracking_range: ?u32 = null,
        tracking_max_range: ?u32 = null,
    };

    /// A kind's tracking, as declared.
    pub const Tracked = struct { range: u32, max_range: u32 };

    pub const Configuration = struct {
        /// Memory entity state lives in: every table, of every kind, draws whole pages from it.
        /// The one bound: memory used up, the server stops cleanly, as vanilla runs out of heap.
        memory: usize = 64 * 1024 * 1024,
        /// Of that memory, what rows kept for players take. It holds no entities, so how many there
        /// may be, which every kind sizes its tables by, goes by the rest.
        player_memory: usize = 0,

        /// Memory for tracking's tiles at most, whatever the slots.
        const tiles_memory_max = 256 * 1024 * 1024;

        /// The policy for a server with this many player slots, on top of the default for the
        /// entities themselves. Tracking keeps a bit for every slot in each tile it has masks for, in
        /// two rows per range for 64 columns, vanilla having five ranges. Players apart each have a
        /// tile of their own at least, so there is one for each slot while that fits the most tiles
        /// may take. Past it, more players apart than tiles fit exhausts the memory.
        pub fn forPlayers(slots: usize) Configuration {
            assert(slots != 0);
            const words = std.math.ceilPowerOfTwo(usize, std.math.divCeil(usize, slots, 64) catch unreachable) catch unreachable;
            const tile_bytes = 64 * 5 * 2 * words * 8;
            const tiles_bytes: usize = @min(slots * tile_bytes, tiles_memory_max);
            const player_bytes = slots * 6 * words * 8;
            const player_memory = std.mem.alignForward(usize, tiles_bytes + player_bytes, pool.page_bytes);
            return .{ .memory = 64 * 1024 * 1024 + player_memory, .player_memory = player_memory };
        }
    };

    /// Memory each entity takes at the least, across its directory entry, its row and its place.
    const min_entity_bytes = 256;

    /// A kind's traits, applied wherever the substrate keeps them. The same declared again is
    /// nothing new; another is an error.
    pub fn declare(self: *Entities, spec: KindSpec) !void {
        var kinds = spec.kinds.bits.iterator(.{});
        while (kinds.next()) |kind| {
            const wanted: Declared = .{ .sleeps = spec.sleeps, .turns_own = spec.turns == .own, .log_moves = spec.log_moves, .stored = spec.stored, .near_index = spec.near_index, .tracked = if (spec.tracking_range) |range| .{ .range = range, .max_range = spec.tracking_max_range orelse range } else null };
            if (self.declared[kind]) |known| {
                if (!std.meta.eql(known, wanted)) return error.KindDeclaredTwice;
                continue;
            }
            self.declared[kind] = wanted;
            const one: Kinds = .of(&.{@intCast(kind)});
            if (wanted.turns_own) self.places.keepsOwnTurns(one);
            if (!wanted.log_moves) self.places.space.unlogged_moves.bits.set(kind);
            if (!wanted.stored) self.places.space.unstored.bits.set(kind);
            if (wanted.near_index) try self.places.space.indexNear(@intCast(kind));
        }
        switch (spec.sleeps) {
            .never => {},
            .sleeper => |sleeper| try self.sleeping.register(spec.kinds, sleeper),
        }
    }

    /// How a declared kind is tracked, or null for one nobody is shown or none declared.
    pub fn trackedOf(self: *const Entities, kind: u32) ?Tracked {
        return (self.declared[kind] orelse return null).tracked;
    }

    pub fn isDeclared(self: *const Entities, kind: u32) bool {
        return self.declared[kind] != null;
    }

    const Declared = struct { sleeps: std.meta.Tag(sleep.Sleeping), turns_own: bool, log_moves: bool, stored: bool, near_index: bool, tracked: ?Tracked };

    /// An entity's body where it lies, by slot, while it is in the world: the first group of its
    /// row, good until the tick's end. A removed one has none.
    pub fn body(self: *Entities, slot: u32) ?*Body {
        const entry = self.directory.entry(slot);
        if (entry.block == directory.none) return null;
        const core = self.places.order.cores[entry.kind] orelse return null;
        if (!core.layout.body) return null;
        const found = core.bodyAt(self.pool.bytes(entry.block), entry.row);
        return if (found.removed) null else found;
    }

    /// A kind's entities have their rows in a table: walked by the tick order, maintained with the
    /// rest once a tick when nothing holds its rows.
    pub fn addTable(self: *Entities, kind: u32, core: *kind_table.Core) !void {
        try self.places.order.addTable(kind, core);
    }

    /// Every kind's table brought up to date: what left goes, and what slept or woke moves.
    pub fn maintainAll(self: *Entities) !void {
        self.places.space.releaseEmptied();
        const tick_order = &self.places.order;
        tick_order.endTick();
        for (tick_order.walked[0..tick_order.walked_count]) |core| try core.maintain();
    }

    pub const Dependencies = struct {
        record_workspaces: *records.Workspaces,
        metrics: *metrics.Registry,
        storage: storage.Space,
    };

    deps: Dependencies,
    /// For stores of entity state beside the bodies, which keep caches of their own.
    io: std.Io,
    next_id: Id,
    checkpointed_id: Id,
    /// The memory every component's records live in, and where each entity's lie.
    pool: Pool,
    directory: Directory,
    /// Each kind's traits, as its owner declared them.
    declared: [Kinds.max_kinds]?Declared = @splat(null),
    /// Why the server should stop after this tick: a bound nearly reached.
    stopping: ?anyerror = null,
    /// Where every entity of every kind is, and the one order they all tick in.
    places: Places,
    /// Which sleep, until when, and what wakes them.
    sleeping: Sleep,
    /// What ticks each kind, in the order they were told, and which ticks a kind.
    tickers: [max_tickers]Ticker = undefined,
    ticker_count: usize = 0,
    ticker_of: [Kinds.max_kinds]u8 = @splat(no_ticker),
    /// The kinds whose entities come into memory and leave it with their columns.
    holders: [max_holders]ColumnHolder = undefined,
    holder_count: usize = 0,

    const max_tickers = 8;
    const no_ticker = std.math.maxInt(u8);
    /// Entities a run hands its ticker at most.
    pub const run_max = 64;

    /// Entities next in the tick order whose rows lie side by side in one block of their kinds'
    /// table, from `first`: each column of the rows a plain slice, as `KindTable.slice` gives
    /// them, and the places the pass met them at, one entry each. Kinds without a table, as
    /// players, have no block.
    pub const Stretch = struct {
        block: ?kind_table.Page,
        first: u32,
        entries: []const order.Entry,
    };

    /// What ticks entities of some kinds: made ready before the pass, handed each stretch of
    /// them that comes next in the order, and done after it.
    pub const Ticker = struct {
        kinds: Kinds,
        /// The longest run it takes at once. A run's entities are taken from the order before
        /// the first ticks: a kind whose ticks change others of its kind takes them one at a time.
        batch: usize,
        context: *anyopaque,
        prepare: *const fn (*anyopaque) anyerror!void,
        run: *const fn (*anyopaque, Stretch) anyerror!void,
        finish: *const fn (*anyopaque) anyerror!void,

        pub fn init(comptime Context: type, context: *Context, kinds: Kinds, batch: usize) Ticker {
            assert(batch > 0 and batch <= run_max);
            const Adapter = struct {
                fn prepare(raw: *anyopaque) anyerror!void {
                    return Context.prepareTick(@ptrCast(@alignCast(raw)));
                }
                fn run(raw: *anyopaque, stretch: Stretch) anyerror!void {
                    return Context.tickRun(@ptrCast(@alignCast(raw)), stretch);
                }
                fn finish(raw: *anyopaque) anyerror!void {
                    return Context.finishTick(@ptrCast(@alignCast(raw)));
                }
            };
            return .{ .kinds = kinds, .batch = batch, .context = context, .prepare = Adapter.prepare, .run = Adapter.run, .finish = Adapter.finish };
        }
    };

    /// A kind whose entities of a column go to the store as it leaves memory and come back from
    /// it as it returns: told in the order kinds were added.
    pub const ColumnHolder = struct {
        context: *anyopaque,
        load: *const fn (*anyopaque, []const Column) anyerror!void,
        unload: *const fn (*anyopaque, []const Column) anyerror!void,

        pub fn init(comptime Context: type, context: *Context, comptime load: fn (*Context, []const Column) anyerror!void, comptime unload: fn (*Context, []const Column) anyerror!void) ColumnHolder {
            const Adapter = struct {
                fn loadColumn(raw: *anyopaque, columns: []const Column) anyerror!void {
                    return load(@ptrCast(@alignCast(raw)), columns);
                }
                fn unloadColumn(raw: *anyopaque, columns: []const Column) anyerror!void {
                    return unload(@ptrCast(@alignCast(raw)), columns);
                }
            };
            return .{ .context = context, .load = Adapter.loadColumn, .unload = Adapter.unloadColumn };
        }
    };
    const max_holders = 8;

    pub fn addColumnHolder(self: *Entities, holder: ColumnHolder) !void {
        if (self.holder_count == max_holders) return error.TooManyColumnHolders;
        self.holders[self.holder_count] = holder;
        self.holder_count += 1;
    }

    /// Columns came into memory and left it: those leaving go to the store, then those coming are
    /// read from it, kind by kind, each kind's columns in the order given. A column's entities join
    /// the tick order only once the column does, in the order they lie in it, which is the same.
    pub fn columnsChanged(self: *Entities, entered: []const Column, left: []const Column) !void {
        if (left.len != 0) for (self.holders[0..self.holder_count]) |holder| try holder.unload(holder.context, left);
        if (entered.len != 0) for (self.holders[0..self.holder_count]) |holder| try holder.load(holder.context, entered);
    }

    /// A kind's ticker; tickers are made ready in the order they are added.
    pub fn addTicker(self: *Entities, ticker: Ticker) !void {
        if (self.ticker_count == max_tickers) return error.TooManyTickers;
        for (0..Kinds.max_kinds) |kind| if (ticker.kinds.has(@intCast(kind))) {
            if (self.ticker_of[kind] != no_ticker) return error.KindTickedTwice;
            self.ticker_of[kind] = @intCast(self.ticker_count);
        };
        self.tickers[self.ticker_count] = ticker;
        self.ticker_count += 1;
    }

    /// Another kind for the ticker added with this context, as a plugin learns its kinds one by
    /// one while the server starts.
    pub fn addTickerKind(self: *Entities, context: *anyopaque, kind: u32) !void {
        for (self.tickers[0..self.ticker_count], 0..) |*ticker, index| {
            if (ticker.context != context) continue;
            if (self.ticker_of[kind] != no_ticker) return error.KindTickedTwice;
            self.ticker_of[kind] = @intCast(index);
            ticker.kinds.bits.set(kind);
            return;
        }
        return error.NoSuchTicker;
    }

    /// ServerLevel's entity tick list, once through: every entity in the order, of whatever
    /// kind, each run of one kind handed to its ticker in turn. Every ticker is made ready first
    /// and done after, one that failed getting ready included, the first failure told once all
    /// are done.
    pub fn tickAll(self: *Entities) !void {
        try self.settle();
        var failure: ?anyerror = null;
        var prepared: usize = 0;
        while (prepared < self.ticker_count) {
            const ticker = &self.tickers[prepared];
            prepared += 1;
            ticker.prepare(ticker.context) catch |err| {
                std.log.err("event=entities_tick_failed stage=prepare reason={t}", .{err});
                failure = err;
                break;
            };
        }
        // Sleepers due meet their turns, once every kind is ready for the tick.
        if (failure == null) self.sleeping.takeDue() catch |err| {
            std.log.err("event=entities_tick_failed stage=due reason={t}", .{err});
            failure = err;
        };
        if (failure == null) self.pass() catch |err| {
            std.log.err("event=entities_tick_failed stage=pass reason={t}", .{err});
            failure = err;
        };
        for (self.tickers[0..prepared]) |*ticker| ticker.finish(ticker.context) catch |err| {
            std.log.err("event=entities_tick_failed stage=finish reason={t}", .{err});
            if (failure == null) failure = err;
        };
        self.maintainAll() catch |err| {
            if (failure == null) failure = err;
        };
        if (failure) |err| return err;
    }

    fn pass(self: *Entities) !void {
        const tick_order = &self.places.order;
        try tick_order.begin();
        defer tick_order.end();
        var run: [run_max]order.Entry = undefined;
        // The first of the next run, met while gathering this one.
        var pending: ?order.Entry = null;
        while (true) {
            const first = pending orelse (tick_order.nextInPass() orelse return);
            pending = null;
            const at = self.ticker_of[first.kind];
            if (at == no_ticker) continue;
            const ticker = &self.tickers[at];
            tick_order.beginRun(first.sequence - 1);
            run[0] = first;
            var count: usize = 1;
            while (count < ticker.batch) {
                const next = tick_order.nextInPass() orelse break;
                if (self.ticker_of[next.kind] != at) {
                    pending = next;
                    break;
                }
                run[count] = next;
                count += 1;
            }
            try self.runStretches(ticker, run[0..count]);
            // Sleepers the run woke whose places it had passed take their turns now, in order,
            // before whatever comes after the run.
            while (tick_order.takeLate()) |late| {
                const late_at = self.ticker_of[late.kind];
                if (late_at == no_ticker) continue;
                try self.runStretches(&self.tickers[late_at], &.{late});
            }
        }
    }

    /// A run handed to its ticker a stretch at a time: those side by side at their places in one
    /// block together, one met at a place it is moving to alone. Rows move only between ticks, so
    /// where each lies holds while the run ticks.
    fn runStretches(self: *Entities, ticker: *const Ticker, entries: []const order.Entry) !void {
        // A ticker's kinds all have tables or none do.
        if (self.places.order.cores[entries[0].kind] == null) return ticker.run(ticker.context, .{ .block = null, .first = 0, .entries = entries });
        var start: usize = 0;
        while (start < entries.len) {
            const head = self.directory.entry(entries[start].slot);
            // Every member the pass meets has its row, in its kind's table.
            assert(head.block != directory.none);
            const core = self.places.order.cores[head.kind].?;
            const block = self.pool.bytes(head.block);
            const sequences = core.sequences(block);
            var end = start + 1;
            if (sequences[head.row] == entries[start].sequence) {
                while (end < entries.len) : (end += 1) {
                    const next = self.directory.entry(entries[end].slot);
                    if (next.block != head.block or next.row != head.row + (end - start) or sequences[next.row] != entries[end].sequence) break;
                }
            }
            self.places.order.beginStretch(entries[start].sequence - 1);
            try ticker.run(ticker.context, .{ .block = block, .first = head.row, .entries = entries[start..end] });
            start = end;
        }
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, configuration: Configuration, deps: Dependencies) !*Entities {
        const self = try allocate(allocator, io, configuration, deps);
        var sequence: [8]u8 = undefined;
        const length = try records.Table.init(deps.storage, deps.record_workspaces.resources).get(&.{0}, &sequence);
        if (length != null and length.? != sequence.len) return error.Corrupt;
        const next_id = if (length != null) std.mem.readInt(Id, &sequence, .little) else 1;
        if (next_id == 0) return error.Corrupt;
        self.next_id = next_id;
        self.checkpointed_id = next_id;
        return self;
    }

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, configuration: Configuration, deps: Dependencies) !*Entities {
        if (configuration.player_memory >= configuration.memory) return error.InvalidConfiguration;
        const self = try allocator.create(Entities);
        self.* = .{
            .deps = deps,
            .io = io,
            .next_id = 1,
            .checkpointed_id = 1,
            .pool = try .init(allocator, configuration.memory),
            .directory = undefined,
            .places = undefined,
            .sleeping = undefined,
        };
        // The most entities memory could hold, each at least its directory entry, its row and its
        // place: memory is the bound, and this only sizes what is kept by slot.
        self.directory = try .init(allocator, &self.pool, @min((configuration.memory - configuration.player_memory) / min_entity_bytes, std.math.maxInt(i32) - 1));
        self.places = try .init(allocator, &self.pool, &self.directory);
        self.sleeping = try .init(allocator, &self.places, self.directory.capacity());
        return self;
    }

    /// Reserves a contiguous range of ids.
    pub fn reserveIds(self: *Entities, count: usize) !Id {
        if (count > std.math.maxInt(Id) - self.next_id) return error.IdExhausted;
        const first = self.next_id;
        self.next_id += count;
        return first;
    }

    /// A copy of an entity's body, if it has one.
    pub fn getById(self: *Entities, entity: Id) !?Body {
        const slot = self.directory.slotOf(entity) orelse return null;
        return (self.body(slot) orelse return null).*;
    }

    /// An entity's body where it lies, good until the tick's end.
    pub fn bodyById(self: *Entities, entity: Id) !?*Body {
        return self.body(self.directory.slotOf(entity) orelse return null);
    }

    /// Replaces the body of an entity that has one.
    pub fn setById(self: *Entities, entity: Id, state: Body) !void {
        ((try self.bodyById(entity)) orelse unreachable).* = state;
    }

    // Riding, which every kind shares: what an entity rides, by slot.

    /// Entity.getVehicle.
    pub fn vehicleOf(self: *const Entities, slot: u32) ?u32 {
        const vehicle = self.directory.entry(slot).vehicle;
        return if (vehicle == directory.none) null else vehicle;
    }

    /// Entity.startRiding's link, made by the kind that carries it.
    pub fn ride(self: *Entities, rider: u32, vehicle: u32) void {
        assert(rider != vehicle and self.directory.entry(vehicle).vehicle == directory.none and self.directory.entry(rider).vehicle == directory.none);
        self.directory.entry(rider).vehicle = vehicle;
        self.directory.entry(vehicle).passengers += 1;
    }

    /// Entity.removeVehicle's link undone.
    pub fn alight(self: *Entities, rider: u32) void {
        const entry = self.directory.entry(rider);
        if (entry.vehicle == directory.none) return;
        self.directory.entry(entry.vehicle).passengers -= 1;
        entry.vehicle = directory.none;
    }

    /// Entity.isVehicle: something rides it.
    pub fn isVehicle(self: *const Entities, slot: u32) bool {
        return self.directory.entry(slot).passengers > 0;
    }

    /// Entity.getRootVehicle: what it rides at the bottom, or itself.
    pub fn rootOf(self: *const Entities, slot: u32) u32 {
        var root = slot;
        while (self.vehicleOf(root)) |vehicle| root = vehicle;
        return root;
    }

    pub fn hasById(self: *Entities, entity: Id) bool {
        const slot = self.directory.slotOf(entity) orelse return false;
        return self.body(slot) != null;
    }

    /// The directory slot of an entity coming into memory, made if it has none. A full
    /// directory is where vanilla would run out of heap.
    pub fn enter(self: *Entities, entity: Id, kind: u32) !u32 {
        if (self.directory.slotOf(entity)) |slot| return slot;
        return self.directory.add(entity, kind) catch |err| switch (err) {
            error.DirectoryFull => error.EntitiesFull,
            error.NetworkIdsExhausted => error.NetworkIdsExhausted,
            error.MemoryExhausted => error.MemoryExhausted,
        };
    }

    /// Network ids up to this are players', their slots plus one; entities in memory take those
    /// after `entity_ids_after`. Positive, as vanilla's are, and no higher than they must be: every
    /// entity packet carries one as a varint, two bytes up to `two_byte_ids` and three past it, where
    /// a negative id takes five. A server for more players than this does not start.
    pub const player_ids = 4096;
    /// A multiple of 40 past the players', so the phases vanilla reads from an id, id % 4 for an
    /// item's motion and id % 40 for an orb's merge group, are its slot's plus one.
    pub const entity_ids_after = 4120;
    const two_byte_ids = (1 << 14) - 1;

    comptime {
        assert(entity_ids_after >= player_ids);
        assert(entity_ids_after % 40 == 0 and entity_ids_after % 4 == 0);
        assert(entity_ids_after - player_ids < 40);
        // Most of the entities around a player have an id of two bytes.
        assert(two_byte_ids - entity_ids_after >= 12_000);
    }

    /// The id clients know an entity in memory by.
    pub fn networkOf(self: *const Entities, entity: Id) ?i32 {
        return networkOfSlot(self.directory.slotOf(entity) orelse return null);
    }

    pub fn networkOfSlot(slot: u32) i32 {
        return @intCast(@as(u64, slot) + 1 + entity_ids_after);
    }

    /// The slot of the entity clients know by an id, which must be one of an entity's.
    pub fn slotOfNetwork(wire_id: i32) u32 {
        assert(wire_id > entity_ids_after);
        return @intCast(wire_id - 1 - entity_ids_after);
    }

    /// The entity in memory clients know by an id.
    pub fn entityOfNetwork(self: *const Entities, wire_id: i32) ?Id {
        if (wire_id <= entity_ids_after) return null;
        const slot: u64 = slotOfNetwork(wire_id);
        if (slot >= self.directory.high()) return null;
        const entity = self.directory.entry(@intCast(slot)).id;
        return if (entity == 0) null else entity;
    }

    /// An entity kept in a kind's table leaves memory, its row gone first. A held slot stays
    /// taken until let go.
    pub fn leave(self: *Entities, slot: u32) void {
        const entry = self.directory.entry(slot);
        assert(entry.block == directory.none);
        // Placed, it would stay in the space with no slot to be found by.
        assert(entry.space_column == directory.none);
        self.places.order.leaveSlot(slot);
        if (entry.held) self.directory.retire(slot) else self.directory.remove(slot);
    }

    /// Keeps a slot, and so the network id clients know its entity by, from any new entity until
    /// every client was told the entity is gone; or lets it go, freeing it if the entity left.
    pub fn holdSlot(self: *Entities, slot: u32, hold: bool) void {
        const entry = self.directory.entry(slot);
        if (hold) {
            assert(!entry.retired);
            entry.held = true;
            return;
        }
        if (entry.retired) return self.directory.free(slot);
        entry.held = false;
    }

    /// The entity's entry, its records where they lie until the tick's end.
    pub fn resident(self: *Entities, slot: u32) *directory.Entry {
        return self.directory.entry(slot);
    }

    /// Why the server should stop after this tick, if a bound is nearly reached: past it, vanilla
    /// would crash, so stopping now checkpoints what the next tick might not finish.
    pub fn stopReason(self: *const Entities) ?anyerror {
        return self.stopping;
    }

    /// Pages kept free at the start of a tick: room for the tick to add entities in. Less than
    /// this, and the server stops after the tick rather than fail during the next.
    pub fn reservePages(self: *const Entities) usize {
        return @min(self.pool.pageCount() / 4, @max(8, self.pool.pageCount() / 32));
    }

    /// Looks again at how near each bound is.
    fn checkBounds(self: *Entities) void {
        const capacity = self.directory.capacity();
        self.stopping = if (capacity - self.directory.count() < @min(capacity / 2, @max(64, capacity / 256)))
            error.EntitiesFull
        else if (self.pool.freeCount() < self.reservePages())
            error.MemoryExhausted
        else if (self.directory.high() - self.directory.free_count + entity_ids_after > std.math.maxInt(i32))
            error.NetworkIdsExhausted
        else
            null;
    }

    /// Where nothing holds records, as at the start of a tick: tables are maintained, and how near
    /// each bound is is looked at again.
    pub fn settle(self: *Entities) !void {
        try self.maintainAll();
        self.checkBounds();
    }

    pub fn checkpoint(self: *Entities, at: storage.Space) !void {
        if (self.next_id == self.checkpointed_id) return;
        var sequence: [8]u8 = undefined;
        std.mem.writeInt(Id, &sequence, self.next_id, .little);
        try records.Table.init(at, self.deps.record_workspaces.resources).put(&.{0}, &sequence);
        self.checkpointed_id = self.next_id;
    }
};

pub const encoded_bytes = 81;

pub fn valid(state: Body) bool {
    var finite = std.math.isFinite(state.yaw) and std.math.isFinite(state.pitch);
    for (state.position ++ state.velocity) |value| finite = finite and std.math.isFinite(value);
    return finite;
}

/// A body as kept in a kind's record, beside its kind.
pub fn encode(kind: u32, state: Body, bytes: []u8) void {
    assert(bytes.len == encoded_bytes);
    assert(valid(state));
    std.mem.writeInt(u128, bytes[0..16], state.uuid, .little);
    std.mem.writeInt(u32, bytes[16..20], kind, .little);
    std.mem.writeInt(u32, bytes[20..24], state.world, .little);
    for (state.position ++ state.velocity, 0..) |value, i| std.mem.writeInt(u64, bytes[24 + i * 8 ..][0..8], @bitCast(value), .little);
    std.mem.writeInt(u32, bytes[72..76], @bitCast(state.yaw), .little);
    std.mem.writeInt(u32, bytes[76..80], @bitCast(state.pitch), .little);
    bytes[80] = 0;
}

/// A body read back from a record, and the kind it was kept with.
pub const Decoded = struct { kind: u32, body: Body };

pub fn decode(bytes: []const u8) !Decoded {
    if (bytes.len != encoded_bytes) return error.Corrupt;
    var state: Body = .{
        .uuid = std.mem.readInt(u128, bytes[0..16], .little),
        .world = std.mem.readInt(u32, bytes[20..24], .little),
        .position = undefined,
        .velocity = undefined,
        .yaw = @bitCast(std.mem.readInt(u32, bytes[72..76], .little)),
        .pitch = @bitCast(std.mem.readInt(u32, bytes[76..80], .little)),
    };
    for (&state.position, 0..) |*value, i| value.* = @bitCast(std.mem.readInt(u64, bytes[24 + i * 8 ..][0..8], .little));
    for (&state.velocity, 0..) |*value, i| value.* = @bitCast(std.mem.readInt(u64, bytes[48 + i * 8 ..][0..8], .little));
    if (!valid(state)) return error.Corrupt;
    return .{ .kind = std.mem.readInt(u32, bytes[16..20], .little), .body = state };
}

/// A body into a digest as the bench has always hashed one: its identity, kind, place, motion and
/// look, and a byte of flags no body has.
pub fn hashBody(hasher: *std.hash.Wyhash, kind: u32, state: Body) void {
    hasher.update(std.mem.asBytes(&state.uuid));
    hasher.update(std.mem.asBytes(&kind));
    inline for (.{ "world", "position", "velocity", "yaw", "pitch" }) |name| hasher.update(std.mem.asBytes(&@field(state, name)));
    hasher.update(&[_]u8{0});
}

test "a body round trips through its encoding" {
    const original: Body = .{ .uuid = 7, .world = 1, .position = .{ 1.5, 64, -2 }, .velocity = .{ 0, -0.08, 0.25 }, .yaw = 90, .pitch = -5 };
    var bytes: [encoded_bytes]u8 = undefined;
    encode(3, original, &bytes);
    try std.testing.expectEqual(Decoded{ .kind = 3, .body = original }, try decode(&bytes));
}

/// Where in the tick entities take their turns: placed after what players do and the world's
/// own ticks, before what replicates entities, as ServerLevel ticks its entity list.
pub const EntityTicks = struct {
    pub const id = "lightning_rod:entity_ticks";
    pub const Configuration = struct {};
    pub const Dependencies = struct { entities: *Entities };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*EntityTicks {
        const self = try allocator.create(EntityTicks);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *EntityTicks) !void {
        try self.deps.entities.tickAll();
    }
};

test "memory near full stops the server cleanly at the next tick's start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const held = try Entities.allocate(arena.allocator(), std.testing.io, .{ .memory = 64 * pool.page_bytes }, undefined);
    try held.settle();
    try std.testing.expectEqual(@as(?anyerror, null), held.stopReason());
    // Entities come until what is left is less than a tick's room.
    while (held.pool.freeCount() >= held.reservePages()) _ = try held.pool.take();
    try held.settle();
    try std.testing.expectEqual(@as(?anyerror, error.MemoryExhausted), held.stopReason());
}

test "network ids of players and entities never meet, and entities keep the phases their slots have" {
    for ([_]u32{ 0, 1, 39, 40, 12_262, 12_263, 1 << 20 }) |slot| {
        const id = Entities.networkOfSlot(slot);
        try std.testing.expect(id > Entities.player_ids and id > Entities.entity_ids_after);
        try std.testing.expectEqual(slot, Entities.slotOfNetwork(id));
        // As of ids from 1: an item's motion goes by id % 4, an orb's merge group by id % 40.
        try std.testing.expectEqual((slot + 1) % 4, @as(u32, @intCast(id)) % 4);
        try std.testing.expectEqual((slot + 1) % 40, @as(u32, @intCast(id)) % 40);
        // A varint of two bytes for the first of them.
        try std.testing.expectEqual(slot <= 12_262, id < 1 << 14);
    }
}

test "memory for more players grows with the rows they take and is whole pages" {
    var last: usize = 0;
    for ([_]usize{ 1, 64, 65, 512, 513, 1024, 2048, 5000, 65_536 }) |slots| {
        const config = Entities.Configuration.forPlayers(slots);
        try std.testing.expect(config.memory >= last and config.memory % pool.page_bytes == 0);
        // Room for entities stays the default's.
        try std.testing.expectEqual((Entities.Configuration{}).memory, config.memory - config.player_memory);
        last = config.memory;
    }
    try std.testing.expect(Entities.Configuration.forPlayers(32).memory >= (Entities.Configuration{}).memory);
}
