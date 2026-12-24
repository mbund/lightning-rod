//! The light of the columns the tick has in memory, brought in with them, patched once a tick from
//! the list of changes, and told of to whoever sends light to clients. The tick owns it and reads
//! nothing for it. The terrain thread reads light from the frames kept for the same blocks and hands
//! it over. A column with no frame waits for its tile to be prepared, which comes before any view's.
//! Light is of blocks: none is loaded for a column before its blocks are here, and light never
//! takes the pages the blocks keep to bring in their next column, so with little memory columns
//! wait, and never for light that holds the room their blocks need.
//!
//! What an edit reaches that has no light yet is not patched: the columns around it are solved
//! again on the tick from the blocks in memory, with every edit waiting near them taken in, so no
//! patch crosses onto light of other blocks. Light reaches no further than the columns beside its
//! own, so that is exact. Where the blocks beside them are not in memory they are read again from
//! frames made for their blocks as they are now. Light that comes for a column is not loaded
//! while an edit near it waits to be patched: read before the edit it is not of the blocks now,
//! and read after it, a patch over light from before it would not be exact (a patch walks out from
//! its edit and stops at light already right, so light the edit reaches only through the column
//! that came is never visited). A delivery that finds no frame for a column
//! whose light is on its way waits for that light, and the frame is made from it: its tile is not
//! solved for the delivery.
//!
//! Frames go stale only by edits, and are made again from this light rather than solved: at the
//! end of a tick no edit near them changed light in, as a column and those beside it leave, or
//! when a read finds none for a column still here. A frame an edit beside left behind is still
//! found by its blocks and sent with its light trailing until then.
//!
//! A frame made from light handed over that an edit near it changed since is still kept if the
//! blocks it copied are those now, with its light marked trailing, and deliveries send it: a column
//! an edit changes every tick is sent though the terrain thread runs less often than the tick. A
//! read that finds no frame for a column whose light is being solved again, or waits on a patch, is
//! handed that light as it is, trailing, for the same reason. Trailing light is not settled. No
//! read lights a column from it, its tile is not current by it, and it is made again from this
//! light once the column goes a tick without a light-changing edit, or as it leaves. A player sent
//! it is owed the light, handed whole as the next tick ends and sent as light alone. Only for a
//! column no longer here is a tile solved for that.

const std = @import("std");
const chunks = @import("chunks");
const worlds = @import("worlds");
const lighting = @import("lighting");
const metrics = @import("metrics");
const world_light = lighting.world_light;
const lighting_module = @import("lighting.zig");
const Domains = @import("domains").domains.Domains;
const none = @import("domains").domains.none;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Cursor = @import("world_blocks").Cursor;
const Pages = chunks.section_tables.Pages;
const system = @import("lightning_rod").system;
const Bell = system.loop.Bell;
const Inputs = @import("lightning_rod").Inputs;

const assert = std.debug.assert;
const Lighting = lighting_module.Lighting;
const Outcome = world_light.Outcome;

pub const Sections = world_light.Sections;
pub const sections_max = world_light.sections_max;
pub const section_bytes = world_light.section_bytes;

pub const Key = struct {
    world: u32,
    x: i32,
    z: i32,

    fn before(a: Key, b: Key) bool {
        if (a.world != b.world) return a.world < b.world;
        if (a.x != b.x) return a.x < b.x;
        return a.z < b.z;
    }

    fn lessThan(_: void, a: Key, b: Key) bool {
        return a.before(b);
    }

    pub fn order(a: Key, b: Key) std.math.Order {
        if (a.before(b)) return .lt;
        if (b.before(a)) return .gt;
        return .eq;
    }

    fn near(a: Key, b: Key) bool {
        return a.world == b.world and @abs(@as(i64, a.x) - b.x) <= 1 and @abs(@as(i64, a.z) - b.z) <= 1;
    }

    fn neighbour(self: Key, index: usize) ?Key {
        const x = std.math.add(i32, self.x, @as(i32, @intCast(index % 3)) - 1) catch return null;
        const z = std.math.add(i32, self.z, @as(i32, @intCast(index / 3)) - 1) catch return null;
        return .{ .world = self.world, .x = x, .z = z };
    }
};

/// The dimension a column is lit for.
pub const Shape = struct {
    minimum: i32,
    count: u8,
    skylight: bool,

    pub fn of(dimension: worlds.Worlds.Dimension) Shape {
        return .{ .minimum = dimension.minimumSection(), .count = @intCast(dimension.sectionCount()), .skylight = dimension.skylight };
    }

    pub fn sections(self: Shape) usize {
        return @as(usize, self.count) + 2;
    }
};

const capacity = 2 * sections_max;
/// Columns whose frames one read asks for.
const read_batch = chunks.Light.frame_batch_max;
/// Pages the light of one column takes at its densest, in the pool its dense sections are kept in,
/// as the blocks size the pool by.
pub const column_pages = WorldBlocks.light_column_pages;
/// Columns whose frame reads ask for at once: a delivery batch.
pub const asks = WorldBlocks.light_asks;
/// Pages the handover holds from the start for the light of every column asked for at its densest,
/// which the blocks never take: an ask is handed in the tick it is answered, however full the pool.
const asks_pages = WorldBlocks.light_kept_pages;
comptime {
    assert(column_pages == (capacity + Pages.page_bytes / section_bytes - 1) / (Pages.page_bytes / section_bytes));
    assert(asks == lighting_module.Lighting.delivery_batch_max);
    assert(asks_pages == (asks * capacity + Pages.page_bytes / section_bytes - 1) / (Pages.page_bytes / section_bytes));
}
/// Edits of one column patched together.
const patch_edits = 1024;

/// Light asked for of a column here, by its row. One asked for again takes the place of the one
/// before, whose answer is then for nobody. None with stamp 0.
const Ask = struct { stamp: u64 = 0, key: Key = undefined, shape: Shape = undefined, distance: u16 = 0 };

const Op = struct { row: u32, ask: Ask };

const Result = struct {
    op: Op,
    /// Ticks ended before the frame was found to be of its blocks: what they changed is in it.
    ended: u64,
    light: world_light.Read = .{},
    /// The tick's: whether it takes it.
    kept: bool = false,
};

/// The light that came since the tick last took it, its dense sections in pages the tick takes over.
const Results = struct {
    entries: []Result,
    count: usize = 0,
    sections: world_light.Filled,

    fn init(allocator: std.mem.Allocator, rows: usize, pages: usize) !Results {
        return .{ .entries = try system.Reserved(Result).places(allocator, rows), .sections = try .init(allocator, pages) };
    }
};

const Settled = enum { done, spent, waits };

/// What patches changed of a row since the sink last took it: its light sections by layer, and of
/// the four columns beside it, west, east, north and south, the sections the same patches or
/// solves changed, both layers together.
const Unsent = struct {
    sections: [2]u32 = .{ 0, 0 },
    beside: [4]u32 = @splat(0),
    /// All its light was asked for, for those sent it from a trailing frame.
    whole: bool = false,

    /// The four beside a column of the nine around an edit, in `beside`'s order, if among them.
    fn besideIndex(index: usize, side: usize) ?usize {
        return switch (side) {
            0 => if (index % 3 != 0) index - 1 else null,
            1 => if (index % 3 != 2) index + 1 else null,
            2 => if (index >= 3) index - 3 else null,
            3 => if (index < 6) index + 3 else null,
            else => unreachable,
        };
    }

    /// The columns beside one, as `beside` lists them.
    const offsets = [4][2]i32{ .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } };
};

/// The light of a column gone from memory, the light of its blocks as they are. A frame holds the
/// revisions of the nine columns around it, so the one made from it is kept only once all nine are
/// gone and no edit can come near it. Until then it waits, and is the light of the column if it
/// comes back. Stale once an edit near it could change that light, which is then solved from blocks
/// again.
pub const Handed = struct {
    key: Key,
    shape: Shape,
    stamp: u64,
    /// Why it was handed, counted as frames are made of it.
    reason: Reason,
    stale: bool = false,
    /// The frame kept is of other blocks, so one is made from this light.
    dirty: bool,
    /// None of the columns around it is in memory: the terrain thread makes its frame.
    /// `turn` is its place in `Handover.ready` then.
    ready: bool = false,
    turn: u32 = undefined,
    /// Handed for a column in memory: if an edit near changes its light before its frame is made,
    /// the frame is kept with its light trailing (`chunks.Light.Header.trailing`), and made again
    /// once the column is quiet.
    trails: bool = false,
    /// Asked for by a read that found no frame: it may take the room kept for asks.
    asked: bool = false,

    pub const Reason = enum {
        /// Its column leaves memory.
        leaving,
        /// The server stops.
        stopping,
        /// A read found no frame.
        asked,
        /// Its frame was behind, and edits near it went quiet.
        quiet,
    };
};

/// Whether a frame no read found comes from light in memory, or from its tile solved.
pub const Coming = enum { coming, solve };

/// A column the terrain thread found no frame for, asked of memory. Under `mutex`.
const Request = struct {
    key: Key,
    answer: Answer = .asked,

    const Answer = enum { asked, handed, declined };
};

/// A column sent from a trailing frame, whose light is asked of memory for its holders. Under
/// `mutex`. Declined if the column is not in memory.
const LightRequest = struct { key: Key, declined: bool = false };

/// Where the light of a handed column is: each section's level, or for a dense one its place in
/// `sections`, which holds where in the pool it lies.
const HandedLight = struct {
    dense: [2]u32,
    slots: [2][sections_max]u8,
    sections: [capacity]u32,
    dense_count: u8,
};

/// Light handed to the terrain thread for frames, live below `count`. Room for the columns just
/// outside every player's readable area, which wait for the columns beside them to go, for those a
/// move of a column across both axes readies at once, and for a delivery batch of columns asked for.
/// Dense sections lie in pages of the blocks' pool, the owner's budget the light in memory lives in
/// too, a page taken as sections need one and given back once all of its are free. More light than
/// the slots or the pages allowed hold is not handed, and its tile is solved when next needed.
///
/// Light a read asked for is answered the tick it is heard, as its column is never solved: the
/// handover holds pages for `kept` asks at their densest from the start, and other light leaves
/// those pages and as many slots free. An ask finds no room only while asks hold it, which the
/// terrain thread frees as it makes their frames.
const Handover = struct {
    entries: []Handed,
    light: []HandedLight,
    /// A ring of where the light ready for its frame is, in the order it became so. Only the first is
    /// let go, so what comes next is found without a look at the rest.
    ready: []u32,
    first: usize = 0,
    ready_count: usize = 0,
    count: usize = 0,
    pool: *Pages.Pool,
    /// By page of the pool, the sections free of a page held here, a bit each.
    free: []u32,
    /// The pages of the pool held here.
    held: []u32,
    held_count: usize = 0,
    free_sections: usize = 0,
    /// Light handed only in case an edit beside it might leave its frame stale, let go for light
    /// whose frame one did.
    evicted: u64 = 0,
    /// Asks whose room light not asked for leaves free.
    kept: usize,

    const per_page = Pages.page_bytes / section_bytes;
    comptime {
        assert(per_page == 32);
    }
    const all_free: u32 = std.math.maxInt(u32);

    /// The bound light found no room under.
    const Full = error{ HandoverSlotsFull, HandoverMemoryFull };

    fn slots(players: usize, maximum_radius: i32) usize {
        assert(players > 0 and maximum_radius >= 0);
        const side: usize = @intCast(2 * (maximum_radius + 2) + 1);
        return players * (4 * (side + 1) + 2 * side - 1) + lighting_module.Lighting.delivery_batch_max;
    }

    fn init(allocator: std.mem.Allocator, pool: *Pages.Pool, slot_count: usize, kept: usize) !Handover {
        assert(slot_count > kept);
        var self: Handover = .{
            .entries = try system.Reserved(Handed).places(allocator, slot_count),
            .light = try system.Reserved(HandedLight).places(allocator, slot_count),
            .ready = try system.Reserved(u32).places(allocator, slot_count),
            .pool = pool,
            .free = try system.Reserved(u32).places(allocator, pool.pageCount()),
            .held = try system.Reserved(u32).places(allocator, pool.pageCount()),
            .kept = kept,
        };
        @memset(self.free, 0);
        // Taken before the blocks ask for any column, so they never hold these pages.
        while (self.free_sections < self.keptSections()) self.hold(try pool.take());
        return self;
    }

    fn keptSections(self: *const Handover) usize {
        return self.kept * capacity;
    }

    fn hold(self: *Handover, page: u32) void {
        assert(self.free[page] == 0 and self.held_count < self.held.len);
        self.free[page] = all_free;
        self.held[self.held_count] = page;
        self.held_count += 1;
        self.free_sections += per_page;
    }

    fn live(self: *Handover) []Handed {
        return self.entries[0..self.count];
    }

    /// Hands a column's light. It takes at most `spare_pages` pages more of the pool. If `evict`,
    /// light handed only in case an edit beside it might is let go to make room, if that makes
    /// enough. Under `mutex`, simulation thread.
    fn put(self: *Handover, entry: Handed, sections: *const Sections, spare_pages: usize, evict: bool) Full!void {
        assert(!entry.ready or entry.dirty);
        var dense: usize = 0;
        for (0..2) |layer| for (0..entry.shape.sections()) |section| {
            if (sections.light[layer][section] == .dense) dense += 1;
        };
        try self.makeRoom(dense, spare_pages, evict, entry.asked);
        const light = &self.light[self.count];
        light.dense = .{ 0, 0 };
        light.dense_count = 0;
        for (0..2) |layer| for (0..entry.shape.sections()) |section| switch (sections.light[layer][section]) {
            .uniform => |value| light.slots[layer][section] = value,
            .dense => |bytes| {
                const place = self.takeSection();
                self.sectionBytes(place).* = bytes.*;
                light.sections[light.dense_count] = place;
                light.slots[layer][section] = light.dense_count;
                light.dense[layer] |= @as(u32, 1) << @intCast(section);
                light.dense_count += 1;
            },
        };
        assert(light.dense_count == dense);
        self.entries[self.count] = entry;
        self.entries[self.count].ready = false;
        self.count += 1;
        if (entry.ready) self.makeReady(self.count - 1);
    }

    /// The terrain thread makes the frame of the light at `at`, after those before it. Under `mutex`.
    fn makeReady(self: *Handover, at: usize) void {
        const entry = &self.entries[at];
        assert(at < self.count and entry.dirty);
        if (entry.ready) return;
        entry.ready = true;
        entry.turn = @intCast((self.first + self.ready_count) % self.ready.len);
        self.ready[entry.turn] = @intCast(at);
        self.ready_count += 1;
    }

    /// The light that became ready `after` others, or null if no more did.
    fn nextReady(self: *const Handover, after: usize) ?usize {
        return if (after < self.ready_count) self.ready[(self.first + after) % self.ready.len] else null;
    }

    fn makeRoom(self: *Handover, dense: usize, spare_pages: usize, evict: bool, asked: bool) Full!void {
        // Light not asked for leaves the asks' room free.
        const left_slots: usize = if (asked) 0 else self.kept;
        const needed = dense + if (asked) 0 else self.keptSections();
        var spare = spare_pages;
        while (self.free_sections < needed and spare > 0) : (spare -= 1) self.hold(self.pool.take() catch break);
        const roomy = self.count + left_slots < self.entries.len;
        if (roomy and self.free_sections >= needed) return;
        const bound: Full = if (!roomy) error.HandoverSlotsFull else error.HandoverMemoryFull;
        if (!evict) return bound;
        // Only if letting light go makes room enough.
        var speculative: usize = 0;
        var reclaimable: usize = self.free_sections;
        for (self.live(), self.light[0..self.count]) |entry, light| if (!entry.dirty) {
            assert(!entry.ready);
            speculative += 1;
            reclaimable += light.dense_count;
        };
        if (speculative == 0 or reclaimable < needed or self.count - speculative + left_slots >= self.entries.len) return bound;
        while (self.count + left_slots >= self.entries.len or self.free_sections < needed) {
            var oldest: ?usize = null;
            for (self.live(), 0..) |entry, at| {
                if (!entry.dirty and (oldest == null or entry.stamp < self.entries[oldest.?].stamp)) oldest = at;
            }
            self.remove(oldest.?);
            self.evicted += 1;
        }
    }

    fn takeSection(self: *Handover) u32 {
        assert(self.free_sections > 0);
        for (self.held[0..self.held_count]) |page| {
            if (self.free[page] == 0) continue;
            const bit: u5 = @intCast(@ctz(self.free[page]));
            self.free[page] &= ~(@as(u32, 1) << bit);
            self.free_sections -= 1;
            return page * @as(u32, per_page) + bit;
        }
        unreachable;
    }

    /// The bytes of a section in the pool. The pool's memory stays where it is, so any thread.
    fn sectionBytes(self: *const Handover, place: u32) *[section_bytes]u8 {
        return self.pool.memory[@as(usize, place) * section_bytes ..][0..section_bytes];
    }

    /// The light handed at `at`, borrowed while it is here.
    fn view(self: *const Handover, at: usize, output: *Sections) void {
        assert(at < self.count);
        const entry = self.entries[at];
        const light = &self.light[at];
        output.* = .{};
        for (0..2) |layer| for (0..entry.shape.sections()) |section| {
            const slot = light.slots[layer][section];
            output.light[layer][section] = if (light.dense[layer] & (@as(u32, 1) << @intCast(section)) == 0) .{ .uniform = @intCast(slot) } else .{ .dense = self.sectionBytes(light.sections[slot]) };
        };
    }

    /// Lets the light at `at` go, the last taking its place. Under `mutex`, any thread.
    fn remove(self: *Handover, at: usize) void {
        assert(at < self.count);
        if (self.entries[at].ready) {
            assert(self.nextReady(0) == at);
            self.first = (self.first + 1) % self.ready.len;
            self.ready_count -= 1;
        }
        const light = &self.light[at];
        for (light.sections[0..light.dense_count]) |place| {
            const page = place / per_page;
            const bit = @as(u32, 1) << @intCast(place % per_page);
            assert(self.free[page] & bit == 0);
            self.free[page] |= bit;
            self.free_sections += 1;
        }
        self.count -= 1;
        self.entries[at] = self.entries[self.count];
        if (at < self.count and self.entries[at].ready) self.ready[self.entries[at].turn] = @intCast(at);
        self.light[at] = self.light[self.count];
    }

    /// Gives the pool back the pages no light here holds, beside the asks' room. Under `mutex`,
    /// simulation thread.
    fn trim(self: *Handover) void {
        var at: usize = 0;
        while (at < self.held_count) {
            const page = self.held[at];
            if (self.free[page] != all_free or self.free_sections - per_page < self.keptSections()) {
                at += 1;
                continue;
            }
            self.free[page] = 0;
            self.free_sections -= per_page;
            self.pool.give(page);
            self.held_count -= 1;
            self.held[at] = self.held[self.held_count];
        }
    }

    fn find(self: *Handover, key: Key, ready: bool) ?usize {
        for (self.live(), 0..) |entry, at| {
            if (entry.ready == ready and std.meta.eql(entry.key, key)) return at;
        }
        return null;
    }
};
const PendingEntry = system.Sorted(Pages, u64, void).Entry;
/// Light a replayed tick loads, as its record names it: 0 from the terrain thread, 1 taken back, 2
/// a world without light kept.
const Named = struct { key: Key, sequence: u64, version: u64, row: u32 = none, loaded: bool = false };

/// `relit` counts relights asked of frames, `solved` relights solved on the tick, and `wide`,
/// `unheld` and `roomless` relights sent to frames because the area outgrew the window, blocks of
/// its window were not in memory, or there was no room for its light. `unhanded` counts light not
/// handed for want of room, and of it `slots_full` and `memory_full` light whose frame an edit left
/// stale, by the bound it found no room under. `evicted` counts light handed only in case an edit
/// beside it might, let go for light whose frame one did.
pub const Counters = struct { patched: u64 = 0, steps: u64 = 0, relit: u64 = 0, solved: u64 = 0, wide: u64 = 0, unheld: u64 = 0, roomless: u64 = 0, deferred: u64 = 0, waited: u64 = 0, frames: u64 = 0, hits: u64 = 0, misses: u64 = 0, handed: u64 = 0, unhanded: u64 = 0, slots_full: u64 = 0, memory_full: u64 = 0, evicted: u64 = 0, taken_back: u64 = 0 };

/// Columns that should tick, those that do, and the ticks since they last were alike.
const Ticking = struct { simulated: metrics.Gauge, ticking: metrics.Gauge, short: metrics.Gauge, short_ticks: u64 = 0, told: bool = false };

/// Columns across the window a relight is solved in on the tick: the columns it lights and one
/// beyond them on each side, whose blocks reach them.
const window_columns = lighting.section_views.window_columns;
const window_side = lighting.section_views.side;
const window_sections = lighting.section_views.maximum_sections;
/// Columns across what a relight on the tick may light.
const relight_span = window_columns - 2;

pub const MemoryLight = struct {
    owner: *Lighting,
    blocks: *WorldBlocks,
    domains: *Domains,
    light: world_light.WorldLight,
    cursor: Cursor,
    /// Edits not patched yet, by row, section and cell, a cell once however often it changed.
    pending: system.Sorted(Pages, u64, void),
    /// Rows with some, the one whose first is oldest first, and how many each has.
    pending_rows: []u32,
    pending_head: usize = 0,
    pending_row_count: usize = 0,
    pending_listed: std.DynamicBitSetUnmanaged,
    pending_counts: []u32,
    /// Cells visited for a row's since it last had none.
    pending_steps: []u64,
    cells: [patch_edits]lighting.patch.Edit = undefined,
    /// Cells one tick of patches may visit. What is left waits for the next, as light lags in vanilla.
    patch_steps: u64,
    /// The tick each row last had edits heard in.
    edited: []u64,
    /// Ticks ended, all they changed written.
    ended: std.atomic.Value(u64) = .init(0),
    /// Rows whose light is solved again, kept meanwhile as it was: light lags an edit, as vanilla's
    /// does, and never reads dark.
    relighting: std.DynamicBitSetUnmanaged,
    /// Columns around which light is solved again on the tick, once its patches are done, the
    /// oldest first. A column at most once.
    relights: []Key,
    relight_count: usize = 0,
    /// The engine a relight on the tick is solved by, and the blocks of its window, as the terrain
    /// thread's tile solver lays them out.
    solver: lighting.Engine,
    solver_states: []u16,
    solver_uniforms: [window_columns * window_columns * window_sections]?u16 = undefined,
    stamps: u64 = 0,
    sink: ?Lighting.Sink = null,
    /// Light sections patches changed that the sink has not taken yet, by row, and the rows with
    /// some, oldest first: a tick offers what there is room for, the rest waits.
    unsent: []Unsent,
    unsent_rows: []u32,
    unsent_head: usize = 0,
    unsent_count: usize = 0,
    unsent_listed: std.DynamicBitSetUnmanaged,
    counters: Counters = .{},
    ticking: Ticking,
    /// Guards what passes between the threads, and the idle flag.
    mutex: std.Io.Mutex = .init,
    /// Light asked for by row, written on the tick, and how many rows ask.
    asked: []Ask,
    asked_count: usize = 0,
    /// Rows whose frames are to be read, in the order asked: that their blocks came in, nearest
    /// first, those of every player among each other. A row is in it once.
    queue: []u32,
    queue_head: usize = 0,
    queue_count: usize = 0,
    queued: std.DynamicBitSetUnmanaged,
    /// Columns no kept frame lit, for their tiles to be solved, the nearest first and then the first
    /// asked for. They hold no room and no place in the queue, and come back once their tile is kept.
    unframed: []Op,
    unframed_count: usize = 0,
    /// Pages for the light the terrain thread reads, under `mutex`.
    stock: Pages.Stock,
    /// Whether light is on its way or has pages to be, as the last tick ended.
    coming: bool = false,
    results: *Results,
    taken: *Results,
    idle: bool = true,
    /// The terrain thread's: the light taken to read, and the writes begun as it was taken. Its
    /// count is under `mutex`, as it is work on its way.
    working: [read_batch]Op = undefined,
    working_count: usize = 0,
    working_written: u64 = 0,
    frames: chunks.Light.Workspace,
    scratch: *[capacity][section_bytes]u8,
    /// Rows whose kept frame is behind: an edit near changed blocks since their light was read from
    /// it, light was solved or taken back here since, or light handed for it went stale before its
    /// frame was made, which is then kept with its light trailing. Made again from the light here
    /// at the end of a tick no edit near changed light in, and as the column goes.
    frame_stale: std.DynamicBitSetUnmanaged,
    frame_stale_count: usize = 0,
    /// Rows an edit near changed the light of this tick, kept only while some row's frame is behind.
    stirred: std.DynamicBitSetUnmanaged,
    stirred_any: bool = false,
    /// Light handed to the terrain thread for frames, under `mutex`.
    handover: Handover,
    handed_any: bool = false,
    /// The server stops: no tick comes, and light is handed until all is made into frames. Terrain
    /// rings this then, under `mutex`.
    home: ?*Bell = null,
    /// The columns going this tick with edits still to patch.
    leaving: []Key,
    leaving_count: usize = 0,
    /// Columns the terrain thread found no frame for, a delivery batch of them at the most.
    requests: [lighting_module.Lighting.delivery_batch_max]Request = undefined,
    request_count: usize = 0,
    /// Columns sent from trailing frames whose light their holders are owed, a delivery batch of
    /// them at the most. Under `mutex`.
    light_requests: [lighting_module.Lighting.delivery_batch_max]LightRequest = undefined,
    light_request_count: usize = 0,
    /// What reaches the tick from the terrain thread is recorded, or replayed from a record.
    inputs: *Inputs,
    named: []Named,
    named_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, owner: *Lighting, blocks: *WorldBlocks, patch_cells: usize, patch_steps: u64) !*MemoryLight {
        assert(patch_steps != 0);
        const self = try allocator.create(MemoryLight);
        const domains = blocks.deps.domains;
        const rows = domains.simulation.capacity();
        self.* = .{
            .owner = owner,
            .blocks = blocks,
            .domains = domains,
            .light = try .init(allocator, &blocks.pool, owner.deps.blocks.light, rows, patch_cells),
            .cursor = blocks.changes.now(),
            .pending = try .init(allocator, &blocks.pool),
            .pending_rows = try allocator.alloc(u32, rows),
            .pending_listed = try .initEmpty(allocator, rows),
            .pending_counts = try allocator.alloc(u32, rows),
            .pending_steps = try allocator.alloc(u64, rows),
            .patch_steps = patch_steps,
            .edited = try allocator.alloc(u64, rows),
            .asked = try allocator.alloc(Ask, rows),
            .queue = try allocator.alloc(u32, rows),
            .queued = try .initEmpty(allocator, rows),
            .unframed = try allocator.alloc(Op, rows),
            .relighting = try .initEmpty(allocator, rows),
            .relights = try allocator.alloc(Key, rows),
            .solver = try lighting.Engine.init(allocator, .{ .x = window_side, .y = (window_sections + 2) * 16, .z = window_side }, owner.deps.blocks.light),
            // Written for each solve before the engine reads it, so it is reserved room.
            .solver_states = try system.Reserved(u16).places(allocator, window_side * window_sections * 16 * window_side),
            .unsent = try allocator.alloc(Unsent, rows),
            .unsent_rows = try allocator.alloc(u32, rows),
            .unsent_listed = try .initEmpty(allocator, rows),
            .results = try allocator.create(Results),
            .taken = try allocator.create(Results),
            // As much light as the pages the blocks may bring in a tick hold, so blocks never outrun it.
            .stock = try .init(allocator, &blocks.pool, @min(rows * column_pages, blocks.loader.stock.pages.len)),
            .frames = try .init(allocator),
            .scratch = &(try system.Reserved([capacity][section_bytes]u8).places(allocator, 1))[0],
            .frame_stale = try .initEmpty(allocator, rows),
            .stirred = try .initEmpty(allocator, rows),
            .leaving = try allocator.alloc(Key, rows),
            .inputs = blocks.deps.inputs,
            .named = try allocator.alloc(Named, 2 * rows),
            .handover = try .init(allocator, &blocks.pool, Handover.slots(domains.simulation.sources.len, domains.simulation.maximum_radius), asks),
            .ticking = .{
                .simulated = try owner.deps.metrics.gauge(.{ .name = "simulation.columns", .description = "Columns the simulation reads, each to have its blocks and light in memory" }),
                .ticking = try owner.deps.metrics.gauge(.{ .name = "simulation.columns.ticking", .description = "Columns the simulation reads that have their blocks and light in memory" }),
                .short = try owner.deps.metrics.gauge(.{ .name = "simulation.columns.short_ticks", .description = "Ticks since every column the simulation reads had its blocks and light in memory" }),
            },
        };
        @memset(self.unsent, .{});
        @memset(self.pending_counts, 0);
        @memset(self.pending_steps, 0);
        @memset(self.edited, 0);
        @memset(self.asked, .{});
        for ([_]*Results{ self.results, self.taken }) |results| results.* = try .init(allocator, rows, self.stock.pages.len);
        // A column ticks once its light is here, as vanilla's are lit before they tick: dark light
        // read meanwhile would spawn monsters by day and stop crops.
        // Edits are heard before the store has them, so light handed for a frame is known stale before
        // the terrain thread can read the blocks it is stale for.
        assert(blocks.storing_hook == null);
        blocks.storing_hook = .{ .context = self, .began = began, .changes = beforeChanges, .direct = beforeDirect };
        // A tick loads at most every column starting and every answer on its way.
        blocks.deps.inputs.reserve(2 * rows);
        domains.waitForLight();
        return self;
    }

    /// The rules changed: no light means anything now.
    pub fn changeRules(self: *MemoryLight) void {
        self.light.patcher.registry = self.owner.deps.blocks.light;
        // Content checks its rules before it publishes them, and the number of states is fixed.
        self.solver.changeRegistry(self.owner.deps.blocks.light) catch unreachable;
        self.relight_count = 0;
        self.cursor = self.blocks.changes.now();
        {
            self.mutex.lockUncancelable(self.owner.deps.chunks.io);
            defer self.mutex.unlock(self.owner.deps.chunks.io);
            // Light of other rules is not sent even as trailing.
            for (self.handover.live()) |*entry| {
                entry.stale = true;
                entry.trails = false;
            }
        }
        self.frame_stale.setRangeValue(.{ .start = 0, .end = self.frame_stale.bit_length }, false);
        self.frame_stale_count = 0;
        self.clearStirred();
        var rows = self.domains.simulation.iterator(.readable);
        while (rows.next()) |change| {
            self.unsent[change.row] = .{};
            self.dropPending(change.row);
            self.light.unload(change.row);
            self.relighting.unset(change.row);
            self.want(change.row);
        }
    }

    /// Light as it is, by position, none where a column has none. What this tick changed is in it
    /// from its end on, as light lags in vanilla.
    pub fn sample(self: *MemoryLight, world: u32, shape: Shape, positions: []const chunks.Position, output: []?lighting_module.Sample) void {
        for (positions, output) |position, *level| {
            level.* = null;
            const row = self.domains.simulation.find(.{ .world = world, .x = position.x >> 4, .z = position.z >> 4 });
            if (row == none or !self.light.isLit(row)) {
                self.counters.misses += 1;
                continue;
            }
            self.counters.hits += 1;
            const section: usize = @intCast((position.y >> 4) - shape.minimum + 1);
            const cell = chunks.localIndex(position);
            level.* = .{ .block = self.light.level(row, .block, section, cell), .sky = self.light.level(row, .sky, section, cell) };
        }
    }

    /// A column's light where it lies, until the next patch. False where it has none.
    pub fn view(self: *const MemoryLight, key: Key, output: *Sections) bool {
        const row = self.rowOf(key) orelse return false;
        if (!self.light.isLit(row)) return false;
        self.light.view(row, output);
        return true;
    }

    fn rowOf(self: *const MemoryLight, key: Key) ?u32 {
        const row = self.domains.simulation.find(.{ .world = key.world, .x = key.x, .z = key.z });
        return if (row == none) null else row;
    }

    fn shapeOf(self: *const MemoryLight, world: u32) ?Shape {
        const dimension = (self.owner.deps.worlds.get(world) orelse return null).dimension;
        if (dimension.sectionCount() == 0 or dimension.sectionCount() + 2 > sections_max) return null;
        return .of(dimension);
    }

    /// Takes the light that came as the tick begins, after its blocks: it is of the blocks the tick
    /// begins with, as all light here is, so the tick's edits are patched over it with the rest and
    /// never put it off. A replayed tick loads the light its record names, waiting for what the
    /// terrain thread has not brought yet.
    fn began(context: *anyopaque) void {
        const self: *MemoryLight = @ptrCast(@alignCast(context));
        if (self.inputs.replaying()) {
            self.named_count = 0;
            while (self.inputs.take(.light)) |named| {
                self.named[self.named_count] = .{ .key = .{ .world = named.world, .x = named.x, .z = named.z }, .sequence = named.sequence, .version = named.version };
                self.named_count += 1;
            }
        }
        self.takeResults();
        if (!self.unread()) return;
        const since = self.inputs.waitStart();
        while (self.unread()) {
            _ = self.supply();
            _ = self.answerRequests();
            self.owner.deps.chunks.ready().set(self.owner.deps.chunks.io);
            self.inputs.wait(since) catch |err| std.debug.panic("a replayed tick's light never came: {t}", .{err});
            self.takeResults();
        }
    }

    /// As a tick ends: light comes in and goes with its columns, and the tick's edits are patched.
    pub fn finishTick(self: *MemoryLight) void {
        assert(self.home == null);
        {
            self.mutex.lockUncancelable(self.owner.deps.chunks.io);
            defer self.mutex.unlock(self.owner.deps.chunks.io);
            self.handed_any = self.handover.count != 0;
            // Pages light no longer holds are the blocks' again before they ask for more.
            self.handover.trim();
        }
        // What is asked of terrain is worked out from the store.
        self.blocks.write() catch |err| {
            self.blocks.failure = err;
        };
        // Columns going with edits still to patch, which the light of none around them is of.
        self.leaving_count = 0;
        for (self.domains.simulation.stopped(.readable)) |change| if (self.pending_counts[change.row] != 0) {
            self.leaving[self.leaving_count] = .{ .world = change.column.world, .x = change.column.x, .z = change.column.z };
            self.leaving_count += 1;
        };
        for (self.domains.simulation.stopped(.readable)) |change| {
            const key: Key = .{ .world = change.column.world, .x = change.column.x, .z = change.column.z };
            // Edits it had still to patch reach the columns around it, which stay: they are solved again.
            if (self.pending_counts[change.row] != 0) self.relightFromFrames(key);
            // Light patched and not sent yet goes with the column: whoever holds it is owed it from
            // frames. Light asked for whole is asked again, and declined.
            const unsent = self.unsent[change.row];
            self.unsent[change.row] = .{};
            if (unsent.sections[0] | unsent.sections[1] != 0) self.tellUnlit(key);
            self.stirred.unset(change.row);
            // Its frame is made again from the light it has, not solved from its blocks, as is one
            // an edit beside it may yet leave stale.
            if (self.frame_stale.isSet(change.row) or self.besideMemory(key)) self.hand(key, change.row, self.frame_stale.isSet(change.row));
            self.clearStale(change.row);
            self.light.unload(change.row);
            self.relighting.unset(change.row);
            self.dropPending(change.row);
            self.drop(change.row);
        }
        // Edits that reached the store not by way of memory are listed as written already, so writing
        // heard of none of them: they are taken now, after the columns that went handed their light,
        // which those near them leave stale.
        self.gather();
        // A world without light kept is never lit here, so its columns do not wait for it.
        for (self.domains.simulation.started(.readable)) |change| if (self.shapeOf(change.column.world) == null) {
            self.came(.{ .world = change.column.world, .x = change.column.x, .z = change.column.z }, change.row, 2, 0);
        };
        // Light is of blocks: it is asked for as they come, the nearest first as they do. A column
        // back before its frame was made takes the light it went with.
        for (self.blocks.came[0..self.blocks.came_count]) |row| {
            if (!self.domains.simulation.reachedRow(row, .readable) or !self.blocks.thereRow(row) or self.light.isLit(row)) continue;
            const column = self.domains.simulation.columnOf(row);
            if (!self.takeBack(.{ .world = column.world, .x = column.x, .z = column.z }, row)) self.want(row);
        }
        if (self.inputs.replaying()) for (self.named[0..self.named_count]) |named| {
            if (!named.loaded) std.debug.panic("a replayed tick's light never came: column {d},{d}", .{ named.key.x, named.key.z });
            self.domains.lightCame(named.row);
        };
        self.settle();
        // Light asked whole goes after this tick's patches, so no older patch follows it.
        self.answerLight();
        self.offer();
        // Asked for after this tick's edits are patched, so the light handed is of its blocks.
        const remade = self.remakeStale();
        const answered = self.answerRequests() or remade;
        // What was handed is made into frames on the terrain thread, and what was not into tiles.
        const handed = self.readyHanded();
        // All the tick changed is written: light read from here on is of it.
        _ = self.ended.fetchAdd(1, .release);
        if (self.supply() or handed or answered) self.owner.deps.chunks.ready().set(self.owner.deps.chunks.io);
        self.countTicking();
    }

    /// Columns that should tick against those that do, from counts kept as rows come, go and are
    /// lit. Columns short with nothing on its way to them wait for room, which is told once.
    fn countTicking(self: *MemoryLight) void {
        const simulated = self.domains.simulation.count();
        const ticking = self.light.lit;
        assert(ticking <= simulated);
        self.ticking.simulated.set(simulated);
        self.ticking.ticking.set(ticking);
        if (ticking == simulated) {
            self.ticking.short_ticks = 0;
            self.ticking.told = false;
        } else self.ticking.short_ticks += 1;
        self.ticking.short.set(self.ticking.short_ticks);
        const coming = self.blocks.coming() or self.coming;
        if (ticking == simulated or coming or self.ticking.told) return;
        self.ticking.told = true;
        std.log.warn("event=columns_not_ticking simulated={d} ticking={d} short_ticks={d} blocks_waiting={d} light_waiting={d} pool_free_pages={d}", .{ simulated, ticking, self.ticking.short_ticks, self.blocks.waiting, self.asked_count, self.blocks.pool.freeCount() });
    }

    /// A column back before its frame was made takes the light it went with, if nothing near it
    /// changed that light since. Its blocks are here. Answers whether it is lit.
    fn takeBack(self: *MemoryLight, key: Key, row: u32) bool {
        assert(self.blocks.thereRow(row) and !self.light.isLit(row));
        if (!self.handed_any) return false;
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        const handover = &self.handover;
        const at = handover.find(key, false) orelse return false;
        const entry = handover.entries[at];
        if (entry.stale or !std.meta.eql(self.shapeOf(key.world), entry.shape)) {
            handover.remove(at);
            return false;
        }
        // A replayed tick takes back only light its record names, as the tick it replays found room
        // for it beside what the blocks keep. Light not taken back is made into its frame if no frame
        // is of it, and the column's light is read from frames once there is room.
        if (if (self.inputs.replaying()) self.namedAt(key) == null else !self.room()) {
            if (entry.dirty) handover.makeReady(at) else handover.remove(at);
            return false;
        }
        var sections: Sections = .{};
        handover.view(at, &sections);
        // Read before it goes: nothing takes its sections while the mutex is held.
        defer handover.remove(at);
        self.light.load(row, entry.shape.count, entry.shape.skylight, &sections) catch return false;
        if (entry.dirty) self.markStale(row);
        self.came(key, row, 1, if (self.inputs.verify) version(entry.shape, &sections) else 0);
        self.counters.taken_back += 1;
        return true;
    }

    /// A column's light is loaded: live it is there at once and recorded, replayed it is checked
    /// against the record and is there once the tick has all the record names, in its order.
    fn came(self: *MemoryLight, key: Key, row: u32, sequence: u64, hashed: u64) void {
        if (!self.inputs.replaying()) {
            self.inputs.note(.{ .kind = .light, .world = key.world, .x = key.x, .z = key.z, .sequence = sequence, .version = hashed });
            self.domains.lightCame(row);
            return;
        }
        const at = self.namedAt(key) orelse std.debug.panic("a replayed tick loaded light its record does not name", .{});
        const named = &self.named[at];
        // Light the terrain thread solved and light taken back are the same light.
        if ((sequence == 2) != (named.sequence == 2) or (hashed != 0 and named.version != 0 and hashed != named.version)) std.debug.panic("a replayed tick loaded other light than its record names", .{});
        named.row = row;
        named.loaded = true;
    }

    /// Where a replayed tick's record names a column whose light is not loaded yet.
    fn namedAt(self: *const MemoryLight, key: Key) ?usize {
        for (self.named[0..self.named_count], 0..) |named, at| {
            if (!named.loaded and std.meta.eql(named.key, key)) return at;
        }
        return null;
    }

    /// Whether a replayed tick's record names light the terrain thread reads and has not brought.
    fn unread(self: *const MemoryLight) bool {
        if (!self.inputs.replaying()) return false;
        for (self.named[0..self.named_count]) |named| if (!named.loaded and named.sequence == 0) return true;
        return false;
    }

    /// A column's light hashed, however its sections are kept.
    fn version(shape: Shape, sections: *const Sections) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (0..2) |layer| for (0..shape.sections()) |section| switch (sections.light[layer][section]) {
            .uniform => |level| {
                const bytes: [section_bytes]u8 = @splat(@as(u8, level) * 17);
                hasher.update(&bytes);
            },
            .dense => |bytes| hasher.update(bytes),
        };
        return hasher.final();
    }

    /// Whether a column beside this one is in memory, where an edit may change its blocks.
    fn besideMemory(self: *const MemoryLight, key: Key) bool {
        for (0..9) |index| {
            if (index == 4) continue;
            const near = key.neighbour(index) orelse continue;
            if (self.domains.simulation.reached(.{ .world = near.world, .x = near.x, .z = near.z }, .readable)) return true;
        }
        return false;
    }

    /// Readies the light handed for columns no column around is in memory any more. What no edit
    /// left stale goes, as the frame kept is of its blocks. Answers whether any waits for the
    /// terrain thread.
    fn readyHanded(self: *MemoryLight) bool {
        if (!self.handed_any) return false;
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        var waits = false;
        var at: usize = 0;
        while (at < self.handover.count) {
            const entry = &self.handover.entries[at];
            if (entry.ready) {
                waits = true;
            } else if (!self.besideMemory(entry.key)) {
                if (!entry.dirty) {
                    self.handover.remove(at);
                    continue;
                }
                self.handover.makeReady(at);
                waits = true;
            }
            at += 1;
        }
        return waits;
    }

    /// Asks for a column's light, once its blocks are here, in place of what was asked before. Not
    /// under `mutex`.
    fn want(self: *MemoryLight, row: u32) void {
        if (!self.blocks.thereRow(row)) return;
        const column = self.domains.simulation.columnOf(row);
        const shape = self.shapeOf(column.world) orelse return;
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        self.asked_count += @intFromBool(self.asked[row].stamp == 0);
        self.asked[row] = .{ .stamp = self.nextStamp(), .key = .{ .world = column.world, .x = column.x, .z = column.z }, .shape = shape, .distance = self.blocks.distanceOf(row) };
        self.enqueue(row);
    }

    /// A column's light is asked for no more: what comes of it is for nobody. Not under `mutex`.
    fn drop(self: *MemoryLight, row: u32) void {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        self.asked_count -= @intFromBool(self.asked[row].stamp != 0);
        self.asked[row].stamp = 0;
    }

    /// Under `mutex`.
    fn enqueue(self: *MemoryLight, row: u32) void {
        if (self.queued.isSet(row)) return;
        self.queued.set(row);
        self.queue[(self.queue_head + self.queue_count) % self.queue.len] = row;
        self.queue_count += 1;
    }

    /// Under `mutex`. Whether what was taken is still what its row asks for.
    fn current(self: *const MemoryLight, op: Op) bool {
        return self.asked[op.row].stamp == op.ask.stamp;
    }

    fn nextStamp(self: *MemoryLight) u64 {
        self.stamps += 1;
        return self.stamps;
    }

    /// Memory for the light of one more column at its densest, beside what the blocks keep to ask for
    /// their next column: light is of blocks, so they come first, and light never holds the room they
    /// need. What patches make dense comes from what the tick sets.
    fn room(self: *const MemoryLight) bool {
        return self.blocks.pool.freeCount() > self.blocks.keptPages() + column_pages;
    }

    /// Hands the terrain thread pages for the light asked for, as many as the pool has room for beside
    /// what the blocks keep, and takes back what it needs no more. Answers whether it has any to read.
    fn supply(self: *MemoryLight) bool {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        const pool = &self.blocks.pool;
        const room_for = (self.stock.count + pool.freeCount()) -| (self.blocks.keptPages() + 1);
        // What is being read keeps the pages it was begun with.
        const held = @min(self.stock.count, self.working_count * column_pages);
        self.stock.refill(pool, @max(held, @min(self.asked_count * column_pages, room_for, self.stock.pages.len)));
        self.coming = self.asked_count != 0 and self.results.count + self.working_count + self.stock.count / column_pages != 0;
        self.blocks.unlit = self.asked_count;
        self.idle = self.asked_count == 0 and self.pending.len == 0 and self.unsent_count == 0 and self.relight_count == 0;
        return self.readable() != 0;
    }

    /// Under `mutex`. Columns the terrain thread can read light for now.
    pub fn readable(self: *const MemoryLight) usize {
        return @min(self.queue_count, self.stock.count / column_pages, self.results.entries.len - self.results.count, read_batch);
    }

    /// Nothing is asked for, on its way, waiting to be patched or made into a frame. Light that waits
    /// for the columns beside it to go is not work. Any thread.
    pub fn isIdle(self: *MemoryLight) bool {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        for (self.handover.live()) |entry| if (entry.ready) return false;
        return self.idle and self.working_count == 0 and self.results.count == 0;
    }

    fn takeResults(self: *MemoryLight) void {
        {
            self.mutex.lockUncancelable(self.owner.deps.chunks.io);
            defer self.mutex.unlock(self.owner.deps.chunks.io);
            if (self.results.count == 0) return;
            std.mem.swap(*Results, &self.results, &self.taken);
        }
        defer self.taken.count = 0;
        const entries = self.taken.entries[0..self.taken.count];
        for (entries) |*entry| {
            const row = entry.op.row;
            // Asked for again since, or gone.
            if (!self.current(entry.op) or self.rowOf(entry.op.ask.key) != row) continue;
            self.drop(row);
            if (self.light.isLit(row) and !self.relighting.isSet(row)) continue;
            entry.kept = self.fits(entry);
            if (!entry.kept) self.want(row);
        }
        const adopted = self.light.adopt(&self.taken.sections) catch {
            // No page is left even to say whose they are: all of it is asked for again.
            for (entries) |*entry| if (entry.kept) self.want(entry.op.row);
            self.taken.sections.discard(&self.blocks.pool);
            return;
        };
        for (entries) |*entry| if (entry.kept) {
            const row = entry.op.row;
            const ask = entry.op.ask;
            self.light.bring(row, ask.shape.count, ask.shape.skylight, &entry.light, &adopted);
            var sections: Sections = .{};
            if (self.inputs.verify) self.light.view(row, &sections);
            self.came(ask.key, row, 0, if (self.inputs.verify) version(ask.shape, &sections) else 0);
        };
        // Once every other is held, as one that goes gives its place to the last held.
        for (entries) |*entry| if (!entry.kept) self.light.refuse(&entry.light, &adopted);
    }

    /// Whether light read for a column is that of its blocks now. The light kept while it was solved
    /// again gives way.
    fn fits(self: *MemoryLight, entry: *const Result) bool {
        const row = entry.op.row;
        const ask = entry.op.ask;
        // A replayed tick loads only light its record names. The rest is asked for again.
        if (self.inputs.replaying() and self.namedAt(ask.key) == null) return false;
        // Light an edit near it was heard after, or one put off from a tick before waits to be
        // patched near, is not of the same blocks as the light around it.
        if (self.editNear(ask.key, entry.ended)) return false;
        // Light is of blocks: none is kept for a column whose blocks are not here.
        if (!self.blocks.thereRow(row)) return false;
        if (self.relighting.isSet(row)) {
            self.light.unload(row);
            self.relighting.unset(row);
        }
        return true;
    }

    /// Whether a column of the nine around one has a light-changing edit not patched yet, or had one
    /// after this many ticks ended.
    fn editNear(self: *const MemoryLight, key: Key, ended: u64) bool {
        for (0..9) |index| {
            const row = self.rowOf(key.neighbour(index) orelse continue) orelse continue;
            if (self.pending_counts[row] != 0 or self.edited[row] > ended) return true;
        }
        return false;
    }

    /// Patches the edits since the last time, a column's together, the oldest first, then solves
    /// again the light no patch could follow, as far as a tick's share goes.
    fn settle(self: *MemoryLight) void {
        self.gather();
        const start = self.counters.steps;
        // What waited from the last tick first, so patches never starve it.
        self.solveRelights(start);
        self.patchPending(start);
        self.solveRelights(start);
    }

    fn patchPending(self: *MemoryLight, start: u64) void {
        for (0..self.pending_row_count) |_| {
            if (self.counters.steps - start >= self.patch_steps) {
                self.counters.deferred += 1;
                return;
            }
            const row = self.pending_rows[self.pending_head];
            switch (if (self.pending_counts[row] == 0) Settled.done else self.settleColumn(row, start)) {
                // It goes on next tick where it is.
                .spent => {
                    self.counters.deferred += 1;
                    return;
                },
                .done, .waits => |outcome| {
                    self.pending_head = (self.pending_head + 1) % self.pending_rows.len;
                    self.pending_row_count -= 1;
                    self.pending_listed.unset(row);
                    if (outcome == .waits) self.queueRow(row);
                },
            }
        }
    }

    fn addUnsent(self: *MemoryLight, row: u32, sections: [2]u32, beside: [4]u32) void {
        const unsent = &self.unsent[row];
        for (&unsent.sections, sections) |*held, more| held.* |= more;
        for (&unsent.beside, beside) |*held, more| held.* |= more;
        if (self.unsent_listed.isSet(row)) return;
        self.unsent_listed.set(row);
        // Every row is listed at most once, and there are no more rows.
        assert(self.unsent_count < self.unsent_rows.len);
        self.unsent_rows[(self.unsent_head + self.unsent_count) % self.unsent_rows.len] = row;
        self.unsent_count += 1;
    }

    /// Offers the sink each column's changed light, oldest first, until one is not taken.
    fn offer(self: *MemoryLight) void {
        while (self.unsent_count > 0) {
            const row = self.unsent_rows[self.unsent_head];
            const unsent = self.unsent[row];
            if (unsent.sections[0] | unsent.sections[1] != 0 or unsent.whole) {
                const sink = self.sink orelse break;
                const column = self.domains.simulation.columnOf(row);
                if (!sink.patched(sink.context, column.world, column.x, column.z, unsent.sections, unsent.beside, unsent.whole)) {
                    self.counters.waited += 1;
                    return;
                }
                self.unsent[row] = .{};
            }
            self.unsent_listed.unset(row);
            self.unsent_head = (self.unsent_head + 1) % self.unsent_rows.len;
            self.unsent_count -= 1;
        }
    }

    fn queueRow(self: *MemoryLight, row: u32) void {
        if (self.pending_listed.isSet(row)) return;
        self.pending_listed.set(row);
        self.pending_rows[(self.pending_head + self.pending_row_count) % self.pending_rows.len] = row;
        self.pending_row_count += 1;
    }

    fn rowKey(row: u32) u64 {
        return @as(u64, row) << 20;
    }

    fn addPending(self: *MemoryLight, row: u32, section: u8, local: u12) !void {
        if (!try self.pending.add(rowKey(row) | @as(u64, section) << 12 | local, {})) return;
        self.pending_counts[row] += 1;
        self.edited[row] = self.ended.load(.monotonic) + 1;
        self.queueRow(row);
    }

    /// A column's edits are of no use: it left, or its light comes whole from the blocks as they are.
    fn dropPending(self: *MemoryLight, row: u32) void {
        var entries: [64]PendingEntry = undefined;
        while (self.pending_counts[row] > 0) self.donePending(row, entries[0..self.pending.gather(rowKey(row), rowKey(row + 1), &entries)]);
    }

    fn donePending(self: *MemoryLight, row: u32, entries: []const PendingEntry) void {
        assert(entries.len > 0);
        for (entries) |entry| _ = self.pending.remove(entry.key).?;
        self.pending_counts[row] -= @intCast(entries.len);
        if (self.pending_counts[row] == 0) self.pending_steps[row] = 0;
    }

    /// Whether patching a column's edits has visited as many cells as a solve, which visits both layers
    /// of every section. What is left is solved then:
    /// no batch begins after, so what is done in vain is a solve's worth and what one batch may visit.
    fn solveIsDue(self: *const MemoryLight, row: u32, shape: Shape) bool {
        return self.pending_steps[row] >= 2 * shape.sections() * 4096;
    }

    /// Takes what changed since, as far as it changes light. Any change leaves the frames of the
    /// columns around it stale, and one that changes light the light handed for them.
    fn gather(self: *MemoryLight) void {
        const registry = &self.owner.deps.blocks.light;
        var last: ?Key = null;
        while (true) {
            const changes = self.blocks.changes.next(&self.cursor);
            if (changes.len == 0) return;
            for (changes) |change| {
                const key: Key = .{ .world = change.world, .x = change.x >> 4, .z = change.z >> 4 };
                if (last == null or !std.meta.eql(last.?, key)) {
                    last = key;
                    self.staleFrames(key);
                }
                if (change.old < registry.states.len and change.new < registry.states.len and registry.alike(change.old, change.new)) continue;
                if (self.handed_any) self.staleHanded(key);
                self.stir(key);
                const shape = self.shapeOf(key.world) orelse continue;
                const section = (@as(i32, change.y) >> 4) - shape.minimum;
                if (section < 0 or section >= shape.count) continue;
                // Nothing of it is in memory, or a state the rules do not know, which lights nothing a
                // patch could say.
                const known = change.old < registry.states.len and change.new < registry.states.len;
                const row = self.rowOf(key);
                if (known and row != null) if (self.addPending(row.?, @intCast(section), chunks.localIndex(change.position()))) |_| continue else |_| {};
                self.relightFromFrames(key);
            }
        }
    }

    /// Patches a column's edits. They wait if there is no memory for what they would light, and what is
    /// left does once the tick's share is spent.
    fn settleColumn(self: *MemoryLight, row: u32, start: u64) Settled {
        const column = self.domains.simulation.columnOf(row);
        const key: Key = .{ .world = column.world, .x = column.x, .z = column.z };
        const shape = self.shapeOf(key.world).?;
        // No patch starts from no light, or from light kept while it is solved again, which is not
        // of the blocks: what of the columns around it has some has it no more.
        if (!self.light.isLit(row) or self.relighting.isSet(row)) {
            self.relight(key);
            return .done;
        }
        var rows: [9]?u32 = undefined;
        var blocks: [9]world_light.Blocks = @splat(@splat(null));
        const count = self.light.counts[row];
        for (&rows, &blocks, 0..) |*held, *cells, index| {
            held.* = if (key.neighbour(index)) |at| self.rowOf(at) else null;
            // A patch walks only light that is of the blocks: one that would reach light kept while
            // it is solved again is out of reach and relights, as one reaching no light does.
            if (held.*) |at| if (self.relighting.isSet(at)) {
                held.* = null;
            };
            const at = held.* orelse continue;
            if (!self.blocks.thereRow(at)) continue;
            for (cells[0..count], 0..) |*section, offset| section.* = self.blocks.view(.{ .row = at, .section = @intCast(offset) }).blocks;
        }
        var entries: [patch_edits]PendingEntry = undefined;
        while (self.pending_counts[row] > 0) {
            if (self.counters.steps - start >= self.patch_steps) return .spent;
            if (self.solveIsDue(row, shape)) {
                self.relight(key);
                return .done;
            }
            const edits = self.pending.gather(rowKey(row), rowKey(row + 1), &entries);
            for (self.cells[0..edits], entries[0..edits]) |*cell, entry| cell.* = .{ .section = @truncate(entry.key >> 12 & 0xff), .local = @truncate(entry.key) };
            const outcome = self.light.settle(rows, &blocks, self.cells[0..edits]);
            const steps = self.light.patcher.work.visited + self.light.patcher.work.removed;
            self.counters.steps += steps;
            self.pending_steps[row] += steps;
            switch (outcome) {
                .patched => |changes| {
                    self.donePending(row, entries[0..edits]);
                    self.counters.patched += 1;
                    for (rows, 0..) |held, around| {
                        const sections: [2]u32 = .{ changes.sections[0][around], changes.sections[1][around] };
                        if (sections[0] | sections[1] == 0) continue;
                        // What the patch changed beside it. It changed nothing past the nine.
                        var beside: [4]u32 = @splat(0);
                        for (&beside, 0..) |*side, direction| {
                            const index = Unsent.besideIndex(around, direction) orelse continue;
                            side.* = changes.column(index);
                        }
                        // Light changes only where there is light.
                        self.addUnsent(held.?, sections, beside);
                    }
                },
                // Patched again whole when there is, which changes nothing of what was.
                .no_memory => return .waits,
                .out_of_reach => {
                    self.relight(key);
                    return .done;
                },
            }
        }
        return .done;
    }

    /// The light of the nine columns around an edit no patch could follow goes, and comes solved. What is
    /// on its way there may be of the blocks before, and is asked for again.
    fn relightFromFrames(self: *MemoryLight, key: Key) void {
        self.counters.relit += 1;
        for (0..9) |index| {
            const row = self.rowOf(key.neighbour(index) orelse continue) orelse continue;
            // What it had stays until the solve comes, if it had any. Whoever holds it is owed
            // its light from frames, so what patches changed of it is not sent.
            if (self.light.isLit(row)) self.relighting.set(row);
            self.unsent[row] = .{};
            // What its edits reach is all solved from the blocks as they are now. Those of the columns
            // around it reach further.
            if (index == 4) self.dropPending(row);
            self.want(row);
        }
        self.tellUnlit(key);
    }

    /// The light of the nine columns around an edit no patch could follow is solved again on the
    /// tick, once the patches are done. Until then it is kept as it was, and no patch walks it, as
    /// it is not of the blocks.
    fn relight(self: *MemoryLight, key: Key) void {
        for (0..9) |index| {
            const row = self.rowOf(key.neighbour(index) orelse continue) orelse continue;
            if (self.light.isLit(row)) self.relighting.set(row);
        }
        for (self.relights[0..self.relight_count]) |queued| if (std.meta.eql(queued, key)) return;
        // A column is queued once, and only one with a row is: there are no more of them.
        assert(self.relight_count < self.relights.len);
        self.relights[self.relight_count] = key;
        self.relight_count += 1;
    }

    /// Solves the relights queued, the oldest first, as far as the tick's share goes. What is left
    /// waits for the next tick, its light kept as it was, as light lags in vanilla.
    fn solveRelights(self: *MemoryLight, start: u64) void {
        var done: usize = 0;
        while (done < self.relight_count) : (done += 1) {
            if (self.counters.steps - start >= self.patch_steps) {
                self.counters.deferred += 1;
                break;
            }
            self.solveAround(self.relights[done]);
        }
        std.mem.copyForwards(Key, self.relights[0 .. self.relight_count - done], self.relights[done..self.relight_count]);
        self.relight_count -= done;
    }

    /// Columns from `minimum` to `maximum`, both included.
    const Area = struct {
        minimum: @Vector(2, i32),
        maximum: @Vector(2, i32),

        fn around(key: Key) Area {
            return .{ .minimum = .{ key.x - 1, key.z - 1 }, .maximum = .{ key.x + 1, key.z + 1 } };
        }

        fn grown(self: Area, by: Area) Area {
            return .{ .minimum = @min(self.minimum, by.minimum), .maximum = @max(self.maximum, by.maximum) };
        }

        fn contains(self: Area, x: i32, z: i32) bool {
            return x >= self.minimum[0] and x <= self.maximum[0] and z >= self.minimum[1] and z <= self.maximum[1];
        }

        fn span(self: Area) i32 {
            return @max(self.maximum[0] - self.minimum[0], self.maximum[1] - self.minimum[1]) + 1;
        }
    };

    /// Solves again the light of the columns around an edit no patch could follow, from the blocks
    /// in memory as they are, and with it every edit waiting near them: the area it lights grows by
    /// the nine around each column beside or in it that has edits to patch, until none is left
    /// beside it, so no edit's patch would cross its border onto light of other blocks. Light reaches
    /// no further than the columns beside its own, so the area is exact when the window holds it and
    /// one column beyond. Without the blocks of all of them, or room, it is solved from frames.
    fn solveAround(self: *MemoryLight, key: Key) void {
        const shape = self.shapeOf(key.world) orelse return self.relightFromFrames(key);
        var area: Area = .around(key);
        grow: while (area.span() <= relight_span) {
            var z = area.minimum[1] - 1;
            while (z <= area.maximum[1] + 1) : (z += 1) {
                var x = area.minimum[0] - 1;
                while (x <= area.maximum[0] + 1) : (x += 1) {
                    const near: Key = .{ .world = key.world, .x = x, .z = z };
                    const row = self.rowOf(near) orelse continue;
                    if (self.pending_counts[row] == 0) continue;
                    const nine: Area = .around(near);
                    if (area.contains(nine.minimum[0], nine.minimum[1]) and area.contains(nine.maximum[0], nine.maximum[1])) continue;
                    area = area.grown(nine);
                    continue :grow;
                }
            }
            break;
        } else {
            self.counters.wide += 1;
            return self.relightFromFrames(key);
        }
        // The blocks of every column it lights and those beside them are here.
        const window: Area = .{ .minimum = area.minimum - @as(@Vector(2, i32), @splat(1)), .maximum = area.maximum + @as(@Vector(2, i32), @splat(1)) };
        var columns: usize = 0;
        {
            var z = window.minimum[1];
            while (z <= window.maximum[1]) : (z += 1) {
                var x = window.minimum[0];
                while (x <= window.maximum[0]) : (x += 1) {
                    const row = self.rowOf(.{ .world = key.world, .x = x, .z = z });
                    if (row == null or !self.blocks.thereRow(row.?)) {
                        self.counters.unheld += 1;
                        return self.relightFromFrames(key);
                    }
                    columns += @intFromBool(area.contains(x, z));
                }
            }
        }
        // Room for the light of every column it lights at its densest, beside what the blocks keep.
        if (self.blocks.pool.freeCount() <= self.blocks.keptPages() + columns * column_pages) {
            self.counters.roomless += 1;
            return self.relightFromFrames(key);
        }
        self.solveWindow(key.world, window, shape);
        self.counters.solved += 1;
        // A solve visits both layers of every section of every column it lights.
        self.counters.steps += columns * 2 * shape.sections() * 4096;
        var z = area.minimum[1];
        while (z <= area.maximum[1]) : (z += 1) {
            var x = area.minimum[0];
            while (x <= area.maximum[0]) : (x += 1) {
                const at: Key = .{ .world = key.world, .x = x, .z = z };
                self.loadSolved(self.rowOf(at).?, .{ @intCast(x - window.minimum[0]), @intCast(z - window.minimum[1]) }, shape);
            }
        }
        // What the solve changed beside each column it changed, with what changed there before and
        // waits. It changed nothing past the area.
        z = area.minimum[1];
        while (z <= area.maximum[1]) : (z += 1) {
            var x = area.minimum[0];
            while (x <= area.maximum[0]) : (x += 1) {
                const unsent = &self.unsent[self.rowOf(.{ .world = key.world, .x = x, .z = z }).?];
                if (unsent.sections[0] | unsent.sections[1] == 0) continue;
                for (&unsent.beside, Unsent.offsets) |*side, offset| {
                    if (!area.contains(x + offset[0], z + offset[1])) continue;
                    const beside = self.unsent[self.rowOf(.{ .world = key.world, .x = x + offset[0], .z = z + offset[1] }).?].sections;
                    side.* |= beside[0] | beside[1];
                }
            }
        }
    }

    /// Lights the window from the blocks in memory, laid out as the terrain thread's tile solver
    /// lays out a tile's: columns beyond `window` are air, which reaches none it lights.
    fn solveWindow(self: *MemoryLight, world: u32, window: Area, shape: Shape) void {
        @memset(&self.solver_uniforms, 0);
        var z = window.minimum[1];
        while (z <= window.maximum[1]) : (z += 1) {
            var x = window.minimum[0];
            while (x <= window.maximum[0]) : (x += 1) {
                const row = self.rowOf(.{ .world = world, .x = x, .z = z }).?;
                const across: usize = @intCast(x - window.minimum[0]);
                const down: usize = @intCast(z - window.minimum[1]);
                for (0..shape.count) |section| {
                    const cells = self.blocks.view(.{ .row = row, .section = @intCast(section) });
                    const at = (down * window_columns + across) * window_sections + section;
                    if (cells.uniform()) |state| {
                        self.solver_uniforms[at] = state;
                        continue;
                    }
                    self.solver_uniforms[at] = null;
                    for (0..256) |index| {
                        const level = section * 16 + index / 16;
                        const line = down * 16 + index % 16;
                        self.solver_states[(level * window_side + line) * window_side + across * 16 ..][0..16].* = cells.row(@intCast(index));
                    }
                }
            }
        }
        const input: lighting.Blocks.Ring = .{ .states = self.solver_states, .sections = .{ .uniforms = &self.solver_uniforms, .first = 1, .count = shape.count, .stride = window_sections } };
        // The window is the engine's size and its states the rules know, as every block in memory is.
        self.solver.load(.{ .ring = input }) catch unreachable;
        self.solver.relight(shape.skylight);
    }

    /// Takes a column's light from the solved window in place of what it had. Whoever holds it is
    /// sent what changed, and its edits are in it.
    fn loadSolved(self: *MemoryLight, row: u32, place: [2]usize, shape: Shape) void {
        var sections: Sections = .{};
        var used: usize = 0;
        inline for (.{ lighting.Layer.block, lighting.Layer.sky }, 0..) |layer, index| for (0..shape.sections()) |section| {
            const at: [3]usize = .{ place[0], section, place[1] };
            sections.light[index][section] = if (self.solver.sectionUniform(layer, at)) |level| .{ .uniform = level } else dense: {
                self.solver.packSection(layer, at, &self.scratch[used]);
                used += 1;
                break :dense .{ .dense = &self.scratch[used - 1] };
            };
        };
        const held = self.light.isLit(row);
        var changed: [2]u32 = .{ 0, 0 };
        if (held) {
            var before: Sections = .{};
            self.light.view(row, &before);
            for (0..2) |layer| for (0..shape.sections()) |section| {
                if (!sameLight(before.light[layer][section], sections.light[layer][section])) changed[layer] |= @as(u32, 1) << @intCast(section);
            };
        }
        self.light.unload(row);
        // Room for it was found before the solve, and nothing took any since.
        self.light.load(row, shape.count, shape.skylight, &sections) catch unreachable;
        self.relighting.unset(row);
        // Light on its way for it is of other blocks.
        self.drop(row);
        self.markStale(row);
        self.dropPending(row);
        if (changed[0] | changed[1] != 0) self.addUnsent(row, changed, @splat(0));
        if (!held) self.domains.lightCame(row);
    }

    fn sameLight(a: lighting.patch.Light, b: lighting.patch.Light) bool {
        return switch (a) {
            .uniform => |level| switch (b) {
                .uniform => |other| level == other,
                .dense => |bytes| std.mem.allEqual(u8, bytes, @as(u8, level) * 17),
            },
            .dense => |bytes| switch (b) {
                .uniform => |other| std.mem.allEqual(u8, bytes, @as(u8, other) * 17),
                .dense => |others| std.mem.eql(u8, bytes, others),
            },
        };
    }

    fn beforeChanges(context: *anyopaque) void {
        const self: *MemoryLight = @ptrCast(@alignCast(context));
        self.gather();
    }

    fn beforeDirect(context: *anyopaque, world: u32, position: chunks.Position) void {
        const self: *MemoryLight = @ptrCast(@alignCast(context));
        const key: Key = .{ .world = world, .x = position.x >> 4, .z = position.z >> 4 };
        self.staleFrames(key);
        if (self.handed_any) self.staleHanded(key);
        self.stir(key);
    }

    /// The frames of the columns around an edit are of other blocks.
    fn staleFrames(self: *MemoryLight, key: Key) void {
        for (0..9) |index| if (self.rowOf(key.neighbour(index) orelse continue)) |row| self.markStale(row);
        if (!self.handed_any) return;
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        for (self.handover.live()) |*entry| {
            if (entry.key.near(key)) entry.dirty = true;
        }
    }

    /// Hands the light of a column leaving memory to the terrain thread, for the frame its edits
    /// left stale or those beside it may yet. Only light of its blocks as they are goes: none of its
    /// own is being solved again and no edit around it waits to be patched. Without room it is not
    /// handed, and its tile is solved from blocks when it is next needed.
    fn hand(self: *MemoryLight, key: Key, row: u32, dirty: bool) void {
        const shape = self.handable(key, row) orelse return;
        for (self.leaving[0..self.leaving_count]) |leaving| if (leaving.near(key)) return;
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        // Light it took back when it came is never left behind: it was taken with the column.
        assert(self.handover.find(key, false) == null);
        _ = self.store(key, row, shape, .{ .reason = .leaving, .dirty = dirty });
    }

    /// The shape of a column's light if it is the light of its blocks as they are: none of its own is
    /// being solved again and no edit around it waits to be patched.
    fn handable(self: *const MemoryLight, key: Key, row: u32) ?Shape {
        if (!self.light.isLit(row) or self.relighting.isSet(row)) return null;
        for (0..9) |index| {
            const near = self.rowOf(key.neighbour(index) orelse continue) orelse continue;
            if (self.pending_counts[near] != 0) return null;
        }
        return self.shapeOf(key.world);
    }

    /// Copies a row's light into the handover. Light whose frame an edit left stale takes the room of
    /// light handed only in case one beside it might. Under `mutex`. Answers whether there was room.
    fn store(self: *MemoryLight, key: Key, row: u32, shape: Shape, flags: struct { reason: Handed.Reason, dirty: bool, ready: bool = false, trails: bool = false, stale: bool = false, asked: bool = false }) bool {
        var sections: Sections = .{};
        self.light.view(row, &sections);
        const entry: Handed = .{ .key = key, .shape = shape, .stamp = self.nextStamp(), .reason = flags.reason, .stale = flags.stale, .dirty = flags.dirty, .ready = flags.ready, .trails = flags.trails, .asked = flags.asked };
        defer self.counters.evicted = self.handover.evicted;
        self.handover.put(entry, &sections, self.handoverPages(), flags.dirty) catch |full| {
            self.counters.unhanded += 1;
            if (flags.dirty) switch (full) {
                error.HandoverSlotsFull => self.counters.slots_full += 1,
                error.HandoverMemoryFull => self.counters.memory_full += 1,
            };
            return false;
        };
        self.handed_any = true;
        self.counters.handed += 1;
        return true;
    }

    /// Pages of the blocks' pool the handover may take more of. What the blocks keep to ask for their
    /// next column stays free, and room for the light of a delivery's columns and one more at its
    /// densest, so `room` holds whatever the handover takes.
    fn handoverPages(self: *const MemoryLight) usize {
        return self.blocks.pool.freeCount() -| (self.blocks.keptPages() + (asks + 1) * column_pages + 1);
    }

    /// As the server stops, before its stop's commit: the light of every column here whose frame an
    /// edit left stale is handed for its frame, as a column's is when it leaves, so a start after it
    /// reads frames of its blocks and solves none. Edits are patched first, whatever they cost, as
    /// no tick waits. Light an edit it waits on would change is not of its blocks and is not handed:
    /// its tile is solved when next needed. As many at a time as the handover has room for. Answers
    /// whether any waits for the terrain thread, and is called again once none does, until it
    /// answers false. Simulation thread, after the last tick.
    pub fn leave(self: *MemoryLight, home: *Bell) bool {
        if (self.blocks.pool.source) |source| source.onItsThread();
        if (self.home == null) {
            const steps = self.patch_steps;
            self.patch_steps = std.math.maxInt(u64);
            self.settle();
            self.patch_steps = steps;
        }
        const io = self.owner.deps.chunks.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.home = home;
        const handover = &self.handover;
        handover.trim();
        // Light handed as its column went waits for the columns beside it, which all go now.
        var at: usize = 0;
        while (at < handover.count) {
            const entry = &handover.entries[at];
            if (!entry.ready) {
                if (!entry.dirty or entry.stale) {
                    handover.remove(at);
                    continue;
                }
                handover.makeReady(at);
            }
            at += 1;
        }
        var rows = self.domains.simulation.iterator(.readable);
        while (rows.next()) |change| {
            if (!self.frame_stale.isSet(change.row)) continue;
            const key: Key = .{ .world = change.column.world, .x = change.column.x, .z = change.column.z };
            const shape = self.handable(key, change.row) orelse {
                self.clearStale(change.row);
                continue;
            };
            // Without room it waits for the light handed to be made into frames, and with none
            // handed its tile is solved when next needed.
            if (!self.store(key, change.row, shape, .{ .reason = .stopping, .dirty = true, .ready = true })) break;
            self.clearStale(change.row);
        }
        const waits = handover.count != 0;
        if (waits) self.owner.deps.chunks.ready().set(io);
        return waits;
    }

    /// Any thread. Whether the light handed as the server stops is all made into frames.
    pub fn handedOut(self: *MemoryLight) bool {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        return self.handover.count == 0;
    }

    /// Terrain thread. Whether a column's frame is on its way: asked for and not answered yet, or
    /// its light handed and the frame not made yet.
    pub fn awaited(self: *MemoryLight, key: Key) bool {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        for (self.requests[0..self.request_count]) |request| {
            if (request.answer == .asked and std.meta.eql(request.key, key)) return true;
        }
        if (!self.handed_any) return false;
        return self.handover.find(key, true) != null;
    }

    /// Terrain thread. Every column `awaited` answers yes for now, sorted, at most
    /// `awaitedCapacity` of them.
    pub fn awaitedKeys(self: *MemoryLight, out: []Key) []Key {
        assert(out.len >= self.awaitedCapacity());
        var count: usize = 0;
        {
            self.mutex.lockUncancelable(self.owner.deps.chunks.io);
            defer self.mutex.unlock(self.owner.deps.chunks.io);
            for (self.requests[0..self.request_count]) |request| {
                if (request.answer != .asked) continue;
                out[count] = request.key;
                count += 1;
            }
            if (self.handed_any) for (self.handover.live()) |entry| {
                if (!entry.ready) continue;
                out[count] = entry.key;
                count += 1;
            };
        }
        std.mem.sortUnstable(Key, out[0..count], {}, Key.lessThan);
        return out[0..count];
    }

    pub fn awaitedCapacity(self: *const MemoryLight) usize {
        return self.requests.len + self.handover.entries.len;
    }

    /// Terrain thread. A read found no frame kept for this column. Answers whether its frame comes
    /// from light in memory, readied at the end of the tick, or its tile is to be solved.
    pub fn askFrame(self: *MemoryLight, key: Key) Coming {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        if (self.handover.find(key, true) != null) return .coming;
        for (self.requests[0..self.request_count], 0..) |request, at| {
            if (!std.meta.eql(request.key, key)) continue;
            if (request.answer == .asked) return .coming;
            self.request_count -= 1;
            self.requests[at] = self.requests[self.request_count];
            return if (request.answer == .handed) .coming else .solve;
        }
        // With every request taken it is asked again at the next read: the tick answers each of
        // them as it ends, so a column here is never solved for want of a request.
        if (self.request_count == self.requests.len) return .coming;
        self.requests[self.request_count] = .{ .key = key };
        self.request_count += 1;
        return .coming;
    }

    /// Hands the light of the columns asked for that memory has, as it is now, for frames made at
    /// once. A column whose light is on its way stays asked until it comes. What was answered a tick
    /// ago and not taken goes.
    fn answerRequests(self: *MemoryLight) bool {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        var kept: usize = 0;
        var answered = false;
        for (self.requests[0..self.request_count]) |request| {
            if (request.answer != .asked) continue;
            const reply = self.answerFor(request.key);
            self.requests[kept] = .{ .key = request.key, .answer = reply };
            kept += 1;
            answered = answered or reply != .asked;
        }
        self.request_count = kept;
        return answered;
    }

    /// Under `mutex`.
    fn answerFor(self: *MemoryLight, key: Key) Request.Answer {
        // Light gone with the column is made into its frame now, not once those beside it are gone.
        if (self.handover.find(key, false)) |at| {
            const entry = &self.handover.entries[at];
            if (entry.stale) return .declined;
            entry.dirty = true;
            self.handover.makeReady(at);
            return .handed;
        }
        const row = self.rowOf(key) orelse return .declined;
        if (!self.domains.simulation.reachedRow(row, .readable)) return .declined;
        // Its light is on its way: the frame comes from it once it is here, not from a tile solved
        // for the delivery, which an edit meanwhile would leave stale again. Without its blocks, or
        // room for its light, none is: a column is sent whether it can tick or not.
        if (!self.light.isLit(row)) return if (self.asked[row].stamp != 0 and self.room()) .asked else .declined;
        const shape = self.shapeOf(key.world) orelse return .declined;
        // Light being solved again, or with patches near it waiting, is handed as it is: the frame
        // made from it is kept with its light trailing and made again once the column is quiet,
        // so a column edited every tick is still sent a tick after it is asked for. It takes the room
        // kept for asks, short only while asks hold it, which the terrain thread frees as it makes
        // their frames.
        const quiet = self.handable(key, row) != null;
        if (!self.store(key, row, shape, .{ .reason = .asked, .dirty = true, .ready = true, .trails = true, .stale = !quiet, .asked = true })) return .asked;
        if (quiet) self.clearStale(row) else self.markStale(row);
        return .handed;
    }

    /// An edit at a column changed light: what was handed around it is not the light of its blocks.
    /// The frame of a column here made from it trails its blocks, so it is made again.
    fn staleHanded(self: *MemoryLight, key: Key) void {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        for (self.handover.live()) |*entry| {
            if (!entry.key.near(key)) continue;
            entry.stale = true;
            if (!entry.trails) continue;
            if (self.rowOf(entry.key)) |row| self.markStale(row);
        }
    }

    /// An edit at a column changed light this tick: the rows around it are not quiet. Kept only
    /// while some row's frame is behind.
    fn stir(self: *MemoryLight, key: Key) void {
        if (self.frame_stale_count == 0) return;
        for (0..9) |index| if (self.rowOf(key.neighbour(index) orelse continue)) |row| self.stirred.set(row);
        self.stirred_any = true;
    }

    fn clearStirred(self: *MemoryLight) void {
        if (!self.stirred_any) return;
        self.stirred.setRangeValue(.{ .start = 0, .end = self.stirred.bit_length }, false);
        self.stirred_any = false;
    }

    /// The light of each row whose frame is behind is handed for the frame again at the end of a
    /// tick no edit near changed light in, once nothing near waits to be patched: once for the
    /// edits of a quiet spell, not once for each delivery. As many as the handover has room for,
    /// the rest at the next tick's end. Answers whether any was handed.
    fn remakeStale(self: *MemoryLight) bool {
        defer self.clearStirred();
        if (self.frame_stale_count == 0) return false;
        var handed = false;
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        var rows = self.frame_stale.iterator(.{});
        while (rows.next()) |row| {
            if (self.stirred.isSet(row)) continue;
            const column = self.domains.simulation.columnOf(@intCast(row));
            const key: Key = .{ .world = column.world, .x = column.x, .z = column.z };
            const shape = self.handable(key, @intCast(row)) orelse continue;
            if (!self.store(key, @intCast(row), shape, .{ .reason = .quiet, .dirty = true, .ready = true, .trails = true })) break;
            self.clearStale(@intCast(row));
            handed = true;
        }
        return handed;
    }

    fn markStale(self: *MemoryLight, row: u32) void {
        if (self.frame_stale.isSet(row)) return;
        self.frame_stale.set(row);
        self.frame_stale_count += 1;
    }

    fn clearStale(self: *MemoryLight, row: u32) void {
        if (!self.frame_stale.isSet(row)) return;
        self.frame_stale.unset(row);
        self.frame_stale_count -= 1;
    }

    /// Terrain thread. A column was sent from a trailing frame. Answers whether its light comes
    /// whole through the sink as a tick ends, or the column is not in memory, or too many are asked
    /// for, and it is to come from a frame.
    pub fn askLight(self: *MemoryLight, key: Key) Coming {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        for (self.light_requests[0..self.light_request_count], 0..) |request, at| {
            if (!std.meta.eql(request.key, key)) continue;
            if (!request.declined) return .coming;
            self.light_request_count -= 1;
            self.light_requests[at] = self.light_requests[self.light_request_count];
            return .solve;
        }
        if (self.light_request_count == self.light_requests.len) return .solve;
        self.light_requests[self.light_request_count] = .{ .key = key };
        self.light_request_count += 1;
        return .coming;
    }

    /// The light asked for of columns here goes to the sink whole, after this tick's patches, once it
    /// is the light of its blocks: lit, not solved again, nothing near waiting to be patched.
    fn answerLight(self: *MemoryLight) void {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        var kept: usize = 0;
        for (self.light_requests[0..self.light_request_count]) |request| {
            const row = self.rowOf(request.key);
            if (request.declined or row == null or !self.domains.simulation.reachedRow(row.?, .readable)) {
                self.light_requests[kept] = .{ .key = request.key, .declined = true };
                kept += 1;
                continue;
            }
            if (!self.light.isLit(row.?) or self.relighting.isSet(row.?) or self.handable(request.key, row.?) == null) {
                self.light_requests[kept] = request;
                kept += 1;
                continue;
            }
            self.unsent[row.?].whole = true;
            self.addUnsent(row.?, .{ 0, 0 }, @splat(0));
        }
        self.light_request_count = kept;
    }

    /// Terrain thread. The columns of the light `nextHanded` gives next, in its order, as many as
    /// fit: what their frames are made from is read for them together.
    pub fn nextHandedKeys(self: *MemoryLight, output: []Key) []Key {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        var count: usize = 0;
        while (count < output.len) : (count += 1) output[count] = self.handover.entries[self.handover.nextReady(count) orelse break].key;
        return output[0..count];
    }

    /// Terrain thread. The light longest ready for its frame, borrowed until `releaseHanded`.
    pub fn nextHanded(self: *MemoryLight, output: *Sections) ?Handed {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        const at = self.handover.nextReady(0) orelse return null;
        self.handover.view(at, output);
        return self.handover.entries[at];
    }

    /// What handed light is to its blocks as it is let go: still theirs, trailing them (an edit near
    /// changed it, and the frame of a column still in memory is kept trailing), or stale.
    pub const Released = enum { current, trailing, stale };

    /// Terrain thread. Lets handed light go once the blocks its frame is made of are read.
    pub fn releaseHanded(self: *MemoryLight, stamp: u64) Released {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        const at = self.handover.nextReady(0).?;
        const entry = self.handover.entries[at];
        assert(entry.stamp == stamp);
        self.handover.remove(at);
        // As the server stops, no tick wakes the terrain thread for the next.
        if (self.home) |home| {
            const io = self.owner.deps.chunks.io;
            if (self.handover.count == 0) home.set(io) else self.owner.deps.chunks.ready().set(io);
        }
        return if (!entry.stale) .current else if (entry.trails) .trailing else .stale;
    }

    /// Terrain thread. Whether light handed for a column of the tile at this first column is ready,
    /// whose frame comes from it next.
    pub fn handedIn(self: *MemoryLight, world: u32, x: i32, z: i32, side: i32) bool {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        for (self.handover.live()) |entry| {
            if (entry.ready and entry.key.world == world and entry.key.x - x >= 0 and entry.key.x - x < side and entry.key.z - z >= 0 and entry.key.z - z < side) return true;
        }
        return false;
    }

    fn tellUnlit(self: *MemoryLight, key: Key) void {
        const sink = self.sink orelse return;
        sink.unlit(sink.context, key.world, key.x, key.z);
    }

    /// Terrain thread. Takes the light asked for that there is room to read, as many columns as one
    /// read asks for. Whether there was any.
    pub fn take(self: *MemoryLight) bool {
        const terrain = self.owner.deps.chunks;
        self.mutex.lockUncancelable(terrain.io);
        defer self.mutex.unlock(terrain.io);
        // What was taken is read first.
        if (self.working_count != 0) return false;
        const count = self.readable();
        while (self.working_count < count and self.queue_count > 0) {
            const row = self.queue[self.queue_head];
            self.queue_head = (self.queue_head + 1) % self.queue.len;
            self.queue_count -= 1;
            self.queued.unset(row);
            if (self.asked[row].stamp == 0) continue;
            self.working[self.working_count] = .{ .row = row, .ask = self.asked[row] };
            self.working_count += 1;
        }
        self.working_written = terrain.writeMark();
        return self.working_count != 0;
    }

    /// Terrain thread. Reads the light taken from the frames kept for its blocks, in one read, and
    /// answers. Whether there was any. A frame's light is of the blocks as they are: all around it is
    /// saved. They are read again while a write since they were taken may have saved an edit into a
    /// frame's blocks, as a miss would wait for a tile solved, and none is if the frame is of its
    /// blocks.
    pub fn read(self: *MemoryLight) !bool {
        const count = self.working_count;
        if (count == 0) return false;
        const terrain = self.owner.deps.chunks;
        const ops = self.working[0..count];
        var requests: [read_batch]chunks.Light.Request = undefined;
        var frames: [read_batch]?[]const u8 = undefined;
        var complete: [read_batch]bool = undefined;
        var clean: [read_batch]bool = undefined;
        for (ops, requests[0..count]) |op, *request| request.* = .{ .column = .{ .world = op.ask.key.world, .x = op.ask.key.x, .z = op.ask.key.z }, .minimum = op.ask.shape.minimum, .count = op.ask.shape.count };
        while (true) {
            var batch: chunks.Light.FrameBatch = .{ .bytes = self.frames.raw, .frames = frames[0..count], .complete = complete[0..count], .clean = clean[0..count] };
            try terrain.lightFrames(requests[0..count], &batch);
            const now = terrain.writeMark();
            if (now == self.working_written) break;
            self.working_written = now;
        }
        for (ops, requests[0..count], 0..) |op, request, at| {
            var sections: Sections = .{};
            // More frames than one read holds: it is in a later one.
            const outcome: Found = if (!complete[at]) .again else if (frames[at] == null or !clean[at] or !self.frameLight(frames[at].?, op.ask.shape, &sections)) .unframed else outcome: {
                const ended = self.ended.load(.acquire);
                if (!terrain.lightClean(request.column, request.minimum, request.count)) break :outcome .unframed;
                break :outcome if (terrain.writeMark() == self.working_written) .{ .lit = ended } else .again;
            };
            self.answer(op, outcome, &sections);
        }
        self.mutex.lockUncancelable(terrain.io);
        defer self.mutex.unlock(terrain.io);
        self.working_count = 0;
        return true;
    }

    /// What a read found of a column's light: it, after so many ticks ended, no frame of its blocks,
    /// or nothing yet.
    const Found = union(enum) { lit: u64, unframed, again };

    /// Terrain thread. The column of an index among those no frame lit, nearest first, null past the
    /// last. One not asked for any more is let go.
    pub fn unframedAt(self: *MemoryLight, index: usize) ?Key {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        while (index < self.unframed_count) {
            const op = self.unframed[index];
            if (self.current(op)) return op.ask.key;
            self.removeUnframed(index);
        }
        return null;
    }

    fn removeUnframed(self: *MemoryLight, index: usize) void {
        std.mem.copyForwards(Op, self.unframed[index .. self.unframed_count - 1], self.unframed[index + 1 .. self.unframed_count]);
        self.unframed_count -= 1;
    }

    /// Terrain thread. Frames of the tile at this first column were kept: the light of its columns
    /// is read again, in this pass if there is room.
    pub fn framed(self: *MemoryLight, world: u32, x: i32, z: i32) void {
        const side = lighting_module.tile;
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        var kept: usize = 0;
        for (self.unframed[0..self.unframed_count]) |op| {
            if (!self.current(op)) continue;
            const key = op.ask.key;
            if (key.world == world and @divFloor(key.x, side) == @divFloor(x, side) and @divFloor(key.z, side) == @divFloor(z, side)) {
                self.enqueue(op.row);
                continue;
            }
            self.unframed[kept] = op;
            kept += 1;
        }
        self.unframed_count = kept;
    }

    fn unframe(self: *MemoryLight, op: Op) void {
        if (self.unframed_count == self.unframed.len) {
            // Full only with some not asked for any more, as a row asks once.
            var at: usize = 0;
            while (at < self.unframed_count) if (self.current(self.unframed[at])) {
                at += 1;
            } else self.removeUnframed(at);
        }
        var at = self.unframed_count;
        while (at > 0) : (at -= 1) {
            const before = self.unframed[at - 1].ask;
            if (before.distance < op.ask.distance or (before.distance == op.ask.distance and before.stamp < op.ask.stamp)) break;
            self.unframed[at] = self.unframed[at - 1];
        }
        self.unframed[at] = op;
        self.unframed_count += 1;
    }

    fn frameLight(self: *MemoryLight, frame: []const u8, shape: Shape, output: *Sections) bool {
        const found = self.frames.decode(frame) catch return false;
        // A trailing frame's light is not of its blocks: nothing is lit from it.
        if (found.header.trailing) return false;
        if (found.header.minimum != shape.minimum or found.header.count != shape.count or found.header.skylight != shape.skylight) return false;
        if (found.header.coverage != (@as(u32, 1) << @intCast(shape.count)) - 1) return false;
        if (!std.mem.eql(u8, &found.header.rules, &self.owner.rules)) return false;
        var used: usize = 0;
        for (0..2) |layer| for (0..shape.sections()) |section| {
            if (found.layers[layer][section].level()) |value| {
                output.light[layer][section] = .{ .uniform = value };
                continue;
            }
            found.layer(layer, section).write(&self.scratch[used]) catch return false;
            if (world_light.uniformLevel(&self.scratch[used])) |value| {
                output.light[layer][section] = .{ .uniform = value };
                continue;
            }
            output.light[layer][section] = .{ .dense = &self.scratch[used] };
            used += 1;
        };
        return true;
    }

    fn answer(self: *MemoryLight, op: Op, outcome: Found, light: *const Sections) void {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        const found = self.current(op) and outcome == .lit;
        if (!found) {
            if (self.current(op)) if (outcome == .again) self.enqueue(op.row) else self.unframe(op);
            return;
        }
        self.counters.frames += 1;
        const results = self.results;
        const entry = &results.entries[results.count];
        entry.* = .{ .op = op, .ended = outcome.lit };
        for (0..2) |layer| for (0..op.ask.shape.sections()) |section| switch (light.light[layer][section]) {
            .uniform => |value| entry.light.levels[layer][section] = value,
            .dense => |bytes| {
                entry.light.places[layer][section] = @intCast(results.sections.add(&self.stock, bytes));
                entry.light.dense[layer] |= @as(u32, 1) << @intCast(section);
            },
        };
        results.count += 1;
    }
};

const test_shape: Shape = .{ .minimum = 0, .count = sections_max - 2, .skylight = true };

/// Light of a column of the most sections with `dense` of them dense, each its own bytes.
fn testLight(bytes: *[capacity][section_bytes]u8, dense: usize, seed: u8) Sections {
    const shape = test_shape;
    var sections: Sections = .{};
    var made: usize = 0;
    for (0..2) |layer| for (0..shape.sections()) |section| {
        if (made == dense) {
            sections.light[layer][section] = .{ .uniform = @intCast((layer * 7 + section) % 16) };
            continue;
        }
        @memset(&bytes[made], seed +% @as(u8, @intCast(made)));
        sections.light[layer][section] = .{ .dense = &bytes[made] };
        made += 1;
    };
    assert(made == dense);
    return sections;
}

fn testEntry(x: i32, stamp: u64, dirty: bool) Handed {
    return .{ .key = .{ .world = 0, .x = x, .z = 0 }, .shape = test_shape, .stamp = stamp, .reason = .quiet, .dirty = dirty };
}

fn expectHandedLight(handover: *Handover, x: i32, expected: *const Sections) !void {
    const at = handover.find(.{ .world = 0, .x = x, .z = 0 }, false) orelse return error.TestHandedLightMissing;
    var seen: Sections = .{};
    handover.view(at, &seen);
    for (0..2) |layer| for (0..handover.entries[at].shape.sections()) |section| switch (expected.light[layer][section]) {
        .uniform => |value| try std.testing.expectEqual(value, seen.light[layer][section].uniform),
        .dense => |bytes| try std.testing.expectEqualSlices(u8, bytes, seen.light[layer][section].dense),
    };
}

test "handed light keeps its dense sections in pages of the pool, each given back once all of it is free" {
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var pool = try Pages.Pool.init(arena.allocator(), 4 * Pages.page_bytes);
    var handover = try Handover.init(arena.allocator(), &pool, 8, 0);
    const bytes = try arena.allocator().create([8][capacity][section_bytes]u8);

    // Uniform light takes no page.
    const uniform = testLight(&bytes[0], 0, 0);
    try handover.put(testEntry(0, 1, false), &uniform, 4, false);
    try std.testing.expectEqual(pool.pageCount(), pool.freeCount());
    try expectHandedLight(&handover, 0, &uniform);
    // Each column's sections are its own, whatever goes around them.
    var lights: [7]Sections = undefined;
    for (&lights, 1..) |*light, x| {
        light.* = testLight(&bytes[x], 9, @intCast(x * 16));
        try handover.put(testEntry(@intCast(x), x + 1, true), light, 4, false);
    }
    // 63 sections, two pages.
    try std.testing.expectEqual(pool.pageCount() - 2, pool.freeCount());
    handover.remove(handover.find(.{ .world = 0, .x = 3, .z = 0 }, false).?);
    handover.remove(handover.find(.{ .world = 0, .x = 0, .z = 0 }, false).?);
    for (&lights, 1..) |*light, x| if (x != 3) try expectHandedLight(&handover, @intCast(x), light);
    // Pages with light in them stay.
    handover.trim();
    try std.testing.expectEqual(pool.pageCount() - 2, pool.freeCount());
    while (handover.count > 0) handover.remove(handover.count - 1);
    handover.trim();
    try std.testing.expectEqual(pool.pageCount(), pool.freeCount());
    try std.testing.expectEqual(@as(usize, 0), handover.free_sections);
}

test "handed light is made into frames in the order it became ready, whatever comes and goes around it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var pool = try Pages.Pool.init(arena.allocator(), 4 * Pages.page_bytes);
    var handover = try Handover.init(arena.allocator(), &pool, 16, 0);
    var bytes: [capacity][section_bytes]u8 = undefined;
    const uniform = testLight(&bytes, 0, 0);
    var generator = std.Random.DefaultPrng.init(0x5eed);
    const random = generator.random();
    var expected: [16]i32 = undefined;
    var ready: usize = 0;
    for (0..4096) |turn| {
        const x: i32 = @intCast(turn);
        switch (random.uintLessThan(u8, 4)) {
            0 => if (handover.count < handover.entries.len) try handover.put(testEntry(x, turn, true), &uniform, 0, false),
            // The first ready is let go.
            1 => if (handover.nextReady(0)) |at| {
                try std.testing.expectEqual(expected[0], handover.entries[at].key.x);
                handover.remove(at);
                ready -= 1;
                std.mem.copyForwards(i32, expected[0..ready], expected[1 .. ready + 1]);
            },
            // Any not ready becomes so, or goes back to its column.
            else => |choice| if (handover.count > 0) {
                const at = random.uintLessThan(usize, handover.count);
                if (handover.entries[at].ready) continue;
                if (choice == 3) {
                    handover.remove(at);
                    continue;
                }
                expected[ready] = handover.entries[at].key.x;
                ready += 1;
                handover.makeReady(at);
            },
        }
        try std.testing.expectEqual(ready, handover.ready_count);
        for (expected[0..ready], 0..) |key, after| try std.testing.expectEqual(key, handover.entries[handover.nextReady(after).?].key.x);
    }
}

test "handed light past its slots or pages is refused, and light whose frame is stale takes the room of light handed in case" {
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var pool = try Pages.Pool.init(arena.allocator(), 2 * Pages.page_bytes);
    var handover = try Handover.init(arena.allocator(), &pool, 3, 0);
    const bytes = try arena.allocator().create([capacity][section_bytes]u8);

    // One page allowed: 32 sections.
    try handover.put(testEntry(1, 1, false), &testLight(bytes, 10, 1), 1, false);
    try handover.put(testEntry(2, 2, false), &testLight(bytes, 10, 2), 1, false);
    try handover.put(testEntry(3, 3, true), &testLight(bytes, 10, 3), 1, false);
    try std.testing.expectEqual(pool.pageCount() - 1, pool.freeCount());
    // Slots full: light handed in case is refused, and takes no room from any.
    try std.testing.expectError(error.HandoverSlotsFull, handover.put(testEntry(4, 4, false), &testLight(bytes, 0, 4), 1, false));
    // Light whose frame is stale lets the oldest handed in case go.
    const stale = testLight(bytes, 5, 5);
    try handover.put(testEntry(5, 5, true), &stale, 0, true);
    try std.testing.expectEqual(@as(u64, 1), handover.evicted);
    try std.testing.expect(handover.find(.{ .world = 0, .x = 1, .z = 0 }, false) == null);
    try expectHandedLight(&handover, 5, &stale);
    // Slots full, and letting the one in case go makes no room enough for 30 sections: nothing goes.
    try std.testing.expectError(error.HandoverSlotsFull, handover.put(testEntry(6, 6, true), &testLight(bytes, 30, 6), 0, true));
    try std.testing.expectEqual(@as(usize, 3), handover.count);
    try std.testing.expectEqual(@as(u64, 1), handover.evicted);
    // A slot free but no page to take: memory is the bound.
    handover.remove(handover.find(.{ .world = 0, .x = 3, .z = 0 }, false).?);
    try std.testing.expectError(error.HandoverMemoryFull, handover.put(testEntry(6, 6, true), &testLight(bytes, 30, 6), 0, true));
    try std.testing.expectEqual(@as(usize, 2), handover.count);
    // A page more allowed is room.
    const wide = testLight(bytes, 30, 7);
    try handover.put(testEntry(7, 7, true), &wide, 1, true);
    try expectHandedLight(&handover, 7, &wide);
    try std.testing.expectEqual(@as(usize, 0), pool.freeCount());
    // The pool itself has none: memory is the bound, whatever is allowed.
    handover.remove(handover.find(.{ .world = 0, .x = 2, .z = 0 }, false).?);
    try std.testing.expectError(error.HandoverMemoryFull, handover.put(testEntry(8, 8, true), &testLight(bytes, 40, 8), 8, true));
    // Light whose frame is stale is never let go for more of it.
    for (handover.live()) |entry| try std.testing.expect(entry.dirty);
    try std.testing.expectEqual(@as(u64, 1), handover.evicted);
}
