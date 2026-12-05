//! Entities kept for good: one record each, under the column it was in when saved, so a column
//! comes back with one scan. Written at checkpoints and as a column leaves memory, read as one
//! comes back; nothing here is touched while entities tick.

const std = @import("std");
const records = @import("records");
const assert = std.debug.assert;
const storage = @import("storage");
const space_module = @import("space.zig");

pub const Id = u64;
pub const Column = space_module.Column;

pub const key_bytes = 1 + 4 + 4 + 4 + 8;

pub const Key = [key_bytes]u8;

/// Columns in key order by world, then x, then z, each flipped to sort as unsigned.
pub fn key(prefix: u8, column: Column, entity: Id) Key {
    var bytes: Key = undefined;
    bytes[0] = prefix;
    std.mem.writeInt(u32, bytes[1..5], column.world, .big);
    std.mem.writeInt(u32, bytes[5..9], @as(u32, @bitCast(column.x)) ^ 0x8000_0000, .big);
    std.mem.writeInt(u32, bytes[9..13], @as(u32, @bitCast(column.z)) ^ 0x8000_0000, .big);
    std.mem.writeInt(u64, bytes[13..21], entity, .big);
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

/// The records of one column, or of every column, a batch at a time: each row's key and value
/// are the reader's own.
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

        pub const Row = struct { id: Id, value: []const u8 };

        pub fn init(table: records.Table, prefix: u8, column: Column) Self {
            const range = columnRange(prefix, column);
            var self: Self = .{ .table = table, .after = undefined, .after_len = 13, .before = range.next };
            @memcpy(self.after[0..13], &range.first);
            return self;
        }

        /// Every record under a prefix, column by column.
        pub fn all(table: records.Table, prefix: u8) Self {
            std.debug.assert(prefix < std.math.maxInt(u8));
            var self: Self = .{ .table = table, .after = undefined, .after_len = 1, .before = undefined, .before_len = 1 };
            self.after[0] = prefix;
            self.before[0] = prefix + 1;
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
                row.* = .{ .id = idOf(entry.key[0..key_bytes]), .value = entry.value[0..entry.value_len] };
            }
            return rows[0..result.count];
        }
    };
}

/// The first rows of up to `batch` columns, read in one turn of the store's keeper, and a reader
/// for each column going on from them: most columns hold fewer, so need nothing more.
/// Where a column's records begin, and where the next column's do, which bounds them.
fn columnRange(prefix: u8, column: Column) struct { first: [13]u8, next: [13]u8 } {
    const first = key(prefix, column, 0)[0..13].*;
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
pub fn Prefetch(comptime value_bytes: usize) type {
    return struct {
        const Self = @This();
        pub const batch = 192;
        pub const Reader = ColumnReader(value_bytes);
        keys: [batch]Key = undefined,
        values: [batch][value_bytes]u8 = undefined,
        entries: [batch]records.ScanEntry = undefined,
        afters: [batch]Key = undefined,
        befores: [batch][13]u8 = undefined,
        reader: Reader = undefined,

        /// Every column's records, to `each` a column at a time, in the order given. A column
        /// that holds none is not given.
        pub fn load(self: *Self, table: records.Table, prefix: u8, columns: []const Column, comptime Context: type, context: *Context, comptime each: fn (*Context, Column, *Reader) anyerror!void) !void {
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
                        self.reader = .init(table, prefix, holder);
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

/// The spans of a kind's clock its runs had, kept one record a run, oldest first, each from where
/// the one before ended. The latest are in memory, in room made before anything is read, and an
/// older one, as only a column not loaded for that many runs asks for, is read from the store.
pub const Runs = struct {
    pub const Run = struct { start: u64, end: u64 };
    pub const room = 256;

    table: records.Table,
    prefix: u8,
    kept: []Run,
    count: usize = 0,
    /// Whether the store has runs older than those in memory.
    older: bool = false,

    pub fn init(allocator: std.mem.Allocator, table: records.Table, prefix: u8, kept: usize) !Runs {
        std.debug.assert(kept > 1);
        return .{ .table = table, .prefix = prefix, .kept = try allocator.alloc(Run, kept) };
    }

    /// Every run's span read again, as a run begins.
    pub fn read(self: *Runs) !void {
        self.count = 0;
        self.older = false;
        var reader: ColumnReader(8) = .all(self.table, self.prefix);
        var rows: [16]ColumnReader(8).Row = undefined;
        while (true) {
            const found = try reader.next(&rows);
            if (found.len == 0) return;
            for (found) |row| {
                const run = try parse(row);
                if (self.last()) |before| if (run.start != before.end) return error.Corrupt;
                if (self.count == self.kept.len) {
                    std.mem.copyForwards(Run, self.kept[0 .. self.count - 1], self.kept[1..]);
                    self.count -= 1;
                    self.older = true;
                }
                self.kept[self.count] = run;
                self.count += 1;
            }
        }
    }

    pub fn last(self: *const Runs) ?Run {
        return if (self.count == 0) null else self.kept[self.count - 1];
    }

    /// The end of the first run that reached `tick`.
    pub fn endReaching(self: *const Runs, tick: u64) !u64 {
        if (self.older and tick <= self.kept[0].start) {
            var reader: ColumnReader(8) = .all(self.table, self.prefix);
            var rows: [16]ColumnReader(8).Row = undefined;
            while (true) {
                const found = try reader.next(&rows);
                if (found.len == 0) return error.Corrupt;
                for (found) |row| {
                    const run = try parse(row);
                    if (tick <= run.end) return run.end;
                }
            }
        }
        for (self.kept[0..self.count]) |run| if (tick <= run.end) return run.end;
        return error.Corrupt;
    }

    /// The end of the run that began at `start`.
    pub fn endOf(self: *const Runs, start: u64) !u64 {
        for (self.kept[0..self.count]) |run| if (run.start == start) return run.end;
        var value: [8]u8 = undefined;
        const length = try self.table.get(&self.keyOf(start), &value) orelse return error.Corrupt;
        if (length != value.len) return error.Corrupt;
        return std.mem.readInt(u64, &value, .little);
    }

    /// The key of the run that began at `start`, its value its end, little-endian.
    pub fn keyOf(self: *const Runs, start: u64) Key {
        return key(self.prefix, .{ .world = 0, .x = 0, .z = 0 }, start);
    }

    fn parse(row: ColumnReader(8).Row) !Run {
        if (row.value.len != 8) return error.Corrupt;
        const run: Run = .{ .start = row.id, .end = std.mem.readInt(u64, row.value[0..8], .little) };
        if (run.end < run.start) return error.Corrupt;
        return run;
    }
};

test "keys sort columns by world, x and z, negatives before positives" {
    const a = key(5, .{ .world = 0, .x = -1, .z = 3 }, 9);
    const b = key(5, .{ .world = 0, .x = 0, .z = -7 }, 1);
    const c = key(5, .{ .world = 0, .x = 0, .z = 2 }, 1);
    try std.testing.expect(std.mem.order(u8, &a, &b) == .lt and std.mem.order(u8, &b, &c) == .lt);
    try std.testing.expectEqual(@as(Id, 9), idOf(&a));
    try std.testing.expectEqual(Column{ .world = 0, .x = -1, .z = 3 }, columnOf(&a));
}

test "runs past the room in memory are read from the store, in room made before" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = failing.allocator();
    const path = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/runs", .{temporary.sub_path});
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const workspaces = try records.Workspaces.init(arena.allocator(), io, .{});
    const table = records.Table.init(try store.openSpace("runs"), workspaces.resources);
    var few = try Runs.init(allocator, table, 7, 2);
    var all = try Runs.init(allocator, table, 7, 64);
    failing.fail_index = failing.alloc_index;
    for (0..40) |run| {
        const start: u64 = run * 10;
        var end: [8]u8 = undefined;
        std.mem.writeInt(u64, &end, start + 10, .little);
        try table.put(&few.keyOf(start), &end);
        try few.read();
        try all.read();
        try std.testing.expectEqual(start + 10, few.last().?.end);
        for (0..start + 11) |tick| try std.testing.expectEqual(try all.endReaching(tick), try few.endReaching(tick));
        for (0..run + 1) |at| try std.testing.expectEqual(at * 10 + 10, try few.endOf(at * 10));
        try std.testing.expectError(error.Corrupt, few.endReaching(start + 11));
        try std.testing.expectError(error.Corrupt, few.endOf(start + 10));
    }
    try std.testing.expect(few.older and !all.older);
}

test "columns read a run at a time give each column's rows as reading it alone does" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/columns", .{temporary.sub_path});
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const workspaces = try records.Workspaces.init(arena.allocator(), io, .{});
    const table = records.Table.init(try store.openSpace("columns"), workspaces.resources);
    var random = std.Random.DefaultPrng.init(91);
    // More columns than a run, some empty, some with more rows than one scan takes, and rows of
    // another prefix around them that neither may give.
    var columns: [70]Column = undefined;
    for (&columns, 0..) |*column, at| column.* = .{ .world = @intCast(at % 2), .x = @as(i32, @intCast(at)) - 35, .z = @as(i32, @intCast(at * 7 % 11)) - 5 };
    for (columns) |column| {
        const rows = random.random().uintLessThan(usize, 40);
        for (0..rows) |row| {
            var value: [4]u8 = undefined;
            std.mem.writeInt(u32, &value, @intCast(row), .little);
            try table.put(&key(3, column, row + 1), &value);
            try table.put(&key(4, column, row + 1), &value);
        }
    }
    const Context = struct {
        table: records.Table,
        seen: usize = 0,

        fn each(self: *@This(), column: Column, reader: *Prefetch(4).Reader) anyerror!void {
            var alone: ColumnReader(4) = .init(self.table, 3, column);
            var rows: [16]ColumnReader(4).Row = undefined;
            var expected: [16]ColumnReader(4).Row = undefined;
            while (true) {
                const found = try reader.next(&rows);
                const wanted = try alone.next(&expected);
                try std.testing.expectEqual(wanted.len, found.len);
                for (wanted, found) |a, b| {
                    try std.testing.expectEqual(a.id, b.id);
                    try std.testing.expectEqualSlices(u8, a.value, b.value);
                }
                self.seen += found.len;
                if (found.len == 0) return;
            }
        }
    };
    var reads = try arena.allocator().create(Prefetch(4));
    var context: Context = .{ .table = table };
    try reads.load(table, 3, &columns, Context, &context, Context.each);
    var total: usize = 0;
    var all: ColumnReader(4) = .all(table, 3);
    var rows: [16]ColumnReader(4).Row = undefined;
    while (true) {
        const found = try all.next(&rows);
        if (found.len == 0) break;
        total += found.len;
    }
    try std.testing.expectEqual(total, context.seen);
}

test "a square read a row at a time gives the columns holding records, in order, and none beside it" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const path = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/square", .{temporary.sub_path});
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const workspaces = try records.Workspaces.init(arena.allocator(), io, .{});
    const table = records.Table.init(try store.openSpace("square"), workspaces.resources);
    var random = std.Random.DefaultPrng.init(17);
    // A square of 20 by 20 in key order, more columns than a batch, as an area hands them over.
    const side = 20;
    var columns: [side * side]Column = undefined;
    for (&columns, 0..) |*column, at| column.* = .{ .world = 1, .x = @as(i32, @intCast(at / side)) - 10, .z = @as(i32, @intCast(at % side)) - 10 };
    var holding: [side * side]bool = @splat(false);
    var held: usize = 0;
    for (columns, &holding) |column, *holds| {
        if (random.random().uintLessThan(u8, 5) != 0) continue;
        holds.* = true;
        held += 1;
        // Some with more rows than one scan takes.
        for (0..1 + random.random().uintLessThan(usize, 20)) |row| try table.put(&key(3, column, row + 1), &@as([4]u8, @splat(@intCast(row))));
    }
    // Rows beside the square, on its rows and past its ends, of another world, and of another prefix.
    for (0..side) |row| {
        const x = @as(i32, @intCast(row)) - 10;
        try table.put(&key(3, .{ .world = 1, .x = x, .z = -11 }, 1), &@as([4]u8, @splat(9)));
        try table.put(&key(3, .{ .world = 1, .x = x, .z = side - 10 }, 1), &@as([4]u8, @splat(9)));
        try table.put(&key(3, .{ .world = 2, .x = x, .z = 0 }, 1), &@as([4]u8, @splat(9)));
        try table.put(&key(4, .{ .world = 1, .x = x, .z = 0 }, 1), &@as([4]u8, @splat(9)));
    }
    const Context = struct {
        table: records.Table,
        given: [side * side]Column = undefined,
        count: usize = 0,

        fn each(self: *@This(), column: Column, reader: *Prefetch(4).Reader) anyerror!void {
            self.given[self.count] = column;
            self.count += 1;
            var alone: ColumnReader(4) = .init(self.table, 3, column);
            var rows: [16]ColumnReader(4).Row = undefined;
            var expected: [16]ColumnReader(4).Row = undefined;
            while (true) {
                const found = try reader.next(&rows);
                const wanted = try alone.next(&expected);
                try std.testing.expectEqual(wanted.len, found.len);
                for (wanted, found) |a, b| try std.testing.expectEqual(a.id, b.id);
                if (found.len == 0) return;
            }
        }
    };
    var reads = try arena.allocator().create(Prefetch(4));
    var context: Context = .{ .table = table };
    try reads.load(table, 3, &columns, Context, &context, Context.each);
    try std.testing.expectEqual(held, context.count);
    var next: usize = 0;
    for (columns, holding) |column, holds| if (holds) {
        try std.testing.expectEqual(column, context.given[next]);
        next += 1;
    };
}
