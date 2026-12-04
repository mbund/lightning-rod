//! The light of the columns the tick has in memory, brought in with them, patched once a tick from
//! the list of changes, and told of to whoever sends light to clients. The tick owns it and reads
//! nothing for it. The terrain thread reads light from frames baked for the same blocks, or solves
//! it, and hands it over.
//!
//! What an edit reaches that has no light yet is not patched: the columns around it are solved again.

const std = @import("std");
const chunks = @import("chunks");
const worlds = @import("worlds");
const lighting = @import("lighting");
const world_light = lighting.world_light;
const lighting_module = @import("lighting.zig");
const Domains = @import("domains").domains.Domains;
const none = @import("domains").domains.none;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Cursor = @import("world_blocks").Cursor;
const Pages = chunks.section_tables.Pages;
const system = @import("lightning_rod").system;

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

/// Columns on their way at once, each with room for its light at its densest.
const in_flight = 16;
const capacity = 2 * sections_max;
/// Edits of one column patched together.
const patch_edits = 1024;
/// The stamp of a solve clients are owed and memory did not ask for.
const for_clients = 1 << 63;

const Op = struct { key: Key, shape: Shape, stamp: u64 };

const Result = struct {
    stamp: u64,
    shape: Shape,
    kind: enum { lit, missing },
    /// Read from a frame kept for its blocks, rather than solved.
    framed: bool = false,
    dense: [2]u32 = .{ 0, 0 },
    /// The level of a uniform section, or the index in the result's bytes of a dense one.
    slots: [2][sections_max]u8 = undefined,
};

const Results = struct {
    entries: [in_flight]Result = undefined,
    count: usize = 0,
    bytes: *[in_flight][capacity][section_bytes]u8,
};

const Settled = enum { done, spent, waits };
const PendingEntry = system.Sorted(Pages, u64, void).Entry;
const Asked = struct { key: Key, row: u32, stamp: u64, stale: bool = false, solving: bool = false };
/// The light of a column that left memory, kept for the terrain thread to save with its blocks.
const Leaving = struct { key: Key, shape: Shape, bytes: u8, light: Sections = .{} };

pub const Counters = struct { patched: u64 = 0, steps: u64 = 0, relit: u64 = 0, deferred: u64 = 0, frames: u64 = 0, solves: u64 = 0, hits: u64 = 0, misses: u64 = 0, kept: u64 = 0 };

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
    asked: [in_flight]Asked = undefined,
    asked_count: usize = 0,
    /// Rows whose light is to be asked for, oldest first.
    wanted: []u32,
    wanted_head: usize = 0,
    wanted_count: usize = 0,
    listed: std.DynamicBitSetUnmanaged,
    /// Rows whose light is solved again, kept meanwhile as it was: light lags an edit, as vanilla's
    /// does, and never reads dark.
    relighting: std.DynamicBitSetUnmanaged,
    /// Rows whose light no kept frame holds: solved, or something around them changed since.
    unsaved: std.DynamicBitSetUnmanaged,
    /// Columns that left with light no kept frame holds, for the terrain thread to keep, and the room
    /// their light is copied into. Past room a column is solved again when it comes back. Under `mutex`.
    leaving: [in_flight]Leaving = undefined,
    leaving_count: usize = 0,
    leaving_free: u32 = (1 << in_flight) - 1,
    leaving_bytes: *[in_flight][capacity][section_bytes]u8,
    leaving_watches: [in_flight]*chunks.Watch,
    stamps: u64 = 0,
    sink: ?Lighting.Sink = null,
    counters: Counters = .{},
    /// Guards what passes between the threads, and the idle flag.
    mutex: std.Io.Mutex = .init,
    ops: [in_flight]Op = undefined,
    op_count: usize = 0,
    results: *Results,
    taken: *Results,
    idle: bool = true,
    /// The terrain thread's.
    working: [in_flight]Op = undefined,
    frames: chunks.Light.Workspace,
    scratch: *[capacity][section_bytes]u8,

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
            .wanted = try allocator.alloc(u32, rows),
            .listed = try .initEmpty(allocator, rows),
            .relighting = try .initEmpty(allocator, rows),
            .unsaved = try .initEmpty(allocator, rows),
            .leaving_bytes = try allocator.create([in_flight][capacity][section_bytes]u8),
            .leaving_watches = undefined,
            .results = try allocator.create(Results),
            .taken = try allocator.create(Results),
            .frames = try .init(allocator),
            .scratch = try allocator.create([capacity][section_bytes]u8),
        };
        for (&self.leaving_watches) |*watch| watch.* = try chunks.Watch.initInvalidation(allocator, owner.deps.chunks);
        @memset(self.pending_counts, 0);
        @memset(self.pending_steps, 0);
        self.results.* = .{ .bytes = try allocator.create([in_flight][capacity][section_bytes]u8) };
        self.taken.* = .{ .bytes = try allocator.create([in_flight][capacity][section_bytes]u8) };
        // A column ticks once its light is here, as vanilla's are lit before they tick: dark light
        // read meanwhile would spawn monsters by day and stop crops.
        domains.waitForLight();
        return self;
    }

    /// The rules changed: no light means anything now.
    pub fn changeRules(self: *MemoryLight) void {
        self.light.patcher.registry = self.owner.deps.blocks.light;
        for (self.asked[0..self.asked_count]) |*asked| asked.stale = true;
        self.cursor = self.blocks.changes.now();
        var rows = self.domains.simulation.iterator(.readable);
        while (rows.next()) |change| {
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

    /// As a tick ends: light comes in and goes with its columns, and the tick's edits are patched.
    pub fn finishTick(self: *MemoryLight) void {
        // What is asked of terrain is worked out from the store.
        self.blocks.write() catch |err| {
            self.blocks.failure = err;
        };
        // Each judged before any goes, as one going drops what its neighbours had pending.
        for (self.domains.simulation.stopped(.readable)) |change| self.leave(change.row, .{ .world = change.column.world, .x = change.column.x, .z = change.column.z });
        for (self.domains.simulation.stopped(.readable)) |change| {
            // Edits it had still to patch reach the columns around it, which stay: they are solved again.
            if (self.pending_counts[change.row] != 0) self.relight(.{ .world = change.column.world, .x = change.column.x, .z = change.column.z });
            self.unsaved.unset(change.row);
            self.light.unload(change.row);
            self.relighting.unset(change.row);
            self.dropPending(change.row);
            for (self.asked[0..self.asked_count]) |*asked| if (asked.row == change.row) {
                asked.stale = true;
            };
        }
        const furthest: usize = @intCast(self.domains.simulation.maximum_radius + 2);
        const started = self.domains.simulation.started(.readable);
        if (started.len > 0) for (0..furthest + 1) |distance| for (started) |change| {
            if (change.distance != distance) continue;
            // A world without light kept is never lit here, so its columns do not wait for it.
            if (self.shapeOf(change.column.world) != null) self.want(change.row) else self.domains.lightCame(change.row);
        };
        self.takeResults();
        self.settle();
        self.ask();
    }

    /// A column leaving with light no kept frame holds: copied for the terrain thread to keep, and a
    /// watch put on its neighbourhood, so any edit there from now on, by whatever path, drops it.
    /// Light still to be patched or solved again, its own or a neighbour's, whose edits reach it, is
    /// not what its blocks have.
    fn leave(self: *MemoryLight, row: u32, key: Key) void {
        if (!self.unsaved.isSet(row) or !self.light.isLit(row)) return;
        for (0..9) |index| {
            const near = self.rowOf(key.neighbour(index) orelse return) orelse continue;
            if (self.relighting.isSet(near) or self.pending_counts[near] != 0) return;
        }
        // Those going too are no longer found, the column itself among them.
        for (self.domains.simulation.stopped(.readable)) |going| {
            if (!key.near(.{ .world = going.column.world, .x = going.column.x, .z = going.column.z })) continue;
            if (self.relighting.isSet(going.row) or self.pending_counts[going.row] != 0) return;
        }
        if (self.changedNear(key)) return;
        const shape = self.shapeOf(key.world) orelse return;
        const io = self.owner.deps.chunks.io;
        const bytes: u8 = room: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.leaving_free == 0) return;
            const bytes: u8 = @intCast(@ctz(self.leaving_free));
            self.leaving_free &= ~(@as(u32, 1) << @intCast(bytes));
            break :room bytes;
        };
        var held: Sections = .{};
        self.light.view(row, &held);
        var copy: Leaving = .{ .key = key, .shape = shape, .bytes = bytes };
        var used: usize = 0;
        for (0..2) |layer| for (0..shape.sections()) |section| switch (held.light[layer][section]) {
            .uniform => |level| copy.light.light[layer][section] = .{ .uniform = level },
            .dense => |levels| {
                self.leaving_bytes[bytes][used] = levels.*;
                copy.light.light[layer][section] = .{ .dense = &self.leaving_bytes[bytes][used] };
                used += 1;
            },
        };
        // The tick's edits are written: an edit from here on is one the light was not for.
        const top = shape.minimum + @as(i32, shape.count) - 1;
        self.leaving_watches[bytes].observe(.{ .world = key.world, .minimum = .{ .x = key.x -| 1, .y = shape.minimum, .z = key.z -| 1 }, .maximum = .{ .x = key.x +| 1, .y = top, .z = key.z +| 1 } });
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.leaving[self.leaving_count] = copy;
        self.leaving_count += 1;
    }

    /// Whether the tick changed something around a column that is not yet patched in: read ahead, as
    /// the tick's changes are gathered after columns come and go.
    fn changedNear(self: *const MemoryLight, key: Key) bool {
        var ahead = self.cursor;
        while (true) {
            const changes = self.blocks.changes.next(&ahead);
            if (changes.len == 0) return false;
            for (changes) |change| if (key.near(.{ .world = change.world, .x = change.x >> 4, .z = change.z >> 4 })) return true;
        }
    }

    /// Terrain thread. Keeps what columns left with, the oldest first, as their neighbourhoods are written.
    fn saveLeaving(self: *MemoryLight) !bool {
        const io = self.owner.deps.chunks.io;
        var at: usize = 0;
        var saved = false;
        while (true) {
            const left = left: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (at >= self.leaving_count) return saved;
                break :left self.leaving[at];
            };
            const outcome = try self.owner.saveLight(left.key.world, left.key.x, left.key.z, &left.light, self.leaving_watches[left.bytes]);
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (outcome == .later) {
                at += 1;
                continue;
            }
            if (outcome == .saved) {
                saved = true;
                self.counters.kept += 1;
            }
            self.leaving_free |= @as(u32, 1) << @intCast(left.bytes);
            self.leaving_count -= 1;
            self.leaving[at] = self.leaving[self.leaving_count];
        }
    }

    fn want(self: *MemoryLight, row: u32) void {
        if (self.listed.isSet(row)) return;
        self.listed.set(row);
        self.wanted[(self.wanted_head + self.wanted_count) % self.wanted.len] = row;
        self.wanted_count += 1;
    }

    fn nextStamp(self: *MemoryLight) u64 {
        self.stamps += 1;
        return self.stamps;
    }

    /// Memory kept for what patches make dense, as the blocks keep theirs.
    fn room(self: *const MemoryLight) bool {
        const pool = &self.blocks.pool;
        return pool.freeCount() > @min(pool.pageCount() / 4, @max(8, pool.pageCount() / 32)) + 2 * in_flight;
    }

    /// Asks for the light of columns that have none, as many as may be on their way.
    fn ask(self: *MemoryLight) void {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        const before = self.op_count;
        while (self.wanted_count > 0 and self.asked_count < in_flight and self.room()) {
            const row = self.wanted[self.wanted_head];
            self.listed.unset(row);
            self.wanted_head = (self.wanted_head + 1) % self.wanted.len;
            self.wanted_count -= 1;
            if (!self.domains.simulation.reachedRow(row, .readable) or (self.light.isLit(row) and !self.relighting.isSet(row))) continue;
            const column = self.domains.simulation.columnOf(row);
            const key: Key = .{ .world = column.world, .x = column.x, .z = column.z };
            const shape = self.shapeOf(key.world) orelse continue;
            const stamp = self.nextStamp();
            self.asked[self.asked_count] = .{ .key = key, .row = row, .stamp = stamp };
            self.asked_count += 1;
            self.ops[self.op_count] = .{ .key = key, .shape = shape, .stamp = stamp };
            self.op_count += 1;
        }
        self.idle = self.asked_count == 0 and self.wanted_count == 0 and self.pending.len == 0;
        if (self.op_count > before) self.owner.deps.chunks.ready().set(self.owner.deps.chunks.io);
    }

    /// Nothing is asked for, on its way or waiting to be patched. Any thread.
    pub fn isIdle(self: *MemoryLight) bool {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        return self.idle and self.op_count == 0 and self.results.count == 0;
    }

    fn takeResults(self: *MemoryLight) void {
        {
            self.mutex.lockUncancelable(self.owner.deps.chunks.io);
            defer self.mutex.unlock(self.owner.deps.chunks.io);
            if (self.results.count == 0) return;
            std.mem.swap(*Results, &self.results, &self.taken);
        }
        defer self.taken.count = 0;
        for (self.taken.entries[0..self.taken.count], 0..) |*entry, place| {
            const at = for (self.asked[0..self.asked_count], 0..) |asked, at| {
                if (asked.stamp == entry.stamp) break at;
            } else continue;
            const asked = &self.asked[at];
            if (entry.kind == .missing and !asked.stale) {
                // No frame is good for it: it is solved, and answered by the same stamp.
                if (self.sink) |sink| {
                    asked.solving = true;
                    sink.wanted(sink.context, asked.key.world, asked.key.x, asked.key.z, asked.stamp);
                    continue;
                }
            }
            const answered = asked.*;
            self.asked_count -= 1;
            self.asked[at] = self.asked[self.asked_count];
            // Gone since, or edited near: what comes now is not the light of its blocks.
            const kept = entry.kind == .lit and !answered.stale and self.keep(answered, entry, place);
            if (!kept and self.rowOf(answered.key) == answered.row and (!self.light.isLit(answered.row) or self.relighting.isSet(answered.row))) self.want(answered.row);
        }
    }

    fn keep(self: *MemoryLight, asked: Asked, entry: *const Result, place: usize) bool {
        if (self.rowOf(asked.key) != asked.row or (self.light.isLit(asked.row) and !self.relighting.isSet(asked.row))) return true;
        var sections: Sections = .{};
        for (0..2) |layer| for (0..entry.shape.sections()) |section| {
            const slot = entry.slots[layer][section];
            sections.light[layer][section] = if (entry.dense[layer] & (@as(u32, 1) << @intCast(section)) == 0) .{ .uniform = @intCast(slot) } else .{ .dense = &self.taken.bytes[place][slot] };
        };
        // The light kept while it was solved again gives way.
        if (self.relighting.isSet(asked.row)) {
            self.light.unload(asked.row);
            self.relighting.unset(asked.row);
        }
        self.light.load(asked.row, entry.shape.count, entry.shape.skylight, &sections) catch return false;
        self.unsaved.setValue(asked.row, !entry.framed);
        self.domains.lightCame(asked.row);
        return true;
    }

    /// Patches the edits since the last time, a column's together, the oldest first, as far as a tick's
    /// share goes.
    fn settle(self: *MemoryLight) void {
        self.gather();
        const start = self.counters.steps;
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

    /// Takes what changed since, as far as it changes light.
    fn gather(self: *MemoryLight) void {
        const registry = &self.owner.deps.blocks.light;
        while (true) {
            const changes = self.blocks.changes.next(&self.cursor);
            if (changes.len == 0) return;
            var last: ?Key = null;
            for (changes) |change| {
                // The frame of every column around it is of other blocks now, its light changed or not.
                const column: Key = .{ .world = change.world, .x = change.x >> 4, .z = change.z >> 4 };
                if (last == null or !std.meta.eql(last.?, column)) for (0..9) |index| {
                    const row = self.rowOf(column.neighbour(index) orelse continue) orelse continue;
                    self.unsaved.set(row);
                };
                last = column;
                if (change.old < registry.states.len and change.new < registry.states.len and registry.alike(change.old, change.new)) continue;
                const key: Key = .{ .world = change.world, .x = change.x >> 4, .z = change.z >> 4 };
                const shape = self.shapeOf(key.world) orelse continue;
                const section = (@as(i32, change.y) >> 4) - shape.minimum;
                if (section < 0 or section >= shape.count) continue;
                // Nothing of it is in memory, or a state the rules do not know, which lights nothing a
                // patch could say.
                const known = change.old < registry.states.len and change.new < registry.states.len;
                const row = self.rowOf(key);
                if (known and row != null) if (self.addPending(row.?, @intCast(section), chunks.localIndex(change.position()))) |_| continue else |_| {};
                self.relight(key);
            }
        }
    }

    /// Patches a column's edits. They wait if there is no memory for what they would light, and what is
    /// left does once the tick's share is spent.
    fn settleColumn(self: *MemoryLight, row: u32, start: u64) Settled {
        const column = self.domains.simulation.columnOf(row);
        const key: Key = .{ .world = column.world, .x = column.x, .z = column.z };
        const shape = self.shapeOf(key.world).?;
        // No patch starts from no light: what of the columns around it has some has it no more.
        if (!self.light.isLit(row)) {
            self.relight(key);
            return .done;
        }
        var rows: [9]?u32 = undefined;
        var blocks: [9]world_light.Blocks = @splat(@splat(null));
        const count = self.light.counts[row];
        for (&rows, &blocks, 0..) |*held, *cells, index| {
            held.* = if (key.neighbour(index)) |at| self.rowOf(at) else null;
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
                    if (self.sink) |sink| sink.patched(sink.context, key.world, key.x, key.z, changes.sections);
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
    fn relight(self: *MemoryLight, key: Key) void {
        self.counters.relit += 1;
        for (0..9) |index| {
            const row = self.rowOf(key.neighbour(index) orelse continue) orelse continue;
            // What it had stays until the solve comes, if it had any.
            if (self.light.isLit(row)) self.relighting.set(row);
            // What its edits reach is all solved from the blocks as they are now. Those of the columns
            // around it reach further.
            if (index == 4) self.dropPending(row);
            self.want(row);
        }
        for (self.asked[0..self.asked_count]) |*asked| if (asked.key.near(key)) {
            asked.stale = true;
        };
        self.tellUnlit(key);
    }

    fn tellUnlit(self: *MemoryLight, key: Key) void {
        const sink = self.sink orelse return;
        var stamps: [9]u64 = @splat(0);
        for (&stamps, 0..) |*stamp, index| if (key.neighbour(index) != null) {
            stamp.* = for_clients;
        };
        sink.unlit(sink.context, key.world, key.x, key.z, stamps);
        // What clients are owed took the place of what was asked to be solved for memory.
        for (self.asked[0..self.asked_count]) |asked| if (asked.solving and asked.key.near(key)) sink.wanted(sink.context, asked.key.world, asked.key.x, asked.key.z, asked.stamp);
    }

    /// Terrain thread. Reads the light asked for. Answers whether it did any.
    pub fn poll(self: *MemoryLight) !bool {
        const io = self.owner.deps.chunks.io;
        const count = count: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            // Every op was counted as on its way, so its answer has room.
            const count = self.op_count;
            @memcpy(self.working[0..count], self.ops[0..count]);
            self.op_count = 0;
            break :count count;
        };
        for (self.working[0..count]) |op| {
            var sections: Sections = .{};
            const found = try self.readFrame(op, &sections);
            if (found) self.counters.frames += 1;
            self.answer(op.stamp, op.shape, if (found) &sections else null, true);
        }
        const saved = try self.saveLeaving();
        return count > 0 or saved;
    }

    /// The light a frame holds, if it is of the blocks as they are: all around it is saved.
    fn readFrame(self: *MemoryLight, op: Op, output: *Sections) !bool {
        const terrain = self.owner.deps.chunks;
        const column: chunks.Light.Column = .{ .world = op.key.world, .x = op.key.x, .z = op.key.z };
        const written = terrain.writeMark();
        if (!terrain.lightClean(column, op.shape.minimum, op.shape.count)) return false;
        var frames: [1]?[]const u8 = undefined;
        var complete: [1]bool = undefined;
        var clean: [1]bool = undefined;
        var read: chunks.Light.FrameBatch = .{ .bytes = self.frames.raw, .frames = &frames, .complete = &complete, .clean = &clean };
        try terrain.lightFrames(&.{.{ .column = column, .minimum = op.shape.minimum, .count = op.shape.count }}, &read);
        // A write meanwhile may have saved an edit into the frame's blocks.
        if (terrain.writeMark() != written or !complete[0] or !clean[0]) return false;
        if (!terrain.lightClean(column, op.shape.minimum, op.shape.count)) return false;
        return self.frameLight(frames[0] orelse return false, op.shape, output);
    }

    fn frameLight(self: *MemoryLight, frame: []const u8, shape: Shape, output: *Sections) bool {
        const found = self.frames.decode(frame) catch return false;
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
            output.light[layer][section] = .{ .dense = &self.scratch[used] };
            used += 1;
        };
        return true;
    }

    /// Terrain thread. The light of the column the workspace has just solved in full, for whom a
    /// stamp asked. Whoever asked may want it no more. False for one only clients are owed.
    pub fn offer(self: *MemoryLight, stamp: u64, workspace: *lighting_module.Workspace) bool {
        if (stamp & for_clients != 0) return false;
        const region = workspace.region.?;
        assert(workspace.coverage == (@as(u32, 1) << @intCast(region.count)) - 1);
        const shape: Shape = .{ .minimum = region.minimum, .count = @intCast(region.count), .skylight = region.skylight };
        var sections: Sections = .{};
        var used: usize = 0;
        inline for (.{ lighting.Layer.block, lighting.Layer.sky }, 0..) |layer, index| for (0..shape.sections()) |section| {
            workspace.engine.packSection(layer, workspace.targetSection(section), &self.scratch[used]);
            sections.light[index][section] = .{ .dense = &self.scratch[used] };
            used += 1;
        };
        self.counters.solves += 1;
        self.answer(stamp, shape, &sections, false);
        return true;
    }

    fn answer(self: *MemoryLight, stamp: u64, shape: Shape, sections: ?*const Sections, framed: bool) void {
        self.mutex.lockUncancelable(self.owner.deps.chunks.io);
        defer self.mutex.unlock(self.owner.deps.chunks.io);
        const results = self.results;
        // Every stamp is of a column on its way, which has one answer waiting at the most.
        assert(results.count < in_flight);
        const entry = &results.entries[results.count];
        entry.* = .{ .stamp = stamp, .shape = shape, .kind = if (sections == null) .missing else .lit, .framed = framed };
        if (sections) |light| {
            var used: u8 = 0;
            for (0..2) |layer| for (0..shape.sections()) |section| switch (light.light[layer][section]) {
                .uniform => |value| entry.slots[layer][section] = value,
                .dense => |bytes| {
                    results.bytes[results.count][used] = bytes.*;
                    entry.slots[layer][section] = used;
                    entry.dense[layer] |= @as(u32, 1) << @intCast(section);
                    used += 1;
                },
            };
        }
        results.count += 1;
    }
};
