const std = @import("std");
const assert = std.debug.assert;
const table_module = @import("table.zig");
const Table = table_module.Table;

/// Where the runs of a store ended, which rows an earlier run wrote need: what a row says of a
/// column in memory goes on being so while the server runs, an entity still, a tick scheduled or a
/// player near, and stops as it goes down. So such rows stand for the ticks up to the end of the run
/// that wrote them and none after, however long the column stays out of memory since. A run ends
/// where the next opens, so each keeps the tick it opened at, under a key of its own in the table
/// the rows are in.
pub const Runs = struct {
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

    /// Runs of what has no store: every row is this run's.
    pub fn none(opened: u64) Runs {
        return .{ .opened = opened, .kept_opens = &.{}, .kept = true };
    }

    /// The runs a store kept, this one opened at `opened`.
    pub fn open(allocator: std.mem.Allocator, table: Table, opened: u64) !Runs {
        var opens: std.ArrayList(u64) = .empty;
        var after: [9]u8 = undefined;
        after[0] = prefix;
        var cursor: table_module.ScanCursor = .{ .after = &after, .after_len = 1, .before = &.{prefix + 1} };
        var more = true;
        while (more) {
            var keys: [Table.read_batch_size][9]u8 = undefined;
            var entries: [Table.read_batch_size]table_module.ScanKey = undefined;
            for (&entries, &keys) |*entry, *bytes| entry.* = .{ .key = bytes };
            const result = try table.scanKeys(&cursor, &entries);
            more = result.more;
            for (keys[0..result.count], entries[0..result.count]) |*bytes, entry| {
                if (entry.key_len != bytes.len) return error.Corrupt;
                try opens.append(allocator, std.mem.readInt(u64, bytes[1..9], .big));
            }
        }
        const kept = std.sort.binarySearch(u64, opens.items, opened, compareTicks) != null;
        return .{ .opened = opened, .kept_opens = opens.items, .kept = kept };
    }

    fn compareTicks(wanted: u64, tick: u64) std.math.Order {
        return std.math.order(wanted, tick);
    }

    /// Keeps this run's open, once, in `table`, as a checkpoint writes it.
    pub fn keep(self: *Runs, table: Table) !void {
        if (self.kept) return;
        try table.put(&tickKey(self.opened), &.{});
        self.kept = true;
    }

    /// The last tick rows written in `written` stand for: for rows of this run, the tick before
    /// `tick`, the first that goes on from them, and for rows of an earlier run, the end of that run.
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
