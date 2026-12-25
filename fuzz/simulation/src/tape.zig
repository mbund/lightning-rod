//! What a fuzz run keeps of each tick: its digest part by part, what reached it from outside,
//! the rows each table committed, the ground as the chunk store holds it at a crash, and the events
//! the explorers noted before it. Runs that follow it, a replay or a fresh start after a crash, are
//! held to it.

const std = @import("std");
const assert = std.debug.assert;
const lightning_rod = @import("lightning_rod");
const Simulation = @import("server.zig").Simulation;
const Digests = lightning_rod.Digests;
const records = lightning_rod.records;
const storage = lightning_rod.storage;
const Keeper = records.Keeper;

/// What the fuzzer does with each seed.
pub const Mode = enum {
    /// A straight run, then its replay from the first tick in a fresh simulation.
    replay,
    /// A straight run, then a crash after each tick it chose: the first and last, some at random,
    /// and those with something under way.
    crash,
    /// A short straight run, then a crash after every tick of it.
    sweep,
    /// A straight run on a simulated disk, one thread, power cut at I/O operations and after ticks
    /// it chose: each disk as the cut left it opened again and held to a commit at least the last
    /// synced one, never a mix.
    power,
};

/// What an explorer did before a tick, for a seed whose runs part to be followed by hand: the
/// explorer's name and a word of its own, both kept for as long as the program runs.
pub const Event = struct { tick: u64, explorer: []const u8, what: []const u8 };

/// Why the straight run chose to crash after a tick: chosen so, or something was under way across
/// it, as the simulation's own substrates count it.
pub const Why = enum { random, first, last, sweep, operation, stop, players, columns, removed, scheduled, block_events, moving, processing };
/// A crash after a tick and why, with the ground as the tick committed it.
pub const Crash = struct { tick: u64, why: Why, ground: ?Ground = null };

/// A table as a store opened again finds it: its space by name, and where in it its root is kept
/// if it shares one.
pub const TableName = struct {
    space: []const u8,
    directory: ?storage.PageId,
    offset: u16,

    /// The chunk store's tables but its block entities, at 48 in its directory: generated terrain,
    /// the edits kept apart from it, and the revisions their writes chain into. When terrain
    /// arrives and when edits merge into it go by terrain's timing, so these are held to the
    /// straight run's as the ground reads them, not row by row.
    fn terrainTimed(self: TableName) bool {
        return std.mem.eql(u8, self.space, "lightning_rod:chunks") and self.directory != null and self.offset != 48;
    }
};

/// The sections events land in and explosions reach, around the ground: columns -3 to 3 each way,
/// sections 3 to 5. Each hashed decoded as the chunk store holds it, none where terrain has not
/// made it yet, which only terrain's timing decides. Whether an edit is merged into the generated
/// terrain or kept apart, which also goes by timing, reads the same.
pub const ground_columns = 7;
pub const ground_sections = 3;
pub const Ground = [ground_columns * ground_columns * ground_sections]?u64;

/// One seed's run: each tick's digest, part by part as the simulation registered them, and the
/// events before each tick, both by tick, the first tick being 1.
pub const Tape = struct {
    allocator: std.mem.Allocator,
    seed: u64,
    /// The parts' names, which the plugins keep for as long as the program runs.
    names: [Digests.parts_max][]const u8 = undefined,
    count: usize = 0,
    digests: std.ArrayList(Digests.Snapshot) = .empty,
    /// Where the keeper's log ended as each tick's turns did: a run that follows writes the same
    /// bytes, so its log ends there too.
    log_ends: std.ArrayList(u64) = .empty,
    events: std.ArrayList(Event) = .empty,
    /// What reached each tick from outside the simulation, as the tick recorded it, and how many
    /// ticks of them a replay has taken.
    inputs: std.ArrayList([]u8) = .empty,
    replayed: usize = 0,
    /// What the keeper audited of the tables, as `keepRows` asks it.
    audits: [256]Keeper.Audit = undefined,
    /// The ticks before the explorers began, once the run learned them.
    warm: ?usize = null,
    /// The ticks a crash is tried after.
    crashes: std.ArrayList(Crash) = .empty,
    /// Each tick's rows as committed: every table's hash by its number, none for one never written.
    rows: std.ArrayList([]?u64) = .empty,
    /// Whether each tick's commit had rows, which decides whether the keeper syncs it.
    had_rows: std.ArrayList(bool) = .empty,
    tables: std.ArrayList(TableName) = .empty,
    /// Room for the largest value a table holds, taken at the first check of rows and kept.
    value: ?[]u8 = null,
    /// The rows a store opened again holds, by table number, as the last check found them.
    held: []?u64 = &.{},
    /// The rows a stop left: it commits the last tick again, what lies still anchored at it.
    stopped: ?[]?u64 = null,
    /// Cuts as it stopped that left the stop's commit.
    stops_held: usize = 0,
    /// The bound that ended the run, if one did.
    bound: ?Bound = null,

    /// A bound reached: a clean stop where vanilla would have crashed. Armed at a tick, the disk's
    /// limit or the kernel's death, or from the start, the entities' memory.
    pub const Bound = struct { reason: anyerror, armed: u64, reached: u64 };

    pub fn deinit(self: *Tape) void {
        if (self.value) |value| self.allocator.free(value);
        self.allocator.free(self.held);
        if (self.stopped) |stopped| self.allocator.free(stopped);
        for (self.inputs.items) |bytes| self.allocator.free(bytes);
        self.inputs.deinit(self.allocator);
        self.digests.deinit(self.allocator);
        self.log_ends.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.crashes.deinit(self.allocator);
        for (self.rows.items) |hashes| self.allocator.free(hashes);
        self.rows.deinit(self.allocator);
        self.had_rows.deinit(self.allocator);
        for (self.tables.items) |table| self.allocator.free(table.space);
        self.tables.deinit(self.allocator);
    }

    /// A tick's record, kept for the replay.
    pub fn keepInputs(self: *Tape, bytes: []const u8) !void {
        try self.inputs.append(self.allocator, try self.allocator.dupe(u8, bytes));
    }

    /// The record of the next tick to replay.
    pub fn nextInputs(self: *Tape) ![]const u8 {
        if (self.replayed == self.inputs.items.len) return error.ReplayRanOut;
        self.replayed += 1;
        return self.inputs.items[self.replayed - 1];
    }

    /// The tick digest as the tick ends, every part of it.
    pub fn record(self: *Tape, simulation: *Simulation) !void {
        try self.digests.append(self.allocator, try self.take(simulation));
    }

    /// Where the keeper's log ends as the tick's turns end.
    pub fn keepLogEnd(self: *Tape, keeper: *const Keeper) !void {
        try self.log_ends.append(self.allocator, keeper.log.end());
    }

    fn take(self: *Tape, simulation: *Simulation) !Digests.Snapshot {
        const parts = simulation.digests.registered();
        if (self.count == 0) {
            for (parts, self.names[0..parts.len]) |part, *name| name.* = part.name;
            self.count = parts.len;
        }
        if (parts.len != self.count) return error.DigestPartsChanged;
        var snapshot: Digests.Snapshot = @splat(0);
        try simulation.digests.take(&snapshot);
        return snapshot;
    }

    /// Every table's rows as the tick's commit left them, the keeper stepped until it took it.
    pub fn keepRows(self: *Tape, keeper: *Keeper, tick: u64) !void {
        assert(self.rows.items.len + 1 == tick);
        var found = keeper.audited(&self.audits);
        while (found.tick < tick) {
            if (!keeper.step(std.math.maxInt(usize))) return keeper.failure orelse error.KeeperStalled;
            found = keeper.audited(&self.audits);
        }
        assert(found.tick == tick);
        const hashes = try self.allocator.alloc(?u64, found.tables.len);
        for (hashes, found.tables) |*hash, audit| hash.* = if (audit.begun) audit.rows_hash else null;
        try self.had_rows.append(self.allocator, found.rows);
        try self.rows.append(self.allocator, hashes);
    }

    /// The tick a power cut must leave when the keeper called `durable` durable: the last tick at or
    /// before it whose commit the keeper syncs, one with rows or the first after one with rows. Those
    /// after it hold no rows, and their markers may be lost. A tick not kept yet counts as synced.
    pub fn mustHold(self: *const Tape, durable: u64) u64 {
        var tick = durable;
        while (tick > 0 and tick <= self.had_rows.items.len) : (tick -= 1) {
            const rows = self.had_rows.items[tick - 1];
            const after_rows = tick >= 2 and self.had_rows.items[tick - 2];
            if (rows or after_rows) break;
        }
        return tick;
    }

    /// The tick's rows, if its commit reached the keeper, when a run ended in it: a bound or a
    /// failed disk may have come after its commit. The keeper takes what it was handed first, as
    /// the stop that lets the server go would: a full disk elsewhere leaves the log its commit.
    pub fn keepRowsIfCommitted(self: *Tape, keeper: *Keeper, tick: u64) !void {
        if (self.rows.items.len + 1 != tick) return;
        if (keeper.tick.load(.acquire) < tick) return;
        while (keeper.audited(&self.audits).tick < tick) if (!keeper.step(std.math.maxInt(usize))) return;
        try self.keepRows(keeper, tick);
    }

    /// Where each table the keeper was handed rows for is, for a store opened again: those not kept yet.
    pub fn keepTables(self: *Tape, keeper: *Keeper, store: *storage.Store) !void {
        const last = self.rows.items[self.rows.items.len - 1];
        for (self.tables.items.len..last.len) |number| {
            const table = keeper.tableOfNumber(number);
            try self.tables.append(self.allocator, .{ .space = try self.allocator.dupe(u8, store.spaceName(table.space.id)), .directory = table.directory, .offset = table.root_offset });
        }
    }

    /// Holds every table of a store opened again after a crash to its rows as the crash's tick
    /// committed them. Whether all agreed.
    /// A cut while a stop runs leaves the last tick's commit or the stop's, whole: rows of either.
    pub fn rowsAgree(self: *Tape, store: *storage.Store, resources: *records.Resources, crash: Crash, writer: *std.Io.Writer) !bool {
        const held = try self.rowsHeld(store, resources, crash.tick);
        if (crash.why == .stop) if (self.stopped) |stopped| if (same(held, stopped)) {
            self.stops_held += 1;
            return true;
        };
        var agreed = true;
        for (self.rows.items[crash.tick - 1], held, 0..) |expected, found, number| {
            const hash = found orelse continue;
            if (hash == expected.?) continue;
            const name = self.tables.items[number];
            try writer.print("fuzz seed={d}: a crash after tick {d} ({t}) recovered other rows of {s}", .{ self.seed, crash.tick, crash.why, name.space });
            if (name.directory) |directory| try writer.print("@{d}+{d}", .{ @backingInt(directory), name.offset });
            try writer.writeAll(" than the tick committed\n");
            agreed = false;
        }
        return agreed;
    }

    /// The rows the stop left, from the store it closed, opened again.
    pub fn keepStopped(self: *Tape, store: *storage.Store, resources: *records.Resources) !void {
        assert(self.stopped == null);
        self.stopped = try self.allocator.dupe(?u64, try self.rowsHeld(store, resources, self.rows.items.len));
    }

    /// Every table's rows a store opened again holds, hashed as the keeper audits them, by number:
    /// none for a table the tick never wrote, nor for one terrain times.
    fn rowsHeld(self: *Tape, store: *storage.Store, resources: *records.Resources, tick: u64) ![]?u64 {
        if (self.value == null) self.value = try self.allocator.alloc(u8, Keeper.audit_value_max);
        const expected = self.rows.items[tick - 1];
        if (self.held.len < expected.len) {
            self.allocator.free(self.held);
            self.held = &.{};
            self.held = try self.allocator.alloc(?u64, expected.len);
        }
        const held = self.held[0..expected.len];
        for (expected, held, 0..) |hash, *found, number| {
            found.* = null;
            if (hash == null) continue;
            const name = self.tables.items[number];
            if (name.terrainTimed()) continue;
            const space = try store.openSpace(name.space);
            const table = if (name.directory) |directory| records.Table.rooted(space, directory, name.offset, resources) else records.Table.init(space, resources);
            found.* = try Keeper.tableHash(table, self.value.?);
        }
        return held;
    }

    /// Holds the ground a store opened again after a crash holds to the ground as the crash's tick
    /// committed it, section by section where both have the section. Whether all agreed.
    pub fn groundAgrees(self: *Tape, found_ground: *const Ground, crash: Crash, writer: *std.Io.Writer) !bool {
        var agreed = true;
        for (crash.ground.?, found_ground, 0..) |kept, found, index| {
            const one = kept orelse continue;
            const two = found orelse continue;
            if (one == two) continue;
            try writer.print("fuzz seed={d}: a crash after tick {d} ({t}) recovered another ground section {d} than the tick committed\n", .{ self.seed, crash.tick, crash.why, index });
            agreed = false;
        }
        return agreed;
    }

    pub fn note(self: *Tape, tick: u64, explorer: []const u8, what: []const u8) !void {
        try self.events.append(self.allocator, .{ .tick = tick, .explorer = explorer, .what = what });
    }

    /// Whether the harness let the guest join at `tick`. Events are noted in tick order.
    pub fn guestJoined(self: *const Tape, tick: u64) bool {
        const Order = struct {
            fn compare(at: u64, event: Event) std.math.Order {
                return std.math.order(at, event.tick);
            }
        };
        const first = std.sort.lowerBound(Event, self.events.items, tick, Order.compare);
        for (self.events.items[first..]) |event| {
            if (event.tick != tick) return false;
            if (std.mem.eql(u8, event.explorer, "harness") and std.mem.eql(u8, event.what, "guest_join")) return true;
        }
        return false;
    }

    pub fn crashAfter(self: *Tape, tick: u64, why: Why, ground: Ground) !void {
        try self.crashes.append(self.allocator, .{ .tick = tick, .why = why, .ground = ground });
    }

    /// Holds another run's tick to this run's, on every part. Where they part, says so with the
    /// parts that differ and the events of the twenty ticks before. A tick this run reached a bound
    /// in has no digest: another run that finishes it parted as well.
    pub fn agrees(self: *Tape, simulation: *Simulation, tick: u64, label: []const u8, writer: *std.Io.Writer) !bool {
        if (tick > self.digests.items.len) {
            const bound = self.bound.?;
            assert(bound.reached == tick);
            try writer.print("fuzz seed={d}: {s} finished tick {d}, in which the run it follows reached {t}\n", .{ self.seed, label, tick, bound.reason });
            return false;
        }
        const other = try self.take(simulation);
        const kept = &self.digests.items[tick - 1];
        if (std.mem.eql(u64, kept[0..self.count], other[0..self.count])) return true;
        try writer.print("fuzz seed={d}: {s} parted from the run it follows at tick {d} in", .{ self.seed, label, tick });
        for (self.names[0..self.count], kept[0..self.count], other[0..self.count]) |name, one, two| if (one != two) try writer.print(" {s}", .{name});
        try writer.writeAll(", after");
        for (self.events.items) |event| if (event.tick <= tick and event.tick + 20 >= tick) try writer.print(" {s}.{s}@{d}", .{ event.explorer, event.what, event.tick });
        try writer.writeAll("\n");
        return false;
    }

    /// Holds another run's log to this run's as the tick's turns end. A tick this run reached a
    /// bound in has no end kept: the bounds are held to each other instead.
    pub fn logAgrees(self: *const Tape, keeper: *const Keeper, tick: u64, label: []const u8, writer: *std.Io.Writer) !bool {
        if (tick > self.log_ends.items.len) return true;
        const kept = self.log_ends.items[tick - 1];
        const other = keeper.log.end();
        if (kept == other) return true;
        try writer.print("fuzz seed={d}: {s} parted from the run it follows at tick {d} in its log, which ends at {d} where that one's ended at {d}\n", .{ self.seed, label, tick, other, kept });
        return false;
    }
};

fn same(one: []const ?u64, two: []const ?u64) bool {
    if (one.len != two.len) return false;
    for (one, two) |a, b| {
        if ((a == null) != (b == null)) return false;
        if (a != null and a.? != b.?) return false;
    }
    return true;
}

/// True `percent` times in a hundred.
pub fn chance(r: std.Random, percent: f64) bool {
    return r.float(f64) * 100 < percent;
}
