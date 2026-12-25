//! Columns brought into memory for the tick, blocks and light in one answer. The tick says which it
//! wants and hands out blank pages of its pool, the terrain thread reads or generates their sections
//! and reads their light from the frame kept for their blocks, the nearest first, and packs both into
//! those pages, and the tick takes the pages over whole at its turn, so what it pays for a column does
//! not grow with the column's blocks. How many come in a tick follows from how fast they are read and
//! how many fit the pages.
//!
//! A column no frame of its blocks is kept for comes with its blocks alone, as the tick may light it
//! from them, and its light is asked for by itself: it waits, holding nothing, until its tile is made.
//!
//! What comes is the column as the store had it once the tick had handed over all it changed so many
//! times, which the answer carries. One changed since is told by that, and read again, so an answer
//! on its way never puts older blocks or light back.

const std = @import("std");
const chunks = @import("chunks");
const system = @import("lightning_rod").system;
const world_light = @import("lighting").world_light;
const sections_module = chunks.section_tables;

const assert = std.debug.assert;
const Packed = sections_module.Packed;
const Pages = sections_module.Pages;
const Reserved = system.Reserved;

pub const Column = chunks.classification.Column;
pub const sections_max = 32;
/// A section's biomes, by (y * 4 + z) * 4 + x.
pub const Biomes = [chunks.encoding.biome_cells]u16;
/// Whose generation it is: no player, so none that moves away cancels it.
const generation_owner = std.math.maxInt(usize);

/// Pages one column's sections take at the most: each at its widest, and a page begun of each width
/// and of biomes.
pub const column_pages = sections_max * @sizeOf(Packed.Space) / Pages.page_bytes + 4;
const light_sections = 2 * world_light.sections_max;
/// Pages the light of a column takes at its densest: both layers of every section and of the one past
/// each end.
pub const light_pages = std.math.divCeil(usize, light_sections * world_light.section_bytes, Pages.page_bytes) catch unreachable;
/// Columns whose frames one read asks for.
const read_batch = chunks.Light.frame_batch_max;

/// A column wanted for a row of the tick's, and how far it is from whoever wants it, which says
/// what is read first.
pub const Want = struct { row: u32, column: Column, distance: u32 = 0, skylight: bool = false };

/// What a row wants still: nothing, its column whole, or the light of the blocks it has.
pub const Wanted = enum { none, column, light };

/// A column that came, for the row that wanted it.
pub const Arrival = struct {
    row: u32,
    stamp: u64,
    column: Column,
    /// How often the tick had handed over what it changed as this was read: all of that is in it.
    handed: u64,
    /// What it brings.
    blocks: bool,
    lit: bool,
    /// Its blocks and biomes hashed, and its light, where that is asked for, else zero: what a replay
    /// checks it took the same as the tick it replays.
    version: u64,
    light_version: u64,
    sections: [sections_max]sections_module.Filed,
    /// By section, its place among the biomes, none for one kept without them.
    biomes: [sections_max]?u32,
    light: world_light.Read,
    /// The tick's: what of it is taken, and what its row wants after.
    takes_blocks: bool = false,
    takes_light: bool = false,
    wants: Wanted = .none,
};

/// Columns that came together, and the pages they lie in.
pub const Batch = struct {
    arrivals: []Arrival,
    count: usize = 0,
    sections: sections_module.Filled,
    biomes: Pages.Filled(Biomes),
    light: world_light.Filled,

    fn init(allocator: std.mem.Allocator, rows: usize, room: usize) !Batch {
        return .{ .arrivals = try Reserved(Arrival).places(allocator, rows), .sections = try .init(allocator, room), .biomes = try .init(allocator, room), .light = try .init(allocator, room) };
    }

    pub fn all(self: *Batch) []Arrival {
        return self.arrivals[0..self.count];
    }
};

/// What a row wants, the tick's own.
const Asked = struct {
    /// Which want it is, so what comes for one before it is for nobody. None with 0.
    stamp: u64 = 0,
    wants: Wanted = .none,
    want: Want = undefined,
    /// What the record of the tick being replayed names of it.
    named: struct { blocks: bool = false, light: bool = false } = .{},
};

/// How far a want is, under the mutex.
const Entry = struct {
    stamp: u64 = 0,
    state: enum { none, listed, reading, read } = .none,
    list: u8 = undefined,
    blocks: bool = false,
    light: bool = false,
    want: Want = undefined,
    previous: u32 = none,
    next: u32 = none,
};

/// `waits` once its sections were found not to be there.
const Reading = struct { want: Want, stamp: u64, blocks: bool, light: bool, waits: bool = false };

/// Whoever lights the columns: the rules frames are to be made under, and room for frames read.
const Lighting = struct {
    rules: *const [32]u8,
    frames: chunks.Light.Workspace,
    scratch: *[light_sections][world_light.section_bytes]u8,
};

const none = std.math.maxInt(u32);
/// The light of blocks here is read before columns, as it takes the least for one to tick.
const lights_list = 0;
/// Columns are on either of two lists: those to have their turn, and those that had it and wait for
/// their sections. The two change places as every column is to have another turn.
const columns_lists = [2]u8{ 1, 2 };
/// Rows whose light waits for its tile, not to be read.
const unframed = 3;

pub const Arrivals = struct {
    client: chunks.Chunks.Client,
    io: std.Io,
    lighting: ?Lighting = null,
    /// The tick's. How many rows want their column, and how many their light alone.
    asked: []Asked,
    columns: usize = 0,
    lights: usize = 0,
    stamps: u64 = 0,
    /// Whether a tick is replayed, which takes only what its record names.
    replaying: bool = false,
    /// How often the tick handed over all it had changed.
    handed: std.atomic.Value(u64) = .init(0),

    mutex: std.Io.Mutex = .init,
    entries: []Entry,
    /// Rows whose light is wanted, whose column is, and whose light waits for its tile, a list of each
    /// for every distance, the oldest first: each player's nearest columns come before anyone's
    /// further ones.
    first: [4][]u32,
    last: [4][]u32,
    listed: [4]usize = @splat(0),
    /// Which of the columns' lists holds those to have their turn.
    turn: u1 = 0,
    stock: Pages.Stock,
    /// Pages of the stock only light asked for by itself may take, and those blocks that come without
    /// their light leave for it beside.
    light_kept: usize = 0,
    light_share: usize = 0,
    /// What came since the last take, and what was taken then.
    batch: *Batch,
    taken: *Batch,
    /// A column that is ready found no room in the stock's pages.
    starved: bool = false,
    /// Those that had their turn before this tick are to have another.
    sweep: bool = false,
    failure: ?anyerror = null,
    /// Startup only: whether what is read is hashed, and the marks sections are given.
    versions: bool = false,
    marks: []const u8,

    /// The terrain thread's: those of this pass, at most `room`, and the one being packed.
    reading: [read_batch]Reading = undefined,
    room: usize,
    /// What was generated as those that had their turn were last looked at.
    generated: u64 = 0,
    requests: [read_batch]chunks.Light.Request = undefined,
    frames: [read_batch]?[]const u8 = undefined,
    complete: [read_batch]bool = undefined,
    clean: [read_batch]bool = undefined,
    packed_sections: [sections_max]Packed = undefined,
    packed_biomes: [sections_max]?Biomes = undefined,
    spaces: *[sections_max]Packed.Space,
    states: [sections_module.cells]u16 = undefined,
    packer: sections_module.Packer = .{},

    /// Startup only. For rows below `rows` wanted from less than `distances` away, `room` columns
    /// read in a pass, and at most `pages` pages of the pool filled in a tick.
    pub fn init(allocator: std.mem.Allocator, owner: *chunks.Chunks, pool: *Pages.Pool, marks: []const u8, bounds: struct { rows: usize, distances: usize, room: usize, pages: usize }) !*Arrivals {
        if (bounds.room == 0 or bounds.pages < column_pages + light_pages) return error.InvalidConfiguration;
        const self = try allocator.create(Arrivals);
        self.* = .{
            // What generates counts against it, so it is what keeps every worker busy.
            .client = try owner.client(.{ .name = "column loads", .sections = owner.generation_workers * chunks.Chunks.sections_ahead }),
            .io = owner.io,
            .asked = try allocator.alloc(Asked, bounds.rows),
            .entries = try allocator.alloc(Entry, bounds.rows),
            .first = undefined,
            .last = undefined,
            .stock = undefined,
            .batch = try allocator.create(Batch),
            .taken = try allocator.create(Batch),
            .marks = marks,
            .room = @min(bounds.room, read_batch),
            // Each section is packed into its space before it is read, so the spaces are reserved room.
            .spaces = &(try Reserved([sections_max]Packed.Space).places(allocator, 1))[0],
        };
        self.stock = try .init(allocator, pool, bounds.pages, &self.mutex, self.io);
        pool.spare = &self.stock;
        @memset(self.asked, .{});
        @memset(self.entries, .{});
        for (&self.first, &self.last) |*first, *last| {
            first.* = try allocator.alloc(u32, bounds.distances);
            last.* = try allocator.alloc(u32, bounds.distances);
            @memset(first.*, none);
            @memset(last.*, none);
        }
        for ([_]*Batch{ self.batch, self.taken }) |batch| batch.* = try .init(allocator, bounds.rows, bounds.pages);
        return self;
    }

    /// Startup only: columns come with their light from now on, from frames made under these rules.
    pub fn lightWith(self: *Arrivals, allocator: std.mem.Allocator, rules: *const [32]u8) !void {
        assert(self.lighting == null and self.stamps == 0);
        // Each section is unpacked into its place before it is read.
        self.lighting = .{ .rules = rules, .frames = try .init(allocator), .scratch = &(try Reserved([light_sections][world_light.section_bytes]u8).places(allocator, 1))[0] };
    }

    /// Whether columns of so many sections have their light kept.
    pub fn keepsLight(self: *const Arrivals, count: usize) bool {
        return self.lighting != null and count + 2 <= world_light.sections_max;
    }

    /// Pages the light of one more column may take.
    pub fn lightPages(self: *const Arrivals) usize {
        return if (self.lighting == null) 0 else light_pages;
    }

    /// Wants columns, each in place of what its row wanted before.
    pub fn want(self: *Arrivals, wants: []const Want) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (wants) |each| {
            assert(each.column.count > 0 and each.column.count <= sections_max);
            self.asked[each.row].want = each;
            self.ask(each.row, .column);
        }
    }

    /// Wants the light of the blocks a row has, in place of what was on its way of it.
    pub fn wantLight(self: *Arrivals, row: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        assert(self.asked[row].wants != .column);
        self.ask(row, .light);
    }

    /// What these rows wanted is wanted no more, and what comes of it is for nobody.
    pub fn forget(self: *Arrivals, rows: []const u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (rows) |row| {
            self.ask(row, .none);
            self.asked[row].named = .{};
        }
    }

    pub fn wanted(self: *const Arrivals, row: u32) Wanted {
        return self.asked[row].wants;
    }

    /// Under the mutex, the tick's.
    fn ask(self: *Arrivals, row: u32, wants: Wanted) void {
        const asked = &self.asked[row];
        const entry = &self.entries[row];
        for ([_]Wanted{ asked.wants, wants }, [_]bool{ false, true }) |which, more| {
            const count = switch (which) {
                .none => continue,
                .column => &self.columns,
                .light => &self.lights,
            };
            count.* = if (more) count.* + 1 else count.* - 1;
        }
        self.unlink(row);
        asked.wants = wants;
        if (wants == .none) {
            asked.stamp = 0;
            entry.stamp = 0;
            entry.state = .none;
            return;
        }
        self.stamps += 1;
        asked.stamp = self.stamps;
        const lit = self.keepsLight(asked.want.column.count);
        assert(wants == .column or lit);
        entry.* = .{ .stamp = self.stamps, .blocks = wants == .column, .light = lit, .want = asked.want };
        self.link(row, self.wantedList(entry), .last);
    }

    /// The list a row to be read is on until it had its turn.
    fn wantedList(self: *const Arrivals, entry: *const Entry) u8 {
        return if (entry.blocks) columns_lists[self.turn] else lights_list;
    }

    /// Rows that may be read, whether or not they had their turn.
    fn readable(self: *const Arrivals) usize {
        return self.listed[lights_list] + self.listed[columns_lists[0]] + self.listed[columns_lists[1]];
    }

    fn link(self: *Arrivals, row: u32, list: u8, end: enum { first, last }) void {
        const entry = &self.entries[row];
        assert(entry.state != .listed);
        entry.state = .listed;
        entry.list = list;
        self.listed[list] += 1;
        const first = &self.first[list][entry.want.distance];
        const last = &self.last[list][entry.want.distance];
        entry.previous = if (end == .last) last.* else none;
        entry.next = if (end == .last) none else first.*;
        if (entry.previous == none) first.* = row else self.entries[entry.previous].next = row;
        if (entry.next == none) last.* = row else self.entries[entry.next].previous = row;
    }

    fn unlink(self: *Arrivals, row: u32) void {
        const entry = &self.entries[row];
        if (entry.state != .listed) return;
        const list = entry.list;
        self.listed[list] -= 1;
        if (entry.previous == none) self.first[list][entry.want.distance] = entry.next else self.entries[entry.previous].next = entry.next;
        if (entry.next == none) self.last[list][entry.want.distance] = entry.previous else self.entries[entry.next].previous = entry.previous;
        entry.state = .none;
    }

    /// All the tick changed so far is where a read finds it: what is read from here on has it.
    pub fn handOver(self: *Arrivals) void {
        _ = self.handed.fetchAdd(1, .release);
    }

    /// What a replayed tick's record names: read before all else if it has not come, and all the next
    /// takes give. What the row wants after is as far as it was, so terrain goes on as in that tick.
    pub fn name(self: *Arrivals, row: u32, which: enum { blocks, light }) void {
        assert(self.replaying);
        const asked = &self.asked[row];
        if (which == .blocks) asked.named.blocks = true else asked.named.light = true;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = &self.entries[row];
        const linked = entry.state == .listed;
        if (linked) self.unlink(row);
        entry.want.distance = 0;
        if (linked) self.link(row, entry.list, .first);
    }

    /// What a replayed tick's record names of a row and has not come. None live.
    pub fn takesBlocks(self: *const Arrivals, row: u32) bool {
        return !self.replaying or self.asked[row].named.blocks;
    }

    pub fn takesLight(self: *const Arrivals, row: u32) bool {
        return !self.replaying or self.asked[row].named.light;
    }

    /// The tick's. What came since the last time, its pages the caller's to take over, until the next.
    /// `settle` follows, once the caller said what it takes of each and what is wanted after.
    pub fn take(self: *Arrivals) !*Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failure) |err| return err;
        std.mem.swap(*Batch, &self.batch, &self.taken);
        self.batch.count = 0;
        return self.taken;
    }

    /// Whether what came is what its row wants, and not of a want before.
    pub fn current(self: *const Arrivals, arrival: *const Arrival) bool {
        return self.asked[arrival.row].stamp == arrival.stamp;
    }

    pub fn settle(self: *Arrivals, arrivals: []const Arrival) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (arrivals) |*arrival| {
            if (!self.current(arrival)) continue;
            const named = &self.asked[arrival.row].named;
            if (arrival.takes_blocks) named.blocks = false;
            if (arrival.takes_light) named.light = false;
            self.ask(arrival.row, arrival.wants);
        }
    }

    /// The tick's. Hands out pages for what is wanted, to hold as many as may be needed or as
    /// `pages` lets, and wakes the terrain thread if there is any to read. How many it holds.
    pub fn supply(self: *Arrivals, pool: *Pages.Pool, pages: usize) usize {
        const needed = self.columns * (column_pages + self.lightPages()) + self.lights * light_pages;
        const held, const rings = held: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stock.refill(pool, @min(pages, needed, self.stock.pages.len));
            // What the pool has past the stock is light's as well.
            const spare = pages -| self.stock.count;
            const kept = self.lights * light_pages;
            self.light_kept = kept -| spare;
            // Of the rest light has a share as it is wide, room for one at the least.
            self.light_share = @max(1, (pages -| kept) / (column_pages + light_pages)) * light_pages -| (spare -| kept);
            self.starved = false;
            self.sweep = self.listed[columns_lists[self.turn ^ 1]] != 0;
            break :held .{ self.stock.count, self.stock.count != 0 and self.readable() != 0 };
        };
        if (rings) self.client.chunks.ready().set(self.io);
        return held;
    }

    /// Pages handed out and not filled.
    pub fn supplied(self: *Arrivals) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.stock.count;
    }

    /// Whether what was read waits for the tick to take it.
    pub fn arrived(self: *Arrivals) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.batch.count != 0;
    }

    /// Between ticks, the terrain thread quiet. Whether it left something it could do: a column
    /// wanted, and pages for it.
    pub fn due(self: *Arrivals) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return !self.starved and self.stock.count != 0 and self.readable() != 0;
    }

    /// Terrain thread. Reads the nearest `room` columns wanted, no more in a pass, as others wait for
    /// the thread, and packs every one whose sections are there and the stock has pages for. One whose
    /// sections are not, as they are generated or read, is passed over, so it never holds back those
    /// behind it: over the passes that follow every column wanted has its turn once a tick, and in
    /// each the nearest of those that had it are looked at again. Says whether any had its turn or was
    /// read, after which more may be there to read.
    pub fn poll(self: *Arrivals) bool {
        const taken = self.begin();
        if (taken.count == 0) return false;
        const left = self.read(self.reading[0..taken.count]) catch |err| {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.failure = err;
            return true;
        };
        self.putBack(self.reading[0..left]);
        return taken.turns or left < taken.count;
    }

    /// Takes the nearest to read. Of columns half are such as had their turn, once more was generated
    /// since, so a near one never waits until every other had its own, and all of them if none is to
    /// have one. `turns` if any had its turn with this.
    fn begin(self: *Arrivals) struct { count: usize, turns: bool } {
        const generated = self.client.chunks.generation.version();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failure != null or self.starved or self.stock.count == 0) return .{ .count = 0, .turns = false };
        if (self.sweep and self.listed[columns_lists[self.turn]] == 0) {
            self.turn ^= 1;
            self.sweep = false;
        }
        const wanted_columns = columns_lists[self.turn];
        const turns = self.listed[lights_list] + self.listed[wanted_columns] != 0;
        var count = self.takeFrom(lights_list, 0, self.room);
        const others = if (self.listed[wanted_columns] == 0) 0 else (self.room - count + 1) / 2;
        if (generated != self.generated) {
            self.generated = generated;
            count = self.takeFrom(columns_lists[self.turn ^ 1], count, self.room - others);
        }
        count = self.takeFrom(wanted_columns, count, self.room);
        return .{ .count = count, .turns = turns };
    }

    /// The nearest rows of a list, behind the `held` taken before, up to `most` with them. How many
    /// there are then.
    fn takeFrom(self: *Arrivals, list: u8, held: usize, most: usize) usize {
        var count = held;
        for (self.first[list]) |*first| while (first.* != none and count < most) : (count += 1) {
            const row = first.*;
            self.unlink(row);
            const entry = &self.entries[row];
            entry.state = .reading;
            self.reading[count] = .{ .want = entry.want, .stamp = entry.stamp, .blocks = entry.blocks, .light = entry.light };
        };
        return count;
    }

    /// Those whose sections are not there had their turn. Any other not read is wanted again, before
    /// all others as far, in their order.
    fn putBack(self: *Arrivals, readings: []const Reading) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (readings) |reading| {
            if (!reading.waits or !self.isReading(reading)) continue;
            self.entries[reading.want.row].light = reading.light;
            self.link(reading.want.row, columns_lists[self.turn ^ 1], .last);
        }
        var at = readings.len;
        while (at > 0) {
            at -= 1;
            const reading = readings[at];
            if (reading.waits or !self.isReading(reading)) continue;
            self.link(reading.want.row, self.wantedList(&self.entries[reading.want.row]), .first);
        }
    }

    fn isReading(self: *const Arrivals, reading: Reading) bool {
        const entry = &self.entries[reading.want.row];
        return entry.state == .reading and entry.stamp == reading.stamp;
    }

    /// Reads columns, the light of all of them asked for at once. Those left, which wait, are moved to
    /// the front, and how many they are.
    fn read(self: *Arrivals, readings: []Reading) !usize {
        const owner = self.client.chunks;
        var lit: usize = 0;
        for (readings) |reading| {
            if (!reading.light) continue;
            const column = reading.want.column;
            self.requests[lit] = .{ .column = .{ .world = column.world, .x = column.x, .z = column.z }, .minimum = column.minimum, .count = column.count };
            lit += 1;
        }
        // They are read again while a write since they were asked for may have saved an edit into a
        // frame's blocks, as a miss would wait for a tile made, and none is if the frame is of its
        // blocks.
        var mark = owner.writeMark();
        while (lit != 0) {
            var batch: chunks.Light.FrameBatch = .{ .bytes = self.lighting.?.frames.raw, .frames = self.frames[0..lit], .complete = self.complete[0..lit], .clean = self.clean[0..lit] };
            try owner.lightFrames(self.requests[0..lit], &batch);
            const now = owner.writeMark();
            if (now == mark) break;
            mark = now;
        }
        var left: usize = 0;
        var starved = false;
        lit = 0;
        for (readings) |reading| {
            const found: Found = if (!reading.light) .none else found: {
                defer lit += 1;
                // More frames than one read holds: it is in a later one.
                if (!self.complete[lit]) break :found .again;
                break :found if (self.clean[lit]) if (self.frames[lit]) |frame| .{ .frame = frame } else .none else .none;
            };
            var next = reading;
            if (!starved) switch (try self.readColumn(&next, found, mark)) {
                .done => continue,
                .again => {},
                .starved => starved = true,
            };
            readings[left] = next;
            left += 1;
        }
        return left;
    }

    /// What a read of frames found of a column: its frame, none of its blocks, or nothing yet.
    const Found = union(enum) { frame: []const u8, none, again };

    /// A column read is packed, or for nobody, or its light waits for its tile. It waits to be read
    /// again, or found no page left.
    const Outcome = enum { done, again, starved };

    fn readColumn(self: *Arrivals, reading: *Reading, found: Found, mark: u64) !Outcome {
        const owner = self.client.chunks;
        const row = reading.want.row;
        const column = reading.want.column;
        const count = column.count;
        // What the tick changed until then is in all read from here on, and the frame is found to be of
        // the blocks as they are below.
        const handed = self.handed.load(.acquire);
        if (found == .again) {
            owner.ready().set(self.io);
            return .again;
        }
        var light: world_light.Sections = .{};
        var lit = found == .frame and self.unpack(found.frame, &reading.want, &light);
        var leases: [sections_max]chunks.Lease = undefined;
        const held: usize = if (reading.blocks) count else 0;
        if (reading.blocks) {
            var sections: [sections_max]chunks.Section = undefined;
            for (sections[0..count], 0..) |*section, offset| section.* = .{ .world = column.world, .x = column.x, .z = column.z, .y = column.minimum + @as(i32, @intCast(offset)) };
            var complete: [1]bool = .{false};
            try self.client.prepareMany(&.{.{ .sections = sections[0..count], .leases = leases[0..count], .priority = .{ .urgency = if (reading.want.distance == 0) .occupied else .streaming, .distance = reading.want.distance, .player = generation_owner } }}, &complete);
            if (!complete[0]) {
                // What is not made has no frame: its light is not looked for each time it is tried.
                reading.light = false;
                reading.waits = true;
                return .again;
            }
        }
        defer owner.releaseMany(leases[0..held]);
        if (lit) {
            const at: chunks.Light.Column = .{ .world = column.world, .x = column.x, .z = column.z };
            lit = owner.lightClean(at, column.minimum, count);
            if (lit and owner.writeMark() != mark) {
                owner.ready().set(self.io);
                return .again;
            }
        }
        if (!lit and !reading.blocks) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.isReading(reading.*)) self.link(row, unframed, .last);
            return .done;
        }

        var marked: [sections_max]u8 = undefined;
        var biome_count: usize = 0;
        for (leases[0..held], self.packed_sections[0..held], self.packed_biomes[0..held], self.spaces[0..held], marked[0..held]) |lease, *section, *biomes, *space, *marks| {
            section.* = self.pack(lease.view(), space);
            marks.* = try section.markedBy(self.marks);
            biomes.* = if (lease.biomes()) |cells| biomes: {
                var copy: Biomes = undefined;
                for (&copy, 0..) |*cell, at| cell.* = cells.get(@intCast(at));
                biome_count += 1;
                break :biomes copy;
            } else null;
        }
        const layers = @as(usize, count) + 2;
        var dense: usize = 0;
        if (lit) for (light.light) |layer| for (layer[0..layers]) |section| {
            dense += @intFromBool(section == .dense);
        };
        const version = if (self.versions and reading.blocks) hashBlocks(leases[0..held], self.packed_biomes[0..held]) else 0;
        const light_version = if (self.versions and lit) hashLight(&light, layers) else 0;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.isReading(reading.*)) return .done;
        const batch = self.batch;
        // Blocks leave pages for light that is to come, so they never take the last.
        const share = if (!lit and self.keepsLight(count)) self.light_share else 0;
        const kept = if (reading.blocks) self.light_kept + share else 0;
        const needs = batch.sections.needs(self.packed_sections[0..held]) + batch.biomes.needs(biome_count) + batch.light.needs(dense);
        if (batch.count == batch.arrivals.len or needs + kept > self.stock.count) {
            self.starved = true;
            return .starved;
        }
        if (!reading.blocks) self.light_kept -|= light_pages;
        const arrival = &batch.arrivals[batch.count];
        batch.count += 1;
        arrival.* = .{ .row = row, .stamp = reading.stamp, .column = column, .handed = handed, .blocks = reading.blocks, .lit = lit, .version = version, .light_version = light_version, .sections = undefined, .biomes = undefined, .light = .{} };
        for (self.packed_sections[0..held], marked[0..held], arrival.sections[0..held]) |section, marks, *filed| filed.* = batch.sections.add(&self.stock, section, marks);
        for (self.packed_biomes[0..held], arrival.biomes[0..held]) |*biomes, *place| place.* = if (biomes.*) |*cells| @intCast(batch.biomes.add(&self.stock, cells)) else null;
        if (lit) for (light.light, 0..) |layer, which| for (layer[0..layers], 0..) |section, at| switch (section) {
            .uniform => |value| arrival.light.levels[which][at] = value,
            .dense => |bytes| {
                arrival.light.places[which][at] = @intCast(batch.light.add(&self.stock, bytes));
                arrival.light.dense[which] |= @as(u32, 1) << @intCast(at);
            },
        };
        self.entries[row].state = .read;
        return .done;
    }

    /// The light a frame holds, unless it is not one of these sections under these rules, whole and of
    /// its blocks.
    fn unpack(self: *Arrivals, frame: []const u8, wanting: *const Want, output: *world_light.Sections) bool {
        const lighting = &self.lighting.?;
        const found = lighting.frames.decode(frame) catch return false;
        const header = &found.header;
        const count = wanting.column.count;
        // A trailing frame's light is not of its blocks: nothing is lit from it.
        if (header.trailing or header.minimum != wanting.column.minimum or header.count != count or header.skylight != wanting.skylight) return false;
        if (header.coverage != (@as(u32, 1) << @intCast(count)) - 1 or !std.mem.eql(u8, &header.rules, lighting.rules)) return false;
        var used: usize = 0;
        for (0..2) |layer| for (0..@as(usize, count) + 2) |section| {
            const bytes = &lighting.scratch[used];
            const level = found.layers[layer][section].level() orelse level: {
                found.layer(layer, section).write(bytes) catch return false;
                break :level world_light.uniformLevel(bytes);
            };
            output.light[layer][section] = if (level) |value| .{ .uniform = value } else .{ .dense = bytes };
            used += @intFromBool(level == null);
        };
        return true;
    }

    /// Terrain thread. The column of the next row whose light waits for its tile, the nearest first,
    /// after the row given, or the first of all if that waits no more. None past the last.
    pub fn unframedAfter(self: *Arrivals, after: ?u32) ?struct { row: u32, column: Column } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var distance: usize = 0;
        var row: u32 = none;
        if (after) |given| if (self.entries[given].state == .listed and self.entries[given].list == unframed) {
            row = self.entries[given].next;
            distance = self.entries[given].want.distance + 1;
        };
        while (row == none and distance < self.first[unframed].len) : (distance += 1) row = self.first[unframed][distance];
        return if (row == none) null else .{ .row = row, .column = self.entries[row].want.column };
    }

    /// Terrain thread. Frames of the tile at this first column, so many a side, were kept: the light
    /// of its columns is read again.
    pub fn framed(self: *Arrivals, world: u32, x: i32, z: i32, side: i32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.first[unframed]) |first| {
            var row = first;
            while (row != none) {
                const next = self.entries[row].next;
                const column = self.entries[row].want.column;
                if (column.world == world and column.x -| x >= 0 and column.x -| x < side and column.z -| z >= 0 and column.z -| z < side) {
                    self.unlink(row);
                    self.link(row, lights_list, .last);
                }
                row = next;
            }
        }
        if (self.listed[lights_list] != 0) self.client.chunks.ready().set(self.io);
    }

    /// A column's states and biomes, however its sections are stored.
    fn hashBlocks(leases: []const chunks.Lease, biomes: []const ?Biomes) u64 {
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

    /// A column's light, however its sections are kept.
    fn hashLight(light: *const world_light.Sections, layers: usize) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (light.light) |layer| for (layer[0..layers]) |section| switch (section) {
            .uniform => |level| hasher.update(&.{level}),
            .dense => |bytes| hasher.update(bytes),
        };
        return hasher.final();
    }

    /// A stored section as the tick keeps it. A stored palette of up to 256 states is the table's
    /// own, its ranks read from the bit planes as they are. Anything else is packed from its states.
    fn pack(self: *Arrivals, view: chunks.View, space: *Packed.Space) Packed {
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
