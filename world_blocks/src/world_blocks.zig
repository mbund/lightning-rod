//! The blocks the tick reads, in memory for every column simulated and those around it, where they
//! lie. Columns come from the terrain thread, whole, and the domains hear of them, so that nothing
//! ticks in a column before the blocks around it are there. What is not in memory is not there to
//! the tick, as an unloaded chunk is not.
//!
//! Every change goes into one list, with what the block was, in the order they were made. Whoever
//! follows changes keeps a place in it and reads at its own turn.

const std = @import("std");
const chunks = @import("chunks");
const system = @import("lightning_rod").system;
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
        /// The states blocks may have, as many as the registry holds.
        states: usize,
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

    const no_biomes = std.math.maxInt(u32);

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*WorldBlocks {
        if (configuration.memory / Pages.page_bytes < 2 * column_pages or configuration.states == 0 or configuration.changes == 0) return error.InvalidConfiguration;
        const self = try allocator.create(WorldBlocks);
        const capacity = deps.domains.simulation.capacity();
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
        };
        const marks = try allocator.alloc(u8, configuration.states);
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
