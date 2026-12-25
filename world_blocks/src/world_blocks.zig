//! The blocks the tick reads, in memory for every column simulated and those around it, where they
//! lie. Columns come from the terrain thread, whole, and the domains hear of them, so that nothing
//! ticks in a column before the blocks around it are there. What is not in memory is not there to
//! the tick, as an unloaded chunk is not.
//!
//! Every change goes into one list, with what the block was, in the order they were made. Whoever
//! follows changes keeps a place in it and reads at its own turn.
//!
//! Setting a block writes it in memory, and the store hears of what a tick changed together, as the
//! tick ends or columns leave. Setting a block tells it, the one it replaces and those around it, as vanilla does, before the set
//! returns or goes on to the next.

const std = @import("std");
const chunks = @import("chunks");
const lightning_rod = @import("lightning_rod");
const system = lightning_rod.system;
const reactions = @import("reactions.zig");
const block_events = @import("block_events.zig");
const domains_module = @import("domains").domains;
const Worlds = @import("worlds").Worlds;
const BlockProperties = @import("block_properties").BlockProperties;
const world_light = @import("lighting").world_light;
const EntityData = @import("entity_data.zig").EntityData;
const Columns = @import("domains").columns.Columns;

const assert = std.debug.assert;
const Domains = domains_module.Domains;
const Column = domains_module.Column;
const Pages = chunks.section_tables.Pages;
const arrivals_module = @import("arrivals.zig");
const Arrivals = arrivals_module.Arrivals;

pub const View = chunks.section_tables.View;

/// A block set, and what it was.
pub const Change = extern struct {
    x: i32,
    z: i32,
    y: i16,
    world: u16,
    old: u16,
    new: u16,
    /// Whether clients are sent it, as Block.UPDATE_CLIENTS: a set without it changes the block
    /// unseen, until something else sends it.
    clients: bool = true,

    pub fn position(self: Change) chunks.Position {
        return .{ .x = self.x, .y = self.y, .z = self.z };
    }
};

pub const Changes = system.CursorList(Pages, Change);
pub const Cursor = system.Cursor;

/// A block to set.
pub const Edit = struct { position: chunks.Position, state: u16 };

/// Blocks of a section that changed one after another, for whoever follows changes as they are made.
pub const Batch = struct { section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16 };

pub const Follower = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, Batch) anyerror!void,

    pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context, Batch) anyerror!void) Follower {
        const Adapter = struct {
            fn call(raw: *anyopaque, batch: Batch) anyerror!void {
                return run(@ptrCast(@alignCast(raw)), batch);
            }
        };
        return .{ .context = context, .run = Adapter.call };
    }
};

/// A section in memory.
pub const Place = struct { row: u32, section: u8 };

/// The sections of the blocks in memory a reader read last, each found once for every read in it
/// after: kept while no section anywhere comes, goes or is set, which the blocks' stamp counts.
/// One a parity of the section's coordinates, so the up to eight sections a box no wider than one
/// keeps them all: a scan of the cells around a body crossing a section's edge finds each once.
pub const Nearest = struct {
    loaded: ?*const WorldBlocks = null,
    world: u32 = 0,
    /// The blocks' stamp as these sections were found.
    stamp: u64 = 0,
    /// By the low bit of each coordinate of the section, x | y << 1 | z << 2.
    sections: [8]Kept = @splat(.{}),

    const Kept = struct {
        /// The section's coordinates.
        at: [3]i32 = .{ 0, 0, 0 },
        view: ?View = null,
    };

    fn slotOf(at: [3]i32) usize {
        return @intCast((at[0] & 1) | (at[1] & 1) << 1 | (at[2] & 1) << 2);
    }

    /// A block of a section kept, if it lies there and nothing changed since: none otherwise.
    pub inline fn held(self: *const Nearest, loaded: *const WorldBlocks, world: u32, position: chunks.Position) ?u16 {
        if (self.loaded != loaded or self.world != world or self.stamp != loaded.sections.stamp) return null;
        const at: [3]i32 = .{ position.x >> 4, position.y >> 4, position.z >> 4 };
        const kept = &self.sections[slotOf(at)];
        const view = kept.view orelse return null;
        if (kept.at[0] != at[0] or kept.at[1] != at[1] or kept.at[2] != at[2]) return null;
        return view.get(chunks.localIndex(position));
    }

    /// A block, its section kept for the reads after: none where nothing is in memory, which is
    /// never kept.
    pub fn get(self: *Nearest, loaded: *const WorldBlocks, world: u32, position: chunks.Position) ?u16 {
        if (self.held(loaded, world, position)) |state| return state;
        if (self.loaded != loaded or self.world != world or self.stamp != loaded.sections.stamp) {
            self.* = .{ .loaded = loaded, .world = world, .stamp = loaded.sections.stamp };
        }
        const at: [3]i32 = .{ position.x >> 4, position.y >> 4, position.z >> 4 };
        const place = loaded.place(world, at[0], at[1], at[2]) orelse return null;
        const view = loaded.view(place);
        self.sections[slotOf(at)] = .{ .at = at, .view = view };
        return view.get(chunks.localIndex(position));
    }
};

pub const WorldBlocks = struct {
    pub const id = "lightning_rod:world_blocks";

    pub const Configuration = struct {
        /// Memory blocks in memory live in. The light of them lives in it too, in what the blocks
        /// leave. With none left columns wait for some, and where nothing ticks then is where they
        /// wait, which is told. Null for a share of the pages of the process, as many as the machine
        /// has, with `guaranteedMemory` always kept for the blocks whatever else takes, and with
        /// none to share for what every column the simulation has rows for takes at its widest
        /// (`formatMemory`). Only what columns use is ever touched. A test passes its own, so runs
        /// are alike on any machine.
        memory: ?usize = null,
        /// Columns at their widest whose pages the terrain thread holds at the most, which is what
        /// comes in a tick. Ordinary land takes a fraction as many, so far more of it comes.
        loads: usize = 64,
        /// Updates one change may set off, as vanilla bounds them. More are not run.
        updates: usize = 1_000_000,
        /// By state, the block it is of, as the registry has them.
        blocks_of: []const u16,
    };

    pub const Dependencies = struct {
        chunks: *chunks.Chunks,
        domains: *Domains,
        worlds: *Worlds,
        /// Which states carry block entities that send clients data of themselves. Without it no
        /// state does.
        blocks: ?*BlockProperties = null,
        digests: *lightning_rod.Digests,
        /// Columns come from the terrain thread when they come: each tick records which it took.
        inputs: *lightning_rod.Inputs,
        /// Block entities' data comes into memory with its column. Without it the store is read.
        columns: ?*Columns = null,
        /// The pages of the process, shared with whatever else draws on them.
        memory: ?*lightning_rod.Memory = null,
    };

    const sections_max = arrivals_module.sections_max;
    const biome_cells = chunks.encoding.biome_cells;
    /// Pages the tables beside a column's sections may begin as it comes: who holds each entry.
    const holder_pages = 4;
    /// Pages a column may take at the most.
    const column_pages = arrivals_module.column_pages + holder_pages;
    /// Pages the light of a column takes at its densest, as the light in memory keeps it here: both
    /// layers of every section and of the one past each end.
    pub const light_column_pages = arrivals_module.light_pages;
    /// Columns whose light reads ask of the light in memory at once, a delivery batch.
    pub const light_asks = 32;
    /// Pages the light in memory holds from the start for every column read asks for, at its
    /// densest.
    pub const light_kept_pages = std.math.divCeil(usize, light_asks * 2 * world_light.sections_max * world_light.section_bytes, Pages.page_bytes) catch unreachable;

    const Row = struct {
        state: enum { absent, waiting, there } = .absent,
        minimum: i32 = 0,
        count: u8 = 0,
        /// What a replayed tick's record says its blocks and its light hash to.
        version: u64 = 0,
        light_version: u64 = 0,
        /// The hand-over that has the last block set in the store while its column was wanted.
        edited: u64 = 0,
    };

    deps: Dependencies,
    pool: Pages.Pool,
    sections: chunks.Sections,
    /// By row and section. Those of a row are written as its column comes, and read only while it is
    /// there.
    biome_refs: []u32,
    biomes: Pages.Held(arrivals_module.Biomes),
    rows: []Row,
    arrivals: *Arrivals,
    /// Reads what is not in memory.
    client: chunks.Chunks.Client,
    /// The section `read` found last, for the reads near it after.
    nearest: Nearest = .{},
    /// The rows whose blocks came this tick, in order.
    came: []u32,
    came_count: usize = 0,
    /// Columns wanted whose blocks are not here.
    waiting: usize = 0,
    /// Whether columns wanted wait for room in the pool, and how many times they began to.
    full: bool = false,
    full_count: u64 = 0,
    /// Pages the terrain thread was last left with.
    pages_held: usize = 0,
    /// What ticks changed, in pages of `pool`: as many as its memory holds.
    changes: Changes,
    /// Where the list ended as the last two ticks began: what is before both has been read.
    ends: [2]u64 = @splat(0),
    failure: ?anyerror = null,
    followers: [followers_max]Follower = undefined,
    follower_count: usize = 0,
    /// How far followers have been told, and the store has been written to.
    told: Cursor = .{},
    written: Cursor = .{},
    /// Where the list ended as what was changed was last handed over.
    handed: u64 = 0,
    telling: bool = false,
    writing: bool = false,
    batch_edits: [batch_max]chunks.BlockEdit = undefined,
    batch_previous: [batch_max]u16 = undefined,
    /// What is written together, sorted by where it is.
    sorted: []Changed,
    write_edits: []chunks.BlockEdit,
    blocks_of: []const u16,
    handlers: reactions.Handlers,
    updates: reactions.Updates,
    events: block_events.Queue,
    /// Those not run this tick, as their columns do not tick, in pages of `pool`.
    put_back: system.CursorList(Pages, block_events.Event),
    event_handlers: []?block_events.Handler,
    /// Sets within handlers of sets.
    depth: usize = 0,
    /// Runs of sets whose followers are told once the run is done.
    held: usize = 0,
    /// Block entities whose blocks went, whose data goes from the store once the set is done.
    removals: [chunks.Chunks.block_entity_batch_max]Removal = undefined,
    removal_count: usize = 0,
    entity_data: ?*EntityData = null,
    /// Writing block entity data, of which the store tells this.
    storing: bool = false,
    /// Every block set and every block entity's data written, in order, hashed one after another:
    /// two runs that set the same blocks the same way agree on it.
    edits_hash: u64 = 0,
    /// Whoever keeps the light of the blocks here.
    light: ?LightHook = null,
    /// Blocks read, set and block entity data read where their column is not in memory, so the
    /// tick reads or writes the store for them. Vanilla loads the chunk there. Counted to learn
    /// whether anything does, and each kind told of once with where.
    outside: Outside = .{},

    pub const Outside = struct { reads: u64 = 0, edits: u64 = 0, data: u64 = 0 };

    /// What keeps the light of the blocks in memory. It takes the light that comes with columns, and
    /// hears of an edit before its blocks can be read in the store.
    pub const LightHook = struct {
        context: *anyopaque,
        /// Whether light read once as much was handed over is of the blocks around a column as they are.
        fits: *const fn (*anyopaque, arrivals_module.Column, u64) bool,
        /// The light that came is to be taken over, of the arrivals that say so. Whether there was
        /// room: without it none is.
        came: *const fn (*anyopaque, *arrivals_module.Batch) bool,
        /// A replayed tick waits for a column, whose light may wait for what the tick answers.
        waits: *const fn (*anyopaque) void,
        /// The changes listed since are about to be written.
        changes: *const fn (*anyopaque) void,
        /// A block set where nothing is in memory, in no list of changes, is about to be written.
        direct: *const fn (*anyopaque, u32, chunks.Position) void,
    };

    const no_biomes = std.math.maxInt(u32);
    const followers_max = 8;
    const batch_max = 4096;
    const write_max = 4096;
    /// Rows told of together.
    const batch_rows = 64;
    const Changed = struct { section: chunks.Section, cell: u12 };
    const Removal = struct { world: u32, position: chunks.Position, state: u16 };

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*WorldBlocks {
        const capacity = deps.domains.simulation.capacity();
        // Rows are read as far as two beyond the furthest a player simulates.
        const distances: usize = @intCast(deps.domains.simulation.maximum_radius + 3);
        if (configuration.blocks_of.len == 0 or configuration.updates == 0) return error.InvalidConfiguration;
        const self = try allocator.create(WorldBlocks);
        var blocks: usize = 0;
        for (configuration.blocks_of) |block| blocks = @max(blocks, block + 1);
        self.* = .{
            .deps = deps,
            .pool = undefined,
            .sections = undefined,
            .biome_refs = try system.Reserved(u32).places(allocator, capacity * sections_max),
            .biomes = undefined,
            .rows = try allocator.alloc(Row, capacity),
            .arrivals = undefined,
            .came = try allocator.alloc(u32, capacity),
            .client = try deps.chunks.simulation(1),
            .changes = undefined,
            .blocks_of = configuration.blocks_of,
            .handlers = try .init(allocator, configuration.blocks_of.len),
            .updates = try .init(allocator, configuration.updates),
            .events = undefined,
            .put_back = undefined,
            .sorted = try allocator.alloc(Changed, write_max),
            .write_edits = try allocator.alloc(chunks.BlockEdit, write_max),
            .event_handlers = try allocator.alloc(?block_events.Handler, blocks),
        };
        try self.pool.begin(allocator, .{ .name = "world_blocks", .fixed = configuration.memory, .shared = if (deps.memory) |memory| try memory.pages() else null, .guaranteed = guaranteedMemory(configuration.loads), .alone = formatMemory(capacity, configuration.loads) });
        errdefer self.pool.leave();
        if (self.pool.pageCount() < 2 * column_pages) return error.InvalidConfiguration;
        // Whatever else draws on the pages leaves room for one more column, and for its light.
        self.pool.keep(column_pages + (light_asks + 1) * light_column_pages);
        @memset(self.event_handlers, null);
        const marks = try allocator.alloc(u8, configuration.blocks_of.len);
        @memset(marks, 0);
        self.sections = try .init(allocator, &self.pool, marks, capacity, sections_max);
        self.arrivals = try .init(allocator, deps.chunks, &self.pool, marks, .{ .rows = capacity, .distances = distances, .room = configuration.loads, .pages = configuration.loads * (arrivals_module.column_pages + arrivals_module.light_pages) });
        self.biomes = try .init(allocator, &self.pool);
        self.changes = try .init(allocator, &self.pool);
        self.events = try .init(allocator, &self.pool);
        self.put_back = try .init(allocator, &self.pool);
        @memset(self.rows, .{});
        deps.domains.waitForBlocks();
        try deps.digests.register(.init(WorldBlocks, self, id, digest));
        // A tick takes a column and its light for each row at the most.
        deps.inputs.reserve(2 * capacity);
        self.arrivals.versions = deps.inputs.verify;
        // First of all who hear of edits, so the rest read what is so.
        try deps.chunks.observe(.init(self, changed));
        deps.chunks.setWriter(.init(WorldBlocks, self, write));
        // It reads only what is not in memory, where nothing waits to be written.
        self.client.settles = false;
        deps.domains.beforeMoving(.init(WorldBlocks, self, finish));
        if (deps.columns) |columns| self.entity_data = try .init(allocator, deps.chunks, columns, deps.memory);
        return self;
    }

    /// Startup only: by state, the bits sections are marked with for holding it.
    pub fn mark(self: *WorldBlocks, marks: []const u8) void {
        assert(marks.len == self.sections.marks.len);
        for (self.rows) |row| assert(row.state != .there);
        self.sections.marks = marks;
        self.arrivals.marks = marks;
    }

    /// Startup only: whether a section in memory holds a state from `first` to `last`, whose marks
    /// then may not change.
    pub fn holdsAny(self: *const WorldBlocks, first: u16, last: u16) bool {
        assert(first <= last);
        for (self.rows, 0..) |row, at| {
            if (row.state != .there) continue;
            for (0..row.count) |section| {
                const blocks = self.sections.view(@intCast(at), section);
                for (0..4096) |index| {
                    const state = blocks.get(@intCast(index));
                    if (state >= first and state <= last) return true;
                }
            }
        }
        return false;
    }

    /// A section in memory, none if its column is not or it is past the world's height.
    pub fn place(self: *const WorldBlocks, world: u32, x: i32, y: i32, z: i32) ?Place {
        const at = self.deps.domains.simulation.find(.{ .world = world, .x = x, .z = z });
        if (at == domains_module.none) return null;
        const row = &self.rows[at];
        if (row.state != .there) return null;
        const offset = y - row.minimum;
        if (offset < 0 or offset >= row.count) return null;
        return .{ .row = at, .section = @intCast(offset) };
    }

    pub fn view(self: *const WorldBlocks, at: Place) View {
        return self.sections.view(at.row, at.section);
    }

    /// A block, none where nothing is in memory.
    pub fn get(self: *const WorldBlocks, world: u32, position: chunks.Position) ?u16 {
        const at = self.place(world, position.x >> 4, position.y >> 4, position.z >> 4) orelse return null;
        return self.view(at).get(chunks.localIndex(position));
    }

    /// Blocks, in the order given, from memory where they are, else from the chunks, which may read or
    /// generate them first.
    pub fn read(self: *WorldBlocks, comptime count: usize, world: u32, positions: [count]chunks.Position) ![count]u16 {
        var states: [count]u16 = undefined;
        for (positions, &states) |position, *state| state.* = self.nearest.get(self, world, position) orelse outside: {
            if (self.inside(world, position)) self.countOutside(.reads, world, position);
            break :outside try self.client.getBlock(world, position);
        };
        return states;
    }

    fn countOutside(self: *WorldBlocks, comptime kind: std.meta.FieldEnum(Outside), world: u32, position: chunks.Position) void {
        const count = &@field(self.outside, @tagName(kind));
        if (count.* == 0) std.log.warn("event=blocks_outside kind={t} world={d} x={d} y={d} z={d}", .{ kind, world, position.x, position.y, position.z });
        count.* += 1;
    }

    /// A biome by quart coordinates, a block in four on each axis, none where nothing is in memory
    /// or the section was kept without.
    pub fn biome(self: *const WorldBlocks, world: u32, quart: [3]i32) ?u16 {
        const at = self.place(world, quart[0] >> 2, quart[1] >> 2, quart[2] >> 2) orelse return null;
        const ref = self.biome_refs[@as(usize, at.row) * sections_max + at.section];
        if (ref == no_biomes) return null;
        return self.biomes.at(ref)[@intCast(((quart[1] & 3) * 4 + (quart[2] & 3)) * 4 + (quart[0] & 3))];
    }

    /// Whether the blocks of a row's column are in memory.
    pub fn thereRow(self: *const WorldBlocks, row: u32) bool {
        return self.rows[row].state == .there;
    }

    /// Whether a column's blocks are in memory.
    pub fn holds(self: *const WorldBlocks, column: Column) bool {
        const row = self.deps.domains.simulation.find(column);
        return row != domains_module.none and self.rows[row].state == .there;
    }

    /// Startup only: who is told of what happens to blocks of these states.
    pub fn on(self: *WorldBlocks, kind: reactions.Kind, states: []const u16, handler: reactions.Handler) !void {
        for (states) |state| try self.handlers.add(kind, state, handler);
    }

    /// Startup only: who does what events of a block ask, whether it did anything.
    pub fn onEvent(self: *WorldBlocks, block: u16, handler: block_events.Handler) !void {
        if (self.event_handlers[block] != null) return error.DuplicateHandler;
        self.event_handlers[block] = handler;
    }

    /// Blocks are to do something later in the tick: ServerLevel.blockEvent. One that already waits
    /// keeps its place.
    pub fn addEvents(self: *WorldBlocks, events: []const block_events.Event) !void {
        for (events) |event| try self.events.add(event);
    }

    /// ServerLevel.runBlockEvents: those added meanwhile run as well, and those whose columns do not
    /// tick wait for the next time, in their order. Whoever is told is told of each that did something.
    pub fn runEvents(self: *WorldBlocks, ticks: block_events.Handler, tell_near: block_events.Handler) !void {
        assert(self.put_back.first == self.put_back.end);
        while (self.events.take()) |event| {
            if (!try ticks.run(ticks.context, event)) {
                (try self.put_back.add()).* = event;
                continue;
            }
            const state = (try self.read(1, event.world, .{event.position}))[0];
            if (self.blocks_of[state] != event.block) continue;
            const handler = self.event_handlers[event.block] orelse continue;
            if (try handler.run(handler.context, event)) _ = try tell_near.run(tell_near.context, event);
        }
        while (self.put_back.first < self.put_back.end) {
            try self.events.add(self.put_back.at(self.put_back.first).*);
            self.put_back.drop(self.put_back.first + 1);
        }
    }

    /// Sets blocks in order, each with all that comes of it before the next, as Level.setBlock. Within
    /// a handler what comes of it waits for that to return, as in vanilla.
    pub fn set(self: *WorldBlocks, world: u32, edits: []const Edit, flags: reactions.Flags) !void {
        return self.setLimited(world, edits, flags, 512);
    }

    /// As `set`, where shapes follow at most `limit` deep: for what a handler was told with one.
    pub fn setLimited(self: *WorldBlocks, world: u32, edits: []const Edit, flags: reactions.Flags, limit: u16) !void {
        errdefer self.updates.clear();
        for (edits) |edit| try self.setOne(world, edit, flags, limit);
        if (self.depth == 0 and self.held == 0) try self.catchUp();
    }

    /// Begins a run of sets, each still with all that comes of it before the next, whose followers
    /// are told together as `release` ends it: for a caller that sets block after block and reads
    /// nothing followers keep between them, as an explosion does.
    pub fn hold(self: *WorldBlocks) void {
        self.held += 1;
    }

    pub fn release(self: *WorldBlocks) !void {
        assert(self.held > 0);
        self.held -= 1;
        if (self.held == 0 and self.depth == 0) try self.catchUp();
    }

    /// A handler within a handler of a set, this often, is no block vanilla has.
    const depth_max = 64;

    fn setOne(self: *WorldBlocks, world: u32, edit: Edit, flags: reactions.Flags, limit: u16) !void {
        const position = edit.position;
        const state = edit.state;
        if (!self.inside(world, position)) return;
        const old = (try self.read(1, world, .{position}))[0];
        if (old == state) return;
        if (self.depth == depth_max) return error.ReactionsTooDeep;
        self.depth += 1;
        defer self.depth -= 1;
        try self.put(world, position, old, state, flags.clients);
        // LevelChunk.setBlockState: the block entity's side effects, then affectNeighborsAfterRemoval.
        if (!self.sameBlock(old, state)) {
            // Its block entity goes, and what clients were sent of it with it.
            if (self.carriesData(old)) try self.removeData(world, position, state);
            try self.handlers.tell(.block_entity_removed, .{ .world = world, .position = position, .state = old, .other = state, .flags = flags, .limit = limit });
            if (flags.neighbours or flags.moved) try self.handlers.tell(.removed, .{ .world = world, .position = position, .state = old, .other = state, .flags = flags, .limit = limit });
        }
        if (!self.sameBlock((try self.read(1, world, .{position}))[0], state)) return;
        if (!flags.skip_placed) try self.handlers.tell(.placed, .{ .world = world, .position = position, .state = state, .other = old, .flags = flags, .limit = limit });
        // Level.setBlock.
        if ((try self.read(1, world, .{position}))[0] != state) return;
        if (flags.neighbours) try self.updateNeighbours(world, position, self.blocks_of[old], .none);
        if (!flags.known_shape and limit > 0) {
            var onward = flags;
            onward.neighbours = false;
            onward.suppress_drops = false;
            for (reactions.shape_order) |direction| try self.updateShape(world, direction.from(position), direction.opposite(), state, onward, limit - 1);
        }
    }

    /// What clients are sent of a block entity, as BlockEntity.getUpdateTag makes it: network NBT,
    /// none for nothing.
    pub const Data = struct { position: chunks.Position, bytes: ?[]const u8 };

    /// Whether a state carries a block entity that sends clients data of itself.
    pub fn carriesData(self: *const WorldBlocks, state: u16) bool {
        const blocks = self.deps.blocks orelse return false;
        return blocks.carriesData(state);
    }

    /// Sets what clients are sent of block entities, in order, as BlockEntity.setChanged and
    /// markUpdated do: each block keeps its state, whoever follows changes hears of it as a change,
    /// and clients are sent it again with what it carries. The store holds it from here, where
    /// `chunks.Chunks.blockEntities` reads it.
    pub fn setData(self: *WorldBlocks, world: u32, entries: []const Data) !void {
        try self.flushRemovals();
        const blocks = self.deps.blocks orelse return error.NoBlockEntityData;
        var start: usize = 0;
        while (start < entries.len) {
            const batch = entries[start..@min(start + chunks.Chunks.block_entity_batch_max, entries.len)];
            var writes: [chunks.Chunks.block_entity_batch_max]chunks.Chunks.BlockEntityWrite = undefined;
            for (batch, writes[0..batch.len]) |entry, *stored| {
                const state = (try self.read(1, world, .{entry.position}))[0];
                const entity = blocks.entityType(state) orelse return error.NoBlockEntity;
                if (entry.bytes) |bytes| if (bytes.len > entity.data_max) return error.BlockEntityDataTooLarge;
                stored.* = .{ .position = entry.position, .state = state, .bytes = entry.bytes };
            }
            try self.storeData(world, writes[0..batch.len]);
            for (writes[0..batch.len]) |stored| {
                const position = stored.position;
                if (self.place(world, position.x >> 4, position.y >> 4, position.z >> 4) == null) continue;
                (try self.changes.add()).* = .{ .x = position.x, .z = position.z, .y = @intCast(position.y), .world = @intCast(world), .old = stored.state, .new = stored.state };
            }
            start += batch.len;
        }
        if (self.depth == 0 and self.held == 0) try self.catchUp();
    }

    /// Reads what block entities of a world were last set to send clients, in order, as
    /// `chunks.Chunks.blockEntities` does: null where a block holds none. From memory in a column
    /// loaded.
    pub fn data(self: *WorldBlocks, world: u32, positions: []const chunks.Position, output: *chunks.Chunks.DataRead) !void {
        try self.flushRemovals();
        const held = self.entity_data orelse return self.deps.chunks.blockEntities(world, positions, output);
        output.used = 0;
        for (positions, output.values, output.complete) |position, *value, *complete| {
            const room = output.bytes[output.used..];
            complete.* = true;
            value.* = switch (held.read(world, position, room)) {
                .bytes => |bytes| bytes,
                .none => null,
                .larger => larger: {
                    if (output.used == 0) return error.BufferTooSmall;
                    complete.* = false;
                    break :larger null;
                },
                .away => away: {
                    self.countOutside(.data, world, position);
                    var one: [1]?[]const u8 = undefined;
                    var read_: chunks.Chunks.DataRead = .{ .bytes = room, .values = &one, .complete = complete[0..1] };
                    self.deps.chunks.blockEntities(world, &.{position}, &read_) catch |err| {
                        if (err != error.BufferTooSmall or output.used == 0) return err;
                        complete.* = false;
                        break :away null;
                    };
                    break :away one[0];
                },
            };
            if (value.*) |bytes| output.used += bytes.len;
        }
    }

    fn removeData(self: *WorldBlocks, world: u32, position: chunks.Position, state: u16) !void {
        if (self.removal_count == self.removals.len) try self.flushRemovals();
        self.removals[self.removal_count] = .{ .world = world, .position = position, .state = state };
        self.removal_count += 1;
    }

    /// Removes from the store the data of block entities whose blocks went, in order, a world's
    /// together, each told with the state its cell holds now.
    fn flushRemovals(self: *WorldBlocks) !void {
        // Before the batch, which a safe build fills: most ticks remove no block entity.
        if (self.removal_count == 0) return;
        var writes: [chunks.Chunks.block_entity_batch_max]chunks.Chunks.BlockEntityWrite = undefined;
        var at: usize = 0;
        while (at < self.removal_count) {
            const world = self.removals[at].world;
            var count: usize = 0;
            while (at < self.removal_count and self.removals[at].world == world) : (at += 1) {
                const removal = self.removals[at];
                writes[count] = .{ .position = removal.position, .state = self.get(world, removal.position) orelse removal.state, .bytes = null };
                count += 1;
            }
            try self.storeData(world, writes[0..count]);
        }
        self.removal_count = 0;
    }

    /// Writes block entity data to the store, which tells this of the cells as edits to the states
    /// they hold: nothing to do here.
    fn storeData(self: *WorldBlocks, world: u32, writes: []const chunks.Chunks.BlockEntityWrite) !void {
        assert(!self.storing);
        for (writes) |stored| {
            self.hashEdit(world, stored.position, stored.state);
            self.edits_hash = std.hash.Wyhash.hash(self.edits_hash, stored.bytes orelse &.{});
        }
        self.storing = true;
        defer self.storing = false;
        try self.deps.chunks.setBlockEntities(world, writes);
        if (self.entity_data) |held| for (writes) |stored| try held.set(world, stored.position, stored.bytes);
    }

    fn hashEdit(self: *WorldBlocks, world: u32, position: chunks.Position, state: u16) void {
        var bytes: [18]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], world, .little);
        std.mem.writeInt(i32, bytes[4..8], position.x, .little);
        std.mem.writeInt(i32, bytes[8..12], position.y, .little);
        std.mem.writeInt(i32, bytes[12..16], position.z, .little);
        std.mem.writeInt(u16, bytes[16..18], state, .little);
        self.edits_hash = std.hash.Wyhash.hash(self.edits_hash, &bytes);
    }

    /// The blocks as set, by the hash of every edit so far.
    pub fn digest(self: *WorldBlocks) !u64 {
        return self.edits_hash;
    }

    fn sameBlock(self: *const WorldBlocks, a: u16, b: u16) bool {
        return self.blocks_of[a] == self.blocks_of[b];
    }

    /// Whether blocks can be there: Level.isInValidBounds.
    pub fn inside(self: *const WorldBlocks, world: u32, position: chunks.Position) bool {
        const edge = 30_000_000;
        if (position.x < -edge or position.x >= edge or position.z < -edge or position.z >= edge) return false;
        const definition = self.deps.worlds.get(world) orelse return false;
        const bottom = definition.dimension.minimumSection() * 16;
        return position.y >= bottom and position.y < bottom + @as(i32, @intCast(definition.dimension.sectionCount() * 16));
    }

    /// The six blocks around one are told that it changed, all but one if `skip` says so.
    pub fn updateNeighbours(self: *WorldBlocks, world: u32, position: chunks.Position, source: u16, skip: reactions.Direction) !void {
        try self.update(.{ .x = position.x, .y = position.y, .z = position.z, .world = world, .other = source, .kind = .neighbours, .skip = skip, .at = if (skip == reactions.neighbour_order[0]) 1 else 0 });
    }

    /// One block is told that a neighbour changed.
    pub fn updateNeighbour(self: *WorldBlocks, world: u32, position: chunks.Position, source: u16) !void {
        try self.update(.{ .x = position.x, .y = position.y, .z = position.z, .world = world, .other = source, .kind = .neighbour });
    }

    /// A block is told that its neighbour towards `direction` is of a state now.
    pub fn updateShape(self: *WorldBlocks, world: u32, position: chunks.Position, direction: reactions.Direction, neighbour: u16, flags: reactions.Flags, limit: u16) !void {
        try self.update(.{ .x = position.x, .y = position.y, .z = position.z, .world = world, .other = neighbour, .kind = .shape, .at = @backingInt(direction), .flags = @bitCast(flags), .limit = limit });
    }

    fn update(self: *WorldBlocks, added: reactions.Updates.Update) !void {
        if (!self.updates.add(added)) return;
        defer self.updates.clear();
        while (self.updates.top()) |top| {
            // Until what it set off has to run first, or it is done.
            while (self.updates.layer == 0) {
                const done = try self.runNext(top);
                if (!done) continue;
                self.updates.pop();
                break;
            }
        }
    }

    /// Runs the next of an update. Whether that was its last.
    fn runNext(self: *WorldBlocks, top: *reactions.Updates.Update) !bool {
        const position: chunks.Position = .{ .x = top.x, .y = top.y, .z = top.z };
        switch (top.kind) {
            .neighbours => {
                const told = reactions.neighbour_order[top.at];
                top.at += 1;
                if (top.at < 6 and reactions.neighbour_order[top.at] == top.skip) top.at += 1;
                const done = top.at >= 6;
                try self.tell(.neighbour, top.world, told.from(position), top.other, .none, .{}, 0);
                return done;
            },
            .neighbour => try self.tell(.neighbour, top.world, position, top.other, .none, .{}, 0),
            .shape => try self.tell(.shape, top.world, position, top.other, @fromBackingInt(top.at), @bitCast(top.flags), top.limit),
        }
        return true;
    }

    fn tell(self: *WorldBlocks, kind: reactions.Kind, world: u32, position: chunks.Position, other: u16, direction: reactions.Direction, flags: reactions.Flags, limit: u16) !void {
        if (!self.inside(world, position)) return;
        const state = (try self.read(1, world, .{position}))[0];
        try self.handlers.tell(kind, .{ .world = world, .position = position, .state = state, .other = other, .direction = direction, .flags = flags, .limit = limit });
    }

    /// Startup only: who hears of changes, a section's together, once the set that made them is done
    /// and before anything else in the tick goes on.
    pub fn follow(self: *WorldBlocks, follower: Follower) !void {
        if (self.follower_count == followers_max) return error.FollowerCapacity;
        self.followers[self.follower_count] = follower;
        self.follower_count += 1;
    }

    /// Changes made that followers have not been told of: those after the batch they are told now.
    pub fn untold(self: *const WorldBlocks) Cursor {
        return self.told;
    }

    /// Writes a block where it lies, or in the store where nothing is in memory.
    fn put(self: *WorldBlocks, world: u32, position: chunks.Position, old: u16, state: u16, clients: bool) !void {
        self.hashEdit(world, position, state);
        const at = self.place(world, position.x >> 4, position.y >> 4, position.z >> 4) orelse {
            self.countOutside(.edits, world, position);
            if (self.light) |hook| hook.direct(hook.context, world, position);
            return self.deps.chunks.setBlock(world, position, state);
        };
        const was = try self.sections.set(at.row, at.section, chunks.localIndex(position), state);
        assert(was == old);
        (try self.changes.add()).* = .{ .x = position.x, .z = position.z, .y = @intCast(position.y), .world = @intCast(world), .old = old, .new = state, .clients = clients };
        // A path found again is found against the world as of its edit: what is told at once is bounded.
        if (self.changes.end - self.told.at >= write_max) try self.catchUp();
    }

    /// Followers hear of what they have not yet, as of what was set past this in the store, which is
    /// told of nowhere else. For those that are about to act on what they follow.
    pub fn catchUp(self: *WorldBlocks) !void {
        try self.flushRemovals();
        // What followers change is told once they are done with what they are told now.
        if (self.telling) return;
        self.telling = true;
        defer self.telling = false;
        while (self.told.at < self.changes.end) {
            const first = self.changes.at(self.told.at).*;
            const section = chunks.sectionAt(first.world, first.position());
            var count: usize = 0;
            while (count < batch_max and self.told.at < self.changes.end) : (count += 1) {
                const change = self.changes.at(self.told.at).*;
                if (!std.meta.eql(chunks.sectionAt(change.world, change.position()), section)) break;
                self.batch_edits[count] = .{ .index = chunks.localIndex(change.position()), .state = change.new };
                self.batch_previous[count] = change.old;
                self.told.at += 1;
            }
            const batch: Batch = .{ .section = section, .edits = self.batch_edits[0..count], .previous = self.batch_previous[0..count] };
            for (self.followers[0..self.follower_count]) |follower| try follower.run(follower.context, batch);
        }
    }

    /// What leaves memory is written while it is there.
    fn finish(self: *WorldBlocks) void {
        self.write() catch |err| {
            self.failure = err;
        };
        self.catchUp() catch |err| {
            self.failure = err;
        };
    }

    /// Writes to the store what changed in memory since the last time, as it is now, a section's
    /// together.
    pub fn write(self: *WorldBlocks) !void {
        if (self.writing) return;
        if (self.light) |hook| if (self.written.at < self.changes.end) hook.changes(hook.context);
        try self.flushRemovals();
        self.writing = true;
        defer self.writing = false;
        while (self.written.at < self.changes.end) {
            var count: usize = 0;
            while (count < write_max and self.written.at < self.changes.end) : (self.written.at += 1) {
                const change = self.changes.at(self.written.at).*;
                const section = chunks.sectionAt(change.world, change.position());
                // What is not in memory was written as it was set.
                if (self.place(section.world, section.x, section.y, section.z) == null) continue;
                self.sorted[count] = .{ .section = section, .cell = chunks.localIndex(change.position()) };
                count += 1;
            }
            std.sort.pdq(Changed, self.sorted[0..count], {}, sortsBefore);
            var at: usize = 0;
            while (at < count) {
                var batch: [32]chunks.SectionEdits = undefined;
                var sections: usize = 0;
                var edits: usize = 0;
                while (sections < batch.len and at < count) : (sections += 1) {
                    const section = self.sorted[at].section;
                    const begin = edits;
                    const view_of = self.view(self.place(section.world, section.x, section.y, section.z).?);
                    while (at < count and std.meta.eql(self.sorted[at].section, section)) : (at += 1) {
                        const cell = self.sorted[at].cell;
                        // Changed more than once, it is written once.
                        if (edits > begin and self.write_edits[edits - 1].index == cell) continue;
                        self.write_edits[edits] = .{ .index = cell, .state = view_of.get(cell) };
                        edits += 1;
                    }
                    batch[sections] = .{ .section = section, .edits = self.write_edits[begin..edits] };
                }
                try self.deps.chunks.setSections(batch[0..sections]);
            }
        }
        if (self.handed == self.changes.end) return;
        self.handed = self.changes.end;
        self.arrivals.handOver();
    }

    /// The hand-over that has every change listed until now.
    pub fn handOverOf(self: *const WorldBlocks) u64 {
        return self.arrivals.handed.load(.monotonic) + @intFromBool(self.handed != self.changes.end);
    }

    fn sortsBefore(_: void, a: Changed, b: Changed) bool {
        if (a.section.world != b.section.world) return a.section.world < b.section.world;
        if (a.section.x != b.section.x) return a.section.x < b.section.x;
        if (a.section.z != b.section.z) return a.section.z < b.section.z;
        if (a.section.y != b.section.y) return a.section.y < b.section.y;
        return a.cell < b.cell;
    }

    /// Follows the domains, which moved before this in the tick.
    pub fn tick(self: *WorldBlocks) !void {
        if (self.failure) |err| return err;
        // All of it was, before the domains moved.
        assert(self.written.at == self.changes.end and self.told.at == self.changes.end);
        // Every reader of changes had its turn since: what was there two ticks ago goes.
        self.changes.drop(self.ends[0]);
        self.ends = .{ self.ends[1], self.changes.end };
        const simulation = &self.deps.domains.simulation;
        try self.followDomains(simulation);
        try self.arrive();
        self.ask();
    }

    /// Lets the columns go that are readable no more, and wants those that began to be.
    fn followDomains(self: *WorldBlocks, simulation: *const Domains.Simulation) !void {
        var rows: [batch_rows]u32 = undefined;
        var stopped = simulation.stopped(.readable);
        while (stopped.len > 0) {
            const count = @min(stopped.len, rows.len);
            for (rows[0..count], stopped[0..count]) |*row, change| {
                self.forget(change.row);
                row.* = change.row;
            }
            self.arrivals.forget(rows[0..count]);
            stopped = stopped[count..];
        }
        var wants: [batch_rows]arrivals_module.Want = undefined;
        var count: usize = 0;
        for (simulation.started(.readable)) |change| {
            const world = self.deps.worlds.get(change.column.world) orelse continue;
            const sections = world.dimension.sectionCount();
            if (sections == 0 or sections > sections_max) return error.WorldTooTall;
            self.rows[change.row] = .{ .state = .waiting, .minimum = world.dimension.minimumSection(), .count = @intCast(sections) };
            self.waiting += 1;
            wants[count] = .{ .row = change.row, .column = .{ .world = change.column.world, .x = change.column.x, .z = change.column.z, .minimum = world.dimension.minimumSection(), .count = @intCast(sections) }, .distance = change.distance, .skylight = world.dimension.skylight };
            count += 1;
            if (count < wants.len) continue;
            self.arrivals.want(&wants);
            count = 0;
        }
        self.arrivals.want(wants[0..count]);
    }

    fn forget(self: *WorldBlocks, row: u32) void {
        switch (self.rows[row].state) {
            .absent => {},
            .waiting => self.waiting -= 1,
            .there => {
                self.sections.unload(row);
                for (self.biome_refs[@as(usize, row) * sections_max ..][0..sections_max]) |*ref| {
                    if (ref.* == no_biomes) continue;
                    const at = ref.*;
                    ref.* = no_biomes;
                    self.dropBiomes(at);
                }
            },
        }
        self.rows[row] = .{};
    }

    fn dropBiomes(self: *WorldBlocks, at: usize) void {
        const moved = self.biomes.drop(at) orelse return;
        self.biome_refs[moved.ref] = @intCast(moved.to);
    }

    /// Takes the columns that came, and records which. A replayed tick takes those its record names,
    /// waiting for them.
    fn arrive(self: *WorldBlocks) !void {
        self.came_count = 0;
        const inputs = self.deps.inputs;
        self.arrivals.replaying = inputs.replaying();
        if (!inputs.replaying()) {
            _ = try self.keep();
            return;
        }
        var still: usize = 0;
        while (inputs.take(.blocks)) |named| : (still += 1) {
            const row = try self.namedRow(named);
            if (self.rows[row].state != .waiting) return error.ReplayDiverged;
            self.rows[row].version = named.version;
            self.arrivals.name(row, .blocks);
        }
        while (inputs.take(.light)) |named| : (still += 1) {
            const row = try self.namedRow(named);
            self.rows[row].light_version = named.version;
            self.arrivals.name(row, .light);
        }
        const since = inputs.waitStart();
        while (true) {
            still -= try self.keep();
            if (still == 0) return;
            self.ask();
            if (self.light) |hook| hook.waits(hook.context);
            try inputs.wait(since);
        }
    }

    fn namedRow(self: *const WorldBlocks, named: lightning_rod.Inputs.Arrival) !u32 {
        const row = self.deps.domains.simulation.find(.{ .world = named.world, .x = named.x, .z = named.z });
        if (row == domains_module.none) return error.ReplayDiverged;
        return row;
    }

    /// Takes over the pages of what came, and keeps the blocks and the light still wanted that nothing
    /// changed since. What it could not take is asked for again: blocks changed since, and light that is
    /// not of the blocks around it, or that found no room. How many of either were kept.
    fn keep(self: *WorldBlocks) !usize {
        const batch = try self.arrivals.take();
        if (batch.count == 0) return 0;
        var kept: usize = 0;
        for (batch.all()) |*arrival| {
            if (!self.arrivals.current(arrival)) continue;
            const row = &self.rows[arrival.row];
            assert(arrival.blocks == (row.state == .waiting) and row.state != .absent);
            arrival.takes_blocks = arrival.blocks and row.edited <= arrival.handed and self.arrivals.takesBlocks(arrival.row);
            // Light is of blocks: none is kept for a column whose blocks are not here.
            arrival.takes_light = arrival.lit and (arrival.takes_blocks or !arrival.blocks) and self.arrivals.takesLight(arrival.row) and self.light.?.fits(self.light.?.context, arrival.column, arrival.handed);
            // Noted before their pages are taken, which may end the tick: its record says what it took.
            if (arrival.takes_blocks) try self.took(.blocks, arrival.column, arrival.version, row.version);
            kept += @intFromBool(arrival.takes_blocks);
        }
        try self.keepBlocks(batch);
        // Light that finds no room ends no tick.
        const room = if (self.light) |hook| hook.came(hook.context, batch) else true;
        for (batch.all()) |*arrival| {
            if (!self.arrivals.current(arrival)) continue;
            arrival.takes_light = arrival.takes_light and room;
            arrival.wants = if (arrival.blocks and !arrival.takes_blocks) .column else if (!arrival.takes_light and self.arrivals.keepsLight(arrival.column.count)) .light else .none;
            if (arrival.takes_light) try self.took(.light, arrival.column, arrival.light_version, self.rows[arrival.row].light_version);
            kept += @intFromBool(arrival.takes_light);
        }
        self.arrivals.settle(batch.all());
        return kept;
    }

    /// The tick takes a column's blocks or its light: its record names them, and a replay holds them to
    /// what its record named.
    fn took(self: *WorldBlocks, kind: lightning_rod.Inputs.Kind, column: arrivals_module.Column, version: u64, named: u64) !void {
        const inputs = self.deps.inputs;
        if (!inputs.replaying()) return inputs.note(.{ .kind = kind, .world = column.world, .x = column.x, .z = column.z, .version = version });
        if (version != named) return error.ReplayDiverged;
    }

    fn keepBlocks(self: *WorldBlocks, batch: *arrivals_module.Batch) !void {
        const sections = try self.sections.adopt(&batch.sections);
        const biomes = try self.biomes.adopt(&batch.biomes);
        for (batch.all()) |*arrival| {
            if (!arrival.takes_blocks) continue;
            const row = arrival.row;
            const count = arrival.column.count;
            for (arrival.sections[0..count], 0..) |filed, section| self.sections.bring(row, section, filed, &sections);
            const first = @as(usize, row) * sections_max;
            @memset(self.biome_refs[first..][0..sections_max], no_biomes);
            for (arrival.biomes[0..count], first..) |place_of, ref| {
                const at = biomes.of(place_of orelse continue);
                self.biomes.hold(at, .{ .ref = @intCast(ref) });
                self.biome_refs[ref] = @intCast(at);
            }
            self.rows[row].state = .there;
            self.waiting -= 1;
            self.came[self.came_count] = row;
            self.came_count += 1;
            self.deps.domains.blocksCame(row);
        }
        // Once every other is held, as one that goes gives its place to the last held.
        for (batch.all()) |*arrival| if (arrival.blocks and !arrival.takes_blocks) {
            for (arrival.sections[0..arrival.column.count]) |filed| self.sections.refuse(filed, &sections);
            for (arrival.biomes[0..arrival.column.count]) |place_of| if (place_of) |at| self.dropBiomes(biomes.of(at));
        };
    }

    /// As its world closes: every page it holds of the pages of the process goes back.
    pub fn close(self: *WorldBlocks, _: *lightning_rod.Closing) void {
        const outside = self.outside;
        if (outside.reads + outside.edits + outside.data != 0) std.log.warn("event=blocks_outside_total reads={d} edits={d} data={d}", .{ outside.reads, outside.edits, outside.data });
        if (self.entity_data) |held| held.close();
        self.pool.leave();
    }

    /// What every column the simulation has rows for takes at the most: its sections at their
    /// widest and its light at its densest, beside what the blocks keep to ask for columns and what
    /// the light in memory keeps for reads. Changes a tick makes come from what is left.
    pub fn formatMemory(rows: usize, loads: usize) usize {
        return (rows * (column_pages + light_column_pages) + (loads + 1) * column_pages + light_kept_pages) * Pages.page_bytes;
    }

    /// What a share of the pages of the process keeps for the blocks whatever else takes, so no
    /// farm of entities leaves the terrain still: room to ask for every column the loads hold and
    /// one more, each at its widest, the light of as many as the light in memory asks for at once
    /// and one more, at its densest, and what the light in memory keeps for reads.
    pub fn guaranteedMemory(loads: usize) usize {
        return ((loads + 1) * column_pages + (light_asks + 1) * light_column_pages + light_kept_pages) * Pages.page_bytes;
    }

    /// The fewest pages a pool holding this many still has free to ask for a column with none on its
    /// way, the column at its widest. For whoever sizes the pool. Nothing is held back for what a
    /// tick sets: the tick that finds the pool empty fails with `MemoryExhausted`, is not committed,
    /// and the server stops at the tick before it.
    pub fn poolPages(held: usize) usize {
        return held + column_pages + light_column_pages;
    }

    /// Pages left free for one more column and its light. Whatever else takes pages from the pool
    /// leaves these, as columns come before all that is made of them.
    pub fn keptPages(self: *const WorldBlocks) usize {
        return column_pages + self.arrivals.lightPages();
    }

    /// Whether columns wanted are on their way, rather than waiting for room.
    pub fn coming(self: *const WorldBlocks) bool {
        return self.waiting != 0 and !self.full;
    }

    /// Columns wanted wait for room in the pool: told once as they begin to, and again once
    /// they wait no more and begin again. Whoever reads the log learns what bound it was.
    fn tellFull(self: *WorldBlocks) void {
        if (self.full) return;
        self.full = true;
        self.full_count += 1;
        var players: usize = 0;
        for (self.deps.domains.simulation.sources) |source| players += @intFromBool(source != null);
        std.log.warn("event=world_blocks_full bytes={d} waiting_columns={d} simulated_columns={d} players={d}", .{ self.pool.memory.len, self.waiting, self.deps.domains.simulation.count(), players });
    }

    /// Hands the terrain thread pages for the columns and the light wanted, as many as a tick may bring
    /// or as the pool has room for. What it holds and cannot use goes back, as a tick may need it.
    pub fn ask(self: *WorldBlocks) void {
        self.pool.refresh();
        const free = self.arrivals.supplied() + self.pool.freeCount();
        self.pages_held = self.arrivals.supply(&self.pool, free -| holder_pages);
        // The light of those here takes less than it might, which it leaves once it came.
        if (self.waiting != 0 and self.arrivals.lights == 0 and self.pages_held < arrivals_module.column_pages + self.arrivals.lightPages()) return self.tellFull();
        self.full = false;
    }

    /// Whether light wanted by itself has pages to come in.
    pub fn lightComing(self: *const WorldBlocks) bool {
        return self.arrivals.lights != 0 and self.pages_held >= arrivals_module.light_pages;
    }

    /// Blocks changed in the store, not by way of memory: where none is, and in what sets them directly.
    fn changed(self: *WorldBlocks, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) void {
        if (self.failure != null or self.writing or self.storing) return;
        self.changedOutside(section, edits, previous) catch |err| {
            self.failure = err;
        };
    }

    fn changedOutside(self: *WorldBlocks, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) !void {
        // The store takes sections past where blocks have positions. No world has them.
        if (!self.inside(section.world, chunks.sectionOrigin(section) orelse return)) return;
        const row = self.deps.domains.simulation.find(.{ .world = section.world, .x = section.x, .z = section.z });
        if (row != domains_module.none and self.rows[row].state == .waiting) self.rows[row].edited = self.arrivals.handed.load(.monotonic) + 1;
        const at = self.place(section.world, section.x, section.y, section.z);
        // The store has these already.
        const all_written = self.written.at == self.changes.end;
        defer if (all_written) {
            self.written.at = self.changes.end;
        };
        for (edits, previous) |edit, before| {
            const old = if (at) |found| try self.sections.set(found.row, found.section, edit.index, edit.state) else before;
            if (old == edit.state) continue;
            const cell: i32 = edit.index;
            self.hashEdit(section.world, .{ .x = section.x * 16 + (cell & 15), .y = section.y * 16 + (cell >> 8), .z = section.z * 16 + ((cell >> 4) & 15) }, edit.state);
            (try self.changes.add()).* = .{
                .x = section.x * 16 + (cell & 15),
                .z = section.z * 16 + ((cell >> 4) & 15),
                .y = @intCast(section.y * 16 + (cell >> 8)),
                .world = @intCast(section.world),
                .old = old,
                .new = edit.state,
            };
        }
    }
};

/// Writes what a tick changed to the store, after all else in the tick.
pub const BlockWrites = struct {
    pub const id = "lightning_rod:block_writes";
    pub const Configuration = struct {};
    pub const Dependencies = struct { world_blocks: *WorldBlocks };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*BlockWrites {
        const self = try allocator.create(BlockWrites);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *BlockWrites) !void {
        try self.deps.world_blocks.write();
    }
};
