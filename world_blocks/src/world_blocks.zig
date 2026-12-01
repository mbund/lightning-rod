//! The blocks the tick reads, in memory for every column simulated and those around it, where they
//! lie. Columns come from the terrain thread, whole, and the domains hear of them, so that nothing
//! ticks in a column before the blocks around it are there. What is not in memory is not there to
//! the tick, as an unloaded chunk is not.
//!
//! Every change goes into one list, with what the block was, in the order they were made. Whoever
//! follows changes keeps a place in it and reads at its own turn.
//!
//! Setting a block tells it, the one it replaces and those around it, as vanilla does, before the set
//! returns or goes on to the next.

const std = @import("std");
const chunks = @import("chunks");
const system = @import("lightning_rod").system;
const reactions = @import("reactions.zig");
const block_events = @import("block_events.zig");
const domains_module = @import("domains").domains;
const Worlds = @import("worlds").Worlds;

const assert = std.debug.assert;
const Domains = domains_module.Domains;
const Column = domains_module.Column;
const Pages = chunks.section_tables.Pages;
const Loader = chunks.Loader;
const loader_module = chunks.loader;

pub const View = chunks.section_tables.View;

/// A block set, and what it was.
pub const Change = extern struct {
    x: i32,
    z: i32,
    y: i16,
    world: u16,
    old: u16,
    new: u16,

    pub fn position(self: Change) chunks.Position {
        return .{ .x = self.x, .y = self.y, .z = self.z };
    }
};

pub const Changes = system.CursorList(Pages, Change);
pub const Cursor = system.Cursor;

/// A block to set.
pub const Edit = struct { position: chunks.Position, state: u16 };

/// A section in memory.
pub const Place = struct { row: u32, section: u8 };

pub const WorldBlocks = struct {
    pub const id = "lightning_rod:world_blocks";

    pub const Configuration = struct {
        /// Memory blocks in memory live in, an owner's budget. With none left columns wait for some,
        /// and where nothing ticks then is where they wait.
        memory: usize = 256 * 1024 * 1024,
        /// Columns on their way from the terrain thread at once, each with room for its widest sections.
        loads: usize = 64,
        /// Changes one tick may make, at least as many as vanilla lets updates chain: more fail the tick.
        changes: usize = 1_000_000,
        /// Updates one change may set off, as vanilla bounds them. More are not run.
        updates: usize = 1_000_000,
        /// Memory block events wait in, an owner's budget: more than it holds in a tick fail the tick.
        events: usize = 2 * 1024 * 1024,
        /// By state, the block it is of, as the registry has them.
        blocks_of: []const u16,
    };

    pub const Dependencies = struct {
        chunks: *chunks.Chunks,
        domains: *Domains,
        worlds: *Worlds,
    };

    const sections_max = loader_module.sections_max;
    const biome_cells = chunks.encoding.biome_cells;
    /// Pages a column may take at the most: its sections at their widest, and a page each begun.
    const column_pages = sections_max * @sizeOf(chunks.section_tables.Packed.Space) / Pages.page_bytes + 8;

    const Row = struct {
        state: enum { absent, waiting, loading, there } = .absent,
        minimum: i32 = 0,
        count: u8 = 0,
        distance: u16 = 0,
    };

    /// A column asked for and not taken yet, and whether it changed since.
    const Asked = struct { column: Column, row: u32, edited: bool = false, gone: bool = false };

    deps: Dependencies,
    pool: Pages.Pool,
    sections: chunks.Sections,
    biome_refs: []u32,
    biomes: Pages.Array([biome_cells]u16),
    biome_free: Pages.Array(u32),
    rows: []Row,
    loader: *Loader,
    /// Reads what is not in memory.
    client: chunks.Chunks.Client,
    asked: []Asked,
    asked_count: usize = 0,
    /// Rows to ask for, oldest first, those that went since among them.
    wanted: []u32,
    wanted_head: usize = 0,
    wanted_count: usize = 0,
    wanted_listed: std.DynamicBitSetUnmanaged,
    change_pool: Pages.Pool,
    changes: Changes,
    /// Where the list ended as the last two ticks began: what is before both has been read.
    ends: [2]u64 = @splat(0),
    failure: ?anyerror = null,
    blocks_of: []const u16,
    handlers: reactions.Handlers,
    updates: reactions.Updates,
    events: block_events.Queue,
    /// Those not run this tick, as their columns do not tick.
    put_back: std.ArrayList(block_events.Event) = .empty,
    event_handlers: []?block_events.Handler,
    /// Sets within handlers of sets.
    depth: usize = 0,

    const no_biomes = std.math.maxInt(u32);

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*WorldBlocks {
        if (configuration.memory / Pages.page_bytes < 2 * column_pages or configuration.blocks_of.len == 0 or configuration.changes == 0 or configuration.updates == 0) return error.InvalidConfiguration;
        const self = try allocator.create(WorldBlocks);
        const capacity = deps.domains.simulation.capacity();
        var blocks: usize = 0;
        for (configuration.blocks_of) |block| blocks = @max(blocks, block + 1);
        self.* = .{
            .deps = deps,
            .pool = try .init(allocator, configuration.memory),
            .sections = undefined,
            .biome_refs = try allocator.alloc(u32, capacity * sections_max),
            .biomes = undefined,
            .biome_free = undefined,
            .rows = try allocator.alloc(Row, capacity),
            .loader = try .init(allocator, deps.chunks, configuration.loads),
            .asked = try allocator.alloc(Asked, configuration.loads),
            .client = try deps.chunks.simulation(1),
            .wanted = try allocator.alloc(u32, capacity),
            .wanted_listed = try .initEmpty(allocator, capacity),
            .change_pool = try .init(allocator, std.mem.alignForward(usize, configuration.changes * @sizeOf(Change), Pages.page_bytes) + 2 * Pages.page_bytes),
            .changes = undefined,
            .blocks_of = configuration.blocks_of,
            .handlers = try .init(allocator, configuration.blocks_of.len),
            .updates = try .init(allocator, configuration.updates),
            .events = try .init(allocator, configuration.events),
            .event_handlers = try allocator.alloc(?block_events.Handler, blocks),
        };
        @memset(self.event_handlers, null);
        try self.put_back.ensureTotalCapacity(allocator, self.events.most());
        const marks = try allocator.alloc(u8, configuration.blocks_of.len);
        @memset(marks, 0);
        self.sections = try .init(allocator, &self.pool, marks, capacity, sections_max);
        self.biomes = try .init(allocator, &self.pool);
        self.biome_free = try .init(allocator, &self.pool);
        self.changes = try .init(allocator, &self.change_pool);
        @memset(self.biome_refs, no_biomes);
        @memset(self.rows, .{});
        deps.domains.waitForBlocks();
        // First of all who hear of edits, so the rest read what is so.
        try deps.chunks.observe(.init(self, changed));
        return self;
    }

    /// Startup only: by state, the bits sections are marked with for holding it.
    pub fn mark(self: *WorldBlocks, marks: []const u8) void {
        assert(marks.len == self.sections.marks.len);
        for (self.rows) |row| assert(row.state != .there);
        self.sections.marks = marks;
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
        for (positions, &states) |position, *state| state.* = self.get(world, position) orelse try self.client.getBlock(world, position);
        return states;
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
        assert(self.put_back.items.len == 0);
        while (self.events.take()) |event| {
            if (!try ticks.run(ticks.context, event)) {
                self.put_back.appendAssumeCapacity(event);
                continue;
            }
            const state = (try self.read(1, event.world, .{event.position}))[0];
            if (self.blocks_of[state] != event.block) continue;
            const handler = self.event_handlers[event.block] orelse continue;
            if (try handler.run(handler.context, event)) _ = try tell_near.run(tell_near.context, event);
        }
        try self.addEvents(self.put_back.items);
        self.put_back.clearRetainingCapacity();
    }

    /// Sets blocks in order, each with all that comes of it before the next, as Level.setBlock. Within
    /// a handler what comes of it waits for that to return, as in vanilla.
    pub fn set(self: *WorldBlocks, world: u32, edits: []const Edit, flags: reactions.Flags) !void {
        return self.setLimited(world, edits, flags, 512);
    }

    /// As `set`, where shapes follow at most `limit` deep: for what a handler was told with one.
    pub fn setLimited(self: *WorldBlocks, world: u32, edits: []const Edit, flags: reactions.Flags, limit: u16) !void {
        errdefer self.updates.clear();
        if (flags.known_shape and flags.skip_placed and !flags.neighbours and !flags.moved) return self.setQuiet(world, edits);
        for (edits) |edit| try self.setOne(world, edit, flags, limit);
    }

    /// Nothing is told of these, so a run of them in a section is one batch.
    fn setQuiet(self: *WorldBlocks, world: u32, edits: []const Edit) !void {
        var batch: [256]chunks.BlockEdit = undefined;
        var at: usize = 0;
        while (at < edits.len) {
            const section = chunks.sectionAt(world, edits[at].position);
            var count: usize = 0;
            while (at < edits.len and count < batch.len and std.meta.eql(chunks.sectionAt(world, edits[at].position), section)) : (at += 1) {
                if (!self.inside(world, edits[at].position)) continue;
                batch[count] = .{ .index = chunks.localIndex(edits[at].position), .state = edits[at].state };
                count += 1;
            }
            if (count > 0) try self.deps.chunks.setBlocks(section, batch[0..count]);
        }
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
        try self.deps.chunks.setBlock(world, position, state);
        // LevelChunk.setBlockState.
        if (!self.sameBlock(old, state) and (flags.neighbours or flags.moved)) {
            try self.handlers.tell(.removed, .{ .world = world, .position = position, .state = old, .other = state, .flags = flags, .limit = limit });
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

    /// Follows the domains, which moved before this in the tick.
    pub fn tick(self: *WorldBlocks) !void {
        if (self.failure) |err| return err;
        // Every reader of changes had its turn since: what was there two ticks ago goes.
        self.changes.drop(self.ends[0]);
        self.ends = .{ self.ends[1], self.changes.end };
        const simulation = &self.deps.domains.simulation;
        for (simulation.stopped(.readable)) |change| self.forget(change.row);
        for (simulation.started(.readable)) |change| {
            const world = self.deps.worlds.get(change.column.world) orelse continue;
            const count = world.dimension.sectionCount();
            if (count == 0 or count > sections_max) return error.WorldTooTall;
            self.rows[change.row] = .{ .state = .waiting, .minimum = world.dimension.minimumSection(), .count = @intCast(count), .distance = change.distance };
        }
        // Of what is wanted from now on, the nearest to whoever wants it first.
        const furthest: usize = @intCast(simulation.maximum_radius + 2);
        if (simulation.started(.readable).len > 0) for (0..furthest + 1) |distance| for (simulation.started(.readable)) |change| {
            if (change.distance == distance and self.rows[change.row].state == .waiting) self.want(change.row);
        };
        try self.arrive();
        self.ask();
    }

    fn forget(self: *WorldBlocks, row: u32) void {
        switch (self.rows[row].state) {
            .absent, .waiting => {},
            // What was asked for still comes, for nobody.
            .loading => for (self.asked[0..self.asked_count]) |*asked| {
                if (asked.row == row) asked.gone = true;
            },
            .there => {
                self.sections.unload(row);
                for (self.biome_refs[@as(usize, row) * sections_max ..][0..sections_max]) |*ref| {
                    if (ref.* == no_biomes) continue;
                    // There was a page for as many when they came.
                    _ = self.biome_free.append(ref.*) catch unreachable;
                    ref.* = no_biomes;
                }
            },
        }
        self.rows[row] = .{};
    }

    fn want(self: *WorldBlocks, row: u32) void {
        if (self.wanted_listed.isSet(row)) return;
        self.wanted_listed.set(row);
        self.wanted[(self.wanted_head + self.wanted_count) % self.wanted.len] = row;
        self.wanted_count += 1;
    }

    /// Takes the columns that arrived.
    fn arrive(self: *WorldBlocks) !void {
        while (try self.loader.take()) |loaded| {
            defer self.loader.release(loaded);
            const at = for (self.asked[0..self.asked_count], 0..) |asked, at| {
                if (asked.column.world == loaded.column.world and asked.column.x == loaded.column.x and asked.column.z == loaded.column.z) break at;
            } else unreachable;
            const asked = self.asked[at];
            // In order: a column gone and asked for again is taken by the first that arrives for it.
            std.mem.copyForwards(Asked, self.asked[at .. self.asked_count - 1], self.asked[at + 1 .. self.asked_count]);
            self.asked_count -= 1;
            if (asked.gone) continue;
            const row = &self.rows[asked.row];
            assert(row.state == .loading);
            if (asked.edited) {
                row.state = .waiting;
                self.want(asked.row);
                continue;
            }
            try self.keep(asked.row, loaded);
            row.state = .there;
            self.deps.domains.blocksCame(asked.row);
        }
    }

    fn keep(self: *WorldBlocks, row: u32, loaded: loader_module.Loaded) !void {
        for (loaded.sections, loaded.biomes, 0..) |section, biomes, offset| {
            try self.sections.load(row, offset, section);
            const cells = biomes orelse continue;
            // Room for every ref let go of is kept, so letting go never fails.
            const ref: u32 = if (self.biome_free.len > 0) ref: {
                const free = self.biome_free.at(self.biome_free.len - 1).*;
                self.biome_free.shrink(self.biome_free.len - 1);
                break :ref free;
            } else @intCast(try self.biomes.grow());
            self.biomes.at(ref).* = cells;
            self.biome_refs[@as(usize, row) * sections_max + offset] = ref;
        }
        try self.biome_free.reserve(self.biomes.len - self.biome_free.len);
    }

    /// Pages kept for what the tick sets, as the entities' pool keeps them.
    fn reservePages(self: *const WorldBlocks) usize {
        return @min(self.pool.pageCount() / 4, @max(8, self.pool.pageCount() / 32));
    }

    /// Asks for the columns wanted, as many as there is room for whatever they hold.
    fn ask(self: *WorldBlocks) void {
        while (self.wanted_count > 0 and self.asked_count < self.asked.len) {
            if (self.pool.freeCount() < self.reservePages() + (self.asked_count + 1) * column_pages) return;
            const row = self.wanted[self.wanted_head];
            const held = &self.rows[row];
            if (held.state == .waiting) {
                const column = self.deps.domains.simulation.columnOf(row);
                // Asked for before it went and come back since: that comes first, for nobody.
                if (self.loader.request(&.{.{ .column = .{ .world = column.world, .x = column.x, .z = column.z, .minimum = held.minimum, .count = held.count }, .distance = held.distance }}) == 0) return;
                self.asked[self.asked_count] = .{ .column = column, .row = row };
                self.asked_count += 1;
                held.state = .loading;
            }
            self.wanted_listed.unset(row);
            self.wanted_head = (self.wanted_head + 1) % self.wanted.len;
            self.wanted_count -= 1;
        }
    }

    /// Blocks changed, as the chunks keep them.
    fn changed(self: *WorldBlocks, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) void {
        if (self.failure != null) return;
        self.follow(section, edits, previous) catch |err| {
            self.failure = err;
        };
    }

    fn follow(self: *WorldBlocks, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) !void {
        for (self.asked[0..self.asked_count]) |*asked| {
            if (asked.column.world == section.world and asked.column.x == section.x and asked.column.z == section.z) asked.edited = true;
        }
        const at = self.place(section.world, section.x, section.y, section.z);
        for (edits, previous) |edit, before| {
            const old = if (at) |found| try self.sections.set(found.row, found.section, edit.index, edit.state) else before;
            if (old == edit.state) continue;
            const cell: i32 = edit.index;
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
