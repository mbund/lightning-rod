//! Entities of every kind: their ids, and the bodies they all have, in memory. What each kind
//! keeps besides lives with the kind, in tables of its own; where entities are and the order
//! they tick in are in places; what is kept for good goes to the store at checkpoints, each
//! entity under its column (see durable.zig).

const metrics = @import("metrics");
const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const lightning_rod = @import("lightning_rod");
const Inputs = lightning_rod.Inputs;
const Checkpoint = lightning_rod.Checkpoint;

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
pub const places = @import("places.zig");
pub const Places = places.Places;
pub const Reach = places.Reach;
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

/// Whether the simulation checks itself as it runs: every still path also runs its full tick on a
/// copy and asserts the two agree, and a checkpoint asserts it changed nothing. On in Debug, and
/// in any build the tick bench is given `-Dverify`.
pub const verify = @import("verify_options").verify;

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
        /// Its tracking range in blocks, EntityType clientTrackingRange times 16, and the most any of
        /// its entities' own ranges reach; null for one nobody is shown.
        tracking_range: ?u32 = null,
        tracking_max_range: ?u32 = null,
        /// The most any of its entities is half as wide, babies grown and all: within
        /// space.max_half_width, or the kind is refused when it is declared.
        half_width: f32,
    };

    /// A kind's tracking, as declared.
    pub const Tracked = struct { range: u32, max_range: u32 };

    pub const Configuration = struct {
        /// Memory entity state lives in: every table, of every kind, draws whole pages from it.
        /// The one bound: memory used up, the server stops cleanly, as vanilla runs out of heap.
        /// Null for a share of the pages of the process, as many as the machine has, with what
        /// `guaranteed` says always kept for entities whatever else takes: a test or embedder gives
        /// its own, so runs are alike on any machine.
        memory: ?usize = null,
        /// Of that memory, what rows kept for players take. It holds no entities, so how many there
        /// may be, which every kind sizes its tables by, goes by the rest.
        player_memory: usize = 0,

        /// Memory for tracking's tiles at most, whatever the slots.
        const tiles_memory_max = 256 * 1024 * 1024;

        /// What a share of the pages of the process keeps for entities: what the players' rows
        /// take, and as much again for entities as servers had to themselves when that was all
        /// they had.
        pub fn guaranteed(self: Configuration) usize {
            return 64 * 1024 * 1024 + self.player_memory;
        }

        /// The policy for a server with this many player slots. Tracking keeps a bit for every slot
        /// in each tile it has masks for, in two rows per range for 64 columns, vanilla having five
        /// ranges. Players apart each have a tile of their own at least, so there is one for each
        /// slot while that fits the most tiles may take. Past it, more players apart than tiles fit
        /// exhausts the memory.
        pub fn forPlayers(slots: usize) Configuration {
            assert(slots != 0);
            const words = std.math.ceilPowerOfTwo(usize, std.math.divCeil(usize, slots, 64) catch unreachable) catch unreachable;
            const tile_bytes = 64 * 5 * 2 * words * 8;
            const tiles_bytes: usize = @min(slots * tile_bytes, tiles_memory_max);
            const player_bytes = slots * 6 * words * 8;
            return .{ .player_memory = std.mem.alignForward(usize, tiles_bytes + player_bytes, pool.page_bytes) };
        }
    };

    /// Memory each entity takes at the least, across its directory entry, its row and its place.
    const min_entity_bytes = 256;

    /// A kind's traits, applied wherever the substrate keeps them. The same declared again is
    /// nothing new; another is an error.
    pub fn declare(self: *Entities, spec: KindSpec) !void {
        if (!(spec.half_width <= space.max_half_width)) return error.KindTooWide;
        var kinds = spec.kinds.bits.iterator(.{});
        while (kinds.next()) |kind| {
            const wanted: Declared = .{ .turns_own = spec.turns == .own, .log_moves = spec.log_moves, .stored = spec.stored, .near_index = spec.near_index, .tracked = if (spec.tracking_range) |range| .{ .range = range, .max_range = spec.tracking_max_range orelse range } else null };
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
    }

    /// How a declared kind is tracked, or null for one nobody is shown or none declared.
    pub fn trackedOf(self: *const Entities, kind: u32) ?Tracked {
        return (self.declared[kind] orelse return null).tracked;
    }

    pub fn isDeclared(self: *const Entities, kind: u32) bool {
        return self.declared[kind] != null;
    }

    const Declared = struct { turns_own: bool, log_moves: bool, stored: bool, near_index: bool, tracked: ?Tracked };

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

    /// Still entities: a kind marks a row still after a full tick proved the entity at a fixed
    /// point or on a closed form (`KindTable.Slice.setStill`), and its next ticks take the closed
    /// form until something that tick read may have changed. Whatever changes it clears the bit
    /// here: block edits near, bodies coming near or pushing, explosions, and each kind's own
    /// events. A still entity keeps its real place in the space, so those near a change are
    /// found as any are. Entities without a row have no bit. Its kind hears of it, as it does of
    /// an entity starting or stopping its turns (`KindTable.Core.owe`).
    pub fn stir(self: *Entities, slots: []const u32) void {
        for (slots) |slot| self.places.order.stirSlot(slot);
    }

    /// Whether the entity in a slot takes its turns: in the tick order, its column simulated.
    /// Kinds that keep their own turns have their own say.
    pub fn runs(self: *const Entities, slot: u32) bool {
        return self.directory.entry(slot).awake;
    }

    /// The tick under way, or between ticks the last one run.
    pub fn now(self: *const Entities) u64 {
        return self.inputs.?.tick;
    }

    /// Stirs every entity of some kinds whose box meets `box`.
    pub fn stirWithin(self: *Entities, world: u32, box: Box, kinds: Kinds) !void {
        const Stirring = struct {
            entities: *Entities,
            fn visit(stirring: *const @This(), entry: space.Entry) anyerror!bool {
                stirring.entities.stir(&.{entry.slot});
                return false;
            }
        };
        try self.places.space.each(world, box, kinds, &Stirring{ .entities = self }, Stirring.visit);
    }

    /// A kind's entities have their rows in a table: walked by the tick order, maintained with the
    /// rest once a tick when nothing holds its rows.
    pub fn addTable(self: *Entities, kind: u32, core: *kind_table.Core) !void {
        try self.places.order.addTable(kind, core);
    }

    /// Every kind's table brought up to date: what left goes, and what was placed again moves.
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
        /// When every client was told an entity is gone comes from the connections: a slot frees as a
        /// tick begins, as the tick before recorded it released.
        inputs: *Inputs,
        /// The pages of the process, shared with whatever else draws on them.
        memory: ?*lightning_rod.Memory = null,
    };

    deps: Dependencies,
    /// Where released slots are recorded, none for entities started outside a server, whose slots
    /// free as they are released.
    inputs: ?*Inputs = null,
    /// For stores of entity state beside the bodies, which keep caches of their own.
    io: std.Io,
    next_id: Id,
    checkpointed_id: Id,
    /// Where the store's runs ended, for still rows an earlier run wrote.
    store_runs: durable.Runs,
    /// The memory every component's records live in, and where each entity's lie.
    pool: Pool,
    directory: Directory,
    /// Each kind's traits, as its owner declared them.
    declared: [Kinds.max_kinds]?Declared = @splat(null),
    /// Where every entity of every kind is, and the one order they all tick in.
    places: Places,
    /// What ticks each kind, in the order they were told, and which ticks a kind.
    tickers: [max_tickers]Ticker = undefined,
    ticker_count: usize = 0,
    ticker_of: [Kinds.max_kinds]u8 = @splat(no_ticker),
    /// The longest stretch each kind's ticker takes, unbounded for a kind nothing ticks.
    longest: [Kinds.max_kinds]u32 = @splat(whole_blocks),
    /// The kinds whose entities come into memory and leave it with their columns.
    holders: [max_holders]ColumnHolder = undefined,
    holder_count: usize = 0,

    const max_tickers = 8;
    const no_ticker = std.math.maxInt(u8);
    /// Members of kinds without a table a stretch hands at most.
    pub const run_max = 64;
    /// A stretch as long as its block, for a ticker that takes its rows one at a time in place.
    pub const whole_blocks = std.math.maxInt(u32);

    pub const Stretch = order.Stretch;

    /// What ticks entities of some kinds: made ready before the pass, handed each stretch of
    /// them that comes next in the order, and done after it.
    pub const Ticker = struct {
        kinds: Kinds,
        /// The longest stretch it takes at once. A stretch's entities are taken from the order
        /// before the first ticks: a kind whose ticks change others of its kind beyond what their
        /// rows show takes them one at a time.
        batch: u32,
        context: *anyopaque,
        prepare: *const fn (*anyopaque) anyerror!void,
        run: *const fn (*anyopaque, Stretch) anyerror!void,
        finish: *const fn (*anyopaque) anyerror!void,

        pub fn init(comptime Context: type, context: *Context, kinds: Kinds, batch: u32) Ticker {
            assert(batch > 0);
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
            self.longest[kind] = ticker.batch;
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
            self.longest[kind] = ticker.batch;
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
        var bare: [run_max]order.Entry = undefined;
        while (tick_order.nextStretch(&self.longest, &bare)) |stretch| {
            const at = self.ticker_of[stretch.kind];
            if (at == no_ticker) continue;
            const ticker = &self.tickers[at];
            tick_order.beginRun(stretch.first_sequence - 1);
            try ticker.run(ticker.context, stretch);
            // Those the stretch resumed whose places it had passed take their turns now, in
            // order, before whatever comes after it.
            while (tick_order.takeLate()) |late| {
                const late_at = self.ticker_of[late.kind];
                if (late_at == no_ticker) continue;
                try self.tickers[late_at].run(self.tickers[late_at].context, tick_order.alone(late.slot, late.sequence));
            }
        }
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, configuration: Configuration, deps: Dependencies) !*Entities {
        const self = try allocate(allocator, io, configuration, deps);
        errdefer self.pool.leave();
        var sequence: [8]u8 = undefined;
        const length = try records.Table.init(deps.storage, deps.record_workspaces.resources).get(&.{0}, &sequence);
        if (length != null and length.? != sequence.len) return error.Corrupt;
        const next_id = if (length != null) std.mem.readInt(Id, &sequence, .little) else 1;
        if (next_id == 0) return error.Corrupt;
        self.next_id = next_id;
        self.checkpointed_id = next_id;
        self.store_runs = try .open(allocator, records.Table.init(deps.storage, deps.record_workspaces.resources), deps.inputs.tick);
        return self;
    }

    /// As its world closes: every page it holds of the pages of the process goes back.
    pub fn close(self: *Entities, _: *lightning_rod.Closing) void {
        self.pool.leave();
    }

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, configuration: Configuration, deps: Dependencies) !*Entities {
        const self = try allocator.create(Entities);
        self.* = .{
            .deps = deps,
            .io = io,
            .next_id = 1,
            .checkpointed_id = 1,
            .store_runs = .none(deps.inputs.tick),
            .pool = undefined,
            .directory = undefined,
            .places = undefined,
        };
        try self.pool.begin(allocator, .{ .name = "entities", .fixed = configuration.memory, .shared = if (deps.memory) |memory| try memory.pages() else null, .guaranteed = configuration.guaranteed() });
        errdefer self.pool.leave();
        const memory = self.pool.pageCount() * pool.page_bytes;
        if (configuration.player_memory >= memory) return error.InvalidConfiguration;
        // The most entities memory could hold, each at least its directory entry, its row and its
        // place: memory is the bound, and this only sizes what is kept by slot.
        self.directory = try .init(allocator, &self.pool, @min((memory - configuration.player_memory) / min_entity_bytes, std.math.maxInt(i32) - 1));
        self.places = try .init(allocator, &self.pool, &self.directory);
        // Reserved here, so a reservation holds the room a record of releases takes.
        self.inputs = deps.inputs;
        deps.inputs.reserveReleases(self.directory.capacity(), .init(Entities, self, freeSlot));
        return self;
    }

    /// Entities of their own for tests, with no server around them: `memory` bytes, and inputs
    /// of their own that no tick records.
    pub fn forTests(allocator: std.mem.Allocator, io: std.Io, memory: usize) !*Entities {
        const inputs = try allocator.create(Inputs);
        inputs.* = .{};
        var deps: Dependencies = undefined;
        deps.inputs = inputs;
        deps.memory = null;
        return allocate(allocator, io, .{ .memory = memory }, deps);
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

    /// An entity kept in a kind's table leaves memory, its row gone first. Its slot stays taken
    /// until the tick after every client was told it is gone, as clients answer when they answer.
    pub fn leave(self: *Entities, slot: u32) void {
        const entry = self.directory.entry(slot);
        assert(entry.block == directory.none);
        // Placed, it would stay in the space with no slot to be found by.
        assert(entry.space_column == directory.none);
        self.places.order.dropSlot(slot);
        const held = entry.held;
        self.directory.retire(slot);
        if (!held) self.release(slot);
    }

    /// Keeps a slot, and so the network id clients know its entity by, from any new entity until
    /// every client was told the entity is gone, or lets it go, releasing it if the entity left.
    pub fn holdSlot(self: *Entities, slot: u32, hold: bool) void {
        const entry = self.directory.entry(slot);
        if (hold) {
            assert(!entry.retired);
            entry.held = true;
            return;
        }
        const held = entry.held;
        entry.held = false;
        if (entry.retired and held) self.release(slot);
    }

    fn release(self: *Entities, slot: u32) void {
        const inputs = self.inputs orelse return self.freeSlot(slot);
        inputs.released(slot);
    }

    /// A released slot is free: no entity holds it and no client knows it. Whom clients know follows
    /// what reached them, so a replay's own tracking may hold a slot yet that the run it replays let
    /// go: the record frees it all the same.
    fn freeSlot(self: *Entities, slot: u32) void {
        const entry = self.directory.entry(slot);
        assert(entry.retired);
        assert(!entry.held or self.inputs.?.replaying());
        self.directory.free(slot);
    }

    /// The entity's entry, its records where they lie until the tick's end.
    pub fn resident(self: *Entities, slot: u32) *directory.Entry {
        return self.directory.entry(slot);
    }

    /// Where the entity's rows lie in the store and what they said, for its kind's saves.
    pub fn stored(self: *Entities, slot: u32) *durable.Stored {
        return &self.directory.entry(slot).stored;
    }

    /// Why the server should stop after this tick, if a bound is nearly reached: past it, vanilla
    /// would crash, so stopping now checkpoints what the next tick might not finish. Read as the
    /// tick ends, so what this tick took counts and the next begins with each bound's room. Memory
    /// holds nothing back: the tick that finds the pool empty fails with `MemoryExhausted`, is not
    /// committed, and the server stops at the tick before it.
    pub fn stopReason(self: *const Entities) ?anyerror {
        const capacity = self.directory.capacity();
        if (capacity - self.directory.count() < @min(capacity / 2, @max(64, capacity / 256))) return error.EntitiesFull;
        if (self.directory.high() - self.directory.free_count + entity_ids_after > std.math.maxInt(i32)) return error.NetworkIdsExhausted;
        return null;
    }

    /// Where nothing holds records, as at the start of a tick: tables are maintained.
    pub fn settle(self: *Entities) !void {
        try self.maintainAll();
    }

    /// The next id, this run's open the first time, and at a stop every kind hears each of its
    /// entities' rows may say less than it is: the kinds checkpoint after this, so a still
    /// entity's rows are written anchored at the stop, and a newer binary takes none of its still
    /// ticks. Crash recovery alone takes still ticks from an older anchor, up to the crash.
    pub fn checkpoint(self: *Entities, at: storage.Space, why: Checkpoint) !void {
        try self.store_runs.keep(records.Table.init(at, self.deps.record_workspaces.resources));
        if (why == .stop) self.places.order.oweAll();
        if (self.next_id == self.checkpointed_id) return;
        var sequence: [8]u8 = undefined;
        std.mem.writeInt(Id, &sequence, self.next_id, .little);
        try records.Table.init(at, self.deps.record_workspaces.resources).put(&.{0}, &sequence);
        self.checkpointed_id = self.next_id;
    }
};

/// What of a body begins its kind's rest row: its uuid, kind and world. The rest is its motion.
pub const identity_bytes = 16 + 4 + 4;

pub fn valid(state: Body) bool {
    var finite = std.math.isFinite(state.yaw) and std.math.isFinite(state.pitch);
    for (state.position ++ state.velocity) |value| finite = finite and std.math.isFinite(value);
    return finite;
}

/// A body as kept in a kind's rows: its identity, beside its kind, and its motion.
pub fn encode(kind: u32, state: Body, identity: *[identity_bytes]u8, motion: *[durable.Motion.bytes]u8) void {
    assert(valid(state));
    std.mem.writeInt(u128, identity[0..16], state.uuid, .little);
    std.mem.writeInt(u32, identity[16..20], kind, .little);
    std.mem.writeInt(u32, identity[20..24], state.world, .little);
    motion.* = motionOf(state).encode();
}

pub fn motionOf(state: Body) durable.Motion {
    return .{ .position = state.position, .velocity = state.velocity, .yaw = state.yaw, .pitch = state.pitch };
}

/// A body read back from its rows, and the kind it was kept with.
pub const Decoded = struct { kind: u32, body: Body };

pub fn decode(identity: *const [identity_bytes]u8, motion: *const [durable.Motion.bytes]u8) !Decoded {
    const moving = try durable.Motion.decode(motion);
    const state: Body = .{
        .uuid = std.mem.readInt(u128, identity[0..16], .little),
        .world = std.mem.readInt(u32, identity[20..24], .little),
        .position = moving.position,
        .velocity = moving.velocity,
        .yaw = moving.yaw,
        .pitch = moving.pitch,
    };
    return .{ .kind = std.mem.readInt(u32, identity[16..20], .little), .body = state };
}

/// A body into a digest as the bench has always hashed one: its identity, kind, place, motion and
/// look, and a byte of flags no body has.
pub fn hashBody(hasher: *std.hash.Wyhash, kind: u32, state: Body) void {
    // Laid out first and hashed in one update, the same bytes as one update a field.
    var bytes: [16 + 4 + 4 + 24 + 24 + 4 + 4 + 1]u8 = undefined;
    var at: usize = 0;
    inline for (.{ std.mem.asBytes(&state.uuid), std.mem.asBytes(&kind), std.mem.asBytes(&state.world), std.mem.asBytes(&state.position), std.mem.asBytes(&state.velocity), std.mem.asBytes(&state.yaw), std.mem.asBytes(&state.pitch), &[_]u8{0} }) |field| {
        bytes[at..][0..field.len].* = field.*;
        at += field.len;
    }
    assert(at == bytes.len);
    hasher.update(&bytes);
}

test "a body hashes as its fields hashed one by one" {
    const state: Body = .{ .uuid = 0x1234_5678_9abc, .world = 2, .position = .{ 1.5, -64, 3.25 }, .velocity = .{ 0.1, -0.08, 0 }, .yaw = 45, .pitch = -10 };
    var fields = std.hash.Wyhash.init(9);
    fields.update("before");
    fields.update(std.mem.asBytes(&state.uuid));
    fields.update(std.mem.asBytes(&@as(u32, 5)));
    inline for (.{ "world", "position", "velocity", "yaw", "pitch" }) |name| fields.update(std.mem.asBytes(&@field(state, name)));
    fields.update(&[_]u8{0});
    var whole = std.hash.Wyhash.init(9);
    whole.update("before");
    hashBody(&whole, 5, state);
    try std.testing.expectEqual(fields.final(), whole.final());
}

test "a body round trips through its encoding" {
    const original: Body = .{ .uuid = 7, .world = 1, .position = .{ 1.5, 64, -2 }, .velocity = .{ 0, -0.08, 0.25 }, .yaw = 90, .pitch = -5 };
    var identity: [identity_bytes]u8 = undefined;
    var motion: [durable.Motion.bytes]u8 = undefined;
    encode(3, original, &identity, &motion);
    try std.testing.expectEqual(Decoded{ .kind = 3, .body = original }, try decode(&identity, &motion));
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

test "an entity placed that finds no room in the order is neither placed nor in it, and leaves memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const held = try Entities.forTests(arena.allocator(), std.testing.io, 64 * pool.page_bytes);
    const shape: Shape = .{ .kind = 1, .half_width = 0.3, .height = 0.6 };
    // The first places its column, and kind 1 has no table: the order lists it among the bare.
    _ = try held.enter(1, shape.kind);
    try held.places.insert(1, 0, @splat(0.5), shape);
    // The bare list's page fills, the slot of the last comes, and then every page is taken.
    const per_page = pool.Array(order.Entry).per_page;
    for (2..per_page + 1) |id| _ = try held.places.order.joinSlot(try held.enter(id, shape.kind));
    const last = try held.enter(per_page + 1, shape.kind);
    while (held.pool.take()) |_| {} else |_| {}
    try std.testing.expectError(error.MemoryExhausted, held.places.insert(per_page + 1, 0, @splat(0.5), shape));
    const entry = held.directory.entry(last);
    try std.testing.expectEqual(directory.none, entry.space_column);
    try std.testing.expectEqual(@as(u64, 0), entry.sequence);
    held.leave(last);
}

test "entities share the pages of the process past what they once had, and at the end of them fail naming themselves" {
    for ([_]usize{ 128 * 1024 * 1024, (Entities.Configuration{}).guaranteed() }) |budget| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var memory: lightning_rod.Memory = .init(std.heap.page_allocator, std.testing.io);
        defer memory.deinit();
        memory.budget = budget;
        const inputs = try arena.allocator().create(Inputs);
        inputs.* = .{};
        var deps: Entities.Dependencies = undefined;
        deps.inputs = inputs;
        deps.memory = &memory;
        const held = try Entities.allocate(arena.allocator(), std.testing.io, .{}, deps);
        try std.testing.expectEqualStrings("entities", held.pool.name);
        _ = try held.enter(1, 1);
        while (held.pool.take()) |_| {} else |_| {}
        // Every page of the process is theirs, past the 64 MiB they once had to themselves.
        try std.testing.expect(held.pool.exhausted);
        try std.testing.expectEqual(budget, held.pool.held * pool.page_bytes);
        const failed = for (2..1 << 20) |id| {
            _ = held.enter(id, 1) catch |err| break err;
        } else unreachable;
        try std.testing.expectEqual(error.MemoryExhausted, failed);
    }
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

test "a pass hands each table's rows in stretches, broken where another table or a pause comes between" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const owner = try Entities.forTests(allocator, std.testing.io, 256 * pool.page_bytes);
    const Rows = KindTable(struct { body: Body, value: u32 });
    var first = try Rows.init(allocator, &owner.pool, &owner.directory, .of(&.{1}));
    var second = try Rows.init(allocator, &owner.pool, &owner.directory, .of(&.{2}));
    const tick_order = &owner.places.order;
    try tick_order.addTable(1, &first.core);
    try tick_order.addTable(2, &second.core);
    // Joined in this order, by kind.
    const kinds = [_]u32{ 1, 1, 1, 2, 2, 1, 1, 1, 1, 2 };
    var slots: [kinds.len]u32 = undefined;
    for (kinds, &slots, 1..) |kind, *slot, id| {
        slot.* = try owner.directory.add(id, kind);
        _ = try tick_order.joinSlot(slot.*);
        const table = if (kind == 1) &first else &second;
        try table.add(slot.*, .{ .body = .{ .uuid = id, .world = 0, .position = @splat(0) }, .value = @intCast(id) });
    }
    // The eighth is passed over: the stretch of the first kind breaks there.
    tick_order.pauseSlot(slots[7]);
    var longest: [order.max_kinds]u32 = @splat(Entities.whole_blocks);
    longest[1] = 3;
    var bare: [4]order.Entry = undefined;
    try tick_order.begin();
    var seen: [8][2]usize = undefined;
    var stretches: usize = 0;
    while (tick_order.nextStretch(&longest, &bare)) |stretch| {
        seen[stretches] = .{ stretch.kind, stretch.slots.len };
        // Its rows' slots are the entities' in their order.
        for (stretch.slots, 0..) |slot, at| try std.testing.expectEqual(Rows.stretched(stretch).slots()[at], slot);
        stretches += 1;
    }
    tick_order.end();
    const expected = [_][2]usize{ .{ 1, 3 }, .{ 2, 2 }, .{ 1, 2 }, .{ 1, 1 }, .{ 2, 1 } };
    try std.testing.expectEqualSlices([2]usize, &expected, seen[0..stretches]);
}
