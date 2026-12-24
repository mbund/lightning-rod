//! Columns brought into memory for the tick. The tick says which it wants and hands out blank pages
//! of its pool, the terrain thread reads or generates their sections, the nearest first, and packs
//! them into those pages, and the tick takes the pages over whole at its turn, so what it pays for a
//! column does not grow with the column's blocks. How many come in a tick follows from how fast they
//! are read and how many fit the pages. What is taken is the column as it stood some time after it
//! was wanted: one edited since it was read is read again.

const std = @import("std");
const chunks = @import("chunks.zig");
const classification = @import("classification.zig");
const encoding = @import("encoding.zig");
const sections_module = @import("sections.zig");
const Packed = sections_module.Packed;
const Pages = sections_module.Pages;
const Reserved = @import("storage").system.Reserved;

const assert = std.debug.assert;

pub const Column = classification.Column;
pub const sections_max = 32;
/// A section's biomes, by (y * 4 + z) * 4 + x.
pub const Biomes = [encoding.biome_cells]u16;
/// Whose generation it is: no player, so none that moves away cancels it.
const generation_owner = std.math.maxInt(usize);

/// Pages one column's sections take at the most: each at its widest, and a page begun of each width
/// and of biomes.
pub const column_pages = sections_max * @sizeOf(Packed.Space) / Pages.page_bytes + 4;

/// A column wanted for a row of the tick's, and how far it is from whoever wants it, which says
/// what is read first.
pub const Want = struct { row: u32, column: Column, distance: u32 = 0 };

/// A column that came, for the row that wanted it.
pub const Arrival = struct {
    row: u32,
    stamp: u64,
    /// Whether it is, as the tick takes it, what its row wants.
    wanted: bool,
    column: Column,
    /// Its blocks and biomes hashed, where the loader is asked to, else zero: what a replay checks
    /// it took the same column as the tick it replays.
    version: u64,
    sections: [sections_max]sections_module.Filed,
    /// By section, its place among the biomes, none for one kept without them.
    biomes: [sections_max]?u32,
};

/// Columns that came together, and the pages they lie in.
pub const Batch = struct {
    arrivals: []Arrival,
    count: usize = 0,
    sections: sections_module.Filled,
    biomes: Pages.Filled(Biomes),

    fn init(allocator: std.mem.Allocator, rows: usize, room: usize) !Batch {
        return .{ .arrivals = try Reserved(Arrival).places(allocator, rows), .sections = try .init(allocator, room), .biomes = try .init(allocator, room) };
    }
};

/// What is wanted for a row, under the loader's mutex.
const Entry = struct {
    /// Which want it is, so what comes for one before it is for nobody.
    stamp: u64 = 0,
    state: enum { none, wanted, reading, read } = .none,
    /// Whether it is in a list, and in which, which it leaves only as its turn comes.
    listed: bool = false,
    list: u32 = 0,
    /// Whether it was edited since it began to be read.
    edited: bool = false,
    /// Whether the record of the tick being replayed names it.
    named: bool = false,
    next: u32 = none,
    distance: u32 = 0,
    column: Column = undefined,
};

const Reading = struct { row: u32, stamp: u64, column: Column, distance: u32 };

const none = std.math.maxInt(u32);

pub const Loader = struct {
    client: chunks.Chunks.Client,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    entries: []Entry,
    /// Rows wanted, a list for each distance, oldest first in each: each player's nearest columns
    /// come before anyone's further ones, those no longer wanted among them.
    first: []u32,
    last: []u32,
    /// Whether a tick is replayed, which takes only the rows its record names.
    replaying: bool = false,
    stamps: u64 = 0,
    stock: Pages.Stock,
    /// What came since the last take, and what was taken then.
    batch: *Batch,
    taken: *Batch,
    /// A column that is ready found no room in the stock's pages.
    starved: bool = false,
    /// The tick had its turn since every column wanted had one.
    sweep: bool = false,
    failure: ?anyerror = null,
    /// Startup only: whether each column is hashed as it is read, and the marks sections are given.
    versions: bool = false,
    marks: []const u8,
    /// The terrain thread's: those of this pass, and the one being packed.
    reading: []Reading,
    /// Columns taken to read together, and looked at in a pass between ticks if none is there.
    room: usize,
    packed_sections: [sections_max]Packed = undefined,
    packed_biomes: [sections_max]?Biomes = undefined,
    spaces: *[sections_max]Packed.Space,
    states: [sections_module.cells]u16 = undefined,
    packer: sections_module.Packer = .{},

    /// Startup only. For rows below `rows` wanted from less than `distances` away, `room` columns
    /// read in a pass, and at most `pages` pages of the pool filled in a tick.
    pub fn init(allocator: std.mem.Allocator, owner: *chunks.Chunks, pool: *const Pages.Pool, marks: []const u8, bounds: struct { rows: usize, distances: usize, room: usize, pages: usize }) !*Loader {
        if (bounds.room == 0 or bounds.pages < column_pages) return error.InvalidConfiguration;
        const self = try allocator.create(Loader);
        self.* = .{
            .client = try owner.client(.{ .name = "column loads", .sections = sections_max }),
            .io = owner.io,
            .entries = try allocator.alloc(Entry, bounds.rows),
            .first = try allocator.alloc(u32, bounds.distances),
            .last = try allocator.alloc(u32, bounds.distances),
            .stock = try .init(allocator, pool, bounds.pages),
            .batch = try allocator.create(Batch),
            .taken = try allocator.create(Batch),
            .marks = marks,
            .reading = try Reserved(Reading).places(allocator, bounds.rows),
            .room = bounds.room,
            // Each section is packed into its space before it is read, so the spaces are reserved room.
            .spaces = &(try Reserved([sections_max]Packed.Space).places(allocator, 1))[0],
        };
        @memset(self.entries, .{});
        @memset(self.first, none);
        @memset(self.last, none);
        for ([_]*Batch{ self.batch, self.taken }) |batch| batch.* = try .init(allocator, bounds.rows, bounds.pages);
        assert(owner.column_loader == null);
        owner.column_loader = self;
        return self;
    }

    /// Wants columns, each in place of what its row wanted before.
    pub fn want(self: *Loader, wants: []const Want) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (wants) |wanted| {
            assert(wanted.column.count > 0 and wanted.column.count <= sections_max);
            const entry = &self.entries[wanted.row];
            self.stamps += 1;
            entry.stamp = self.stamps;
            entry.state = .wanted;
            entry.column = wanted.column;
            entry.distance = wanted.distance;
            self.list(wanted.row);
        }
    }

    fn list(self: *Loader, row: u32) void {
        const entry = &self.entries[row];
        if (entry.listed) return;
        entry.listed = true;
        entry.list = entry.distance;
        entry.next = none;
        if (self.last[entry.distance] == none) self.first[entry.distance] = row else self.entries[self.last[entry.distance]].next = row;
        self.last[entry.distance] = row;
    }

    /// What its row wanted is wanted no more, and what comes of it is for nobody.
    pub fn forget(self: *Loader, rows: []const u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (rows) |row| {
            self.entries[row].state = .none;
            self.entries[row].named = false;
        }
    }

    /// A column wanted was edited in the store: it is read again if it was before. Its want stays.
    pub fn edited(self: *Loader, row: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.entries[row].edited = true;
    }

    /// A replayed tick: the rows its record names, which are read before all others, and the only
    /// ones the next takes give until it names others.
    pub fn name(self: *Loader, rows: []const u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.replaying = true;
        var at = rows.len;
        while (at > 0) {
            at -= 1;
            const entry = &self.entries[rows[at]];
            entry.named = true;
            if (entry.listed) self.unlist(rows[at]);
            entry.distance = 0;
            if (entry.state == .wanted) self.listFirst(rows[at]);
        }
    }

    /// The tick is run live: whatever comes is taken.
    pub fn nameNone(self: *Loader) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.replaying = false;
    }

    /// The tick's. The columns that came since the last time, each with whether it is still wanted,
    /// their pages the caller's to take over. One edited since it was read is read again. Until the
    /// next take.
    pub fn take(self: *Loader) !*Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failure) |err| return err;
        std.mem.swap(*Batch, &self.batch, &self.taken);
        self.batch.count = 0;
        for (self.taken.arrivals[0..self.taken.count]) |*arrival| {
            const entry = &self.entries[arrival.row];
            const same = entry.state == .read and entry.stamp == arrival.stamp;
            arrival.wanted = same and !entry.edited and (!self.replaying or entry.named);
            if (arrival.wanted) {
                entry.state = .none;
                entry.named = false;
            } else if (same) {
                entry.state = .wanted;
                self.list(arrival.row);
            }
        }
        return self.taken;
    }

    /// The tick's. Hands out pages for what is wanted, to hold `pages`, or as many as the
    /// pool has, and wakes the terrain thread. How many it holds.
    pub fn supply(self: *Loader, pool: *Pages.Pool, pages: usize) usize {
        const held = held: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stock.refill(pool, @min(pages, self.stock.pages.len));
            self.starved = false;
            self.sweep = true;
            break :held self.stock.count;
        };
        if (held != 0) self.client.chunks.ready().set(self.io);
        return held;
    }

    /// Pages handed out and not filled.
    pub fn supplied(self: *Loader) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.stock.count;
    }

    /// Terrain thread. Reads columns wanted, the nearest first, and packs every one whose sections
    /// are there, as many as the stock has pages for, which bounds what others wait for the thread.
    /// One whose sections are not, as they are generated or read, is passed over, so it never holds
    /// back those behind it: once a tick every column wanted has its turn, and in the passes between,
    /// which come with each section generated, the nearest `room`. Says whether it did anything,
    /// after which more may be there to read.
    pub fn poll(self: *Loader) bool {
        var waiting: usize = 0;
        var progressed = false;
        var starved = false;
        while (!starved) {
            const taken = self.begin(waiting) orelse break;
            for (self.reading[waiting..][0..taken]) |reading| {
                const outcome: Outcome = if (starved) .waits else self.read(reading) catch |err| failed: {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    self.failure = err;
                    break :failed .starved;
                };
                starved = starved or outcome == .starved;
                if (outcome == .done) {
                    progressed = true;
                    continue;
                }
                self.reading[waiting] = reading;
                waiting += 1;
            }
        }
        self.putBack(self.reading[0..waiting]);
        return progressed;
    }

    /// Takes the nearest wanted to read, behind the `waiting` this pass passed over. None once every
    /// one had its turn, or as many as have one between ticks.
    fn begin(self: *Loader, waiting: usize) ?usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failure != null or self.starved or (waiting >= self.room and !self.sweep)) return null;
        var count: usize = 0;
        while (count < @min(self.room, self.reading.len - waiting)) : (count += 1) {
            const row = self.next() orelse {
                self.sweep = false;
                break;
            };
            const entry = &self.entries[row];
            entry.state = .reading;
            entry.edited = false;
            self.reading[waiting + count] = .{ .row = row, .stamp = entry.stamp, .column = entry.column, .distance = entry.distance };
        }
        return if (count == 0) null else count;
    }

    /// Those not read are wanted again, before all others as far, in their order.
    fn putBack(self: *Loader, readings: []const Reading) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var at = readings.len;
        while (at > 0) {
            at -= 1;
            const reading = readings[at];
            if (!self.current(reading)) continue;
            const entry = &self.entries[reading.row];
            entry.state = .wanted;
            if (!entry.listed) self.listFirst(reading.row);
        }
    }

    fn listFirst(self: *Loader, row: u32) void {
        const entry = &self.entries[row];
        assert(!entry.listed);
        entry.listed = true;
        entry.list = entry.distance;
        entry.next = self.first[entry.distance];
        self.first[entry.distance] = row;
        if (self.last[entry.distance] == none) self.last[entry.distance] = row;
    }

    fn unlist(self: *Loader, row: u32) void {
        const entry = &self.entries[row];
        const first = &self.first[entry.list];
        const last = &self.last[entry.list];
        entry.listed = false;
        if (first.* == row) {
            first.* = entry.next;
            if (first.* == none) last.* = none;
            return;
        }
        var before = first.*;
        while (self.entries[before].next != row) before = self.entries[before].next;
        self.entries[before].next = entry.next;
        if (last.* == row) last.* = before;
    }

    fn current(self: *const Loader, reading: Reading) bool {
        const entry = &self.entries[reading.row];
        return entry.state == .reading and entry.stamp == reading.stamp;
    }

    fn next(self: *Loader) ?u32 {
        for (self.first, self.last) |*first, *last| while (first.* != none) {
            const row = first.*;
            const entry = &self.entries[row];
            first.* = entry.next;
            if (first.* == none) last.* = none;
            entry.listed = false;
            if (entry.state == .wanted) return row;
        };
        return null;
    }

    /// A column read is packed, or for nobody. It waits for its sections, or found no page left.
    const Outcome = enum { done, waits, starved };

    fn read(self: *Loader, reading: Reading) !Outcome {
        const column = reading.column;
        const count = column.count;
        var sections: [sections_max]chunks.Section = undefined;
        var leases: [sections_max]chunks.Lease = undefined;
        for (sections[0..count], 0..) |*section, offset| section.* = .{ .world = column.world, .x = column.x, .z = column.z, .y = column.minimum + @as(i32, @intCast(offset)) };
        var complete: [1]bool = .{false};
        try self.client.prepareMany(&.{.{ .sections = sections[0..count], .leases = leases[0..count], .priority = .{ .urgency = if (reading.distance == 0) .occupied else .streaming, .distance = reading.distance, .player = generation_owner } }}, &complete);
        if (!complete[0]) return .waits;
        defer self.client.chunks.releaseMany(leases[0..count]);
        var marked: [sections_max]u8 = undefined;
        var biome_count: usize = 0;
        for (leases[0..count], self.packed_sections[0..count], self.packed_biomes[0..count], self.spaces[0..count], marked[0..count]) |lease, *section, *biomes, *space, *marks| {
            section.* = self.pack(lease.view(), space);
            marks.* = try section.markedBy(self.marks);
            biomes.* = if (lease.biomes()) |found| cells: {
                var cells: Biomes = undefined;
                for (&cells, 0..) |*cell, at| cell.* = found.get(@intCast(at));
                biome_count += 1;
                break :cells cells;
            } else null;
        }
        const version = if (self.versions) hash(leases[0..count], self.packed_biomes[0..count]) else 0;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.current(reading)) return .done;
        const batch = self.batch;
        if (self.entries[reading.row].edited) {
            // Read again next pass, as it is now.
            self.client.chunks.ready().set(self.io);
            return .waits;
        }
        if (batch.count == batch.arrivals.len or batch.sections.needs(self.packed_sections[0..count]) + batch.biomes.needs(biome_count) > self.stock.count) {
            self.starved = true;
            return .starved;
        }
        const arrival = &batch.arrivals[batch.count];
        batch.count += 1;
        arrival.row = reading.row;
        arrival.stamp = reading.stamp;
        arrival.column = column;
        arrival.version = version;
        for (self.packed_sections[0..count], marked[0..count], arrival.sections[0..count]) |section, marks, *filed| filed.* = batch.sections.add(&self.stock, section, marks);
        for (self.packed_biomes[0..count], arrival.biomes[0..count]) |*biomes, *place| place.* = if (biomes.*) |*cells| @intCast(batch.biomes.add(&self.stock, cells)) else null;
        self.entries[reading.row].state = .read;
        return .done;
    }

    /// Between ticks, the terrain thread quiet. Whether it left something it could do: a column
    /// wanted, and pages for it.
    pub fn due(self: *Loader) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.starved or self.stock.count == 0) return false;
        for (self.entries) |entry| if (entry.state == .wanted) return true;
        return false;
    }

    /// A column's states and biomes, however its sections are stored.
    fn hash(leases: []const chunks.Lease, biomes: []const ?Biomes) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (leases, biomes) |lease, cells| {
            const view = lease.view();
            for (0..sections_module.cells / 16) |row| {
                const states = view.row(@intCast(row));
                hasher.update(std.mem.asBytes(&states));
            }
            if (cells) |found| hasher.update(std.mem.asBytes(&found)) else hasher.update(&.{0});
        }
        return hasher.final();
    }

    /// A stored section as the tick keeps it. A stored palette of up to 256 states is the table's
    /// own, its ranks read from the bit planes as they are. Anything else is packed from its states.
    pub fn pack(self: *Loader, view: chunks.View, space: *Packed.Space) Packed {
        switch (view) {
            .uniform => |state| return .{ .blocks = .{ .uniform = state } },
            .palette => |stored| {
                const count = stored.paletteCount();
                if (count == 1) return .{ .blocks = .{ .uniform = stored.state(0) } };
                if (count <= 16) {
                    space.four.palette = @splat(0);
                    for (space.four.palette[0..count], 0..) |*state, rank| state.* = stored.state(rank);
                    for (0..sections_module.cells / 64) |group| space.four.words[group * 4 ..][0..4].* = stored.nibbles(@intCast(group));
                    return .{ .blocks = .{ .four = &space.four }, .palette = @intCast(count) };
                }
                if (count <= 256) {
                    space.eight.palette = @splat(0);
                    for (space.eight.palette[0..count], 0..) |*state, rank| state.* = stored.state(rank);
                    for (0..sections_module.cells / 32) |group| {
                        const ranks = stored.ranks(@intCast(group));
                        for (space.eight.bytes[group * 32 ..][0..32], ranks) |*byte, rank| byte.* = @intCast(rank);
                    }
                    return .{ .blocks = .{ .eight = &space.eight }, .palette = @intCast(count) };
                }
            },
            .dense => {},
        }
        for (0..sections_module.cells / 16) |row| self.states[row * 16 ..][0..16].* = view.row(@intCast(row));
        return self.packer.pack(&self.states, space);
    }
};
