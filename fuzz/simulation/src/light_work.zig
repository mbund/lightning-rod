//! The work done for each column's light as it settles, against what the changes near it account
//! for. Light is a function of the blocks near it, so a column is solved, framed and read once, and
//! once more for each change since: more than that is light asked for again and again.

const std = @import("std");
const Cursor = @import("lightning_rod").system.Cursor;
const WorldBlocks = @import("vanilla").WorldBlocks;
const lighting_module = @import("terrain").lighting;
const Lighting = lighting_module.Lighting;
const tile = lighting_module.tile;
const Column = @import("terrain").memory_light.Key;

pub const LightWork = struct {
    const Kind = enum {
        /// A tile copied to be solved, by its first column.
        solved,
        /// A column's frame made of light handed for it.
        framed,
        /// A column's light read from its frame.
        read,
    };

    pub const Entry = struct {
        kind: Kind,
        column: Column,
        done: u32 = 0,
        /// Changes near it since the check began, those light had not followed by then among them.
        changes: u32 = 0,

        fn near(self: Entry, column: Column) bool {
            const side: i32 = if (self.kind == .solved) tile else 1;
            return self.column.world == column.world and column.x >= self.column.x - 1 and column.x <= self.column.x + side and
                column.z >= self.column.z - 1 and column.z <= self.column.z + side;
        }

        pub fn most(self: Entry) u32 {
            return 1 + self.changes;
        }
    };

    /// Bounds this check's memory and nothing a server does. A run past it ends with its name.
    const columns_max = 8192;

    cursor: Cursor,
    entries: [columns_max]Entry = undefined,
    count: usize = 0,
    /// Columns with changes light had not followed as the check began.
    behind: [columns_max]Column = undefined,
    behind_count: usize = 0,
    held: bool,
    /// Of the columns read for the next tick, those counted.
    arrivals: usize,
    /// The first worked for more than its changes account for.
    looping: ?Entry = null,

    pub fn begin(self: *LightWork, lighting: *const Lighting, blocks: *const WorldBlocks) !void {
        self.* = .{ .cursor = .{ .at = blocks.changes.end }, .held = lighting.held != null, .arrivals = blocks.arrivals.batch.count };
        const memory = lighting.memory.?;
        for (memory.pending_counts, 0..) |pending, row| if (pending != 0) {
            const column = blocks.deps.domains.simulation.columnOf(@intCast(row));
            try self.addBehind(.{ .world = column.world, .x = column.x, .z = column.z });
        };
        for (memory.relights[0..memory.relight_count]) |column| try self.addBehind(column);
    }

    fn addBehind(self: *LightWork, column: Column) !void {
        if (self.behind_count == columns_max) return error.FuzzLightWorkFull;
        self.behind[self.behind_count] = column;
        self.behind_count += 1;
    }

    /// After a tick: light near the columns that changed in it, came or went is made once more.
    pub fn ticked(self: *LightWork, blocks: *const WorldBlocks) void {
        // The tick took what had been read.
        self.arrivals = 0;
        var last: ?Column = null;
        while (true) {
            const changes = blocks.changes.next(&self.cursor);
            if (changes.len == 0) break;
            for (changes) |change| {
                const column: Column = .{ .world = change.world, .x = change.x >> 4, .z = change.z >> 4 };
                if (last != null and std.meta.eql(last.?, column)) continue;
                last = column;
                self.changed(column);
            }
        }
        const simulation = &blocks.deps.domains.simulation;
        for (simulation.stopped(.readable)) |change| self.changed(.{ .world = change.column.world, .x = change.column.x, .z = change.column.z });
        for (blocks.came[0..blocks.came_count]) |row| if (simulation.reachedRow(row, .readable)) {
            const column = simulation.columnOf(row);
            self.changed(.{ .world = column.world, .x = column.x, .z = column.z });
        };
    }

    fn changed(self: *LightWork, column: Column) void {
        for (self.entries[0..self.count]) |*entry| entry.changes += @intFromBool(entry.near(column));
    }

    /// After one of terrain's steps: what it read, and what it began. A step ends what is held and
    /// another begins the next, so none is missed between.
    pub fn stepped(self: *LightWork, lighting: *const Lighting) !void {
        const read = lighting.memory.?.blocks.arrivals.batch.all();
        for (read[self.arrivals..]) |arrival| if (arrival.lit) try self.worked(.read, .{ .world = arrival.column.world, .x = arrival.column.x, .z = arrival.column.z });
        self.arrivals = read.len;
        defer self.held = lighting.held != null;
        if (self.held) return;
        switch (lighting.held orelse return) {
            .tile => |held| try self.worked(.solved, .{ .world = held.world, .x = held.x, .z = held.z }),
            .handed => |held| try self.worked(.framed, held.handed.key),
            .spliced => |held| try self.worked(.framed, .{ .world = held.column.world, .x = held.column.x, .z = held.column.z }),
        }
    }

    fn worked(self: *LightWork, kind: Kind, column: Column) !void {
        const entry = for (self.entries[0..self.count]) |*entry| {
            if (entry.kind == kind and std.meta.eql(entry.column, column)) break entry;
        } else added: {
            if (self.count == columns_max) return error.FuzzLightWorkFull;
            const entry = &self.entries[self.count];
            self.count += 1;
            entry.* = .{ .kind = kind, .column = column };
            for (self.behind[0..self.behind_count]) |behind| entry.changes += @intFromBool(entry.near(behind));
            break :added entry;
        };
        entry.done += 1;
        if (entry.done > entry.most() and self.looping == null) self.looping = entry.*;
    }
};
