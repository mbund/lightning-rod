//! Entities kept for good: two rows each, under the column it was in when saved, so a column
//! comes back with one scan. Its motion row holds what changes nearly every tick, its rest row
//! what seldom does, and a row is handed over only when it says something new. Written at
//! checkpoints and as a column leaves memory, read as one comes back.

const std = @import("std");
const records = @import("records");
const assert = std.debug.assert;
const storage = @import("storage");
const space_module = @import("space.zig");

pub const Id = u64;
pub const Column = space_module.Column;

pub const key_bytes = 1 + 4 + 4 + 4 + 8 + 1;

pub const Key = [key_bytes]u8;

/// Which of an entity's rows a key names: its rest first, so a scan meets it before its motion.
pub const Part = enum(u8) { rest = 0, motion = 1 };

/// Columns in key order by world, then x, then z, each flipped to sort as unsigned.
pub fn key(prefix: u8, column: Column, entity: Id, part: Part) Key {
    var bytes: Key = undefined;
    bytes[0] = prefix;
    std.mem.writeInt(u32, bytes[1..5], column.world, .big);
    std.mem.writeInt(u32, bytes[5..9], @as(u32, @bitCast(column.x)) ^ 0x8000_0000, .big);
    std.mem.writeInt(u32, bytes[9..13], @as(u32, @bitCast(column.z)) ^ 0x8000_0000, .big);
    std.mem.writeInt(u64, bytes[13..21], entity, .big);
    bytes[21] = @backingInt(part);
    return bytes;
}

pub fn idOf(bytes: []const u8) Id {
    return std.mem.readInt(u64, bytes[13..21], .big);
}

pub fn columnOf(bytes: []const u8) Column {
    return .{
        .world = std.mem.readInt(u32, bytes[1..5], .big),
        .x = @bitCast(std.mem.readInt(u32, bytes[5..9], .big) ^ 0x8000_0000),
        .z = @bitCast(std.mem.readInt(u32, bytes[9..13], .big) ^ 0x8000_0000),
    };
}

fn partOf(bytes: []const u8) !Part {
    return std.enums.fromInt(Part, bytes[21]) orelse error.Corrupt;
}

/// A body's motion as its motion row begins: position, velocity, yaw and pitch, nothing between.
pub const Motion = struct {
    position: [3]f64,
    velocity: [3]f64,
    yaw: f32,
    pitch: f32,

    pub const bytes = 3 * 8 + 3 * 8 + 4 + 4;

    pub fn encode(self: Motion) [bytes]u8 {
        var out: [bytes]u8 = undefined;
        for (self.position ++ self.velocity, 0..) |value, at| std.mem.writeInt(u64, out[at * 8 ..][0..8], @bitCast(value), .little);
        std.mem.writeInt(u32, out[48..52], @bitCast(self.yaw), .little);
        std.mem.writeInt(u32, out[52..56], @bitCast(self.pitch), .little);
        return out;
    }

    pub fn decode(from: *const [bytes]u8) !Motion {
        var self: Motion = .{
            .position = undefined,
            .velocity = undefined,
            .yaw = @bitCast(std.mem.readInt(u32, from[48..52], .little)),
            .pitch = @bitCast(std.mem.readInt(u32, from[52..56], .little)),
        };
        for (&self.position, 0..) |*value, at| value.* = @bitCast(std.mem.readInt(u64, from[at * 8 ..][0..8], .little));
        for (&self.velocity, 0..) |*value, at| value.* = @bitCast(std.mem.readInt(u64, from[24 + at * 8 ..][0..8], .little));
        var finite = std.math.isFinite(self.yaw) and std.math.isFinite(self.pitch);
        for (self.position ++ self.velocity) |value| finite = finite and std.math.isFinite(value);
        if (!finite) return error.Corrupt;
        return self;
    }
};

/// Where the runs of a store ended, which rows an earlier run wrote need: an entity's rows stand
/// for its still ticks while it takes its turns, and nothing ticks one out of memory, so the rows
/// of a run that ended with it in memory stand for its still ticks up to that run's end and none
/// after, however long its column stays out of memory since. A run ends where the next opens, so
/// each run keeps the tick it opened at, under a key of its own in the entities' table.
pub const Runs = struct {
    /// Where this run's open is kept. None for entities started outside a server, whose runs are
    /// all this one.
    table: ?records.Table,
    /// The tick this run opened the store at: the end of the run before it.
    opened: u64,
    /// The tick each run kept opening at, in order, all read as the server starts. Rows anchored
    /// at or before the first are of runs that kept none, which anchored their still entities as
    /// they stopped.
    kept_opens: []const u64,
    /// Whether this run's open is kept: its first checkpoint keeps it.
    kept: bool,

    const prefix: u8 = 1;

    fn tickKey(tick: u64) [9]u8 {
        var bytes: [9]u8 = undefined;
        bytes[0] = prefix;
        std.mem.writeInt(u64, bytes[1..9], tick, .big);
        return bytes;
    }

    /// Runs of entities with no store: every row is this run's.
    pub fn none(opened: u64) Runs {
        return .{ .table = null, .opened = opened, .kept_opens = &.{}, .kept = true };
    }

    /// The runs a store kept, this one opened at `opened`.
    pub fn open(allocator: std.mem.Allocator, table: records.Table, opened: u64) !Runs {
        var opens: std.ArrayList(u64) = .empty;
        var after: [9]u8 = undefined;
        after[0] = prefix;
        var cursor: records.ScanCursor = .{ .after = &after, .after_len = 1, .before = &.{prefix + 1} };
        var more = true;
        while (more) {
            var keys: [records.Table.read_batch_size][9]u8 = undefined;
            var entries: [records.Table.read_batch_size]records.ScanKey = undefined;
            for (&entries, &keys) |*entry, *bytes| entry.* = .{ .key = bytes };
            const result = try table.scanKeys(&cursor, &entries);
            more = result.more;
            for (keys[0..result.count], entries[0..result.count]) |*bytes, entry| {
                if (entry.key_len != bytes.len) return error.Corrupt;
                try opens.append(allocator, std.mem.readInt(u64, bytes[1..9], .big));
            }
        }
        const kept = std.sort.binarySearch(u64, opens.items, opened, compareTicks) != null;
        return .{ .table = table, .opened = opened, .kept_opens = opens.items, .kept = kept };
    }

    fn compareTicks(wanted: u64, tick: u64) std.math.Order {
        return std.math.order(wanted, tick);
    }

    /// Keeps this run's open, once, in `table`, the entities' table as a checkpoint writes it.
    pub fn keep(self: *Runs, table: records.Table) !void {
        if (self.kept) return;
        try table.put(&tickKey(self.opened), &.{});
        self.kept = true;
    }

    /// The last tick an entity whose rows were anchored at `written` took its turns through, as
    /// far as its rows go: for rows of this run, the tick before `tick`, the first it takes its
    /// turn in again; for rows of an earlier run, the end of that run.
    pub fn through(self: *const Runs, written: u64, tick: u64) !u64 {
        assert(written != 0);
        if (written > self.opened) return tick -| 1;
        const opens = self.kept_opens;
        if (opens.len == 0 or written <= opens[0]) return written;
        // This run's open, if not kept yet, is the last end of all.
        const next = std.sort.lowerBound(u64, opens, written, compareTicks);
        const end = if (next < opens.len) opens[next] else self.opened;
        if (end > self.opened) return error.Corrupt;
        return end;
    }
};

/// Where an entity's rows lie in the store, none before its first save, and what each said as
/// last written, by its hash: a row that would say the same again is not handed over.
pub const Stored = struct {
    column: ?Column = null,
    motion: u64 = 0,
    rest: u64 = 0,
};

/// How a kind's entities are kept: the prefix of their keys, and the bytes of each row.
pub const Layout = struct {
    prefix: u8,
    /// What follows the motion in its row: what of the kind changes as often.
    tail: usize = 0,
    /// The tail's last bytes, whose change alone writes nothing: a mob's random state, which
    /// vanilla keeps none of.
    quiet: usize = 0,
    rest: usize,
    /// For a kind whose still entities change every tick on a closed form, as a resting item's
    /// fall and counts do: the most still ticks a row may stand for. The motion row then ends in
    /// its anchor, the tick it was written after while its entity was taking its turns, or 0
    /// where it was not. A fresh start takes the still ticks since the anchor on the closed form,
    /// those up to the end of the run that wrote it where an earlier run did (`Runs`), so a still
    /// entity's rows are written only when something else changes, when it stops or
    /// starts taking its turns, and at least once every `still` ticks.
    still: u64 = 0,
};

/// A kind's rows: written only where they say something new, read back an entity at a time.
pub fn Rows(comptime layout: Layout) type {
    assert(layout.quiet <= layout.tail);
    assert(layout.still == 0 or layout.quiet == 0);
    return struct {
        const anchor_bytes = if (layout.still == 0) 0 else 8;
        pub const motion_row = Motion.bytes + layout.tail + anchor_bytes;
        pub const rest_row = layout.rest;
        /// The most still ticks a row stands for, none for a kind without still rows.
        pub const still = layout.still;
        const value_bytes = @max(motion_row, rest_row);

        /// An entity's two rows, as written and as read back.
        pub const Record = struct { motion: [motion_row]u8, rest: [rest_row]u8 };

        /// Its rows stand for the still ticks after `running`, the tick they are written after
        /// while its entity takes its turns, or for none.
        pub fn anchor(record: *Record, running: ?u64) void {
            comptime assert(layout.still != 0);
            assert(running != 0);
            std.mem.writeInt(u64, record.motion[motion_row - 8 ..][0..8], running orelse 0, .little);
        }

        /// The still ticks a fresh start takes a record read back on, as its rows stood for
        /// them, before its entity's first turn in `tick`: those it took its turns through since
        /// they were written, none it lay out of memory through.
        pub fn stillTicks(record: *const Record, runs: *const Runs, tick: u64) !u64 {
            comptime assert(layout.still != 0);
            const written = std.mem.readInt(u64, record.motion[motion_row - 8 ..][0..8], .little);
            if (written == 0) return 0;
            const through = try runs.through(written, tick);
            if (written > through or through - written > layout.still) return error.Corrupt;
            return through - written;
        }

        /// The rows last written for an entity, where `stored` says they are, into `record`:
        /// for checks. False for one with none.
        pub fn fetch(table: records.Table, entity: Id, stored: Stored, record: *Record) !bool {
            const column = stored.column orelse return false;
            const rest = try table.get(&key(layout.prefix, column, entity, .rest), &record.rest) orelse return error.Corrupt;
            const motion = try table.get(&key(layout.prefix, column, entity, .motion), &record.motion) orelse return error.Corrupt;
            if (rest != rest_row or motion != motion_row) return error.Corrupt;
            return true;
        }

        /// What a record's rows say, kept under a column.
        pub fn said(record: *const Record, column: Column) Stored {
            return .{
                .column = column,
                .motion = std.hash.Wyhash.hash(0, record.motion[0 .. motion_row - layout.quiet]),
                .rest = std.hash.Wyhash.hash(0, &record.rest),
            };
        }

        pub const Writer = struct {
            batch: Batch(value_bytes),

            pub fn init(table: records.Table) Writer {
                return .{ .batch = .{ .table = table } };
            }

            /// An entity's rows under the column it is in: each handed over only if it says
            /// something new, and both where it moved to another column, whose rows go.
            pub fn save(self: *Writer, entity: Id, stored: *Stored, here: Column, record: *const Record) !void {
                const now = said(record, here);
                const moved = if (stored.column) |was| !std.meta.eql(was, here) else true;
                if (moved) if (stored.column) |was| try self.drop(entity, was);
                if (moved or now.rest != stored.rest) try self.batch.put(key(layout.prefix, here, entity, .rest), &record.rest);
                if (moved or now.motion != stored.motion) try self.batch.put(key(layout.prefix, here, entity, .motion), &record.motion);
                stored.* = now;
            }

            /// An entity's rows gone from the store, if it has any.
            pub fn forget(self: *Writer, entity: Id, stored: *Stored) !void {
                const column = stored.column orelse return;
                try self.drop(entity, column);
                stored.* = .{};
            }

            fn drop(self: *Writer, entity: Id, column: Column) !void {
                try self.batch.delete(key(layout.prefix, column, entity, .rest));
                try self.batch.delete(key(layout.prefix, column, entity, .motion));
            }

            pub fn flush(self: *Writer) !void {
                try self.batch.flush();
            }
        };

        /// A column's entities, each its two rows joined.
        pub const Reader = struct {
            rows: ColumnReader(value_bytes),
            found: [16]ColumnReader(value_bytes).Row = undefined,
            count: usize = 0,
            at: usize = 0,
            record: Record = undefined,

            pub const Entity = struct { id: Id, record: *const Record };

            pub fn init(table: records.Table, column: Column) Reader {
                return .{ .rows = .init(table, layout.prefix, column) };
            }

            /// The next entity, good until the next call.
            pub fn next(self: *Reader) !?Entity {
                var rest: ?Id = null;
                while (true) {
                    if (self.at == self.count) {
                        self.count = (try self.rows.next(&self.found)).len;
                        self.at = 0;
                        if (self.count == 0) {
                            if (rest != null) return error.Corrupt;
                            return null;
                        }
                    }
                    const row = self.found[self.at];
                    self.at += 1;
                    switch (row.part) {
                        .rest => {
                            if (rest != null or row.value.len != rest_row) return error.Corrupt;
                            @memcpy(&self.record.rest, row.value);
                            rest = row.id;
                        },
                        .motion => {
                            if ((rest orelse return error.Corrupt) != row.id or row.value.len != motion_row) return error.Corrupt;
                            @memcpy(&self.record.motion, row.value);
                            return .{ .id = row.id, .record = &self.record };
                        },
                    }
                }
            }
        };

        pub const Prefetch = PrefetchOf(value_bytes, layout.prefix, Reader);
    };
}

/// Writes gathered and put in batches.
pub fn Batch(comptime value_bytes: usize) type {
    return struct {
        const Self = @This();

        table: records.Table,
        keys: [records.Table.write_batch_size]Key = undefined,
        values: [records.Table.write_batch_size][value_bytes]u8 = undefined,
        lengths: [records.Table.write_batch_size]usize = undefined,
        writes: [records.Table.write_batch_size]records.Write = undefined,
        count: usize = 0,

        pub fn put(self: *Self, record: Key, value: []const u8) !void {
            std.debug.assert(value.len <= value_bytes);
            self.keys[self.count] = record;
            @memcpy(self.values[self.count][0..value.len], value);
            self.writes[self.count] = .{ .key = &self.keys[self.count], .value = self.values[self.count][0..value.len] };
            try self.advance();
        }

        pub fn delete(self: *Self, record: Key) !void {
            self.keys[self.count] = record;
            self.writes[self.count] = .{ .key = &self.keys[self.count], .value = null };
            try self.advance();
        }

        fn advance(self: *Self) !void {
            self.count += 1;
            if (self.count == self.writes.len) try self.flush();
        }

        pub fn flush(self: *Self) !void {
            if (self.count > 0) try self.table.putBatch(self.writes[0..self.count]);
            self.count = 0;
        }
    };
}

/// The rows of one column, a batch at a time: each row's key and value are the reader's own.
pub fn ColumnReader(comptime value_bytes: usize) type {
    return struct {
        const Self = @This();

        table: records.Table,
        after: Key,
        after_len: usize,
        before: [13]u8,
        before_len: usize = 13,
        keys: [16]Key = undefined,
        values: [16][value_bytes]u8 = undefined,
        entries: [16]records.ScanEntry = undefined,
        more: bool = true,

        pub const Row = struct { id: Id, part: Part, value: []const u8 };

        pub fn init(table: records.Table, prefix: u8, column: Column) Self {
            const range = columnRange(prefix, column);
            var self: Self = .{ .table = table, .after = undefined, .after_len = 13, .before = range.next };
            @memcpy(self.after[0..13], &range.first);
            return self;
        }

        pub fn next(self: *Self, rows: []Row) ![]Row {
            if (!self.more) return rows[0..0];
            for (&self.entries, &self.keys, &self.values) |*entry, *row_key, *value| entry.* = .{ .key = row_key, .value = value };
            var cursor: records.ScanCursor = .{ .after = &self.after, .after_len = self.after_len, .before = self.before[0..self.before_len] };
            const count = @min(rows.len, self.entries.len);
            const result = try self.table.scan(&cursor, self.entries[0..count]);
            self.after_len = cursor.after_len;
            self.more = result.more;
            for (self.entries[0..result.count], rows[0..result.count]) |entry, *row| {
                if (entry.key_len != key_bytes) return error.Corrupt;
                row.* = .{ .id = idOf(entry.key[0..key_bytes]), .part = try partOf(entry.key[0..key_bytes]), .value = entry.value[0..entry.value_len] };
            }
            return rows[0..result.count];
        }
    };
}

/// The first rows of up to `batch` columns, read in one turn of the store's keeper, and a reader
/// for each column going on from them: most columns hold fewer, so need nothing more.
/// Where a column's records begin, and where the next column's do, which bounds them.
fn columnRange(prefix: u8, column: Column) struct { first: [13]u8, next: [13]u8 } {
    const first = key(prefix, column, 0, .rest)[0..13].*;
    var next = first;
    var at: usize = 12;
    while (true) : (at -= 1) {
        next[at], const overflow = @addWithOverflow(next[at], 1);
        if (overflow == 0) break;
        if (at == 0) break;
    }
    return .{ .first = first, .next = next };
}

/// Columns that hold records, found among many in one turn of the store's keeper, each then read
/// whole: most columns hold none, and a turn costs a wake and a wait however little it reads.
/// Columns next to each other along z lie next to each other in the store, so a run of them is
/// one range: a player's square is a range a row.
fn PrefetchOf(comptime value_bytes: usize, comptime prefix: u8, comptime Reader: type) type {
    return struct {
        const Self = @This();
        pub const batch = 192;
        keys: [batch]Key = undefined,
        values: [batch][value_bytes]u8 = undefined,
        entries: [batch]records.ScanEntry = undefined,
        afters: [batch]Key = undefined,
        befores: [batch][13]u8 = undefined,
        reader: Reader = undefined,

        /// Every column's records, to `each` a column at a time, in the order given. A column
        /// that holds none is not given.
        pub fn load(self: *Self, table: records.Table, columns: []const Column, comptime Context: type, context: *Context, comptime each: fn (*Context, Column, *Reader) anyerror!void) !void {
            var start: usize = 0;
            while (start < columns.len) {
                var ends: [batch]usize = undefined;
                var firsts: [batch]usize = undefined;
                var cursors: [batch]records.ScanCursor = undefined;
                var scans: [batch]records.Table.Scan = undefined;
                var runs: usize = 0;
                while (runs < batch and start < columns.len) : (runs += 1) {
                    var end = start + 1;
                    while (end < columns.len and nextAlongZ(columns[end - 1], columns[end])) end += 1;
                    firsts[runs] = start;
                    ends[runs] = end;
                    @memcpy(self.afters[runs][0..13], &columnRange(prefix, columns[start]).first);
                    self.befores[runs] = columnRange(prefix, columns[end - 1]).next;
                    self.entries[runs] = .{ .key = &self.keys[runs], .value = &self.values[runs] };
                    cursors[runs] = .{ .after = &self.afters[runs], .after_len = 13, .before = &self.befores[runs] };
                    scans[runs] = .{ .cursor = &cursors[runs], .output = self.entries[runs..][0..1] };
                    start = end;
                }
                try table.scanMany(scans[0..runs]);
                for (scans[0..runs], firsts[0..runs], ends[0..runs], 0..) |scan, first, end, at| {
                    var found = scan.result.count;
                    var index = first;
                    while (found != 0) {
                        // The first column of the rest of the run that holds records.
                        const entry = self.entries[at];
                        if (entry.key_len != key_bytes) return error.Corrupt;
                        const holder = columnOf(entry.key[0..key_bytes]);
                        while (index < end and !std.meta.eql(columns[index], holder)) index += 1;
                        if (index == end) return error.Corrupt;
                        self.reader = .init(table, holder);
                        try each(context, holder, &self.reader);
                        index += 1;
                        if (index == end) break;
                        @memcpy(self.afters[at][0..13], &columnRange(prefix, columns[index]).first);
                        var rest: records.ScanCursor = .{ .after = &self.afters[at], .after_len = 13, .before = &self.befores[at] };
                        found = (try table.scan(&rest, self.entries[at..][0..1])).count;
                    }
                }
            }
        }

        fn nextAlongZ(a: Column, b: Column) bool {
            return a.world == b.world and a.x == b.x and @as(i64, a.z) + 1 == b.z;
        }
    };
}

/// Rows of a test kind: a motion with four bytes of tail, the last two quiet, and four bytes of
/// rest.
const Test = Rows(.{ .prefix = 3, .tail = 4, .quiet = 2, .rest = 4 });
/// The same rows under another prefix, which a reader of the first may not give.
const Other = Rows(.{ .prefix = 4, .tail = 4, .quiet = 2, .rest = 4 });

fn testRecord(value: u32) Test.Record {
    var record: Test.Record = .{ .motion = undefined, .rest = undefined };
    record.motion[0..Motion.bytes].* = (Motion{ .position = .{ @floatFromInt(value), 64, 0 }, .velocity = @splat(0), .yaw = 0, .pitch = 0 }).encode();
    std.mem.writeInt(u32, record.motion[Motion.bytes..][0..4], value, .little);
    std.mem.writeInt(u32, &record.rest, value, .little);
    return record;
}

const TestStore = struct {
    arena: std.heap.ArenaAllocator,
    store: storage.Store,
    table: records.Table,

    fn init(self: *TestStore, io: std.Io) !void {
        self.arena = .init(std.testing.allocator);
        self.store = try storage.Store.init(std.testing.allocator, io, .{ .path = "rows", .io_mode = .standard });
        const workspaces = try records.Workspaces.init(self.arena.allocator(), io, .{});
        self.table = records.Table.init(try self.store.openSpace("rows"), workspaces.resources);
    }

    fn deinit(self: *TestStore) void {
        self.store.deinit();
        self.arena.deinit();
    }
};

const DeterministicIo = storage.system.DeterministicIo;

test "a row is handed over only when it says something new, both when the column changes" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var test_store: TestStore = undefined;
    try test_store.init(io);
    defer test_store.deinit();
    var writer: Test.Writer = .init(test_store.table);
    var stored: Stored = .{};
    const here: Column = .{ .world = 0, .x = 1, .z = 2 };
    var record = testRecord(7);
    try writer.save(9, &stored, here, &record);
    try std.testing.expectEqual(@as(usize, 2), writer.batch.count);
    try writer.save(9, &stored, here, &record);
    try std.testing.expectEqual(@as(usize, 2), writer.batch.count);
    // The quiet bytes alone write nothing.
    record.motion[Test.motion_row - 1] +%= 1;
    try writer.save(9, &stored, here, &record);
    try std.testing.expectEqual(@as(usize, 2), writer.batch.count);
    // A motion writes its row alone.
    record.motion[0] +%= 1;
    try writer.save(9, &stored, here, &record);
    try std.testing.expectEqual(@as(usize, 3), writer.batch.count);
    // Another column: both rows go from the old and come under the new.
    try writer.save(9, &stored, .{ .world = 0, .x = 1, .z = 3 }, &record);
    try std.testing.expectEqual(@as(usize, 7), writer.batch.count);
    try writer.flush();
    var buffer: [Test.motion_row]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), try test_store.table.get(&key(3, here, 9, .rest), &buffer));
    try std.testing.expectEqual(@as(?usize, Test.motion_row), try test_store.table.get(&key(3, .{ .world = 0, .x = 1, .z = 3 }, 9, .motion), &buffer));
    try writer.forget(9, &stored);
    try writer.flush();
    try std.testing.expectEqual(@as(?usize, null), try test_store.table.get(&key(3, .{ .world = 0, .x = 1, .z = 3 }, 9, .motion), &buffer));
    try std.testing.expectEqual(@as(?Column, null), stored.column);
}

test "columns read a run at a time give each column's entities, their rows joined" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var test_store: TestStore = undefined;
    try test_store.init(io);
    defer test_store.deinit();
    var random = std.Random.DefaultPrng.init(91);
    // More columns than a run, some empty, some with more rows than one scan takes, and rows of
    // another prefix around them that may not be given.
    var columns: [70]Column = undefined;
    for (&columns, 0..) |*column, at| column.* = .{ .world = @intCast(at % 2), .x = @as(i32, @intCast(at)) - 35, .z = @as(i32, @intCast(at * 7 % 11)) - 5 };
    var counts: [columns.len]usize = undefined;
    var writer: Test.Writer = .init(test_store.table);
    var other: Other.Writer = .init(test_store.table);
    var total: usize = 0;
    for (columns, &counts) |column, *count| {
        count.* = random.random().uintLessThan(usize, 40);
        total += count.*;
        for (0..count.*) |row| {
            var stored: Stored = .{};
            try writer.save(row + 1, &stored, column, &testRecord(@intCast(row)));
            var other_stored: Stored = .{};
            const record = testRecord(@intCast(row));
            try other.save(row + 1, &other_stored, column, @ptrCast(&record));
        }
    }
    try writer.flush();
    try other.flush();
    const Context = struct {
        columns: []const Column,
        counts: []const usize,
        seen: usize = 0,

        fn each(self: *@This(), column: Column, reader: *Test.Reader) anyerror!void {
            const at = for (self.columns, 0..) |candidate, at| {
                if (std.meta.eql(candidate, column)) break at;
            } else return error.TestUnexpectedResult;
            var row: usize = 0;
            while (try reader.next()) |entity| : (row += 1) {
                try std.testing.expectEqual(@as(Id, row + 1), entity.id);
                try std.testing.expectEqualSlices(u8, &testRecord(@intCast(row)).motion, &entity.record.motion);
                try std.testing.expectEqualSlices(u8, &testRecord(@intCast(row)).rest, &entity.record.rest);
            }
            try std.testing.expectEqual(self.counts[at], row);
            self.seen += row;
        }
    };
    const reads = try test_store.arena.allocator().create(Test.Prefetch);
    var context: Context = .{ .columns = &columns, .counts = &counts };
    try reads.load(test_store.table, &columns, Context, &context, Context.each);
    try std.testing.expectEqual(total, context.seen);
}

test "a square read a row at a time gives the columns holding entities, in order, and none beside it" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var test_store: TestStore = undefined;
    try test_store.init(io);
    defer test_store.deinit();
    var random = std.Random.DefaultPrng.init(17);
    // A square of 20 by 20 in key order, more columns than a batch, as an area hands them over.
    const side = 20;
    var columns: [side * side]Column = undefined;
    for (&columns, 0..) |*column, at| column.* = .{ .world = 1, .x = @as(i32, @intCast(at / side)) - 10, .z = @as(i32, @intCast(at % side)) - 10 };
    var holding: [side * side]bool = @splat(false);
    var held: usize = 0;
    var writer: Test.Writer = .init(test_store.table);
    for (columns, &holding) |column, *holds| {
        if (random.random().uintLessThan(u8, 5) != 0) continue;
        holds.* = true;
        held += 1;
        // Some with more rows than one scan takes.
        for (0..1 + random.random().uintLessThan(usize, 20)) |row| {
            var stored: Stored = .{};
            try writer.save(row + 1, &stored, column, &testRecord(@intCast(row)));
        }
    }
    // Rows beside the square, on its rows and past its ends, of another world, and of another prefix.
    var other: Other.Writer = .init(test_store.table);
    for (0..side) |row| {
        const x = @as(i32, @intCast(row)) - 10;
        for ([_]Column{ .{ .world = 1, .x = x, .z = -11 }, .{ .world = 1, .x = x, .z = side - 10 }, .{ .world = 2, .x = x, .z = 0 } }) |beside| {
            var stored: Stored = .{};
            try writer.save(1, &stored, beside, &testRecord(9));
        }
        var stored: Stored = .{};
        const record = testRecord(9);
        try other.save(1, &stored, .{ .world = 1, .x = x, .z = 0 }, @ptrCast(&record));
    }
    try writer.flush();
    try other.flush();
    const Context = struct {
        given: [side * side]Column = undefined,
        count: usize = 0,

        fn each(self: *@This(), column: Column, reader: *Test.Reader) anyerror!void {
            self.given[self.count] = column;
            self.count += 1;
            var found: usize = 0;
            while (try reader.next()) |_| found += 1;
            try std.testing.expect(found != 0);
        }
    };
    const reads = try test_store.arena.allocator().create(Test.Prefetch);
    var context: Context = .{};
    try reads.load(test_store.table, &columns, Context, &context, Context.each);
    try std.testing.expectEqual(held, context.count);
    var next: usize = 0;
    for (columns, holding) |column, holds| if (holds) {
        try std.testing.expectEqual(column, context.given[next]);
        next += 1;
    };
}

/// Rows of a test kind whose still entities' rows stand for at most 10 still ticks.
const Still = Rows(.{ .prefix = 5, .tail = 4, .rest = 4, .still = 10 });

test "rows stand for the still ticks after their anchor, none out of turn, and no more than the most" {
    var record: Still.Record = .{ .motion = @splat(0), .rest = @splat(0) };
    Still.anchor(&record, 20);
    var runs: Runs = .none(0);
    try std.testing.expectEqual(@as(u64, 0), try Still.stillTicks(&record, &runs, 21));
    try std.testing.expectEqual(@as(u64, 10), try Still.stillTicks(&record, &runs, 31));
    try std.testing.expectError(error.Corrupt, Still.stillTicks(&record, &runs, 32));
    try std.testing.expectError(error.Corrupt, Still.stillTicks(&record, &runs, 20));
    // Anchored by a run that kept no ends, as it stopped: none, however late it comes back.
    var later: Runs = .none(5000);
    try std.testing.expectEqual(@as(u64, 0), try Still.stillTicks(&record, &later, 5001));
    // Where it takes its turns is part of what its rows say.
    const here: Column = .{ .world = 0, .x = 0, .z = 0 };
    var frozen = record;
    Still.anchor(&frozen, null);
    try std.testing.expectEqual(@as(u64, 0), try Still.stillTicks(&frozen, &runs, 1000));
    try std.testing.expect(Still.said(&record, here).motion != Still.said(&frozen, here).motion);
}

test "rows of every earlier run end where the next opened, however many there were" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 5 });
    defer deterministic.deinit();
    var test_store: TestStore = undefined;
    try test_store.init(deterministic.io());
    defer test_store.deinit();
    const allocator = test_store.arena.allocator();
    // More than one read of the table takes, opened every tenth tick from 10.
    const count = 2 * records.Table.read_batch_size + 1;
    for (1..count + 1) |run| {
        var runs: Runs = .{ .table = test_store.table, .opened = run * 10, .kept_opens = &.{}, .kept = false };
        try runs.keep(test_store.table);
    }
    const last = (count + 1) * 10;
    const runs: Runs = try .open(allocator, test_store.table, last);
    try std.testing.expect(!runs.kept);
    try std.testing.expectEqual(count, runs.kept_opens.len);
    // At or before the first open, no run kept its end.
    try std.testing.expectEqual(10, try runs.through(10, last + 5));
    for (1..count + 1) |run| {
        try std.testing.expectEqual((run + 1) * 10, try runs.through(run * 10 + 1, last + 5));
        if (run > 1) try std.testing.expectEqual(run * 10, try runs.through(run * 10, last + 5));
    }
    // This run's own rows go on up to now, and a run opened again at a tick kept keeps it once.
    try std.testing.expectEqual(last + 4, try runs.through(last + 1, last + 5));
    try std.testing.expect((try Runs.open(allocator, test_store.table, count * 10)).kept);
}
