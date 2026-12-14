//! The order entities tick in, as vanilla's entity tick list keeps it: each entity in a ticking
//! column has a place, given as it joins, so one that leaves and comes back goes last. Where an
//! entity stands is its directory entry's: its place, its sequence, and whether it is awake. The
//! rows of each kind's table lie in that order, so a pass walks the kinds' tables side by side,
//! taking the next awake row of whichever comes first, and those placed again at their new places.
//!
//! A pass sees the list as it stood when it began, as vanilla's copy on first change does:
//! entities joining during it tick from the next pass; one that left before its turn is passed
//! over, as vanilla's chunk check passes it over; one that left and joined again before its
//! turn is still met at its old place, where vanilla's copy meets it in a chunk that ticks. A
//! sleeper woken before its turn takes it.
//!
//! A sleeper, a paused entity and one out of the order keep their rows where they stand, passed
//! over, until they wake, resume or join again.

const std = @import("std");
const pool_module = @import("pool.zig");
const directory_module = @import("directory.zig");
const kind_table = @import("kind_table.zig");

const assert = std.debug.assert;
const Array = pool_module.Array;
const Directory = directory_module.Directory;
const Core = kind_table.Core;

pub const Id = u64;
pub const max_kinds = 256;

/// An entity's place, and its kind, which says what ticks it, and its slot.
pub const Entry = struct { sequence: u64, id: Id, kind: u32, slot: u32 };

pub const Order = struct {
    directory: *Directory,
    /// Each kind's table, and the tables the pass walks, each once.
    cores: [max_kinds]?*Core = @splat(null),
    walked: [max_tables]*Core = undefined,
    walked_count: usize = 0,
    member_count: usize = 0,
    awake_count: usize = 0,
    pass: ?PassState = null,
    /// Woken during a run whose turn the pass had already taken past: met as soon as the run
    /// is done, in place order.
    late: Array(Entry),
    late_count: usize = 0,
    late_at: usize = 0,
    /// Passes begun.
    tick: u32 = 0,
    /// Members of kinds without a table, as players are, in place order: places only rise, so each
    /// joins at the end. One gone stays until the tick's end, passed over as any gone is.
    bare: Array(Entry),
    bare_count: usize = 0,
    /// The pass's place among them.
    bare_at: usize = 0,

    pub const max_tables = 16;

    /// `floor`: the place before the run under way, past which a sleeper woken behind the pass
    /// is met late rather than next pass.
    const PassState = struct { end: u64, last: u64 = 0, floor: u64 = 0 };

    pub fn init(allocator: std.mem.Allocator, pool: *pool_module.Pool, directory: *Directory) !Order {
        return .{ .directory = directory, .late = try .init(allocator, pool), .bare = try .init(allocator, pool) };
    }

    /// A kind's entities have their rows in `core`.
    pub fn addTable(self: *Order, kind: u32, core: *Core) !void {
        if (kind >= max_kinds) return error.InvalidKind;
        if (self.cores[kind] != null) return error.KindTableTaken;
        self.cores[kind] = core;
        for (self.walked[0..self.walked_count]) |walked| if (walked == core) return;
        if (self.walked_count == max_tables) return error.TooManyTables;
        self.walked[self.walked_count] = core;
        self.walked_count += 1;
    }

    pub fn count(self: *const Order) usize {
        return self.member_count;
    }

    pub fn awakeCount(self: *const Order) usize {
        return self.awake_count;
    }

    fn slotOf(self: *const Order, entity: Id) ?u32 {
        return self.directory.slotOf(entity);
    }

    fn coreOf(self: *const Order, slot: u32) ?*Core {
        return self.cores[self.directory.entry(slot).kind];
    }

    pub fn sequenceOf(self: *const Order, entity: Id) ?u64 {
        return self.sequenceAt(self.slotOf(entity) orelse return null);
    }

    pub fn sequenceAt(self: *const Order, slot: u32) ?u64 {
        const sequence = self.directory.entry(slot).sequence;
        return if (sequence == 0) null else sequence;
    }

    pub fn isAwake(self: *const Order, entity: Id) bool {
        return self.directory.entry(self.slotOf(entity) orelse return false).awake;
    }

    /// The entity takes the last place, awake. One already placed keeps its place.
    pub fn join(self: *Order, entity: Id) !u64 {
        return self.joinSlot(self.slotOf(entity) orelse return error.NotInMemory);
    }

    pub fn joinSlot(self: *Order, slot: u32) !u64 {
        const entry = self.directory.entry(slot);
        if (entry.sequence != 0) return entry.sequence;
        entry.sequence = self.directory.drawSequence();
        entry.awake = true;
        self.member_count += 1;
        self.awake_count += 1;
        if (self.coreOf(slot)) |core| {
            _ = try core.comeBack(slot);
        } else {
            try self.bare.ensure(self.bare_count + 1);
            self.bare.at(self.bare_count).* = .{ .sequence = entry.sequence, .id = entry.id, .kind = entry.kind, .slot = slot };
            self.bare_count += 1;
        }
        return entry.sequence;
    }

    pub fn leave(self: *Order, entity: Id) void {
        self.leaveSlot(self.slotOf(entity) orelse return);
    }

    pub fn leaveSlot(self: *Order, slot: u32) void {
        const entry = self.directory.entry(slot);
        if (entry.sequence == 0) return;
        if (entry.awake) self.awake_count -= 1;
        self.member_count -= 1;
        entry.sequence = 0;
        entry.awake = false;
        entry.paused = false;
        if (self.coreOf(slot)) |core| core.showAwake(slot);
    }

    /// The entity stops being walked, keeping its place.
    pub fn sleep(self: *Order, entity: Id) void {
        self.sleepSlot(self.slotOf(entity) orelse return);
    }

    pub fn sleepSlot(self: *Order, slot: u32) void {
        const entry = self.directory.entry(slot);
        if (entry.sequence == 0 or !entry.awake) return;
        entry.awake = false;
        self.awake_count -= 1;
        if (self.coreOf(slot)) |core| core.showAwake(slot);
    }

    /// The entity's turns are passed over from now on, its place kept, whatever sleeps or wakes it.
    pub fn pauseSlot(self: *Order, slot: u32) void {
        const entry = self.directory.entry(slot);
        if (entry.sequence == 0 or entry.paused) return;
        if (entry.awake) self.awake_count -= 1;
        entry.awake = false;
        entry.paused = true;
        if (self.coreOf(slot)) |core| core.showAwake(slot);
    }

    /// It takes its turns again, awake.
    pub fn resumeSlot(self: *Order, slot: u32) !void {
        const entry = self.directory.entry(slot);
        if (!entry.paused) return;
        entry.paused = false;
        try self.wakeSlot(slot);
    }

    pub fn wake(self: *Order, entity: Id) !void {
        try self.wakeSlot(self.slotOf(entity) orelse return);
    }

    /// Whether the member in a slot has had its turn in the pass under way: placed at or before the
    /// place before the run that is ticking. One placed after it takes its turn this pass still,
    /// late if the run passed its place.
    pub fn hadTurn(self: *const Order, slot: u32) bool {
        const pass = self.pass.?;
        const sequence = self.directory.entry(slot).sequence;
        assert(sequence != 0);
        return sequence <= pass.floor;
    }

    pub fn wakeSlot(self: *Order, slot: u32) !void {
        const entry = self.directory.entry(slot);
        if (entry.sequence == 0 or entry.awake or entry.paused) return;
        entry.awake = true;
        self.awake_count += 1;
        const core = self.coreOf(slot) orelse return;
        const back = try core.comeBack(slot);
        const pass = self.pass orelse return;
        if (entry.sequence <= pass.last) {
            if (entry.sequence > pass.floor) {
                try self.late.ensure(self.late_count + 1);
                self.late.at(self.late_count).* = .{ .sequence = entry.sequence, .id = entry.id, .kind = entry.kind, .slot = slot };
                self.late_count += 1;
            }
        } else if (!back) core.rewind(slot);
    }

    /// A run of entities is about to tick, all placed after `floor`: a sleeper one of them wakes
    /// that comes before the pass's place but after `floor` is still met, by `takeLate`.
    pub fn beginRun(self: *Order, floor: u64) void {
        const pass = &(self.pass orelse unreachable);
        pass.floor = floor;
        self.late_count = 0;
        self.late_at = 0;
    }

    /// The stretch of the run about to tick, all placed after `floor`: what comes before it in
    /// the run has had its turn.
    pub fn beginStretch(self: *Order, floor: u64) void {
        self.pass.?.floor = floor;
    }

    /// The next sleeper woken late in the run just done, in place order, or null.
    pub fn takeLate(self: *Order) ?Entry {
        const pass = self.pass orelse unreachable;
        if (self.late_at < self.late_count) {
            if (self.late.run(self.late_at, self.late_count)) |pending| std.sort.pdq(Entry, pending, {}, before) else {
                const Sort = struct {
                    values: *Array(Entry),
                    pub fn lessThan(sort: @This(), a: usize, b: usize) bool {
                        return sort.values.at(a).sequence < sort.values.at(b).sequence;
                    }
                    pub fn swap(sort: @This(), a: usize, b: usize) void {
                        std.mem.swap(Entry, sort.values.at(a), sort.values.at(b));
                    }
                };
                std.sort.pdqContext(self.late_at, self.late_count, Sort{ .values = &self.late });
            }
        }
        while (self.late_at < self.late_count) {
            const entry = self.late.at(self.late_at).*;
            self.late_at += 1;
            if (self.current(entry.slot, entry.id, entry.sequence, pass.end)) return entry;
        }
        return null;
    }

    /// Whether a place still stands for its entity in the pass under way.
    fn current(self: *const Order, slot: u32, id: Id, sequence: u64, pass_end: u64) bool {
        const entry = self.directory.entry(slot);
        if (entry.id != id or !entry.awake) return false;
        if (entry.sequence == sequence) return true;
        // Placed again since the pass began: vanilla's copy still meets it here.
        return entry.sequence > pass_end;
    }

    pub fn begin(self: *Order) !void {
        assert(self.pass == null);
        self.tick +%= 1;
        self.pass = .{ .end = self.directory.next_sequence - 1 };
        self.bare_at = 0;
        for (self.walked[0..self.walked_count]) |core| core.beginPass();
    }

    /// The next awake entity in the pass, or null at its end.
    pub fn nextInPass(self: *Order) ?Entry {
        const pass = &(self.pass orelse unreachable);
        while (true) {
            var best_sequence: u64 = std.math.maxInt(u64);
            var best_core: ?*Core = null;
            var best_moved = false;
            for (self.walked[0..self.walked_count]) |core| {
                if (core.head()) |found| if (found.sequence < best_sequence) {
                    best_sequence = found.sequence;
                    best_core = core;
                    best_moved = false;
                };
                while (core.movingHead()) |moved| {
                    // Placed again before their new place this pass, or after it: the latter wait
                    // for the next.
                    if (moved.sequence <= pass.last) {
                        core.takeMovingHead();
                        continue;
                    }
                    if (moved.sequence < best_sequence) {
                        best_sequence = moved.sequence;
                        best_core = core;
                        best_moved = true;
                    }
                    break;
                }
            }
            const bare = self.bare_at < self.bare_count and self.bare.at(self.bare_at).sequence < best_sequence;
            if (bare) best_sequence = self.bare.at(self.bare_at).sequence;
            if (best_core == null and !bare) return null;
            if (best_sequence > pass.end) return null;
            var slot: u32 = undefined;
            var id: Id = undefined;
            if (bare) {
                const member = self.bare.at(self.bare_at).*;
                self.bare_at += 1;
                slot = member.slot;
                id = member.id;
            } else if (best_moved) {
                const core = best_core.?;
                const moved = core.movingHead().?;
                core.takeMovingHead();
                slot = moved.slot;
                id = moved.id;
            } else {
                const core = best_core.?;
                const found = core.head().?;
                core.takeHead();
                slot = found.slot;
                id = found.id;
            }
            // One asleep and woken again before its turn is met once.
            if (best_sequence <= pass.last) continue;
            pass.last = best_sequence;
            if (self.current(slot, id, best_sequence, pass.end)) return .{ .sequence = best_sequence, .id = id, .kind = self.directory.entry(slot).kind, .slot = slot };
        }
    }

    pub fn end(self: *Order) void {
        assert(self.pass != null);
        self.pass = null;
    }

    /// At the tick's end, before the tables are maintained.
    pub fn endTick(self: *Order) void {
        // Those gone, or placed again since, go from among the members without a table.
        var kept: usize = 0;
        for (0..self.bare_count) |at| {
            const member = self.bare.at(at).*;
            const entry = self.directory.entry(member.slot);
            if (entry.id != member.id or entry.sequence != member.sequence) continue;
            self.bare.at(kept).* = member;
            kept += 1;
        }
        self.bare_count = kept;
    }

    fn before(_: void, a: Entry, b: Entry) bool {
        return a.sequence < b.sequence;
    }
};
